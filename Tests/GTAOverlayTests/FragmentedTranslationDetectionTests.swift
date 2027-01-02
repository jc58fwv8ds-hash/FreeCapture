import XCTest
@testable import GTAOverlay

/// Coverage for `PlamoTranslator.looksFragmented`, the deterministic check
/// that catches a multi-sentence line answered as disconnected word-by-word
/// glosses instead of real sentences ("Missed call. Was asleep. You good?"
/// -> "ミス／だった／お前", session F05742D0, 2026-12-29) so
/// `translateLineWithFallback` can retry it through `translateBySentences`
/// instead of showing the fragments. `coversAllLines` alone does not catch
/// this: the fragment dump is real, foreign-script-free Japanese.
final class FragmentedTranslationDetectionTests: XCTestCase {
    func testWordByWordSlashDumpIsFragmented() {
        XCTAssertTrue(PlamoTranslator.looksFragmented("ミス／だった／お前"))
    }

    func testOrdinarySentenceIsNotFragmented() {
        XCTAssertFalse(PlamoTranslator.looksFragmented("電話に出られなかった。寝てた。大丈夫か？"))
    }

    func testSlashWithNoSentenceEndingIsFragmented() {
        // No 。！？ anywhere, even with only one slash -- still the
        // word-dump shape, not a sentence.
        XCTAssertTrue(PlamoTranslator.looksFragmented("ミス／お前"))
    }

    /// slang.json's drug-name synonym lists legitimately use ／ as an
    /// "or" separator inside an otherwise normal sentence
    /// (data/slang.json: "パーコセット（鎮痛薬）／オキシコドン"). As long as
    /// the line it appears in still ends with one of 。！？, it must not
    /// be mistaken for a word-by-word dump.
    func testSlashJoinedSynonymListWithSentenceEndingIsNotFragmented() {
        XCTAssertFalse(PlamoTranslator.looksFragmented("パーコセット（鎮痛薬）／オキシコドンを探してる。"))
    }

    func testNoSlashIsNeverFragmentedRegardlessOfPunctuation() {
        XCTAssertFalse(PlamoTranslator.looksFragmented("変な訳文だがスラッシュはない"))
    }
}
