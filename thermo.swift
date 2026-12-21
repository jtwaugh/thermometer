// ThermoPro TP920 over Bluetooth.
//   scan [N]            print N readings as JSON lines (default 5; 0 = until stopped)
//   scan serve PORT PAGE   keep a connection open and serve PAGE (an HTML file) on 127.0.0.1
import CoreBluetooth
import Foundation
import Network

setbuf(stdout, nil)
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

enum Cmd {
    static let handshake: UInt8 = 0x01, backlight: UInt8 = 0x02, units: UInt8 = 0x20, beeper: UInt8 = 0x21
    static let setAlarm: UInt8 = 0x23, getAlarm: UInt8 = 0x24, status: UInt8 = 0x26, snooze: UInt8 = 0x27
    static let temperature: UInt8 = 0x30, firmware: UInt8 = 0x41
}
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

// MARK: Bluetooth

final class Thermometer: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    let ble = DispatchQueue(label: "ble")   // CoreBluetooth callbacks
    let ops = DispatchQueue(label: "ops")   // one command at a time; blocks while waiting for a reply
    private let lock = NSLock()
    private var central: CBCentralManager!
    private var device: CBPeripheral?
    private var writer: CBCharacteristic?
    private var waiting: (match: ([UInt8]) -> Bool, reply: [UInt8]?, done: DispatchSemaphore)?
    private var lastSeen = Date()
    // Everything below is guarded by `lock`.
    private var ready = false, problem = CBCentralManager.authorization == .notDetermined
        ? "Waiting for you to allow ThermoScan to use Bluetooth" : "Waiting for Bluetooth. If macOS is asking about ThermoScan, click Allow", name = "", firmware = ""
    private var status: [UInt8] = [], alarms: [Int: [UInt8]] = [:]
    private var history: [Reading] = []
    var onReading: ((Reading, [UInt8]) -> Void)?

    func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    func start() {
        central = CBCentralManager(delegate: self, queue: ble)
        let timer = DispatchSource.makeTimerSource(queue: ble)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [self] in
            guard let device, Date().timeIntervalSince(lastSeen) > 20 else { return }
            central.cancelPeripheralConnection(device)
            if device.state != .connected { dropped("Lost contact with the thermometer") }
        }
        timer.resume(); watchdog = timer
        // Pick up changes made with the thermometer's own buttons.
        let poll = DispatchSource.makeTimerSource(queue: ops)
        poll.schedule(deadline: .now() + 15, repeating: 15)
        poll.setEventHandler { [self] in if sync({ ready }) { try? refresh() } }
        poll.resume(); poller = poll
    }
    private var watchdog: DispatchSourceTimer?, poller: DispatchSourceTimer?

    private func scan() {
        guard central.state == .poweredOn else { return }
        sync { problem = "Looking for the thermometer" }
        central.scanForPeripherals(withServices: [serviceID])
    }
    private func dropped(_ why: String) {
        device = nil; writer = nil
        sync { ready = false; problem = why }
        waiting?.done.signal(); waiting = nil
        if serving { scan() } else { fatal(why) }
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOn: scan()
        case .unauthorized: blocked("Bluetooth permission denied. Allow ThermoScan in System Settings > Privacy & Security > Bluetooth")
        case .poweredOff: blocked("Bluetooth is off")
        default: break
        }
    }
    private func blocked(_ why: String) {
        if !serving { fatal(why) }
        device = nil; writer = nil; waiting?.done.signal(); waiting = nil
        sync { ready = false; problem = why }
    }
    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        c.stopScan(); device = p; lastSeen = Date(); p.delegate = self; c.connect(p)
    }
    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) { lastSeen = Date(); p.discoverServices([serviceID]) }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) { dropped("Could not connect to the thermometer") }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) { dropped("The thermometer disconnected") }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        p.services?.forEach { p.discoverCharacteristics([writeID, notifyID], for: $0) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        writer = s.characteristics?.first { $0.uuid == writeID }
        s.characteristics?.filter { $0.uuid == notifyID }.forEach { p.setNotifyValue(true, for: $0) }
    }
    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard error == nil else { central.cancelPeripheralConnection(p); return }
        ops.async { [self] in
            do {
                _ = try request(Cmd.handshake, handshakeKey)
                let fw = try request(Cmd.firmware)
                try refresh()
                sync { firmware = hex(fw); name = p.name ?? "ThermoPro"; ready = true; problem = "" }
            } catch { ble.async { self.central.cancelPeripheralConnection(p) } }
        }
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        let b = [UInt8](ch.value ?? Data())
        guard b.count >= 3, b.count >= Int(b[1]) + 3 else { return }
        let end = Int(b[1]) + 2
        guard b[..<end].reduce(0, &+) == b[end] else { return }
        lastSeen = Date()
        let frame = Array(b[..<end]), d = Array(b[2..<end])
        if b[0] == Cmd.temperature, d.count >= 15 {
            // Six slots in the frame; the TP920 uses the 2nd for probe 1 and the 4th for probe 2.
            let r = Reading(time: Date().timeIntervalSince1970, battery: Int(d[0]), units: d[1] == on ? "C" : "F",
                            alarms: Int(d[2]), probes: [decode(d[5], d[6]), decode(d[9], d[10])])
            sync { history.append(r); if history.count > 30_000 { history.removeFirst(5_000) } }  // about 12 hours
            onReading?(r, b)
        } else if let w = waiting, w.match(frame) {
            waiting!.reply = d; w.done.signal()
        }
    }

    // Send a command and wait for the thermometer's own reply. Runs on `ops`.
    // `echo` is how many leading data bytes the reply must repeat (e.g. the probe number).
    @discardableResult
    func request(_ cmd: UInt8, _ data: [UInt8] = [], echo: Int = 0) throws -> [UInt8] {
        var frame = [cmd, UInt8(data.count)] + data
        frame.append(frame.reduce(0, &+))
        let done = DispatchSemaphore(value: 0)
        let sent: Bool = ble.sync {
            guard let device, let writer, device.state == .connected else { return false }
            waiting = ({ $0[0] == cmd && Array($0.dropFirst(2).prefix(echo)) == Array(data.prefix(echo)) }, nil, done)
            device.writeValue(Data(frame), for: writer, type: .withResponse)
            return true
        }
        guard sent else { throw Failure(status: 503, message: "The thermometer isn't connected") }
        _ = done.wait(timeout: .now() + 5)
        let reply: [UInt8]? = ble.sync { defer { waiting = nil }; return waiting?.reply }
        guard let reply else { throw Failure(status: 504, message: "The thermometer didn't answer") }
        return reply
    }
    func refresh() throws {
        let s = try request(Cmd.status)
        let a = try (1...2).map { try request(Cmd.getAlarm, [channel($0)], echo: 1) }
        guard s.count >= 3, a.allSatisfy({ $0.count == 6 }) else { throw Failure(status: 502, message: "Unexpected reply from the thermometer") }
        sync { status = s; alarms = [1: a[0], 2: a[1]] }
    }

    // MARK: Actions. Each setting is read back from the device; a mismatch is an error.

    func run(_ action: @escaping () throws -> Void) throws {
        try ops.sync {
            guard sync({ ready }) else { throw Failure(status: 503, message: "The thermometer isn't connected") }
            try action()
        }
    }
    private func setAndCheck(_ cmd: UInt8, _ value: UInt8, statusByte i: Int) throws {
        try request(cmd, [value])
        try refresh()
        guard sync({ status[i] }) == value else { throw Failure(status: 502, message: "The thermometer didn't keep the setting") }
    }
    func setUnits(_ v: UInt8) throws { try run { [self] in try setAndCheck(Cmd.units, v, statusByte: 0) } }
    func setBeeper(_ v: UInt8) throws { try run { [self] in try setAndCheck(Cmd.beeper, v, statusByte: 1) } }
    func backlight() throws { try run { [self] in try request(Cmd.backlight) } }
    func snooze() throws { try run { [self] in try request(Cmd.snooze) } }
    // `temps` nil keeps the temperatures already stored, so turning an alarm off doesn't lose them.
    func setAlarm(_ probe: Int, mode: UInt8, temps: [UInt8]?) throws {
        try run { [self] in
            let current = try request(Cmd.getAlarm, [channel(probe)], echo: 1)
            let want = [channel(probe), mode] + (temps ?? Array(current[2..<6]))
            try request(Cmd.setAlarm, want, echo: 1)
            try refresh()
            guard sync({ alarms[probe] }) == want else { throw Failure(status: 502, message: "The thermometer didn't keep the alarm") }
        }
    }

    // MARK: State for the dashboard

    func state() -> [String: Any] {
        sync {
            var o: [String: Any] = ["connected": ready, "problem": problem, "name": name, "firmware": firmware]
            if ready, status.count >= 3 {
                o["units"] = status[0] == on ? "C" : "F"
                o["beeper"] = status[1] == on
                o["alarms"] = alarms.sorted { $0.key < $1.key }.map { p, a -> [String: Any] in
                    let mode = [modeOff: "off", modeTarget: "target", modeRange: "range"][a[1]] ?? "other"
                    return ["probe": p, "mode": mode, "high": number(decode(a[2], a[3])),
                            "low": mode == "range" ? number(decode(a[4], a[5])) : NSNull(), "raw": hex(Array(a[1...]))]
                }
            }
            if let r = history.last {
                o["reading"] = ["time": r.time, "battery": r.battery, "units": r.units, "ringing": (1...2).filter { r.alarms >> (Int(channel($0)) - 1) & 1 == 1 }, "probes": r.probes.map(number)]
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
    case "/api/units":
        guard let u = body["units"] as? String, ["C", "F"].contains(u) else { throw bad("units must be C or F") }
        try t.setUnits(u == "C" ? on : off)
    case "/api/beeper":
        guard let n = body["on"] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw bad("on must be true or false") }
        try t.setBeeper(n.boolValue ? on : off)
    case "/api/backlight": try t.backlight()
    case "/api/snooze": try t.snooze()
    case "/api/alarm":
        guard let p = body["probe"] as? Int, [1, 2].contains(p) else { throw bad("probe must be 1 or 2") }
        switch body["mode"] as? String {
        case "off": try t.setAlarm(p, mode: modeOff, temps: nil)
        case "target": try t.setAlarm(p, mode: modeTarget, temps: encode(try temp("high")) + [0, 0])
        case "range":
            let hi = encode(try temp("high")), lo = encode(try temp("low"))
            guard decode(lo[0], lo[1])! < decode(hi[0], hi[1])! else { throw bad("The low temperature must be below the high one") }
            try t.setAlarm(p, mode: modeRange, temps: hi + lo)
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

final class Server {
    let t: Thermometer, listener: NWListener
    let net = DispatchQueue(label: "http", attributes: .concurrent)
    init(_ t: Thermometer) throws {
        self.t = t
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
        // Only pages served from here may use this: stops other websites from driving the thermometer.
        let hosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
        guard line.count == 3, hosts.contains(h["host"] ?? ""), h["origin"].map({ o in hosts.contains { "http://\($0)" == o } }) ?? true else {
            return reply(403, ["error": "Forbidden"])
        }
        let url = URLComponents(string: line[1]), path = url?.path ?? ""
        do {
            switch (line[0], path) {
            case ("GET", "/"): return (200, "text/html; charset=utf-8", page)
            case ("GET", "/api/state"): return reply(200, t.state())
            case ("GET", "/api/history"):
                return reply(200, t.historySince(Double(url?.queryItems?.first { $0.name == "since" }?.value ?? "") ?? 0))
            case ("POST", _):
                guard h["content-type"]?.hasPrefix("application/json") == true,
                      let o = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return reply(400, ["error": "Send a JSON object"]) }
                return reply(200, try api(t, path, o))
            default: return reply(404, ["error": "Not found"])
            }
        } catch let f as Failure { return reply(f.status, ["error": f.message]) }
        catch { return reply(500, ["error": "\(error)"]) }
    }
}

// MARK: Start

let thermometer = Thermometer()
var server: Server?
let awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Reading the thermometer")
if serving {
    do { server = try Server(thermometer) } catch { fatal("Could not start the server: \(error)") }
} else {
    var count = 0
    thermometer.onReading = { r, raw in
        func both(_ c: Double?) -> Any { c.map { ["c": number($0), "f": number($0 * 9 / 5 + 32)] } ?? NSNull() }
        emit(["type": "temperature", "time": ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: r.time)), "battery": r.battery,
              "display": r.units, "alarms": r.alarms, "probes": ["probe1": both(r.probes[0]), "probe2": both(r.probes[1])], "raw": hex(raw)])
        count += 1
        if wanted > 0 && count >= wanted { print("DONE"); exit(0) }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + 45) { if count == 0 { fatal("No thermometer found in 45s. Is it on, and is the dashboard (or the phone app) already connected to it?") } }
}
thermometer.start()
dispatchMain()
