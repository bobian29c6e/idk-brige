import AppKit
import ImageIO

private func decodeAnimatedGif(_ data: Data) -> [CGImage] {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return [] }
    return (0..<CGImageSourceGetCount(source)).compactMap {
        CGImageSourceCreateImageAtIndex(source, $0, nil)
    }
}

private func decodeCover(_ data: Data, w: Int, h: Int) -> CGImage? {
    guard data.count >= w * h * 2 else { return nil }
    let bytes = [UInt8](data)
    var rgba = [UInt8](repeating: 255, count: w * h * 4)
    for pixel in 0..<(w * h) {
        let offset = pixel * 2
        let value = (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
        rgba[pixel * 4] = UInt8((value >> 11) & 0x1f) << 3
        rgba[pixel * 4 + 1] = UInt8((value >> 5) & 0x3f) << 2
        rgba[pixel * 4 + 2] = UInt8(value & 0x1f) << 3
    }
    let cfData = CFDataCreate(nil, rgba, rgba.count)!
    guard let provider = CGDataProvider(data: cfData) else { return nil }
    return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                   bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: false,
                   intent: .defaultIntent)
}

struct MirrorAgentState {
    var status = "offline"
    var primaryPct: Double?
    var primaryResetMin: Int?
    var weeklyPct: Double?
    var weeklyResetMin: Int?
    var tokens = 0
    var needsInput = false
}

private struct SpriteCacheEntry {
    let revision: Int
    let custom: Bool
    let state: PetVisualState?
    let frames: [CGImage]
}

final class MirrorView: NSView {
    private static let width: CGFloat = 480
    private static let height: CGFloat = 272
    private static let netColumns = 120

    var mode = "dual"
    var deviceOnline = false
    var stale = true
    var claude = MirrorAgentState()
    var codex = MirrorAgentState()
    var claudeFrames: [CGImage] = []
    var codexFrames: [CGImage] = []
    var claudeFrameIndex = 0
    var codexFrameIndex = 0

    var netCPU = -1
    var netMem = -1
    var netHeaderDL = "0 B/s"
    var netHeaderUL = "0 B/s"
    private var netRx = [Double](repeating: 0, count: netColumns)
    private var netTx = [Double](repeating: 0, count: netColumns)

    var musicTitle = ""
    var musicArtist = ""
    var musicAlbum = ""
    var musicElapsed: Double = 0
    var musicDuration: Double = 0
    var musicPlaying = false
    var musicCover: CGImage?

    override var isFlipped: Bool { true }

    func setNetHistory(_ samples: [NetSpeedMonitor.Sample]) {
        let tail = Array(samples.suffix(Self.netColumns))
        let padding = max(0, Self.netColumns - tail.count)
        netRx = [Double](repeating: 0, count: padding) + tail.map(\.rx)
        netTx = [Double](repeating: 0, count: padding) + tail.map(\.tx)
        needsDisplay = true
    }

    func pushNetSample(rx: Double, tx: Double) {
        netRx.removeFirst()
        netRx.append(rx)
        netTx.removeFirst()
        netTx.append(tx)
        needsDisplay = true
    }

    static func speedText(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond >= 1_000_000 { return String(format: "%.1f MB/s", bytesPerSecond / 1_000_000) }
        if bytesPerSecond >= 1_000 { return String(format: "%.0f KB/s", bytesPerSecond / 1_000) }
        return String(format: "%.0f B/s", bytesPerSecond)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let scale = min(bounds.width / Self.width, bounds.height / Self.height)
        ctx.saveGState()
        ctx.translateBy(x: (bounds.width - Self.width * scale) / 2,
                        y: (bounds.height - Self.height * scale) / 2)
        ctx.scaleBy(x: scale, y: scale)
        NSColor.black.setFill()
        NSRect(x: 0, y: 0, width: Self.width, height: Self.height).fill()

        switch mode {
        case "claude": drawAgent(claude: true, ctx: ctx)
        case "codex": drawAgent(claude: false, ctx: ctx)
        case "net": drawNet(ctx)
        case "music": drawMusic(ctx)
        default: drawDual(ctx)
        }

        if !deviceOnline {
            drawText("设备离线", rect: NSRect(x: 0, y: 6, width: 480, height: 24),
                     size: 14, color: .systemRed, alignment: .center, weight: .bold)
        }
        ctx.restoreGState()
    }

