// Records cooks, and stores the versions of your setups. The page makes the versions; this only keeps them.
//
// `CookState` decides what to write down, and like alerts.swift it reads no clock and touches no file: the state before,
// an event and the time go in; the state after and any new lines come out. `Shelf` puts those lines on disk.
import Foundation

let cookGap = 4 * 3600.0  // seconds without a plugged-in probe before a cook that nobody finished is over

enum CookEvent {
    case start(version: String)  // the whole version, as JSON, so that a cook never loses track of what it used
    case stop
    case reading([Double?])
    case targets([Int: Double])  // every target alarm now set, by probe, in °C
    case tick
}

// One line of a cook's file. Readings are arrays, because there are thousands: [time, probe 1, probe 2].
enum CookLine {
    case start(Double, version: String), targets(Double, [Int: Double]), reading(Double, [Double?]), end(Double)

    var text: String {
        switch self {
        case .start(let t, let version): return #"{"event":"start","time":\#(t),"version":\#(version)}"#
        case .targets(let t, let targets):
            return #"{"event":"targets","targets":{\#(targets.sorted { $0.key < $1.key }.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ","))},"time":\#(t)}"#
        case .reading(let t, let probes): return "[" + ([String(t)] + probes.map { $0.map { String($0) } ?? "null" }).joined(separator: ",") + "]"
        case .end(let t): return #"{"event":"end","time":\#(t)}"#
        }
    }
    init?(_ text: String) {
        let o = try? JSONSerialization.jsonObject(with: Data(text.utf8))
        if let r = o as? [Any], let t = r.first as? Double { self = .reading(t, r.dropFirst().map { $0 as? Double }); return }
        guard let d = o as? [String: Any], let t = d["time"] as? Double else { return nil }
        switch d["event"] as? String {
        case "start": self = .start(t, version: String(decoding: json(d["version"] as? [String: Any] ?? [:]), as: UTF8.self))
        case "targets":
            let pairs = (d["targets"] as? [String: Double] ?? [:]).compactMap { k, v in Int(k).map { ($0, v) } }
            self = .targets(t, Dictionary(pairs) { $1 })
        case "end": self = .end(t)
        default: return nil
        }
    }
    var time: Double {
        switch self { case .start(let t, _), .targets(let t, _), .reading(let t, _), .end(let t): return t }
    }
}

struct CookState {
    private(set) var started: Double?  // nil while nothing is being recorded
    private var targets: [Int: Double] = [:], last = 0.0

    init() {}
    init(resuming lines: [CookLine]) {  // after the app was quit, or the Mac restarted, during a cook
        for line in lines {
            switch line {
            case .start(let t, _): started = t; last = t
            case .targets(_, let new): targets = new
            case .reading(let t, let probes): if probes.contains(where: { $0 != nil }) { last = t }
            case .end: started = nil
            }
        }
    }
    func after(_ event: CookEvent, at now: Double) -> (state: CookState, lines: [CookLine]) {
        var s = self, new: [CookLine] = []
        if s.started != nil, now - s.last > cookGap { s.started = nil; new.append(.end(s.last)) }
        switch event {
        case .start(let version):
            guard s.started == nil else { break }
            s.started = now; s.last = now
            new += [.start(now, version: version), .targets(now, s.targets)]
        case .stop:
            if s.started != nil { s.started = nil; new.append(.end(now)) }
        case .reading(let probes):
            guard s.started != nil else { break }
            if probes.contains(where: { $0 != nil }) { s.last = now }
            new.append(.reading(now, probes))
        case .targets(let targets):
            if s.targets != targets, s.started != nil { new.append(.targets(now, targets)) }
            s.targets = targets
        case .tick: break
        }
        return (s, new)
    }
}

// MARK: On disk

// A file that only grows, one line at a time. A line cut short by a crash or a full disk is dropped, never built upon.
private final class Log {
    let lines: [String]  // what it held when it was opened
    private let file: FileHandle
    private var end: UInt64, unsaved = Data()

    init(_ url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) { try Data().write(to: url) }
        file = try FileHandle(forUpdating: url)
        let whole = wholeLines(try file.readToEnd() ?? Data())
        end = UInt64(whole.count)
        lines = String(decoding: whole, as: UTF8.self).split(separator: "\n").map(String.init)
    }
    deinit { try? file.close() }
    // With `keep`, a line that couldn't be written goes in with the next one.
    func add(_ text: String, keep: Bool) throws {
        unsaved += Data((text + "\n").utf8)
        defer { if !keep { unsaved = Data() } }
        try file.truncate(atOffset: end)
        try file.write(contentsOf: unsaved)
        end += UInt64(unsaved.count); unsaved = Data()
    }
}
private func wholeLines(_ d: Data) -> Data { d.lastIndex(of: 10).map { Data(d[...$0]) } ?? Data() }

