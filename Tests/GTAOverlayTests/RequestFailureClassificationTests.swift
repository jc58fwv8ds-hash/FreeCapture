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

    /// A merged whole chunk that reduces to nothing (here, "Local: " --
    /// colon *and* trailing space, so leadingSpeakerLabel's ": " match
    /// fires and strips it to an empty body line -- unlike bare "Local:"
    /// with no space after the colon, which leadingSpeakerLabel rejects
    /// outright per testLabelOnlyNoContentIsNotStripped and never reaches
    /// this guard at all) must still log a reason -- not disappear into
    /// the generic emptyTranslation throw with no diagnostic at all, the
    /// one gap in translate() that previously had no onDiagnostic call
    /// before ever reaching the network.
    func testEmptyInputAfterLabelStripLogsDiagnostic() async {
        let translator = PlamoTranslator(modelURL: URL(fileURLWithPath: "/nonexistent"))
        var logged: [(String, [String: Any])] = []
        translator.onDiagnostic = { name, fields in logged.append((name, fields)) }
        do {
            _ = try await translator.translate("Local: ", whole: true)
            XCTFail("expected emptyTranslation to be thrown")
        } catch TranslationError.emptyTranslation {
            // expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertTrue(logged.contains { $0.0 == "translation_empty_input" })
        XCTAssertEqual(logged.first { $0.0 == "translation_empty_input" }?.1["whole"] as? Bool, true)
        // By the time this fires, stripUnnamedSpeakerLabels has already
        // recursed with the label stripped off, so chars reflects the
        // leftover body text ("") -- not the original "Local: " (7 chars).
        XCTAssertEqual(logged.first { $0.0 == "translation_empty_input" }?.1["chars"] as? Int, 0)
    }

    /// A requestTranslation throw (transport/server) during a whole-chunk
    /// call must carry `whole: true` in translation_request_failed, the same
    /// as translation_empty_input already does -- otherwise a live session
    /// can't tell a whole-chunk transport failure apart from an ordinary
    /// per-line one from the log alone, only from the (unreachable) server.
    func testRequestFailedDuringWholeChunkLogsWholeFlag() async {
        let translator = PlamoTranslator(modelURL: URL(fileURLWithPath: "/nonexistent"))
        var logged: [(String, [String: Any])] = []
        translator.onDiagnostic = { name, fields in logged.append((name, fields)) }
        do {
            _ = try await translator.translate("Some book chunk text.", whole: true)
            XCTFail("expected a requestTranslation throw against a nonexistent server")
        } catch {
            // expected: no server listening at /nonexistent
        }
        let failed = logged.first { $0.0 == "translation_request_failed" }
        XCTAssertNotNil(failed)
        XCTAssertEqual(failed?.1["whole"] as? Bool, true)
    }

    /// requestTranslation only opens its internal Gemma attempt when
    /// `prompt.engine == .gemma` (PlamoTranslator.swift:940) -- an explicit
    /// Plamo-only ReadingPrompt never reaches that branch, so it can never
    /// hit the asymmetric Gemma-then-Plamo fall-through documented at
    /// PlamoTranslator.swift:365-380 (addendum 54: "try the fast path,
    /// fall back once", unconditional once inside the Gemma branch). That
    /// asymmetry is a different, older mechanism than the explicit-engine
    /// guards main.swift's own rescues enforce one layer up (reading_gemma_
    /// rescue's `ReadingPrompt.current().engine != .plamo`,
    /// shouldRescueWholeChunkToPlamo's `currentEngine != .gemma`, both
    /// added/confirmed by 9450c89) -- this locks the Plamo side of it: no
    /// "gemma_fallback" diagnostic is ever logged under an explicit Plamo
    /// setting, by construction, not by a runtime check.
    func testExplicitPlamoEngineNeverTriggersInternalGemmaFallback() async {
        let translator = PlamoTranslator(modelURL: URL(fileURLWithPath: "/nonexistent"))
        var logged: [(String, [String: Any])] = []
        translator.onDiagnostic = { name, fields in logged.append((name, fields)) }
        let prompt = ReadingPrompt(atmosphere: ReadingPrompt.defaultAtmosphere, tone: .original, engine: .plamo)
        do {
            _ = try await PlamoTranslator.$readingPrompt.withValue(prompt) {
                try await translator.translate("Some reading-mode text.", whole: true)
            }
            XCTFail("expected a requestTranslation throw against a nonexistent server")
        } catch {
            // expected: no server listening at /nonexistent
        }
        XCTAssertFalse(logged.contains { $0.0 == "gemma_fallback" },
                       "an explicit Plamo-only engine setting must never reach requestTranslation's gemma branch")
    }
}
