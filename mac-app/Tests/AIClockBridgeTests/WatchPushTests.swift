import XCTest
import CryptoKit
@testable import AIClockBridge

final class WatchPushTests: XCTestCase {
    private func config(key: String = "/missing.p8") -> WatchPushConfig {
        WatchPushConfig(teamID: "TEAM", keyID: "KEY", privateKeyPath: key,
                        topic: "dev.codexwatchcompanion.widget.push-type.widgets",
                        environment: "sandbox", registrationSecret: String(repeating: "s", count: 32))
    }
    func testChangesIgnoreTokensAndCoalesceRapidTransitions() {
        var tracker = WatchPushChanges()
        var status = CodexStatus()
        status.status = "idle"
        let now = Date()
        XCTAssertFalse(tracker.shouldSend(WatchPushState(status), now: now))
        status.tokensToday = 100
        XCTAssertFalse(tracker.shouldSend(WatchPushState(status), now: now))
        status.status = "working"
        XCTAssertTrue(tracker.shouldSend(WatchPushState(status), now: now))
        status.needsInput = true
        XCTAssertFalse(tracker.shouldSend(WatchPushState(status), now: now.addingTimeInterval(1)))
        XCTAssertTrue(tracker.shouldSend(WatchPushState(status), now: now.addingTimeInterval(5)))
        XCTAssertFalse(tracker.shouldSend(WatchPushState(status), now: now.addingTimeInterval(10)))
    }
    func testJWTUsesES256RawSignatureAndCorrectIssuer() throws {
        let key = P256.Signing.PrivateKey()
        let jwt = try WatchPushService.authorization(config: config(), pem: key.pemRepresentation,
                                                     now: Date(timeIntervalSince1970: 100))
        let parts = jwt.split(separator: ".").map(String.init)
        XCTAssertEqual(parts.count, 3)
        func decode(_ value: String) -> Data {
            let b64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            return Data(base64Encoded: b64 + String(repeating: "=", count: (4 - b64.count % 4) % 4))!
        }
        let claims = try JSONSerialization.jsonObject(with: decode(parts[1])) as! [String: Any]
        XCTAssertEqual(claims["iss"] as? String, "TEAM")
        XCTAssertEqual(claims["iat"] as? Int, 100)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: decode(parts[2]))
        XCTAssertTrue(key.publicKey.isValidSignature(signature, for: Data((parts[0] + "." + parts[1]).utf8)))
    }
    func testAPNsRequestIsWidgetWakeupWithoutStatusOrSecrets() throws {
        let request = WatchPushService.request(config: config(), token: "abcd", bearer: "signed-jwt", now: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(request.url?.host, "api.sandbox.push.apple.com")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-push-type"), "widgets")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-topic"), config().topic)
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-collapse-id"), "codex-status")
        XCTAssertEqual(request.httpBody, Data("{\"aps\":{\"content-changed\":true}}".utf8))
    }
    func testRegistrationRequiresSecretAndReplacesRotatedToken() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let service = WatchPushService(config: config(), storeURL: path)
        let id = UUID().uuidString
        func register(_ token: String, _ secret: String, _ enabled: Bool = true) throws -> Bool {
            let data = try JSONEncoder().encode(WatchPushRegistration(installationID: id, token: token, secret: secret, enabled: enabled))
            return (try JSONSerialization.jsonObject(with: service.register(data)) as! [String: Any])["ok"] as! Bool
        }
        XCTAssertFalse(try register(String(repeating: "a", count: 64), "bad"))
        XCTAssertTrue(try register(String(repeating: "a", count: 64), config().registrationSecret))
        XCTAssertTrue(try register(String(repeating: "b", count: 64), config().registrationSecret))
        let stored = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: path))
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored[id], String(repeating: "b", count: 64))
        XCTAssertTrue(try register(String(repeating: "b", count: 64), config().registrationSecret, false))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: path)), [:])
    }
    func testDisabledServiceRejectsRegistration() throws {
        let service = WatchPushService(config: nil)
        let result = try JSONSerialization.jsonObject(with: service.register(Data())) as! [String: Any]
        XCTAssertEqual(result["message"] as? String, "not_configured")
    }
    func testInvalidTokenRemovedAfterAPNsResponse() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let keyPath = folder.appendingPathComponent("key.p8")
        try P256.Signing.PrivateKey().pemRepresentation.write(to: keyPath, atomically: true, encoding: .utf8)
        let called = expectation(description: "APNs transport")
        let cfg = config(key: keyPath.path)
        let service = WatchPushService(config: cfg, storeURL: folder.appendingPathComponent("devices.json")) { request in
            called.fulfill()
            return (Data("{\"reason\":\"Unregistered\"}".utf8), HTTPURLResponse(url: request.url!, statusCode: 410, httpVersion: nil, headerFields: nil)!)
        }
        _ = service.register(try JSONEncoder().encode(WatchPushRegistration(installationID: UUID().uuidString, token: String(repeating: "a", count: 64), secret: cfg.registrationSecret, enabled: true)))
        var status = CodexStatus(); status.status = "idle"; service.observe(status)
        status.status = "working"; service.observe(status)
        await fulfillment(of: [called], timeout: 3)
        for _ in 0..<30 {
            let diagnostic = try JSONSerialization.jsonObject(with: service.diagnostics()) as! [String: Any]
            if diagnostic["devices"] as? Int == 0 { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("invalid token not removed")
    }
}
