// ThermoPro TP920 over Bluetooth. main.swift starts it, alerts.swift decides when to alert you, push.swift
// sends that to your phone, cooks.swift records cooks, mcp.swift answers AI apps, and check.swift tests them.
//   scan [N]            print N readings as JSON lines (default 5; 0 = until stopped)
//   scan serve PORT PAGE   keep a connection open and serve PAGE (an HTML file) on 127.0.0.1
//   scan mcp [PORT]     answer an AI app on this Mac, through the dashboard already running on PORT
//   scan check          test the promises below without using Bluetooth; build.sh runs this
import AppKit
import CoreBluetooth
import Foundation
import Network

let args = Array(CommandLine.arguments.dropFirst())
let serving = args.first == "serve"
let port = UInt16(args.dropFirst().first ?? "") ?? 8920
let page = serving && args.count > 2 ? FileManager.default.contents(atPath: args[2]) ?? Data() : Data()
let wanted = Int(args.first ?? "5") ?? 5

func json(_ o: Any) -> Data { try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) }
func emit(_ o: [String: Any]) { print(String(data: json(o), encoding: .utf8)!) }
func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }
func fatal(_ message: String) -> Never { emit(["type": "error", "message": message]); print("DONE"); exit(2) }
struct Failure: Error { let status: Int; let message: String }

// MARK: Protocol

let serviceID = CBUUID(string: "1086FFF0-3343-4817-8BB2-B32206336CE8")
let writeID = CBUUID(string: "1086FFF1-3343-4817-8BB2-B32206336CE8")
let notifyID = CBUUID(string: "1086FFF2-3343-4817-8BB2-B32206336CE8")

// Everything this app can send. `request` takes only these, so no other command can reach the thermometer.
enum Cmd: UInt8, CaseIterable {
    case handshake = 0x01, backlight = 0x02, units = 0x20, beeper = 0x21, setAlarm = 0x23, getAlarm = 0x24
    case status = 0x26, snooze = 0x27, firmware = 0x41
}
let temperatureFrame: UInt8 = 0x30  // received, never sent
let handshakeKey: [UInt8] = [0x8a, 0x7a, 0x13, 0xb7, 0x3e, 0xd6, 0x8b, 0x67, 0xc2]
let modeOff: UInt8 = 0x00, modeTarget: UInt8 = 0x0a, modeRange: UInt8 = 0x82
let on: UInt8 = 0x0c, off: UInt8 = 0x0f  // the same two codes also mean C and F

// Temperatures are two BCD bytes in tenths of a degree C, whatever the display shows.
func decode(_ hi: UInt8, _ lo: UInt8) -> Double? {
    let h = hi & 0x7f
    let digits = [h >> 4, h & 15, lo >> 4, lo & 15].map(Int.init)
    guard digits.allSatisfy({ $0 < 10 }) else { return nil }
    let v = Double(digits.reduce(0) { $0 * 10 + $1 }) / 10
    return hi & 0x80 != 0 ? -v : v
}
func encode(_ c: Double) -> [UInt8] {  // caller guarantees 0...300
    let n = Int((c * 10).rounded())
    let d = [n / 1000, (n / 100) % 10, (n / 10) % 10, n % 10].map { UInt8($0) }
    return [(d[0] << 4) | d[1], (d[2] << 4) | d[3]]
}
// The TP920 uses channels 2 and 4 of six, for alarms as well as readings. Channels 1 and 3
// accept and store alarms too, but never ring.
func channel(_ probe: Int) -> UInt8 { UInt8(probe * 2) }
func number(_ t: Double?) -> Any { t.map { NSDecimalNumber(string: String(format: "%.1f", $0)) } ?? NSNull() }

struct Reading { let time: Double; let battery: Int; let units: String; let alarms: Int; let probes: [Double?] }

// MARK: Which thermometer

// macOS allows Bluetooth for the whole app, not per device, so keeping to one thermometer is this code's job.
struct Choice {
    enum Mode: String { case off, listing, auto }  // Bluetooth unused; showing what's nearby; keeping to `mine`
    enum Verdict { case ignore, list, connect }
    var mine: UUID?, mode = Mode.off

    func verdict(_ id: UUID) -> Verdict {
        switch mode {
        case .off: return .ignore
        case .listing: return .list
        case .auto: return id == mine ? .connect : .ignore
        }
    }
    static func load() -> Choice {
        let d = UserDefaults.standard, mine = d.string(forKey: "thermometer").flatMap(UUID.init)
        return Choice(mine: mine, mode: mine == nil || (serving && d.bool(forKey: "disconnected")) ? .off : .auto)
    }
    func save(name: String) {
        let d = UserDefaults.standard
        d.set(mine?.uuidString, forKey: "thermometer"); d.set(name, forKey: "name"); d.set(mode == .off, forKey: "disconnected")
    }
}

