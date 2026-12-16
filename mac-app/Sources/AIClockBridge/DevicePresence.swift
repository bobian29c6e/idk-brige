import Foundation

/// In-memory history for this Bridge run. Accessed on the main queue.
struct DevicePresence {
    struct Entry {
        let ip: String
        var lastPoll: Date
        var verified = false
        var lastVerification = Date.distantPast

        func isOnline(at now: Date) -> Bool {
            now.timeIntervalSince(lastPoll) <= 15
        }

        func status(at now: Date) -> String {
            guard !isOnline(at: now) else { return "在线" }
            let seconds = max(0, Int(now.timeIntervalSince(lastPoll)))
            let age = seconds < 60 ? "\(seconds)秒" : seconds < 3600 ? "\(seconds / 60)分钟" : "\(seconds / 3600)小时"
            return "离线 · \(age)前连接"
        }
    }

    private var entries: [String: Entry] = [:]

    /// Returns true only when a device identity check is due.
    mutating func observe(ip: String, at now: Date) -> Bool {
        var entry = entries[ip] ?? Entry(ip: ip, lastPoll: now)
        entry.lastPoll = now
        let verify = !entry.verified && now.timeIntervalSince(entry.lastVerification) >= 30
        if verify { entry.lastVerification = now }
        entries[ip] = entry
        return verify
    }

    mutating func confirm(ip: String) {
        entries[ip]?.verified = true
    }

    var devices: [Entry] {
        entries.values.filter(\.verified).sorted {
            $0.ip.compare($1.ip, options: .numeric) == .orderedAscending
        }
    }
}
