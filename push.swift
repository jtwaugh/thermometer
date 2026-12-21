// Sends alerts to phones by web push. alerts.swift decides when; this only words them and delivers them.
// The Mac hands each one to the phone maker's push service (Apple's, Google's...), which wakes a locked phone.
// It is encrypted for that one phone, so the service can't read it.
import CryptoKit
import Foundation

func base64url(_ d: Data) -> String {
    d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}
func unbase64url(_ s: String) -> Data? {
    let t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    return Data(base64Encoded: t + String(repeating: "=", count: (4 - t.count % 4) % 4))
}

// What a browser gives the page when you turn alerts on.
struct Phone: Codable {
    let endpoint: URL, key: Data, auth: Data
    init(_ o: [String: Any]) throws {
        let keys = o["keys"] as? [String: Any] ?? [:]
        // Only known push services, so that nobody can make the Mac send requests anywhere else.
        let services = [".push.apple.com", "fcm.googleapis.com", ".push.services.mozilla.com", ".notify.windows.com"]
        guard let url = (o["endpoint"] as? String).flatMap(URL.init), url.scheme == "https", url.port == nil, let host = url.host,
              services.contains(where: { $0.hasPrefix(".") ? host.hasSuffix($0) : host == $0 }),
              let key = (keys["p256dh"] as? String).flatMap(unbase64url), (try? P256.KeyAgreement.PublicKey(x963Representation: key)) != nil,
              let auth = (keys["auth"] as? String).flatMap(unbase64url), auth.count == 16
        else { throw Failure(status: 400, message: "This browser's alerts aren't supported") }
        self.endpoint = url; self.key = key; self.auth = auth
    }
}

// RFC 8291. `mine` and `salt` must be new for every message; check.swift passes the RFC's own example.
func encrypt(_ text: Data, key: Data, auth: Data, mine: P256.KeyAgreement.PrivateKey, salt: Data) throws -> Data {
    let ours = mine.publicKey.x963Representation
    let secret = try mine.sharedSecretFromKeyAgreement(with: .init(x963Representation: key))
        .hkdfDerivedSymmetricKey(using: SHA256.self, salt: auth, sharedInfo: Data("WebPush: info\0".utf8) + key + ours, outputByteCount: 32)
    func derive(_ info: String, _ n: Int) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: salt, info: Data("Content-Encoding: \(info)\0".utf8), outputByteCount: n)
    }
    let nonce = try AES.GCM.Nonce(data: derive("nonce", 12).withUnsafeBytes { Data($0) })
    let box = try AES.GCM.seal(text + [2], using: derive("aes128gcm", 16), nonce: nonce)
    return salt + [0, 0, 16, 0, UInt8(ours.count)] + ours + box.ciphertext + box.tag
}

func words(_ a: Alert, _ r: Reading?) -> (title: String, body: String) {
    func temp(_ c: Double) -> String { r?.units == "F" ? String(format: "%.0f °F", c * 9 / 5 + 32) : String(format: "%.1f °C", c) }
    let probe = "Probe \(a.probe ?? 0)", now = a.probe.flatMap { r?.probes[$0 - 1] }.map { "It's at \(temp($0))." } ?? ""
    switch a.kind {
    case .early: return ("\(probe) is nearly there", now)
    case .target: return ("\(probe) reached its target", now)
    case .lowBattery: return ("Thermometer battery is low", "\(r?.battery ?? 0)% left.")
    case .lostContact: return ("Lost contact with the thermometer", "No contact for a minute. Your Mac is still trying.")
    }
}

final class Push {
    private let queue = DispatchQueue(label: "push"), store = UserDefaults.standard
    private let key: P256.Signing.PrivateKey  // identifies this Mac to the push services; a phone accepts alerts only from it
    private var phones: [Phone]               // used only on `queue`
    private let session: URLSession = { let c = URLSessionConfiguration.ephemeral; c.timeoutIntervalForRequest = 10; return URLSession(configuration: c) }()
    private let delays = [5.0, 15, 30, 60, 120, 300]  // seconds between tries, for when the Mac's own internet is down

