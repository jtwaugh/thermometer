// `scan mcp`: lets an AI app on this Mac, such as Claude, read the thermometer and set alarms.
//
// The AI app starts this itself and talks to it over stdin and stdout, one JSON message to a line, so nothing on the network
// can reach it. It never uses Bluetooth: it asks the running dashboard, through the same /api that the page uses.
import Foundation

struct MCP {
    let call: (_ path: String, _ body: [String: Any]?) throws -> Any  // GET without a body, POST with one
    private var client = "an AI app"

    init(call: @escaping (String, [String: Any]?) throws -> Any) { self.call = call }

    static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let staleAfter = 30.0  // seconds, as on the page
    static let tools: [[String: Any]] = {
        func tool(_ name: String, _ title: String, _ about: String, _ properties: [String: Any] = [:], required: [String] = [], readOnly: Bool = true) -> [String: Any] {
            ["name": name, "title": title, "description": about,
             "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false] as [String: Any],
             "annotations": ["readOnlyHint": readOnly, "destructiveHint": false, "openWorldHint": false]]
        }
        let celsius = { (what: String) -> [String: Any] in ["type": "number", "minimum": 0, "maximum": 300, "description": "\(what), in °C. Convert from °F first."] }
        return [
            tool("read_temperatures", "Read temperatures", "The latest temperature of both probes of the meat thermometer, with their alarms, the battery and the connection. Check reading_age_seconds before calling a temperature current."),
            tool("read_history", "Read temperature history", "Past temperatures of both probes in °C, oldest first, from the last 12 hours at most. A long period is thinned out to about 120 readings.",
                 ["minutes": ["type": "number", "exclusiveMinimum": 0, "maximum": 720, "description": "How far back to go. The default is 60."]]),
            tool("read_setups_and_cooks", "Read setups and cooks", "The setups saved on this Mac, with every version, and the cooks recorded with them. The dashboard's built-in setups aren't included. Temperatures are in °C and rests in minutes. Give a cook's id to get its readings and targets instead.",
                 ["cook": ["type": "string", "description": "The id of one cook, from an earlier answer."]]),
            tool("set_alarm", "Set an alarm", "Set or turn off one probe's alarm on the thermometer. It replaces that probe's alarm, and is read back from the thermometer before this answers. A target rings at or above high_c. A range rings when the temperature leaves low_c to high_c. The dashboard shows that an AI app set it.",
                 ["probe": ["type": "integer", "enum": [1, 2]], "mode": ["type": "string", "enum": ["off", "target", "range"]],
                  "high_c": celsius("The target, or the top of the range"), "low_c": celsius("The bottom of the range")], required: ["probe", "mode"], readOnly: false),
            tool("snooze", "Snooze", "Silence the alarm that is ringing on the thermometer. The alarm stays set.", readOnly: false),
            tool("light_screen", "Light up the screen", "Light up the thermometer's own screen for a moment, so that it can be read in the dark.", readOnly: false),
        ]
    }()

    // One message in, and the answer to it, if it wants one.
    mutating func answer(_ line: String) -> [String: Any]? {
        func reply(_ id: Any, _ key: String, _ value: Any) -> [String: Any] { ["jsonrpc": "2.0", "id": id, key: value] }
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else { return reply(NSNull(), "error", ["code": -32700, "message": "Not JSON"]) }
        guard let m = parsed as? [String: Any], let method = m["method"] as? String else { return reply(NSNull(), "error", ["code": -32600, "message": "Not a request"]) }
        guard let id = m["id"] else { return nil }  // a notification
        let params = m["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let info = params["clientInfo"] as? [String: Any]
            if let name = (info?["title"] ?? info?["name"]) as? String, !name.isEmpty { client = name }
            let asked = params["protocolVersion"] as? String ?? ""
            return reply(id, "result", ["protocolVersion": Self.versions.contains(asked) ? asked : Self.versions[0], "capabilities": ["tools": [String: Any]()],
                                        "serverInfo": ["name": "thermometer", "title": "ThermoScan", "version": "1.0"]])
        case "ping": return reply(id, "result", [String: Any]())
        case "tools/list": return reply(id, "result", ["tools": Self.tools])
        case "tools/call":
            guard let name = params["name"] as? String, Self.tools.contains(where: { $0["name"] as? String == name }) else { return reply(id, "error", ["code": -32602, "message": "Unknown tool"]) }
            let (out, failed) = run(name, params["arguments"] as? [String: Any] ?? [:])
            return reply(id, "result", ["content": [["type": "text", "text": String(decoding: json(out), as: UTF8.self)]], "isError": failed])
        default: return reply(id, "error", ["code": -32601, "message": "Unknown method"])
        }
    }

