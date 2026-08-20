import CoreGraphics
import Foundation
import ImageIO

enum SpriteFramePackage {
    static let width = 120
    static let height = 120
    static let maxFrames = 8

    static func encode(frames: [CGImage], delayMs: Int) -> Data? {
        guard !frames.isEmpty, frames.count <= maxFrames,
              frames.allSatisfy({ $0.width == width && $0.height == height }) else {
            return nil
        }
        let safeDelay = min(2000, max(50, delayMs))
        var data = Data("OTKSPR1\0".utf8)
        appendUInt16LE(UInt16(width), to: &data)
        appendUInt16LE(UInt16(height), to: &data)
        data.append(UInt8(frames.count))
        data.append(0)
        appendUInt16LE(UInt16(safeDelay), to: &data)
        for frame in frames {
            guard appendRGB565(frame, to: &data) else { return nil }
        }
        return data
    }

    static func encode(gif: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(gif as CFData, nil) else { return nil }
        let count = min(CGImageSourceGetCount(source), maxFrames)
        guard count > 0 else { return nil }
        let frames = (0..<count).compactMap { CGImageSourceCreateImageAtIndex(source, $0, nil) }
        guard frames.count == count else { return nil }
        var delayMs = 150
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let gifProperties = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
            let delay = (gifProperties[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber)?.doubleValue
                ?? (gifProperties[kCGImagePropertyGIFDelayTime] as? NSNumber)?.doubleValue
            if let delay { delayMs = Int((delay * 1000).rounded()) }
        }
        return encode(frames: frames, delayMs: delayMs)
    }

    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8(value >> 8))
    }

    private static func appendRGB565(_ image: CGImage, to data: inout Data) -> Bool {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return false }
        data.reserveCapacity(data.count + width * height * 2)
        for index in 0..<(width * height) {
            let red = rgba[index * 4]
            let green = rgba[index * 4 + 1]
            let blue = rgba[index * 4 + 2]
            let pixel = (UInt16(red & 0xf8) << 8) |
                        (UInt16(green & 0xfc) << 3) |
                        UInt16(blue >> 3)
            data.append(UInt8(pixel >> 8))
            data.append(UInt8(pixel & 0xff))
        }
        return true
    }
}