// What the connection is doing. The page, the menu and the alerts go by this name and never by `problem`, which is
// only for people to read. dashboard.html uses the same list; check_page.mjs compares the two.
enum Connection: String, CaseIterable {
    case off         // not using Bluetooth until you ask
    case choosing    // showing what's nearby, connected to nothing
    case connecting  // looking for your thermometer, with no contact yet
    case connected
    case lost        // had contact, and is trying to get it back
    case blocked     // Bluetooth is off, or macOS hasn't allowed it
}
let released = "Disconnected. The TempPro app can use the thermometer now"

// MARK: Bluetooth and time

// The two things check.swift replaces with fakes. Keep both thin: whatever is in MacRadio and MacClock goes untested.
enum RadioEvent {
    case waiting(String), on, blocked(String)              // Bluetooth itself
    case found(UUID, name: String, signal: Int)            // while scanning
    case linked, opened(name: String?), closed(String)     // the thermometer passed to `connect`; opened means ready for commands
    case bytes([UInt8])
}
protocol Radio: AnyObject {  // called, and answers, on `queue`
    func start(on queue: DispatchQueue, _ heard: @escaping (RadioEvent) -> Void)  // or, if started, say again whether it's on
    func scan(repeating: Bool)
    func connect(_ id: UUID)
    func hangUp() -> Bool   // break the connection; true if `closed` will follow
    func letGo()          // stop scanning, let go of the thermometer, and say no more about it
    func send(_ cmd: Cmd, _ data: [UInt8]) -> Bool
}
protocol Clock: AnyObject {
    var now: Double { get }  // seconds since 1970
    func every(_ seconds: Double, on queue: DispatchQueue, _ job: @escaping () -> Void)
    func wait(for done: DispatchSemaphore, _ seconds: Double)
}

final class MacClock: Clock {
    private var timers: [DispatchSourceTimer] = []
    var now: Double { Date().timeIntervalSince1970 }
    func every(_ seconds: Double, on queue: DispatchQueue, _ job: @escaping () -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + seconds, repeating: seconds)
        timer.setEventHandler(handler: job)
        timer.resume(); timers.append(timer)
    }
    func wait(for done: DispatchSemaphore, _ seconds: Double) { _ = done.wait(timeout: .now() + seconds) }
}

func packet(_ cmd: UInt8, _ data: [UInt8]) -> [UInt8] {
    let b = [cmd, UInt8(data.count)] + data
    return b + [b.reduce(0, &+)]
}

final class MacRadio: NSObject, Radio, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var central: CBCentralManager?  // created on first use, because creating it makes macOS ask for permission
    private var seen: [UUID: CBPeripheral] = [:]
    private var device: CBPeripheral?
    private var writer: CBCharacteristic?
    private var heard: (RadioEvent) -> Void = { _ in }

    func start(on queue: DispatchQueue, _ heard: @escaping (RadioEvent) -> Void) {
        self.heard = heard
        if let central { centralManagerDidUpdateState(central); return }
        heard(.waiting(CBCentralManager.authorization == .notDetermined
            ? "Waiting for you to allow ThermoScan to use Bluetooth" : "Waiting for Bluetooth. If macOS is asking about ThermoScan, click Allow"))
        central = CBCentralManager(delegate: self, queue: queue)
    }
    func scan(repeating: Bool) {
        central?.scanForPeripherals(withServices: [serviceID], options: [CBCentralManagerScanOptionAllowDuplicatesKey: repeating])
    }
    func connect(_ id: UUID) {
        guard let p = seen[id] else { return }
        central?.stopScan(); device = p; p.delegate = self; central?.connect(p)
    }
    func hangUp() -> Bool {
        guard let device else { return false }
        central?.cancelPeripheralConnection(device)
        return device.state == .connected
    }
    func letGo() {
        let old = device
        device = nil; writer = nil
        guard let central, central.state == .poweredOn else { return }
        central.stopScan()
        if let old { central.cancelPeripheralConnection(old) }
    }
    func send(_ cmd: Cmd, _ data: [UInt8]) -> Bool {
        guard let device, let writer, device.state == .connected else { return false }
        device.writeValue(Data(packet(cmd.rawValue, data)), for: writer, type: .withResponse)
        return true
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOn: heard(.on)
        case .unauthorized: heard(.blocked("Bluetooth permission denied. Allow ThermoScan in System Settings > Privacy & Security > Bluetooth"))
        case .poweredOff: heard(.blocked("Bluetooth is off"))
        default: break
        }
    }
    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        seen[p.identifier] = p
        heard(.found(p.identifier, name: advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? p.name ?? "Thermometer", signal: rssi.intValue))
    }
    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        guard p === device else { c.cancelPeripheralConnection(p); return }
        heard(.linked); p.discoverServices([serviceID])
    }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) { if p === device { heard(.closed("Could not connect to the thermometer")) } }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) { if p === device { heard(.closed("The thermometer disconnected")) } }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        p.services?.forEach { p.discoverCharacteristics([writeID, notifyID], for: $0) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard p === device else { return }
        writer = s.characteristics?.first { $0.uuid == writeID }
        s.characteristics?.filter { $0.uuid == notifyID }.forEach { p.setNotifyValue(true, for: $0) }
    }
    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard p === device else { return }
        if error == nil { heard(.opened(name: p.name)) } else { central?.cancelPeripheralConnection(p) }
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        if p === device { heard(.bytes([UInt8](ch.value ?? Data()))) }
    }
}

