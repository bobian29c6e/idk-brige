import Foundation

// Talks to the ESP32-S3 display's own HTTP API, so everything the device's web
// page can do (switch display, set bridge host, upload/reset pet GIFs) is
// available straight from the menu bar. Device address persists in defaults.

struct DeviceInfo {
    var petSpaceError = false
    var firmware = ""
    var deviceID = ""
    var otaID = ""
    var ip = ""
    var ssid = ""
    var bridge = ""
    var bridgeError = ""
    var bridgeFailures = 0
    var elapsedMS = 0
    var mode = "codex"
    var effective = "codex"
    var showing = ""
    var lastUpdateS = -1    // seconds since the device last got /status data, -1 = never
    var spriteRev = 0       // bumped by the device on animation change
    var brightness = 100    // backlight 0-100 (0 = off)
    var codexCustomSprite = false
    var codexFramesReady = false
    var codexW = 120, codexH = 120

    static func parse(json obj: [String: Any]) throws -> DeviceInfo {
        guard obj["mode"] is String, obj["sprite_rev"] != nil else {
            throw NSError(domain: "DeviceClient", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "设备响应解析失败"])
        }
        var info = DeviceInfo()
        info.petSpaceError = obj["pet_space_error"] as? Bool == true
        info.firmware = obj["firmware"] as? String ?? ""
        if let id = obj["device_id"] as? String, UpgradeSession.valid(id) {
            info.deviceID = id.lowercased()
            if obj["ota"] as? Bool == true { info.otaID = id }
        }
        info.ip = obj["ip"] as? String ?? ""
        info.ssid = obj["ssid"] as? String ?? ""
        info.bridge = obj["bridge"] as? String ?? ""
        info.bridgeError = obj["wifi_connected"] as? Bool == false ? "wifi" : obj["bridge_error"] as? String ?? ""
        info.bridgeFailures = obj["bridge_failures"] as? Int ?? 0
        info.elapsedMS = obj["bridge_elapsed_ms"] as? Int ?? 0
        info.mode = obj["mode"] as? String ?? "codex"
        info.effective = obj["effective"] as? String ?? info.mode
        info.showing = obj["showing"] as? String ?? info.effective
        let uptimeMs = (obj["uptime_ms"] as? NSNumber)?.int64Value ?? 0
        let lastUpdateMs = (obj["last_update_ms"] as? NSNumber)?.int64Value ?? 0
        info.lastUpdateS = lastUpdateMs > 0 ? Int(max(0, uptimeMs - lastUpdateMs) / 1000) : -1
        info.spriteRev = (obj["sprite_rev"] as? NSNumber)?.intValue ?? 0
        info.brightness = (obj["brightness"] as? NSNumber)?.intValue ?? 100
        let codex = obj["codex"] as? [String: Any]
        info.codexCustomSprite = codex?["custom_sprite"] as? Bool
            ?? codex?["custom"] as? Bool ?? false
        info.codexFramesReady = codex?["frames_ready"] as? Bool ?? false
        info.codexW = (codex?["w"] as? NSNumber)?.intValue ?? 120
        info.codexH = (codex?["h"] as? NSNumber)?.intValue ?? 120
        return info
    }
}

final class DeviceClient {
    static var presence = DevicePresence()

    static func observePoll(path: String, ip: String) {
        let devicePaths: Set<String> = ["/status", "/snapshot"]
        guard devicePaths.contains(path), ip != "127.0.0.1", ip != "::1", !ip.isEmpty else { return }
        // Register every polling ESP independently of the selected control target.
        // Confirm its API before listing it: browsers can also request /status.
        if presence.observe(ip: ip, at: Date()) {
            FileHandle.standardError.write(Data("[devices] checking polling source \(ip)\n".utf8))
            verifyDevice(ip: ip) { ok in
                guard ok else {
                    FileHandle.standardError.write(Data("[devices] ESP identity not confirmed for \(ip); retry on later poll\n".utf8))
                    return
                }
                presence.confirm(ip: ip)
                FileHandle.standardError.write(Data("[devices] confirmed ESP \(ip)\n".utf8))
            }
        }
        if isManuallySelected, baseURL?.host != ip { return }
        devicePollAt = Date()
        lastSeenIP = ip
        if baseURL?.host != ip { host = ip }
    }

