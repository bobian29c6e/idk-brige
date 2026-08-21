import XCTest
@testable import AIClockBridge

final class MenuBarControllerTests: XCTestCase {
    func testCompactMenuContainsOnlyRequestedCommands() {
        XCTAssertEqual(MenuBarController.visibleCommandTitles, [
            "自动查找并配对设备",
            "设置设备地址…",
            "把本机设为设备桥接",
            "桥接服务地址",
            "退出",
        ])
    }
}
