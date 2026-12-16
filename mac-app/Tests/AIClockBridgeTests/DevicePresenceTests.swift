import XCTest
@testable import AIClockBridge

final class DevicePresenceTests: XCTestCase {
    func testEachDeviceExpiresAndRecoversIndependently() {
        var history = DevicePresence()
        let start = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(history.observe(ip: "192.168.31.167", at: start))
        XCTAssertTrue(history.observe(ip: "192.168.31.10", at: start))
        history.confirm(ip: "192.168.31.167")
        history.confirm(ip: "192.168.31.10")
        XCTAssertFalse(history.observe(ip: "192.168.31.167", at: start.addingTimeInterval(20)))
        let devices = history.devices
        XCTAssertEqual(devices.map(\.ip), ["192.168.31.10", "192.168.31.167"])
        XCTAssertEqual(devices[0].status(at: start.addingTimeInterval(20)), "离线 · 20秒前连接")
        XCTAssertTrue(devices[1].isOnline(at: start.addingTimeInterval(20)))
        XCTAssertFalse(history.observe(ip: "192.168.31.10", at: start.addingTimeInterval(21)))
        XCTAssertTrue(history.devices.allSatisfy { $0.isOnline(at: start.addingTimeInterval(21)) })
    }

    func testBrowserRequestsAreNotDevicesAndVerificationRetriesAreLimited() {
        var history = DevicePresence()
        let start = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(history.observe(ip: "192.168.31.199", at: start))
        XCTAssertTrue(history.devices.isEmpty)
        XCTAssertFalse(history.observe(ip: "192.168.31.199", at: start.addingTimeInterval(29)))
        XCTAssertTrue(history.observe(ip: "192.168.31.199", at: start.addingTimeInterval(30)))
        XCTAssertTrue(history.devices.isEmpty)
        history.confirm(ip: "192.168.31.199")
        XCTAssertEqual(history.devices.count, 1)
        XCTAssertEqual(history.devices[0].lastPoll, start.addingTimeInterval(30))
    }
}
