import XCTest
@testable import AIClockBridge

final class PresentationTests: XCTestCase {
    func testCompactTokenCountUsesAdaptiveUnits() {
        XCTAssertEqual(compactTokenCount(864), "864")
        XCTAssertEqual(compactTokenCount(17_591), "17.6K")
        XCTAssertEqual(compactTokenCount(1_240_000), "1.2M")
    }

    func testRemainingQuotaConvertsAndClampsUsedPercent() {
        XCTAssertEqual(remainingQuotaPercent(17), 83)
        XCTAssertEqual(remainingQuotaPercent(0), 100)
        XCTAssertEqual(remainingQuotaPercent(120), 0)
        XCTAssertEqual(remainingQuotaPercent(-5), 100)
        XCTAssertNil(remainingQuotaPercent(nil))
    }
}