// MARK: The thermometer

final class Thermometer {
    let ble = DispatchQueue(label: "ble")   // everything from the radio
    let ops = DispatchQueue(label: "ops")   // one command at a time; blocks while waiting for a reply
    private let radio: Radio, clock: Clock, keepTrying: Bool, save: (Choice, String) -> Void
    private let lock = NSLock()
    // These three are used only on `ble`.
    private var device: UUID?
    private var waiting: (match: ([UInt8]) -> Bool, reply: [UInt8]?, done: DispatchSemaphore)?
    private var lastSeen = 0.0
    // Everything below is guarded by `lock`.
    private enum Power { case waiting, on, blocked }
    private var power = Power.waiting, ready = false, hadContact = false, problem = "", name: String, firmware = ""
    private var choice: Choice
    private var found: [(id: UUID, name: String, signal: Int, seen: Double)] = []  // while listing
    private var status: [UInt8] = [], alarms: [Int: [UInt8]] = [:]
    private var history: [Reading] = []
    private var cooking = CookState()
    private let shelf: Shelf?  // nil when only printing readings
    private var alerting = AlertState(), alerted: [(time: Double, alert: Alert)] = []
    var onReading: ((Reading, [UInt8]) -> Void)?
    var onAlert: ((Alert, Reading?) -> Void)?  // called with the lock held, so it must not call back

    init(radio: Radio, clock: Clock, choice: Choice, name: String, keepTrying: Bool, shelf: Shelf?, save: @escaping (Choice, String) -> Void) {
        self.shelf = shelf; cooking = shelf?.resume() ?? CookState()
        self.radio = radio; self.clock = clock; self.choice = choice; self.name = name; self.keepTrying = keepTrying; self.save = save
    }
    convenience init(shelf: Shelf?) {
        self.init(radio: MacRadio(), clock: MacClock(), choice: .load(), name: UserDefaults.standard.string(forKey: "name") ?? "",
                  keepTrying: serving, shelf: shelf) { $0.save(name: $1) }
    }

    func sync<T>(_ f: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try f() }

    private var connection: Connection {  // call with the lock held
        if choice.mode == .off { return .off }
        if power == .blocked { return .blocked }
        if choice.mode == .listing { return .choosing }  // even before macOS asks, so the explanation is already showing
        if ready { return .connected }
        if power == .waiting { return .blocked }
        return hadContact ? .lost : .connecting
    }
    private func note(_ event: AlertEvent) {  // call with the lock held
        let (state, new) = alerting.after(event, at: clock.now)
        alerting = state
        alerted = (alerted + new.map { (clock.now, $0) }).suffix(50)
        for a in new { onAlert?(a, history.last) }
    }
    private func record(_ event: CookEvent) {  // call with the lock held
        let (state, lines) = cooking.after(event, at: clock.now)
        cooking = state
        shelf?.write(lines)
    }
    // While an alarm is set or a cook is being recorded. It ends half an hour after the last reading, or a thermometer switched off with its
    // alarm still set would keep the Mac awake for good.
    var mustStayAwake: Bool {
        sync { choice.mode == .auto && (cooking.started != nil || alarms.values.contains { $0[1] != modeOff }) && clock.now - (history.last?.time ?? 0) < 1800 }
    }

