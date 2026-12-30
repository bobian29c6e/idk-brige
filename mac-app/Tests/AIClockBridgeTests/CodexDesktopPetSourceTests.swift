import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import AIClockBridge

final class CodexDesktopPetSourceTests: XCTestCase {
    func testSelectedAvatarReadsGlobalStateAndFallsBackToCodex() throws {
        let root = tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        let source = CodexDesktopPetSource(chatGPTAppURL: root, stateURL: state,
                                           configURL: root.appendingPathComponent("missing.toml"))

        try Data("{\"selected-avatar-id\":null}".utf8).write(to: state)
        XCTAssertEqual(source.selectedAvatarID(), "codex")

        try Data("{\"selected-avatar-id\":\"fireball\"}".utf8).write(to: state)
        XCTAssertEqual(source.selectedAvatarID(), "fireball")

        try Data("{\"selected-avatar-id\":\"custom-upload\"}".utf8).write(to: state)
        XCTAssertEqual(source.selectedAvatarID(), "codex")
    }

    func testSelectedAvatarReadsCurrentCodexConfigBeforeLegacyState() throws {
        let root = tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        let config = root.appendingPathComponent("config.toml")
        try Data("{\"selected-avatar-id\":\"fireball\"}".utf8).write(to: state)
        try Data("model = \"gpt-5.5\"\nselected-avatar-id = \"null-signal\"\n".utf8).write(to: config)
        let source = CodexDesktopPetSource(chatGPTAppURL: root, stateURL: state,
                                           configURL: config)

        XCTAssertEqual(source.selectedAvatarID(), "null-signal")
    }

    func testStatusMappingCoversCodexDesktopStates() {
        let root = tempDirectory()
        let source = CodexDesktopPetSource(chatGPTAppURL: root, stateURL: root,
                                           configURL: root.appendingPathComponent("missing.toml"))

        XCTAssertEqual(source.animationState(status: "idle", needsInput: false), .idle)
        XCTAssertEqual(source.animationState(status: "working", needsInput: false), .running)
        XCTAssertEqual(source.animationState(status: "waiting", needsInput: false), .waiting)
        XCTAssertEqual(source.animationState(status: "failed", needsInput: false), .failed)
        XCTAssertEqual(source.animationState(status: "review", needsInput: false), .review)
        XCTAssertEqual(source.animationState(status: "idle", needsInput: true), .waving)
    }

    func testMinimalAsarReadsNestedAssetFiles() throws {
        let files = [
            "webview/assets/codex-pet-assets-abc123.js": Data("module text".utf8),
            "webview/assets/codex-spritesheet-v6-def456.webp": Data([0, 1, 2, 3]),
        ]
        let asar = makeAsar(files: files)
        let archive = try MinimalAsarArchive(data: asar)

        XCTAssertEqual(String(data: try archive.readFile("webview/assets/codex-pet-assets-abc123.js"), encoding: .utf8), "module text")
        XCTAssertEqual(try archive.readFile("webview/assets/codex-spritesheet-v6-def456.webp"), Data([0, 1, 2, 3]))
        XCTAssertTrue(archive.filePaths().contains("webview/assets/codex-spritesheet-v6-def456.webp"))
    }

    func testDiscoversHashedSpriteFromAssetModuleWithoutHardCodingHash() throws {
        let root = tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let module = "export const pets={codex:{src:\"./codex-spritesheet-v6-a1b2c3.webp\"},fireball:{src:\"/assets/fireball-spritesheet-v5-f6f6.webp\"}};"
        let asar = makeAsar(files: [
            "webview/assets/codex-pet-assets-a1b2c3.js": Data(module.utf8),
            "webview/assets/codex-spritesheet-v6-a1b2c3.webp": Data([1, 2, 3]),
            "webview/assets/fireball-spritesheet-v5-f6f6.webp": Data([4, 5, 6]),
        ])
        try asar.write(to: resources.appendingPathComponent("app.asar"))
        let source = CodexDesktopPetSource(chatGPTAppURL: root,
                                           stateURL: root.appendingPathComponent("missing.json"),
                                           configURL: root.appendingPathComponent("missing.toml"))

        XCTAssertEqual(try source.spriteData(avatarID: "codex"), Data([1, 2, 3]))
        XCTAssertEqual(try source.spriteData(avatarID: "fireball"), Data([4, 5, 6]))
        XCTAssertEqual(try source.spriteData(avatarID: "unknown"), Data([1, 2, 3]))
    }

