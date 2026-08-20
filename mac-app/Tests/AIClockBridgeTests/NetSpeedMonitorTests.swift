import XCTest
@testable import AIClockBridge

final class NetSpeedMonitorTests: XCTestCase {
    func testCounterDecreaseIsDiscarded() {
        XCTAssertNil(NetSpeedMonitor.counterDelta(current: 10, previous: 5_000_000_000))
    }

    func testCounterIncreaseReturnsDifference() {
        XCTAssertEqual(NetSpeedMonitor.counterDelta(current: 250, previous: 100), 150)
    }

    func testDownsampleAveragesOneMinuteIntoOneHundredTwentyPoints() {
        let samples = (0..<240).map {
            NetSpeedMonitor.Sample(rx: Double($0), tx: Double($0 * 10))
        }

        let result = NetSpeedMonitor.downsample(samples, maxPoints: 120)

        XCTAssertEqual(result.count, 120)
        XCTAssertEqual(result[0].rx, 0.5)
        XCTAssertEqual(result[0].tx, 5)
        XCTAssertEqual(result[119].rx, 238.5)
        XCTAssertEqual(result[119].tx, 2_385)
    }
}