    func start() {
        sync { record(.tick) }  // a cook left unfinished long ago is over
        if sync({ choice.mode }) == .auto { ble.async { self.startRadio() } }
        else if sync({ choice.mine }) != nil { sync { problem = released } }
        clock.every(5, on: ble) { [self] in
            sync { found.removeAll { clock.now - $0.seen > 15 } }
            if device != nil, clock.now - lastSeen > 20, !radio.hangUp() { dropped("Lost contact with the thermometer") }
            sync { note(.tick(connection)); record(.tick) }
        }
        // Pick up changes made with the thermometer's own buttons.
        clock.every(15, on: ops) { [self] in if sync({ ready }) { try? refresh() } }
    }

    // The functions below run on `ble`.
    private func startRadio() { radio.start(on: ble) { [unowned self] in heard($0) } }
    private func scan() {
        let mode = sync { choice.mode }
        guard sync({ power }) == .on, device == nil, mode != .off else { return }
        sync { problem = mode == .listing ? "" : "Looking for your thermometer" }
        radio.scan(repeating: mode == .listing)
    }
    private func join(_ id: UUID) { device = id; lastSeen = clock.now; radio.connect(id) }
    private func letGo() {
        device = nil; radio.letGo()
        waiting?.done.signal(); waiting = nil
        sync { ready = false; found = [] }
    }
    private func dropped(_ why: String) {
        device = nil; radio.letGo()
        sync { ready = false; problem = why }
        waiting?.done.signal(); waiting = nil
        if keepTrying { scan() } else { fatal(why) }
    }
    private func heard(_ event: RadioEvent) {
        switch event {
        case .waiting(let why): sync { power = .waiting; problem = why }
        case .on: sync { power = .on }; scan()
        case .blocked(let why):
            if !keepTrying { fatal(why) }
            letGo()
            sync { power = .blocked; if choice.mode != .off { problem = why } }
        case .found(let id, let name, let signal):
            switch sync({ choice.verdict(id) }) {
            case .ignore: return
            case .connect: if device == nil { join(id) }
            case .list:
                sync {
                    let now = (id, name, signal, clock.now)
                    if let i = found.firstIndex(where: { $0.id == id }) { found[i] = now } else { found.append(now) }
                }
            }
        case .linked: lastSeen = clock.now
        case .opened(let name): opened(name)
        case .closed(let why): if device != nil { dropped(why) }
        case .bytes(let b): if device != nil { received(b) }
        }
    }
    private func opened(_ newName: String?) {
        guard let id = device else { return }
        ops.async { [self] in
            do {
                _ = try request(.handshake, handshakeKey)
                let fw = try request(.firmware)
                try refresh()
                ble.sync {
                    guard id == device else { return }  // disconnected meanwhile
                    sync { firmware = hex(fw); name = newName ?? name; ready = true; hadContact = true; problem = "" }
                }
            } catch { ble.async { if id == self.device { _ = self.radio.hangUp() } } }
        }
    }
    private func received(_ b: [UInt8]) {
        guard b.count >= 3, b.count >= Int(b[1]) + 3 else { return }
        let end = Int(b[1]) + 2
        guard b[..<end].reduce(0, &+) == b[end] else { return }
        lastSeen = clock.now
        let frame = Array(b[..<end]), d = Array(b[2..<end])
        if b[0] == temperatureFrame, d.count >= 15 {
            // Six slots in the frame; the TP920 uses the 2nd for probe 1 and the 4th for probe 2.
            let r = Reading(time: clock.now, battery: Int(d[0]), units: d[1] == on ? "C" : "F",
                            alarms: Int(d[2]), probes: [decode(d[5], d[6]), decode(d[9], d[10])])
            sync {
                history.append(r); if history.count > 30_000 { history.removeFirst(5_000) }  // about 12 hours
                note(.reading(probes: r.probes, battery: r.battery)); record(.reading(r.probes))
            }
            onReading?(r, b)
        } else if let w = waiting, w.match(frame) {
            waiting!.reply = d; w.done.signal()
        }
    }

