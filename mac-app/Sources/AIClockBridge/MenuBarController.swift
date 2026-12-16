import AppKit

// Menu-bar item: a retro Macintosh icon (drawn in code, template so it adapts
// to light/dark menu bars). Left click opens a live mirror of the ESP32-S3
// screen (MirrorPopover); right click opens the control menu with usage
// meters and device remote control. No quota text lives in the bar itself.
final class MenuBarController: NSObject, NSMenuDelegate {
    private enum Command: String {
        case autoPair = "自动查找并配对设备"
        case setDeviceAddress = "设置设备地址…"
        case pointBridgeHere = "把本机设为设备桥接"
        case showBridgeAddress = "桥接服务地址"
        case quit = "退出"
    }

    private static let visibleCommands: [Command] = [
        .autoPair,
        .setDeviceAddress,
        .pointBridgeHere,
        .showBridgeAddress,
        .quit,
    ]
    static var visibleCommandTitles: [String] { visibleCommands.map(\.rawValue) }

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let service: StatusService
    private let usage: UsageFetcher
    private let port: UInt16
    private let controlMenu = NSMenu()
    private let mirrorPopover: MirrorPopoverController

    private let codexUsageItem = NSMenuItem(title: "Codex …", action: nil, keyEquivalent: "")
    private let deviceInfoItem = NSMenuItem(title: "设备：未设置", action: nil, keyEquivalent: "")
    private let devicesItem = NSMenuItem(title: "已连接设备（0）", action: nil, keyEquivalent: "")
    private var upgrade: UpgradeSession?
    private let devicesMenu = NSMenu()
    private var devicesTimer: Timer?

