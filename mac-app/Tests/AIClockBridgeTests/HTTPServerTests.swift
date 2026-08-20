import Foundation
import XCTest
@testable import AIClockBridge

final class HTTPServerTests: XCTestCase {
    func testSlowRouteDoesNotBlockOtherRequests() throws {
        let port = UInt16.random(in: 40_000...49_999)
        let slowEntered = expectation(description: "slow route entered")
        let slowRelease = DispatchSemaphore(value: 0)
        let fastFinished = expectation(description: "fast route finished")
        let server = HTTPServer(port: port, routes: [
            "/slow": {
                slowEntered.fulfill()
                _ = slowRelease.wait(timeout: .now() + 2)
                return Data("slow".utf8)
            },
            "/fast": { Data("fast".utf8) },
        ])
        try server.start()

        DispatchQueue.global().async {
            _ = try? Data(contentsOf: URL(string: "http://127.0.0.1:\(port)/slow")!)
        }
        wait(for: [slowEntered], timeout: 1)

        DispatchQueue.global().async {
            let data = try? Data(contentsOf: URL(string: "http://127.0.0.1:\(port)/fast")!)
            if data == Data("fast".utf8) { fastFinished.fulfill() }
        }
        let result = XCTWaiter.wait(for: [fastFinished], timeout: 0.3)
        slowRelease.signal()

        XCTAssertEqual(result, .completed)
        withExtendedLifetime(server) {}
    }
}
