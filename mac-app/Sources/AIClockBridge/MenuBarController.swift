import AppKit

// Left click opens the live preview. Right click opens the native control menu.
final class MenuBarController: NSObject, NSMenuDelegate {
    private(set) var controlMenu = NSMenu()
    private let devicesMenu = NSMenu()
    private let settings = NSMenu()
    private let available = NSMenuItem()
    private let pin = NSMenuItem()
    private let updateRow = MenuUpdateView()
    private var showingUpdate = false {
        didSet {
            checkItem?.isEnabled = !showingUpdate
        }
    }
    private weak var checkItem: NSMenuItem?
    var previewEnabled = CommandLine.arguments.contains("--preview-update")
    private let reconnect = NSMenuItem(title: "重新连接", action: #selector(reconnectDevice), keyEquivalent: "")
    private let connection = NSMenuItem()
    private let weekly = NSMenuItem()
    private let shortWindow = NSMenuItem()
    private var upgrade: MenuUpdateSession?
    private var devicesTimer: Timer?
    private var lastUsage = [String]()
    private var lastStatus = ""
    private var settingsTarget: URL?

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let usage: UsageFetcher
    private let port: UInt16
    private let mirrorPopover: MirrorPopoverController

    init(service: StatusService, usage: UsageFetcher, port: UInt16) {
        self.usage = usage
        self.port = port
        self.mirrorPopover = MirrorPopoverController(service: service, port: port)
        super.init()
        buildMenu()
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "display", accessibilityDescription: "我的设备")
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    /// Left click -> mirror popover; right click -> control menu.
    @objc private func statusItemClicked() {
        guard let button = statusItem.button else { return }
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showControlMenu()
        } else {
            mirrorPopover.toggle(relativeTo: button)
        }
    }

    private func showControlMenu() {
        guard let button = statusItem.button else { return }
        statusItem.menu = controlMenu
        button.performClick(nil)
        statusItem.menu = nil
    }

    // MARK: - menu construction