    func testDiscoversSpriteDirectlyWhenCurrentAppHasNoPetAssetModule() throws {
        let root = tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let asar = makeAsar(files: [
            "webview/assets/codex-spritesheet-v6-a1b2c3.webp": Data([1, 2, 3]),
            "webview/assets/null-signal-spritesheet-v7-z9y8x7.webp": Data([4, 5, 6]),
        ])
        try asar.write(to: resources.appendingPathComponent("app.asar"))
        let source = CodexDesktopPetSource(chatGPTAppURL: root,
                                           stateURL: root.appendingPathComponent("missing.json"),
                                           configURL: root.appendingPathComponent("missing.toml"))

        XCTAssertEqual(try source.spriteData(avatarID: "null-signal"), Data([4, 5, 6]))
    }

    func testSplitWebviewArchiveUsesFullSheetInsteadOfPreview() throws {
        let root = tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try makeAsar(files: ["main.js": Data([1])]).write(to: resources.appendingPathComponent("app.asar"))
        try makeAsar(files: [
            "webview/assets/null-signal-spritesheet-v7.a.webp": Data([1]),
            "webview/assets/null-signal-spritesheet-v7.b.webp": Data([2, 3]),
        ]).write(to: resources.appendingPathComponent("webview.asar"))
        let source = CodexDesktopPetSource(chatGPTAppURL: root)
        XCTAssertEqual(try source.spriteData(avatarID: "null-signal"), Data([2, 3]))
    }

    func testBuildAnimationCropsScalesAndEncodesDeviceFrames() throws {
        let sheet = try makeTestSheet()
        let root = tempDirectory()
        let source = CodexDesktopPetSource(chatGPTAppURL: root, stateURL: root,
                                           configURL: root.appendingPathComponent("missing.toml"))

        let animation = try XCTUnwrap(source.buildAnimation(sheet: sheet, visualState: .needsInput))
        let sourceFrames = try XCTUnwrap(CGImageSourceCreateWithData(animation.gif as CFData, nil))

        XCTAssertEqual(CGImageSourceGetCount(sourceFrames), 4)
        XCTAssertEqual(Array(animation.frames.prefix(8)), Array("OTKSPR1\0".utf8))
        XCTAssertEqual(animation.frames[8], 120)
        XCTAssertEqual(animation.frames[10], 120)
        XCTAssertEqual(animation.frames[12], 4)
        XCTAssertEqual(animation.frames.count, 16 + 4 * 120 * 120 * 2)

        let rendered = source.renderFrames(sheet: sheet, state: .waving)
        let first = try XCTUnwrap(CGImageSourceCreateImageAtIndex(sourceFrames, 0, nil))
        XCTAssertEqual(first.width, 120)
        XCTAssertEqual(first.height, 120)
        XCTAssertEqual(rgb(try XCTUnwrap(rendered.first), x: 60, y: 56), [3, 0, 0])
        XCTAssertEqual(rgb(try XCTUnwrap(rendered.first), x: 5, y: 5), [0, 0, 0])
    }