struct AIAlarm: Codable { let app: String, raw: String }  // which app set an alarm, and the alarm it set

// Thermometer calls this with its lock held, apart from `cooks` and `cook`, which only read files.
final class Shelf {
    static let home = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ThermoScan")
    private(set) var versions: [[String: Any]]  // oldest first
    private(set) var current: (id: String, version: Any)?, saved = true  // the cook being recorded, and whether all of it is on disk
    // By probe. Kept on disk because the thermometer keeps its alarms while the app is closed.
    var aiAlarms: [Int: AIAlarm] { didSet { if !(oldValue.isEmpty && aiAlarms.isEmpty) { try? JSONEncoder().encode(aiAlarms).write(to: aiFile, options: .atomic) } } }
    private let cooksFolder: URL, setups: Log, aiFile: URL
    private var log: Log?

    init(_ folder: URL) throws {
        cooksFolder = folder.appendingPathComponent("cooks")
        try FileManager.default.createDirectory(at: cooksFolder, withIntermediateDirectories: true)
        aiFile = folder.appendingPathComponent("ai-alarms.json")
        aiAlarms = (try? JSONDecoder().decode([Int: AIAlarm].self, from: Data(contentsOf: aiFile))) ?? [:]
        setups = try Log(folder.appendingPathComponent("setups.jsonl"))
        versions = setups.lines.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }.sorted(by: Shelf.older)
    }
    // By when they were made, because versions from an AI app can arrive late.
    private static func older(_ a: [String: Any], _ b: [String: Any]) -> Bool { (a["made"] as? Double ?? 0) < (b["made"] as? Double ?? 0) }
    private func file(_ id: String) -> URL { cooksFolder.appendingPathComponent(id + ".jsonl") }

    // A version never changes once it's here.
    func save(_ version: [String: Any]) throws {
        guard let id = version["id"] as? String, UUID(uuidString: id) != nil, let setup = version["setup"] as? String, UUID(uuidString: setup) != nil else {
            throw Failure(status: 400, message: "A version needs an id and a setup")
        }
        guard !versions.contains(where: { $0["id"] as? String == id }) else { throw Failure(status: 409, message: "That version is already saved, and versions never change") }
        do { try setups.add(String(decoding: json(version), as: UTF8.self), keep: false) }
        catch { throw Failure(status: 500, message: "The setup couldn't be saved. Check the free space on your Mac") }
        versions.append(version); versions.sort(by: Shelf.older)
    }

    func resume() -> CookState {
        guard let c = cooks().first, c["ended"] as? Bool == false, let id = c["id"] as? String, let log = try? Log(file(id)) else { return CookState() }
        self.log = log; current = (id, c["version"]!)
        return CookState(resuming: log.lines.compactMap(CookLine.init))
    }
    func begin(_ version: [String: Any]) throws {
        let id = UUID().uuidString
        do { log = try Log(file(id)) } catch { throw Failure(status: 500, message: "The cook couldn't be saved. Check the free space on your Mac") }
        current = (id, version); saved = true
    }
    func write(_ lines: [CookLine]) {
        for line in lines {
            do { try log?.add(line.text, keep: true); saved = true } catch { saved = false }
            if case .end = line { log = nil; current = nil }
        }
    }

    // Newest first. Reads only the ends of each file, because a long cook is about a megabyte.
    func cooks() -> [[String: Any]] {
        let files = (try? FileManager.default.contentsOfDirectory(at: cooksFolder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { url -> (Double, [String: Any])? in
            guard url.pathExtension == "jsonl", let f = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? f.close() }
            func lines(_ d: Data?) -> [CookLine?] { String(decoding: wholeLines(d ?? Data()), as: UTF8.self).split(separator: "\n").map { CookLine(String($0)) } }
            guard case .start(let start, let version)?? = lines(try? f.read(upToCount: 70_000)).first, let size = try? f.seekToEnd() else { return nil }
            try? f.seek(toOffset: size > 400 ? size - 400 : 0)
            let last = lines(try? f.readToEnd()).last ?? nil
            var ended = false
            if case .end? = last { ended = true }
            return (start, ["id": url.deletingPathExtension().lastPathComponent, "start": start, "last": last?.time ?? start, "ended": ended,
                            "version": (try? JSONSerialization.jsonObject(with: Data(version.utf8))) ?? [:]])
        }.sorted { $0.0 > $1.0 }.map(\.1)
    }
    // Everything recorded, as a JSON array of the file's lines.
    func cook(_ id: String) throws -> Data {
        guard UUID(uuidString: id) != nil, let d = try? Data(contentsOf: file(id)) else { throw Failure(status: 404, message: "That cook isn't here") }
        return Data("[".utf8) + Data(wholeLines(d).dropLast().map { $0 == 10 ? 44 : $0 }) + Data("]".utf8)
    }
}
