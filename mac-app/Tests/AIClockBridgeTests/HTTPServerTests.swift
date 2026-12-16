import Foundation
import XCTest
import Network
@testable import AIClockBridge

final class HTTPServerTests: XCTestCase {
    func testInvalidLengthsAreRejectedAndServerStillServesValidRequests() throws {
        let port = UInt16.random(in: 40_000...49_999)
        let server = HTTPServer(port: port, routes: ["/status": { Data("ok".utf8) }],
                                postRoutes: ["/event": { $0 }])
        try server.start()
        let invalid = [
            ("Content-Length: -1", "400"),
            ("Content-Length: 9223372036854775807", "413"),
            ("Content-Length: 999999999999999999999999", "400"),
            ("Content-Length: invalid", "400"),
            ("Content-Length: 1\r\nContent-Length: 2", "400"),
            ("Transfer-Encoding: chunked", "400"),
        ]
        for (header, code) in invalid {
            let response = request(port, "POST /event HTTP/1.1\r\nHost: localhost\r\n\(header)\r\n\r\n")
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 \(code)"), response)
        }
        let post = request(port, "POST /event HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhello")
        XCTAssertTrue(post.hasSuffix("hello"), post)
        let get = request(port, "GET /status HTTP/1.1\r\nHost: localhost\r\n\r\n")
        XCTAssertTrue(get.hasPrefix("HTTP/1.1 200"))
        XCTAssertTrue(get.hasSuffix("ok"))
        withExtendedLifetime(server) {}
    }

    private func request(_ port: UInt16, _ text: String) -> String {
        let done = expectation(description: "HTTP response")
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        var bytes = Data()
        func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                if let data { bytes.append(data) }
                if complete || error != nil { connection.cancel(); done.fulfill() }
                else { receive() }
            }
        }
        connection.stateUpdateHandler = { state in
            if case .ready = state {
                connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in receive() })
            } else if case .failed = state { done.fulfill() }
        }
        connection.start(queue: .main)
        wait(for: [done], timeout: 3)
        connection.cancel()
        return String(decoding: bytes, as: UTF8.self)
    }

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

extension HTTPServerTests {
    func testRepeatedSnapshotAndMalformedNextRequest() throws {
        let port = UInt16.random(in: 40000...49999)
        let server = HTTPServer(port: port, routes: ["/snapshot": { Data("ok".utf8) }])
        try server.start()
        let poll = "GET /snapshot HTTP/1.1\r\nConnection: keep-alive\r\n\r\n"
        let bad = "POST /event HTTP/1.1\r\nContent-Length: -1\r\n\r\n"
        let response = request(port, String(repeating: poll, count: 100) + bad)
        XCTAssertEqual(response.components(separatedBy: "Connection: keep-alive").count, 101)
        XCTAssertTrue(response.contains("okHTTP/1.1 400 Bad Request"))
        XCTAssertTrue(request(port, "GET /snapshot HTTP/1.1\r\n\r\n").contains("Connection: close"))
        withExtendedLifetime(server) {}
    }
}
