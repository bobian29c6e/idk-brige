import XCTest
@testable import AIClockBridge

final class StatusServiceTests: XCTestCase {
    func testExitedCodexClearsOldWorkingAndAttentionHooks() {
        let service = StatusService(baseStatusLoader: { (ClaudeStatus(), CodexStatus(status: "idle")) },
                                    codexProcessStart: { nil })
        service.recordEvent(agent: "codex", event: "PreToolUse")
        service.recordEvent(agent: "codex", event: "PermissionRequest")
        let deadline = Date().addingTimeInterval(1)
        var snapshot = service.snapshot()
        while snapshot.codex.status != "offline", Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
            snapshot = service.snapshot()
        }
        XCTAssertEqual(snapshot.codex.status, "offline")
        XCTAssertFalse(snapshot.codex.needsInput)
    }

    func testQuietWorkingSessionSurvivesOtherSessionCompletionAndProcessExitClearsIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date().timeIntervalSince1970
        var processStart: TimeInterval? = now - 3600
        let service = StatusService(codexDirectory: root.path, codexProcessStart: { processStart })
        let a = root.appendingPathComponent("a.jsonl")
        let b = root.appendingPathComponent("b.jsonl")
        func write(_ url: URL, _ event: String, age: TimeInterval) throws {
            try Data("{\"payload\":{\"type\":\"\(event)\"}}\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: now - age)], ofItemAtPath: url.path)
        }
        try write(a, "task_started", age: 120)
        try write(b, "task_complete", age: 0)
        XCTAssertEqual(service.readLatestCodexLifecycleStatus(), "working")
        // Repeated polls must retain the quiet task without rereading unchanged files.
        XCTAssertEqual(service.readLatestCodexLifecycleStatus(), "working")
        try write(a, "turn_aborted", age: 0)
        XCTAssertEqual(service.readLatestCodexLifecycleStatus(), "idle")
        try write(a, "task_started", age: 120)
        processStart = now - 30 // New Codex run must not inherit an unfinished old task.
        XCTAssertEqual(service.readLatestCodexLifecycleStatus(), "idle")
        processStart = nil
        XCTAssertEqual(service.readLatestCodexLifecycleStatus(), "offline")
    }

    func testCompletionOutsideBoundedTailIsFoundAfterLargeAppend() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let processStart = Date().addingTimeInterval(-3600).timeIntervalSince1970
        let service = StatusService(codexDirectory: root.path, codexProcessStart: { processStart })
        let file = root.appendingPathComponent("long.jsonl")
        let start = "{\"payload\":{\"type\":\"task_started\"}}\n"
        try Data(start.utf8).write(to: file)
        XCTAssertEqual(service.readLatestCodexLifecycleStatus(), "working")
        let completed = "{\"payload\":{\"type\":\"task_complete\"}}\n"
        let output = String(repeating: "{\"type\":\"tool_output\"}\n", count: 20_000)
        try Data((start + completed + output).utf8).write(to: file)
        XCTAssertEqual(service.readLatestCodexLifecycleStatus(), "idle")
    }

    func testStatusPayloadContainsOnlyCodexAndTimestamp() throws {
        let snapshot = Snapshot(claude: ClaudeStatus(), codex: CodexStatus(), ts: 1)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot.jsonData()) as? [String: Any])
        XCTAssertEqual(Set(object.keys), Set(["codex", "ts"]))
    }

    func testCodexLifecycleProbeUpdatesWorkingToIdleWithinOneSecond() {
        let stateLock = NSLock()
        var lifecycle = "working"
        let service = StatusService(
            baseStatusLoader: {
                (ClaudeStatus(status: "idle"), CodexStatus(status: "working"))
            },
            codexLifecycleLoader: {
                stateLock.lock()
                defer { stateLock.unlock() }
                return lifecycle
            })

        let workingDeadline = Date().addingTimeInterval(1)
        while service.snapshot().codex.status != "working", Date() < workingDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(service.snapshot().codex.status, "working")

        stateLock.lock()
        lifecycle = "idle"
        stateLock.unlock()
        let started = Date()
        let idleDeadline = started.addingTimeInterval(1)
        while service.snapshot().codex.status != "idle", Date() < idleDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }

        XCTAssertEqual(service.snapshot().codex.status, "idle")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testCodexLifecycleCompletionBeatsTrailingLogWrites() {
        func line(_ type: String) -> Substring {
            Substring("""
            {"timestamp":"2026-08-20T08:43:28.000Z","type":"event_msg","payload":{"type":"\(type)"}}
            """)
        }
        let tokenLine = Substring("""
        {"timestamp":"2026-08-20T08:43:29.000Z","type":"event_msg","payload":{"type":"token_count"}}
        """)

        XCTAssertEqual(StatusService.codexLifecycleStatus(lines: [
            line("task_started"), line("task_complete"), tokenLine,
        ]), "idle")
        XCTAssertEqual(StatusService.codexLifecycleStatus(lines: [
            line("task_started"), line("task_complete"), line("task_started"),
        ]), "working")
    }

    func testRecentlyModifiedSessionWithoutLifecycleMarkerIsStillWorking() {
        let outputOnly = Substring("""
        {"timestamp":"2026-09-02T12:55:02.781Z","type":"event_msg","payload":{"type":"agent_reasoning"}}
        """)
        let completed = Substring("""
        {"timestamp":"2026-09-02T12:55:03.000Z","type":"event_msg","payload":{"type":"task_complete"}}
        """)

        XCTAssertEqual(StatusService.recentCodexSessionStatus(lines: [outputOnly]), "working")
        XCTAssertEqual(StatusService.recentCodexSessionStatus(lines: [outputOnly, completed]), "idle")
    }

    func testAnyWorkingCodexSessionKeepsAggregateStatusWorking() {
        XCTAssertEqual(StatusService.aggregateCodexLifecycleStatuses(["idle", "working"]), "working")
        XCTAssertEqual(StatusService.aggregateCodexLifecycleStatuses(["idle", nil]), "idle")
    }

    func testCodexStopHookDoesNotOverrideAnotherWorkingSession() {
        let service = StatusService(
            baseStatusLoader: {
                (ClaudeStatus(status: "idle"), CodexStatus(status: "working"))
            },
            codexLifecycleLoader: { "working" })

        let deadline = Date().addingTimeInterval(1)
        while service.snapshot().codex.status != "working", Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        service.recordEvent(agent: "codex", event: "Stop")

        XCTAssertEqual(service.snapshot().codex.status, "working")
    }

    func testCodexDailyTokensUsesTimestampDeltaAcrossMidnight() {
        func tokenLine(_ timestamp: String, _ total: Int) -> Substring {
            Substring("""
            {"timestamp":"\(timestamp)","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":\(total)}}}}
            """)
        }
        let lines = [
            tokenLine("2026-08-19T15:59:00.000Z", 1_000),
            tokenLine("2026-08-19T16:01:00.000Z", 1_200),
            tokenLine("2026-08-20T07:00:00.000Z", 1_260),
        ]
        let start = ISO8601DateFormatter().date(from: "2026-08-19T16:00:00Z")!.timeIntervalSince1970

        XCTAssertEqual(StatusService.codexTokenDelta(lines: lines, since: start), 260)
    }

    func testCodexDailyTokensIgnoreInheritedTotalAndRepeatedSnapshots() {
        func tokenLine(_ timestamp: String, _ total: Int, _ last: Int) -> Substring {
            Substring("""
            {"timestamp":"\(timestamp)","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":\(total)},"last_token_usage":{"total_tokens":\(last)}}}}
            """)
        }
        let lines = [
            tokenLine("2026-10-08T15:59:00.000Z", 850_000_000, 100_000),
            tokenLine("2026-10-08T16:01:00.000Z", 850_200_000, 200_000),
            tokenLine("2026-10-08T16:01:01.000Z", 850_200_000, 200_000),
            tokenLine("2026-10-08T16:02:00.000Z", 850_450_000, 250_000),
        ]
        let start = ISO8601DateFormatter().date(from: "2026-10-08T16:00:00Z")!.timeIntervalSince1970

        XCTAssertEqual(StatusService.codexTokenDelta(lines: lines, since: start), 450_000)
        XCTAssertEqual(StatusService.codexTokenDelta(lines: Array(lines.dropFirst()), since: start), 450_000)
    }

    func testSnapshotJsonPublishesCodexQuotasWithoutClaude() throws {
        let snapshot = Snapshot(
            claude: ClaudeStatus(status: "working", tokensToday: 10, fiveHourPct: 91, fiveHourResetMin: 12,
                                 sevenDayPct: 42, sevenDayResetMin: 345, needsInput: false),
            codex: CodexStatus(status: "idle", tokensToday: 20, primaryPct: 88, primaryResetMin: 9,
                               weeklyPct: 33, weeklyResetMin: 456, needsInput: false),
            ts: 1)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot.jsonData()) as? [String: Any])
        let codex = try XCTUnwrap(obj["codex"] as? [String: Any])

        XCTAssertNil(obj["claude"])
        XCTAssertEqual(codex["primary_pct"] as? Double, 88)
        XCTAssertEqual(codex["weekly_pct"] as? Double, 33)
        XCTAssertEqual(codex["weekly_reset_min"] as? Int, 456)
    }

    func testSnapshotReturnsImmediatelyWhileSlowLogRefreshRuns() {
        let refreshStarted = expectation(description: "refresh started")
        let releaseRefresh = DispatchSemaphore(value: 0)
        let service = StatusService(baseStatusLoader: {
            refreshStarted.fulfill()
            _ = releaseRefresh.wait(timeout: .now() + 2)
            return (ClaudeStatus(status: "idle"), CodexStatus(status: "working"))
        }, codexLifecycleLoader: { nil })
        let started = Date()

        let initial = service.snapshot()

        XCTAssertLessThan(Date().timeIntervalSince(started), 0.1)
        XCTAssertEqual(initial.codex.status, "offline")
        wait(for: [refreshStarted], timeout: 1)
        releaseRefresh.signal()

        let deadline = Date().addingTimeInterval(1)
        var refreshed = service.snapshot()
        while refreshed.codex.status != "working", Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
            refreshed = service.snapshot()
        }
        XCTAssertEqual(refreshed.codex.status, "working")
    }
}