    // Release the thermometer, and leave it alone until `connect` or `choose`.
    func disconnect() {
        ble.sync {
            letGo()
            sync { choice.mode = .off; hadContact = false; problem = choice.mine == nil ? "" : released; save(choice, name) }
        }
    }
    func disconnectForQuit() { ble.sync { letGo() } }  // connects again at the next launch
    // Show what's nearby, without connecting to any of it.
    func choose() { ble.sync { letGo(); sync { choice.mode = .listing; hadContact = false; problem = "" }; startRadio() } }
    // Keep to one thermometer from the list, or go back to the one already chosen.
    func connect(_ id: UUID?) throws {
        try ble.sync {
            let pick = sync { found.first { $0.id == id } }
            if id != nil, pick == nil { throw Failure(status: 409, message: "That thermometer is no longer in range") }
            guard pick != nil || sync({ choice.mine }) != nil else { throw Failure(status: 409, message: "Choose a thermometer first") }
            if pick == nil, sync({ choice.mode }) == .auto { return }
            letGo()
            sync {
                if let pick {
                    if choice.mine != id { history = []; firmware = ""; alerting = AlertState(); alerted = []; record(.stop); shelf?.aiAlarms = [:] }
                    choice.mine = id; name = pick.name
                }
                choice.mode = .auto; hadContact = false; save(choice, name); problem = "Connecting to the thermometer"
            }
            if let pick { join(pick.id) } else { startRadio() }
        }
    }

    // Send a command and wait for the thermometer's own reply. Runs on `ops`.
    // `echo` is how many leading data bytes the reply must repeat (e.g. the probe number).
    @discardableResult
    func request(_ cmd: Cmd, _ data: [UInt8] = [], echo: Int = 0) throws -> [UInt8] {
        let done = DispatchSemaphore(value: 0)
        let sent: Bool = ble.sync {
            guard device != nil else { return false }
            waiting = ({ $0[0] == cmd.rawValue && Array($0.dropFirst(2).prefix(echo)) == Array(data.prefix(echo)) }, nil, done)
            if radio.send(cmd, data) { return true }
            waiting = nil
            return false
        }
        guard sent else { throw Failure(status: 503, message: "The thermometer isn't connected") }
        clock.wait(for: done, 5)
        let reply: [UInt8]? = ble.sync { defer { waiting = nil }; return waiting?.reply }
        guard let reply else { throw Failure(status: 504, message: "The thermometer didn't answer") }
        return reply
    }
    func refresh() throws {
        let s = try request(.status)
        let a = try (1...2).map { try request(.getAlarm, [channel($0)], echo: 1) }
        guard s.count >= 3, a.allSatisfy({ $0.count == 6 }) else { throw Failure(status: 502, message: "Unexpected reply from the thermometer") }
        sync {
            status = s; alarms = [1: a[0], 2: a[1]]
            for p in 1...2 where byAI(p) == nil { shelf?.aiAlarms[p] = nil }  // changed since, perhaps with the thermometer's own buttons
            let targets = alarms.filter { $0.value[1] == modeTarget }.compactMapValues { decode($0[2], $0[3]) }
            note(.targets(targets)); record(.targets(targets))
        }
    }

    // MARK: Actions. Each setting is read back from the device; a mismatch is an error.

    func run(_ action: @escaping () throws -> Void) throws {
        try ops.sync {
            guard sync({ ready }) else { throw Failure(status: 503, message: "The thermometer isn't connected") }
            try action()
        }
    }
    private func setAndCheck(_ cmd: Cmd, _ value: UInt8, statusByte i: Int) throws {
        try request(cmd, [value])
        try refresh()
        guard sync({ status[i] }) == value else { throw Failure(status: 502, message: "The thermometer didn't keep the setting") }
    }
    func setUnits(_ v: UInt8) throws { try run { [self] in try setAndCheck(.units, v, statusByte: 0) } }
    func setBeeper(_ v: UInt8) throws { try run { [self] in try setAndCheck(.beeper, v, statusByte: 1) } }
    func backlight() throws { try run { [self] in try request(.backlight) } }
    func snooze() throws { try run { [self] in try request(.snooze) } }
    // `temps` nil keeps the temperatures already stored, so turning an alarm off doesn't lose them.
    // `by` names the AI app that asked, so that the dashboard can show it.
    func setAlarm(_ probe: Int, mode: UInt8, temps: [UInt8]?, by app: String? = nil) throws {
        try run { [self] in
            let current = try request(.getAlarm, [channel(probe)], echo: 1)
            let want = [channel(probe), mode] + (temps ?? Array(current[2..<6]))
            try request(.setAlarm, want, echo: 1)
            try refresh()
            guard sync({ alarms[probe] }) == want else { throw Failure(status: 502, message: "The thermometer didn't keep the alarm") }
            sync { shelf?.aiAlarms[probe] = app.map { AIAlarm(app: $0, raw: hex(Array(want[1...]))) } }
        }
    }
    // The AI app that set this alarm, if it is still as that app left it. Call with the lock held.
    private func byAI(_ probe: Int) -> String? {
        guard let a = shelf?.aiAlarms[probe], let now = alarms[probe], a.raw == hex(Array(now[1...])) else { return nil }
        return a.app
    }

