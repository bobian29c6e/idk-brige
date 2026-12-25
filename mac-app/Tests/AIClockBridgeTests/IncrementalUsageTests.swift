import XCTest
@testable import AIClockBridge

final class IncrementalUsageTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var file: URL { root.appendingPathComponent("session.jsonl") }
    private lazy var service = StatusService(codexDirectory: root.path)
    private func scan(_ start: TimeInterval = 0) -> CodexStatus { service.readCodex(todayStart: start) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: file)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func event(_ total: Int, day: Int = 1, last: Int? = nil) -> String {
        let delta = last.map { #","last_token_usage":{"total_tokens":\#($0)}"# } ?? ""
        return #"{"timestamp":"2025-01-0\#(day)T00:00:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":\#(total)}\#(delta)},"rate_limits":{"secondary":{"used_percent":\#(day),"window_minutes":10080}}}}"#
    }

    private func append(_ text: String) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    func testPartialAndUnterminatedRecordsAcrossBlocks() throws {
        XCTAssertEqual(scan().tokensToday, 0)
        let first = event(10, last: 10)
        try append(String(first.prefix(20)))
        XCTAssertEqual(scan().tokensToday, 0)
        try append(String(first.dropFirst(20)))
        XCTAssertEqual(scan().tokensToday, 10)
        try append("\r\n" + String(repeating: " ", count: 270000) + event(17) + "\ninvalid\n")
        XCTAssertEqual(scan().tokensToday, 17)
        try append(event(17, last: 7) + "\n")
        XCTAssertEqual(scan().tokensToday, 17)
        XCTAssertEqual(scan().tokensToday, 17)
    }

    func testMidnightAndMultipleSessions() throws {
        try append(event(30, last: 30) + "\n")
        XCTAssertEqual(scan().tokensToday, 30)
        try append(event(40, day: 2) + "\n")
        let other = root.appendingPathComponent("second.jsonl")
        try Data(event(8, day: 3, last: 8).utf8).write(to: other)
        XCTAssertEqual(scan().tokensToday, 48)
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2025-01-02T00:00:00Z")).timeIntervalSince1970
        XCTAssertEqual(scan(start).tokensToday, 18)
        XCTAssertEqual(scan(start).weeklyPct, 3)
        try FileManager.default.removeItem(at: other)
        XCTAssertEqual(scan(start).tokensToday, 10)
        XCTAssertEqual(scan(start).weeklyPct, 2)
    }

    func testTruncateRegrowAndReplace() throws {
        try append(event(12, last: 12) + "\n")
        XCTAssertEqual(scan().tokensToday, 12)
        try Data((event(15, last: 15) + "\n" + event(22) + "\n").utf8).write(to: file)
        XCTAssertEqual(scan().tokensToday, 22)
        try Data((event(33, last: 33) + "\n").utf8).write(to: file)
        XCTAssertEqual(scan().tokensToday, 33)
        try Data((event(55, last: 55) + "\n").utf8).write(to: file, options: .atomic)
        XCTAssertEqual(scan().tokensToday, 55)
    }
}
