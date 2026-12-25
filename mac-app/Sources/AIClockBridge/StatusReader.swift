import Foundation

// Reads local Codex JSONL session logs without accessing account credentials:
//   ~/.codex/sessions/**/*.jsonl    (Codex CLI rollouts, incl. rate_limits)

struct ClaudeStatus {
    var status: String = "offline"
    var tokensToday: Int = 0
    var sessionMin: Int = 0
    var sessionWindowMin: Int = 300
    var fiveHourPct: Double? = nil
    var fiveHourResetMin: Int? = nil
    var sevenDayPct: Double? = nil
    var sevenDayResetMin: Int? = nil
    var needsInput: Bool = false // waiting on a permission/approval prompt
}

struct CodexStatus {
    var status: String = "offline"
    var tokensToday: Int = 0
    var primaryPct: Double? = nil
    var primaryWindowMin: Int? = nil
    var primaryResetMin: Int? = nil
    var weeklyPct: Double? = nil
    var weeklyWindowMin: Int? = nil
    var weeklyResetMin: Int? = nil
    var needsInput: Bool = false
}

struct Snapshot {
    var claude: ClaudeStatus
    var codex: CodexStatus
    var ts: Int
}

/// Reads the logs and derives status, with a small time cache so back-to-back
/// HTTP polls and the menu-bar timer don't each re-scan the whole tree.
final class StatusService {
    typealias BaseStatusLoader = () -> (ClaudeStatus, CodexStatus)
    typealias CodexLifecycleLoader = () -> String?

    private let codexDir: String
    private let codexProcessStart: () -> TimeInterval?
    private var lifecycleFiles: [URL: (mtime: Date, size: Int, status: String?)] = [:]
    private let baseStatusLoader: BaseStatusLoader?
    private let codexLifecycleLoader: CodexLifecycleLoader?

    /// Real OAuth quota (5h/weekly windows) merged into snapshots when set;
    /// log-derived values remain the fallback for offline use.
    var usage: UsageFetcher?


    // Hook-pushed live state (POST /event from Claude Code / Codex hooks).
    // Events beat the mtime heuristic while fresh: "working" for up to 10min
    // (a long tool run emits nothing between PreToolUse and PostToolUse),
    // "idle" for 60s (long enough to kill the mtime tail after Stop, short
    // enough that a session without hooks isn't stuck idle).
    private struct AgentEvent {
        let state: String // "working" | "idle"
        let at: TimeInterval
    }

    private var claudeEvent: AgentEvent?
    private var codexEvent: AgentEvent?
    // "needs input": a permission/approval prompt is on screen, waiting on the
    // user. Set by an attention event, cleared by the next concrete lifecycle
    // event (the prompt got answered) or by TTL.
    private var claudeNeedsInputAt: TimeInterval?
    private var codexNeedsInputAt: TimeInterval?
    private let workingEventTTL: TimeInterval = 10 * 60
    private let idleEventTTL: TimeInterval = 60
    private let needsInputTTL: TimeInterval = 5 * 60

    private static let workingEvents: Set<String> = [
        "UserPromptSubmit", "PreToolUse", "PostToolUse", "SubagentStart", "SubagentStop",
        "PreCompact", "PostCompact", "WorktreeCreate",
    ]
    private static let idleEvents: Set<String> = [
        "Stop", "SessionEnd", "SessionStart",
    ]
    // Codex PermissionRequest and MCP Elicitation are always a real "act now"
    // prompt. Claude's Notification is broader — it also fires on task
    // completion / 60s-idle — so it only counts as needs-input when its
    // message is actually a permission request (see isPermissionNotification).
    private static let attentionEvents: Set<String> = [
        "Elicitation", "PermissionRequest",
    ]

    private func isPermissionNotification(_ message: String?) -> Bool {
        guard let m = message?.lowercased() else { return false }
        return m.contains("permission") || m.contains("approve") || m.contains("approval")
    }

