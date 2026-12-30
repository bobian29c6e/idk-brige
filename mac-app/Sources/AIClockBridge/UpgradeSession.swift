import Foundation
import Network
import Security

// One serial transport per device. Never follow a device redirect.
final class UpgradeSession: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let inUse = NSError(domain: "OTA", code: 1, userInfo: [NSLocalizedDescriptionKey: "已有升级任务，请等待完成或取消"])
    static func valid(_ id: String) -> Bool {
        id.utf8.count == 12 && id.allSatisfy { $0.isASCII && $0.isHexDigit }
    }
    private let id: String
    private var ip: String
    private var canReplay = false
    private let queue = DispatchQueue(label: "OtakuLink.update")
    private static let failed = Data(#"{"code":"transport","error":"设备没有响应或地址已改变"}"#.utf8)

    init(ip: String, id: String) throws {
        guard IPv4Address(ip) != nil, Self.valid(id) else { throw URLError(.badURL) }
        self.ip = ip
        self.id = id
        super.init()
    }

    func request(_ action: String, _ body: Data, reply: @escaping (Data) -> Void) {
        let candidates = action == "status" ? DeviceClient.presence.devices.map(\.ip) : []
        queue.async { [self] in
            let result = perform(action, body, candidates)
            DispatchQueue.main.async { reply(result) }
        }
    }

    private func perform(_ action: String, _ data: Data, _ candidates: [String]) -> Data {
        if action == "key" { return vault(data) }
        guard ["status", "pair", "challenge", "upload", "cancel", "revoke"].contains(action)
        else { return Self.failed }
        if let result = send(ip, action, data) { return result }
        for host in candidates where host != ip && IPv4Address(host) != nil {
            if let result = send(host, action, data) {
                ip = host
                return result
            }
        }
        return Self.failed
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func pacedBody(_ data: Data) -> InputStream? {
        var reader: Unmanaged<CFReadStream>?
        var writer: Unmanaged<CFWriteStream>?
        CFStreamCreateBoundPair(nil, &reader, &writer, 1024)
        guard let input = reader?.takeRetainedValue(), let sink = writer?.takeRetainedValue() else { return nil }
        let pump = DispatchWorkItem {
            let output = sink as OutputStream
            output.open()
            defer { output.close() }
            data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                guard let start = bytes.bindMemory(to: UInt8.self).baseAddress else { return }
                var offset = 0
                while offset < data.count {
                    let n = output.write(start + offset, maxLength: min(1024, data.count - offset))
                    guard n > 0 else { return }
                    offset += n
                    if offset < data.count { Thread.sleep(forTimeInterval: 0.030) }
                }
            }
        }
        DispatchQueue.global(qos: .userInitiated).async(execute: pump)
        return input as InputStream
    }

    private func send(_ host: String, _ action: String, _ data: Data) -> Data? {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        // Leave the board time to accept an identical packet inside its 15s idle window.
        // Never replay the final boot switch or shorten the timeout on legacy firmware.
        let replayable = canReplay && action == "upload" && data.count > 72
        config.timeoutIntervalForResource = action == "status" ? 3 : (replayable ? 12 : 15)
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: URL(string: "http://\(host)/api/ota/\(action)")!)
        if action != "status" {
            req.httpMethod = "POST"
            if action == "upload", data.count > 1024 {
                guard let stream = Self.pacedBody(data) else { return nil }
                req.httpBodyStream = stream
                req.setValue(String(data.count), forHTTPHeaderField: "Content-Length")
            } else {
                req.httpBody = data
            }
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        final class Reply: @unchecked Sendable { var value: Data? }
        let result = Reply()
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: req) { body, response, _ in
            defer { done.signal() }
            if let status = (response as? HTTPURLResponse)?.statusCode, [200, 409, 413].contains(status), let body,
               var obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               obj["device_id"] as? String == self.id {
                if action == "status" {
                    self.canReplay = obj["retry_upload"] as? Bool == true
                    obj["bridge_block_size"] = 32768
                    result.value = try? JSONSerialization.data(withJSONObject: obj)
                } else { result.value = body }
            }
        }.resume()
        done.wait()
        req.httpBodyStream?.close()
        return result.value
    }

    private func vault(_ data: Data) -> Data {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "OtakuLink.OTA", kSecAttrAccount as String: id]
        var attrs = query
        var result: CFTypeRef?
        let status: OSStatus
        switch data.count {
        case 0:
            attrs[kSecReturnData as String] = true
            status = SecItemCopyMatching(attrs as CFDictionary, &result)
            if status == errSecItemNotFound { return Data("{}".utf8) }
        case 1: status = SecItemDelete(query as CFDictionary)
        case 32:
            attrs[kSecValueData as String] = data
            let added = SecItemAdd(attrs as CFDictionary, nil)
            status = added == errSecDuplicateItem ? SecItemUpdate(query as CFDictionary,
                [kSecValueData as String: data] as CFDictionary) : added
        default: return Self.failed
        }
        if status != errSecSuccess { return Data(#"{"error":"无法访问钥匙串"}"#.utf8) }
        let key = (result as? Data)?.map { String(format: "%02x", $0) }.joined() ?? ""
        return Data("{\"key\":\"\(key)\"}".utf8)
    }
}