    private func drawDual(_ ctx: CGContext) {
        drawText("CLAUDE", rect: NSRect(x: 18, y: 10, width: 204, height: 28),
                 size: 20, color: NSColor(hex: 0xe69b6c), weight: .bold)
        drawText("CODEX", rect: NSRect(x: 258, y: 10, width: 204, height: 28),
                 size: 20, color: NSColor(hex: 0x69d6a5), weight: .bold)
        drawSprite(claudeFrames, index: claudeFrameIndex,
                   rect: CGRect(x: 64, y: 43, width: 120, height: 120), ctx: ctx)
        drawSprite(codexFrames, index: codexFrameIndex,
                   rect: CGRect(x: 300, y: 43, width: 120, height: 120), ctx: ctx)
        drawAgentStatus(claude, x: 20, y: 169, width: 200)
        drawAgentStatus(codex, x: 260, y: 169, width: 200)
        drawCompactQuotas(claude, x: 30, color: NSColor(hex: 0xe69b6c))
        drawCompactQuotas(codex, x: 270, color: NSColor(hex: 0x69d6a5))
    }

    private func drawAgent(claude isClaude: Bool, ctx: CGContext) {
        let agent = isClaude ? claude : codex
        let accent = NSColor(hex: isClaude ? 0xe69b6c : 0x69d6a5)
        let frames = isClaude ? claudeFrames : codexFrames
        let index = isClaude ? claudeFrameIndex : codexFrameIndex
        drawText(isClaude ? "CLAUDE" : "CODEX",
                 rect: NSRect(x: 245, y: 24, width: 210, height: 38),
                 size: 28, color: accent, weight: .bold)
        drawSprite(frames, index: index, rect: CGRect(x: 42, y: 56, width: 150, height: 150), ctx: ctx)
        drawAgentStatus(agent, x: 245, y: 72, width: 210, fontSize: 20)
        if agent.primaryPct != nil {
            drawQuotaRow("5H", usedPct: agent.primaryPct, resetMin: agent.primaryResetMin,
                         x: 245, y: 98, width: 210, color: accent)
            drawQuotaRow("WEEK", usedPct: agent.weeklyPct, resetMin: agent.weeklyResetMin,
                         x: 245, y: 157, width: 210, color: accent)
        } else {
            drawQuotaRow("WEEK", usedPct: agent.weeklyPct, resetMin: agent.weeklyResetMin,
                         x: 245, y: 108, width: 210, color: accent, emphasized: true)
        }
        drawText("TOKENS \(compactTokenCount(agent.tokens))",
                 rect: NSRect(x: 245, y: 229, width: 210, height: 28),
                 size: 20, color: NSColor(hex: 0xf5f7fa), alignment: .center, weight: .medium)
    }

    private func drawAgentStatus(_ agent: MirrorAgentState, x: CGFloat, y: CGFloat,
                                 width: CGFloat, fontSize: CGFloat = 14) {
        drawText(agent.status, rect: NSRect(x: x, y: y, width: width, height: fontSize + 8),
                 size: fontSize, color: agent.needsInput ? .systemRed : NSColor(hex: 0xf5f7fa))
    }

    private func drawCompactQuotas(_ agent: MirrorAgentState, x: CGFloat, color: NSColor) {
        if agent.primaryPct != nil {
            drawText(quotaText("5H", agent.primaryPct), rect: NSRect(x: x, y: 187, width: 180, height: 13),
                     size: 11, color: NSColor(hex: 0x7f8a98))
            drawQuota(remainingQuotaPercent(agent.primaryPct), x: x, y: 201, width: 180, color: color)
            drawText(quotaText("WEEK", agent.weeklyPct), rect: NSRect(x: x, y: 211, width: 180, height: 13),
                     size: 11, color: NSColor(hex: 0x7f8a98))
            drawQuota(remainingQuotaPercent(agent.weeklyPct), x: x, y: 225, width: 180, color: color)
        } else {
            drawQuota(remainingQuotaPercent(agent.weeklyPct), x: x, y: 201, width: 180, color: color)
            drawText(quotaText("WEEK", agent.weeklyPct), rect: NSRect(x: x, y: 218, width: 180, height: 20),
                     size: 14, color: NSColor(hex: 0x7f8a98))
        }
    }

