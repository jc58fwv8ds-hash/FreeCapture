import XCTest
@testable import GTAOverlay

/// Boundary-condition coverage for the unnamed-speaker-label strip/restore
/// logic in PlamoTranslator (the fix behind the six live incidents in
/// UnnamedSpeakerLabelLiveTests). These exercise the pure helpers directly
/// so they run without a live Plamo server.
final class UnnamedSpeakerLabelUnitTests: XCTestCase {
    // MARK: - leadingSpeakerLabel

    func testColonSpaceVariantWithSpaceBeforeColonIsTrimmed() {
        let found = PlamoTranslator.leadingSpeakerLabel(of: "Local : Hi there")
        XCTAssertEqual(found?.label, "Local")
        XCTAssertEqual(found?.content, "Hi there")
    }

    func testLabelOnlyNoContentIsNotStripped() {
        // No ": " (colon immediately followed by newline/end, no space) --
        // the parser requires a space after the colon, so a label with no
        // body on the same line passes through untouched rather than being
        // mistaken for a zero-length line of dialogue.
        XCTAssertNil(PlamoTranslator.leadingSpeakerLabel(of: "Local:"))
    }

    func testSpeakerNameWithInternalWhitespace() {
        let found = PlamoTranslator.leadingSpeakerLabel(of: "Staff Member: Can I help you?")
        XCTAssertEqual(found?.label, "Staff Member")
        XCTAssertEqual(found?.content, "Can I help you?")
    }

    func testDashPrefixIsPreservedSeparately() {
        let found = PlamoTranslator.leadingSpeakerLabel(of: "- Local: Watch it!")
        XCTAssertEqual(found?.prefix, "- ")
        XCTAssertEqual(found?.label, "Local")
        XCTAssertEqual(found?.content, "Watch it!")
    }

    func testInSpanishIsExcluded() {
        XCTAssertNil(PlamoTranslator.leadingSpeakerLabel(of: "In Spanish: hola"))
    }

    func testOverlongLabelIsNotTreatedAsSpeaker() {
        let longLabel = String(repeating: "A", count: 25)
        XCTAssertNil(PlamoTranslator.leadingSpeakerLabel(of: "\(longLabel): hi"))
    }

    // MARK: - stripUnnamedSpeakerLabels

    func testKnownSpeakerIsNotStripped() {
        let (stripped, labels) = PlamoTranslator.stripUnnamedSpeakerLabels(from: "Jason: Let's go.")
        XCTAssertTrue(labels.isEmpty)
        XCTAssertEqual(stripped, "Jason: Let's go.")
    }

    func testMultipleUnnamedLabelsAcrossLinesAreAllStripped() {
        let (stripped, labels) = PlamoTranslator.stripUnnamedSpeakerLabels(
            from: "Local: Hey!\nSecurity Guard: Move along.")
        XCTAssertEqual(stripped, "Hey!\nMove along.")
        XCTAssertEqual(labels.count, 2)
        XCTAssertEqual(labels[0]?.label, "Local")
        XCTAssertEqual(labels[1]?.label, "Security Guard")
    }

    func testMixedKnownAndUnnamedLabelsOnlyStripsUnnamed() {
        let (stripped, labels) = PlamoTranslator.stripUnnamedSpeakerLabels(
            from: "Jason: Yo.\nLocal: Get lost!")
        XCTAssertEqual(stripped, "Jason: Yo.\nGet lost!")
        XCTAssertEqual(labels.count, 1)
        XCTAssertEqual(labels[1]?.label, "Local")
    }

    // MARK: - restoreUnnamedSpeakerLabels

    func testRestorePutsLabelBackOnMatchingLine() {
        let (_, labels) = PlamoTranslator.stripUnnamedSpeakerLabels(from: "Local: Hey!")
        let restored = PlamoTranslator.restoreUnnamedSpeakerLabels(
            translated: "やあ！", rawLineCount: 1, labels: labels)
        XCTAssertEqual(restored, "Local：やあ！")
    }

    func testRestorePreservesDashPrefix() {
        let (_, labels) = PlamoTranslator.stripUnnamedSpeakerLabels(from: "- Local: Watch it!")
        let restored = PlamoTranslator.restoreUnnamedSpeakerLabels(
            translated: "気をつけろ！", rawLineCount: 1, labels: labels)
        XCTAssertEqual(restored, "- Local：気をつけろ！")
    }

    func testRestoreWithLineCountMismatchGivesUpSafely() {
        // The model merged two lines into one: restoring by index would
        // put a label on the wrong line, so the helper must return the
        // translation as-is (labels dropped) instead of guessing or
        // crashing on an out-of-range index.
        let (_, labels) = PlamoTranslator.stripUnnamedSpeakerLabels(
            from: "Local: Hey!\nStranger: Move along.")
        let restored = PlamoTranslator.restoreUnnamedSpeakerLabels(
            translated: "やあ！どいて。", rawLineCount: 2, labels: labels)
        XCTAssertEqual(restored, "やあ！どいて。")
    }

    func testRestoreMultipleLabelsOnDifferentLines() {
        let (_, labels) = PlamoTranslator.stripUnnamedSpeakerLabels(
            from: "Local: Hey!\nSecurity Guard: Move along.")
        let restored = PlamoTranslator.restoreUnnamedSpeakerLabels(
            translated: "やあ！\n移動しろ。", rawLineCount: 2, labels: labels)
        XCTAssertEqual(restored, "Local：やあ！\nSecurity Guard：移動しろ。")
    }
}
