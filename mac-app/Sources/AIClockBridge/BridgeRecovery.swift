import Foundation

struct BridgeRecovery {
    var route = ""
    var nextCheck = Date.distantPast
    var busy = false
    var failures = 0
    var message = ""

    mutating func begin(address: String, now: Date, online: Bool, known: String?) -> Bool {
        guard !busy else { return false }
        let changed = address != route
        route = address
        if online && known == address {
            failures = 0
            message = ""
            return false
        }
        guard changed || now >= nextCheck else { return false }
        busy = true
        return true
    }

    mutating func finish(_ status: String, failed: Bool, now: Date) {
        busy = false
        failures = failed ? min(failures + 1, 9999) : 0
        message = failed ? "\(status) ×\(failures)" : status
        nextCheck = now.addingTimeInterval(failures >= 3 ? 30 : 10)
    }

    static func shouldUpdate(current: String, desired: String, known: String?, selected: Bool) -> Bool {
        !desired.isEmpty && current != desired && (current.isEmpty ? selected : current == known)
    }
}

extension DeviceInfo {
    func diagnosis(expected: String?) -> String {
        if bridgeError == "wifi" { return "Wi-Fi 已断开" }
        if bridge.isEmpty { return "未设置桥接地址" }
        if let expected, bridge != expected { return "桥接地址不同 · \(bridge)" }
        let labels = ["connect": "TCP 连接失败", "timeout": "响应超时", "http": "HTTP 错误",
                      "json": "数据格式错误", "incomplete": "响应不完整", "transport": "传输中断",
                      "memory": "内存不足", "client": "客户端初始化失败"]
        if let reason = labels[bridgeError] { return "\(reason) ×\(bridgeFailures) · \(elapsedMS)ms" }
        if lastUpdateS < 0 { return "等待首次数据" }
        return lastUpdateS > 10 ? "数据已中断 \(lastUpdateS)秒" : "桥接已连接"
    }
}