    func testCodexCoordinatorSerializesAndDeduplicatesSync() throws {
        let root = tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        try Data("{\"selected-avatar-id\":null}".utf8).write(to: state)
        let resources = root.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let sheet = try makeTestSheet()
        let sheetData = try XCTUnwrap(pngData(from: sheet))
        let asar = makeAsar(files: [
            "webview/assets/codex-pet-assets-z.js": Data("const x='codex-spritesheet-v6-z.webp'".utf8),
            "webview/assets/codex-spritesheet-v6-z.webp": sheetData,
        ])
        try asar.write(to: resources.appendingPathComponent("app.asar"))
        let source = CodexDesktopPetSource(chatGPTAppURL: root, stateURL: state,
                                           configURL: root.appendingPathComponent("missing.toml"))
        let uploader = RecordingUploader()
        let coordinator = CodexDesktopPetSyncCoordinator(source: source, deviceURL: { URL(string: "http://192.0.2.10") }, uploader: uploader.upload)
        let snapshot = Snapshot(claude: ClaudeStatus(), codex: CodexStatus(status: "working"), ts: 1)

        coordinator.update(snapshot: snapshot)
        coordinator.update(snapshot: snapshot)
        waitUntil { uploader.finishedCount == 1 }
        XCTAssertEqual(uploader.uploads.map(\.slot), ["codex"])

        coordinator.update(snapshot: snapshot)
        XCTAssertEqual(uploader.uploads.count, 1)

        coordinator.update(snapshot: snapshot)
        wait(seconds: 0.2)
        XCTAssertEqual(uploader.uploads.count, 1, "repeated polls after a successful upload must not cause a repeat upload")
    }

    func testCodexCoordinatorResyncsWhenDeviceLosesFramesOrTargetChanges() throws {
        let root = tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        try Data("{\"selected-avatar-id\":null}".utf8).write(to: state)
        let resources = root.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let sheet = try makeTestSheet()
        let sheetData = try XCTUnwrap(pngData(from: sheet))
        let asar = makeAsar(files: [
            "webview/assets/codex-pet-assets-z.js": Data("const pets={codex:{src:'codex-spritesheet-v6-z.webp'},fireball:{src:'fireball-spritesheet-v5-y.webp'}}".utf8),
            "webview/assets/codex-spritesheet-v6-z.webp": sheetData,
            "webview/assets/fireball-spritesheet-v5-y.webp": sheetData,
        ])
        try asar.write(to: resources.appendingPathComponent("app.asar"))
        let source = CodexDesktopPetSource(chatGPTAppURL: root, stateURL: state,
                                           configURL: root.appendingPathComponent("missing.toml"))
        let uploader = RecordingUploader()
        var selected = URL(string: "http://192.0.2.10")!
        let coordinator = CodexDesktopPetSyncCoordinator(source: source, deviceURL: { selected }, uploader: uploader.upload)
        var snapshot = Snapshot(claude: ClaudeStatus(), codex: CodexStatus(status: "working"), ts: 1)

        coordinator.update(snapshot: snapshot, deviceFramesReady: true)
        waitUntil { uploader.finishedCount == 1 }
        coordinator.update(snapshot: snapshot, deviceFramesReady: false)
        waitUntil { uploader.finishedCount == 2 }
        XCTAssertEqual(uploader.uploads.count, 2, "missing Codex RGB565 frames should force a resync")

        coordinator.update(snapshot: snapshot)
        wait(seconds: 0.2)
        XCTAssertEqual(uploader.uploads.count, 2)

        snapshot.codex.status = "idle"
        coordinator.update(snapshot: snapshot)
        waitUntil { uploader.finishedCount == 3 }
        XCTAssertEqual(uploader.uploads.count, 3, "changing Codex visual state should upload the new animation")

        try Data("{\"selected-avatar-id\":\"fireball\"}".utf8).write(to: state)
        coordinator.update(snapshot: snapshot)
        waitUntil { uploader.finishedCount == 4 }
        XCTAssertEqual(uploader.uploads.count, 4, "changing selected pet should upload the new pet")

        selected = URL(string: "http://192.0.2.11")!
        coordinator.update(snapshot: snapshot, deviceFramesReady: true)
        waitUntil { uploader.finishedCount == 5 }
        XCTAssertEqual(uploader.uploads.last?.deviceURL, selected)
        coordinator.update(snapshot: snapshot, deviceFramesReady: true)
        wait(seconds: 0.1)
        XCTAssertEqual(uploader.uploads.count, 5, "same device and state should still deduplicate")
    }

