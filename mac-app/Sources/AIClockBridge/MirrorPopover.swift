import AppKit
import ImageIO

private func decodeAnimatedGif(_ data: Data) -> [CGImage] {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return [] }
    return (0..<CGImageSourceGetCount(source)).compactMap {
        CGImageSourceCreateImageAtIndex(source, $0, nil)
    }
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

private enum SpriteSource: Equatable {
    case desktop
    case local(Int, PetVisualState)
    case device(Int)
}

final class MirrorView: NSView {
    private static let width: CGFloat = 480
    private static let height: CGFloat = 272

    var mode = "codex"
    var deviceOnline: Bool?
    var codex = MirrorAgentState()
    var codexFrames: [CGImage] = []
    var codexFrameIndex = 0

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let scale = min(bounds.width / Self.width, bounds.height / Self.height)
        ctx.saveGState()
        ctx.translateBy(x: (bounds.width - Self.width * scale) / 2,
                        y: (bounds.height - Self.height * scale) / 2)
        ctx.scaleBy(x: scale, y: scale)
        NSColor.black.setFill()
        NSRect(x: 0, y: 0, width: Self.width, height: Self.height).fill()

        drawAgent(ctx)

        if deviceOnline == false {
            drawText("设备离线", rect: NSRect(x: 0, y: 6, width: 480, height: 24),
                     size: 14, color: .systemRed, alignment: .center, weight: .bold)
        }
        ctx.restoreGState()
    }

    private func drawAgent(_ ctx: CGContext) {
        let accent = NSColor(hex: 0x69d6a5)
        drawText("CODEX",
                 rect: NSRect(x: 245, y: 24, width: 210, height: 38),
                 size: 28, color: accent, weight: .bold)
        drawSprite(codexFrames, index: codexFrameIndex,
                   rect: CGRect(x: 42, y: 56, width: 150, height: 150), ctx: ctx)
        drawAgentStatus(codex, x: 245, y: 72, width: 210, fontSize: 20)
        if codex.primaryPct != nil {
            drawQuotaRow("5H", usedPct: codex.primaryPct, resetMin: codex.primaryResetMin,
                         x: 245, y: 98, width: 210, color: accent)
            drawQuotaRow("WEEK", usedPct: codex.weeklyPct, resetMin: codex.weeklyResetMin,
                         x: 245, y: 157, width: 210, color: accent)
        } else {
            drawQuotaRow("WEEK", usedPct: codex.weeklyPct, resetMin: codex.weeklyResetMin,
                         x: 245, y: 108, width: 210, color: accent, emphasized: true)
        }
        drawText("TOKENS \(compactTokenCount(codex.tokens))",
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
    typealias InfoRequest = (URL, @escaping (Result<DeviceInfo, Error>) -> Void) -> Void
    private let port: UInt16
    private let snapshot: () -> Snapshot
    private let fetchInfo: InfoRequest
    private let popover = NSPopover()
    let mirror = MirrorView()
    let statusLabel = NSTextField(labelWithString: "连接设备中…")
    let brightnessSlider = NSSlider(value: 100, minValue: 0, maxValue: 100,
                                            target: nil, action: nil)
    let brightnessValueLabel = NSTextField(labelWithString: "100%")
    private var pendingBrightness: Int?
    private var lastBrightnessSentAt = Date.distantPast
    private var pollTimer: Timer?
    private var animTimer: Timer?
    private var spriteSource: SpriteSource?
    private var spriteRequest: UUID?
    private var infoRequest: UUID?
    private var target: URL?

    convenience init(service: StatusService, port: UInt16) {
        self.init(port: port, snapshot: service.snapshot)
    }

    init(port: UInt16 = 8765, snapshot: @escaping () -> Snapshot,
         fetchInfo: @escaping InfoRequest = { DeviceClient.fetchInfo(target: $0, completion: $1) }) {
        self.port = port
        self.snapshot = snapshot
        self.fetchInfo = fetchInfo
        super.init()
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        popover.contentViewController = makeContent()
    }

    private func makeContent() -> NSViewController {
        let controller = NSViewController()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 350))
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
        for view in [mirror, icon, brightnessSlider, brightnessValueLabel, statusLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }
        NSLayoutConstraint.activate([
            mirror.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            mirror.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            mirror.widthAnchor.constraint(equalToConstant: 480),
            mirror.heightAnchor.constraint(equalToConstant: 272),
            icon.leadingAnchor.constraint(equalTo: mirror.leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: brightnessSlider.centerYAnchor),
            brightnessSlider.topAnchor.constraint(equalTo: mirror.bottomAnchor, constant: 12),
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
            resetDevice(DeviceClient.baseURL)
            tick()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            startTimers()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        [pollTimer, animTimer].forEach { $0?.invalidate() }
        pollTimer = nil
        animTimer = nil
        infoRequest = nil
        spriteRequest = nil
    }

    private func startTimers() {
        [pollTimer, animTimer].forEach { $0?.invalidate() }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        animTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.animate() }
    }

    @objc private func brightnessChanged() {
        guard target == DeviceClient.baseURL, mirror.deviceOnline == true else { return }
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

    private func resetDevice(_ url: URL?) {
        target = url
        infoRequest = nil
        spriteRequest = nil
        pendingBrightness = nil
        lastBrightnessSentAt = .distantPast
        mirror.deviceOnline = nil
        brightnessSlider.isEnabled = false
        brightnessSlider.doubleValue = 0
        brightnessValueLabel.stringValue = "—"
        statusLabel.stringValue = url.map { "正在连接 " + ($0.host ?? "") } ?? "尚未添加设备"
        if case .device = spriteSource { setFrames([], source: nil) }
    }

    func tick() {
        if target != DeviceClient.baseURL { resetDevice(DeviceClient.baseURL) }
        // A slow or missing ESP must never gate the local preview.
        let local = snapshot()
        applyScene(local)
        updateLocalSprite(local)
        guard let target, infoRequest == nil else { return }
        let request = UUID()
        infoRequest = request
        fetchInfo(target) { [weak self] result in
            guard let self, self.infoRequest == request else { return }
            self.infoRequest = nil
            guard DeviceClient.baseURL == target else { return }
            switch result {
            case .failure:
                self.resetDevice(target)
                self.mirror.deviceOnline = false
                self.statusLabel.stringValue = "无法连接 " + DeviceClient.host
            case let .success(info):
                self.mirror.deviceOnline = true
                self.brightnessSlider.isEnabled = true
                self.syncBrightness(info)
                self.updateDeviceSprite(info)
                let diagnosis = info.diagnosis(expected: DeviceClient.localIPv4().map { "\($0):\(self.port)" })
                self.statusLabel.stringValue = "\(info.ip) · \(diagnosis)"
            }
            self.mirror.needsDisplay = true
        }
    }

    private func syncBrightness(_ info: DeviceInfo) {
        guard pendingBrightness == nil, Date().timeIntervalSince(lastBrightnessSentAt) > 2 else { return }
        brightnessSlider.doubleValue = Double(info.brightness)
        brightnessValueLabel.stringValue = "\(info.brightness)%"
    }

    private func applyScene(_ snapshot: Snapshot) {
        mirror.codex = MirrorAgentState(status: snapshot.codex.status,
                                        primaryPct: snapshot.codex.primaryPct,
                                        primaryResetMin: snapshot.codex.primaryResetMin,
                                        weeklyPct: snapshot.codex.weeklyPct,
                                        weeklyResetMin: snapshot.codex.weeklyResetMin,
                                        tokens: snapshot.codex.tokensToday,
                                        needsInput: snapshot.codex.needsInput)
        mirror.needsDisplay = true
    }

    private func updateLocalSprite(_ snapshot: Snapshot) {
        if let frames = CodexDesktopPetSyncCoordinator.shared.frames(snapshot: snapshot) {
            spriteRequest = nil
            // The coordinator caches by the selected avatar and its animation state.
            setFrames(frames, source: .desktop)
            return
        }
        let state = PetVisualState.resolve(status: snapshot.codex.status, needsInput: snapshot.codex.needsInput)
        if let meta = PetAnimationStore.shared.metadata(slot: "codex") {
            let source = SpriteSource.local(meta.revision, state)
            if spriteSource == source { return }
            if let animation = PetAnimationStore.shared.animation(slot: "codex", state: state) {
                let frames = decodeAnimatedGif(animation.gif)
                if !frames.isEmpty {
                    spriteRequest = nil
                    setFrames(frames, source: source)
                    return
                }
            }
        }
        if case .device = spriteSource { return }
        setFrames([], source: nil)
    }

    private func updateDeviceSprite(_ info: DeviceInfo) {
        // Older devices may be the only source of a custom GIF.
        if case .local = spriteSource { return }
        if spriteSource == .desktop { return }
        guard info.codexCustomSprite, info.effective == "codex" else {
            spriteRequest = nil
            setFrames([], source: nil)
            return
        }
        let source = SpriteSource.device(info.spriteRev)
        guard spriteSource != source, spriteRequest == nil else { return }
        let request = UUID()
        spriteRequest = request
        DeviceClient.fetchSpriteGif(slot: "codex") { [weak self] result in
            guard let self, self.spriteRequest == request else { return }
            self.spriteRequest = nil
            guard self.target == DeviceClient.baseURL, case let .success(data) = result else { return }
            let frames = decodeAnimatedGif(data)
            if !frames.isEmpty { self.setFrames(frames, source: source) }
        }
    }

    private func setFrames(_ frames: [CGImage], source: SpriteSource?) {
        spriteSource = source
        mirror.codexFrames = frames
        if mirror.codexFrameIndex >= frames.count { mirror.codexFrameIndex = 0 }
        mirror.needsDisplay = true
    }

    private func animate() {
        guard mirror.codexFrames.count > 1 else { return }
        mirror.codexFrameIndex = (mirror.codexFrameIndex + 1) % mirror.codexFrames.count
        mirror.needsDisplay = true
    }

}
