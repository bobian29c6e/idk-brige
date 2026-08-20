import CoreGraphics
import XCTest
@testable import AIClockBridge

final class SpriteFramePackageTests: XCTestCase {
    func testEncodesHeaderAndBigEndianRGB565Pixels() throws {
        let width = 120
        let height = 120
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            rgba[index * 4] = 255
            rgba[index * 4 + 3] = 255
        }
        let image = rgba.withUnsafeMutableBytes { bytes in
            CGContext(data: bytes.baseAddress, width: width, height: height,
                      bitsPerComponent: 8, bytesPerRow: width * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        }

        let data = try XCTUnwrap(SpriteFramePackage.encode(frames: [image], delayMs: 180))

        XCTAssertEqual(Array(data.prefix(8)), Array("OTKSPR1\0".utf8))
        XCTAssertEqual(data[8], 120)
        XCTAssertEqual(data[9], 0)
        XCTAssertEqual(data[10], 120)
        XCTAssertEqual(data[11], 0)
        XCTAssertEqual(data[12], 1)
        XCTAssertEqual(data[14], 180)
        XCTAssertEqual(data[15], 0)
        XCTAssertEqual(data.count, 16 + width * height * 2)
        XCTAssertEqual(data[16], 0xF8)
        XCTAssertEqual(data[17], 0x00)
    }
}
