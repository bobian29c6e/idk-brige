import XCTest
@testable import AIClockBridge

final class BridgeRecoveryTests: XCTestCase {
    func testBackoffDoesNotBlockAnotherBoardOrNetworkChange() {
        var a = BridgeRecovery(), b = BridgeRecovery()
        let now = Date()
        for i in 0..<3 {
            let time = now.addingTimeInterval(Double(i * 10))
            XCTAssertTrue(a.begin(address: "a", now: time, online: false, known: "a"))
            XCTAssertFalse(a.begin(address: "b", now: time, online: false, known: "a"))
            a.finish("timeout", failed: true, now: time)
        }
        XCTAssertFalse(a.begin(address: "a", now: now.addingTimeInterval(31), online: false, known: "a"))
        XCTAssertTrue(b.begin(address: "b", now: now, online: false, known: nil))
        XCTAssertTrue(a.begin(address: "new", now: now.addingTimeInterval(32), online: true, known: "a"))
        a.finish("waiting", failed: false, now: now)
        XCTAssertFalse(a.begin(address: "new", now: now, online: true, known: "new"))
        XCTAssertEqual(a.failures, 0)
        XCTAssertTrue(b.busy)
    }
    func testNeverOverwriteForeignBridgeOrRewriteMatchingAddress() {
        for selected in [true, false] {
            for known in [nil, "old"] {
                for current in ["", "other", "old", "new"] {
                    XCTAssertEqual(BridgeRecovery.shouldUpdate(current: current, desired: "new", known: known, selected: selected),
                                   current == "old" && known == "old" || current.isEmpty && selected)
                }
            }
        }
    }
    func testDiagnostics() throws {
        var info = try DeviceInfo.parse(json: ["mode":"codex", "sprite_rev":1, "bridge":"a",
            "bridge_error":"timeout","bridge_failures":2,"bridge_elapsed_ms":4000])
        XCTAssertTrue(info.diagnosis(expected: "b").contains("地址不同"))
        XCTAssertEqual(info.diagnosis(expected: "a"), "响应超时 ×2 · 4000ms")
        info.bridgeError = "wifi"
        XCTAssertEqual(info.diagnosis(expected: "b"), "Wi-Fi 已断开")
        info.bridgeError = ""
        XCTAssertEqual(info.diagnosis(expected: "a"), "等待首次数据")
        info.lastUpdateS = 11
        XCTAssertTrue(info.diagnosis(expected: "a").contains("中断"))
    }
}

extension BridgeRecoveryTests {
    func testRealHttpRepairThenRouteAndSelectionRace() throws {
        let suite = "RecoveryTests.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suite)!
        let previous = DeviceClient.preferences
        let previousPoll = DeviceClient.devicePollAt
        DeviceClient.preferences = prefs
        defer {
            DeviceClient.preferences = previous
            DeviceClient.devicePollAt = previousPoll
            prefs.removePersistentDomain(forName: suite)
        }
        let port = UInt16.random(in: 40000...49999)
        let target = URL(string: "http://127.0.0.1:\(port)")!
        let key = "paired_bridge.127.0.0.1:\(port)"
        let old = "192.168.31.199:8765"
        let saved = expectation(description: "only the first request writes")
        saved.assertForOverFulfill = true
        let server = HTTPServer(port: port, routes: ["/api/info": {
            Data("{\"ip\":\"127.0.0.1\",\"mode\":\"codex\",\"sprite_rev\":1,\"bridge\":\"\(old)\"}".utf8)
        }], postRoutes: ["/api/bridge": { data in
            XCTAssertEqual(String(decoding: data, as: UTF8.self), "host=192.168.31.105%3A8765")
            saved.fulfill()
            return Data("{}".utf8)
        }])
        try server.start()
        for n in 105...107 {
            DeviceClient.selectManually(target.absoluteString)
            prefs.set(old, forKey: key)
            let finished = expectation(description: "finished \(n)")
            let local = "192.168.31.\(n)"
            DeviceClient.checkPairing(target: target, port: 8765, online: false, local: local,
                route: { _ in n == 106 ? nil : local }) { finished.fulfill() }
            if n == 107 { DeviceClient.selectManually("192.168.31.167") }
            wait(for: n == 105 ? [saved, finished] : [finished], timeout: 4)
            XCTAssertEqual(prefs.string(forKey: key), n == 105 ? "192.168.31.105:8765" : old)
        }
        withExtendedLifetime(server) {}
    }
}
