import AppKit
import XCTest
@testable import AIClockBridge

final class MenuBarControllerTests: XCTestCase {
    func testCompactMenuUsesCurrentDeviceAndHidesTechnicalDetails() {
        _ = NSApplication.shared
        let suite = "MenuTest.\(UUID())"
        let old = DeviceClient.preferences
        let presence = DeviceClient.presence
        let last = DeviceClient.devicePollAt
        DeviceClient.preferences = UserDefaults(suiteName: suite)!
        DeviceClient.presence = DevicePresence()
        defer {
            DeviceClient.preferences.removePersistentDomain(forName: suite)
            DeviceClient.preferences = old
            DeviceClient.presence = presence
            DeviceClient.devicePollAt = last
        }
        let controller = MenuBarController(service: StatusService(), usage: UsageFetcher(), port: 8765)
        let menu = controller.controlMenu
        func titles() -> [String] {
            menu.items.filter { !$0.isHidden && !$0.isSeparatorItem && $0.view == nil }.map(\.title)
        }
        func labels() -> [String] {
            menu.items[0].view!.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
        }
        let standard = ["切换设备","添加设备","设备设置","退出"]
        XCTAssertEqual(titles(), standard)
        XCTAssertEqual(labels(), ["我的设备","未添加"])
        let address = "192.0.2.70"
        DeviceClient.selectManually(address)
        controller.refreshDeviceList()
        XCTAssertEqual(titles(), ["重新连接"] + standard)
        controller.menuWillOpen(menu)
        defer { controller.menuDidClose(menu) }
        let settings = menu.item(withTitle:"设备设置")?.submenu?.items.map(\.title) ?? []
        XCTAssertTrue(settings.contains("检查固件更新…"))
        XCTAssertFalse(settings.contains("高级选项"))
        XCTAssertFalse(settings.contains("从文件更新…"))
        XCTAssertFalse(settings.contains("管理更新权限…"))
        XCTAssertEqual(labels(), ["我的设备","未连接"])
        _ = DeviceClient.presence.observe(ip: address, at: Date())
        DeviceClient.presence.confirm(ip: address)
        controller.refreshDeviceList()
        XCTAssertEqual(titles(), standard)
        XCTAssertEqual(labels(), ["我的设备","已连接"])
        XCTAssertEqual(menu.item(withTitle: "切换设备")?.submenu?.items.first?.state, .on)
        XCTAssertEqual(menu.item(withTitle: "添加设备")?.submenu?.items.count, 3)
        XCTAssertFalse(menu.items.contains { $0.title.contains("桌宠") })
    }
}
