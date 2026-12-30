import Foundation
import XCTest
@testable import AIClockBridge

final class WatchStatusTests: XCTestCase {
    func testWatchHTTPRouteServesReadOnlySnapshot() async throws {
        let port = UInt16.random(in: 40_000...49_999)
        let snapshot = Snapshot(claude: ClaudeStatus(), codex: CodexStatus(), ts: 100)
        let server = HTTPServer(port: port, routes: [
            "/watch/status": { WatchStatusEndpoint.data(snapshot) }
        ])
        try server.start()
        let url = URL(string: "http://127.0.0.1:\(port)/watch/status")!
        let (data, response) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["service"] as? String, "aiclock-watch")
        var command = URLRequest(url: url)
        command.httpMethod = "POST"
        let (_, rejection) = try await URLSession.shared.data(for: command)
        XCTAssertEqual((rejection as? HTTPURLResponse)?.statusCode, 404)
        withExtendedLifetime(server) {}
    }

    func testWatchSnapshotKeepsQuotaUnknownAndReportsAttention() throws {
        var codex = CodexStatus()
        codex.status = "working"
        codex.tokensToday = 12345
        codex.needsInput = true
        codex.weeklyPct = 37
        let snapshot = Snapshot(claude: ClaudeStatus(), codex: codex, ts: 100)
        let data = WatchStatusEndpoint.data(snapshot)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["service"] as? String, "aiclock-watch")
        XCTAssertEqual(json["version"] as? Int, 1)
        let status = try XCTUnwrap(json["codex"] as? [String: Any])
        XCTAssertEqual(status["tokens_today"] as? Int, 12345)
        XCTAssertEqual(status["needs_input"] as? Bool, true)
        XCTAssertEqual(status["weekly_pct"] as? Int, 37)
        XCTAssertTrue(status["primary_pct"] is NSNull)
        XCTAssertNil(json["claude"])
    }

    func testWatchRequestsNeverReplaceESPAddressOrMarkItConnected() {
        let presence = DeviceClient.presence
        DeviceClient.presence = DevicePresence()
        defer { DeviceClient.presence = presence }
        let savedHost = DeviceClient.host
        let savedSeen = DeviceClient.lastSeenIP
        let savedPoll = DeviceClient.devicePollAt
        defer {
            DeviceClient.host = savedHost
            DeviceClient.lastSeenIP = savedSeen
            DeviceClient.devicePollAt = savedPoll
        }
        DeviceClient.host = "192.0.2.10"
        DeviceClient.lastSeenIP = "192.0.2.10"
        DeviceClient.devicePollAt = .distantPast
        DeviceClient.observePoll(path: "/watch/status", ip: "192.0.2.20")
        XCTAssertEqual(DeviceClient.host, "192.0.2.10")
        XCTAssertEqual(DeviceClient.lastSeenIP, "192.0.2.10")
        XCTAssertEqual(DeviceClient.devicePollAt, .distantPast)
        DeviceClient.observePoll(path: "/snapshot", ip: "192.0.2.11")
        XCTAssertEqual(DeviceClient.host, "192.0.2.10") // Unverified source
        DeviceClient.presence.confirm(ip: "192.0.2.11")
        DeviceClient.observePoll(path: "/snapshot", ip: "192.0.2.11")
        XCTAssertEqual(DeviceClient.host, "192.0.2.11")
        XCTAssertGreaterThan(DeviceClient.devicePollAt, .distantPast)
    }
}