    private func drawQuotaRow(_ label: String, usedPct: Double?, resetMin: Int?,
                              x: CGFloat, y: CGFloat, width: CGFloat, color: NSColor,
                              emphasized: Bool = false) {
        let remaining = remainingQuotaPercent(usedPct)
        drawText(label, rect: NSRect(x: x, y: y, width: 54, height: 18),
                 size: emphasized ? 14 : 12, color: NSColor(hex: 0x8e99a7), weight: .bold)
        drawText(remaining.map { "\(Int($0.rounded()))%" } ?? "--%",
                 rect: NSRect(x: x + 54, y: y - 4, width: width - 54, height: 28),
                 size: emphasized ? 28 : 22, color: color, alignment: .right, weight: .bold)
        drawQuota(remaining, x: x + 15, y: y + 25, width: width - 15, color: color)
        drawText(resetText(resetMin), rect: NSRect(x: x, y: y + 34, width: width, height: 16),
                 size: 11, color: NSColor(hex: 0x8e99a7), alignment: .right)
    }

    private func quotaText(_ label: String, _ usedPct: Double?) -> String {
        remainingQuotaPercent(usedPct).map { "\(label) \(Int($0.rounded()))%" } ?? "\(label) --"
    }

    private func resetText(_ minutes: Int?) -> String {
        guard let minutes, minutes >= 0 else { return "RESET --" }
        if minutes >= 1_440 { return "RESET \(minutes / 1_440)d \((minutes % 1_440) / 60)h" }
        if minutes >= 60 { return "RESET \(minutes / 60)h \(minutes % 60)m" }
        return "RESET \(minutes)m"
    }

    private func drawQuota(_ pct: Double?, x: CGFloat, y: CGFloat, width: CGFloat, color: NSColor) {
        NSColor(hex: 0x303842).setFill()
        NSRect(x: x, y: y, width: width, height: 8).fill()
        guard let pct else { return }
        color.setFill()
        NSRect(x: x, y: y, width: width * CGFloat(max(0, min(100, pct)) / 100), height: 8).fill()
    }

    private func drawSprite(_ frames: [CGImage], index: Int, rect: CGRect, ctx: CGContext) {
        guard !frames.isEmpty else { return }
        let image = frames[min(index, frames.count - 1)]
        ctx.saveGState()
        ctx.interpolationQuality = .none
        ctx.translateBy(x: 0, y: rect.midY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: 0, y: -rect.midY)
        ctx.draw(image, in: rect)
        ctx.restoreGState()
    }

    private func drawNet(_ ctx: CGContext) {
        drawText("DOWNLOAD", rect: NSRect(x: 12, y: 8, width: 180, height: 20),
                 size: 14, color: NSColor(hex: 0x7f8a98))
        drawText("UPLOAD", rect: NSRect(x: 288, y: 8, width: 180, height: 20),
                 size: 14, color: NSColor(hex: 0x7f8a98))
        drawText(netHeaderDL, rect: NSRect(x: 12, y: 25, width: 210, height: 36),
                 size: 28, color: NSColor(hex: 0x69d6a5), weight: .bold)
        drawText(netHeaderUL, rect: NSRect(x: 258, y: 25, width: 210, height: 36),
                 size: 28, color: NSColor(hex: 0xffd166), weight: .bold)
        let chart = CGRect(x: 0, y: 68, width: 480, height: 168)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(chart)
        ctx.setStrokeColor(NSColor(hex: 0x28313b).cgColor)
        ctx.setLineWidth(1)
        for row in 1...3 {
            let y = chart.minY + chart.height * CGFloat(row) / 4
            ctx.move(to: CGPoint(x: 0, y: y)); ctx.addLine(to: CGPoint(x: 480, y: y)); ctx.strokePath()
        }
        let peak = max(10_240, (netRx + netTx).max() ?? 0)
        drawSeries(netRx, chart: chart, peak: peak, color: NSColor(hex: 0x69d6a5), ctx: ctx)
        drawSeries(netTx, chart: chart, peak: peak, color: NSColor(hex: 0xffd166), ctx: ctx)
        let cpu = netCPU >= 0 ? "\(netCPU)%" : "--"
        let mem = netMem >= 0 ? "\(netMem)%" : "--"
        drawText("CPU \(cpu)   MEM \(mem)", rect: NSRect(x: 0, y: 244, width: 480, height: 20),
                 size: 14, color: NSColor(hex: 0xaab5c2), alignment: .center)
    }