    // MARK: Setups and cooks. The page sets a cook's alarms first, through setAlarm.

    func saveVersion(_ version: [String: Any]) throws { try sync { try shelf?.save(version) } }
    func startCook(_ version: [String: Any]) throws {
        try run { [self] in
            try sync {
                record(.tick)
                guard let shelf, cooking.started == nil else { throw Failure(status: 409, message: "Finish the cook that's being recorded first") }
                try shelf.begin(version)
                record(.start(version: String(decoding: json(version), as: UTF8.self)))
                if !shelf.saved { record(.stop); throw Failure(status: 500, message: "The cook couldn't be saved. Check the free space on your Mac") }
            }
        }
    }
    func stopCook() { sync { record(.stop) } }
    func versions() -> [[String: Any]] { sync { shelf?.versions ?? [] } }
    func cooks() -> [[String: Any]] { shelf?.cooks() ?? [] }
    func cook(_ id: String) throws -> Data { try shelf?.cook(id) ?? Data("[]".utf8) }

    // MARK: State for the dashboard

    func state() -> [String: Any] {
        sync {
            var o: [String: Any] = ["connection": connection.rawValue, "problem": problem, "name": name, "firmware": firmware, "id": choice.mine?.uuidString ?? "",
                                    "alerts": alerted.map { ["time": $0.time, "kind": $0.alert.kind.rawValue, "probe": $0.alert.probe.map { $0 as Any } ?? NSNull()] as [String: Any] }]
            if choice.mode == .listing { o["found"] = found.map { ["id": $0.id.uuidString, "name": $0.name, "signal": $0.signal] as [String: Any] } }
            if ready, status.count >= 3 {
                o["units"] = status[0] == on ? "C" : "F"
                o["beeper"] = status[1] == on
                o["alarms"] = alarms.sorted { $0.key < $1.key }.map { p, a -> [String: Any] in
                    let mode = [modeOff: "off", modeTarget: "target", modeRange: "range"][a[1]] ?? "other"
                    return ["probe": p, "mode": mode, "high": number(decode(a[2], a[3])),
                            "low": mode == "range" ? number(decode(a[4], a[5])) : NSNull(), "raw": hex(Array(a[1...])),
                            "by": byAI(p).map { $0 as Any } ?? NSNull()]
                }
            }
            o["setups"] = shelf?.versions.count ?? 0  // so that a page knows when to fetch them again
            if let shelf, let c = shelf.current, let start = cooking.started { o["cook"] = ["id": c.id, "start": start, "version": c.version, "saved": shelf.saved] as [String: Any] }
            if let r = history.last {
                o["reading"] = ["time": r.time, "age": clock.now - r.time, "battery": r.battery, "units": r.units, "ringing": (1...2).filter { r.alarms >> (Int(channel($0)) - 1) & 1 == 1 }, "probes": r.probes.map(number)]
            }
            return o
        }
    }
    func historySince(_ t: Double) -> [[Any]] {
        sync { history.filter { $0.time > t }.map { [$0.time, number($0.probes[0]), number($0.probes[1])] } }
    }
}

// MARK: Local web server

