// Starts the Mac app. thermo.swift lists what it can be asked to do.
import AppKit

setbuf(stdout, nil)
if args.first == "check" { check() }
if args.first == "mcp" { serveMCP() }
var shelf: Shelf?
if serving { do { shelf = try Shelf(Shelf.home) } catch { fatal("Could not open \(Shelf.home.path), where setups and cooks are kept: \(error.localizedDescription)") } }
let thermometer = Thermometer(shelf: shelf)
var server: Server?
let awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Reading the thermometer")
if serving {
    let push = Push()
    thermometer.onAlert = push.send
    do { server = try Server(thermometer, push, Home(thermometer)) } catch { fatal("Could not start the server: \(error)") }
} else {
    if Choice.load().mine == nil { fatal("Choose your thermometer first: run ./dashboard.sh and click Connect thermometer") }
    var count = 0
    thermometer.onReading = { r, raw in
        func both(_ c: Double?) -> Any { c.map { ["c": number($0), "f": number($0 * 9 / 5 + 32)] } ?? NSNull() }
        emit(["type": "temperature", "time": ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: r.time)), "battery": r.battery,
              "display": r.units, "alarms": r.alarms, "probes": ["probe1": both(r.probes[0]), "probe2": both(r.probes[1])], "raw": hex(raw)])
        count += 1
        if wanted > 0 && count >= wanted { print("DONE"); exit(0) }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + 45) { if count == 0 { fatal("Your thermometer wasn't found in 45s. Is it on, and is the dashboard (or the phone app) already connected to it?") } }
}
thermometer.start()
UserDefaults.standard.register(defaults: ["NSTreatUnknownArgumentsAsOpen": "NO"])  // or AppKit tries to open "serve" as a file
NSApplication.shared.setActivationPolicy(.accessory)
let menu = Menu(thermometer)
// Stay awake while an alarm is set or a cook is being recorded. Closing a laptop's lid still puts it to sleep.
var noSleep: NSObjectProtocol?
let sleepCheck = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
    if thermometer.mustStayAwake {
        if noSleep == nil { noSleep = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "A thermometer alarm is set or a cook is being recorded") }
    } else if let a = noSleep { ProcessInfo.processInfo.endActivity(a); noSleep = nil }
}
NSApplication.shared.run()