    static let allowedModes = ["codex"]
    private static let hostKey = "device_host"
    private static let lastSeenKey = "device_last_seen"
    private static let manualHostKey = "device_manual_host"
    static var preferences = UserDefaults.standard

    static var isManuallySelected: Bool {
        !(preferences.string(forKey: manualHostKey) ?? "").isEmpty
    }

    static func selectManually(_ address: String) {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        preferences.set(value, forKey: manualHostKey)
        preferences.set(value, forKey: hostKey)
        devicePollAt = .distantPast
        lastSeenIP = ""
    }

    static func enableAutomaticSelection() {
        preferences.removeObject(forKey: manualHostKey)
    }

    static var host: String {
        get {
            if isManuallySelected { return preferences.string(forKey: manualHostKey) ?? "" }
            return preferences.string(forKey: hostKey) ?? ""
        }
        set {
            // Also protects against discovery callbacks started before a manual choice.
            guard !isManuallySelected || newValue == host else { return }
            preferences.set(newValue, forKey: hostKey)
        }
    }

    /// Last LAN address that polled our /status — i.e. the clock itself.
    static var lastSeenIP: String {
        get { preferences.string(forKey: lastSeenKey) ?? "" }
        set { preferences.set(newValue, forKey: lastSeenKey) }
    }

    static var baseURL: URL? {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { return nil }
        return URL(string: h.hasPrefix("http") ? h : "http://\(h)")
    }