func api(_ t: Thermometer, _ path: String, _ body: [String: Any]) throws -> [String: Any] {
    func bad(_ m: String) -> Failure { Failure(status: 400, message: m) }
    func temp(_ key: String) throws -> Double {
        guard let n = body[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), (0...300).contains(n.doubleValue) else {
            throw bad("\(key) must be between 0 and 300 °C")
        }
        return n.doubleValue
    }
    switch path {
    case "/api/disconnect": t.disconnect()
    case "/api/choose": t.choose()
    case "/api/connect":
        let id = (body["id"] as? String).flatMap(UUID.init)
        guard id != nil || body["id"] == nil else { throw bad("id must be one that /api/state listed") }
        try t.connect(id)
    case "/api/units":
        guard let u = body["units"] as? String, ["C", "F"].contains(u) else { throw bad("units must be C or F") }
        try t.setUnits(u == "C" ? on : off)
    case "/api/beeper":
        guard let n = body["on"] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw bad("on must be true or false") }
        try t.setBeeper(n.boolValue ? on : off)
    case "/api/backlight": try t.backlight()
    case "/api/snooze": try t.snooze()
    case "/api/setups": try t.saveVersion(body)
    case "/api/cook/start":
        guard let v = body["version"] as? [String: Any], v["id"] is String else { throw bad("version must be the setup version to cook from") }
        try t.startCook(v)
    case "/api/cook/stop": t.stopCook()
    case "/api/alarm":
        guard let p = body["probe"] as? Int, [1, 2].contains(p) else { throw bad("probe must be 1 or 2") }
        let by = (body["by"] as? String).map { String($0.prefix(40)) }
        switch body["mode"] as? String {
        case "off": try t.setAlarm(p, mode: modeOff, temps: nil, by: by)
        case "target": try t.setAlarm(p, mode: modeTarget, temps: encode(try temp("high")) + [0, 0], by: by)
        case "range":
            let hi = encode(try temp("high")), lo = encode(try temp("low"))
            guard decode(lo[0], lo[1])! < decode(hi[0], hi[1])! else { throw bad("The low temperature must be below the high one") }
            try t.setAlarm(p, mode: modeRange, temps: hi + lo, by: by)
        case "restore":  // put back an alarm exactly as /api/state reported it
            let r = Array((body["raw"] as? String ?? "").utf8)
            let b = r.count == 10 ? stride(from: 0, to: 10, by: 2).compactMap { UInt8(String(decoding: r[$0..<$0 + 2], as: UTF8.self), radix: 16) } : []
            guard b.count == 5 else { throw bad("raw must be 5 bytes of hex") }
            try t.setAlarm(p, mode: b[0], temps: Array(b[1...]))
        default: throw bad("mode must be off, target or range")
        }
    default: throw Failure(status: 404, message: "Not found")
    }
    return t.state()
}

// Your phone's way in, saved by `./dashboard.sh phone`. Tailscale runs on this Mac, receives the phone's requests over the
// private network, and passes them to 127.0.0.1 with the login of whoever sent them. It removes any login they claim themselves.
struct PhoneAccess {
    let address: String, login: String
    static func load() -> PhoneAccess? {
        let d = UserDefaults.standard
        guard let a = d.string(forKey: "phoneAddress"), let l = d.string(forKey: "phoneLogin"), !a.isEmpty, !l.isEmpty else { return nil }
        return PhoneAccess(address: a, login: l)
    }
}
// Only pages served from here may use the server: this stops other websites from driving the thermometer.
func allowed(_ h: [String: String], _ phone: PhoneAccess?) -> Bool {
    // Anything that came through Tailscale needs the owner's login, even if it claims to be for 127.0.0.1.
    if h.keys.contains(where: { $0.hasPrefix("tailscale-") || $0.hasPrefix("x-forwarded-") }) {
        guard let phone else { return false }
        return h["host"] == phone.address && h["tailscale-user-login"] == phone.login && [nil, "https://\(phone.address)"].contains(h["origin"])
    }
    let hosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
    return hosts.contains(h["host"] ?? "") && (h["origin"].map { o in hosts.contains { "http://\($0)" == o } } ?? true)
}

