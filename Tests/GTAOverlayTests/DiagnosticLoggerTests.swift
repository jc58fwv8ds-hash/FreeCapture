import XCTest
@testable import GTAOverlay

/// confirm_latency_ms (main.swift:1772, 2061) is written with the same
/// `job.confirmLatencyMs as Any` idiom already used for cpu_utilization
/// (main.swift:1643): a Double? boxed into a [String: Any] fields dict.
/// These tests pin that JSONSerialization.data(withJSONObject:) call to
/// actually succeed for both the populated and the nil case, rather than
/// trusting the pattern by analogy.
final class DiagnosticLoggerTests: XCTestCase {
    private func readLastRecord(_ logger: DiagnosticLogger) throws -> [String: Any] {
        logger.close()
        let data = try Data(contentsOf: logger.url)
        let lines = String(data: data, encoding: .utf8)!
            .split(separator: "\n")
        let last = try XCTUnwrap(lines.last)
        let object = try JSONSerialization.jsonObject(with: Data(last.utf8))
        return try XCTUnwrap(object as? [String: Any])
    }

    func testOptionalDoubleFieldWithValueSerializes() throws {
        let logger = try DiagnosticLogger()
        let confirmLatencyMs: Double? = 42.5
        logger.record("detected", fields: ["confirm_latency_ms": confirmLatencyMs as Any])
        let record = try readLastRecord(logger)
        XCTAssertEqual(record["confirm_latency_ms"] as? Double, 42.5)
    }

    func testOptionalDoubleFieldWithNilSerializesAsNullNotMissing() throws {
        let logger = try DiagnosticLogger()
        let confirmLatencyMs: Double? = nil
        logger.record("detected", fields: ["confirm_latency_ms": confirmLatencyMs as Any])
        let record = try readLastRecord(logger)
        XCTAssertNotNil(record.index(forKey: "confirm_latency_ms"),
                        "nil Double? must still serialize the key, as JSON null")
        XCTAssertTrue(record["confirm_latency_ms"] is NSNull)
    }

    // MARK: - sweepOldSessions / summary-before-removal boundary tests

    private func makeTempDiagnosticsDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiagnosticLoggerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Writes a session file with `frameCount` ocr_frame lines (ocr_ms
    /// 50...50+frameCount-1) plus one "detected" line per frame
    /// (confirm_latency_ms 10...10+frameCount-1), backdated by `age`
    /// seconds so sweepOldSessions's 7-day cutoff and newest-20 sort
    /// are both exercisable from a test.
    @discardableResult
    private func writeSession(in dir: URL, name: String, frameCount: Int, ageSeconds: TimeInterval) throws -> URL {
        let url = dir.appendingPathComponent("session-\(name).jsonl")
        var lines: [String] = []
        for i in 0..<frameCount {
            lines.append("{\"phase\":\"ocr_frame\",\"ocr_ms\":\(50 + i)}")
            lines.append("{\"phase\":\"detected\",\"confirm_latency_ms\":\(10 + i)}")
        }
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        let backdated = Date().addingTimeInterval(-ageSeconds)
        try FileManager.default.setAttributes([.modificationDate: backdated], ofItemAtPath: url.path)
        return url
    }

    private func readSummaryLines(in dir: URL) -> [[String: Any]] {
        let url = dir.appendingPathComponent(DiagnosticLogger.summaryFileName)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }

    func testStubSessionEvictedByCapLeavesNoSummary() throws {
        let dir = try makeTempDiagnosticsDir()
        for i in 0..<21 {
            try writeSession(in: dir, name: "stub\(i)", frameCount: 1, ageSeconds: Double(i))
        }
        DiagnosticLogger.sweepOldSessions(in: dir)
        XCTAssertTrue(readSummaryLines(in: dir).isEmpty,
                      "a 1-frame stub below minFramesForSummary must not produce a summary")
        let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix("session-") }
        XCTAssertEqual(remaining.count, 20, "cap still keeps exactly the newest 20 sessions")
    }

