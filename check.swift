// `scan check`: tests the Mac app without Bluetooth, using a fake thermometer and a fake clock. build.sh runs it.
// Only the radio and the clock are fake. The commands, the settings, the alerts and /api are the app's own code.
import Foundation

// MARK: Fakes

// Time moves only when `advance` moves it, and everything due happens before it moves again, so runs are repeatable.
final class FakeClock: Clock {
    let began = 1_800_000_000.0
    private(set) lazy var now = began
    private var timers: [(next: Double, every: Double, queue: DispatchQueue, job: () -> Void)] = []
    var settle: () -> Void = {}  // finish whatever is queued on the app's own queues
    var flush: () -> Void = {}   // deliver what the fake thermometer has sent

    func every(_ seconds: Double, on queue: DispatchQueue, _ job: @escaping () -> Void) { timers.append((now + seconds, seconds, queue, job)) }
    func wait(for done: DispatchSemaphore, _ seconds: Double) { flush(); _ = done.wait(timeout: .now()) }  // no answer yet means none is coming
    func advance(_ seconds: Double) {
        let end = now + seconds
        settle()
        while let i = timers.indices.min(by: { timers[$0].next < timers[$1].next }), timers[i].next <= end {
            now = timers[i].next
            timers[i].next += timers[i].every
            timers[i].queue.sync(execute: timers[i].job)
            settle()
        }
        now = end
    }
}

// A TP920, plus the Bluetooth around it and a neighbour's thermometer that is always nearby.
final class FakeThermometer: Radio {
    let id = UUID(), neighbour = UUID(), clock: FakeClock
    var bluetoothOn = true { didSet { queue?.sync { heard(bluetoothOn ? .on : .blocked("Bluetooth is off")); if !bluetoothOn { joined = nil } } } }
    var inRange = true, battery: UInt8 = 80
    var temps: (Double) -> [Double?] = { _ in [20, nil] }  // given the time now
    private(set) var connects: [UUID] = []
    private var status = [on, on, 0], alarms: [UInt8: [UInt8]] = [2: [2, 0, 0, 0, 0, 0], 4: [4, 0, 0, 0, 0, 0]]
    private var queue: DispatchQueue?, heard: (RadioEvent) -> Void = { _ in }, scanning = false, joined: UUID?, open = false

    init(_ clock: FakeClock) { self.clock = clock }
    func start(on queue: DispatchQueue, _ heard: @escaping (RadioEvent) -> Void) {
        self.heard = heard
        if self.queue == nil { self.queue = queue; clock.every(2, on: queue) { [self] in beat() } }
        heard(bluetoothOn ? .on : .blocked("Bluetooth is off"))
    }
    func scan(repeating: Bool) { scanning = true }
    func connect(_ id: UUID) {
        connects.append(id); scanning = false; joined = id; open = false
    }
    func hangUp() -> Bool {
        guard joined != nil, open else { return false }
        open = false
        later { [self] in joined = nil; heard(.closed("The thermometer disconnected")) }
        return true
    }
    func letGo() { scanning = false; joined = nil; open = false }
    func send(_ cmd: Cmd, _ data: [UInt8]) -> Bool {
        guard open else { return false }
        guard inRange else { return true }  // sent, but nobody heard it
        var reply: [UInt8] = [1]
        switch cmd {
        case .units: status[0] = data[0]
        case .beeper: status[1] = data[0]
        case .setAlarm: alarms[data[0]] = data; reply = data
        case .getAlarm: reply = alarms[data[0]]!
        case .status: reply = status
        case .handshake, .backlight, .snooze, .firmware: break
        }
        later { [self] in heard(.bytes(packet(cmd.rawValue, reply))) }
        return true
    }
    private func later(_ job: @escaping () -> Void) { queue!.async(execute: job) }
    private func beat() {  // every two seconds
        guard bluetoothOn else { return }
        if scanning {
            heard(.found(neighbour, name: "TP920", signal: -50))
            if inRange, scanning { heard(.found(id, name: "TP920", signal: -60)) }
        } else if inRange, joined == id, !open {
            open = true; heard(.linked); heard(.opened(name: "TP920"))
        } else if inRange, open {
            var d = [UInt8](repeating: 0, count: 15)
            d[0] = battery; d[1] = status[0]
            for (i, t) in temps(clock.now).prefix(2).enumerated() { (d[5 + 4 * i], d[6 + 4 * i]) = t.map { let b = encode($0); return (b[0], b[1]) } ?? (0xff, 0xff) }
            heard(.bytes(packet(temperatureFrame, d)))
        }
    }
}