final class Server {
    let t: Thermometer, push: Push, home: Home, listener: NWListener
    let net = DispatchQueue(label: "http", attributes: .concurrent)
    init(_ t: Thermometer, _ push: Push, _ home: Home) throws {
        self.t = t; self.push = push; self.home = home
        let p = NWParameters.tcp
        p.allowLocalEndpointReuse = true
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        listener = try NWListener(using: p)
        listener.stateUpdateHandler = { if case .failed(let e) = $0 { fatal("Port \(port) unavailable: \(e)") } }
        listener.newConnectionHandler = { [self] c in c.start(queue: net); read(c, Data()) }
        listener.start(queue: net)
    }
    private func read(_ c: NWConnection, _ sofar: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] chunk, _, ended, error in
            let data = sofar + (chunk ?? Data())
            guard error == nil, data.count < 65536 else { c.cancel(); return }
            guard let split = data.range(of: Data("\r\n\r\n".utf8)) else { if ended { c.cancel() } else { read(c, data) }; return }
            let lines = String(decoding: data[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            var headers: [String: String] = [:]
            for l in lines.dropFirst() {
                if let i = l.firstIndex(of: ":") { headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) }
            }
            let body = data[split.upperBound...]
            if body.count < Int(headers["content-length"] ?? "0") ?? 0 { if ended { c.cancel() } else { read(c, data) }; return }
            let (status, type, out) = respond(lines[0].components(separatedBy: " "), headers, Data(body))
            let head = "HTTP/1.1 \(status) X\r\nContent-Type: \(type)\r\nContent-Length: \(out.count)\r\nCache-Control: no-store\r\nX-Frame-Options: DENY\r\nConnection: close\r\n\r\n"
            c.send(content: Data(head.utf8) + out, contentContext: .finalMessage, completion: .contentProcessed { _ in c.cancel() })
        }
    }
    private func respond(_ line: [String], _ h: [String: String], _ body: Data) -> (Int, String, Data) {
        func reply(_ s: Int, _ o: Any) -> (Int, String, Data) { (s, "application/json", json(o)) }
        guard line.count == 3, allowed(h, .load()) else { return reply(403, ["error": "Forbidden"]) }
        let url = URLComponents(string: line[1]), path = url?.path ?? ""
        do {
            switch (line[0], path) {
            case ("GET", "/"): return (200, "text/html; charset=utf-8", page)
            case ("GET", "/sw.js"): return (200, "text/javascript", Data(serviceWorker.utf8))
            case ("GET", "/manifest.json"): return reply(200, manifest)
            case ("GET", "/api/alerts/key"): return reply(200, ["key": push.publicKey])
            case ("GET", "/api/state"): return reply(200, t.state())
            case ("GET", "/api/history"):
                return reply(200, t.historySince(Double(url?.queryItems?.first { $0.name == "since" }?.value ?? "") ?? 0))
            case ("GET", "/api/setups"): return reply(200, t.versions())
            case ("GET", "/api/cooks"): return reply(200, t.cooks())
            case ("GET", "/api/cook"): return (200, "application/json", try t.cook(url?.queryItems?.first { $0.name == "id" }?.value ?? ""))
            case ("POST", _):
                guard h["content-type"]?.hasPrefix("application/json") == true,
                      let o = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return reply(400, ["error": "Send a JSON object"]) }
                switch path {
                case "/api/alerts/on": try push.add(Phone(o), quiet: o["quiet"] as? Bool == true); return reply(200, t.state())
                case "/api/alerts/off": push.remove(o["endpoint"] as? String ?? ""); return reply(200, t.state())
                case "/api/home": return reply(200, try home.handle(o))
                default: return reply(200, try api(t, path, o))
                }
            default: return reply(404, ["error": "Not found"])
            }
        } catch let f as Failure { return reply(f.status, ["error": f.message]) }
        catch { return reply(500, ["error": "\(error)"]) }
    }
}

// MARK: Menu bar

final class Menu: NSObject, NSMenuDelegate {
    let t: Thermometer, item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    init(_ t: Thermometer) {
        self.t = t
        super.init()
        let menu = NSMenu()
        menu.delegate = self; menu.autoenablesItems = false
        item.menu = menu
        show()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.show() }
        RunLoop.main.add(timer, forMode: .common)
    }
    private func words() -> (connection: Connection, chosen: Bool, text: String) {
        let s = t.state(), connection = Connection(rawValue: s["connection"] as! String)!, problem = s["problem"] as! String
        let text: String
        switch connection {
        case .off: text = "off"
        case .connected: text = "connected to \(s["name"] as! String)"
        case .choosing: text = "choose your thermometer"
        case .connecting, .lost, .blocked: text = problem
        }
        return (connection, s["id"] as! String != "", "Bluetooth: " + text)
    }
    private func show() {  // solid while connected, outlined while looking, struck through while Bluetooth is unused
        let w = words(), image = NSImage(systemSymbolName: w.connection == .off ? "thermometer.medium.slash" : "thermometer.medium", accessibilityDescription: w.text)
        item.button?.image = image ?? NSImage(systemSymbolName: "thermometer", accessibilityDescription: w.text)
        item.button?.appearsDisabled = w.connection != .connected
        item.button?.toolTip = "ThermoScan. " + w.text
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        let w = words()
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self; i.isEnabled = action != nil
            menu.addItem(i)
        }
        add(w.text, nil)
        menu.addItem(.separator())
        if serving {
            add("Open Dashboard", #selector(openPage))
            if w.connection != .off { add("Disconnect", #selector(disconnect)) } else if w.chosen { add("Connect", #selector(connect)) }
            add(w.chosen ? "Choose a Different Thermometer…" : "Choose Thermometer…", #selector(choose))
            menu.addItem(.separator())
        }
        add("Quit ThermoScan", #selector(quit))
    }
    @objc func openPage() { NSWorkspace.shared.open(URL(string: "http://127.0.0.1:\(port)")!) }
    @objc func disconnect() { t.disconnect(); show() }
    @objc func connect() { try? t.connect(nil); show() }
    @objc func choose() { t.choose(); show(); openPage() }  // the page shows the list
    @objc func quit() { t.disconnectForQuit(); print("DONE"); exit(0) }
}
