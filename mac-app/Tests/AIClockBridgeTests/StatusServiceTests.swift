import XCTest
@testable import AIClockBridge

final class StatusServiceTests: XCTestCase {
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
        })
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
