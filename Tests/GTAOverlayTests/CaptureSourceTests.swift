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