    // Every answer, even a failure, says how old the latest reading is.
    private func run(_ tool: String, _ a: [String: Any]) -> ([String: Any], failed: Bool) {
        var out: [String: Any] = [:], failed = false
        func fail(_ error: Error) { out["error"] = (error as? Failure)?.message ?? error.localizedDescription; failed = true }
        do {
            switch tool {
            case "read_history":
                let minutes = (a["minutes"] as? NSNumber)?.doubleValue ?? 60
                guard minutes > 0, minutes <= 720 else { throw Failure(status: 400, message: "minutes must be above 0 and at most 720") }
                let since = Date().timeIntervalSince1970 - minutes * 60
                out["readings"] = readings(try call("/api/history?since=\(since)", nil) as? [[Any]] ?? [])
            case "read_setups_and_cooks":
                if let id = a["cook"] as? String {
                    guard UUID(uuidString: id) != nil else { throw Failure(status: 400, message: "cook must be the id of a cook") }
                    let lines = try call("/api/cook?id=" + id, nil) as? [Any] ?? []
                    out["readings"] = readings(lines.compactMap { $0 as? [Any] })
                    out["targets"] = lines.compactMap { $0 as? [String: Any] }.filter { $0["event"] as? String == "targets" }.map { ["time": when($0["time"]), "target_c_by_probe": $0["targets"] ?? [:]] }
                } else {
                    var count: [String: Int] = [:], number: [String: Int] = [:]
                    out["setups"] = (try call("/api/setups", nil) as? [[String: Any]] ?? []).map { v -> [String: Any] in
                        let setup = v["setup"] as? String ?? "", n = count[setup, default: 0] + 1
                        count[setup] = n; number[v["id"] as? String ?? ""] = n
                        return v.merging(["version": n, "made": when(v["made"])]) { $1 }
                    }
                    out["cooks"] = (try call("/api/cooks", nil) as? [[String: Any]] ?? []).map { c -> [String: Any] in
                        let v = c["version"] as? [String: Any] ?? [:], id = v["id"] as? String ?? ""
                        return ["id": c["id"] ?? NSNull(), "started": when(c["start"]), "last_reading": when(c["last"]), "finished": c["ended"] ?? false,
                                "meat": v["meat"] ?? "", "cut": v["cut"] ?? "", "setup_version_id": id, "version": number[id].map { $0 as Any } ?? NSNull()]
                    }
                }
            case "set_alarm":
                guard let mode = a["mode"] as? String, ["off", "target", "range"].contains(mode) else { throw Failure(status: 400, message: "mode must be off, target or range") }
                var body: [String: Any] = ["mode": mode, "by": client]
                body["probe"] = a["probe"]; body["high"] = a["high_c"]; body["low"] = a["low_c"]
                _ = try call("/api/alarm", body)
                out["done"] = "The thermometer confirmed the alarm"
            case "snooze":
                _ = try call("/api/snooze", [:])
                out["done"] = "Snoozed"
            case "light_screen":
                _ = try call("/api/backlight", [:])
                out["done"] = "The thermometer's screen is lit"
            default: break  // read_temperatures needs only what follows
            }
        } catch { fail(error) }

        do {
            guard let s = try call("/api/state", nil) as? [String: Any] else { throw Failure(status: 502, message: "Unexpected answer from ThermoScan") }
            let r = s["reading"] as? [String: Any], age = (r?["age"] as? NSNumber)?.doubleValue
            out["reading_age_seconds"] = age.map { Int($0.rounded()) as Any } ?? NSNull()
            if age == nil { out["warning"] = "There is no reading yet" }
            else if age! > Self.staleAfter { out["warning"] = "The latest reading is old, so the temperatures may have changed since" }
            if tool == "read_temperatures" || tool == "set_alarm" || tool == "snooze" || tool == "light_screen" {
                out["connection"] = s["connection"]
                if let p = s["problem"] as? String, !p.isEmpty { out["problem"] = p }
                out["battery_percent"] = r?["battery"]; out["display_units"] = s["units"]
                let temps = r?["probes"] as? [Any] ?? [], ringing = r?["ringing"] as? [Int] ?? [], alarms = s["alarms"] as? [[String: Any]]
                out["probes"] = (1...2).map { p -> [String: Any] in
                    let c = temps.indices.contains(p - 1) ? (temps[p - 1] as? NSNumber)?.doubleValue : nil
                    var o: [String: Any] = ["probe": p, "temperature_c": number(c), "temperature_f": number(c.map { $0 * 9 / 5 + 32 }), "ringing": ringing.contains(p)]
                    if r != nil, c == nil { o["note"] = "Not plugged in" }
                    if let a = alarms?.first(where: { $0["probe"] as? Int == p }) {
                        var alarm: [String: Any] = ["mode": a["mode"] ?? "off"]
                        if a["mode"] as? String != "off" { alarm["high_c"] = a["high"]; alarm["low_c"] = a["low"] }
                        alarm["set_by_ai_app"] = a["by"]
                        o["alarm"] = alarm
                    }
                    return o
                }
            }
        } catch { if !failed { fail(error) }; out["reading_age_seconds"] = NSNull() }
        return (out, failed)
    }