    private func drawSeries(_ values: [Double], chart: CGRect, peak: Double,
                            color: NSColor, ctx: CGContext) {
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(2)
        for (index, value) in values.enumerated() {
            let x = chart.minX + CGFloat(index) * chart.width / CGFloat(max(1, values.count - 1))
            let y = chart.maxY - CGFloat(max(0, min(1, value / peak))) * chart.height
            if index == 0 { ctx.move(to: CGPoint(x: x, y: y)) }
            else { ctx.addLine(to: CGPoint(x: x, y: y)) }
        }
        ctx.strokePath()
    }

    private func drawMusic(_ ctx: CGContext) {
        drawText("NOW PLAYING", rect: NSRect(x: 20, y: 14, width: 180, height: 20),
                 size: 14, color: NSColor(hex: 0x69d6a5), weight: .semibold)
        let coverRect = CGRect(x: 20, y: 45, width: 184, height: 184)
        if let musicCover {
            drawSprite([musicCover], index: 0, rect: coverRect, ctx: ctx)
        } else {
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fill(coverRect)
            ctx.setStrokeColor(NSColor(hex: 0x303842).cgColor)
            ctx.stroke(coverRect)
            drawText("MUSIC", rect: NSRect(x: 20, y: 122, width: 184, height: 28),
                     size: 20, color: NSColor(hex: 0x7f8a98), alignment: .center, weight: .bold)
        }
        drawText(musicTitle.isEmpty ? "No music" : musicTitle,
                 rect: NSRect(x: 224, y: 45, width: 232, height: 74),
                 size: 20, color: NSColor(hex: 0xf5f7fa), weight: .bold,
                 lineBreak: .byCharWrapping)
        drawText(musicArtist, rect: NSRect(x: 224, y: 128, width: 232, height: 22),
                 size: 14, color: NSColor(hex: 0xaab5c2))
        drawText(musicAlbum, rect: NSRect(x: 224, y: 154, width: 232, height: 18),
                 size: 12, color: NSColor(hex: 0x687482))
        let fraction = musicDuration > 0 ? max(0, min(1, musicElapsed / musicDuration)) : 0
        drawQuota(fraction * 100, x: 224, y: 195, width: 232,
                  color: musicPlaying ? NSColor(hex: 0x69d6a5) : .gray)
        drawText(formatMediaTime(musicElapsed), rect: NSRect(x: 224, y: 212, width: 90, height: 20),
                 size: 14, color: NSColor(hex: 0xaab5c2))
        drawText(formatMediaTime(musicDuration),
                 rect: NSRect(x: 366, y: 212, width: 90, height: 20),
                 size: 14, color: NSColor(hex: 0xaab5c2), alignment: .right)
    }

