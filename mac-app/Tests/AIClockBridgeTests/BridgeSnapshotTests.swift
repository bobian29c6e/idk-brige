import Foundation
import XCTest
@testable import AIClockBridge

final class BridgeSnapshotTests: XCTestCase {
    func testComposeNestsOnlyRequestedModePayload() throws {
        let status = Data(#"{"ts":1,"claude":{"status":"idle"},"codex":{"status":"working"}}"#.utf8)
        let net = Data(#"{"seq":24,"rx":[1,2],"tx":[3,4]}"#.utf8)

        let data = try XCTUnwrap(BridgeSnapshot.compose(status: status, net: net))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(object["ts"] as? Int, 1)
        XCTAssertNotNil(object["net"] as? [String: Any])
        XCTAssertNil(object["music"])
    }

    func testComposeRejectsInvalidStatusJSON() {
        XCTAssertNil(BridgeSnapshot.compose(status: Data("not-json".utf8)))
    }
}