    func testRealSessionEvictedByCapLeavesSummaryBeforeDeletion() throws {
        let dir = try makeTempDiagnosticsDir()
        // Oldest-by-mtime real session, pushed out once 20 newer ones exist.
        let doomed = try writeSession(in: dir, name: "real-doomed",
                                       frameCount: DiagnosticLogger.minFramesForSummary,
                                       ageSeconds: 10000)
        for i in 0..<20 {
            try writeSession(in: dir, name: "newer\(i)", frameCount: 1, ageSeconds: Double(i))
        }
        DiagnosticLogger.sweepOldSessions(in: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: doomed.path),
                       "the pushed-out session file itself is still removed")
        let summaries = readSummaryLines(in: dir)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries.first?["ocr_frame_count"] as? Int, DiagnosticLogger.minFramesForSummary)
        let ocrMs = try XCTUnwrap(summaries.first?["ocr_ms"] as? [String: Any])
        XCTAssertEqual(ocrMs["max"] as? Double, Double(49 + DiagnosticLogger.minFramesForSummary))
    }

    func testFrameCountExactlyAtThresholdIsSummarizedOneBelowIsNot() throws {
        let dir = try makeTempDiagnosticsDir()
        try writeSession(in: dir, name: "at-threshold", frameCount: DiagnosticLogger.minFramesForSummary, ageSeconds: 10 * 24 * 3600)
        try writeSession(in: dir, name: "below-threshold", frameCount: DiagnosticLogger.minFramesForSummary - 1, ageSeconds: 10 * 24 * 3600)
        // Both are past the 7-day cutoff, independent of the count-20 cap.
        DiagnosticLogger.sweepOldSessions(in: dir)
        let summaries = readSummaryLines(in: dir)
        XCTAssertEqual(summaries.count, 1, "only the session at/above minFramesForSummary is summarized")
        XCTAssertEqual(summaries.first?["session"] as? String, "session-at-threshold")
    }

    func testSevenDayCutoffEvictsAndSummarizesIndependentlyOfCountCap() throws {
        let dir = try makeTempDiagnosticsDir()
        // Only one session, well under the count-20 cap, but past the 7-day cutoff.
        try writeSession(in: dir, name: "old-real", frameCount: DiagnosticLogger.minFramesForSummary, ageSeconds: 8 * 24 * 3600)
        DiagnosticLogger.sweepOldSessions(in: dir)
        XCTAssertEqual(readSummaryLines(in: dir).count, 1)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix("session-") && $0 != DiagnosticLogger.summaryFileName }
        XCTAssertTrue(remaining.isEmpty)
    }

    func testSummaryFileIsBoundedByRingBufferCap() throws {
        let dir = try makeTempDiagnosticsDir()
        // Seed the summary file already past its cap directly, then force
        // one more real eviction and confirm the file is trimmed, not left
        // to grow past summaryLimit.
        var seeded: [String] = []
        for i in 0..<(DiagnosticLogger.summaryLimit + 5) {
            seeded.append("{\"session\":\"seed\(i)\",\"ocr_frame_count\":1}")
        }
        let summaryURL = dir.appendingPathComponent(DiagnosticLogger.summaryFileName)
        try (seeded.joined(separator: "\n") + "\n").write(to: summaryURL, atomically: true, encoding: .utf8)
        try writeSession(in: dir, name: "fresh-real", frameCount: DiagnosticLogger.minFramesForSummary, ageSeconds: 8 * 24 * 3600)
        DiagnosticLogger.sweepOldSessions(in: dir)
        let summaries = readSummaryLines(in: dir)
        XCTAssertEqual(summaries.count, DiagnosticLogger.summaryLimit,
                       "ring buffer must trim to summaryLimit, never grow past it")
        XCTAssertEqual(summaries.last?["session"] as? String, "session-fresh-real",
                       "the newest summary survives the trim; oldest seeded entries are dropped")
    }

    // MARK: - session-summaries.jsonl must never be swept as a session

    /// session-summaries.jsonl itself starts with "session-" and ends
    /// in .jsonl, so it matches the same name pattern sweepOldSessions
    /// uses to find dated session files. Without an explicit exclusion,
    /// an old-but-unwritten-to summary file is indistinguishable from a
    /// stale session and gets evicted by the 7-day cutoff -- wiping the
    /// whole rolling ring buffer it exists to protect.
    func testOldSummaryFileSurvivesSevenDayCutoff() throws {
        let dir = try makeTempDiagnosticsDir()
        let summaryURL = dir.appendingPathComponent(DiagnosticLogger.summaryFileName)
        try "{\"session\":\"session-ancient\",\"ocr_frame_count\":99}\n"
            .write(to: summaryURL, atomically: true, encoding: .utf8)
        let backdated = Date().addingTimeInterval(-8 * 24 * 3600)
        try FileManager.default.setAttributes([.modificationDate: backdated], ofItemAtPath: summaryURL.path)
        DiagnosticLogger.sweepOldSessions(in: dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: summaryURL.path),
                      "an untouched-for-8-days summary file must not be deleted by the cutoff")
        XCTAssertEqual(readSummaryLines(in: dir).count, 1,
                       "the pre-existing summary entry must still be readable, not wiped")
    }

    /// Same hazard via the count-20 cap instead of the 7-day cutoff: if
    /// the summary file is counted among the "dated" session entries,
    /// 20 genuinely newer session files can push it past index 20 and
    /// it gets evicted (and, since it has no "phase" key, summarized
    /// into nothing first) even though none of it is a session.
    func testSummaryFileSurvivesWhenOutrankedByTwentySessions() throws {
        let dir = try makeTempDiagnosticsDir()
        let summaryURL = dir.appendingPathComponent(DiagnosticLogger.summaryFileName)
        try "{\"session\":\"session-ancient\",\"ocr_frame_count\":99}\n"
            .write(to: summaryURL, atomically: true, encoding: .utf8)
        let backdated = Date().addingTimeInterval(-1 * 24 * 3600)
        try FileManager.default.setAttributes([.modificationDate: backdated], ofItemAtPath: summaryURL.path)
        for i in 0..<20 {
            try writeSession(in: dir, name: "newer\(i)", frameCount: 1, ageSeconds: Double(i))
        }
        DiagnosticLogger.sweepOldSessions(in: dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: summaryURL.path),
                      "the summary file must not be counted against the 20-session retention cap")
        XCTAssertEqual(readSummaryLines(in: dir).count, 1)
    }

    // MARK: - init's sweep runs off the main thread, after this session's own file exists

    /// The startup sweep (summarizeBeforeRemoval's full-file reads) used to
    /// run synchronously inside init(), before this session's own file
    /// existed, blocking applicationDidFinishLaunching's main thread
    /// (performance_optimization_pass addendum 85). init(directory:) now
    /// creates this session's own file first and returns; the sweep of
    /// OLD sessions runs on a background queue afterward. This pins the
    /// ordering: the new file is on disk immediately, before the
    /// sweepCompletion callback ever fires.
    func testInitCreatesOwnFileBeforeSweepCompletes() throws {
        let dir = try makeTempDiagnosticsDir()
        try writeSession(in: dir, name: "doomed", frameCount: DiagnosticLogger.minFramesForSummary,
                          ageSeconds: 8 * 24 * 3600)
        let sweepDone = expectation(description: "sweep completed")
        let logger = try DiagnosticLogger(directory: dir, sweepCompletion: { sweepDone.fulfill() })
        XCTAssertTrue(FileManager.default.fileExists(atPath: logger.url.path),
                      "this session's own file must exist as soon as init() returns, not after the sweep")
        wait(for: [sweepDone], timeout: 5)
        logger.close()
    }

    /// Once the background sweep completes, it has the same effect as the
    /// synchronous call tested above: the doomed old session is
    /// summarized and removed, and this session's own (brand new, always
    /// newest-by-mtime) file survives untouched.
    func testInitSweepEventuallyRemovesDoomedSessionAndKeepsOwnFile() throws {
        let dir = try makeTempDiagnosticsDir()
        let doomed = try writeSession(in: dir, name: "doomed", frameCount: DiagnosticLogger.minFramesForSummary,
                                       ageSeconds: 8 * 24 * 3600)
        let sweepDone = expectation(description: "sweep completed")
        let logger = try DiagnosticLogger(directory: dir, sweepCompletion: { sweepDone.fulfill() })
        wait(for: [sweepDone], timeout: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: doomed.path),
                       "the doomed session is still evicted once the background sweep runs")
        XCTAssertEqual(readSummaryLines(in: dir).count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: logger.url.path),
                      "the active session's own file, always newest by mtime, is never swept")
        logger.close()
    }

    func testPercentilesOfSingleSampleReturnThatSample() {
        let stats = DiagnosticLogger.percentiles([42.0])
        XCTAssertEqual(stats["p50"], 42.0)
        XCTAssertEqual(stats["p90"], 42.0)
        XCTAssertEqual(stats["max"], 42.0)
    }
}
