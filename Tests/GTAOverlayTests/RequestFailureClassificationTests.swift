import XCTest
@testable import GTAOverlay

/// Coverage for PlamoTranslator.classifyRequestFailure, the bucketing used
/// by the translation_request_failed diagnostic to split a requestTranslation
/// throw (transport/server) from the deterministic whole-chunk rejection
/// (translation_whole_rejected) without ever logging dialogue text.
final class RequestFailureClassificationTests: XCTestCase {
    func testTimeoutIsClassifiedAsTimeout() {
        let error = URLError(.timedOut)
        XCTAssertEqual(PlamoTranslator.classifyRequestFailure(error), "timeout")
    }

    func testCannotConnectIsClassifiedAsUnreachable() {
        let error = URLError(.cannotConnectToHost)
        XCTAssertEqual(PlamoTranslator.classifyRequestFailure(error), "unreachable")
    }

    func testCancellationErrorIsClassifiedAsCancelled() {
        XCTAssertEqual(PlamoTranslator.classifyRequestFailure(CancellationError()), "cancelled")
    }

    func testBadResponseIsClassifiedByStatusCodeOnly() {
        let error = TranslationError.badResponse(503, "server said something with user text in it")
        XCTAssertEqual(PlamoTranslator.classifyRequestFailure(error), "http_503")
    }

    func testServerNotReadyIsClassified() {
        XCTAssertEqual(PlamoTranslator.classifyRequestFailure(TranslationError.serverNotReady), "server_not_ready")
    }

    func testForeignServerIsClassified() {
        XCTAssertEqual(PlamoTranslator.classifyRequestFailure(TranslationError.foreignServer), "foreign_server")
    }

    func testEmptyTranslationIsClassified() {
        XCTAssertEqual(PlamoTranslator.classifyRequestFailure(TranslationError.emptyTranslation), "empty")
    }
}
