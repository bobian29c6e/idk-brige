import AppKit
import ImageIO
import UniformTypeIdentifiers

enum MusicAssetCodec {
    private static let rleMagic = Data([0x4F, 0x54, 0x4B, 0x52, 0x4C, 0x45, 0x31, 0x00])

    static func encodeRGB565RLE(_ rgb565: Data) -> Data {
        guard rgb565.count.isMultiple(of: 2), rgb565.count <= Int(UInt32.max) else {
            return Data()
        }
        let bytes = [UInt8](rgb565)
        let pixelCount = bytes.count / 2
        var encoded = Data(capacity: max(12, rgb565.count / 3))
        encoded.append(rleMagic)
        var size = UInt32(rgb565.count).littleEndian
        withUnsafeBytes(of: &size) { encoded.append(contentsOf: $0) }

        func runLength(at pixel: Int) -> Int {
            var length = 1
            while length < 128, pixel + length < pixelCount,
                  bytes[(pixel + length) * 2] == bytes[pixel * 2],
                  bytes[(pixel + length) * 2 + 1] == bytes[pixel * 2 + 1] {
                length += 1
            }
            return length
        }

        var pixel = 0
        while pixel < pixelCount {
            let run = runLength(at: pixel)
            if run >= 2 {
                encoded.append(0x80 | UInt8(run - 1))
                encoded.append(bytes[pixel * 2])
                encoded.append(bytes[pixel * 2 + 1])
                pixel += run
                continue
            }

            let literalStart = pixel
            pixel += 1
            while pixel - literalStart < 128, pixel < pixelCount,
                  runLength(at: pixel) < 2 {
                pixel += 1
            }
            let literalCount = pixel - literalStart
            encoded.append(UInt8(literalCount - 1))
            encoded.append(contentsOf: bytes[(literalStart * 2)..<(pixel * 2)])
        }
        return encoded
    }

    static func makeCoverJPEG(from data: Data, width: Int, height: Int) -> Data? {
        guard width > 0, height > 0,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        context.setFillColor(NSColor.black.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let scale = max(CGFloat(width) / CGFloat(image.width),
                        CGFloat(height) / CGFloat(image.height))
        let drawWidth = CGFloat(image.width) * scale
        let drawHeight = CGFloat(image.height) * scale
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: (CGFloat(width) - drawWidth) / 2,
                                       y: (CGFloat(height) - drawHeight) / 2,
                                       width: drawWidth, height: drawHeight))
        guard let cover = context.makeImage() else { return nil }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.72,
            kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: false],
        ]
        CGImageDestinationAddImage(destination, cover, properties as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
