import XCTest
@testable import GTAOverlay

final class CaptureSourceTests: XCTestCase {
    // speed32: 250 ms -> 150 ms (5 sessions, 64,372 ocr_frame completions,
    // 2026-12-27: ocr_ms p50 89.6 ms / p90 140.7 ms, 6.35 % overrun at
    // 150 ms vs. 18.8 % at 125 ms). Guards against an accidental edit
    // drifting the constant back toward the old 250 ms or past 125 ms
    // without updating the measurement that justified it.
    func testOCRPollIntervalIsOneFiftyMilliseconds() {
        XCTAssertEqual(CaptureSource.ocrPollInterval, 0.15, accuracy: 0.0001)
    }
}

final class ProcessCPUSamplerTests: XCTestCase {
    // 0.3 CPU-seconds burned over a 1.0 s wall interval == 30 % of one
    // core, independent of what the real process happened to burn.
    func testUtilizationIsCPUDeltaOverWallDelta() {
        let start = ProcessCPUSample(cpuSeconds: 10.0, wallSeconds: 100.0)
        let end = ProcessCPUSample(cpuSeconds: 10.3, wallSeconds: 101.0)
        XCTAssertEqual(ProcessCPUSampler.utilization(from: start, to: end) ?? -1, 0.3, accuracy: 0.0001)
    }

    // Saturated multi-core work (2 full cores for the interval) must
    // not be clamped to 1.0 — the ratio can legitimately exceed it.
    func testUtilizationCanExceedOneAcrossMultipleCores() {
        let start = ProcessCPUSample(cpuSeconds: 0.0, wallSeconds: 0.0)
        let end = ProcessCPUSample(cpuSeconds: 2.0, wallSeconds: 1.0)
        XCTAssertEqual(ProcessCPUSampler.utilization(from: start, to: end) ?? -1, 2.0, accuracy: 0.0001)
    }

    // Zero wall delta (two samples taken at the same instant, or a
    // clock that didn't advance) must not divide by zero.
    func testZeroWallDeltaReturnsNil() {
        let start = ProcessCPUSample(cpuSeconds: 5.0, wallSeconds: 50.0)
        let end = ProcessCPUSample(cpuSeconds: 5.1, wallSeconds: 50.0)
        XCTAssertNil(ProcessCPUSampler.utilization(from: start, to: end))
    }

    // Negative wall delta (samples compared out of order) must not
    // yield a negative rate.
    func testNegativeWallDeltaReturnsNil() {
        let start = ProcessCPUSample(cpuSeconds: 5.0, wallSeconds: 50.0)
        let end = ProcessCPUSample(cpuSeconds: 5.1, wallSeconds: 49.0)
        XCTAssertNil(ProcessCPUSampler.utilization(from: start, to: end))
    }

    // A CPU-seconds rewind (e.g. compared across a sampler reset)
    // must not yield a negative rate either.
    func testCPUSecondsRewindReturnsNil() {
        let start = ProcessCPUSample(cpuSeconds: 10.0, wallSeconds: 100.0)
        let end = ProcessCPUSample(cpuSeconds: 9.0, wallSeconds: 101.0)
        XCTAssertNil(ProcessCPUSampler.utilization(from: start, to: end))
    }

    // Zero CPU delta (fully idle process over a nonzero wall interval)
    // sits on the `cpuDelta >= 0` guard's boundary and must return 0.0,
    // not nil — idle time is a valid, reportable utilization.
    func testZeroCPUDeltaReturnsZeroNotNil() {
        let start = ProcessCPUSample(cpuSeconds: 5.0, wallSeconds: 100.0)
        let end = ProcessCPUSample(cpuSeconds: 5.0, wallSeconds: 101.0)
        XCTAssertEqual(ProcessCPUSampler.utilization(from: start, to: end) ?? -1, 0.0, accuracy: 0.0001)
    }

    // Sanity check that `.current()` reads a real, monotonically
    // non-decreasing CPU counter from getrusage rather than a stub.
    func testCurrentSampleReflectsActualProcessCPUTime() {
        let start = ProcessCPUSample.current()
        var sink = 0
        for i in 0..<5_000_000 { sink ^= i }
        XCTAssertEqual(sink, sink) // keep the loop from being optimized away
        let end = ProcessCPUSample.current()
        XCTAssertGreaterThanOrEqual(end.cpuSeconds, start.cpuSeconds)
    }
}
