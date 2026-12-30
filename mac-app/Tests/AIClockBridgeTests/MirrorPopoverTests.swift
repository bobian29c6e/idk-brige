import AppKit
import XCTest
@testable import AIClockBridge

final class MirrorPopoverTests: XCTestCase {
    private let old = DeviceClient.preferences
    private let suite = "Mirror.\(UUID())"
    private let a = "192.0.2.100"
    private let b = "192.0.2.101"

    override func setUp() {
        _ = NSApplication.shared
        DeviceClient.preferences = UserDefaults(suiteName: suite)!
    }

    override func tearDown() {
        DeviceClient.preferences.removePersistentDomain(forName: suite)
        DeviceClient.preferences = old
    }

    func testLocalValuesWhileWaitingOfflineAndReconnecting() {
        var state = CodexStatus(status: "idle", tokensToday: 24912026, weeklyPct: 55)
        var replies = [(Result<DeviceInfo, Error>) -> Void]()
        let view = MirrorPopoverController(snapshot: {
            Snapshot(claude: ClaudeStatus(), codex: state, ts: 0)
        }, fetchInfo: { _, callback in replies.append(callback) })
        DeviceClient.host = a
        view.tick()
        XCTAssertEqual(view.mirror.codex.tokens, 24912026)
        state = CodexStatus(status: "working", tokensToday: 722669247, weeklyPct: 46)
        view.tick()
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(view.mirror.codex.tokens, 722669247)
        XCTAssertEqual(remainingQuotaPercent(view.mirror.codex.weeklyPct), 54)
        XCTAssertEqual(view.mirror.codex.status, "working")
        replies.removeFirst()(.failure(URLError(.timedOut)))
        state.weeklyPct = 47
        state.tokensToday += 100
        state.needsInput = true
        view.tick()
        XCTAssertEqual(view.mirror.deviceOnline, false)
        XCTAssertFalse(view.brightnessSlider.isEnabled)
        XCTAssertEqual(view.mirror.codex.tokens, 722669347)
        XCTAssertTrue(view.mirror.codex.needsInput)
        XCTAssertEqual(remainingQuotaPercent(view.mirror.codex.weeklyPct), 53)
        replies.removeFirst()(.success(DeviceInfo(ip:a,brightness:48)))
        XCTAssertEqual(view.mirror.deviceOnline, true)
        XCTAssertTrue(view.brightnessSlider.isEnabled)
        XCTAssertEqual(view.brightnessValueLabel.stringValue,"48%")
        state.tokensToday += 1
        view.tick()
        XCTAssertEqual(view.mirror.codex.tokens,722669348)
        DeviceClient.host = ""
        view.tick()
        replies.removeFirst()(.success(DeviceInfo(ip:a,brightness:80)))
        XCTAssertEqual(view.statusLabel.stringValue,"尚未添加设备")
        XCTAssertFalse(view.brightnessSlider.isEnabled)
        XCTAssertEqual(view.brightnessValueLabel.stringValue,"—")
        XCTAssertTrue(replies.isEmpty)
    }

    func testDelayedDeviceResponseCannotOverwriteNewSelectionOrReopenedPreview() {
        var replies = [(Result<DeviceInfo, Error>) -> Void]()
        var calls = 0
        let view = MirrorPopoverController(snapshot: {
            calls += 1
            return Snapshot(claude: ClaudeStatus(),codex: CodexStatus(tokensToday: calls),ts:0)
        }, fetchInfo: { _, callback in replies.append(callback) })
        for address in [a,b,a] {
            DeviceClient.host = address
            view.tick()
        }
        XCTAssertEqual(replies.count,3)
        replies[2](.success(DeviceInfo(ip:a,brightness:73)))
        replies[0](.failure(URLError(.timedOut)))
        replies[1](.success(DeviceInfo(ip:b,brightness:25)))
        XCTAssertEqual(view.mirror.codex.tokens,3)
        XCTAssertTrue(view.statusLabel.stringValue.contains(a))
        XCTAssertEqual(view.brightnessValueLabel.stringValue,"73%")
        view.tick()
        view.popoverDidClose(Notification(name:NSPopover.didCloseNotification))
        view.tick()
        replies[3](.success(DeviceInfo(ip:a,brightness:17)))
        XCTAssertEqual(view.brightnessValueLabel.stringValue,"73%")
        XCTAssertEqual(view.mirror.codex.tokens,5)
    }
}