    private func buildMenu() {
        controlMenu.delegate = self
        controlMenu.minimumWidth = 264
        [connection, weekly, shortWindow].forEach { controlMenu.addItem($0) }
        controlMenu.addItem(.separator())
        available.isHidden = true
        available.view = updateRow
        controlMenu.addItem(available)
        pin.isHidden = true
        pin.view = updateRow.keypad
        controlMenu.addItem(pin)
        reconnect.target = self
        controlMenu.addItem(reconnect)
        func section(_ title: String, _ submenu: NSMenu) {
            controlMenu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
        }
        section("切换设备", devicesMenu)
        let add = NSMenu()
        add.addItem(makeItem("自动查找设备", #selector(autoPairAction)))
        add.addItem(makeItem("首次连接指南…", #selector(showGuide)))
        add.addItem(makeItem("手动输入地址…", #selector(setDeviceAddress)))
        section("添加设备", add)
        settings.autoenablesItems = false
        section("设备设置", settings)
        controlMenu.addItem(.separator())
        controlMenu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        refreshDeviceList()
        refreshUsageLines()
    }

    // Native labels follow the system appearance, including increased contrast.
    private static func header(_ title: String, _ value: String, dot: NSColor? = nil) -> NSView {
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 264, height: 29))
        if let dot {
            let light = NSView(frame: NSRect(x: 16, y: 10, width: 9, height: 9))
            light.wantsLayer = true
            light.layer?.backgroundColor = dot.cgColor
            light.layer?.cornerRadius = 4.5
            row.addSubview(light)
        }
        let name = NSTextField(labelWithString: title)
        name.font = .systemFont(ofSize: 14, weight: dot == nil ? .regular : .semibold)
        name.sizeToFit()
        name.setFrameOrigin(NSPoint(x: dot == nil ? 14 : 31, y: floor((29-name.frame.height)/2)))
        row.addSubview(name)
        let detail = NSTextField(labelWithString: value)
        detail.font = .systemFont(ofSize: dot == nil ? 14 : 13, weight: dot == nil ? .semibold : .regular)
        detail.textColor = dot == nil ? .labelColor : .secondaryLabelColor
        detail.sizeToFit()
        detail.setFrameOrigin(NSPoint(x: 250-detail.frame.width, y: floor((29-detail.frame.height)/2)))
        detail.autoresizingMask = [.minXMargin]
        row.addSubview(detail)
        return row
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
        refreshDeviceList()
        refreshSettings()
        devicesTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.refreshDeviceList()
            self.refreshUsageLines()
            if self.settingsTarget != DeviceClient.baseURL { self.refreshSettings() }
        }
        devicesTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
    }

    func menuDidClose(_ menu: NSMenu) {
        devicesTimer?.invalidate()
        devicesTimer = nil
    }

    func refreshDeviceList() {
        let now = Date()
        let devices = DeviceClient.presence.devices
        let selectedIP = DeviceClient.baseURL?.host
        let online = devices.contains { $0.ip == selectedIP && $0.isOnline(at: now) }
        let state = selectedIP == nil ? "未添加" : online ? "已连接" : "未连接"
        if lastStatus != state {
            lastStatus = state
            connection.view = Self.header("我的设备", state, dot: online ? .systemGreen : selectedIP == nil ? .systemGray : .systemOrange)
            reconnect.isHidden = selectedIP == nil || online
        }
        var addresses = devices.map(\.ip)
        if let selectedIP, !addresses.contains(selectedIP) { addresses.append(selectedIP) }
        if devicesMenu.items.compactMap({ $0.representedObject as? String }) != addresses {
            devicesMenu.removeAllItems()
            for ip in addresses {
                let row = makeItem(ip, #selector(selectListedDevice(_:)))
                row.representedObject = ip
                devicesMenu.addItem(row)
            }
        }
        if devicesMenu.items.isEmpty {
            devicesMenu.addItem(withTitle: "暂无设备", action: nil, keyEquivalent: "")
        }
        for item in devicesMenu.items {
            guard let ip = item.representedObject as? String else { continue }
            let active = devices.contains { $0.ip == ip && $0.isOnline(at: now) }
            item.title = "\(ip)  ·  " + (active ? "在线" : "离线")
            item.state = ip == selectedIP ? .on : .off
        }
    }

    private func refreshSettings() {
        if !showingUpdate { available.isHidden = true }
        settings.removeAllItems()
        settingsTarget = DeviceClient.baseURL
        func note(_ title: String) -> NSMenuItem {
            let row = settings.addItem(withTitle: title, action: nil, keyEquivalent: "")
            row.isEnabled = false
            return row
        }
        if let target = settingsTarget, let ip = target.host {
            _ = note("设备地址  " + DeviceClient.host)
            let version = note("正在读取设备信息…")
            let detail = note(DeviceClient.recoveryStatus(ip))
            detail.isHidden = detail.title.isEmpty
            settings.addItem(.separator())
            func deviceItem(_ title: String, _ tag: Int) -> NSMenuItem {
                let item = makeItem(title, #selector(deviceAction(_:)))
                item.tag = tag
                item.representedObject = target
                item.isEnabled = tag < 4
                settings.addItem(item)
                return item
            }
            let update = deviceItem("检查固件更新…", 4)
            _ = deviceItem("查看设备日志", 2)
            let download = deviceItem("下载设备日志", 3)
            DeviceClient.fetchInfo(target: target) { [weak self] result in
                guard let self, update.menu === self.settings, target == DeviceClient.baseURL else { return }
                guard case .success(let info) = result else {
                    version.title = "暂时无法读取设备信息"
                    return
                }
                version.title = "固件版本  " + (info.firmware.isEmpty ? "未知" : info.firmware)
                let expected = DeviceClient.localIPv4().map { "\($0):\(self.port)" }
                detail.title = info.petSpaceError ? "存储空间不足，请插入 SD 卡" :
                    info.diagnosis(expected: expected).replacingOccurrences(of: "桥接已连接", with: "数据同步正常")
                detail.isHidden = false
                guard UpgradeSession.valid(info.otaID), info.ip == ip else {
                    update.title = info.otaID.isEmpty ? "首次更新需要 USB 连接" : "请核对设备地址"
                    return
                }
                self.offerUpdate(info: info, target: target)
                self.checkItem = update
                for action in [update, download] {
                    action.isEnabled = action === download || !self.showingUpdate
                    action.identifier = NSUserInterfaceItemIdentifier(info.otaID)
                }
            }
            settings.addItem(.separator())
            settings.addItem(makeItem("连接到这台 Mac", #selector(pointBridgeHere)))
        } else {
            _ = note("请先添加设备")
        }
        settings.addItem(makeItem("查看本机地址…", #selector(showAddress)))
    }

    private func offerUpdate(info: DeviceInfo, target: URL) {
        guard let package = MainActor.assumeIsolated({ FirmwareFeed.shared.latest }) else { return }
        offer(package, info: info, target: target)
    }

    func offer(_ package: FirmwarePackage, info: DeviceInfo, target: URL) {
        guard !showingUpdate, target == DeviceClient.baseURL else { return }
        if package.newer(than: info.firmware) {
            updateRow.show("有可用更新", info.ip + "  ·  " + package.version, button: "立即更新") { [weak self] in
                guard let self, target == DeviceClient.baseURL else { return }
                self.beginUpdate(package, ip: info.ip, id: info.otaID)
            }
        } else if previewEnabled && package.version == info.firmware {
            updateRow.show("演示固件更新", "仅演示，不会写入设备", button: "开始演示") { [weak self] in
                let demo = UpdatePreview(package)
                self?.beginUpdate(package, ip: "192.0.2.1", id: UpdatePreview.id, preview: true, transport: demo.respond)
            }
        } else { return }
        available.isHidden = false
    }

    func beginUpdate(_ package: FirmwarePackage, ip: String, id: String, preview: Bool = false,
                     transport: ((String, Data, @escaping (Data) -> Void) -> Void)? = nil) {
        guard !showingUpdate, upgrade == nil, !preview || transport != nil else { return }
        let label = preview ? "演示" : ip
        showingUpdate = true
        available.isHidden = false
        do {
            let task = try MenuUpdateSession(ip: ip, id: id, address: label, inline: updateRow, transport: transport)
            upgrade = task
            task.onPairing = { [weak self] visible in self?.pin.isHidden = !visible }
            task.install(package) { [weak self] success, message in
                self?.finishUpdate(label, success ? (preview ? "设备未更改" : "已更新至 " + package.version) : message, success)
            }
        } catch { finishUpdate(label, "无法连接设备", false) }
    }

    private func finishUpdate(_ ip: String, _ message: String, _ success: Bool) {
        pin.isHidden = true
        upgrade = nil
        updateRow.show(success ? "更新完成" : message.contains("取消") ? "更新已取消" : "更新未完成",
                       ip + "  ·  " + message, button: "知道了") { [weak self] in
            self?.showingUpdate = false
            self?.refreshSettings()
        }
    }

    @objc private func deviceAction(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? URL, target == DeviceClient.baseURL, let ip = target.host else { return }
        if sender.tag < 4 {
            let path = sender.tag == 3 ? (sender.identifier == nil ? "logs#files" : "api/logs/recent?download=1") : "logs"
            if let url = URL(string: "/" + path, relativeTo: target)?.absoluteURL {
                NSWorkspace.shared.open(url)
            }
            return
        }
        guard let id = sender.identifier?.rawValue else { return }
        guard !showingUpdate else { return }
        if sender.tag == 4 {
            showingUpdate = true
            available.isHidden = false
            updateRow.show("正在检查更新", ip)
            DispatchQueue.main.async { [weak self] in self?.showControlMenu() }
            Task { @MainActor [weak self] in
                let feed = FirmwareFeed.shared
                await feed.check()
                DeviceClient.fetchInfo(target: target) { result in
                    guard let self else { return }
                    self.showingUpdate = false
                    guard DeviceClient.baseURL == target, case .success(let info) = result,
                          info.otaID == id, info.ip == ip else { self.refreshSettings(); return }
                    let (newer, status) = MainActor.assumeIsolated { (feed.latest?.newer(than: info.firmware), feed.status) }
                    if newer == true {
                        self.offerUpdate(info: info, target: target)
                    } else {
                        self.showingUpdate = true
                        self.updateRow.show(status == "已完成检查" ? "已是最新版本" : "检查更新", status == "已完成检查" ? info.firmware : status, button: "知道了") { [weak self] in
                            self?.showingUpdate = false
                            self?.refreshSettings()
                        }
                    }
                }
            }
            return
        }
    }

    @objc private func selectListedDevice(_ sender: NSMenuItem) {
        guard let ip = sender.representedObject as? String else { return }
        // Preserve a manually entered URL/port when reselecting the same device.
        let address = DeviceClient.baseURL?.host == ip ? DeviceClient.host : ip
        DeviceClient.selectManually(address, userInitiated: true)
        FileHandle.standardError.write(Data("[devices] manually selected \(address)\n".utf8))
        refreshDeviceList()
    }

    private func refreshUsageLines() {
        let u = usage.codex
        let values = [u.weeklyPct, u.primaryPct].map { used in
            remainingQuotaPercent(used).map { "\(Int($0.rounded()))%" } ?? "暂无数据"
        }
        let hints = [u.weeklyResetMin, u.primaryResetMin].map { time in
            time.map { minutes in
                minutes >= 1440 ? "\(minutes / 1440) 天后重置" :
                minutes >= 60 ? "\(minutes / 60) 小时 \(minutes % 60) 分钟后重置" : "\(minutes) 分钟后重置"
            } ?? ""
        }
        guard lastUsage != values + hints else { return }
        lastUsage = values + hints
        for (i, item) in [weekly, shortWindow].enumerated() {
            item.isHidden = i == 1 && u.primaryPct == nil
            let row = Self.header(i == 0 ? "Codex 本周剩余" : "Codex 5 小时剩余", values[i])
            row.toolTip = hints[i]
            item.view = row
        }
    }

    @objc private func reconnectDevice() {
        DeviceClient.reconnectSelected(port: port)
        refreshDeviceList()
    }

    @objc private func showGuide() {
        Self.toast("连接新设备", "1. 给设备通电，用手机连接 AI-Clock-Setup。\n2. 在手机上选择这台 Mac 使用的 Wi-Fi，输入密码并连接。\n3. 回到这里，选择「添加设备」里的「自动查找设备」。")
    }

    @objc private func autoPairAction() {
        DeviceClient.discoverNewDevice { [weak self] ip in
            guard let self else { return }
            guard let ip else {
                Self.toast("未找到新设备", "请检查设备是否已通电，并与这台 Mac 连接到同一个 Wi-Fi。首次使用请查看「首次连接指南」。")
                return
            }
            let alert = NSAlert()
            alert.messageText = "连接这台设备？"
            alert.informativeText = "请核对设备地址 \(ip)。连接后将使用这台 Mac 同步数据。"
            alert.addButton(withTitle: "连接")
            alert.addButton(withTitle: "取消")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            DeviceClient.selectManually(ip, userInitiated: true)
            self.pointBridgeHere()
            self.refreshDeviceList()
        }
    }

    // MARK: - actions

    @objc private func setDeviceAddress() {
        let alert = NSAlert()
        alert.messageText = "设备地址"
        alert.informativeText = "请输入设备屏幕上显示的地址，例如 192.168.1.50。"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        input.stringValue = DeviceClient.host
        input.placeholderString = "192.168.1.50"
        alert.accessoryView = input
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            DeviceClient.selectManually(input.stringValue, userInitiated: true)
            refreshDeviceList()
        }
    }

    @objc private func pointBridgeHere() {
        guard let ip = DeviceClient.localIPv4() else {
            Self.toast("失败", "请检查这台 Mac 的网络连接。")
            return
        }
        let bridge = "\(ip):\(port)"
        let selected = DeviceClient.host
        DeviceClient.setBridgeHost(bridge) { error in
            guard selected == DeviceClient.host else { return }
            if let error = error {
                Self.toast("设置失败", error.localizedDescription)
            } else {
                Self.toast("正在连接", "请稍候，连接成功后菜单会显示绿色圆点。")
            }
        }
    }

    @objc private func showAddress() {
        let ip = DeviceClient.localIPv4() ?? "<本机局域网IP>"
        Self.toast("本机地址", "\(ip):\(port)\n\n设备状态  http://\(ip):\(port)/status\n手表状态  http://\(ip):\(port)/watch/status")
    }

    private static func toast(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
