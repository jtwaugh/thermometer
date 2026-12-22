// AI apps on the internet: sends this Mac's readings to the website, which AI apps such as Muse can sign in to (home.mjs).
//
// Off until you turn it on under AI apps on the Mac's page. The Mac only ever calls out: nothing can connect to it. Each
// answer may carry one request from an AI app, and `perform` is everything that such a request can do. Your setups go there,
// and versions that AI apps saved come back, only while you turn that on too.
import Foundation

final class Home {
    static let site = UserDefaults.standard.string(forKey: "site") ?? "https://thermometer.jtwaugh.com"
    private let t: Thermometer, store: UserDefaults, queue = DispatchQueue(label: "home")
    private let lock = NSLock()   // one call at a time, so that nothing is sent after the readings are deleted
    private let state = NSLock()  // guards everything below
    private var me: [String: Any]?, control = false, setups = false, told: String?, problem = ""
    private var next = Date.distantPast, sent = 0.0, did: [String: Any]?, synced = ""  // only used on `queue`
    private let session: URLSession = { let c = URLSessionConfiguration.ephemeral; c.timeoutIntervalForRequest = 15; return URLSession(configuration: c) }()

    init(_ t: Thermometer, store: UserDefaults = .standard) {
        self.t = t; self.store = store
        if let d = store.data(forKey: "home"), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { me = o["me"] as? [String: Any]; control = o["control"] as? Bool == true; setups = o["setups"] as? Bool == true }
        beat()
    }
    private func keep(_ new: [String: Any]?, control c: Bool, setups s: Bool) {
        state.withLock { me = new; control = c; setups = s; if new == nil { told = nil; problem = "" } }
        store.set(new.map { json(["me": $0, "control": c, "setups": s]) }, forKey: "home")
    }
    private func call(_ what: String, _ more: [String: Any]) throws -> [String: Any] {
        var r = URLRequest(url: URL(string: Home.site + "/api/home")!)
        r.httpMethod = "POST"; r.httpBody = json(more.merging(["do": what]) { $1 })
        r.setValue("application/json", forHTTPHeaderField: "Content-Type"); r.setValue("ThermoScan", forHTTPHeaderField: "User-Agent")
        let done = DispatchSemaphore(value: 0)
        var status = 0, body = Data()
        session.dataTask(with: r) { d, response, _ in status = (response as? HTTPURLResponse)?.statusCode ?? 0; body = d ?? Data(); done.signal() }.resume()
        done.wait()
        let o = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        guard status != 0 else { throw Failure(status: 502, message: "The service for AI apps can’t be reached. Check the Mac’s internet connection") }
        guard status == 200, let o else { throw Failure(status: status == 200 ? 502 : status, message: o?["error"] as? String ?? "The service for AI apps isn’t working right now") }
        return o
    }

    // MARK: The Mac's page, at /api/home. It never sees the key.
    func handle(_ b: [String: Any]) throws -> [String: Any] {
        guard let what = b["do"] as? String, ["start", "list", "rename", "pair", "control", "setups", "remove", "stop"].contains(what) else { throw Failure(status: 400, message: "Not supported on the Mac") }
        lock.lock(); defer { lock.unlock() }
        let (mine, allowed, shared) = state.withLock { (me, control, setups) }
        if mine == nil, what == "list" { return ["site": Home.site] }
        if mine != nil, what == "start" { throw Failure(status: 409, message: "AI apps are already on") }
        if mine == nil, what != "start" { throw Failure(status: 410, message: "AI apps are off") }
        // Before asking, so that turning it off works here even if the website can't be reached.
        if what == "control", b["on"] as? Bool != true { keep(mine, control: false, setups: shared) }
        if what == "setups", b["on"] as? Bool != true { keep(mine, control: allowed, setups: false) }
        var o: [String: Any]
        do { o = try call(what, b.merging(mine.map { ["me": $0] } ?? [:]) { $1 }) }
        catch let f as Failure where f.status == 410 { keep(nil, control: false, setups: false); throw f }
        if what == "stop" { keep(nil, control: false, setups: false); return ["site": Home.site] }
        if what == "start" { keep(o["me"] as? [String: Any], control: false, setups: false); queue.async { [self] in next = .distantPast; sent = 0; did = nil } }
        // Only you can turn these on, and only here. The website can only turn them off.
        if ["control", "setups", "list"].contains(what) {
            keep(mine, control: (what == "control" ? b["on"] as? Bool == true : allowed) && o["control"] as? Bool == true, setups: (what == "setups" ? b["on"] as? Bool == true : shared) && o["setups"] is [String: Any])
            if what == "setups" { queue.async { [self] in next = .distantPast; synced = "" } }
        }
        o["me"] = nil; o["site"] = Home.site
        state.withLock { o["told"] = told ?? NSNull(); o["problem"] = problem }
        return o
    }