// The app with the fakes in place of the Mac's own radio and clock. Nothing is read from or saved to your settings.
final class World {
    let clock = FakeClock(), radio: FakeThermometer, t: Thermometer
    init(chosen: Bool, folder: URL? = nil) {
        radio = FakeThermometer(clock)
        t = Thermometer(radio: radio, clock: clock, choice: Choice(mine: chosen ? radio.id : nil, mode: chosen ? .auto : .off),
                        name: "", keepTrying: true, shelf: folder.map { try! Shelf($0) }) { _, _ in }
        clock.flush = { [unowned t] in t.ble.sync {} }
        clock.settle = { [unowned t] in for _ in 0..<3 { t.ble.sync {}; t.ops.sync {} }; t.ble.sync {} }
        t.start()
        clock.advance(0)
    }
    var connection: String { t.state()["connection"] as! String }
    var alerts: [String] {  // such as "11h target 1"
        (t.state()["alerts"] as! [[String: Any]]).map { a in
            "\(Int(((a["time"] as! Double) - clock.began) / 3600))h \(a["kind"]!)" + ((a["probe"] as? Int).map { " \($0)" } ?? "")
        }
    }
    func post(_ path: String, _ body: [String: Any] = [:]) -> Int {
        do { _ = try api(t, "/api/" + path, body); clock.settle(); return 200 } catch { return (error as? Failure)?.status ?? 500 }
    }
}

// MARK: Checks