    private func formatMediaTime(_ value: Double) -> String {
        let seconds = max(0, Int(value.rounded(.down)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func drawText(_ text: String, rect: NSRect, size: CGFloat, color: NSColor,
                          alignment: NSTextAlignment = .left,
                          weight: NSFont.Weight = .regular,
                          lineBreak: NSLineBreakMode = .byTruncatingTail) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = lineBreak
        (text as NSString).draw(in: rect, withAttributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ])
    }
}

private extension NSColor {
    convenience init(hex: UInt32) {
        self.init(calibratedRed: CGFloat((hex >> 16) & 0xff) / 255,
                  green: CGFloat((hex >> 8) & 0xff) / 255,
                  blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }
}

final class MirrorPopoverController: NSObject, NSPopoverDelegate {
    private let service: StatusService
    private let netMonitor: NetSpeedMonitor
    private let nowPlaying: NowPlayingMonitor
    private let popover = NSPopover()
    private let mirror = MirrorView()
    private let modeControl = NSSegmentedControl(
        labels: ["Claude", "Codex", "双角色", "网速", "音乐"],
        trackingMode: .selectOne, target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "连接设备中…")
    private let brightnessSlider = NSSlider(value: 100, minValue: 0, maxValue: 100,
                                            target: nil, action: nil)
    private let brightnessValueLabel = NSTextField(labelWithString: "100%")
    private var pendingBrightness: Int?
    private var lastBrightnessSentAt = Date.distantPast
    private var pollTimer: Timer?
    private var animTimer: Timer?
    private var sweepTimer: Timer?
    private var spriteCache: [String: SpriteCacheEntry] = [:]
    private var fetchingSlots = Set<String>()
    private var lastInfo: DeviceInfo?

    init(service: StatusService, netMonitor: NetSpeedMonitor, nowPlaying: NowPlayingMonitor) {
        self.service = service
        self.netMonitor = netMonitor
        self.nowPlaying = nowPlaying
        super.init()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = makeContent()
    }

    private func makeContent() -> NSViewController {
        let controller = NSViewController()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 390))
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .center
        statusLabel.lineBreakMode = .byTruncatingMiddle
        brightnessSlider.target = self
        brightnessSlider.action = #selector(brightnessChanged)
        brightnessSlider.isContinuous = true
        brightnessValueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        brightnessValueLabel.textColor = .secondaryLabelColor
        brightnessValueLabel.alignment = .right
        let icon = NSImageView(image: NSImage(systemSymbolName: "sun.max.fill",
                                              accessibilityDescription: "亮度") ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        for view in [mirror, modeControl, icon, brightnessSlider, brightnessValueLabel, statusLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }
        NSLayoutConstraint.activate([
            mirror.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            mirror.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            mirror.widthAnchor.constraint(equalToConstant: 480),
            mirror.heightAnchor.constraint(equalToConstant: 272),
            modeControl.topAnchor.constraint(equalTo: mirror.bottomAnchor, constant: 10),
            modeControl.leadingAnchor.constraint(equalTo: mirror.leadingAnchor),
            modeControl.trailingAnchor.constraint(equalTo: mirror.trailingAnchor),
            icon.leadingAnchor.constraint(equalTo: mirror.leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: brightnessSlider.centerYAnchor),
            brightnessSlider.topAnchor.constraint(equalTo: modeControl.bottomAnchor, constant: 8),
            brightnessSlider.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            brightnessSlider.trailingAnchor.constraint(equalTo: brightnessValueLabel.leadingAnchor, constant: -8),
            brightnessValueLabel.centerYAnchor.constraint(equalTo: brightnessSlider.centerYAnchor),
            brightnessValueLabel.trailingAnchor.constraint(equalTo: mirror.trailingAnchor),
            brightnessValueLabel.widthAnchor.constraint(equalToConstant: 42),
            statusLabel.topAnchor.constraint(equalTo: brightnessSlider.bottomAnchor, constant: 7),
            statusLabel.leadingAnchor.constraint(equalTo: mirror.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: mirror.trailingAnchor),
        ])
        controller.view = container
        return controller
    }

    func toggle(relativeTo button: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            startTimers()
            tick()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        [pollTimer, animTimer, sweepTimer].forEach { $0?.invalidate() }
        pollTimer = nil
        animTimer = nil
        sweepTimer = nil
    }

    private func startTimers() {
        [pollTimer, animTimer, sweepTimer].forEach { $0?.invalidate() }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        animTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.animate() }
        sweepTimer = Timer.scheduledTimer(withTimeInterval: NetSpeedMonitor.sampleInterval,
                                          repeats: true) { [weak self] _ in self?.sweep() }
    }