    // MARK: Sending
    private func beat() {
        queue.asyncAfter(deadline: .now() + 1) { [self] in
            if state.withLock({ me != nil }) { while push() {} }
            beat()
        }
    }
    // Sends what's new, if it's time to. Returns true if there is more to send at once.
    private func push() -> Bool {
        let s = t.state(), connection = s["connection"] as! String
        guard Date() >= next || connection != state.withLock({ told ?? connection }) else { return false }
        var readings: [[Any]] = []
        for r in t.historySince(max(sent, Date().timeIntervalSince1970 - 43200)) where readings.count < 1000 && (r[0] as! Double) - (readings.last?[0] as? Double ?? sent) >= 29 { readings.append(r) }
        let only = s.filter { ["connection", "name", "id", "units", "beeper", "alarms", "reading"].contains($0.key) }
        var body: [String: Any] = ["state": only, "readings": readings, "mac": true]
        if let did { body["did"] = did }
        next = Date() + (connection == "connected" ? 10 : 15)  // often enough even when idle, because an app may ask to connect
        var asked: [String: Any] = [:]
        do {
            lock.lock(); defer { lock.unlock() }
            guard let mine = state.withLock({ me }) else { return false }
            body["me"] = mine
            let o = try call("push", body)
            if let last = readings.last { sent = last[0] as! Double }
            state.withLock { told = connection; problem = "" }
            if o["ask"] == nil { sync(mine, o["setups"] as? [String: Any]) }
            guard let ask = o["ask"] as? [String: Any], let id = ask["id"] as? String, id != did?["id"] as? String else { if readings.count == 1000 { next = .distantPast }; return readings.count == 1000 }
            did = ["id": id]
            asked = ask
        } catch let f as Failure {
            if f.status == 410 { keep(nil, control: false, setups: false) } else { state.withLock { told = connection; problem = f.message }; next = Date() + 30 }
            return false
        } catch { return false }
        // Without the lock, because this can take a while.
        did!["error"] = Home.perform(t, asked["path"] as? String ?? "", asked["body"] as? [String: Any] ?? [:], control: state.withLock { control })
        next = .distantPast
        return true
    }

    // Gives the website the versions it lacks, and saves the ones that this Mac lacks, such as an AI app's. `lock` is held.
    // If it fails, the next push tries again.
    private func sync(_ mine: [String: Any], _ there: [String: Any]?) {
        guard state.withLock({ setups }), let n = there?["n"] as? Int else { synced = ""; return }
        var have = Dictionary(t.versions().compactMap { v in (v["id"] as? String).map { ($0, v) } }) { a, _ in a }, given = Set<String>(), batch: [[String: Any]] = []
        guard synced != "\(have.count),\(n)" else { return }
        while true {
            guard let o = try? call("sync", ["me": mine, "have": Array(have.keys), "versions": batch]) else { return }
            var fresh = false, size = 0
            for v in o["versions"] as? [[String: Any]] ?? [] {
                guard let id = v["id"] as? String, have[id] == nil else { continue }
                do { try t.saveVersion(v) } catch { return }
                have[id] = v; fresh = true
            }
            batch = []
            for id in o["want"] as? [String] ?? [] where !given.contains(id) {
                guard let v = have[id] else { continue }
                size += json(v).count
                if !batch.isEmpty, batch.count == 20 || size > 30000 { break }
                batch.append(v); given.insert(id)
            }
            if batch.isEmpty, !fresh { synced = "\(have.count),\(o["n"] as? Int ?? 0)"; return }
        }
    }