    init() {
        key = store.data(forKey: "pushKey").flatMap { try? P256.Signing.PrivateKey(rawRepresentation: $0) } ?? P256.Signing.PrivateKey()
        store.set(key.rawRepresentation, forKey: "pushKey")
        phones = store.data(forKey: "phones").flatMap { try? JSONDecoder().decode([Phone].self, from: $0) } ?? []
    }
    var publicKey: String { base64url(key.publicKey.x963Representation) }

    private func change(_ f: (inout [Phone]) -> Void) { f(&phones); store.set(try? JSONEncoder().encode(phones), forKey: "phones") }  // on `queue`
    func remove(_ endpoint: String) { queue.sync { change { $0.removeAll { $0.endpoint.absoluteString == endpoint } } } }
    // Unless `quiet`, sends a test alert and keeps the phone only if the push service takes it.
    func add(_ phone: Phone, quiet: Bool) throws {
        if !quiet {
            let done = DispatchSemaphore(value: 0)
            var status = 0
            post(phone, "Alerts are on", "This is a test from your Mac.", tag: "test") { status = $0; done.signal() }
            done.wait()
            guard (200..<300).contains(status) else {
                throw Failure(status: 502, message: status == 0 ? "Your Mac couldn't reach the alert service. Check its internet connection" : "The alert service refused the test alert (\(status))")
            }
        }
        queue.sync { change { $0.removeAll { $0.endpoint == phone.endpoint }; $0 = ($0 + [phone]).suffix(10) } }
    }
    func send(_ alert: Alert, _ reading: Reading?) {
        let (title, body) = words(alert, reading), tag = "\(alert.kind.rawValue)\(alert.probe ?? 0)"
        queue.async { [self] in for p in phones { deliver(p, title, body, tag, tries: 0) } }
    }
    private func deliver(_ phone: Phone, _ title: String, _ body: String, _ tag: String, tries: Int) {
        post(phone, title, body, tag: tag) { [self] status in
            switch status {
            case 200..<300: break
            case 404, 410: remove(phone.endpoint.absoluteString)  // alerts were turned off on that phone
            case 0, 429, 500...:
                if tries < delays.count { queue.asyncAfter(deadline: .now() + delays[tries]) { self.deliver(phone, title, body, tag, tries: tries + 1) } }
                else { print("Gave up sending \"\(title)\" (\(status))") }
            default: print("The push service refused \"\(title)\" (\(status))")
            }
        }
    }
    // `done` gets the push service's status, or 0 if it couldn't be reached.
    private func post(_ phone: Phone, _ title: String, _ body: String, tag: String, done: @escaping (Int) -> Void) {
        let claims: [String: Any] = ["aud": "https://\(phone.endpoint.host!)", "exp": Int(Date().timeIntervalSince1970) + 3600, "sub": "mailto:thermoscan@example.com"]
        let token = base64url(json(["typ": "JWT", "alg": "ES256"])) + "." + base64url(json(claims))
        let salt = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        guard let sig = try? key.signature(for: Data(token.utf8)).rawRepresentation,
              let sealed = try? encrypt(json(["title": title, "body": body, "tag": tag]), key: phone.key, auth: phone.auth, mine: .init(), salt: salt) else { return done(-1) }
        var r = URLRequest(url: phone.endpoint)
        r.httpMethod = "POST"; r.httpBody = sealed
        for (k, v) in ["Authorization": "vapid t=\(token).\(base64url(sig)), k=\(publicKey)", "Content-Encoding": "aes128gcm",
                       "Content-Type": "application/octet-stream", "TTL": "3600", "Urgency": "high"] { r.setValue(v, forHTTPHeaderField: k) }
        session.dataTask(with: r) { _, response, _ in done((response as? HTTPURLResponse)?.statusCode ?? 0) }.resume()
    }
}

// Runs on the phone when an alert arrives, with the page closed.
let serviceWorker = """
self.addEventListener('push', e => { const {title, body, tag} = e.data.json(); e.waitUntil(self.registration.showNotification(title, {body, tag, renotify: true})); });
self.addEventListener('notificationclick', e => { e.notification.close(); e.waitUntil(clients.openWindow('/')); });
"""
// iPhones allow alerts only from a page added to the Home Screen, which this makes possible.
let manifest: [String: Any] = ["name": "Thermometer", "short_name": "Thermometer", "start_url": "/", "display": "standalone", "background_color": "#dfe6ea", "theme_color": "#1f3f8f"]
