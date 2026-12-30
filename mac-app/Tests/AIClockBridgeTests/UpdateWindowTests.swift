import AppKit
import XCTest
@testable import AIClockBridge

final class UpdateWindowTests: XCTestCase {
    private func waitUntil(timeout: TimeInterval = 10, _ check: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !check() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(check())
    }

    func testMenuPairingAndCancellation() throws {
        _ = NSApplication.shared
        let row = MenuUpdateView()
        let keys = row.keypad.subviews.compactMap { $0 as? NSButton }
        var replies = [String]()
        row.requestCode { replies.append($0) }
        for key in ["0","2","删除","1","确认","2","3","4","5","6","确认"] {
            try XCTUnwrap(keys.first { $0.title == key }).performClick(nil)
        }
        XCTAssertEqual(replies, ["012345"])
        XCTAssertFalse(row.pairing)
        row.requestCode { replies.append($0) }
        row.button.performClick(nil)
        XCTAssertEqual(replies, ["012345",""])
    }

    func testPreviewDoesNotRequireDowngrade() throws {
        _ = NSApplication.shared
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../firmware/build-ota-1.0.66+67/otakulink_JC4827W543_v1.bin")
        guard FileManager.default.fileExists(atPath:file.path) else { throw XCTSkip("Signed fixture missing") }
        let package = try XCTUnwrap(FirmwarePackage(Data(contentsOf:file)))
        let old = DeviceClient.preferences
        let suite = "Preview.\(UUID())"
        DeviceClient.preferences = UserDefaults(suiteName:suite)!
        defer {
            DeviceClient.preferences.removePersistentDomain(forName:suite)
            DeviceClient.preferences = old
        }
        DeviceClient.preferences.set("192.0.2.25",forKey:"device_host")
        let target = try XCTUnwrap(DeviceClient.baseURL)
        let info = DeviceInfo(firmware:package.version,otaID:"001122334466",ip:"192.0.2.25")
        let controller = MenuBarController(service:StatusService(),usage:UsageFetcher(),port:8765)
        let menu = controller.controlMenu
        let item = try XCTUnwrap(menu.items.first { $0.view is MenuUpdateView })
        let row = try XCTUnwrap(item.view as? MenuUpdateView)
        controller.previewEnabled = false
        controller.offer(package,info:info,target:target)
        XCTAssertTrue(item.isHidden)
        controller.previewEnabled = true
        controller.offer(package,info:info,target:target)
        XCTAssertEqual(row.button.title,"开始演示")
        row.button.performClick(nil)
        waitUntil { row.progress.doubleValue > 0 && row.button.title == "取消" }
        row.button.performClick(nil)
        waitUntil { row.title.stringValue == "更新已取消" }
        row.button.performClick(nil)
        controller.offer(package,info:info,target:target)
        row.button.performClick(nil)
        waitUntil(timeout:35) { row.title.stringValue == "更新完成" }
        XCTAssertEqual(row.detail.stringValue, "演示  ·  设备未更改")
    }

    func testMockFullTransfer() throws {
        _ = NSApplication.shared
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../firmware/build-ota-1.0.66+67/otakulink_JC4827W543_v1.bin")
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw XCTSkip("Requires the signed 1.0.66+67 fixture")
        }
        let data = try Data(contentsOf: file)
        let package = try XCTUnwrap(FirmwarePackage(data))
        let controller = MenuBarController(service: StatusService(), usage: UsageFetcher(), port: 8765)
        let menu = controller.controlMenu
        let row = try XCTUnwrap(menu.items.compactMap { $0.view as? MenuUpdateView }.first)
        var sawProgress = false
        var received = Data()
        var commits = 0
        controller.beginUpdate(package,ip:"192.0.2.1",id:"001122334455") { action,body,reply in
            var result: [String:Any] = ["device_id":"001122334455","nonce":String(repeating:"10",count:32)]
            switch action {
            case "key":
                XCTAssertTrue(body.isEmpty)
                result["key"] = String(repeating:"00",count:32)
            case "status":
                result["version"] = commits==0 ? "1.0.65+66" : "1.0.66+67"
                result["build"] = 66+commits
                result["state"] = "success"
                result["model"] = "JC4827W543"
                result["layout"] = 1
                result["capacity"] = 1638400
                result["bridge_block_size"] = 32768
                result["retry_upload"] = true
                result["clients"] = [["id":"66687aadf862bd77"]]
            case "challenge": break
            case "upload":
                if row.progress.doubleValue > 0 && row.progress.doubleValue < 100 { sawProgress = true }
                if body.count==72 { commits+=1 }
                else { received.append(body.dropFirst(72)) }
                result["received"] = received.count
            default: XCTFail(action)
            }
            reply(try! JSONSerialization.data(withJSONObject:result))
        }
        if ProcessInfo.processInfo.environment["TEST_MENU_TRACKING"] == "1" {
            let deadline = Date().addingTimeInterval(8)
            let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
                if row.title.stringValue == "更新完成" || Date() > deadline { menu.cancelTracking() }
            }
            RunLoop.main.add(timer, forMode: .eventTracking)
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
            timer.invalidate()
            XCTAssertEqual(row.title.stringValue,"更新完成")
        }
        controller.beginUpdate(package, ip:"192.0.2.2", id:"001122334466") { _,_,_ in XCTFail("duplicate update") }
        controller.menuDidClose(menu)
        controller.menuWillOpen(menu)
        defer { controller.menuDidClose(menu) }
        waitUntil { row.title.stringValue == "更新完成" }
        XCTAssertTrue(sawProgress)
        XCTAssertTrue(row.detail.stringValue.contains("1.0.66+67"))
        XCTAssertFalse(NSApp.windows.contains { $0.isVisible && $0.title == "固件更新" })
        XCTAssertEqual(received,data)
        XCTAssertEqual(commits,1)
        row.button.performClick(nil)
        controller.beginUpdate(package, ip:"192.0.2.1", id:"001122334455") { action,_,reply in
            XCTAssertEqual(action,"status")
            reply(Data(#"{"device_id":"001122334466","version":"1.0.65+66"}"#.utf8))
        }
        waitUntil { row.title.stringValue == "更新未完成" }
        XCTAssertTrue(row.detail.stringValue.contains("设备已改变"))
    }
}
