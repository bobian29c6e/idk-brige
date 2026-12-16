import Foundation
import CryptoKit

/// APNs is optional: no credentials/config means no registration or network traffic.
struct WatchPushConfig: Codable {
    var teamID: String
    var keyID: String
    var privateKeyPath: String
    var topic: String
    var environment: String
    var registrationSecret: String

    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/AIClockBridge", isDirectory: true)
    static func load() -> WatchPushConfig? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("watch-push.json")),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              value.registrationSecret.count >= 32,
              ["sandbox", "production"].contains(value.environment),
              !value.teamID.isEmpty, !value.keyID.isEmpty,
              value.topic.hasSuffix(".push-type.widgets") else { return nil }
        return value
    }
}

struct WatchPushRegistration: Codable {
    let installationID: String
    let token: String
    let secret: String
    let enabled: Bool
}

struct WatchPushState: Equatable {
    let status: String
    let needsInput: Bool
    init(_ status: CodexStatus) { self.status = status.status; needsInput = status.needsInput }
}

/// Coalesce rapid changes; token/quota increments never trigger pushes.
struct WatchPushChanges {
    private var last: WatchPushState?
    private var pending = false
    private var lastSent = Date.distantPast
    mutating func shouldSend(_ state: WatchPushState, now: Date) -> Bool {
        if let last, last != state { pending = true }
        last = state
        guard pending, now.timeIntervalSince(lastSent) >= 5 else { return false }
        pending = false
        lastSent = now
        return true
    }
}

final class WatchPushService {
    typealias Transport = (URLRequest) async throws -> (Data, URLResponse)
    private let queue = DispatchQueue(label: "aiclock.watch.push")
    private let config: WatchPushConfig?
    private let storeURL: URL
    private let transport: Transport
    private var subscriptions: [String: String] = [:]
    private var changes = WatchPushChanges()
    private var inFlight = false
    private var retryAt: Date?
    private var retryCount = 0
    private var lastResult = "disabled"
    private var jwt: (value: String, date: Date)?

    init(config: WatchPushConfig? = WatchPushConfig.load(),
         storeURL: URL = WatchPushConfig.directory.appendingPathComponent("watch-push-devices.json"),
         transport: @escaping Transport = { try await URLSession.shared.data(for: $0) }) {
        self.config = config; self.storeURL = storeURL; self.transport = transport
        if config != nil {
            subscriptions = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: storeURL))) ?? [:]
            lastResult = "waiting"
        }
    }

    func register(_ body: Data) -> Data {
        queue.sync {
            guard let config else { return reply(false, "not_configured") }
            guard body.count < 4096,
                  let input = try? JSONDecoder().decode(WatchPushRegistration.self, from: body),
                  input.secret == config.registrationSecret,
                  UUID(uuidString: input.installationID) != nil,
                  (32...512).contains(input.token.count), input.token.count.isMultiple(of: 2),
                  input.token.allSatisfy({ $0.isHexDigit && $0.isASCII }) else { return reply(false, "invalid_registration") }
            guard subscriptions[input.installationID] != nil || subscriptions.count < 16 else { return reply(false, "device_limit") }
            let previous = subscriptions
            if input.enabled { subscriptions[input.installationID] = input.token.lowercased() }
            else { subscriptions.removeValue(forKey: input.installationID) }
            do { try save() }
            catch { subscriptions = previous; return reply(false, "storage_failed") }
            return reply(true, "registered")
        }
    }

    func diagnostics() -> Data {
        queue.sync {
            (try? JSONSerialization.data(withJSONObject: ["configured": config != nil,
                "devices": subscriptions.count, "last_result": lastResult])) ?? Data()
        }
    }

    func observe(_ status: CodexStatus, now: Date = Date()) {
        queue.async {
            guard self.config != nil else { return }
            // Observe only after an in-flight request finishes so changes aren't lost.
            guard !self.inFlight else { return }
            let changed = self.changes.shouldSend(WatchPushState(status), now: now)
            let retry = self.retryAt.map { now >= $0 } ?? false
            guard (changed || retry), !self.subscriptions.isEmpty else { return }
            if changed { self.retryCount = 0 }
            self.retryAt = nil
            self.send(now: now)
        }
    }

    private func send(now: Date) {
        guard let config else { return }
        let bearer: String
        do {
            if let jwt, now.timeIntervalSince(jwt.date) < 3000 { bearer = jwt.value }
            else {
                let pem = try String(contentsOfFile: (config.privateKeyPath as NSString).expandingTildeInPath)
                bearer = try Self.authorization(config: config, pem: pem, now: now)
                jwt = (bearer, now)
            }
        } catch { lastResult = "credentials_error"; return }
        let devices = subscriptions
        let transport = transport
        inFlight = true
        Task {
            var invalid: [String: String] = [:]
            var transient = false
            var result = "accepted"
            for (id, token) in devices {
                do {
                    let request = Self.request(config: config, token: token, bearer: bearer, now: now)
                    let (data, response) = try await transport(request)
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    let reason = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["reason"] as? String ?? ""
                    if code == 410 || reason == "BadDeviceToken" || reason == "Unregistered" { invalid[id] = token }
                    if code != 200 {
                        let safeReason = reason.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(64)
                        result = "apns_\(code)_\(safeReason)"
                    }
                    if code == 429 || code >= 500 || code == 0 { transient = true }
                } catch { transient = true; result = "network_error" }
            }
            let removed = invalid; let shouldRetry = transient; let outcome = result
            self.queue.async {
                for (id, token) in removed where self.subscriptions[id] == token { self.subscriptions.removeValue(forKey: id) }
                if !removed.isEmpty { try? self.save() }
                self.inFlight = false
                self.lastResult = outcome
                if shouldRetry, self.retryCount < 3 {
                    self.retryCount += 1
                    self.retryAt = Date().addingTimeInterval(Double(30 * self.retryCount))
                }
            }
        }
    }

    static func authorization(config: WatchPushConfig, pem: String, now: Date) throws -> String {
        func b64(_ data: Data) -> String { data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
        let header = try JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": config.keyID])
        let payload = try JSONSerialization.data(withJSONObject: ["iss": config.teamID, "iat": Int(now.timeIntervalSince1970)])
        let message = b64(header) + "." + b64(payload)
        let key = try P256.Signing.PrivateKey(pemRepresentation: pem)
        return message + "." + b64(try key.signature(for: Data(message.utf8)).rawRepresentation)
    }

    static func request(config: WatchPushConfig, token: String, bearer: String, now: Date) -> URLRequest {
        let host = config.environment == "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com"
        var request = URLRequest(url: URL(string: "https://\(host)/3/device/\(token)")!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("bearer \(bearer)", forHTTPHeaderField: "authorization")
        request.setValue("widgets", forHTTPHeaderField: "apns-push-type")
        request.setValue(config.topic, forHTTPHeaderField: "apns-topic")
        request.setValue("5", forHTTPHeaderField: "apns-priority")
        request.setValue("codex-status", forHTTPHeaderField: "apns-collapse-id")
        request.setValue(String(Int(now.addingTimeInterval(300).timeIntervalSince1970)), forHTTPHeaderField: "apns-expiration")
        request.httpBody = Data("{\"aps\":{\"content-changed\":true}}".utf8)
        return request
    }

    private func save() throws {
        try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(subscriptions).write(to: storeURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storeURL.path)
    }
    private func reply(_ ok: Bool, _ message: String) -> Data {
        try! JSONSerialization.data(withJSONObject: ["ok": ok, "message": message])
    }
}
