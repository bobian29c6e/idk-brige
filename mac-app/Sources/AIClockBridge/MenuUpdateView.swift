import AppKit

/// One persistent row. Closing the menu only detaches the view from its window.
final class MenuUpdateView: NSView {
    let title = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    let progress = NSProgressIndicator()
    let button = NSButton()
    private var action: (() -> Void)?
    private var code = ""
    private var reply: ((String) -> Void)?
    private var expiry: Timer?
    let keypad = NSView(frame: NSRect(x: 0, y: 0, width: 264, height: 112))
    var pairing = false

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 264, height: 62))
        title.font = .systemFont(ofSize: 14, weight: .medium)
        title.frame = NSRect(x: 14, y: 34, width: 150, height: 20)
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        detail.frame = NSRect(x: 14, y: 13, width: 236, height: 18)
        detail.lineBreakMode = .byTruncatingTail
        progress.frame = NSRect(x: 14, y: 4, width: 236, height: 6)
        progress.isIndeterminate = false
        progress.maxValue = 100
        progress.controlSize = .small
        button.frame = NSRect(x: 162, y: 31, width: 92, height: 26)
        button.bezelStyle = .rounded
        button.target = self
        button.action = #selector(tap)
        [title, detail, progress, button].forEach { addSubview($0) }
        for (index,key) in ["1","2","3","4","5","6","7","8","9","删除","0","确认"].enumerated() {
            let item = NSButton(title: key, target: self, action: #selector(enter(_:)))
            item.frame = NSRect(x: 10 + (index % 3)*81, y: 84 - (index / 3)*27, width: 80, height: 26)
            keypad.addSubview(item)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ label: String, _ subtitle: String, percent: Double? = nil,
              button name: String = "", action: (() -> Void)? = nil) {
        title.stringValue = label
        detail.stringValue = subtitle
        detail.toolTip = subtitle
        progress.isHidden = percent == nil
        progress.doubleValue = percent ?? 0
        button.title = name
        button.isHidden = action == nil
        self.action = action
    }

    @objc private func tap() {
        let handler = action
        action = nil
        handler?()
    }

    func requestCode(_ callback: @escaping (String) -> Void) {
        pairing = true
        reply = callback
        show("输入设备配对码", "请看设备屏幕上的六位数字", button: "取消") { [weak self] in self?.finish("") }
        let timer = Timer(timeInterval: 120, repeats: false) { [weak self] _ in
            DispatchQueue.main.async { self?.finish("") }
        }
        expiry = timer
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
    }

    @objc private func enter(_ sender: NSButton) {
        guard pairing else { return }
        switch sender.title {
        case "删除": if !code.isEmpty { code.removeLast() }
        case "确认": if code.count == 6 { finish(code); return }
        default: if code.count < 6 { code += sender.title }
        }
        detail.stringValue = String(repeating: "●  ", count: code.count) + String(repeating: "○  ", count: 6-code.count)
    }

    func finish(_ value: String) {
        expiry?.invalidate()
        expiry = nil
        code = ""
        pairing = false
        let handler = reply
        reply = nil
        handler?(value)
    }
}