    // MARK: What an AI app can ask for
    // Returns what went wrong, or "". Alarms need the owner's say-so, which is kept on this Mac too.
    static func perform(_ t: Thermometer, _ path: String, _ body: [String: Any], control: Bool) -> String {
        do {
            switch path {
            case "backlight": _ = try api(t, "/api/backlight", [:])
            case "alarm", "snooze":
                guard control else { return "AI apps aren’t allowed to change alarms on this Mac" }
                guard path == "snooze" || ["off", "target", "range"].contains(body["mode"] as? String) else { return "That isn’t supported" }
                _ = try api(t, "/api/" + path, body)
            case "cook":
                guard control else { return "AI apps aren’t allowed to change alarms on this Mac" }
                guard let version = body["version"] as? [String: Any], let alarms = version["alarms"] as? [[String: Any]], alarms.count == 2,
                      alarms.allSatisfy({ ["off", "target", "range"].contains($0["mode"] as? String) }) else { return "That isn’t supported" }
                guard t.state()["cook"] == nil else { return "A cook is already being recorded. The user can finish it under “Setups and cooks”" }
                for (i, a) in alarms.enumerated() {
                    do { _ = try api(t, "/api/alarm", a.merging(["probe": i + 1, "by": body["by"] ?? NSNull()]) { $1 }) }
                    catch let f as Failure { return "Probe \(i + 1)’s alarm wasn’t set\(i > 0 ? ", but probe 1’s was" : ""). \(f.message)" }
                }
                do { _ = try api(t, "/api/cook/start", ["version": version]) } catch let f as Failure { return "The alarms are set, but the cook isn’t being recorded. \(f.message)" }
            case "connect": try connect(t, (body["which"] as? String ?? "").trimmingCharacters(in: .whitespaces).lowercased())
            default: return "The Mac app can’t do that"
            }
            return ""
        } catch { return (error as? Failure)?.message ?? "\(error)" }
    }
    // Goes back to the thermometer the user chose before, or lists what's nearby. It never picks one: even a single
    // thermometer in range could be a neighbour's.
    private static func connect(_ t: Thermometer, _ which: String) throws {
        func now(_ key: String) -> String { t.state()[key] as? String ?? "" }
        func connected(within seconds: Double) -> Bool {
            let end = Date() + seconds
            while Date() < end { if now("connection") == "connected" { return true }; Thread.sleep(forTimeInterval: 0.25) }
            return false
        }
        let before = now("connection"), chosen = now("id") != ""
        if before == "connected" { if which.isEmpty { return }; throw Failure(status: 409, message: "The Mac is already connected to \(now("name")). The user can choose another on the Mac’s page") }
        if before == "blocked" { throw Failure(status: 409, message: now("problem")) }
        if which.isEmpty, chosen {
            try t.connect(nil)
            if connected(within: 15) { return }
            throw Failure(status: 504, message: "The Mac is looking for the thermometer the user chose before, and will connect when it finds it. It may be off, out of range, or connected to a phone")
        }
        if t.state()["cook"] != nil { throw Failure(status: 409, message: "A cook is being recorded with another thermometer") }
        t.choose()
        Thread.sleep(forTimeInterval: 6)
        let found = (t.state()["found"] as? [[String: Any]] ?? []).sorted { $0["signal"] as! Int > $1["signal"] as! Int }
        let near = found.map { f -> (id: String, label: String, full: String) in
            let id = f["id"] as! String, name = f["name"] as! String, full = "\(name) #\(id.prefix(4))"
            return (id, found.filter { $0["name"] as! String == name }.count > 1 ? full : name, full)
        }
        if let pick = near.first(where: { [$0.label.lowercased(), $0.full.lowercased()].contains(which) }) {
            try t.connect(UUID(uuidString: pick.id))
            if connected(within: 15) { return }
            throw Failure(status: 504, message: "The Mac found \(pick.label) and is still trying to connect to it")
        }
        if before == "choosing" {} else if chosen, before != "off" { try t.connect(nil) } else { t.disconnect() }  // as it was
        throw Failure(status: 404, message: near.isEmpty ? "The Mac found no thermometer nearby. Ask the user to turn it on, bring it closer, and disconnect the phone app if that is using it"
            : "In range of the Mac, strongest signal first: \(near.map(\.label).joined(separator: ", ")). Ask the user which one is theirs, then use connect_thermometer again with that as which")
    }
}
