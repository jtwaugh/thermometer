// When to alert you. This is the only copy of these rules: the page shows alerts but never decides them,
// because they must work with the page closed.
//
// Nothing here reads a clock, talks to the thermometer or sends anything. The state before, an event and the time
// go in; the state after and any new alerts come out. check.swift tests it that way.

let earlyBy = 5.0           // °C below the target for the early warning
let rearmBelow = 15.0       // °C below the target before the same alarm can alert again, such as for a second steak
let batteryLow = 20, batteryFine = 30  // percent; the gap stops a wavering reading from alerting twice
let contactGrace = 60.0     // seconds without contact before it's worth an alert

struct Alert: Equatable {
    enum Kind: String { case early, target, lowBattery, lostContact }
    let kind: Kind
    var probe: Int? = nil
}

enum AlertEvent {
    case reading(probes: [Double?], battery: Int)
    case targets([Int: Double])  // every target alarm now set, by probe, in °C
    case tick(Connection)        // every few seconds, so that time passes even when the thermometer is silent
}

struct AlertState: Equatable {
    private var targets: [Int: Double] = [:]
    private var warned: Set<Int> = [], reached: Set<Int> = []  // probes already alerted for their current target
    private var batteryTold = false
    private var inContact = false, lostSince: Double?

    func after(_ event: AlertEvent, at now: Double) -> (state: AlertState, alerts: [Alert]) {
        var s = self, new: [Alert] = []
        switch event {
        case .targets(let targets):
            for p in Set(s.targets.keys).union(targets.keys) where s.targets[p] != targets[p] { s.warned.remove(p); s.reached.remove(p) }
            s.targets = targets
        case .reading(let probes, let battery):
            for (p, target) in s.targets.sorted(by: { $0.key < $1.key }) {
                guard probes.indices.contains(p - 1), let t = probes[p - 1] else { continue }  // unplugged
                if t >= target {
                    if s.reached.insert(p).inserted { new.append(Alert(kind: .target, probe: p)) }
                    s.warned.insert(p)  // too late for an early warning
                } else if t >= target - earlyBy {
                    if s.warned.insert(p).inserted { new.append(Alert(kind: .early, probe: p)) }
                } else if t < target - rearmBelow { s.warned.remove(p); s.reached.remove(p) }
            }
            if battery <= batteryLow, !s.batteryTold { s.batteryTold = true; new.append(Alert(kind: .lowBattery)) }
            if battery >= batteryFine { s.batteryTold = false }
        case .tick(let connection):
            switch connection {
            case .connected: s.inContact = true; s.lostSince = nil
            case .off, .choosing, .connecting: s.inContact = false; s.lostSince = nil  // you asked for this
            case .lost, .blocked:
                guard s.inContact else { break }  // never had contact, or already told
                let since = s.lostSince ?? now
                s.lostSince = since
                if now - since >= contactGrace { s.inContact = false; s.lostSince = nil; new.append(Alert(kind: .lostContact)) }
            }
        }
        return (s, new)
    }
}