    @objc private func brightnessChanged() {
        let level = Int(brightnessSlider.doubleValue.rounded())
        brightnessValueLabel.stringValue = "\(level)%"
        pendingBrightness = level
        let final = NSApp.currentEvent.map { $0.type != .leftMouseDragged } ?? true
        if !final, Date().timeIntervalSince(lastBrightnessSentAt) < 0.25 { return }
        flushBrightness()
    }

    private func flushBrightness() {
        guard let level = pendingBrightness else { return }
        pendingBrightness = nil
        lastBrightnessSentAt = Date()
        DeviceClient.setBrightness(level) { _ in }
    }

    private func tick() {
        DeviceClient.fetchInfo { [weak self] result in
            guard let self, self.popover.isShown else { return }
            switch result {
            case .failure:
                self.mirror.deviceOnline = false
                self.mirror.stale = true
                self.mirror.needsDisplay = true
                self.statusLabel.stringValue = DeviceClient.host.isEmpty
                    ? "未设置设备地址（右键菜单 → 设置设备地址）" : "无法连接 \(DeviceClient.host)"
            case let .success(info):
                self.lastInfo = info
                self.mirror.deviceOnline = true
                self.mirror.stale = info.lastUpdateS < 0 || info.lastUpdateS > 10
                self.applyScene(info)
                self.ensureSprites(info)
                self.syncBrightness(info)
                self.modeControl.selectedSegment = DeviceClient.allowedModes.firstIndex(of: info.mode) ?? 2
                self.statusLabel.stringValue = "\(info.ip) · \(info.mode) · 数据 \(info.bridge)"
            }
        }
    }

    private func syncBrightness(_ info: DeviceInfo) {
        guard pendingBrightness == nil, Date().timeIntervalSince(lastBrightnessSentAt) > 2 else { return }
        brightnessSlider.doubleValue = Double(info.brightness)
        brightnessValueLabel.stringValue = "\(info.brightness)%"
    }

    private func applyScene(_ info: DeviceInfo) {
        let enteredNet = info.effective == "net" && mirror.mode != "net"
        mirror.mode = info.effective
        if enteredNet {
            let history = NetSpeedMonitor.downsample(netMonitor.history(240), maxPoints: 120)
            mirror.setNetHistory(history)
        }
        let snapshot = service.snapshot()
        mirror.claude = MirrorAgentState(status: snapshot.claude.status,
                                         primaryPct: snapshot.claude.fiveHourPct,
                                         primaryResetMin: snapshot.claude.fiveHourResetMin,
                                         weeklyPct: snapshot.claude.sevenDayPct,
                                         weeklyResetMin: snapshot.claude.sevenDayResetMin,
                                         tokens: snapshot.claude.tokensToday,
                                         needsInput: snapshot.claude.needsInput)
        mirror.codex = MirrorAgentState(status: snapshot.codex.status,
                                        primaryPct: snapshot.codex.primaryPct,
                                        primaryResetMin: snapshot.codex.primaryResetMin,
                                        weeklyPct: snapshot.codex.weeklyPct,
                                        weeklyResetMin: snapshot.codex.weeklyResetMin,
                                        tokens: snapshot.codex.tokensToday,
                                        needsInput: snapshot.codex.needsInput)
        if info.effective == "music" {
            let playing = nowPlaying.snapshot
            mirror.musicTitle = playing.title
            mirror.musicArtist = playing.artist
            mirror.musicAlbum = playing.album
            mirror.musicElapsed = playing.elapsed
            mirror.musicDuration = playing.duration
            mirror.musicPlaying = playing.playing
            mirror.musicCover = decodeCover(nowPlaying.coverRGB565, w: 128, h: 128)
        }
        mirror.needsDisplay = true
    }

