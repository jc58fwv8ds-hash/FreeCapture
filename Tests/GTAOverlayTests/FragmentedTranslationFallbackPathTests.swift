import XCTest
@testable import GTAOverlay

/// `FragmentedTranslationDetectionTests` only covers `looksFragmented` in
/// isolation. The actual firing path -- a multi-sentence line comes back as
/// a word-by-word slash dump, `translateLineWithFallback` notices via
/// `looksFragmented`, and re-sends it one sentence at a time through
/// `translateBySentences` so the rejoined result replaces the fragments --
/// was never exercised end to end. This stubs the llama-server HTTP calls
/// (health check, identity check, and chat completions) behind a
/// `URLProtocol` so `PlamoTranslator.translate` can run for real against
/// canned per-request responses, without a live model.
private final class StubPlamoServerProtocol: URLProtocol, @unchecked Sendable {
    /// Keyed by the exact `user`-role message content of the request.
    nonisolated(unsafe) static var responses: [String: String] = [:]
    /// Content seen in chat-completion requests that had no entry above,
    /// for tests to assert nothing unexpected was sent.
    nonisolated(unsafe) static var unmatched: [String] = []

    static let port = 18173

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.port == port
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private func respond(status: Int32, json: Any) {
        guard let url = request.url else { return }
        let response = HTTPURLResponse(url: url, statusCode: Int(status), httpVersion: "HTTP/1.1",
                                        headerFields: ["Content-Type": "application/json"])!
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func bodyData() -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    private func lastUserContent() -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: bodyData()) as? [String: Any],
              let messages = object["messages"] as? [[String: String]] else { return nil }
        return messages.last(where: { $0["role"] == "user" })?["content"]
    }

    override func startLoading() {
        guard let path = request.url?.path else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        if path.hasSuffix("/health") {
            respond(status: 200, json: [:])
            return
        }
        if path.hasSuffix("/v1/models") {
            respond(status: 200, json: ["data": [["id": "plamo-3-translate"]]])
            return
        }
        if path.hasSuffix("/v1/chat/completions") {
            let text = lastUserContent() ?? ""
            let answer = Self.responses[text]
            if answer == nil { Self.unmatched.append(text) }
            respond(status: 200, json: ["choices": [["message": ["content": answer ?? ""]]]])
            return
        }
        client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
    }

    override func stopLoading() {}
}

final class FragmentedTranslationFallbackPathTests: XCTestCase {
    override func setUp() {
        super.setUp()
        URLProtocol.registerClass(StubPlamoServerProtocol.self)
        StubPlamoServerProtocol.responses = [:]
        StubPlamoServerProtocol.unmatched = []
    }

    override func tearDown() {
        URLProtocol.unregisterClass(StubPlamoServerProtocol.self)
        super.tearDown()
    }

    /// Session F05742D0's incident, end to end: a two-line block whose
    /// *whole-block* translation fails to cover both lines (forcing the
    /// per-line loop), where the first line alone comes back as the
    /// "ミス／だった／お前" word dump. The fallback must notice, re-translate
    /// it sentence by sentence, and rejoin the repaired result -- never
    /// show the fragments.
    func testFragmentedLineIsRepairedBySentenceFallback() async throws {
        let model = URL(fileURLWithPath: "/nonexistent/plamo.gguf")
        let translator = PlamoTranslator(modelURL: model, port: StubPlamoServerProtocol.port)

        let line1 = "Missed call. Was asleep. You good?"
        let line2 = "Yeah I'm good."
        let wholeBlock = "\(line1)\n\(line2)"

        StubPlamoServerProtocol.responses = [
            // Whole-block attempt: only one output line for two input
            // lines, so `coversAllLines` rejects it and the per-line loop
            // in `translate` takes over.
            wholeBlock: "だめだ。",
            // Per-line loop, line 1 alone: the word-by-word gloss that
            // `looksFragmented` must catch.
            line1: "ミス／だった／お前",
            // Per-line loop, line 2 alone: translates cleanly, no repair
            // needed.
            line2: "うん、大丈夫。",
            // Sentence-level repair of line 1.
            "Missed call.": "不在着信。",
            "Was asleep.": "寝てた。",
            "You good?": "大丈夫か？"
        ]

        var diagnostics: [(String, [String: Any])] = []
        translator.onDiagnostic = { name, payload in diagnostics.append((name, payload)) }
        var failedLines: [String] = []
        translator.onFailedLine = { failedLines.append($0) }
        var discardedLines: [String] = []
        translator.onDiscardedLine = { discardedLines.append($0) }

        let result = try await translator.translate(wholeBlock)

        XCTAssertEqual(result, "不在着信。寝てた。大丈夫か？\nうん、大丈夫。")
        XCTAssertFalse(result.contains("／"), "fragments leaked into the displayed translation: \(result)")
        XCTAssertTrue(failedLines.isEmpty, "line should have been repaired, not reported as failed: \(failedLines)")
        XCTAssertTrue(discardedLines.isEmpty)
        XCTAssertTrue(diagnostics.contains(where: { $0.0 == "translation_fragmented_repaired" }),
                      "expected a translation_fragmented_repaired diagnostic to fire; got \(diagnostics.map(\.0))")
        XCTAssertTrue(StubPlamoServerProtocol.unmatched.isEmpty,
                      "unexpected chat-completion requests: \(StubPlamoServerProtocol.unmatched)")
    }

    /// A line with more than one sentence that comes back as ordinary,
    /// properly-punctuated Japanese must NOT be routed through the
    /// sentence-by-sentence fallback at all -- `looksFragmented` is false,
    /// so the direct answer is used as is and no extra requests are sent.
    func testOrdinaryMultiSentenceLineSkipsFallback() async throws {
        let model = URL(fileURLWithPath: "/nonexistent/plamo.gguf")
        let translator = PlamoTranslator(modelURL: model, port: StubPlamoServerProtocol.port)

        let line = "Missed call. Was asleep. You good?"
        StubPlamoServerProtocol.responses = [
            line: "電話に出られなかった。寝てた。大丈夫か？"
        ]

        var diagnostics: [String] = []
        translator.onDiagnostic = { name, _ in diagnostics.append(name) }

        let result = try await translator.translate(line)

        XCTAssertEqual(result, "電話に出られなかった。寝てた。大丈夫か？")
        XCTAssertFalse(diagnostics.contains("translation_fragmented_repaired"))
        XCTAssertTrue(StubPlamoServerProtocol.unmatched.isEmpty,
                      "unexpected chat-completion requests: \(StubPlamoServerProtocol.unmatched)")
    }
}