    init(service: StatusService, usage: UsageFetcher, port: UInt16) {
        self.service = service
        self.usage = usage
        self.port = port
        self.mirrorPopover = MirrorPopoverController(service: service)
        super.init()
        buildMenu()
        if let button = statusItem.button {
            button.image = Self.retroMacIcon()
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    /// User-supplied device logo (bezel + dark screen + smiley + green status
    /// dot). Full-color, so NOT a template image — it keeps its colors in
    /// both light and dark menu bars.
    private static func retroMacIcon() -> NSImage {
        guard let img = ResourceLoader.image(name: "happy-mac") else {
            return NSImage(size: NSSize(width: 18, height: 18))
        }
        img.size = NSSize(width: 18, height: 18)
        img.isTemplate = false
        return img
    }

    /// Left click -> mirror popover; right click -> control menu.
    @objc private func statusItemClicked() {
        guard let button = statusItem.button else { return }
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            statusItem.menu = controlMenu
            button.performClick(nil)
            statusItem.menu = nil // detach so left click keeps toggling the popover
        } else {
            mirrorPopover.toggle(relativeTo: button)
        }
    }

    // MARK: - menu construction

    private func buildMenu() {
        let menu = controlMenu
        menu.delegate = self

        codexUsageItem.isEnabled = false
        menu.addItem(codexUsageItem)
        menu.addItem(.separator())

        deviceInfoItem.isEnabled = false
        menu.addItem(deviceInfoItem)
        devicesItem.submenu = devicesMenu
        menu.addItem(devicesItem)

        for command in Self.visibleCommands {
            switch command {
            case .autoPair:
                menu.addItem(makeItem(command.rawValue, #selector(autoPairAction)))
            case .setDeviceAddress:
                menu.addItem(makeItem(command.rawValue, #selector(setDeviceAddress)))
            case .pointBridgeHere:
                menu.addItem(makeItem(command.rawValue, #selector(pointBridgeHere)))
            case .showBridgeAddress:
                menu.addItem(.separator())
                menu.addItem(makeItem(command.rawValue, #selector(showAddress)))
            case .quit:
                menu.addItem(.separator())
                menu.addItem(NSMenuItem(title: command.rawValue,
                                        action: #selector(NSApplication.terminate(_:)),
                                        keyEquivalent: "q"))
            }
        }
    }

    private func makeItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    // MARK: - refresh

    func menuWillOpen(_ menu: NSMenu) {
        usage.refresh()
        refreshUsageLines()
        refreshDeviceSection()
        refreshDeviceList()
        for row in devicesMenu.items { loadVersion(row) }
        devicesTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refreshDeviceList() }
        devicesTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
    }

    func menuDidClose(_ menu: NSMenu) {
        devicesTimer?.invalidate()
        devicesTimer = nil
    }

    private func refreshDeviceList() {
        let now = Date()
        let devices = DeviceClient.presence.devices
        let selectedIP = DeviceClient.baseURL?.host
        devicesItem.title = "已连接设备（\(devices.filter { $0.isOnline(at: now) }.count)）"
        var addresses = devices.map(\.ip)
        if let selectedIP, !addresses.contains(selectedIP) { addresses.append(selectedIP) }
        // Keep menu items stable while the pointer is over them.
        if devicesMenu.items.compactMap({ $0.representedObject as? String }) != addresses {
            devicesMenu.removeAllItems()
            for ip in addresses {
                let item = NSMenuItem(title: ip, action: nil, keyEquivalent: "")
                let sub = NSMenu()
                sub.autoenablesItems = false
                item.submenu = sub
                let select = makeItem("设为当前控制设备", #selector(selectListedDevice(_:)))
                select.representedObject = ip
                sub.addItem(select)
                sub.addItem(NSMenuItem(title: "正在读取版本…", action: nil, keyEquivalent: ""))
                sub.items[1].isEnabled = false
                for title in ["查看设备日志", "下载设备日志", "固件升级…", "管理升级授权…"] {
                    let action = makeItem(title, #selector(deviceAction(_:)))
                    action.tag = sub.items.count
                    action.representedObject = ip
                    action.isEnabled = action.tag < 4
                    sub.addItem(action)
                }
                item.representedObject = ip
                devicesMenu.addItem(item)
                loadVersion(item)
            }
        }
        if addresses.isEmpty, devicesMenu.items.isEmpty {
            let item = NSMenuItem(title: "尚无 ESP 连接", action: nil, keyEquivalent: "")
            item.isEnabled = false
            devicesMenu.addItem(item)
        }
        for item in devicesMenu.items {
            guard let ip = item.representedObject as? String else { continue }
            var state = devices.first { $0.ip == ip }?.status(at: now) ?? "未收到桥接请求"
            let detail = DeviceClient.recoveryStatus(ip)
            if state != "在线" && !detail.isEmpty { state += " · " + detail }
            let selected = ip == selectedIP
            item.title = "\(ip) · \(state)\(selected ? " · 当前控制" : "")"
            item.state = selected ? .on : .off
        }
    }

    private func loadVersion(_ row: NSMenuItem) {
        guard let ip = row.representedObject as? String, let sub = row.submenu,
              let url = URL(string: "http://\(ip)") else { return }
        DeviceClient.fetchInfo(target: url) { result in
            guard case .success(let info) = result else {
                sub.items[1].title = "暂时无法读取版本"
                sub.items[4].isEnabled = false
                sub.items[5].isEnabled = false
                return
            }
            let capable = UpgradeSession.valid(info.otaID)
            sub.items[3].identifier = capable ? NSUserInterfaceItemIdentifier(info.otaID) : nil
            sub.items[1].title = "固件版本  " + info.firmware
            sub.items[4].title = capable ? "固件升级…" : "需要首次有线升级"
            for action in sub.items.suffix(2) {
                action.isEnabled = capable
                action.identifier = NSUserInterfaceItemIdentifier(info.otaID)
            }
        }
    }

    @objc private func deviceAction(_ sender: NSMenuItem) {
        guard let ip = sender.representedObject as? String else { return }
        if sender.tag < 4 {
            let path = sender.tag == 3 ? (sender.identifier == nil ? "logs#files" : "api/logs/recent?download=1") : "logs"
            if let url = URL(string: "http://\(ip)/" + path) {
                NSWorkspace.shared.open(url)
            }
            return
        }
        guard let id = sender.identifier?.rawValue else { return }
        do {
            if let upgrade, upgrade.recent { throw UpgradeSession.inUse }
            upgrade?.close()
            upgrade = try UpgradeSession(ip: ip, id: id, manage: sender.tag == 5)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func selectListedDevice(_ sender: NSMenuItem) {
        guard let ip = sender.representedObject as? String else { return }
        // Preserve a manually entered URL/port when reselecting the same device.
        let address = DeviceClient.baseURL?.host == ip ? DeviceClient.host : ip
        DeviceClient.selectManually(address)
        FileHandle.standardError.write(Data("[devices] manually selected \(address)\n".utf8))
        refreshDeviceSection()
        refreshDeviceList()
    }

    private func refreshUsageLines() {
        codexUsageItem.title = Self.usageLine(name: "Codex", u: usage.codex, weeklyLabel: "WEEK")
    }

    private static func usageLine(name: String, u: ProviderUsage, weeklyLabel: String) -> String {
        if let err = u.error, u.primaryPct == nil, u.weeklyPct == nil { return "\(name)：\(err)" }
        var parts: [String] = []
        if let p = remainingQuotaPercent(u.primaryPct) {
            var item = "5H \(Int(p.rounded()))%"
            if let m = u.primaryResetMin { item += "（\(fmtMin(m))后重置）" }
            parts.append(item)
        }
        if let p = remainingQuotaPercent(u.weeklyPct) {
            var item = "\(weeklyLabel) \(Int(p.rounded()))%"
            if let m = u.weeklyResetMin { item += "（\(fmtMin(m))后重置）" }
            parts.append(item)
        }
        return parts.isEmpty ? "\(name)：额度未知" : "\(name)　\(parts.joined(separator: " · "))"
    }

    private static func fmtMin(_ min: Int) -> String {
        if min >= 48 * 60 { return "\(min / (24 * 60))天" }
        if min >= 60 { return "\(min / 60)h\(min % 60 > 0 ? "\(min % 60)m" : "")" }
        return "\(min)m"
    }

    private func refreshDeviceSection() {
        let host = DeviceClient.host
        guard !host.isEmpty else {
            deviceInfoItem.title = "设备：未设置地址"
            return
        }
        deviceInfoItem.title = "设备：\(host)（连接中…）"
        DeviceClient.fetchInfo { [weak self] result in
            guard let self = self, DeviceClient.host == host else { return }
            switch result {
            case let .success(info):
                let sprites = [info.petSpaceError ? "桌宠空间不足，请插入 SD 卡并重启" : info.codexCustomSprite ? "X:自定义" : "X:默认"]
                let showing = "Codex"
                let expected = DeviceClient.localIPv4().map { "\($0):\(self.port)" }
                let diagnosis = info.diagnosis(expected: expected)
                self.deviceInfoItem.title =
                    "设备：\(info.ip) · \(diagnosis) · 正在显示 \(showing) · \(sprites.joined(separator: " "))"
            case .failure:
                self.deviceInfoItem.title = "设备：\(host)（无法连接）"
                // self-heal: the device may have moved to a new DHCP address;
                // if it recently polled us from a different IP, adopt that.
                let seen = DeviceClient.lastSeenIP
                if !DeviceClient.isManuallySelected, !seen.isEmpty, DeviceClient.baseURL?.host != seen {
                    DeviceClient.verifyDevice(ip: seen) { ok in
                        if ok, !DeviceClient.isManuallySelected, DeviceClient.host == host {
                            DeviceClient.host = seen
                            self.refreshDeviceSection()
                        }
                    }
                }
            }
        }
    }

    // MARK: - pairing

    @objc private func autoPairAction() {
        DeviceClient.enableAutomaticSelection()
        deviceInfoItem.title = "设备：正在查找…"
        DeviceClient.autoPair(progress: { [weak self] msg in
            self?.deviceInfoItem.title = "设备：\(msg)"
        }, completion: { [weak self] ip in
            if let ip = ip {
                guard DeviceClient.host == ip else { return }
                self?.pointBridgeHere()
                self?.refreshDeviceSection()
            } else {
                Self.toast("未找到设备", """
                局域网内没有发现 ESP32-S3 时钟。请确认：
                1. 设备已通电并连上同一个 WiFi（首次使用需通过 AI-Clock-Setup 热点配网）
                2. 路由器未开启"客户端隔离"
                """)
                self?.refreshDeviceSection()
            }
        })
    }

    // MARK: - actions

    @objc private func setDeviceAddress() {
        let alert = NSAlert()
        alert.messageText = "设备地址"
        alert.informativeText = "ESP32-S3 时钟的 IP（设备开机时屏幕上会显示，例如 192.168.1.50）"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        input.stringValue = DeviceClient.host
        input.placeholderString = "192.168.1.50"
        alert.accessoryView = input
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            DeviceClient.selectManually(input.stringValue)
            refreshDeviceSection()
        }
    }

    @objc private func pointBridgeHere() {
        guard let ip = DeviceClient.localIPv4() else {
            Self.toast("失败", "获取本机局域网 IP 失败")
            return
        }
        let bridge = "\(ip):\(port)"
        let selected = DeviceClient.host
        DeviceClient.setBridgeHost(bridge) { error in
            guard selected == DeviceClient.host else { return }
            if let error = error {
                Self.toast("设置失败", error.localizedDescription)
            } else {
                Self.toast("已设置", "已写入 \(bridge)，等待设备回连")
            }
        }
    }

    @objc private func showAddress() {
        let ip = DeviceClient.localIPv4() ?? "<本机局域网IP>"
        Self.toast("桥接服务地址", "ESP 状态：http://\(ip):\(port)/status\n手表状态：http://\(ip):\(port)/watch/status\n\nESP Bridge host 或手表 Mac 地址填：\(ip):\(port)")
    }

    private static func toast(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