    private func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeAsar(files: [String: Data]) -> Data {
        func tree(_ paths: [String: Data]) -> [String: Any] {
            var root: [String: Any] = ["files": [String: Any]()]
            var offset = 0
            for path in paths.keys.sorted() {
                let parts = path.split(separator: "/").map(String.init)
                func insert(_ node: inout [String: Any], _ parts: ArraySlice<String>) {
                    let name = parts.first!
                    var filesNode = node["files"] as? [String: Any] ?? [:]
                    if parts.count == 1 {
                        filesNode[name] = ["size": paths[path]!.count, "offset": String(offset)]
                        offset += paths[path]!.count
                    } else {
                        var child = filesNode[name] as? [String: Any] ?? ["files": [String: Any]()]
                        insert(&child, parts.dropFirst())
                        filesNode[name] = child
                    }
                    node["files"] = filesNode
                }
                insert(&root, parts[...])
            }
            return root
        }
        let header = try! JSONSerialization.data(withJSONObject: tree(files), options: [.sortedKeys])
        var data = Data()
        appendUInt32LE(4, to: &data)
        appendUInt32LE(UInt32(header.count + 8), to: &data)
        appendUInt32LE(UInt32(header.count), to: &data)
        appendUInt32LE(UInt32(header.count), to: &data)
        data.append(header)
        for key in files.keys.sorted() { data.append(files[key]!) }
        return data
    }

    private func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 24) & 0xff))
    }

    private func makeTestSheet() throws -> CGImage {
        let width = 1536
        let height = 2288
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for row in 0..<11 {
            for col in 0..<8 {
                for y in 0..<208 {
                    for x in 0..<192 {
                        guard x >= 64, x < 128, y >= 72, y < 136 else { continue }
                        let px = col * 192 + x
                        let py = row * 208 + y
                        let offset = (py * width + px) * 4
                        rgba[offset] = UInt8(row)
                        rgba[offset + 1] = UInt8(col)
                        rgba[offset + 2] = 0
                        rgba[offset + 3] = 255
                    }
                }
            }
        }
        return try XCTUnwrap(rgba.withUnsafeMutableBytes { bytes in
            CGContext(data: bytes.baseAddress, width: width, height: height,
                      bitsPerComponent: 8, bytesPerRow: width * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        })
    }

    private func pngData(from image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    private func rgb(_ image: CGImage, x: Int, y: Int) -> [UInt8] {
        var pixel = [UInt8](repeating: 0, count: 4)
        pixel.withUnsafeMutableBytes { bytes in
            let ctx = CGContext(data: bytes.baseAddress, width: 1, height: 1,
                                bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.translateBy(x: CGFloat(-x), y: CGFloat(y - image.height + 1))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return Array(pixel[0...2])
    }

    private func waitUntil(_ predicate: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(2)
        while !predicate(), Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(predicate(), file: file, line: line)
    }

    private func wait(seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }
}

private final class RecordingUploader {
    private let lock = NSLock()
    private(set) var uploads: [(slot: String, animation: PetAnimation, deviceURL: URL)] = []
    private(set) var finishedCount = 0

    func upload(_ animation: PetAnimation, _ slot: String, _ deviceURL: URL, _ completion: @escaping (Error?) -> Void) {
        lock.lock()
        uploads.append((slot, animation, deviceURL))
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            self.lock.lock()
            self.finishedCount += 1
            self.lock.unlock()
            completion(nil)
        }
    }
}
