import Foundation
import CryptoKit
import Security

struct FirmwarePackage {
    let version: String
    let bytes: Data

    static func parts(_ value: String) -> [Int]? {
        let fields = value.split(separator: "+", omittingEmptySubsequences: false)
        guard fields.count == 2 else { return nil }
        let numbers = fields[0].split(separator: ".", omittingEmptySubsequences: false) + [fields[1]]
        guard numbers.count == 4, numbers.prefix(3).allSatisfy({ $0.count <= 3 }),
              numbers[3].count <= 9, numbers.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        return numbers.compactMap { Int($0) }
    }

    func newer(than current: String) -> Bool {
        guard let a = Self.parts(current), let b = Self.parts(version) else { return false }
        return a.prefix(3).lexicographicallyPrecedes(b.prefix(3)) && a[3] < b[3]
    }

    // Verify the signed application before caching. The update window and the
    // board independently verify again against the actual model and partition.
    init?(_ data: Data) {
        guard (8192...1638400).contains(data.count), data.count % 4096 == 0,
              data[0] == 233, data[12] == 9, data[13] == 0, data[32..<36].elementsEqual([0x32,0x54,0xcd,0xab]),
              data[80..<112].prefix(while: { $0 != 0 }).elementsEqual("otakulink_JC4827W543_v1".utf8),
              let version = String(bytes: data[48..<80].prefix(while: { $0 != 0 }), encoding: .utf8),
              Self.parts(version) != nil else { return nil }
        let sig = Data(data.suffix(4096))
        let digest = Data(SHA256.hash(data: data.dropLast(4096)))
        var crc = UInt32.max
        for byte in sig.prefix(1196) {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 1 ? 0xedb88320 : 0) }
        }
        guard sig[1196..<1200].elementsEqual(withUnsafeBytes(of: (~crc).littleEndian) { Array($0) }),
              sig[0] == 231, sig[1] == 2, sig[4..<36] == digest,
              sig[1200..<1216].allSatisfy({ $0 == 0 }), sig[1216...].allSatisfy({ $0 == 255 }),
              let url = Bundle.main.url(forResource: "OTA", withExtension: "html") ??
                        Bundle.module.url(forResource: "OTA", withExtension: "html"),
              let html = try? String(contentsOf: url, encoding: .utf8),
              let start = html.range(of: "const spki='")?.upperBound,
              let der = Data(base64Encoded: String(html[start...].prefix { $0 != "'" })),
              let key = SecKeyCreateWithData(der as CFData, [kSecAttrKeyType: kSecAttrKeyTypeRSA,
                  kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary, nil),
              SecKeyVerifySignature(key, .rsaSignatureDigestPSSSHA256, digest as CFData,
                                    Data(sig[812..<1196].reversed()) as CFData, nil) else { return nil }
        self.version = version
        bytes = data
    }
}

@MainActor final class FirmwareFeed {
    static let shared = FirmwareFeed()
    static let repo = "bobian29c6e/idk-brige"
    static let asset = "otakulink_JC4827W543_v1.bin"
    private static let endpoint = URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!
    private let cache: URL
    private let fetch: (URL) async throws -> Data
    private var task: Task<Void, Never>?
    private var timer: Timer?
    private(set) var latest: FirmwarePackage?
    private(set) var status = "正在检查更新…"

    init(cache: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("com.otakulink.AIClockBridge/firmware.bin"),
         fetch: @escaping (URL) async throws -> Data = FirmwareFeed.download) {
        self.cache = cache
        self.fetch = fetch
    }

    nonisolated private static func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 40)
        request.setValue("OtakuLink-Bridge", forHTTPHeaderField: "User-Agent")
        let (stream, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url?.scheme == "https" else { throw URLError(.badServerResponse) }
        if http.statusCode == 404 && url.host == "api.github.com" { throw URLError(.fileDoesNotExist) }
        guard http.statusCode == 200, http.expectedContentLength <= 1638400 else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in stream {
            guard data.count < 1638400 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }

    func start() {
        guard timer == nil else { return }
        Task { await check() }
        timer = Timer.scheduledTimer(withTimeInterval: 21600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check() }
        }
    }

    func check() async {
        if let task { await task.value; return }
        let work = Task { await refresh() }
        task = work
        await work.value
        task = nil
    }

    private func refresh() async {
        if latest == nil, let size = try? cache.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size <= 1638400, let data = try? Data(contentsOf: cache) { latest = FirmwarePackage(data) }
        status = "正在检查更新…"
        struct Release: Decodable {
            struct Asset: Decodable { let name: String; let size: Int; let digest: String?; let browser_download_url: String }
            let draft: Bool, prerelease: Bool, assets: [Asset]
        }
        do {
            let release = try JSONDecoder().decode(Release.self, from: await fetch(Self.endpoint))
            guard !release.draft, !release.prerelease,
                  let item = release.assets.first(where: { $0.name == Self.asset }),
                  (8192...1638400).contains(item.size), item.size % 4096 == 0,
                  item.browser_download_url.hasPrefix("https://github.com/\(Self.repo)/releases/download/"),
                  let url = URL(string: item.browser_download_url) else { throw URLError(.badServerResponse) }
            func matches(_ bytes: Data) -> Bool {
                bytes.count == item.size && "sha256:" + SHA256.hash(data: bytes).map { String(format:"%02x",$0) }.joined() == item.digest
            }
            if let latest, matches(latest.bytes) { status = "已完成检查"; return }
            status = "正在下载更新…"
            let bytes = try await fetch(url)
            guard matches(bytes), let package = FirmwarePackage(bytes) else {
                status = "文件验证失败，请稍后重试"; return
            }
            if let latest, !package.newer(than: latest.version) { status = "已保留原更新包"; return }
            latest = package
            try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: cache, options: .atomic)
            status = "已完成检查"
        } catch let error as URLError where error.code == .fileDoesNotExist {
            status = "暂未发布更新"
        } catch {
            status = "暂时无法检查更新，请稍后重试"
        }
    }
}