// Three runs: the connection states, a long cook recorded across a restart, and the alert rules the cook doesn't reach.
func check() -> Never {
    var failed = false
    func expect<T: Equatable>(_ what: String, _ got: T, _ want: T) {
        print(got == want ? "pass " : "FAIL ", what); if got != want { failed = true; print("      got \(got)\n      not \(want)") }
    }

    var w = World(chosen: false), seen = [w.connection]
    func then(_ seconds: Double, _ act: () -> Void) { act(); w.clock.advance(seconds); seen.append(w.connection) }
    expect("refuses unknown requests and unlisted thermometers", [w.post("raw", ["cmd": 0x30]), w.post("connect", ["id": "nonsense"]), w.post("connect", ["id": w.radio.id.uuidString])], [404, 400, 409])
    then(10) { _ = w.post("choose") }
    then(60) { w.radio.inRange = false; _ = w.post("connect", ["id": w.radio.id.uuidString]) }
    then(10) { w.radio.inRange = true }
    then(40) { w.radio.inRange = false }
    then(10) { w.radio.bluetoothOn = false }
    then(10) { w.radio.bluetoothOn = true; w.radio.inRange = true }
    then(600) { _ = w.post("disconnect") }
    expect("goes through every connection state, and Disconnect stays disconnected", seen, ["off", "choosing", "connecting", "connected", "lost", "blocked", "connected", "off"])
    expect("connects only to the chosen thermometer", Set(w.radio.connects), [w.radio.id])
    expect("has only the nine known commands", Cmd.allCases.map(\.rawValue), [0x01, 0x02, 0x20, 0x21, 0x23, 0x24, 0x26, 0x27, 0x41])

    // 12 hours. Probe 1 climbs to its target with a wobble. Contact drops hourly: for 45 seconds, but ten minutes at hour 3.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("thermoscan-check-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    w = World(chosen: true, folder: folder)
    let start = w.clock.now
    w.radio.temps = { now in [5 + 90 * min((now - start) / 41_400, 1) + 0.4 * sin(now / 7), 110] }
    w.clock.advance(10)
    _ = w.post("alarm", ["probe": 1, "mode": "target", "high": 93])
    let setup = UUID().uuidString, versions = [1, 2].map { ["id": UUID().uuidString, "setup": setup, "notes": "version \($0)"] }
    // An AI app sets the other probe's alarm, and the dashboard says so until someone else changes it.
    var ai = MCP { path, body in try body.map { try api(w.t, path, $0) } ?? w.t.state() }
    func ask(_ method: String, _ params: [String: Any]) -> [String: Any] { ai.answer(String(decoding: json(["id": 1, "method": method, "params": params]), as: UTF8.self))?["result"] as? [String: Any] ?? [:] }
    func setBy() -> String { ((w.t.state()["alarms"] as? [[String: Any]])?[1]["by"] as? String) ?? "nobody" }
    _ = ask("initialize", ["clientInfo": ["name": "claude"]])
    let told = ((ask("tools/call", ["name": "set_alarm", "arguments": ["probe": 2, "mode": "range", "high_c": 135, "low_c": 100]])["content"] as? [[String: Any]])?[0]["text"] as? String) ?? ""
    let answered = (try? JSONSerialization.jsonObject(with: Data(told.utf8))) as? [String: Any], aiSet = setBy()
    let lit = ask("tools/call", ["name": "light_screen"])["isError"] as? Bool == false
    _ = w.post("alarm", ["probe": 2, "mode": "off"])
    expect("an AI app lights the screen, sets an alarm, hears the reading's age, and is named until the alarm changes", ["\(lit)", aiSet, setBy(), "\(answered?["reading_age_seconds"] ?? "no age")", "\(answered?["error"] ?? "no error")"], ["true", "claude", "nobody", "0", "no error"])
    expect("saves versions, never changes one, and starts one cook", versions.map { w.post("setups", $0) } + [w.post("setups", versions[0]), w.post("cook/start", ["version": versions[1]]), w.post("cook/start", ["version": versions[0]])], [200, 200, 409, 200, 409])
    for h in 1...11 {
        w.clock.advance(start + Double(h) * 3600 - w.clock.now)
        w.radio.inRange = false; w.clock.advance(h == 3 ? 600 : 45); w.radio.inRange = true
        if h == 9 { w.radio.battery = 18 }
    }
    w.clock.advance(3000)
    expect("a 12-hour cook sends each alert once, and keeps the Mac awake", w.alerts + ["awake \(w.t.mustStayAwake)"], ["3h lostContact", "9h lowBattery", "10h early 1", "11h target 1", "awake true"])

    // Quit during the cook and open again: the versions are there, and the same cook carries on.
    func recorded() -> [CookLine] {
        let id = w.t.cooks().first?["id"] as? String ?? ""
        return ((try? JSONSerialization.jsonObject(with: w.t.cook(id))) as? [Any] ?? []).compactMap { CookLine(String(decoding: json($0), as: UTF8.self)) }
    }
    let before = recorded(), quitAt = w.clock.now
    w = World(chosen: true, folder: folder)
    w.clock.advance(quitAt + 60 - w.clock.now)  // the thermometer reads 20 °C from here, with no alarm
    _ = w.post("cook/stop")
    let after = recorded(), cooks = w.t.cooks()
    expect("quitting the app keeps the versions and the cook", w.t.versions().compactMap { $0["id"] as? String } + cooks.compactMap { ($0["version"] as? [String: Any])?["id"] as? String } + ["ended \(cooks[0]["ended"]!)"], versions.map { $0["id"]! } + [versions[1]["id"]!, "ended true"])
    let targets = after.compactMap { line -> [Int: Double]? in if case .targets(_, let t) = line { return t } else { return nil } }
    expect("records every reading and each change of target", [before.count > 20_000, after.count > before.count + 20, targets == [[1: 93], [:]]], [true, true, true])

    func alerts(_ events: [AlertEvent]) -> [Alert.Kind] {
        var s = AlertState(), out: [Alert.Kind] = []
        for (i, e) in events.enumerated() { let r = s.after(e, at: Double(i) * 60); s = r.state; out += r.alerts.map(\.kind) }
        return out
    }
    expect("alerts again for the next thing you cook", alerts([.targets([1: 60])] + [61, 20, 61].map { .reading(probes: [$0, nil], battery: 80) }), [.target, .target])
    expect("Disconnect is not lost contact", alerts([.connected, .lost, .off, .off, .off].map { .tick($0) }), [])

    // The example in RFC 8291, appendix A. A phone drops a wrongly encrypted alert without telling anyone.
    let sealed = try? encrypt(Data("When I grow up, I want to be a watermelon".utf8),
        key: unbase64url("BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4")!, auth: unbase64url("BTBZMqHH6r4Tts7J_aSIgg")!,
        mine: .init(rawRepresentation: unbase64url("yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw")!), salt: unbase64url("DGv6ra1nlYgDCS1FRnbzlw")!)
    expect("encrypts alerts the way phones expect", sealed.map(base64url), "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN")

    let phone = PhoneAccess(address: "mac.example.ts.net", login: "me@example.com"), mac = "127.0.0.1:\(port)"
    let aiFolder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    w = World(chosen: true, folder: aiFolder); w.clock.advance(10)
    func asked(_ path: String, _ body: [String: Any], _ control: Bool) -> Bool {  // as an AI app on the internet would
        let hush = DispatchQueue(label: "ai"), done = DispatchSemaphore(value: 0); var error = ""
        hush.async { error = Home.perform(w.t, path, body, control: control); done.signal() }
        done.wait(); w.clock.settle(); return error.isEmpty
    }
    let alarm: [String: Any] = ["probe": 1, "mode": "target", "high": 60]
    expect("AI apps can light the screen, but change alarms only if allowed, and nothing else", [asked("backlight", [:], false), asked("alarm", alarm, false), asked("alarm", alarm, true), asked("beeper", ["on": false], true)], [true, false, true, false])
    let plan: [String: Any] = ["version": ["id": UUID().uuidString, "alarms": [["mode": "target", "high": 93], ["mode": "off"]]], "by": "Test"]
    let cooked = [asked("cook", plan, false), asked("cook", plan, true), asked("cook", plan, true)]
    expect("AI apps can start a cook only if allowed, and not over another", cooked + [w.t.state()["cook"] != nil, ((w.t.state()["alarms"] as! [[String: Any]])[0]["high"] as? Double) == 93], [false, true, false, true, true])
    try? FileManager.default.removeItem(at: aiFolder)
    func via(_ host: String, _ login: String?) -> [String: String] { ["host": host, "x-forwarded-for": "100.64.0.2", "tailscale-user-login": login].compactMapValues { $0 } }
    expect("lets in this Mac and the owner's phone, and nobody else", [
        allowed(["host": mac], phone), allowed(via(phone.address, phone.login), phone),
        allowed(via(phone.address, "you@example.com"), phone), allowed(via(phone.address, nil), phone), allowed(via(mac, "you@example.com"), phone),
        allowed(via(phone.address, phone.login).merging(["origin": "https://evil.example"]) { $1 }, phone), allowed(via(phone.address, phone.login), nil),
    ], [true, true, false, false, false, false, false])
    exit(failed ? 1 : 0)
}
