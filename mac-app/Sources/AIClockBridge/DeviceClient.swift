import Foundation
import CoreWLAN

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
    private static var revision = 0
    private static var explicitChoice: Bool {
        get { preferences.bool(forKey: "device_pending_selection") }
        set { preferences.set(newValue, forKey: "device_pending_selection") }
    }
    private static var selectedID: String? {
        guard let target = baseURL, let id = preferences.string(forKey: identityKey(pairingKey(target))),
              UpgradeSession.valid(id) else { return nil }
        return id
    }

    static func observePoll(path: String, ip: String) {
        let devicePaths: Set<String> = ["/status", "/snapshot"]
        guard devicePaths.contains(path), ip != "127.0.0.1", ip != "::1", !ip.isEmpty else { return }
        // Register every polling ESP independently of the selected control target.
        // Confirm its API before listing it: browsers can also request /status.
        if presence.observe(ip: ip, at: Date()) {
            FileHandle.standardError.write(Data("[devices] checking polling source \(ip)\n".utf8))
            let generation = revision
            let store = preferences
            verifyDevice(ip: ip) { ok in
                guard store === preferences else { return }
                guard ok else {
                    FileHandle.standardError.write(Data("[devices] ESP identity not confirmed for \(ip); retry on later poll\n".utf8))
                    return
                }
                presence.confirm(ip: ip)
                if generation == revision { recordVerifiedPoll(ip) }
                FileHandle.standardError.write(Data("[devices] confirmed ESP \(ip)\n".utf8))
            }
        }
        if baseURL?.host == ip || presence.devices.contains(where: { $0.ip == ip }) {
            recordVerifiedPoll(ip)
        }
    }

    private static func recordVerifiedPoll(_ ip: String) {
        // A different source can still receive snapshots. Only recovery may move a pinned ID.
        if baseURL?.host != ip && (isManuallySelected || selectedID != nil) { return }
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

    static func selectManually(_ address: String, userInitiated: Bool = false) {
        revision &+= 1
        explicitChoice = userInitiated
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        preferences.set(value, forKey: manualHostKey)
        preferences.set(value, forKey: hostKey)
        devicePollAt = .distantPast
        lastSeenIP = ""
    }

    static func enableAutomaticSelection() {
        revision &+= 1
        explicitChoice = false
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
            if newValue != host { revision &+= 1 }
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
        revision &+= 1
        let generation = revision
        fetchInfo(target: target) { result in
            guard generation == revision, target == baseURL,
                  case .success(let info) = result,
                  selectedID == nil || !info.deviceID.isEmpty,
                  !usableLANIPv4(target.host ?? "") || info.ip == target.host else {
                completion(badResponseError); return
            }
            postForm(path: "api/bridge", fields: ["host": bridgeHost], target: target) { error in
                if error == nil, generation == revision, target == baseURL {
                    explicitChoice = false
                    remember(bridgeHost, target: target, id: info.deviceID,
                             prior: priorPairing(for: info, key: pairingKey(target), manual: false))
                }
                completion(error)
            }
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
    static func verifyDevice(ip: String, id: String? = nil, timeout: TimeInterval = 2,
                             completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: "http://\(ip)/api/info") else {
            completion(false)
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let ok = data.map { matchesDiscovery($0, ip: ip, id: id) } ?? false
            DispatchQueue.main.async { completion(ok) }
        }.resume()
    }

    /// Finds the clock and pairs (sets `host`). Strategy:
    ///  1. the address that most recently polled our /status (no scanning);
    ///  2. the currently configured host, re-verified;
    ///  3. search this Mac's local subnet for /api/info (covers a factory-fresh
    ///     device that has WiFi but no bridge configured yet).
    static func autoPair(progress: @escaping (String) -> Void,
                         completion: @escaping (String?) -> Void) {
        if isManuallySelected {
            let selected = host
            guard let ip = baseURL?.host else { completion(nil); return }
            verifyDevice(ip: ip) { ok in completion(ok && host == selected ? selected : nil) }
            return
        }
        let generation = revision
        let pinned = selectedID
        func stillCurrent() -> Bool { !isManuallySelected && revision == generation && selectedID == pinned }
        var candidates: [String] = []
        if !lastSeenIP.isEmpty { candidates.append(lastSeenIP) }
        let configured = baseURL?.host ?? ""
        if !configured.isEmpty, !candidates.contains(configured) { candidates.append(configured) }

        func adopt(_ ip: String) {
            if let pinned, let old = baseURL, let target = URL(string: "http://\(ip)"),
               pairingKey(old) != pairingKey(target) {
                let prior = pairingKey(old)
                if let address = preferences.string(forKey: prior) {
                    remember(address, target: target, id: pinned, prior: prior)
                } else {
                    preferences.removeObject(forKey: identityKey(prior))
                    preferences.removeObject(forKey: pairingKey(target))
                    preferences.set(pinned, forKey: identityKey(pairingKey(target)))
                }
            }
            host = ip
            completion(ip)
        }
        func tryNext() {
            guard stillCurrent() else { return }
            guard let ip = candidates.first else {
                scanSubnet(local: discoveryAddress(), id: pinned, progress: progress) { ip in
                    guard stillCurrent() else { return }
                    if let ip { adopt(ip) } else { completion(nil) }
                }
                return
            }
            candidates.removeFirst()
            progress("验证 \(ip)…")
            verifyDevice(ip: ip, id: pinned) { ok in
                guard stillCurrent() else { return }
                if ok {
                    adopt(ip)
                } else {
                    tryNext()
                }
            }
        }
        tryNext()
    }

    // Use the interface mask. Rotate bounded pages on large LANs to avoid a burst.
    private static var nextPage: [String: Int] = [:]
    static func subnetPage(local: String, mask: UInt32, page: Int) -> (ips: [String], next: Int) {
        let ip = UInt32(bigEndian: inet_addr(local))
        let netmask = UInt32(bigEndian: mask)
        let span = ~netmask
        guard span > 1, span < UInt32.max, span & (span + 1) == 0 else { return ([], 0) }
        let network = ip & netmask
        let pages = (Int(span) + 512) / 512
        let index = (Int(ip - network) / 512 + page % pages) % pages
        let start = network + UInt32(index * 512)
        let end = min(start | 511, network | span)
        let ips = (start...end).compactMap { value -> String? in
            guard value != network, value != network | span, value != ip else { return nil }
            return "\(value >> 24).\(value >> 16 & 255).\(value >> 8 & 255).\(value & 255)"
        }
        return (ips, (page + 1) % pages)
    }

    static func discoverNewDevice(completion: @escaping (String?) -> Void) {
        let current = baseURL?.host
        let generation = revision
        scanSubnet(local: discoveryAddress(), excluding: current, progress: { _ in }) { ip in
            guard generation == revision else { return }
            completion(ip)
        }
    }

    private static func scanSubnet(local: String?, id: String? = nil, excluding: String? = nil,
                                   progress: (String) -> Void,
                                   completion: @escaping (String?) -> Void) {
        guard let myIP = local, let mask = subnetMask(for: myIP) else { completion(nil); return }
        let key = "\(myIP)/\(mask)/\(id ?? "")"
        let page = subnetPage(local: myIP, mask: mask, page: nextPage[key] ?? 0)
        nextPage[key] = page.next
        let candidates = page.ips.filter { $0 != excluding && (id == nil || isPrivateLAN($0)) }
        guard let first = candidates.first, let last = candidates.last else { completion(nil); return }
        progress("扫描 \(first) – \(last)…")
        let session: URLSession = {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.connectionProxyDictionary = [:]
            cfg.timeoutIntervalForRequest = 0.8
            cfg.timeoutIntervalForResource = 2
            cfg.httpMaximumConnectionsPerHost = 1
            return URLSession(configuration: cfg)
        }()
        let group = DispatchGroup()
        let lock = NSLock()
        var found: String?
        let sem = DispatchSemaphore(value: 32)
        DispatchQueue.global(qos: .utility).async {
            for ip in candidates {
                sem.wait()
                lock.lock()
                let alreadyFound = found != nil
                lock.unlock()
                if alreadyFound { sem.signal(); break }
                group.enter()
                let task = session.dataTask(with: URL(string: "http://\(ip)/api/info")!) { data, _, _ in
                    let ok = data.map { matchesDiscovery($0, ip: ip, id: id) } ?? false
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
                session.finishTasksAndInvalidate()
                completion(found)
            }
        }
    }

    static func matchesDiscovery(_ data: Data, ip: String, id: String?) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = try? DeviceInfo.parse(json: obj) else { return false }
        guard let id else { return true }
        return !id.isEmpty && info.deviceID == id && info.ip == ip && info.bridgeError != "wifi"
    }

    // When the ESP and Mac both move, the route to the old IP can point at
    // a completely unrelated default gateway. Prefer the current Wi-Fi LAN.
    static func discoveryAddress() -> String? {
        let addresses = interfaceAddresses()
        let wifi = CWWiFiClient.shared().interface()?.interfaceName
        return addresses.first { $0.name == wifi && usableLANIPv4($0.ip) }?.ip
            ?? preferredLANIPv4(addresses)
    }

    static func isPrivateLAN(_ ip: String) -> Bool {
        guard usableLANIPv4(ip) else { return false }
        let bytes = ip.split(separator: ".").compactMap { Int($0) }
        return bytes[0] == 10 || (bytes[0] == 192 && bytes[1] == 168)
            || (bytes[0] == 172 && (16...31).contains(bytes[1]))
    }

    private static var searching = false
    private static var lastSearch = ""
    private static var retrySearch = Date.distantPast

    private static func findMovedBoard(_ original: URL, port: UInt16) {
        guard !explicitChoice, !searching, original == baseURL, (original.port ?? 80) == 80,
              let id = preferences.string(forKey: identityKey(pairingKey(original))),
              UpgradeSession.valid(id), let local = discoveryAddress() else { return }
        // Background discovery stays on a private, directly connected LAN.
        guard isPrivateLAN(local) else { return }
        let search = id + "@" + local
        guard search != lastSearch || Date() >= retrySearch else { return }
        let generation = revision
        searching = true
        lastSearch = search
        retrySearch = Date().addingTimeInterval(60)
        scanSubnet(local: local, id: id, progress: { _ in }) { ip in
            searching = false
            guard generation == revision, original == baseURL, let ip, ip != original.host,
                  preferences.string(forKey: identityKey(pairingKey(original))) == id,
                  routedIPv4(to: ip) == local, let target = URL(string: "http://\(ip)") else { return }
            checkPairing(target: target, port: port, online: false, local: local,
                         expectedID: id, original: original)
        }
    }

    static func acceptMovedBoard(target: URL, id: String, prior: String) {
        guard !explicitChoice, let selected = baseURL, (selected.port ?? 80) == 80, (target.port ?? 80) == 80,
              pairingKey(selected) == prior, UpgradeSession.valid(id),
              preferences.string(forKey: identityKey(prior)) == id,
              let ip = target.host, ip != selected.host else { return }
        if isManuallySelected { selectManually(ip) } else { host = ip }
        if let entry = presence.devices.first(where: { $0.ip == ip && $0.isOnline(at: Date()) }) {
            devicePollAt = entry.lastPoll
            lastSeenIP = ip
        }
        FileHandle.standardError.write(Data("[recovery] matched ESP \(id) at \(ip)\n".utf8))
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
            if manual, (identity ?? "").isEmpty, records[key] == nil, !info.bridge.isEmpty,
               info.bridgeError == "connect", info.bridgeFailures >= 3,
               info.lastUpdateS < 0 || info.lastUpdateS >= 10 {
                let matches = records.keys.filter {
                    $0.hasPrefix("paired_bridge.") && records[$0] as? String == info.bridge
                }
                if matches.count == 1, (records[identityKey(matches[0])] as? String ?? "").isEmpty {
                    return matches[0]
                }
            }
        }
        return (identity ?? "").isEmpty ? key : nil
    }

    private static func remember(_ address: String, target: URL, id: String, prior: String?) {
        let key = pairingKey(target)
        if id.isEmpty, UpgradeSession.valid(preferences.string(forKey: identityKey(key)) ?? "") { return }
        if explicitChoice, let selected = baseURL, prior == pairingKey(selected), prior != key { return }
        if let prior, prior != key { acceptMovedBoard(target: target, id: id, prior: prior) }
        preferences.set(address, forKey: key)
        if id.isEmpty { preferences.removeObject(forKey: identityKey(key)) }
        else { preferences.set(id, forKey: identityKey(key)) }
        guard !id.isEmpty else { return }
        if let prior, prior != key {
            preferences.removeObject(forKey: prior)
            preferences.removeObject(forKey: identityKey(prior))
        }
    }

    static func reconnectSelected(port: UInt16) {
        guard let ip = baseURL?.host else { return }
        checks[ip]?.nextCheck = .distantPast
        retrySearch = .distantPast
        healPairingIfNeeded(port: port)
    }

    static func healPairingIfNeeded(port: UInt16, route: (String) -> String? = routedIPv4,
                                    rediscover: (URL, UInt16) -> Void = findMovedBoard) {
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
        if !isManuallySelected, selectedID == nil,
           now >= nextDiscovery, now.timeIntervalSince(devicePollAt) > 180 {
            nextDiscovery = now.addingTimeInterval(300)
            autoPair(progress: { _ in }) { _ in }
        }
        for ip in targets {
            guard usableLANIPv4(ip),
                  let target = baseURL?.host == ip ? baseURL : URL(string: "http://\(ip)") else { continue }
            guard let local = route(ip) else {
                if target == baseURL && !explicitChoice { rediscover(target, port) }
                continue
            }
            let key = pairingKey(target)
            let known = preferences.string(forKey: key)
            let online = entries.contains { $0.ip == ip && $0.isOnline(at: now) }
            if target != baseURL && known == "\(local):\(port)" && !entries.contains(where: { $0.ip == ip }) { continue }
            checkPairing(target: target, port: port, online: online, local: local)
        }
    }

    static func checkPairing(target: URL, port: UInt16, online: Bool, local: String,
                             expectedID: String? = nil, original: URL? = nil,
                             route: @escaping (String) -> String? = routedIPv4,
                             completion: @escaping () -> Void = {}) {
        guard let ip = target.host else { completion(); return }
        let address = "\(local):\(port)"
        let key = pairingKey(target)
        let known = preferences.string(forKey: key)
        // Learn IDs even for healthy pairings created before the upgrade.
        let identity = preferences.string(forKey: identityKey(key))
        let generation = revision
        let wasSelected = target == baseURL
        let rebind = wasSelected && explicitChoice
        let identified = !rebind && UpgradeSession.valid(identity ?? "")
        guard checks[ip, default: BridgeRecovery()].begin(address: address, now: Date(),
            online: online && identified, known: known) else { completion(); return }
        fetchInfo(target: target) { result in
            func finish(_ reason: String, failed: Bool = false) {
                checks[ip]?.finish(reason, failed: failed, now: Date())
                completion()
            }
            guard generation == revision, wasSelected == (target == baseURL),
                  preferences.string(forKey: identityKey(key)) == identity,
                  preferences.string(forKey: key) == known else { finish("等待配对状态更新"); return }
            guard case let .success(info) = result, info.ip == ip else {
                finish("设备不可达或响应异常", failed: true)
                if wasSelected && !online { findMovedBoard(target, port: port) }
                return
            }
            if let expectedID, let original {
                guard original == baseURL, info.deviceID == expectedID,
                      preferences.string(forKey: identityKey(pairingKey(original))) == expectedID
                else { finish("设备或选择已变化"); return }
            }
            guard route(ip) == local, info.bridgeError != "wifi" else { finish("等待网络稳定"); return }
            if let pinned = identity, !pinned.isEmpty, pinned != info.deviceID {
                guard rebind, !info.deviceID.isEmpty else {
                    finish("原地址设备已变化", failed: true)
                    if wasSelected { findMovedBoard(target, port: port) }
                    return
                }
                // A new occupant must not inherit permission to rewrite the old board's bridge.
                preferences.removeObject(forKey: key)
                preferences.set(info.deviceID, forKey: identityKey(key))
            }
            if rebind {
                explicitChoice = false
                if !info.deviceID.isEmpty, (identity ?? "").isEmpty,
                   priorPairing(for: info, key: key, manual: true) == key {
                    preferences.set(info.deviceID, forKey: identityKey(key))
                }
            }
            let currentIdentity = preferences.string(forKey: identityKey(key))
            let currentAddress = preferences.string(forKey: key)
            let prior = priorPairing(for: info, key: key, manual: isManuallySelected && target == baseURL && !online)
            let previous = prior.flatMap { preferences.string(forKey: $0) }
            if info.bridge == address {
                remember(address, target: target, id: info.deviceID, prior: prior)
                finish(info.diagnosis(expected: address), failed: info.lastUpdateS < 0 || info.lastUpdateS > 10)
                return
            }
            if !info.bridge.isEmpty && info.bridge != previous, let prior, prior == key {
                preferences.removeObject(forKey: key)
                if !wasSelected { preferences.removeObject(forKey: identityKey(key)) }
            }
            guard BridgeRecovery.shouldUpdate(current: info.bridge, desired: address,
                   known: previous, selected: target == baseURL && prior != nil) else {
                finish(info.diagnosis(expected: address)); return
            }
            postForm(path: "api/bridge", fields: ["host": address], target: target) { error in
                if error == nil, generation == revision, route(ip) == local,
                   preferences.string(forKey: identityKey(key)) == currentIdentity,
                   preferences.string(forKey: key) == currentAddress,
                   prior.map({ preferences.string(forKey: $0) == previous }) ?? true {
                    remember(address, target: target, id: info.deviceID, prior: prior)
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
        return preferredLANIPv4(interfaceAddresses())
    }

    private static func subnetMask(for ip: String) -> UInt32? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return nil }
        defer { freeifaddrs(addrs) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = ptr.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  let mask = ptr.pointee.ifa_netmask,
                  address.withMemoryRebound(to: sockaddr_in.self, capacity: 1, { $0.pointee.sin_addr.s_addr }) == inet_addr(ip)
            else { continue }
            return mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
        }
        return nil
    }

    private static func interfaceAddresses() -> [(name: String, ip: String)] {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return [] }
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
        return addresses
    }
}