    /// GET /api/info
    static func fetchInfo(target: URL? = nil, completion: @escaping (Result<DeviceInfo, Error>) -> Void) {
        guard let base = target ?? baseURL else {
            completion(.failure(Self.noHostError))
            return
        }
        var req = URLRequest(url: base.appendingPathComponent("api/info"), cachePolicy: .reloadIgnoringLocalCacheData)
        req.timeoutInterval = 5
        URLSession.shared.dataTask(with: req) { data, _, error in
            var result: Result<DeviceInfo, Error>
            if let error = error {
                result = .failure(error)
            } else if let data = data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                do {
                    let info = try DeviceInfo.parse(json: obj)
                    result = .success(info)
                } catch {
                    result = .failure(error)
                }
            } else {
                result = .failure(Self.badResponseError)
            }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    /// POST /api/display  mode=codex
    static func setDisplayMode(_ mode: String, completion: @escaping (Error?) -> Void) {
        guard allowedModes.contains(mode) else {
            completion(NSError(domain: "DeviceClient", code: 3,
                               userInfo: [NSLocalizedDescriptionKey: "不支持的显示模式：\(mode)"]))
            return
        }
        postForm(path: "api/display", fields: ["mode": mode], completion: completion)
    }

    /// POST /api/bridge  host=ip:port
    static func setBridgeHost(_ bridgeHost: String, completion: @escaping (Error?) -> Void) {
        guard let target = baseURL else { completion(noHostError); return }
        postForm(path: "api/bridge", fields: ["host": bridgeHost], target: target) { error in
            if error == nil { preferences.set(bridgeHost, forKey: pairingKey(target)) }
            completion(error)
        }
    }

    /// POST /api/brightness  level=0-100 (0 = backlight off); device persists it
    static func setBrightness(_ level: Int, completion: @escaping (Error?) -> Void) {
        postForm(path: "api/brightness", fields: ["level": String(level)], completion: completion)
    }

    /// Uploads the original GIF for desktop mirroring, then the same decoded
    /// frames as RGB565 for deterministic playback on the ESP display.
    static func uploadGif(_ gif: Data, slot: String, completion: @escaping (Error?) -> Void) {
        guard let frames = SpriteFramePackage.encode(gif: gif) else {
            completion(NSError(domain: "DeviceClient", code: 4,
                               userInfo: [NSLocalizedDescriptionKey: "无法生成设备桌宠帧包"]))
            return
        }
        uploadAnimation(PetAnimation(gif: gif, frames: frames), slot: slot,
                        completion: completion)
    }

    static func uploadAnimation(_ animation: PetAnimation, slot: String, to deviceURL: URL? = nil,
                                completion: @escaping (Error?) -> Void) {
        guard let base = deviceURL ?? baseURL else {
            completion(Self.noHostError)
            return
        }
        var req = URLRequest(url: base.appendingPathComponent("sprite/\(slot)"))
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        let transaction = UUID().uuidString
        req.setValue(transaction, forHTTPHeaderField: "X-Pet-Transaction")
        let boundary = "aiclock-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"pet.gif\"\r\n".utf8))
        body.append(Data("Content-Type: image/gif\r\n\r\n".utf8))
        body.append(animation.gif)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        req.httpBody = body
        run(req) { error in
            guard error == nil else { completion(error); return }
            uploadFramePackage(animation.frames, slot: slot, to: base, transaction: transaction, completion: completion)
        }
    }

    static func uploadFramePackage(_ frames: Data, slot: String, to deviceURL: URL? = nil, transaction: String? = nil,
                                   completion: @escaping (Error?) -> Void) {
        guard let base = deviceURL ?? baseURL else {
            completion(Self.noHostError)
            return
        }
        var req = URLRequest(url: base.appendingPathComponent("sprite/\(slot)/frames"))
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(transaction, forHTTPHeaderField: "X-Pet-Transaction")
        req.httpBody = frames
        run(req, completion: completion)
    }


    static func codexFramesNeedSync(_ info: DeviceInfo) -> Bool {
        !info.codexFramesReady
    }

    static func syncMissingSpriteFrames(snapshotProvider: @escaping () -> Snapshot) {
        let selected = baseURL
        fetchInfo { result in
            guard baseURL == selected, case let .success(info) = result else { return }
            if codexFramesNeedSync(info) {
                CodexDesktopPetSyncCoordinator.shared.update(
                    snapshot: snapshotProvider(),
                    deviceFramesReady: false)
            }
        }
    }

    /// POST /sprite/codex/reset — back to the compiled-in animation.
    static func resetSprite(slot: String, completion: @escaping (Error?) -> Void) {
        postForm(path: "sprite/\(slot)/reset", fields: [:], completion: completion)
    }

    /// GET /sprite/codex — returns the active custom GIF. Built-in
    /// sprites intentionally return 404; the desktop app then uses its bundled
    /// copy of the same default animation.
    static func fetchSpriteGif(slot: String, completion: @escaping (Result<Data, Error>) -> Void) {
        guard let base = baseURL else {
            completion(.failure(Self.noHostError))
            return
        }
        var req = URLRequest(url: base.appendingPathComponent("sprite/\(slot)"))
        req.timeoutInterval = 30
        URLSession.shared.dataTask(with: req) { data, resp, error in
            var result: Result<Data, Error>
            if let error = error {
                result = .failure(error)
            } else if let data = data, (resp as? HTTPURLResponse)?.statusCode == 200, data.count > 1 {
                result = .success(data)
            } else {
                result = .failure(Self.badResponseError)
            }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    // MARK: - internals

    private static func postForm(path: String, fields: [String: String], target: URL? = nil,
                                 completion: @escaping (Error?) -> Void) {
        guard let base = target ?? baseURL else {
            completion(Self.noHostError)
            return
        }
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        req.httpBody = Data(fields.map { k, v in
            "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v)"
        }.joined(separator: "&").utf8)
        run(req, completion: completion)
    }

    private static func run(_ req: URLRequest, completion: @escaping (Error?) -> Void) {
        URLSession.shared.dataTask(with: req) { data, resp, error in
            var err = error
            if err == nil, let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let msg = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                err = NSError(domain: "DeviceClient", code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "设备返回 HTTP \(http.statusCode) \(msg)"])
            }
            DispatchQueue.main.async { completion(err) }
        }.resume()
    }

    private static var noHostError: NSError {
        NSError(domain: "DeviceClient", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "未设置设备地址，请先在菜单里填写设备 IP"])
    }

    private static var badResponseError: NSError {
        NSError(domain: "DeviceClient", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "设备响应解析失败"])
    }

    // MARK: - discovery / pairing

    /// Checks whether `ip` answers like our clock (GET /api/info with the
    /// expected JSON shape).
    static func verifyDevice(ip: String, timeout: TimeInterval = 2,
                             completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: "http://\(ip)/api/info") else {
            completion(false)
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let ok = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                .map { $0["mode"] is String && $0["sprite_rev"] != nil } ?? false
            DispatchQueue.main.async { completion(ok) }
        }.resume()
    }

    /// Finds the clock and pairs (sets `host`). Strategy:
    ///  1. the address that most recently polled our /status (no scanning);
    ///  2. the currently configured host, re-verified;
    ///  3. sweep this Mac's /24 subnet for /api/info (covers a factory-fresh
    ///     device that has WiFi but no bridge configured yet).
    static func autoPair(progress: @escaping (String) -> Void,
                         completion: @escaping (String?) -> Void) {
        if isManuallySelected {
            let selected = host
            guard let ip = baseURL?.host else { completion(nil); return }
            verifyDevice(ip: ip) { ok in completion(ok && host == selected ? selected : nil) }
            return
        }
        var candidates: [String] = []
        if !lastSeenIP.isEmpty { candidates.append(lastSeenIP) }
        let configured = host.split(separator: ":").first.map(String.init) ?? host
        if !configured.isEmpty, !candidates.contains(configured) { candidates.append(configured) }

        func tryNext() {
            guard !isManuallySelected else { completion(nil); return }
            guard let ip = candidates.first else {
                scanSubnet(progress: progress, completion: completion)
                return
            }
            candidates.removeFirst()
            progress("验证 \(ip)…")
            verifyDevice(ip: ip) { ok in
                guard !isManuallySelected else { completion(nil); return }
                if ok {
                    host = ip
                    completion(ip)
                } else {
                    tryNext()
                }
            }
        }
        tryNext()
    }

    /// Parallel sweep of the local /24 (254 hosts, ~0.8s timeout each,
    /// 32-wide). Only used when the passive route came up empty.
    private static func scanSubnet(progress: @escaping (String) -> Void,
                                   completion: @escaping (String?) -> Void) {
        guard let myIP = localIPv4(),
              let prefixEnd = myIP.range(of: ".", options: .backwards)?.lowerBound else {
            completion(nil)
            return
        }
        let prefix = String(myIP[..<prefixEnd])
        progress("扫描 \(prefix).1-254…")
        let session: URLSession = {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 0.8
            cfg.httpMaximumConnectionsPerHost = 1
            return URLSession(configuration: cfg)
        }()
        let group = DispatchGroup()
        let lock = NSLock()
        var found: String?
        let sem = DispatchSemaphore(value: 32)
        DispatchQueue.global(qos: .utility).async {
            for n in 1...254 {
                let ip = "\(prefix).\(n)"
                if ip == myIP { continue }
                sem.wait()
                lock.lock()
                let alreadyFound = found != nil
                lock.unlock()
                if alreadyFound { sem.signal(); continue }
                group.enter()
                let task = session.dataTask(with: URL(string: "http://\(ip)/api/info")!) { data, _, _ in
                    let ok = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                        .map { $0["mode"] is String && $0["sprite_rev"] != nil } ?? false
                    if ok {
                        lock.lock()
                        if found == nil { found = ip }
                        lock.unlock()
                    }
                    sem.signal()
                    group.leave()
                }
                task.resume()
            }
            group.notify(queue: .main) {
                guard !isManuallySelected else { completion(nil); return }
                if let ip = found { host = ip }
                completion(found)
            }
        }
    }

    // MARK: - pairing watchdog

    /// Stamped on every device poll of our /status|/snapshot (see main.swift).
    static var devicePollAt = Date.distantPast

    private static var checks: [String: BridgeRecovery] = [:]
    private static var nextDiscovery = Date.distantPast
    static func recoveryStatus(_ ip: String) -> String { checks[ip]?.message ?? "" }

    private static func pairingKey(_ target: URL) -> String {
        "paired_bridge.\(target.host ?? ""):\(target.port ?? 80)"
    }

    // IP keys are discovery hints. Once learned, the board ID follows DHCP moves.
    private static func identityKey(_ key: String) -> String { "identity." + key }

    static func priorPairing(for info: DeviceInfo, key: String, manual: Bool) -> String? {
        let id = info.deviceID
        let identity = preferences.string(forKey: identityKey(key))
        if identity == id { return key }
        if !id.isEmpty {
            let records = preferences.dictionaryRepresentation()
            if let match = records.first(where: {
                $0.key.hasPrefix("identity.paired_bridge.") && $0.value as? String == id
            }) {
                return String(match.key.dropFirst("identity.".count))
            }
            // Legacy preferences had no board IDs. Only migrate a manually selected,
            // disconnected board with exactly one matching unclaimed local pairing.
            if manual, identity == nil, records[key] == nil, !info.bridge.isEmpty,
               info.bridgeError == "connect", info.bridgeFailures >= 3,
               info.lastUpdateS < 0 || info.lastUpdateS >= 10 {
                let matches = records.keys.filter {
                    $0.hasPrefix("paired_bridge.") && records[$0] as? String == info.bridge
                }
                if matches.count == 1, records[identityKey(matches[0])] == nil {
                    return matches[0]
                }
            }
        }
        return (identity ?? "").isEmpty ? key : nil
    }

    private static func remember(_ address: String, key: String, id: String, prior: String?) {
        preferences.set(address, forKey: key)
        preferences.set(id, forKey: identityKey(key))
        guard !id.isEmpty else { return }
        if let prior, prior != key {
            preferences.removeObject(forKey: prior)
            preferences.removeObject(forKey: identityKey(prior))
        }
    }

    static func healPairingIfNeeded(port: UInt16) {
        let now = Date()
        let entries = presence.devices
        var targets = Set(entries.map(\.ip))
        // A restart after DHCP renewal can leave every display pointing at the old IP.
        for key in preferences.dictionaryRepresentation().keys where key.hasPrefix("paired_bridge.") && key.hasSuffix(":80") {
            let ip = String(key.dropFirst("paired_bridge.".count).dropLast(3))
            if usableLANIPv4(ip) { targets.insert(ip) }
        }
        if let selected = baseURL?.host { targets.insert(selected) }
        // Preserve the slow discovery fallback without scanning on every retry.
        if !isManuallySelected, now >= nextDiscovery, now.timeIntervalSince(devicePollAt) > 180 {
            nextDiscovery = now.addingTimeInterval(300)
            autoPair(progress: { _ in }) { _ in }
        }
        for ip in targets {
            guard usableLANIPv4(ip), let local = routedIPv4(to: ip),
                  let target = baseURL?.host == ip ? baseURL : URL(string: "http://\(ip)") else { continue }
            let key = pairingKey(target)
            let known = preferences.string(forKey: key)
            let online = entries.contains { $0.ip == ip && $0.isOnline(at: now) }
            if target != baseURL && known == "\(local):\(port)" && !entries.contains(where: { $0.ip == ip }) { continue }
            checkPairing(target: target, port: port, online: online, local: local)
        }
    }

    static func checkPairing(target: URL, port: UInt16, online: Bool, local: String,
                             route: @escaping (String) -> String? = routedIPv4,
                             completion: @escaping () -> Void = {}) {
        guard let ip = target.host else { completion(); return }
        let address = "\(local):\(port)"
        let key = pairingKey(target)
        let known = preferences.string(forKey: key)
        // Learn IDs even for healthy pairings created before the upgrade.
        let identified = preferences.string(forKey: identityKey(key)) != nil
        guard checks[ip, default: BridgeRecovery()].begin(address: address, now: Date(),
            online: online && identified, known: known) else { completion(); return }
        let wasSelected = target == baseURL
        fetchInfo(target: target) { result in
            func finish(_ reason: String, failed: Bool = false) {
                checks[ip]?.finish(reason, failed: failed, now: Date())
                completion()
            }
            guard case let .success(info) = result, info.ip == ip else {
                finish("设备不可达或响应异常", failed: true); return
            }
            guard (!wasSelected || baseURL == target), route(ip) == local,
                  preferences.string(forKey: key) == known,
                  info.bridgeError != "wifi" else { finish("等待网络稳定"); return }
            let prior = priorPairing(for: info, key: key, manual: isManuallySelected && target == baseURL && !online)
            let previous = prior.flatMap { preferences.string(forKey: $0) }
            if info.bridge == address {
                remember(address, key: key, id: info.deviceID, prior: prior)
                finish(info.diagnosis(expected: address), failed: info.lastUpdateS < 0 || info.lastUpdateS > 10)
                return
            }
            if !info.bridge.isEmpty && info.bridge != previous, let prior, prior == key {
                preferences.removeObject(forKey: key)
                preferences.removeObject(forKey: identityKey(key))
            }
            guard BridgeRecovery.shouldUpdate(current: info.bridge, desired: address,
                   known: previous, selected: target == baseURL && prior != nil) else {
                finish(info.diagnosis(expected: address)); return
            }
            postForm(path: "api/bridge", fields: ["host": address], target: target) { error in
                if error == nil, preferences.string(forKey: key) == known,
                   prior.map({ preferences.string(forKey: $0) == previous }) ?? true {
                    remember(address, key: key, id: info.deviceID, prior: prior)
                    FileHandle.standardError.write(Data("[recovery] ESP \(ip) bridge \(info.bridge) -> \(address)\n".utf8))
                }
                finish(error == nil ? "地址已更新，等待回连" : "地址更新失败", failed: error != nil)
            }
        }
    }

    static func usableLANIPv4(_ ip: String) -> Bool {
        var address = in_addr()
        guard inet_pton(AF_INET, ip, &address) == 1 else { return false }
        let bytes = ip.split(separator: ".").compactMap { Int($0) }
        return bytes[0] != 0 && bytes[0] != 127 && bytes[0] < 224
            && !(bytes[0] == 169 && bytes[1] == 254)
    }

    /// UDP connect only asks the kernel to choose a route; it sends no packet.
    static func routedIPv4(to deviceIP: String) -> String? {
        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = UInt16(80).bigEndian
        guard inet_pton(AF_INET, deviceIP, &destination.sin_addr) == 1 else { return nil }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let connected = withUnsafePointer(to: &destination) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return nil }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard result == 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &local.sin_addr, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        let ip = String(cString: buffer)
        return usableLANIPv4(ip) ? ip : nil
    }

    static func preferredLANIPv4(_ addresses: [(name: String, ip: String)]) -> String? {
        let valid = addresses.filter { usableLANIPv4($0.ip) }
        return (valid.first { $0.name.hasPrefix("en") } ?? valid.first)?.ip
    }

    /// Use the interface that can reach the selected ESP, not a fixed NIC name.
    static func localIPv4() -> String? {
        if let deviceIP = baseURL?.host, usableLANIPv4(deviceIP) {
            return routedIPv4(to: deviceIP)
        }
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return nil }
        defer { freeifaddrs(addrs) }
        var addresses: [(name: String, ip: String)] = []
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  (ifa.ifa_flags & UInt32(IFF_LOOPBACK)) == 0,
                  (ifa.ifa_flags & UInt32(IFF_UP)) != 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let name = String(cString: ifa.ifa_name)
            let ip = String(cString: host)
            addresses.append((name, ip))
        }
        return preferredLANIPv4(addresses)
    }
}
