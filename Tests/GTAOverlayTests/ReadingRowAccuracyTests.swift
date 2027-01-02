import XCTest
@testable import GTAOverlay

/// Fixtures pinning the 2027-01-02 accuracy pass (user report: "スマホの訳
/// 酷くない？" / "訳の質低い"), using real reading-block pairs read out of
/// session FF0C168A-1F6F-44F9-9451-EF908ABC85A6.jsonl, not synthesized
/// text. See [[translation_pipeline_notes]] for the session-log
/// readthrough this was traced from.
final class ReadingRowAccuracyTests: XCTestCase {

    // MARK: - restoreDroppedLeadingCount

    func testDroppedLeadingCountIsRestored() {
        // Live: "8 Notifications" -> "通知" (the leading 8 vanished).
        XCTAssertEqual(AppDelegate.restoreDroppedLeadingCount(source: "8 Notifications", translation: "通知"),
                       "8 通知")
        // Live: "3 Members" -> "メンバー", three separate occurrences in
        // the same session (including two multi-line blocks).
        XCTAssertEqual(AppDelegate.restoreDroppedLeadingCount(source: "3 Members", translation: "メンバー"),
                       "3 メンバー")
    }

    func testLeadingCountAlreadyPresentIsLeftAlone() {
        // A translation that already carries the number, half- or
        // full-width, is not double-prefixed.
        XCTAssertEqual(AppDelegate.restoreDroppedLeadingCount(source: "8 Notifications", translation: "8件の通知"),
                       "8件の通知")
        XCTAssertEqual(AppDelegate.restoreDroppedLeadingCount(source: "8 Notifications", translation: "8件の通知"),
                       "8件の通知")
        let fullWidth = AppDelegate.restoreDroppedLeadingCount(source: "3 Members", translation: "３人のメンバー")
        XCTAssertEqual(fullWidth, "３人のメンバー")
    }

    func testNoLeadingDigitIsUnaffected() {
        XCTAssertEqual(AppDelegate.restoreDroppedLeadingCount(source: "Automated Machine", translation: "自動機械"),
                       "自動機械")
        // A digit not followed by whitespace (a price, a time) is not
        // this shape and is left untouched.
        XCTAssertEqual(AppDelegate.restoreDroppedLeadingCount(source: "8:03pm", translation: "午後8時3分"),
                       "午後8時3分")
    }

    // MARK: - leftoverEnglishFragments / hasLeftoverEnglish

    func testLeftoverEnglishFragmentIsDetected() {
        // Live: a button row came back almost entirely untranslated.
        XCTAssertTrue(AppDelegate.hasLeftoverEnglish(
            source: "VARIANTS A REMOVE FROM TRUNK O EQUIP X EXIT",
            translation: "ヴァリアンツ A REMOVE FROM TRUNK O EQUIP X EXIT"))
        // Live (stale-build log, already fixed at HEAD by the handle
        // split -- kept here as a detector fixture, not a live bug).
        XCTAssertTrue(AppDelegate.hasLeftoverEnglish(
            source: "@senorita_calientee girl I\ndont remember much but I\ndeffff know u weren't there\nlol",
            translation: "@senorita_calientee girl I\nあまり覚えてないけど、あんたがそこにいなかったことは間違いなく覚えてるわ（笑）"))
    }

    func testHandlesAreNotFlaggedAsLeftoverEnglish() {
        // A bare handle line, correctly kept verbatim by design, must
        // not trip the detector on its own.
        XCTAssertFalse(AppDelegate.hasLeftoverEnglish(
            source: "@senorita_calientee\nYou guys never invite me out",
            translation: "@senorita_calientee\nお前らは俺を外には出さないな。"))
        XCTAssertFalse(AppDelegate.hasLeftoverEnglish(
            source: "@senorita_calientee\nomg u were crazy that\nnight!!!!!!!!!!",
            translation: "@senorita_calientee\nやばい、あの夜マジで正気じゃなかったな!!!!!!!!!!"))
    }

    func testShortAcronymsAndQuotedLiteralsAreNotFlagged() {
        // DNA kept as DNA, and a literal reply string the player must
        // type verbatim ("TRUTH") kept in quotes -- both correct, not
        // leftover-translation misses.
        let source = """
        • Automated Machine
        Congratulations. By
        scanning that code you
        have already proven
        yourself to be in the top 1%
        of human observational
        skills. Now, if you are ready
        to go further and join the
        No Flushers fighting to
        protect your DNA and do
        whatever it takes to
        uncover the truth, reply
        with "TRUTH".
        """
        let translation = "自動マシン\nおめでとう。あのコードをスキャンしたことで、あなたは人間の観察能力において上位1%であることを証明した。さて、さらに進んで、自分のDNAを守るために戦い、真実を暴くためにあらゆることをやるNo Flushersの一員になる準備ができているなら、\"TRUTH\"と返信して。"
        let flagged = AppDelegate.leftoverEnglishFragments(source: source, translation: translation)
        XCTAssertFalse(flagged.contains("dna"))
        XCTAssertFalse(flagged.contains("truth"))
    }

    func testTitleCaseProperNounsAreNotFlagged() {
        // A radio station/brand name correctly kept in Title Case
        // (data/reading-terms.json has "Flash FM", "Rockstar Games",
        // "Grand Theft Auto" rendered exactly this way) must not be
        // mistaken for an untranslated echo just because it reappears
        // verbatim -- that is by design, not a miss.
        XCTAssertFalse(AppDelegate.hasLeftoverEnglish(
            source: "Turn on Flash FM", translation: "Flash FMをつけて"))
        XCTAssertFalse(AppDelegate.hasLeftoverEnglish(
            source: "No Flushers fighting to protect your DNA",
            translation: "自分のDNAを守るために戦うNo Flushersの一員"))
    }

    // MARK: - wholeRowTranslationUsable

    func testWholeRowRejectedWhenALabelIsDropped() {
        // Live: "OUTFITS TOPS BOTTOMS SHOES" translated whole dropped
        // OUTFITS outright -- the exact regression the per-word loop
        // (note 0054) exists to avoid reintroducing.
        XCTAssertFalse(AppDelegate.wholeRowTranslationUsable(
            wordCount: 4, source: "OUTFITS TOPS BOTTOMS SHOES",
            translation: "トップス・ボトムス・シューズ"))
    }

    func testWholeRowAcceptedWhenEverySourceWordGetsASegment() {
        XCTAssertTrue(AppDelegate.wholeRowTranslationUsable(
            wordCount: 3, source: "HUNTING SNIPER RIFLE",
            translation: "ハンティング・スナイパー・ライフル"))
        XCTAssertTrue(AppDelegate.wholeRowTranslationUsable(
            wordCount: 2, source: "MILITARY PISTOL",
            translation: "ミリタリー・ピストル"))
    }

    func testWholeRowRejectedWhenUntranslated() {
        XCTAssertFalse(AppDelegate.wholeRowTranslationUsable(
            wordCount: 2, source: "RECTANGLE SHADES", translation: "RECTANGLE SHADES"))
    }
}
