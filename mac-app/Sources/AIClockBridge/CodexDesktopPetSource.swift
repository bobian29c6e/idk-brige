import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct MinimalAsarArchive {
    enum ArchiveError: Error {
        case invalidHeader
        case invalidJSON
        case missingFile(String)
    }

    private struct Entry {
        let offset: Int
        let size: Int
    }

    private let data: Data
    private let dataOffset: Int
    private let entries: [String: Entry]

    init(url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    init(data: Data) throws {
        guard data.count >= 16 else { throw ArchiveError.invalidHeader }
        let headerSize = Int(Self.uint32LE(data, at: 4))
        let jsonSize = Int(Self.uint32LE(data, at: 12))
        guard headerSize >= 8, jsonSize > 0, data.count >= 8 + headerSize else { throw ArchiveError.invalidHeader }
        let headerData = data.subdata(in: 16..<(16 + jsonSize))
        guard let root = try JSONSerialization.jsonObject(with: headerData) as? [String: Any] else {
            throw ArchiveError.invalidJSON
        }
        var found: [String: Entry] = [:]
        Self.walk(node: root, prefix: "", into: &found)
        self.data = data
        self.dataOffset = 8 + headerSize
        self.entries = found
    }

    func fileSize(_ path: String) -> Int { entries[path]?.size ?? 0 }

    func filePaths() -> [String] {
        entries.keys.sorted()
    }

    func readFile(_ path: String) throws -> Data {
        guard let entry = entries[path] else { throw ArchiveError.missingFile(path) }
        let start = dataOffset + entry.offset
        let end = start + entry.size
        guard start >= 0, end <= data.count, start <= end else { throw ArchiveError.invalidHeader }
        return data.subdata(in: start..<end)
    }

    private static func walk(node: [String: Any], prefix: String, into entries: inout [String: Entry]) {
        guard let files = node["files"] as? [String: Any] else { return }
        for (name, value) in files {
            guard let child = value as? [String: Any] else { continue }
            let path = prefix.isEmpty ? name : "\(prefix)/\(name)"
            if child["files"] != nil {
                walk(node: child, prefix: path, into: &entries)
            } else if let size = (child["size"] as? NSNumber)?.intValue,
                      let offset = offsetValue(child["offset"]) {
                entries[path] = Entry(offset: offset, size: size)
            }
        }
    }

    private static func offsetValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private static func uint32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset]) |
        (UInt32(data[offset + 1]) << 8) |
        (UInt32(data[offset + 2]) << 16) |
        (UInt32(data[offset + 3]) << 24)
    }
}

struct CodexPetAnimationState: Equatable {
    let id: String
    let row: Int
    let frames: Int
    let durationMs: Int

    static let idle = CodexPetAnimationState(id: "idle", row: 0, frames: 6, durationMs: 1100)
    static let running = CodexPetAnimationState(id: "running", row: 7, frames: 6, durationMs: 820)
    static let waiting = CodexPetAnimationState(id: "waiting", row: 6, frames: 6, durationMs: 1010)
    static let failed = CodexPetAnimationState(id: "failed", row: 5, frames: 8, durationMs: 1220)
    static let review = CodexPetAnimationState(id: "review", row: 8, frames: 6, durationMs: 1030)
    static let waving = CodexPetAnimationState(id: "waving", row: 3, frames: 4, durationMs: 700)
    static let jumping = CodexPetAnimationState(id: "jumping", row: 4, frames: 5, durationMs: 840)
}

final class CodexDesktopPetSource {
    enum SourceError: Error {
        case appAsarMissing
        case assetModuleMissing
        case spriteMissing
        case imageDecodeFailed
        case animationBuildFailed
    }

    static let shared = CodexDesktopPetSource()

    private static let knownAvatarIDs: Set<String> = [
        "codex", "dewey", "fireball", "hoots", "rocky", "seedy", "stacky", "bsod", "null-signal",
    ]
    private static let frameW = 192
    private static let frameH = 208
    private static let columns = 8
    private static let rows = 11
    private static let targetW = 120
    private static let targetH = 120

    private let chatGPTAppURL: URL
    private let stateURL: URL
    private let configURL: URL
    private let fileManager: FileManager
    private let archiveLock = NSLock()
    private var archiveCache: MinimalAsarArchive?

    init(chatGPTAppURL: URL = URL(fileURLWithPath: "/Applications/ChatGPT.app"),
         stateURL: URL = URL(fileURLWithPath: ("~/.codex/.codex-global-state.json" as NSString).expandingTildeInPath),
         configURL: URL = URL(fileURLWithPath: ("~/.codex/config.toml" as NSString).expandingTildeInPath),
         fileManager: FileManager = .default) {
        self.chatGPTAppURL = chatGPTAppURL
        self.stateURL = stateURL
        self.configURL = configURL
        self.fileManager = fileManager
    }

