import Foundation
import XCTest
@testable import AIClockBridge

final class UpgradeServerTests: XCTestCase {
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
