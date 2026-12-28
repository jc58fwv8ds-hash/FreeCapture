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
}