    func selectedAvatarID() -> String {
        if let id = selectedAvatarIDFromConfig() {
            return id
        }
        guard let data = try? Data(contentsOf: stateURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "codex"
        }
        guard let value = obj["selected-avatar-id"], !(value is NSNull) else { return "codex" }
        guard let id = value as? String else { return "codex" }
        return Self.knownAvatarIDs.contains(id) ? id : "codex"
    }

    private func selectedAvatarIDFromConfig() -> String? {
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else { return nil }
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let equal = line.firstIndex(of: "=") else { continue }
            let key = line[..<equal].trimmingCharacters(in: .whitespaces)
            guard key == "selected-avatar-id" else { continue }
            var value = line[line.index(after: equal)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
                value.removeFirst()
                value.removeLast()
            }
            return Self.knownAvatarIDs.contains(value) ? value : nil
        }
        return nil
    }

    func animationState(status: String, needsInput: Bool) -> CodexPetAnimationState {
        if needsInput { return .waving }
        switch status {
        case "working", "running": return .running
        case "waiting": return .waiting
        case "failed", "error": return .failed
        case "review", "reviewing", "thinking": return .review
        case "waving": return .waving
        default: return .idle
        }
    }

    func spriteData(avatarID: String) throws -> Data {
        let archive = try archive()
        let path = try spritePath(avatarID: normalizedAvatarID(avatarID), in: archive)
        return try archive.readFile(path)
    }

    func buildAnimation(snapshot: Snapshot) throws -> PetAnimation {
        let avatar = selectedAvatarID()
        let data = try spriteData(avatarID: avatar)
        guard let sheet = Self.decodeImage(data) else { throw SourceError.imageDecodeFailed }
        let state = animationState(status: snapshot.codex.status, needsInput: snapshot.codex.needsInput)
        guard let animation = buildAnimation(sheet: sheet, state: state) else {
            throw SourceError.animationBuildFailed
        }
        return animation
    }

    func renderedFrames(snapshot: Snapshot) throws -> [CGImage] {
        let avatar = selectedAvatarID()
        let data = try spriteData(avatarID: avatar)
        guard let sheet = Self.decodeImage(data) else { throw SourceError.imageDecodeFailed }
        let state = animationState(status: snapshot.codex.status, needsInput: snapshot.codex.needsInput)
        return renderFrames(sheet: sheet, state: state)
    }

    func buildAnimation(sheet: CGImage, visualState: PetVisualState) -> PetAnimation? {
        let state: CodexPetAnimationState
        switch visualState {
        case .idle: state = .idle
        case .working: state = .running
        case .needsInput: state = .waving
        }
        return buildAnimation(sheet: sheet, state: state)
    }

    func buildAnimation(sheet: CGImage, state: CodexPetAnimationState) -> PetAnimation? {
        let frames = renderFrames(sheet: sheet, state: state)
        guard !frames.isEmpty,
              let gif = Self.encodeGIF(frames: frames, delayMs: delayMs(for: state)),
              let framePackage = SpriteFramePackage.encode(frames: frames, delayMs: delayMs(for: state)) else {
            return nil
        }
        return PetAnimation(gif: gif, frames: framePackage)
    }

    func renderFrames(sheet: CGImage, state: CodexPetAnimationState) -> [CGImage] {
        guard sheet.width >= Self.frameW * Self.columns,
              sheet.height >= Self.frameH * Self.rows else { return [] }
        let count = min(state.frames, SpriteFramePackage.maxFrames)
        let scale = min(CGFloat(Self.targetW) / CGFloat(Self.frameW),
                        CGFloat(Self.targetH) / CGFloat(Self.frameH))
        let drawW = CGFloat(Self.frameW) * scale
        let drawH = CGFloat(Self.frameH) * scale
        let drawRect = CGRect(x: (CGFloat(Self.targetW) - drawW) / 2,
                              y: (CGFloat(Self.targetH) - drawH) / 2,
                              width: drawW, height: drawH)
        var output: [CGImage] = []
        for frameIndex in 0..<count {
            let cropRect = CGRect(x: frameIndex * Self.frameW,
                                  y: state.row * Self.frameH,
                                  width: Self.frameW, height: Self.frameH)
            guard let frame = sheet.cropping(to: cropRect),
                  let ctx = CGContext(data: nil, width: Self.targetW, height: Self.targetH,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return []
            }
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: Self.targetW, height: Self.targetH))
            ctx.interpolationQuality = .high
            ctx.draw(frame, in: drawRect)
            guard let image = ctx.makeImage() else { return [] }
            output.append(image)
        }
        return output
    }

    private func normalizedAvatarID(_ id: String) -> String {
        Self.knownAvatarIDs.contains(id) ? id : "codex"
    }

    private func archive() throws -> MinimalAsarArchive {
        archiveLock.lock()
        defer { archiveLock.unlock() }
        if let archiveCache { return archiveCache }
        let resources = chatGPTAppURL.appendingPathComponent("Contents/Resources")
        let webview = resources.appendingPathComponent("webview.asar")
        let url = fileManager.fileExists(atPath: webview.path) ? webview : resources.appendingPathComponent("app.asar")
        guard fileManager.fileExists(atPath: url.path) else { throw SourceError.appAsarMissing }
        let archive = try MinimalAsarArchive(url: url)
        archiveCache = archive
        return archive
    }

    private func spritePath(avatarID: String, in archive: MinimalAsarArchive) throws -> String {
        let paths = archive.filePaths()
        func directSpritePath(for id: String) -> String? {
            let prefix = "webview/assets/\(id)-spritesheet-"
            // Newer builds include both a thumbnail sheet and the full animation.
            return paths.filter {
                $0.lowercased().hasPrefix(prefix) && $0.lowercased().hasSuffix(".webp")
            }.max { archive.fileSize($0) < archive.fileSize($1) }
        }
        if let selected = directSpritePath(for: avatarID) { return selected }

        let modules = paths.filter {
            $0.hasPrefix("webview/assets/") &&
            $0.split(separator: "/").last?.hasPrefix("codex-pet-assets-") == true &&
            $0.hasSuffix(".js")
        }
        guard !modules.isEmpty else {
            if let fallback = directSpritePath(for: "codex") { return fallback }
            throw SourceError.assetModuleMissing
        }
        let existing = Set(paths)
        var discovered: [String: String] = [:]

        for modulePath in modules {
            guard let text = try? String(decoding: archive.readFile(modulePath), as: UTF8.self) else { continue }
            for ref in Self.spriteReferences(in: text, modulePath: modulePath) where existing.contains(ref.path) {
                let file = ref.path.split(separator: "/").last.map(String.init) ?? ref.path
                let lowerFile = file.lowercased()
                for id in Self.knownAvatarIDs where lowerFile.hasPrefix("\(id)-spritesheet-") {
                    discovered[id] = ref.path
                }
                let prefix = String(text[..<ref.range.lowerBound].suffix(260))
                for id in Self.knownAvatarIDs where discovered[id] == nil {
                    if prefix.contains("\"\(id)\"") || prefix.contains("'\(id)'") ||
                        prefix.contains("\(id):") || prefix.contains("\(id)\":") {
                        discovered[id] = ref.path
                    }
                }
            }
        }

        if let selected = discovered[avatarID] { return selected }
        if let fallback = discovered["codex"] { return fallback }
        throw SourceError.spriteMissing
    }

    private static func spriteReferences(in text: String, modulePath: String) -> [(range: Range<String.Index>, path: String)] {
        let pattern = #"(?:\.\./|\./|/)?(?:webview/assets/|assets/)?[a-z0-9-]+-spritesheet-v[0-9]+-[^\"'`)]+\.webp"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: nsRange).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let ref = String(text[range])
            return (range, normalizeAssetReference(ref, modulePath: modulePath))
        }
    }

    private static func normalizeAssetReference(_ ref: String, modulePath: String) -> String {
        var value = ref
        while value.hasPrefix("./") { value.removeFirst(2) }
        while value.hasPrefix("../") { value.removeFirst(3) }
        if value.hasPrefix("/") { value.removeFirst() }
        if value.hasPrefix("webview/assets/") { return value }
        if value.hasPrefix("assets/") { return "webview/\(value)" }
        let base = modulePath.split(separator: "/").dropLast().joined(separator: "/")
        return base.isEmpty ? value : "\(base)/\(value)"
    }

    private static func decodeImage(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    private static func encodeGIF(frames: [CGImage], delayMs: Int) -> Data? {
        guard !frames.isEmpty else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData, UTType.gif.identifier as CFString, frames.count, nil) else { return nil }
        CGImageDestinationSetProperties(dest, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0],
        ] as CFDictionary)
        let delay = max(0.05, Double(delayMs) / 1000.0)
        let frameProps = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay],
        ] as CFDictionary
        for frame in frames { CGImageDestinationAddImage(dest, frame, frameProps) }
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private func delayMs(for state: CodexPetAnimationState) -> Int {
        max(50, state.durationMs / max(1, state.frames))
    }
}

