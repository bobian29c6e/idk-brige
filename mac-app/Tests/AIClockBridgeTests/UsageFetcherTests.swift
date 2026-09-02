import XCTest
@testable import AIClockBridge

final class UsageFetcherTests: XCTestCase {
    func testDefaultAutoRefreshIntervalIsOneMinute() {
        XCTAssertEqual(UsageFetcher.defaultAutoRefreshInterval, 60)
    }
}
