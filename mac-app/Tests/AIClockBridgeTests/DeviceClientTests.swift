import XCTest
@testable import AIClockBridge

final class DeviceClientTests: XCTestCase {
    func testSupportedModesMatchFirmwareContract() {
        XCTAssertEqual(DeviceClient.allowedModes, ["claude", "codex", "dual", "net", "music"])
    }

    func testDeviceInfoParsesCurrentFirmwarePayload() throws {
        let payload: [String: Any] = [
            "firmware": "0.1.0",
            "ip": "192.168.1.122",
            "ssid": "TestNetwork",
            "bridge": "192.168.1.104:8765",
            "mode": "dual",
            "effective": "dual",
            "brightness": 75,
            "uptime_ms": 25_500,
            "last_update_ms": 20_000,
            "sprite_rev": 4,
            "claude": ["custom_sprite": true, "frames_ready": true, "w": 120, "h": 120],
            "codex": ["custom_sprite": false, "frames_ready": false, "w": 120, "h": 120],
        ]

        let info = try DeviceInfo.parse(json: payload)

        XCTAssertEqual(info.ip, "192.168.1.122")
        XCTAssertEqual(info.mode, "dual")
        XCTAssertEqual(info.effective, "dual")
        XCTAssertEqual(info.lastUpdateS, 5)
        XCTAssertEqual(info.brightness, 75)
        XCTAssertTrue(info.claudeCustomSprite)
        XCTAssertFalse(info.codexCustomSprite)
        XCTAssertTrue(info.claudeFramesReady)
        XCTAssertFalse(info.codexFramesReady)
        XCTAssertEqual(info.claudeW, 120)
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