final class CodexDesktopPetSyncCoordinator {
    static let shared = CodexDesktopPetSyncCoordinator(source: .shared) { animation, slot, deviceURL, completion in
        DeviceClient.uploadAnimation(animation, slot: slot, to: deviceURL, completion: completion)
    }

    typealias Uploader = (PetAnimation, String, URL, @escaping (Error?) -> Void) -> Void

    private struct Target: Equatable {
        let deviceURL: URL
        let petID: String
        let stateID: String
    }

    private struct CachedFrames {
        let petID: String
        let stateID: String
        let frames: [CGImage]
    }

    private let source: CodexDesktopPetSource
    private let uploader: Uploader
    private let deviceURL: () -> URL?
    private let lock = NSLock()
    private var desired: Target?
    private var synced: Target?
    private var lastDeviceFramesReady = true
    private var inFlight = false
    private var cachedFrames: CachedFrames?

    init(source: CodexDesktopPetSource, deviceURL: @escaping () -> URL? = { DeviceClient.baseURL },
         uploader: @escaping Uploader) {
        self.source = source
        self.deviceURL = deviceURL
        self.uploader = uploader
    }

    func update(snapshot: Snapshot, deviceFramesReady: Bool? = nil) {
        guard let deviceURL = deviceURL() else { return }
        let petID = source.selectedAvatarID()
        let state = source.animationState(status: snapshot.codex.status,
                                          needsInput: snapshot.codex.needsInput)
        let target = Target(deviceURL: deviceURL, petID: petID, stateID: state.id)
        lock.lock()
        desired = target
        if let deviceFramesReady { lastDeviceFramesReady = deviceFramesReady }
        let shouldSync = (synced != target || !lastDeviceFramesReady) && !inFlight
        if shouldSync { inFlight = true }
        lock.unlock()
        guard shouldSync else { return }

        let animation: PetAnimation
        do {
            animation = try source.buildAnimation(snapshot: snapshot)
        } catch {
            lock.lock()
            inFlight = false
            lock.unlock()
            return
        }
        uploader(animation, "codex", target.deviceURL) { [weak self] error in
            guard let self else { return }
            self.lock.lock()
            self.inFlight = false
            if error == nil {
                self.synced = target
                self.lastDeviceFramesReady = true
            }
            let retry = self.desired != self.synced || !self.lastDeviceFramesReady
            self.lock.unlock()
            if retry {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    self.syncDesired()
                }
            }
        }
    }

    func frames(snapshot: Snapshot) -> [CGImage]? {
        let petID = source.selectedAvatarID()
        let state = source.animationState(status: snapshot.codex.status,
                                          needsInput: snapshot.codex.needsInput)
        lock.lock()
        if let cachedFrames, cachedFrames.petID == petID, cachedFrames.stateID == state.id {
            let frames = cachedFrames.frames
            lock.unlock()
            return frames
        }
        lock.unlock()
        guard let frames = try? source.renderedFrames(snapshot: snapshot), !frames.isEmpty else { return nil }
        lock.lock()
        cachedFrames = CachedFrames(petID: petID, stateID: state.id, frames: frames)
        lock.unlock()
        return frames
    }

    private func syncDesired() {
        lock.lock()
        guard let target = desired, target.deviceURL == deviceURL(), !inFlight,
              synced != target || !lastDeviceFramesReady else {
            lock.unlock()
            return
        }
        inFlight = true
        lock.unlock()

        let animation: PetAnimation
        do {
            let data = try source.spriteData(avatarID: target.petID)
            guard let src = CGImageSourceCreateWithData(data as CFData, nil),
                  let sheet = CGImageSourceCreateImageAtIndex(src, 0, nil),
                  let built = source.buildAnimation(
                    sheet: sheet,
                    state: source.animationState(status: target.stateID, needsInput: false)
                  ) else {
                throw CodexDesktopPetSource.SourceError.animationBuildFailed
            }
            animation = built
        } catch {
            lock.lock()
            inFlight = false
            lock.unlock()
            return
        }
        uploader(animation, "codex", target.deviceURL) { [weak self] error in
            guard let self else { return }
            self.lock.lock()
            self.inFlight = false
            if error == nil {
                self.synced = target
                self.lastDeviceFramesReady = true
            }
            let retry = self.desired != self.synced || !self.lastDeviceFramesReady
            self.lock.unlock()
            if retry {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    self.syncDesired()
                }
            }
        }
    }
}
