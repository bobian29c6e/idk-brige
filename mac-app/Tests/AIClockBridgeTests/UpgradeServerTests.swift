import Foundation
import XCTest
@testable import AIClockBridge

final class UpgradeServerTests: XCTestCase {
    func testPacedFirmwareBody() throws {
        for length in [1025, 8192 + 72, 16384 + 72, 32768 + 72] {
            let data = Data((0..<length).map { UInt8(truncatingIfNeeded: $0) })
            let start = ProcessInfo.processInfo.systemUptime
            let stream = try XCTUnwrap(UpgradeSession.pacedBody(data))
            stream.open()
            defer { stream.close() }
            var result = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { XCTAssertEqual(n, 0); break }
                result.append(contentsOf: buf.prefix(n))
            }
            XCTAssertEqual(result, data)
            XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - start,
                                        Double((length - 1) / 1024) * 0.029)
        }
    }

    func testPrivatePageAndChunk() throws {
        let chunk = Data(repeating: 0xa5, count: 32768+72)
        let server = HTTPServer(port: 0, routes: ["/random/": { Data("private".utf8) }],
                                postRoutes: ["/random/upload": { $0 }])
        defer { server.stop() }
        let page = expectation(description: "page")
        let data = expectation(description: "binary")
        try server.start { port in
            let url = URL(string: "http://127.0.0.1:\(port)/random/")!
            URLSession.shared.dataTask(with: url) { body, response, _ in
                XCTAssertEqual(body, Data("private".utf8))
                let http = response as? HTTPURLResponse
                XCTAssertEqual(http?.mimeType, "text/html")
                XCTAssertNil(http?.value(forHTTPHeaderField: "Access-Control-Allow-Origin"))
                page.fulfill()
            }.resume()
            var req = URLRequest(url: url.appendingPathComponent("upload"))
            req.httpMethod = "POST"
            req.httpBody = chunk
            URLSession.shared.dataTask(with: req) { body, _, _ in
                XCTAssertEqual(body, chunk)
                data.fulfill()
            }.resume()
        }
        wait(for: [page,data], timeout: 6)
    }
}