    /// Called by the /event endpoint. Unknown event names are ignored.
    /// `message` is only sent for Claude's Notification hook.
    func recordEvent(agent: String, event: String, message: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        // Claude Notification: flash only for permission prompts, not for
        // "task done / waiting for your input" notifications.
        if event == "Notification" {
            if isPermissionNotification(message) {
                if agent == "claude" { claudeNeedsInputAt = now }
                else if agent == "codex" { codexNeedsInputAt = now }
            }
            return
        }
        if Self.attentionEvents.contains(event) {
            if agent == "claude" { claudeNeedsInputAt = now }
            else if agent == "codex" { codexNeedsInputAt = now }
            return
        }
        let state: String
        if Self.workingEvents.contains(event) { state = "working" }
        else if Self.idleEvents.contains(event) { state = "idle" }
        else { return }
        let ev = AgentEvent(state: state, at: now)
        // any concrete lifecycle event means the prompt (if any) was answered
        if agent == "claude" { claudeEvent = ev; claudeNeedsInputAt = nil }
        else if agent == "codex" { codexEvent = ev; codexNeedsInputAt = nil }
    }

    private func needsInput(_ at: TimeInterval?, now: TimeInterval) -> Bool {
        guard let at = at else { return false }
        return now - at < needsInputTTL
    }

    /// Event override, applied on top of the log-derived status. "offline"
    /// from logs is only upgraded by a fresh working event (a live hook means
    /// the CLI is definitely running).
    private func overrideStatus(_ logStatus: String, with event: AgentEvent?, now: TimeInterval) -> String {
        guard let ev = event else { return logStatus }
        let age = now - ev.at
        if ev.state == "working", age < workingEventTTL { return "working" }
        if ev.state == "idle", age < idleEventTTL, logStatus == "working" { return "idle" }
        return logStatus
    }

    private func overrideCodexStatus(_ lifecycleStatus: String,
                                     with event: AgentEvent?, now: TimeInterval) -> String {
        // Codex hooks do not include a session ID. A Stop from one task must not
        // override the lifecycle scan while another task is still working.
        if event?.state == "idle", lifecycleStatus == "working" {
            return lifecycleStatus
        }
        return overrideStatus(lifecycleStatus, with: event, now: now)
    }

    private let workingThreshold: TimeInterval = 20        // log touched within this -> "working"
    private let idleThreshold: TimeInterval = 30 * 60      // within this -> "idle", else "offline"
    private let cacheTTL: TimeInterval = 5
    private let codexLifecycleCacheTTL: TimeInterval = 0.25

    private let lock = NSLock()
    private let refreshQueue = DispatchQueue(label: "aiclock.status.refresh", qos: .utility)
    private let lifecycleRefreshQueue = DispatchQueue(label: "aiclock.status.codex-lifecycle", qos: .userInitiated)
    private var cached: Snapshot?
    private var cachedAt: TimeInterval = 0
    private var refreshInFlight = false
    private var liveCodexStatus: String?
    private var codexLifecycleCheckedAt: TimeInterval = 0
    private var codexLifecycleRefreshInFlight = false

    private let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    init(baseStatusLoader: BaseStatusLoader? = nil,
         codexLifecycleLoader: CodexLifecycleLoader? = nil,
         codexDirectory: String = ("~/.codex/sessions" as NSString).expandingTildeInPath,
         codexProcessStart: @escaping () -> TimeInterval? = StatusService.runningCodexStart) {
        self.codexDir = codexDirectory
        self.codexProcessStart = codexProcessStart
        self.baseStatusLoader = baseStatusLoader
        self.codexLifecycleLoader = codexLifecycleLoader
    }

