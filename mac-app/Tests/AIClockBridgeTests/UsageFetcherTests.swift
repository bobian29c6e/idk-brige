import XCTest
@testable import AIClockBridge

final class UsageFetcherTests: XCTestCase {
    func testDefaultAutoRefreshIntervalIsOneMinute() {
        XCTAssertEqual(UsageFetcher.defaultAutoRefreshInterval, 60)
    }

    func testQuotaWindowRequiresExplicitDuration() {
        XCTAssertNil(UsageFetcher.quotaWindow(seconds: nil))
        XCTAssertNil(UsageFetcher.quotaWindow(seconds: 24 * 3600))
        XCTAssertEqual(UsageFetcher.quotaWindow(seconds: 5 * 3600), "primary")
        XCTAssertEqual(UsageFetcher.quotaWindow(seconds: 7 * 86400), "weekly")
    }
}
