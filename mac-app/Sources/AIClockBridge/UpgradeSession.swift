import AppKit
import Network
import Security

// This listener is separate from the LAN status service. Never follow a device redirect.
final class UpgradeSession: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let inUse = NSError(domain: "OTA", code: 1, userInfo: [NSLocalizedDescriptionKey: "已有升级任务，请等待完成或取消"])
    static func valid(_ id: String) -> Bool {
        id.utf8.count == 12 && id.allSatisfy { $0.isASCII && $0.isHexDigit }
    }
    private let id: String
    private var ip: String
    private var server: HTTPServer!
    private let lock = NSLock()
    private var last = Date.distantPast
    var recent: Bool {
        guard lock.try() else { return true }
        defer { lock.unlock() }
        return Date().timeIntervalSince(last) < 35
    }
    private static let failed = Data(#"{"error":"设备没有响应或地址已改变"}"#.utf8)

    init(ip: String, id: String, manage: Bool) throws {
        guard IPv4Address(ip) != nil, Self.valid(id),
              let url = Bundle.main.url(forResource: "OTA", withExtension: "html") ??
                        Bundle.module.url(forResource: "OTA", withExtension: "html") else { throw URLError(.badURL) }
        let page = try Data(contentsOf: url)
        self.ip = ip
        self.id = id
        super.init()
        let base = "/" + UUID().uuidString + "/"
        var posts: [String: (Data) -> Data] = [:]
        for action in ["key", "status", "pair", "challenge", "upload", "cancel", "revoke"] {
            posts[base + action] = { [weak self] data in
                guard let self else { return Self.failed }
                self.lock.lock()
                defer { self.lock.unlock() }
                if action == "key" { return self.vault(data) }
                if action == "upload" { self.last = Date() }
                if action == "cancel" { self.last = .distantPast }
                if let result = self.send(self.ip, action, data) { return result }
                if action == "status" {
                    let candidates = DispatchQueue.main.sync { DeviceClient.presence.devices.map(\.ip) }
                    for host in candidates where host != self.ip && IPv4Address(host) != nil {
                        if let result = self.send(host, action, data) {
                            self.ip = host
                            return result
                        }
                    }
                }
                return Self.failed
            }
        }
        server = HTTPServer(port: 0, routes: [base: {page}], postRoutes: posts)
        try server.start { port in
            DispatchQueue.main.async {
                let fragment = id + "," + ip + (manage ? ",manage" : "")
                NSWorkspace.shared.open(URL(string: "http://127.0.0.1:\(port)\(base)#\(fragment)")!)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now()+900) { [weak self] in self?.expire() }
    }

    private func expire() {
        if recent { DispatchQueue.main.asyncAfter(deadline: .now()+60) { [weak self] in self?.expire() } }
        else { close() }
    }
    func close() { server.stop() }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    private func send(_ host: String, _ action: String, _ data: Data) -> Data? {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForResource = action == "status" ? 3 : 15
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: URL(string: "http://\(host)/api/ota/\(action)")!)
        if action != "status" {
            req.httpMethod = "POST"
            req.httpBody = data
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        final class Reply: @unchecked Sendable { var value: Data? }
        let result = Reply()
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: req) { body, response, _ in
            defer { done.signal() }
            if (response as? HTTPURLResponse)?.statusCode == 200, let body,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               obj["device_id"] as? String == self.id { result.value = body }
        }.resume()
        done.wait()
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