    func snapshot() -> Snapshot {
        lock.lock()
        let now = Date().timeIntervalSince1970
        var snap = cached ?? Snapshot(claude: ClaudeStatus(), codex: CodexStatus(), ts: Int(now))
        var shouldRefresh = false
        var shouldRefreshCodexLifecycle = false
        if now - cachedAt >= cacheTTL, !refreshInFlight {
            refreshInFlight = true
            shouldRefresh = true
        }
        if now - codexLifecycleCheckedAt >= codexLifecycleCacheTTL,
           !codexLifecycleRefreshInFlight {
            codexLifecycleRefreshInFlight = true
            shouldRefreshCodexLifecycle = true
        }
        snap.ts = Int(now)

        // overlays are cheap and applied on every call, so hook events and
        // fresh quota show through instantly even while the log scan is cached
        if let u = usage {
            let claudeUsage = u.claude
            snap.claude.fiveHourPct = claudeUsage.primaryPct
            snap.claude.fiveHourResetMin = claudeUsage.primaryResetMin
            snap.claude.sevenDayPct = claudeUsage.weeklyPct
            snap.claude.sevenDayResetMin = claudeUsage.weeklyResetMin
            let codexUsage = u.codex
            if let pct = codexUsage.primaryPct {
                snap.codex.primaryPct = pct
                snap.codex.primaryResetMin = codexUsage.primaryResetMin
            }
            if let pct = codexUsage.weeklyPct {
                snap.codex.weeklyPct = pct
                snap.codex.weeklyResetMin = codexUsage.weeklyResetMin
            }
        }
        if let liveCodexStatus {
            snap.codex.status = liveCodexStatus
        }
        snap.claude.status = overrideStatus(snap.claude.status, with: claudeEvent, now: now)
        snap.codex.status = overrideCodexStatus(snap.codex.status, with: codexEvent, now: now)
        snap.claude.needsInput = needsInput(claudeNeedsInputAt, now: now)
        snap.codex.needsInput = needsInput(codexNeedsInputAt, now: now)
        lock.unlock()

        if shouldRefresh {
            refreshQueue.async { [weak self] in self?.refreshBaseStatus() }
        }
        if shouldRefreshCodexLifecycle {
            lifecycleRefreshQueue.async { [weak self] in self?.refreshCodexLifecycleStatus() }
        }
        return snap
    }

    private func refreshBaseStatus() {
        let statuses = baseStatusLoader?() ?? (ClaudeStatus(), readCodex())
        let now = Date().timeIntervalSince1970
        lock.lock()
        cached = Snapshot(claude: statuses.0, codex: statuses.1, ts: Int(now))
        cachedAt = now
        refreshInFlight = false
        lock.unlock()
    }

    private func refreshCodexLifecycleStatus() {
        let status: String?
        if let loader = codexLifecycleLoader { status = loader() }
        else { status = readLatestCodexLifecycleStatus() }
        let now = Date().timeIntervalSince1970
        lock.lock()
        liveCodexStatus = status
        if status == "offline" {
            codexEvent = nil
            codexNeedsInputAt = nil
        }
        codexLifecycleCheckedAt = now
        codexLifecycleRefreshInFlight = false
        lock.unlock()
    }

    // MARK: - helpers

    private func statusFromDelta(_ delta: TimeInterval) -> String {
        if delta < workingThreshold { return "working" }
        if delta < idleThreshold { return "idle" }
        return "offline"
    }

    private func parseISO(_ s: String?) -> Double? {
        guard let s = s else { return nil }
        if let d = isoFrac.date(from: s) { return d.timeIntervalSince1970 }
        if let d = isoPlain.date(from: s) { return d.timeIntervalSince1970 }
        return nil
    }

