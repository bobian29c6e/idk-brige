import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import AIClockBridge

final class MusicAssetCodecTests: XCTestCase {
    func testRGB565RLEUsesSharedWireFormat() {
        let pixels = Data([0x12, 0x34, 0x12, 0x34, 0xAB, 0xCD, 0xEF, 0x01])

        let encoded = MusicAssetCodec.encodeRGB565RLE(pixels)

        XCTAssertEqual(encoded, Data([
            0x4F, 0x54, 0x4B, 0x52, 0x4C, 0x45, 0x31, 0x00,
            0x08, 0x00, 0x00, 0x00,
            0x81, 0x12, 0x34,
            0x01, 0xAB, 0xCD, 0xEF, 0x01,
        ]))
    }

    func testCoverJPEGIsBaselineSizedAndSmallerThanRawRGB565() throws {
        let source = try XCTUnwrap(makeSourcePNG())

        let jpeg = try XCTUnwrap(MusicAssetCodec.makeCoverJPEG(from: source, width: 128, height: 128))
        let imageSource = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let properties = try XCTUnwrap(
            CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any])

        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 128)
        XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 128)
        XCTAssertEqual(Array(jpeg.prefix(2)), [0xFF, 0xD8])
        XCTAssertFalse(jpegContainsMarker(jpeg, marker: 0xC2),
                       "ESP JPEG decoder does not accept progressive JPEG")
        XCTAssertLessThan(jpeg.count, 128 * 128 * 2)
    }

    private func makeSourcePNG() -> Data? {
        guard let context = CGContext(data: nil, width: 32, height: 32,
                                      bitsPerComponent: 8, bytesPerRow: 32 * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        context.setFillColor(NSColor.systemGreen.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    private func jpegContainsMarker(_ data: Data, marker: UInt8) -> Bool {
        let bytes = [UInt8](data)
        guard bytes.count >= 2 else { return false }
        return (0..<(bytes.count - 1)).contains { bytes[$0] == 0xFF && bytes[$0 + 1] == marker }
    }
}
