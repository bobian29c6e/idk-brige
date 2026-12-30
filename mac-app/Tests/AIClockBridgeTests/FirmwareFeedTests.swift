import XCTest
import CryptoKit
@testable import AIClockBridge

final class FirmwareFeedTests: XCTestCase {
    @MainActor func testSignedCacheAndOfflineRecovery() async throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../firmware/build-ota-1.0.66+67/otakulink_JC4827W543_v1.bin")
        guard FileManager.default.fileExists(atPath: file.path) else { throw XCTSkip("Signed fixture not built") }
        let image = try Data(contentsOf: file)
        let package = try XCTUnwrap(FirmwarePackage(image))
        XCTAssertTrue(package.newer(than: "1.0.65+66"))
        for version in ["1.0.66+67","1.0.67+68","1.0.64+68","bad"] {
            XCTAssertFalse(package.newer(than: version))
        }
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        var downloads = 0
        var bytes = image
        let feed = FirmwareFeed(cache:cache) { url in
            if url.host == "github.com" { downloads += 1; return bytes }
            let hash = SHA256.hash(data: bytes).map{String(format:"%02x",$0)}.joined()
            let asset = FirmwareFeed.asset
            return Data("""
            {"draft":false,"prerelease":false,"assets":[{"name":"\(asset)","size":\(bytes.count),"digest":"sha256:\(hash)","browser_download_url":"https://github.com/\(FirmwareFeed.repo)/releases/download/test/\(asset)"}]}
            """.utf8)
        }
        await feed.check()
        await feed.check()
        XCTAssertEqual(downloads,1)
        XCTAssertEqual(feed.latest?.version,"1.0.66+67")
        bytes[3000] ^= 1
        await feed.check()
        XCTAssertTrue(feed.status.contains("验证失败"))
        XCTAssertEqual(try Data(contentsOf:cache),image)
        let offline = FirmwareFeed(cache:cache) { _ in throw URLError(.notConnectedToInternet) }
        await offline.check()
        XCTAssertEqual(offline.latest?.version,"1.0.66+67")
    }
}