    /// Lossy UTF-8 read (matches Python's errors="ignore") split into lines.
    private func readLines(_ url: URL) -> [Substring]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
    }

    // MARK: - Codex

    static func codexLifecycleStatus(lines: [Substring]) -> String? {
        var status: String?
        for line in lines {
            guard line.contains("\"task_") || line.contains("\"turn_aborted\"") else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let payload = obj["payload"] as? [String: Any],
                  let event = payload["type"] as? String else { continue }
            switch event {
            case "task_started":
                status = "working"
            case "task_complete", "turn_aborted":
                status = "idle"
            default:
                break
            }
        }
        return status
    }

    static func recentCodexSessionStatus(lines: [Substring]) -> String {
        // The start marker can fall outside the bounded tail during a long
        // tool call. A file that is still being written is active unless its
        // visible tail contains an explicit completion event.
        codexLifecycleStatus(lines: lines) ?? "working"
    }

    static func aggregateCodexLifecycleStatuses(_ statuses: [String?]) -> String? {
        if statuses.contains(where: { $0 == "working" }) { return "working" }
        return statuses.contains(where: { $0 == "idle" }) ? "idle" : nil
    }

    /// A process boundary excludes unfinished logs left by a previous Codex run.
    static func runningCodexStart() -> TimeInterval? {
        let capacity = Int(proc_listallpids(nil, 0)) + 64
        guard capacity > 64 else { return nil }
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return nil }
        var earliest: TimeInterval?
        for pid in pids.prefix(min(Int(count), capacity)) where pid > 0 {
            var name = [CChar](repeating: 0, count: 256)
            guard proc_name(pid, &name, UInt32(name.count)) > 0,
                  String(cString: name).lowercased() == "codex" else { continue }
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info))) > 0,
                  info.pbi_uid == getuid() else { continue }
            let start = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
            earliest = min(earliest ?? start, start)
        }
        return earliest
    }

    func readLatestCodexLifecycleStatus() -> String? {
        guard let processStart = codexProcessStart() else {
            lifecycleFiles.removeAll()
            return "offline"
        }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: codexDir)
        let cutoff = Date().addingTimeInterval(-45)
        var statuses: [String?] = []
        var seen = Set<URL>()
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        if let en = fm.enumerator(at: root, includingPropertiesForKeys: keys) {
            for case let url as URL in en where url.pathExtension == "jsonl" {
                guard let values = try? url.resourceValues(forKeys: Set(keys)),
                      values.isRegularFile == true,
                      let mtime = values.contentModificationDate,
                      mtime.timeIntervalSince1970 >= processStart else { continue }
                seen.insert(url)
                let previous = lifecycleFiles[url]
                if previous?.mtime != mtime || previous?.size != values.fileSize {
                    guard let lines = Self.tailLines(url, maxBytes: 256 * 1024) else { continue }
                    let size = values.fileSize ?? 0
                    // Preserve state only if every appended byte fits in the tail.
                    // A replacement or large append may hide a completion before it.
                    let canReuse = previous.map { size > $0.size && size - $0.size < 256 * 1024 } ?? false
                    let status = Self.codexLifecycleStatus(lines: lines)
                        ?? (canReuse ? previous?.status : readLines(url).flatMap { Self.codexLifecycleStatus(lines: $0) })
                    lifecycleFiles[url] = (mtime, values.fileSize ?? 0, status)
                }
                if let status = lifecycleFiles[url]?.status { statuses.append(status) }
                else if mtime >= cutoff { statuses.append("working") }
            }
        }
        lifecycleFiles = lifecycleFiles.filter { seen.contains($0.key) }
        // ponytail: logs have no owner PID. A missing end marker during this
        // process lifetime remains working; silence alone cannot prove completion.
        return Self.aggregateCodexLifecycleStatuses(statuses) ?? "idle"
    }

    private static func tailLines(_ url: URL, maxBytes: UInt64) -> [Substring]? {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let end = try handle.seekToEnd()
            let start = end > maxBytes ? end - maxBytes : 0
            try handle.seek(toOffset: start)
            let data = try handle.readToEnd() ?? Data()
            var lines = String(decoding: data, as: UTF8.self)
                .split(separator: "\n", omittingEmptySubsequences: true)
            // A bounded tail usually begins in the middle of a JSON record.
            // Dropping that fragment keeps JSON parsing deterministic.
            if start > 0, !lines.isEmpty {
                lines.removeFirst()
            }
            return lines
        } catch {
            return nil
        }
    }

    private struct DailyUsage {
        var previousTotal: Int?
        var tokens = 0
        var limits: [String: Any]?
        var limitsAt: TimeInterval = 0
    }

    private struct LogCursor {
        let inode: ino_t
        let modified: timespec
        let size: UInt64
        let offset: UInt64
        let anchor: Data
        let committed: DailyUsage
        let visible: DailyUsage
    }

    // Accessed only by the serial base refresh queue, never by the HTTP or lifecycle queues.
    private var cursors: [URL: LogCursor] = [:]
    private var cursorDay: TimeInterval?
    private static let tokenMarker = Data("\"token_count\"".utf8)

    private func consume(_ line: Data, since start: TimeInterval, into usage: inout DailyUsage) {
        guard line.range(of: Self.tokenMarker) != nil,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let payload = obj["payload"] as? [String: Any],
              payload["type"] as? String == "token_count" else { return }
        let timestamp = parseISO(obj["timestamp"] as? String)
        if let limits = payload["rate_limits"] as? [String: Any], (timestamp ?? 0) >= usage.limitsAt {
            usage.limits = limits
            usage.limitsAt = timestamp ?? 0
        }
        guard let info = payload["info"] as? [String: Any],
              let totals = info["total_token_usage"] as? [String: Any],
              let total = (totals["total_tokens"] as? NSNumber)?.intValue,
              let timestamp else { return }
        if timestamp >= start, total != usage.previousTotal {
            if let last = (info["last_token_usage"] as? [String: Any])?["total_tokens"] as? NSNumber {
                usage.tokens += max(0, last.intValue)
            } else if let previous = usage.previousTotal {
                usage.tokens += total >= previous ? total - previous : total
            }
        }
        usage.previousTotal = total
    }

    static func codexTokenDelta(lines: [Substring], since dayStart: TimeInterval) -> Int {
        let reader = StatusService()
        var usage = DailyUsage()
        for line in lines { reader.consume(Data(line.utf8), since: dayStart, into: &usage) }
        return usage.tokens
    }

    private func dailyUsage(_ url: URL, since start: TimeInterval) throws -> DailyUsage {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var meta = stat()
        guard fstat(file.fileDescriptor, &meta) == 0, meta.st_size >= 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        let size = UInt64(meta.st_size)
        var offset: UInt64 = 0
        var usage = DailyUsage()
        if let old = cursors[url], old.inode == meta.st_ino {
            if size == old.size, old.modified.tv_sec == meta.st_mtimespec.tv_sec,
               old.modified.tv_nsec == meta.st_mtimespec.tv_nsec { return old.visible }
            // A truncate followed by rapid regrowth can look like an append.
            if size > old.size, old.offset > 0 {
                try file.seek(toOffset: old.offset - UInt64(old.anchor.count))
                if try file.read(upToCount: old.anchor.count) == old.anchor {
                    offset = old.offset
                    usage = old.committed
                }
            }
        }
        try file.seek(toOffset: offset)
        var position = offset
        var pending = Data()
        while position < size {
            try autoreleasepool {
                guard let block = try file.read(upToCount: Int(min(256 * 1024, size - position))),
                      !block.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                position += UInt64(block.count)
                var from = block.startIndex
                for index in block.indices where block[index] == 10 {
                    pending.append(block[from..<index])
                    consume(pending, since: start, into: &usage)
                    pending = Data()
                    from = index + 1
                }
                pending.append(block[from...])
            }
        }
        // Preview a valid last line without a newline, but replay it once it is complete.
        let boundary = size - UInt64(pending.count)
        var visible = usage
        if !pending.isEmpty { consume(pending, since: start, into: &visible) }
        let length = Int(min(boundary, 256))
        try file.seek(toOffset: boundary - UInt64(length))
        let anchor = try file.read(upToCount: length) ?? Data()
        guard anchor.count == length else { throw CocoaError(.fileReadCorruptFile) }
        cursors[url] = LogCursor(inode: meta.st_ino, modified: meta.st_mtimespec,
                                 size: size, offset: boundary, anchor: anchor,
                                 committed: usage, visible: visible)
        return visible
    }

    func readCodex(todayStart: TimeInterval = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970) -> CodexStatus {
        let now = Date().timeIntervalSince1970
        if cursorDay != todayStart {
            cursors.removeAll()
            cursorDay = todayStart
        }
        var lastMtime: TimeInterval = 0
        var activeFiles: [URL] = []
        let fm = FileManager.default
        let root = URL(fileURLWithPath: codexDir)

        // Session files keep their original date directory when a task runs
        // across midnight, so select today's activity by mtime, not path.
        if let en = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for case let url as URL in en where url.pathExtension == "jsonl" {
                if let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate?.timeIntervalSince1970 {
                    if mtime > lastMtime { lastMtime = mtime }
                    if mtime >= todayStart { activeFiles.append(url) }
                }
            }
        }

        var tokensToday = 0
        var latestRateLimits: [String: Any]? = nil
        var latestRateLimitsTs: Double = 0
        let active = Set(activeFiles)
        cursors = cursors.filter { active.contains($0.key) }
        for url in activeFiles {
            guard let usage = (try? dailyUsage(url, since: todayStart)) ?? cursors[url]?.visible else { continue }
            tokensToday += usage.tokens
            if let limits = usage.limits, usage.limitsAt >= latestRateLimitsTs {
                latestRateLimits = limits
                latestRateLimitsTs = usage.limitsAt
            }
        }

        var s = CodexStatus()
        s.tokensToday = tokensToday
        // Live lifecycle aggregation is applied once in snapshot(), independently of token scans.
        s.status = statusFromDelta(lastMtime > 0 ? now - lastMtime : 1e9)
        if let rl = latestRateLimits {
            // Local logs may supplement the weekly quota. A 5h quota is shown
            // only when the official usage endpoint explicitly reports it.
            for key in ["primary", "secondary"] {
                guard let w = rl[key] as? [String: Any] else { continue }
                let pct = (w["used_percent"] as? NSNumber)?.doubleValue
                let winMin = (w["window_minutes"] as? NSNumber)?.intValue
                var resetMin: Int?
                if let reset = (w["resets_at"] as? NSNumber)?.doubleValue {
                    resetMin = max(0, Int((reset - now) / 60))
                }
                let window = UsageFetcher.quotaWindow(seconds: winMin.map { Double($0 * 60) })
                if window == "weekly" {
                    if s.weeklyPct == nil {
                        s.weeklyPct = pct
                        s.weeklyWindowMin = winMin
                        s.weeklyResetMin = resetMin
                    }
                }
            }
        }
        return s
    }
}

extension Snapshot {
    /// Serializes to the exact JSON shape the firmware's parseStatusJson expects.
    func jsonData() -> Data {
        func num(_ v: Int?) -> Any { v.map { $0 as Any } ?? NSNull() }
        func num(_ v: Double?) -> Any { v.map { $0 as Any } ?? NSNull() }
        let dict: [String: Any] = [
            "ts": ts,
            "codex": [
                "status": codex.status,
                "tokens_today": codex.tokensToday,
                "primary_pct": num(codex.primaryPct),
                "primary_window_min": num(codex.primaryWindowMin),
                "primary_reset_min": num(codex.primaryResetMin),
                "weekly_pct": num(codex.weeklyPct),
                "weekly_window_min": num(codex.weeklyWindowMin),
                "weekly_reset_min": num(codex.weeklyResetMin),
                "needs_input": codex.needsInput,
            ],
        ]
        return (try? JSONSerialization.data(withJSONObject: dict)) ?? Data("{}".utf8)
    }
}