    private func ensureSprites(_ info: DeviceInfo) {
        let slots: [String]
        if info.effective == "dual" { slots = ["claude", "codex"] }
        else if info.effective == "claude" || info.effective == "codex" { slots = [info.effective] }
        else { return }
        let snapshot = service.snapshot()
        for slot in slots {
            let agentStatus = slot == "claude" ? snapshot.claude.status : snapshot.codex.status
            let needsInput = slot == "claude" ? snapshot.claude.needsInput : snapshot.codex.needsInput
            let visualState = PetVisualState.resolve(status: agentStatus, needsInput: needsInput)
            if slot == "codex",
               let frames = CodexDesktopPetSyncCoordinator.shared.frames(snapshot: snapshot) {
                let revision = info.spriteRev
                if let cached = spriteCache[slot], cached.revision == revision,
                   cached.custom, cached.state == visualState {
                    applySprite(cached.frames, slot: slot)
                } else {
                    storeSprite(frames, slot: slot, revision: revision,
                                custom: true, state: visualState)
                }
                continue
            }
            if let metadata = PetAnimationStore.shared.metadata(slot: slot),
               let animation = PetAnimationStore.shared.animation(slot: slot, state: visualState) {
                if let cached = spriteCache[slot], cached.revision == metadata.revision,
                   cached.custom, cached.state == visualState {
                    applySprite(cached.frames, slot: slot)
                } else {
                    storeSprite(decodeAnimatedGif(animation.gif), slot: slot,
                                revision: metadata.revision, custom: true, state: visualState)
                }
                continue
            }
            let custom = slot == "claude" ? info.claudeCustomSprite : info.codexCustomSprite
            if let cached = spriteCache[slot], cached.revision == info.spriteRev,
               cached.custom == custom, cached.state == nil {
                applySprite(cached.frames, slot: slot)
                continue
            }
            if custom { fetchCustomSprite(slot: slot, revision: info.spriteRev) }
            else { loadDefaultSprite(slot: slot, revision: info.spriteRev) }
        }
    }

    private func loadDefaultSprite(slot: String, revision: Int) {
        guard let url = ResourceLoader.url(name: "\(slot)-default", extension: "gif"),
              let data = try? Data(contentsOf: url) else { return }
        storeSprite(decodeAnimatedGif(data), slot: slot, revision: revision,
                    custom: false, state: nil)
    }

    private func fetchCustomSprite(slot: String, revision: Int) {
        guard !fetchingSlots.contains(slot) else { return }
        fetchingSlots.insert(slot)
        DeviceClient.fetchSpriteGif(slot: slot) { [weak self] result in
            guard let self else { return }
            self.fetchingSlots.remove(slot)
            guard case let .success(data) = result else { return }
            self.storeSprite(decodeAnimatedGif(data), slot: slot, revision: revision,
                             custom: true, state: nil)
        }
    }

    private func storeSprite(_ frames: [CGImage], slot: String, revision: Int,
                             custom: Bool, state: PetVisualState?) {
        guard !frames.isEmpty else { return }
        spriteCache[slot] = SpriteCacheEntry(revision: revision, custom: custom,
                                             state: state, frames: frames)
        applySprite(frames, slot: slot)
    }

    private func applySprite(_ frames: [CGImage], slot: String) {
        if slot == "claude" { mirror.claudeFrames = frames }
        else { mirror.codexFrames = frames }
        mirror.needsDisplay = true
    }

    private func sweep() {
        guard mirror.mode == "net", popover.isShown else { return }
        let current = netMonitor.current
        let smooth = netMonitor.currentSmoothed
        mirror.netHeaderDL = MirrorView.speedText(smooth.rx)
        mirror.netHeaderUL = MirrorView.speedText(smooth.tx)
        let stats = SystemStatsMonitor.shared.snapshot()
        mirror.netCPU = stats.cpu
        mirror.netMem = stats.mem
        mirror.pushNetSample(rx: current.rx, tx: current.tx)
    }

    private func animate() {
        guard lastInfo != nil else { return }
        if !mirror.claudeFrames.isEmpty {
            mirror.claudeFrameIndex = (mirror.claudeFrameIndex + 1) % mirror.claudeFrames.count
        } else { mirror.claudeFrameIndex = 0 }
        if !mirror.codexFrames.isEmpty {
            mirror.codexFrameIndex = (mirror.codexFrameIndex + 1) % mirror.codexFrames.count
        } else { mirror.codexFrameIndex = 0 }
        mirror.needsDisplay = true
    }

    @objc private func modeChanged() {
        let mode = DeviceClient.allowedModes[max(0, modeControl.selectedSegment)]
        DeviceClient.setDisplayMode(mode) { [weak self] _ in self?.tick() }
    }
}
