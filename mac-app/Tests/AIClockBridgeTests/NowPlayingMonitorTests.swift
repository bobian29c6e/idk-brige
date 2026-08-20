import AppKit
import XCTest
@testable import AIClockBridge

final class NowPlayingMonitorTests: XCTestCase {
    func testJapaneseTitleRendersToDeviceBitmap() throws {
        let bitmap = try XCTUnwrap(NowPlayingMonitor.renderTextStrip(
            title: "あなたにおくるアイの歌",
            titleColor: .white,
            artist: "EGOIST",
            album: "Guilty Crown Original Tracks"))

        XCTAssertEqual(bitmap.count, NowPlayingMonitor.textW * NowPlayingMonitor.textH * 2)
        XCTAssertTrue(bitmap.contains { $0 != 0 })
    }
}
