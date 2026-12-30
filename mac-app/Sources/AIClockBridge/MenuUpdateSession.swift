import Network
import AppKit
import WebKit

// AppKit owns the entire UI. WebKit runs the bundled protocol and WebCrypto
// offline, without a browser window, network navigation or loopback server.
final class MenuUpdateSession: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    private let engine: WKWebView
    private let request: (String, Data, @escaping (Data) -> Void) -> Void
    private let inline: MenuUpdateView
    private var pending: FirmwarePackage?
    private var finished: ((Bool,String) -> Void)?
    var onPairing: ((Bool) -> Void)?
    private let address: String
    private let resource: URL
    private var started = false

    init(ip: String, id: String, address: String, inline: MenuUpdateView,
         transport: ((String, Data, @escaping (Data) -> Void) -> Void)?) throws {
        guard IPv4Address(ip) != nil, UpgradeSession.valid(id) else { throw URLError(.badURL) }
        if let transport { request = transport }
        else { request = try UpgradeSession(ip: ip, id: id).request }
        self.inline = inline
        self.address = address
        guard let resource = Bundle.main.url(forResource: "OTA", withExtension: "html") ??
            Bundle.module.url(forResource: "OTA", withExtension: "html") else { throw URLError(.fileDoesNotExist) }
        self.resource = resource
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        if #available(macOS 14, *) { config.preferences.inactiveSchedulingPolicy = .none }
        let source = """
        window.otakuNative = {target:['\(id)','\(ip)',''],
          send: value=>window.webkit.messageHandlers.update.postMessage(value)};
        """
        config.userContentController.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        engine = WKWebView(frame: .zero, configuration: config)
        super.init()
        engine.navigationDelegate = self
        engine.configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "update")
    }

    func install(_ package: FirmwarePackage, completion: @escaping (Bool,String) -> Void) {
        guard !started else { return }
        started = true
        pending = package
        finished = completion
        inline.show("正在检查更新", address + "  ·  " + package.version)
        engine.loadFileURL(resource, allowingReadAccessTo: resource)
    }

    private func complete(_ success: Bool, _ text: String) {
        guard let finished else { return }
        self.finished = nil
        started = false
        inline.finish("")
        engine.configuration.userContentController.removeScriptMessageHandler(forName: "update", contentWorld: .page)
        finished(success, text)
    }

    private func renderInline(_ state: [String: Any], view: MenuUpdateView) {
        let working = state["busy"] as? Bool == true
        let text = state["message"] as? String ?? ""
        if let package = pending {
            guard !working else { return }
            guard state["ready"] as? Bool == true,
                  let version = state["version"] as? String, package.newer(than: version) else {
                complete(false, text.contains(".bin") ? "设备版本已变化，请重新检查" : text)
                return
            }
            pending = nil
            execute("""
                await run(async()=>{
                  await chooseFile(new Blob([Uint8Array.from(atob(encoded), c=>c.charCodeAt(0))]));
                  await upgrade();
                })
                """, arguments: ["encoded": package.bytes.base64EncodedString()])
            return
        }
        if !working {
            complete(state["confirmed"] as? Bool == true, text)
            return
        }
        let percent = state["progress"] as? Double ?? 0
        let writing = text.contains("正在写入")
        let reboot = text.contains("重启")
        let label = writing ? "正在更新  \(Int(percent))%" : reboot ? "正在重启设备" :
            text.contains("重试") ? "正在重试" : text.contains("取消") ? "正在取消" : "正在准备更新"
        let canStop = state["canCancel"] as? Bool == true && !text.contains("取消")
        view.show(label, address + (reboot ? "  ·  等待确认" : "  ·  请保持通电"), percent: percent,
                  button: "取消", action: canStop ? { [weak self] in self?.execute("stop=true;show('正在取消…')") } : nil)
    }

    private func execute(_ code: String, arguments: [String: Any] = [:]) {
        engine.callAsyncJavaScript(code + ";return true", arguments: arguments, in: nil, in: .page) { [weak self] result in
            if case .failure = result { self?.failed() }
        }
    }

    private func failed() { complete(false, "连接中断，请检查设备版本") }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed() }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failed() }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.request.url == resource ? .allow : .cancel)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive event: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard started, event.frameInfo.isMainFrame, event.webView === engine,
              let data = event.body as? [String: Any] else { replyHandler(nil,"closed"); return }
        if let state = data["state"] as? [String: Any] {
            renderInline(state, view: inline)
            replyHandler(true,nil)
        } else if let path = data["path"] as? String, let encoded = data["body"] as? String,
                  path != "revoke", let body = Data(base64Encoded: encoded) {
            request(path, body) { replyHandler(String(decoding: $0, as: UTF8.self),nil) }
        } else if data["prompt"] != nil {
            inline.requestCode { [weak self] code in
                self?.onPairing?(false)
                replyHandler(code,nil)
            }
            onPairing?(true)
        } else { replyHandler(nil,"invalid") }
    }
}