    private func readings(_ all: [[Any]]) -> [[String: Any]] {
        let step = max(1, (all.count + 119) / 120)
        return all.enumerated().filter { (all.count - 1 - $0.offset) % step == 0 }.map { _, r in  // always keeps the latest
            ["time": when(r.first), "probe_1_c": r.count > 1 ? r[1] : NSNull(), "probe_2_c": r.count > 2 ? r[2] : NSNull()]
        }
    }
    private func when(_ t: Any?) -> Any {
        guard let t = (t as? NSNumber)?.doubleValue else { return NSNull() }
        let f = ISO8601DateFormatter(); f.timeZone = .current
        return f.string(from: Date(timeIntervalSince1970: t))
    }
}

func serveMCP() -> Never {
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]; config.timeoutIntervalForRequest = 60  // setting an alarm takes several replies from the thermometer
    let session = URLSession(configuration: config)
    var mcp = MCP { path, body in
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        if let body { request.httpMethod = "POST"; request.httpBody = json(body); request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let done = DispatchSemaphore(value: 0)
        var got: Data?, status = 0, problem: Error?
        session.dataTask(with: request) { data, response, error in
            got = data; status = (response as? HTTPURLResponse)?.statusCode ?? 0; problem = error; done.signal()
        }.resume()
        done.wait()
        if let e = problem as? URLError, e.code == .cannotConnectToHost { throw Failure(status: 503, message: "ThermoScan isn't running. Start it with ./dashboard.sh in the thermometer folder") }
        if let problem { throw problem }
        let o = try? JSONSerialization.jsonObject(with: got ?? Data(), options: .fragmentsAllowed)
        guard status == 200, let o else { throw Failure(status: status, message: (o as? [String: Any])?["error"] as? String ?? "Unexpected answer from ThermoScan") }
        return o
    }
    while let line = readLine() { if !line.isEmpty, let o = mcp.answer(line) { emit(o) } }
    exit(0)
}
