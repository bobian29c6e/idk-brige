import XCTest
@testable import AIClockBridge

final class DeviceClientTests: XCTestCase {
    func testPetUploadKeepsBothRequestsOnOriginalDeviceWhenSelectionChanges() throws {
        let suite = "AIClockBridgeTests.upload.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let previous = DeviceClient.preferences
        let previousPoll = DeviceClient.devicePollAt
        DeviceClient.preferences = defaults
        defer {
            DeviceClient.preferences = previous
            DeviceClient.devicePollAt = previousPoll
            defaults.removePersistentDomain(forName: suite)
        }
        let port = UInt16.random(in: 40_000...49_999)
        let gif = expectation(description: "GIF uploaded to original device")
        let frames = expectation(description: "frames uploaded to original device")
        let done = expectation(description: "upload completed")
        let server = HTTPServer(port: port, routes: [:], postRoutes: [
            "/sprite/codex": { _ in
                DeviceClient.selectManually("192.0.2.11")
                gif.fulfill()
                return Data("{}".utf8)
            },
            "/sprite/codex/frames": { body in
                XCTAssertEqual(body, Data([2, 3]))
                frames.fulfill()
                return Data("{}".utf8)
            },
        ])
        try server.start()
        DeviceClient.selectManually("127.0.0.1:\(port)")
        DeviceClient.uploadAnimation(PetAnimation(gif: Data([1]), frames: Data([2, 3])), slot: "codex") { error in
            XCTAssertNil(error)
            done.fulfill()
        }
        wait(for: [gif, frames, done], timeout: 3)
        XCTAssertEqual(DeviceClient.host, "192.0.2.11")
        withExtendedLifetime(server) {}
    }

    func testLANSelectionSkipsSelfAssignedEthernetAndLoopback() {
        XCTAssertEqual(DeviceClient.preferredLANIPv4([
            ("lo0", "127.0.0.1"), ("en0", "169.254.218.18"), ("en1", "192.168.31.199")
        ]), "192.168.31.199")
        for ip in ["0.0.0.0", "127.0.0.1", "169.254.1.2", "224.0.0.1", "255.255.255.255", "invalid"] {
            XCTAssertFalse(DeviceClient.usableLANIPv4(ip), ip)
        }
        XCTAssertTrue(DeviceClient.usableLANIPv4("192.168.31.199"))
        XCTAssertNil(DeviceClient.routedIPv4(to: "not-an-address"))
        XCTAssertNil(DeviceClient.routedIPv4(to: "127.0.0.1"))
    }

    func testManualSelectionSurvivesOtherDevicePollsAndAutomaticWrites() {
        let suite = "AIClockBridgeTests.selection.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let previous = DeviceClient.preferences
        let previousPoll = DeviceClient.devicePollAt
        let previousPresence = DeviceClient.presence
        DeviceClient.presence = DevicePresence()
        DeviceClient.preferences = defaults
        defer {
            DeviceClient.preferences = previous
            DeviceClient.devicePollAt = previousPoll
            DeviceClient.presence = previousPresence
            defaults.removePersistentDomain(forName: suite)
        }
        DeviceClient.selectManually("192.168.31.10")
        DeviceClient.observePoll(path: "/snapshot", ip: "192.168.31.167")
        XCTAssertEqual(DeviceClient.host, "192.168.31.10")
        XCTAssertEqual(DeviceClient.devicePollAt, .distantPast)
        XCTAssertEqual(DeviceClient.lastSeenIP, "")
        DeviceClient.host = "192.168.31.167"
        XCTAssertEqual(DeviceClient.host, "192.168.31.10")
        DeviceClient.observePoll(path: "/snapshot", ip: "192.168.31.10")
        XCTAssertGreaterThan(DeviceClient.devicePollAt, .distantPast)
        XCTAssertEqual(DeviceClient.lastSeenIP, "192.168.31.10")
        DeviceClient.presence.confirm(ip: "192.168.31.10")
        DeviceClient.presence.confirm(ip: "192.168.31.167")
        XCTAssertEqual(DeviceClient.presence.devices.map(\.ip), ["192.168.31.10", "192.168.31.167"])
        XCTAssertEqual(DeviceClient.host, "192.168.31.10")
        DeviceClient.preferences = UserDefaults(suiteName: suite)!
        XCTAssertTrue(DeviceClient.isManuallySelected)
        XCTAssertEqual(DeviceClient.host, "192.168.31.10")
        DeviceClient.selectManually("http://192.168.31.167:80")
        DeviceClient.observePoll(path: "/snapshot", ip: "192.168.31.10")
        XCTAssertEqual(DeviceClient.devicePollAt, .distantPast)
        DeviceClient.observePoll(path: "/snapshot", ip: "192.168.31.167")
        XCTAssertGreaterThan(DeviceClient.devicePollAt, .distantPast)
        XCTAssertEqual(DeviceClient.host, "http://192.168.31.167:80")
        DeviceClient.enableAutomaticSelection()
        DeviceClient.observePoll(path: "/snapshot", ip: "192.168.31.10")
        XCTAssertEqual(DeviceClient.host, "192.168.31.10")
    }

    func testSupportedModesMatchFirmwareContract() {
        XCTAssertEqual(DeviceClient.allowedModes, ["codex"])
    }

    func testDeviceInfoParsesCurrentFirmwarePayload() throws {
        let payload: [String: Any] = [
            "firmware": "0.1.0",
            "ip": "192.168.1.122",
            "ssid": "TestNetwork",
            "bridge": "192.168.1.104:8765",
            "mode": "codex",
            "effective": "codex",
            "brightness": 75,
            "uptime_ms": 25_500,
            "last_update_ms": 20_000,
            "sprite_rev": 4,
            "codex": ["custom_sprite": false, "frames_ready": false, "w": 120, "h": 120],
        ]

        let info = try DeviceInfo.parse(json: payload)

        XCTAssertEqual(info.ip, "192.168.1.122")
        XCTAssertEqual(info.mode, "codex")
        XCTAssertEqual(info.effective, "codex")
        XCTAssertEqual(info.lastUpdateS, 5)
        XCTAssertEqual(info.brightness, 75)
        XCTAssertFalse(info.codexCustomSprite)
        XCTAssertFalse(info.codexFramesReady)
        XCTAssertEqual(info.codexW, 120)
    }

    func testCodexFramesResyncWhenDeviceHasNoCustomFilesAtAll() {
        var info = DeviceInfo()
        info.codexCustomSprite = false
        info.codexFramesReady = false
        XCTAssertTrue(DeviceClient.codexFramesNeedSync(info))

        info.codexCustomSprite = true
        info.codexFramesReady = true
        XCTAssertFalse(DeviceClient.codexFramesNeedSync(info))
    }
}
