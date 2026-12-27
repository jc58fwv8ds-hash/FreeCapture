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

    func testMultipleLocalLabelsAcrossLinesAreAllStripped() {
        let (stripped, labels) = PlamoTranslator.stripUnnamedSpeakerLabels(
            from: "Local: Hey!\nLocals: Move along.")
        XCTAssertEqual(stripped, "Hey!\nMove along.")
        XCTAssertEqual(labels.count, 2)
        XCTAssertEqual(labels[0]?.label, "Local")
        XCTAssertEqual(labels[1]?.label, "Locals")
    }

    func testMixedKnownAndLocalLabelsOnlyStripsLocal() {
        let (stripped, labels) = PlamoTranslator.stripUnnamedSpeakerLabels(
            from: "Jason: Yo.\nLocal: Get lost!")
        XCTAssertEqual(stripped, "Jason: Yo.\nGet lost!")
        XCTAssertEqual(labels.count, 1)
        XCTAssertEqual(labels[1]?.label, "Local")
    }

    // MARK: - colonlessUnnamedLabel / colonless OCR drop on Local/Locals

    func testColonlessLocalIsStripped() {
        let found = PlamoTranslator.colonlessUnnamedLabel(of: "Local What you need? Bet I could help you out.")
        XCTAssertEqual(found?.label, "Local")
        XCTAssertEqual(found?.content, "What you need? Bet I could help you out.")
    }

    func testColonlessLocalsIsStripped() {
        let found = PlamoTranslator.colonlessUnnamedLabel(of: "Locals Nah, I can't keep doin' this shit.")
        XCTAssertEqual(found?.label, "Locals")
        XCTAssertEqual(found?.content, "Nah, I can't keep doin' this shit.")
    }

    func testColonlessLocalRequiresCapitalizedNextWord() {
        // "Local" followed by a lowercase word is ordinary sentence
        // content ("Local gangs..."), not a dropped speaker-label colon --
        // never observed in the live logs, but the match stays this
        // narrow so it can't misfire on it.
        XCTAssertNil(PlamoTranslator.colonlessUnnamedLabel(of: "Local gangs run this block."))
    }

    func testColonlessLocalRequiresTrailingSpace() {
        // "Locally" is a real word, not "Locals"/"Local" plus content.
        XCTAssertNil(PlamoTranslator.colonlessUnnamedLabel(of: "Locally sourced produce."))
    }

    func testColonFormTakesPriorityOverColonlessPath() {
        let (stripped, labels) = PlamoTranslator.stripUnnamedSpeakerLabels(from: "Local: Hey!")
        XCTAssertEqual(stripped, "Hey!")
        XCTAssertEqual(labels[0]?.label, "Local")
    }

    func testStripUnnamedSpeakerLabelsHandlesColonlessLocal() {
        let (stripped, labels) = PlamoTranslator.stripUnnamedSpeakerLabels(
            from: "Local You shouldve said forty dollars!")
        XCTAssertEqual(stripped, "You shouldve said forty dollars!")
        XCTAssertEqual(labels[0]?.label, "Local")
        XCTAssertEqual(labels[0]?.prefix, "")
    }

    func testRestoreAddsColonBackOnColonlessLocal() {
        let (_, labels) = PlamoTranslator.stripUnnamedSpeakerLabels(
            from: "Local What you need?")
        let restored = PlamoTranslator.restoreUnnamedSpeakerLabels(
            translated: "何が要るんだ？", rawLineCount: 1, labels: labels)
        XCTAssertEqual(restored, "Local：何が要るんだ？")
    }

    // MARK: - hybrid: unknown role/name labels are left alone (not stripped)

    func testUnknownRoleLabelIsNotStripped() {
        // "Security Guard" is neither a known speaker nor a generic
        // placeholder ("Local"/"Locals") -- the 2026-12-28 verification
        // pass found whole-text translation handles unknown role labels
        // correctly, so stripping is reserved for Local/Locals only.
        let (stripped, labels) = PlamoTranslator.stripUnnamedSpeakerLabels(from: "Security Guard: Move along.")
        XCTAssertTrue(labels.isEmpty)
        XCTAssertEqual(stripped, "Security Guard: Move along.")
    }

    func testUnknownPersonNameLabelIsNotStripped() {
        // "Vicki" is not in `knownSpeakers` (no fixed Japanese name
        // mapping) but is still a person's name, not a generic
        // placeholder -- same reasoning as the role-label case above.
        let (stripped, labels) = PlamoTranslator.stripUnnamedSpeakerLabels(from: "Vicki: Where are you going?")
        XCTAssertTrue(labels.isEmpty)
        XCTAssertEqual(stripped, "Vicki: Where are you going?")
    }

    func testLocalAndUnknownRoleLabelsOnSameTextOnlyStripsLocal() {
        // The id359 live-incident shape: a generic "Local:" line followed
        // by an unknown role label on the next line. Only the former is
        // stripped; "Security Guard" stays in the text sent to the model.
        let (stripped, labels) = PlamoTranslator.stripUnnamedSpeakerLabels(
            from: "Local: Hey!\nSecurity Guard: Move along.")
        XCTAssertEqual(stripped, "Hey!\nSecurity Guard: Move along.")
        XCTAssertEqual(labels.count, 1)
        XCTAssertEqual(labels[0]?.label, "Local")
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
            from: "Local: Hey!\nLocals: Move along.")
        let restored = PlamoTranslator.restoreUnnamedSpeakerLabels(
            translated: "やあ！\n移動しろ。", rawLineCount: 2, labels: labels)
        XCTAssertEqual(restored, "Local：やあ！\nLocals：移動しろ。")
    }
}
