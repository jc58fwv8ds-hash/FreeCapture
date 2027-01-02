import XCTest
@testable import GTAOverlay

/// C1-C5 of the 2026-11-28 (Sat) 21:2x candidate list; cases are lines
/// logged live that day.
final class ReadingCleanupTests: XCTestCase {
    func testCleanReadingLine() {
        XCTAssertEqual(AppDelegate.cleanReadingLine("BUY X BACK O"), "BUY X BACK")
        XCTAssertEqual(AppDelegate.cleanReadingLine("REMOVE DESTINATION O"), "REMOVE DESTINATION")
        XCTAssertEqual(AppDelegate.cleanReadingLine("1 Help"), "Help")
        XCTAssertEqual(AppDelegate.cleanReadingLine("Wi Settings"), "Settings")
        XCTAssertEqual(AppDelegate.cleanReadingLine("m Game"), "Game")
        XCTAssertEqual(AppDelegate.cleanReadingLine("• Store"), "Store")
        XCTAssertEqual(AppDelegate.cleanReadingLine("[6] Photo Studio"), "Photo Studio")
        XCTAssertEqual(AppDelegate.cleanReadingLine("O"), "")
        // Kept as they are.
        XCTAssertEqual(AppDelegate.cleanReadingLine("DJ Kenton"), "DJ Kenton")
        XCTAssertEqual(AppDelegate.cleanReadingLine("2D VIEW R3"), "2D VIEW")
        XCTAssertEqual(AppDelegate.cleanReadingLine("'84 REBEL"), "'84 REBEL")
        XCTAssertEqual(AppDelegate.cleanReadingLine("Ni Settings"), "Settings")
        XCTAssertEqual(AppDelegate.cleanReadingLine("1i Settings"), "Settings")
        XCTAssertEqual(AppDelegate.cleanReadingLine("#I Map"), "Map")
        XCTAssertEqual(AppDelegate.cleanReadingLine("3 AXLES"), "3 AXLES")
        XCTAssertEqual(AppDelegate.cleanReadingLine("5 O'CLOCK SHADOW"), "5 O'CLOCK SHADOW")
        XCTAssertEqual(AppDelegate.cleanReadingLine("La Medusa"), "La Medusa")
        XCTAssertEqual(AppDelegate.cleanReadingLine("1 Vesper Rooftop Bar"), "1 Vesper Rooftop Bar")
        XCTAssertEqual(AppDelegate.cleanReadingLine("Dr Smith"), "Dr Smith")
        XCTAssertEqual(AppDelegate.cleanReadingLine("No Smoking"), "No Smoking")
        XCTAssertEqual(AppDelegate.cleanReadingLine("Collect the cash"), "Collect the cash")
        XCTAssertEqual(AppDelegate.cleanReadingLine("I got a runaway crackhead on the loose."),
                       "I got a runaway crackhead on the loose.")
    }

    func testSpuriousProfanity() {
        XCTAssertTrue(AppDelegate.isSpuriousProfanity(source: "THIEVES", translation: "クソッ！"))
        XCTAssertTrue(AppDelegate.isSpuriousProfanity(source: "gurt", translation: "クソッ"))
        XCTAssertFalse(AppDelegate.isSpuriousProfanity(source: "Shit!", translation: "クソッ！"))
        XCTAssertFalse(AppDelegate.isSpuriousProfanity(source: "ICE COLD", translation: "キンキンに冷えた"))
        XCTAssertFalse(AppDelegate.isSpuriousProfanity(
            source: "Damn, that is a long sentence here", translation: "クソッ"))
    }

    /// User rule: a reading line/word that could not be translated is
    /// never shown as its English source (acc14: a Lucia/Moses Watkins
    /// block went out in English this way via the old
    /// isSpuriousProfanity/empty-translation fallback).
    func testReadingLineOutputNeverFallsBackToSource() {
        // Empty translation (the model gave nothing): dropped, not the source.
        XCTAssertNil(AppDelegate.readingLineOutput(
            source: "Moses Watkins stared at the horizon for a long while before speaking again.",
            translation: ""))
        XCTAssertNil(AppDelegate.readingLineOutput(source: "  ", translation: "   "))
        // Spurious-profanity suppression: dropped, not the source.
        XCTAssertNil(AppDelegate.readingLineOutput(source: "THIEVES", translation: "クソッ！"))
        // A normal translation is shown exactly as given, as before.
        XCTAssertEqual(AppDelegate.readingLineOutput(source: "ICE COLD", translation: "キンキンに冷えた"),
                       "キンキンに冷えた")
        XCTAssertEqual(AppDelegate.readingLineOutput(source: "Shit!", translation: "クソッ！"), "クソッ！")
    }

    func testForeignScript() {
        XCTAssertTrue(PlamoTranslator.containsForeignScript("5時ظواهر"))
        XCTAssertFalse(PlamoTranslator.containsForeignScript("ジェイソン：おい、二人とも。"))
        XCTAssertFalse(PlamoTranslator.containsForeignScript("ラ・カンティーナ（スペイン語）"))
        XCTAssertFalse(PlamoTranslator.containsForeignScript("ÉL dijo café"))
        // Addendum 29: replacement characters and Vietnamese tone
        // letters that reached the screen in session CA23E683.
        XCTAssertTrue(PlamoTranslator.containsForeignScript("ビー\u{FFFD}\u{FFFD}\u{FFFD}・マシン"))
        XCTAssertTrue(PlamoTranslator.containsForeignScript("聞きたくなくて、l\u{1EA1}i 断らなきゃ"))
        XCTAssertTrue(PlamoTranslator.containsForeignScript("\u{1EA0}購入済み"))
        XCTAssertTrue(PlamoTranslator.containsForeignScript("俺はモヴィニ\u{1ECB}"))
        XCTAssertFalse(PlamoTranslator.containsForeignScript("ブッシュワッカー（カクテル）"))
        // Subtitle id 43, live session 2027-01-02: "くそくらえ！" came
        // back with its final kana corrupted to a stray Latin "e".
        XCTAssertTrue(PlamoTranslator.containsForeignScript("Locals：くそくらe！"))
        XCTAssertFalse(PlamoTranslator.containsForeignScript("くそくらえ！"))
        // Genuine English (unit suffixes, button letters) stays allowed:
        // uppercase, or never directly stranded against kana/kanji.
        XCTAssertFalse(PlamoTranslator.containsForeignScript("2D表示"))
        XCTAssertFalse(PlamoTranslator.containsForeignScript("109Dまで行け、失せろ！"))
        XCTAssertFalse(PlamoTranslator.containsForeignScript("プレスAで車に乗れ。"))
        XCTAssertFalse(PlamoTranslator.containsForeignScript("削除 • ロードX"))
    }

    /// coversAllLines (PlamoTranslator.swift:1052) rejects an output line
    /// as a translation unless containsJapanese says so; the boundary that
    /// matters is CJK punctuation alone (U+3000-U+303F, e.g. "。"), which
    /// sits outside both of containsJapanese's ranges (kana 0x3040-0x30FF,
    /// kanji 0x4E00-0x9FFF) and so must NOT count as Japanese -- a
    /// punctuation-only line must fall through to retry/repair instead of
    /// being accepted as a real (if content-free) translation.
    func testContainsJapanese() {
        XCTAssertTrue(PlamoTranslator.containsJapanese("ジェイソン"))
        XCTAssertTrue(PlamoTranslator.containsJapanese("日本語"))
        XCTAssertFalse(PlamoTranslator.containsJapanese("Hello there"))
        XCTAssertFalse(PlamoTranslator.containsJapanese(""))
        XCTAssertFalse(PlamoTranslator.containsJapanese("。、！？"))
    }

    /// coversAllLines accepted a speaker label whose dialogue was dropped
    /// ("Lucia: Get down now!" -> "ルシア：") as a real translation: the
    /// label alone contains Japanese and no foreign script, and the raw
    /// English source never resurfaces, so neither prior check caught it.
    /// A missing body after the label must now fail the line so it goes
    /// to retry/repair instead of displaying as a label with no dialogue.
    func testCoversAllLinesRejectsLabelWithDroppedBody() {
        XCTAssertFalse(PlamoTranslator.coversAllLines("ルシア：", inputLines: ["Lucia: Get down now!"]))
        XCTAssertFalse(PlamoTranslator.coversAllLines("ルシア：　", inputLines: ["Lucia: Get down now!"]))
        // A real translation with content after the label still passes.
        XCTAssertTrue(PlamoTranslator.coversAllLines("ルシア：伏せて！", inputLines: ["Lucia: Get down now!"]))
        // No speaker label in the source: an unrelated trailing "：" in
        // the output (not this bug's shape) is not penalized by this check.
        XCTAssertTrue(PlamoTranslator.coversAllLines("注意：", inputLines: ["Warning"]))
    }

    func testAddendum33Duration() {
        XCTAssertEqual(AppDelegate.recordingDurationSeconds(raw: "30", hours: false), 1800)
        XCTAssertEqual(AppDelegate.recordingDurationSeconds(raw: "2", hours: true), 7200)
        XCTAssertEqual(AppDelegate.recordingDurationSeconds(raw: "", hours: true), 1800)
        XCTAssertEqual(AppDelegate.recordingDurationSeconds(raw: " 90 ", hours: false), 5400)
        XCTAssertEqual(AppDelegate.recordingDurationSeconds(raw: "100", hours: true), 86400)
        XCTAssertNil(AppDelegate.recordingDurationSeconds(raw: "abc", hours: false))
        XCTAssertNil(AppDelegate.recordingDurationSeconds(raw: "0", hours: false))
        XCTAssertNil(AppDelegate.recordingDurationSeconds(raw: "-5", hours: true))
    }

    func testAddendum32ContextPrompt() {
        XCTAssertEqual(AppDelegate.contextPromptAction("Talk to Brian"), "Talk to Brian")
        XCTAssertEqual(AppDelegate.contextPromptAction("Open the door"), "Open the door")
        XCTAssertNil(AppDelegate.contextPromptAction("Talk to Brian."))
        XCTAssertNil(AppDelegate.contextPromptAction("Jason: Talk to Brian"))
        XCTAssertNil(AppDelegate.contextPromptAction("TALK TO BRIAN"))
        XCTAssertNil(AppDelegate.contextPromptAction("South Vice-Dale County"))
        XCTAssertNil(AppDelegate.contextPromptAction("Talk"))
        XCTAssertNil(AppDelegate.contextPromptAction("Go to the store and buy some milk"))
        XCTAssertNil(AppDelegate.contextPromptAction("Enter Vehicle"))
    }

    func testAddendum31TokenLimit() {
        XCTAssertGreaterThanOrEqual(AppDelegate.readingTokenLimit(for: String(repeating: "a", count: 194)), 300)
        XCTAssertLessThanOrEqual(AppDelegate.readingTokenLimit(for: String(repeating: "a", count: 5000)), 1024)
        XCTAssertGreaterThanOrEqual(AppDelegate.readingTokenLimit(for: "Hi"), 64)
    }

    func testDanglingFragment() {
        for line in ["Make the", "Hake the", "Helen the", "lake the"] {
            XCTAssertTrue(SubtitleNoiseFilter.isGarbageLine(line), line)
        }
        for line in ["Thank you.", "Come on", "Lucia: Get in the", "Hold on"] {
            XCTAssertFalse(SubtitleNoiseFilter.isGarbageLine(line), line)
        }
    }

    func testSpanishCue() {
        XCTAssertEqual(AppDelegate.normalizeSpanishCue("地元の連中：スペイン語で：運転がクソだな！"),
                       "地元の連中：（スペイン語）運転がクソだな！")
        XCTAssertEqual(AppDelegate.normalizeSpanishCue("地元の奴：よし、マジで話そう。スペイン語で：来いよ。"),
                       "地元の奴：よし、マジで話そう。（スペイン語）来いよ。")
        XCTAssertEqual(AppDelegate.normalizeSpanishCue("スペイン語で話してくれ"), "スペイン語で話してくれ")
    }

    /// Notes 2215 / 2223.
    func testNotes2215And2223() {
        XCTAssertEqual(AppDelegate.cleanReadingLine("II Map"), "Map")
        XCTAssertEqual(AppDelegate.cleanReadingLine("I Settings"), "Settings")
        XCTAssertEqual(AppDelegate.cleanReadingLine("I Love You"), "I Love You")
        XCTAssertEqual(AppDelegate.cleanReadingLine("12 scored P"), "")
        XCTAssertEqual(AppDelegate.cleanReadingLine("$1,153 sag SO"), "")
        XCTAssertEqual(AppDelegate.cleanReadingLine("VONEENGINEERE"), "")
        XCTAssertEqual(AppDelegate.cleanReadingLine("NOTIFICATIONS"), "NOTIFICATIONS")
        XCTAssertEqual(AppDelegate.cleanReadingLine("$59"), "$59")
        XCTAssertEqual(AppDelegate.translateButtonRow("SELECT X BACK"), "選択 X 戻る")
        XCTAssertNil(AppDelegate.translateButtonRow("WE SELL BATTERIES"))
        XCTAssertEqual(SubtitleNoiseFilter.strayLineIndices(["Gambit bay"]), [0])
        XCTAssertEqual(SubtitleNoiseFilter.strayLineIndices(["Thank you."]), [])
        XCTAssertEqual(SubtitleNoiseFilter.strayLineIndices(["Lucia: Come on"]), [])
    }

    /// Note 2231: a cut sentence joined across a block sorted between.
    func testSentenceJoinedAcrossInterleavedBlock() {
        let blocks = [
            ScreenOCR.Block(text: "A flyer from a man named Kirk asked",
                            bounds: CGRect(x: 0.10, y: 0.50, width: 0.30, height: 0.03)),
            ScreenOCR.Block(text: "MARIANA COUNTY",
                            bounds: CGRect(x: 0.60, y: 0.49, width: 0.15, height: 0.03)),
            ScreenOCR.Block(text: "for information about something called a skunk ape.",
                            bounds: CGRect(x: 0.10, y: 0.44, width: 0.32, height: 0.03)),
        ]
        let merged = ScreenOCR.mergeSentenceBlocks(blocks)
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].text,
                       "A flyer from a man named Kirk asked for information about something called a skunk ape.")
        XCTAssertEqual(merged[1].text, "MARIANA COUNTY")
    }

    /// Note 2241: prices keep their amount, scraps after them go.
    func testPriceLines() {
        XCTAssertEqual(AppDelegate.cleanReadingLine("$1,153 b"), "$1,153")
        XCTAssertEqual(AppDelegate.cleanReadingLine("$3,024 €"), "$3,024")
        XCTAssertEqual(AppDelegate.cleanReadingLine("12 scored P"), "")
        XCTAssertTrue(AppDelegate.isPriceToken("$1,153"))
        XCTAssertFalse(AppDelegate.isPriceToken("L3"))
    }

    /// Note 2259.
    func testNote2259() {
        XCTAssertEqual(AppDelegate.scrubEmbeddedProfanity(source: "SOULEY KANTÉ", translation: "ソウルイー クソッ！"), "ソウルイー")
        XCTAssertEqual(AppDelegate.scrubEmbeddedProfanity(source: "Shit, man", translation: "クソッ、おい"), "クソッ、おい")
        XCTAssertEqual(AppDelegate.tidyLabelTranslation(source: "VEHICLE", translation: "車！"), "車")
        XCTAssertEqual(AppDelegate.tidyLabelTranslation(source: "MILITARY PISTOL", translation: "ミリタリー ピストル！"), "ミリタリー ピストル")
        XCTAssertEqual(AppDelegate.tidyLabelTranslation(source: "Get down!", translation: "伏せろ！"), "伏せろ！")
        XCTAssertEqual(AppDelegate.cleanReadingLine("Collectible cards can be sold at pawn shops g"),
                       "Collectible cards can be sold at pawn shops")
        let a = AppDelegate.readingTextSet([ScreenOCR.Block(text: "RESUME\nSETTINGS\n$1,153", bounds: .zero)])
        let b = AppDelegate.readingTextSet([ScreenOCR.Block(text: "RESUME\nSETTINGS\n$2,000", bounds: .zero)])
        XCTAssertEqual(AppDelegate.overlap(a, b), 1.0)
    }

    /// Note 2317.
    func testNote2317() {
        XCTAssertEqual(AppDelegate.cleanReadingLine("TEL: 305-555-0156îŚ"), "TEL: 305-555-0156")
        XCTAssertEqual(AppDelegate.cleanReadingLine("#I Map m Game"), "Map / Game")
        XCTAssertEqual(AppDelegate.cleanReadingLine("Café Olé"), "Café Olé")
        XCTAssertTrue(AppDelegate.isSpuriousProfanity(source: "SURDAS", translation: "クソッ"))
    }

    /// Notes 2339 / 2354 / 0009 (code side).
    func testNote0009() {
        XCTAssertEqual(AppDelegate.cleanReadingLine("•O PROTEIN SHAKE"), "PROTEIN SHAKE")
        XCTAssertEqual(AppDelegate.cleanReadingLine("Hi Settings"), "Settings")
        XCTAssertEqual(AppDelegate.cleanReadingLine("Photo Studio di Settings"), "Photo Studio / Settings")
        XCTAssertEqual(AppDelegate.cleanReadingLine("ED AT"), "")
        XCTAssertEqual(AppDelegate.cleanReadingLine("IPPED AT"), "")
        XCTAssertEqual(AppDelegate.cleanReadingLine("Hi there"), "Hi there")
        XCTAssertTrue(AppDelegate.isGarbledPrice("$Ч,660"))
        XCTAssertFalse(AppDelegate.isGarbledPrice("$ABC"))
        XCTAssertEqual(AppDelegate.translateButtonRow("SELECT X BACK"), "選択 X 戻る")
    }

    /// Lines from notes 2339 / 2354 / 0009 against the live dictionary file.
    func testNote0009AgainstDictionary() {
        func resolve(_ raw: String) -> String {
            let cleaned = AppDelegate.cleanReadingLine(raw)
            return AppDelegate.lookupTermForTest(cleaned) ?? AppDelegate.translateButtonRow(cleaned) ?? "<model> \(cleaned)"
        }
        for raw in ["E REMOVE X EXIT O", "A CLOSE", "PUT DOWN O", "PUT DOWN C", "HIDE TEXT A", "SHOOT R2",
                    "› × TURN OFF", "Photo Studio di Settings", "[•] Photo Studio di Settings", "Hi Settings",
                    "LOTTERY", "Juega hoy", "• HOT DOG", "THE RUSTY ANCHOR", "JOYERIA", "EMPEÑOS",
                    "ZEKES GADGETS", "¡TIEMPO DE CERVEZA!", "SO •", "$Ч,660"] {
            print("RESOLVE \(raw) => \(resolve(raw))")
        }
    }

    /// Note 0108: a four-line bubble, one block per line, must join in order.
    func testBubbleLinesJoinInOrder() {
        let lines = ["Mandy's rent just came", "through. See that? I knew",
                     "you could charm her, you", "salty dog!"]
        let geometry = lines.enumerated().map { index, text in
            ScreenOCR.Block(text: text, bounds: CGRect(x: 0.40, y: 0.70 - Double(index) * 0.035,
                                                       width: 0.25, height: 0.03))
        }
        // Reading order that does not follow the lines (as on the phone).
        let blocks = [geometry[0], geometry[2], geometry[1], geometry[3]]
        let merged = ScreenOCR.mergeSentenceBlocks(blocks)
        XCTAssertEqual(merged.map(\.text),
                       ["Mandy's rent just came through. See that? I knew you could charm her, you salty dog!"])
    }

    /// Notes 0109 / 0116 / 0054 (code side).
    func testNote0109() {
        XCTAssertTrue(PlamoTranslator.isEchoedExample(
            input: "Mandy: what does-what does a convict have that I don't have?",
            output: "キー・レントの海辺の場末のバー。"))
        XCTAssertFalse(PlamoTranslator.isEchoedExample(
            input: "Seafront dive bar in Key Lento.", output: "キー・レントにある海辺の場末のバー。"))
        XCTAssertFalse(PlamoTranslator.isEchoedExample(input: "Close the door", output: "ドアを閉じる"))
        XCTAssertEqual(AppDelegate.cleanReadingLine("GIeft"), "")
        XCTAssertEqual(AppDelegate.cleanReadingLine("gRand SETTINGS"), "")
        XCTAssertEqual(AppDelegate.stripSubtitleNoise("Mandy: No! I-I have to know. o").kept,
                       ["Mandy: No! I-I have to know."])
    }

    /// §9.1 whole-mode candidate: isEchoedExample's bigram-overlap check
    /// divides by min(outputPairs, answerPairs) (PlamoTranslator.swift:850),
    /// so a long, otherwise-correct multi-sentence translation that merely
    /// *contains* a fixed fewshot answer as a substring (a book/poster page
    /// quoting a line that also happens to be a fewshot example, unrelated
    /// to this input) scores >= 0.8 and is flagged as an echo — the whole
    /// paragraph, not just the quoted sentence. Only a single short subtitle
    /// line is lost today when this fires (translate()'s non-whole path and
    /// attemptLine's per-line path); wiring isEchoedExample into the
    /// whole:true path (translate(), PlamoTranslator.swift:513-526) would
    /// let one coincidental substring match discard an entire merged book
    /// chunk instead. Locked here as evidence for leaving it unwired.
    func testIsEchoedExampleMisfiresOnSubstringInLongWholeOutput() {
        let quotedAnswer = "スナック、飲み物、タバコを売る近所のボデガ。"
        let longParagraph = "ここは昔ながらの商店街だった。"
            + quotedAnswer
            + "観光客も地元の客も、この店の前を通らずには帰れない。"
        XCTAssertTrue(PlamoTranslator.isEchoedExample(
            input: "A long travel-magazine paragraph about this neighborhood's shops and history.",
            output: longParagraph))
    }

    /// Note 0139.
    func testNote0139() {
        XCTAssertEqual(AppDelegate.translateButtonRow("A SAVE CURRENT OUTFIT A BACK"), "A 今の衣装を保存 A 戻る")
        XCTAssertEqual(AppDelegate.translateButtonRow("WEAR X BACK"), "着る X 戻る")
        XCTAssertEqual(AppDelegate.translateButtonRow("ADD TO TRUNK (1/5) • WEAR X EXIT"),
                       "トランクに入れる (1/5) • 着る X 閉じる")
        XCTAssertEqual(ReadingTranslationCache.key("another ounce of bitch leaves my body."),
                       ReadingTranslationCache.key("Another ounce of  bitch leaves my body"))
    }

    /// Note 0154.
    func testNote0154() {
        XCTAssertEqual(AppDelegate.cleanReadingLine("TO GET"), "")
        let blocks = [
            ScreenOCR.Block(text: "or any Ammu-", bounds: CGRect(x: 0.2, y: 0.50, width: 0.2, height: 0.03)),
            ScreenOCR.Block(text: "Nation • ahead of a job.", bounds: CGRect(x: 0.2, y: 0.45, width: 0.25, height: 0.03)),
        ]
        XCTAssertEqual(ScreenOCR.mergeSentenceBlocks(blocks).map(\.text), ["or any Ammu-Nation • ahead of a job."])
    }

    /// Note 0213: failures are cached, near matches reuse translations.
    func testReadingCacheFailuresAndNearMatches() {
        let cache = ReadingTranslationCache()
        cache.store("", for: "BODY COPY - ISSUE 79")
        XCTAssertEqual(cache.value(for: "BODY COPY - ISSUE 79"), "")
        cache.store("ノーラン・クロケットが早めのワークアウトで気分を盛り上げる。",
                    for: "Nolan Crockett jacks you up with his early morning workout")
        XCTAssertNotNil(cache.value(for: "Nolan Crockett jacks you up with his early mornng workout"))
        XCTAssertNotNil(cache.value(for: "Nolan Crockett jacks you up with his early morning workout."))
        XCTAssertNil(cache.value(for: "Completely different sentence here today"))
    }

    /// Addendum 62: the disk copy survives a restart under the same
    /// signature and is ignored under a different one — the same rule
    /// clear() already applies in-process when the atmosphere/tone/engine
    /// setting changes.
    func testReadingCachePersistenceRoundTrip() {
        let original = ReadingTranslationCache.persistenceURL
        let scratch = original.deletingLastPathComponent()
            .appendingPathComponent("reading-cache-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: scratch) }

        let writer = ReadingTranslationCache()
        writer.store("LJ KLOSE K17 ピストル", for: "LJ KLOSE K17 PISTOL")
        ReadingTranslationCache.persistenceURL = scratch
        writer.save(signature: "atmosphere-a\u{1}original\u{1}plamo")

        let sameSignature = ReadingTranslationCache()
        sameSignature.load(signature: "atmosphere-a\u{1}original\u{1}plamo")
        XCTAssertEqual(sameSignature.value(for: "LJ KLOSE K17 PISTOL"), "LJ KLOSE K17 ピストル")

        let differentSignature = ReadingTranslationCache()
        differentSignature.load(signature: "atmosphere-b\u{1}original\u{1}plamo")
        XCTAssertNil(differentSignature.value(for: "LJ KLOSE K17 PISTOL"))
        ReadingTranslationCache.persistenceURL = original
    }

    /// Note 0213: panel drops failures, untranslated lines and scraps.
    func testPanelBlocks() {
        let shown = ReadingPanel.panelBlocks([
            (source: "BODY COPY - ISSUE 79", translation: "", bounds: .zero),
            (source: "$569", translation: "$569", bounds: .zero),
            (source: "NG GLORY", translation: "NG 栄光", bounds: .zero),
            (source: "MORNING GLORY", translation: "モーニング・グローリー", bounds: .zero),
            (source: "Hold to quickly view nearby tasks", translation: "長押しで近くのタスクを表示", bounds: .zero),
        ])
        XCTAssertEqual(shown.map(\.translation), ["モーニング・グローリー", "長押しで近くのタスクを表示"])
    }

    /// Note 0213: sound descriptions leave subtitles.
    func testSoundDescriptions() {
        XCTAssertEqual(AppDelegate.stripSubtitleNoise("[glass shatters]\nJason: Get down!").kept, ["Jason: Get down!"])
        XCTAssertEqual(AppDelegate.stripSubtitleNoise("Lucia: Move! [gunshots]").kept, ["Lucia: Move!"])
    }

    /// Emergency fix 1: two OCR hits on the same short line (overlapping
    /// bounding boxes) reached book/reading display as two near-identical
    /// blocks, the second overflowing into the right column next to the
    /// first ("one sentence shown as two patterns, left and right").
    /// dedupedBlocks collapses exact duplicates (by cleaned text) to the
    /// first hit before translation ever runs.
    func testDedupedBlocksDropsRepeatedLine() {
        let blocks = [ScreenOCR.Block(text: "Gellhorn's missing tourists", bounds: CGRect(x: 0, y: 0, width: 0.2, height: 0.05)),
                      ScreenOCR.Block(text: "gellhorn's missing tourists", bounds: CGRect(x: 0.001, y: 0, width: 0.2, height: 0.05)),
                      ScreenOCR.Block(text: "A different line entirely", bounds: .zero)]
        XCTAssertEqual(AppDelegate.dedupedBlocks(blocks).map(\.text),
                       ["Gellhorn's missing tourists", "A different line entirely"])
    }

    /// display-core-inventory.md §9.2 H1: the manual read (translateScreen)
    /// now runs dedupedBlocks(readableBlocks(...)) same as the auto-read
    /// sweep, so the same overlapping-box OCR duplicate that maybeAutoRead
    /// already collapsed is collapsed here too.
    func testManualReadDedupDropsOverlappingDuplicateLine() {
        let blocks = [ScreenOCR.Block(text: "Collect the cash", bounds: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.05)),
                      ScreenOCR.Block(text: "Collect the cash", bounds: CGRect(x: 0.102, y: 0.1, width: 0.2, height: 0.05))]
        let deduped = AppDelegate.dedupedBlocks(AppDelegate.readableBlocks(blocks, phone: false))
        XCTAssertEqual(deduped.map(\.text), ["Collect the cash"])
    }

    /// Two genuinely different lines on the same manual-read screen both
    /// survive dedupedBlocks — only identical cleaned text collapses.
    func testManualReadDedupKeepsDistinctLines() {
        let blocks = [ScreenOCR.Block(text: "Collect the cash", bounds: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.05)),
                      ScreenOCR.Block(text: "Drive to the drop-off", bounds: CGRect(x: 0.1, y: 0.3, width: 0.2, height: 0.05))]
        let deduped = AppDelegate.dedupedBlocks(AppDelegate.readableBlocks(blocks, phone: false))
        XCTAssertEqual(deduped.map(\.text), ["Collect the cash", "Drive to the drop-off"])
    }

    /// Path-specific retention condition for the manual read's phone
    /// branch: readableBlocks(phone: true) keeps a cut preview line ("...",
    /// over four words) that phone: false would drop as a scrap — dedup
    /// must not interfere with that distinction, and two different
    /// previews that both end in "..." must not be collapsed into one just
    /// because they share a suffix.
    func testManualReadDedupPreservesPhonePreviewDistinction() {
        let blocks = [ScreenOCR.Block(text: "Hey are you still coming by later...", bounds: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.05)),
                      ScreenOCR.Block(text: "Don't forget to bring the keys...", bounds: CGRect(x: 0.1, y: 0.3, width: 0.3, height: 0.05))]
        let deduped = AppDelegate.dedupedBlocks(AppDelegate.readableBlocks(blocks, phone: true))
        XCTAssertEqual(deduped.map(\.text), ["Hey are you still coming by later...",
                                             "Don't forget to bring the keys..."])
    }

    /// Emergency fix 2: a proper noun already fixed in reading-terms.json
    /// ("gellhorn" -> "ゲルホーン") still came back with a garbled spelling
    /// ("ゲルホ恩") when the model retranslated the same term later in a
    /// session. normalizeKnownNames rewrites the known-bad spelling to the
    /// dictionary's canonical one wherever it appears in already-translated
    /// text, leaving unrelated text untouched.
    func testNormalizeKnownNamesFixesGellhornVariant() {
        XCTAssertEqual(AppDelegate.normalizeKnownNames("ゲルホ恩で行方不明の観光客を探す。"),
                       "ゲルホーンで行方不明の観光客を探す。")
        XCTAssertEqual(AppDelegate.normalizeKnownNames("特に変化なし。"), "特に変化なし。")
    }

    /// Addendum 71: a pure OCR-noise token ("CYLI", no coherent source,
    /// live session 9323D9DC) reached the translator because isReadingScrap's
    /// single-token misspelling check only ran on lowercase words — an
    /// all-caps scrap skipped it entirely and the model hallucinated a
    /// fluent, unrelated Japanese sentence for it twice in the same
    /// session (the cache then faithfully replayed that bad result the
    /// second time, which is correct cache behavior, not the bug). The
    /// check now runs regardless of case.
    func testIsReadingScrapCatchesAllCapsNoise() {
        XCTAssertTrue(AppDelegate.isReadingScrap("CYLI"))
        // Real words and known dictionary/slang terms must still pass,
        // uppercase or not.
        XCTAssertFalse(AppDelegate.isReadingScrap("BACKPACK"))
        XCTAssertFalse(AppDelegate.isReadingScrap("backpack"))
    }

    /// Notes 0215 / 0227 / 0232.
    func testNotes0215And0227() {
        XCTAssertEqual(AppDelegate.translateButtonRow(
            AppDelegate.cleanReadingLine("STOW LONGARMS • TAKE AMMO PACK (0/3) & TAKE EXPLOSIVES PACK (0/3) O")),
            "長物をしまう • 弾薬パックを取る (0/3) & 爆発物パックを取る (0/3)")
        XCTAssertEqual(AppDelegate.lookupTermForTest(AppDelegate.cleanReadingLine("• O THROB PROTEIN BAR")),
                       "THROB プロテインバー")
        let page = [ScreenOCR.Block(text: "MORNING GLORY", bounds: .zero),
                    ScreenOCR.Block(text: "Nolan Crockett jacks you with his early workout", bounds: .zero),
                    ScreenOCR.Block(text: "CLOSE\nNEXT PAGE", bounds: .zero),
                    ScreenOCR.Block(text: "SCROLL • HIDE TEXT • PUT BACK O", bounds: .zero),
                    ScreenOCR.Block(text: "$569", bounds: .zero)]
        XCTAssertTrue(AppDelegate.isBookScreen(page))
        XCTAssertEqual(AppDelegate.bookContentBlocks(page).map(\.text),
                       ["MORNING GLORY", "Nolan Crockett jacks you with his early workout"])
        XCTAssertFalse(AppDelegate.isBookScreen([ScreenOCR.Block(text: "SETTINGS\nBACK", bounds: .zero)]))
        XCTAssertFalse(AppDelegate.worthShowing([(source: "Alliste", translation: "アリステ", bounds: .zero)]))
        XCTAssertTrue(AppDelegate.worthShowing([(source: "Hold to quickly view nearby tasks", translation: "長押しで…", bounds: .zero)]))
        // Addendum 9: a column of three short menu labels is a menu,
        // not fragments; two labels alone still are not enough.
        XCTAssertTrue(AppDelegate.worthShowing([(source: "Game", translation: "ゲーム", bounds: .zero),
                                                (source: "Store", translation: "店", bounds: .zero),
                                                (source: "Help", translation: "ヘルプ", bounds: .zero)]))
        XCTAssertFalse(AppDelegate.worthShowing([(source: "Game", translation: "ゲーム", bounds: .zero),
                                                 (source: "Store", translation: "店", bounds: .zero)]))
    }

    /// Note 0233.
    func testNote0233Terms() {
        let cases = ["HOTTEST GYM": "最高にホットなジム", "BODY COPY": "ボディ・コピー", "SELFIE (R3": "セルフィー",
                     "SKINDECENT": "スキンデセント", "L DYNAMIX FITNESS": "ダイナミクス・フィットネス",
                     "LaRouche on Giving Geriatrics a Glow-Up": "ラルーシュ、お年寄りを輝かせる"]
        for (source, expected) in cases {
            XCTAssertEqual(AppDelegate.lookupTermForTest(AppDelegate.cleanReadingLine(source)), expected, source)
        }
    }

    /// session-BCE2638E live 2026-12-26: "RECENTER C3" never matched the
    /// "recenter" entry because lookupReadingTerm's edge-scrap fallback
    /// only dropped a single stray character, not a two-character
    /// letter+digit misread of a stick glyph. "ROTATE L" / "FLIP O" are
    /// one-character cases that already worked once "rotate"/"flip" were
    /// added as bare dictionary entries (commit 2c1eba1) — this test
    /// guards the generalized two-character case instead of yet another
    /// literal "recenter c3" dictionary entry.
    func testEdgeScrapButtonGlyphFallback() {
        XCTAssertEqual(AppDelegate.lookupTermForTest("RECENTER C3"), "中心に戻す")
        XCTAssertEqual(AppDelegate.lookupTermForTest("ROTATE L"), "回転")
        XCTAssertEqual(AppDelegate.lookupTermForTest("FLIP O"), "裏返す")
        // A real two-letter word at the edge must not be swallowed just
        // because the dictionary happens to know the remainder.
        XCTAssertNil(AppDelegate.lookupTermForTest("ROTATE XY"))
    }

    func testLineFailureMemory() {
        let t = PlamoTranslator(modelURL: URL(fileURLWithPath: "/nonexistent"))
        XCTAssertFalse(t.recentlyFailed("L DYNAMIX FITNESS"))
        t.rememberFailedLine("L DYNAMIX FITNESS")
        XCTAssertTrue(t.recentlyFailed("l dynamix  fitness"))
        XCTAssertFalse(t.recentlyFailed("..."))
    }

    /// main.swift's `retryFailed: true` re-enters translateReadingBlock
    /// after the outer ReadingTranslationCache gave back a remembered
    /// empty result, but `translate()`'s per-line loop (reached only once
    /// an already-succeeded combined request doesn't cover every line) is
    /// gated by `recentlyFailed` regardless of that caller intent -- so a
    /// retry of a block whose lines were already remembered via
    /// rememberFailedLine (note 0233) would otherwise skip them again
    /// without ever asking the model a second time. shouldSkipRecentFailure
    /// is the extracted boundary: only `retry: false` + a remembered
    /// failure skips.
    func testShouldSkipRecentFailureBoundary() {
        XCTAssertTrue(PlamoTranslator.shouldSkipRecentFailure(retry: false, recentlyFailed: true))
        XCTAssertFalse(PlamoTranslator.shouldSkipRecentFailure(retry: true, recentlyFailed: true))
        XCTAssertFalse(PlamoTranslator.shouldSkipRecentFailure(retry: false, recentlyFailed: false))
        XCTAssertFalse(PlamoTranslator.shouldSkipRecentFailure(retry: true, recentlyFailed: false))
    }

    /// Note 0733 (misuzu layout).
    func testMisuzuLayoutRules() {
        XCTAssertEqual(ReadingLayout.panelLine(source: "Cal\nKeep it down. 10 more minutes.",
                                               translation: "カル\n控えめに。あと10分。"),
                       "カル：控えめに。あと10分。")
        XCTAssertEqual(ReadingLayout.panelLine(source: "Keep it down.\nTen more minutes.",
                                               translation: "静かに。\nあと10分。"),
                       "静かに。 あと10分。")
        XCTAssertTrue(ReadingLayout.looksLikeName("Lucia (Yolanda's phone)"))
        XCTAssertFalse(ReadingLayout.looksLikeName("Sorry Shirley we'll keep it down."))
        let sns = ["Comments", "@fitnesswithkevin\nFUCK YEAH!!", "@ALPHABOLIC_OFFICIAL\nYou guys, please calm down."]
        XCTAssertEqual(AppDelegate.readingLayoutKind(sns), .snsChips)
        XCTAssertEqual(AppDelegate.readingLayoutKind(["Messages", "Cal\nKeep it down."]), .messagesPanel)
        XCTAssertEqual(AppDelegate.readingLayoutKind(["Donnie\nWe hate it.", "Cal\nKeep it down."]), .messagesPanel)
        XCTAssertEqual(AppDelegate.readingLayoutKind(["SETTINGS", "Audio and Display options"]), .panelAndChips)
        XCTAssertEqual(ReadingLayout.withoutHandles("@mikey_fits\n筋肉こそ正義！！"), "筋肉こそ正義！！")
        // A full page fits the two columns at a reading size, nothing cut.
        let layout = ReadingLayout.bookLayout(paragraphs: PanelBurnInRenderTests.bookPage, pending: false,
                                              box: NSSize(width: 1830, height: 1004), growRight: false)
        XCTAssertTrue(layout.fits)
        XCTAssertGreaterThanOrEqual(layout.fontSize, 22)
        // A page too long even at the floor size runs on (window scrolls).
        let long = ReadingLayout.bookLayout(paragraphs: Array(repeating: PanelBurnInRenderTests.bookPage, count: 8).flatMap { $0 },
                                            pending: true, box: NSSize(width: 900, height: 500), growRight: true)
        XCTAssertGreaterThan(long.neededHeight, 500)
    }

    /// Note 0746: reading prompt, tone, keys, icon lines, context slang.
    func testNote0746PromptAndRules() {
        let prompt = ReadingPrompt(atmosphere: ReadingPrompt.defaultAtmosphere, tone: .mild, engine: .plamo)
        let system = prompt.plamoSystemMessage(for: "Hold LMB and press [E] with Shift", conditional: [
            PlamoTranslator.ConditionalSlang(from: "cap", meaning: "嘘", note: "帽子なら帽子")])
        XCTAssertTrue(system.hasPrefix("[plamo-translate]\n"))
        XCTAssertTrue(system.contains("glossary=LMB => 左クリック\n"))
        XCTAssertTrue(system.contains("glossary=[E] => [E]\n"))
        XCTAssertTrue(system.contains("glossary=Shift => Shift\n"))
        XCTAssertTrue(system.contains("\n---\n舞台は現代アメリカ"))
        XCTAssertTrue(system.contains("little man"))
        XCTAssertTrue(system.contains("「cap」は文脈に合うときだけ「嘘」の意味"))
        XCTAssertTrue(system.contains("一人称は、男性と分かる話者のセリフだけ「俺」"))
        XCTAssertTrue(system.contains("ジェイソン（Jason）"))
        XCTAssertFalse(ReadingPrompt.keyGlossary(for: "Shifty guy").contains { $0.0 == "Shift" })
        XCTAssertEqual(ReadingPrompt.applyTone("そのチンコをしまえ", tone: .mild), "そのアレをしまえ")
        XCTAssertEqual(ReadingPrompt.applyTone("そのチンコをしまえ", tone: .original), "そのチンコをしまえ")
        XCTAssertEqual(AppDelegate.cleanReadingLine("★"), "")
        XCTAssertEqual(AppDelegate.cleanReadingLine("Q"), "")
        XCTAssertEqual(AppDelegate.cleanReadingLine("[E]"), "[E]")
        XCTAssertEqual(AppDelegate.lookupTermForTest("[E]"), "[E]")
        XCTAssertEqual(AppDelegate.lookupTermForTest("LMB"), "左クリック")
        XCTAssertEqual(AppDelegate.lookupTermForTest("RMB"), "右クリック")
        let translator = PlamoTranslator(modelURL: URL(fileURLWithPath: "/nonexistent"))
        XCTAssertEqual(translator.conditionalSlang(in: "No more cap, man").map(\.from), ["cap"])
        XCTAssertEqual(translator.conditionalSlang(in: "Call the twelve").map(\.from), ["twelve"])
        XCTAssertTrue(translator.conditionalSlang(in: "Capital city").isEmpty)
    }

    func testGemmaOutputCleanup() {
        XCTAssertEqual(GemmaEngine.stripThinking("人生の盛り<image|>を過ぎた"), "人生の盛りを過ぎた")
        XCTAssertEqual(GemmaEngine.stripThinking("<|channel>考え中<channel|>訳文"), "訳文")
        XCTAssertEqual(GemmaEngine.stripThinking("A<B と C>D"), "A<B と C>D")
    }

    /// The user's engine decision after 0746: books on Gemma, the rest on Plamo, by default.
    func testBookGemmaDefault() {
        let defaults = UserDefaults(suiteName: "engine-test-\(UUID().uuidString)")!
        let prompt = ReadingPrompt.current(defaults)
        XCTAssertEqual(prompt.engine, .bookGemma)
        XCTAssertEqual(prompt.resolved(book: true).engine, .gemma)
        XCTAssertEqual(prompt.resolved(book: false).engine, .plamo)
        defaults.set("plamo", forKey: ReadingPrompt.engineKey)
        XCTAssertEqual(ReadingPrompt.current(defaults).resolved(book: true).engine, .plamo)
        defaults.set("gemma", forKey: ReadingPrompt.engineKey)
        XCTAssertEqual(ReadingPrompt.current(defaults).resolved(book: false).engine, .gemma)
    }

    /// Note 1025: few-shot pairs and the rulebook are data; DEA slang.
    func testNote1025DataFiles() throws {
        let data = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("data")
        let pairs = PlamoTranslator.loadFewShot(from: data.appendingPathComponent("fewshot.json"))
        // This count drifted out of sync with the data file before this
        // change (HEAD had 174 JSON objects = 348 messages, not the 328
        // this line asserted — a gap of 10 objects' worth of untracked
        // additions between some earlier addendum and addendum 63/64).
        // Recount directly from the file instead of hand-maintaining a
        // running tally that can silently fall behind again.
        let objectCount = try JSONSerialization.jsonObject(
            with: Data(contentsOf: data.appendingPathComponent("fewshot.json"))) as! [[String: String]]
        XCTAssertEqual(pairs.count, objectCount.count * 2)
        // Addendum 27 tripwire: the subtitle prompt is every pair,
        // templated -- 286 messages measured 4,677 tokens (~16/message).
        // The Plamo server context is 16,384 (PlamoTranslator.start);
        // 800 messages is roughly 13,000 tokens, leaving room for the
        // input line and the reply. If this fires, raise the context
        // there instead of letting subtitles fail silently again.
        XCTAssertLessThanOrEqual(pairs.count, 800)
        XCTAssertEqual(pairs.first?["content"], "Manager: Please, no... don't do this to me!")
        XCTAssertTrue(pairs.contains { $0["content"] == "スキューバ一式、船に置いてきたぜ。いい狩りをな！" })
        XCTAssertTrue(pairs.contains { $0["content"] == "ジェイソン：文句なしだろ。" })
        XCTAssertTrue(pairs.contains { $0["content"] == "ブライアン：やあ……今日の主役は君だな。ルシアだろ？" })
        XCTAssertTrue(pairs.contains { $0["content"] == "ルシア：もうやめて……銀行で待ち合わせして、いい？ハイウェイ沿いにフリーサがあるわ。" })
        XCTAssertEqual(pairs.last?["content"], objectCount.last?["assistant"])
        // The synced copy the app reads is the same file.
        XCTAssertEqual(PlamoTranslator.fewShotExamples, pairs)

        let rules = ReadingRules.load(from: data.appendingPathComponent("reading-rules.txt"))
        XCTAssertEqual(rules.firstPerson, "一人称は、男性と分かる話者のセリフだけ「俺」、それ以外は「私」にする（なるべく省く）。")
        XCTAssertEqual(rules.mildReplacements.count, 14)
        XCTAssertEqual(rules.mouse.map(\.0), ["LMB", "RMB", "MMB"])
        XCTAssertEqual(rules.keyNames, ["Shift", "Ctrl", "Alt", "Tab", "Esc", "Enter", "Space"])
        // The Gemma prompt is byte-for-byte what the code produced before 1025.
        let prompt = ReadingPrompt(atmosphere: "雰囲気", tone: .mild, engine: .gemma)
        let cap = PlamoTranslator.ConditionalSlang(from: "cap", meaning: "嘘", note: "帽子")
        let before = """
        あなたはゲーム画面の英語を日本語に訳す翻訳者です。訳文だけを出力してください。説明・注釈・原文は書かないこと。
        入力の各行を、同じ順で同じ行数の日本語に訳すこと（1行に1行）。
        人名・店名・商品名はカタカナにする。キー表記（[E]、Shift など）は原文のまま残す。
        作品の雰囲気:
        雰囲気
        \(ReadingPrompt.characterLine)
        \(rules.priorities)
        一人称は、男性と分かる話者のセリフだけ「俺」、それ以外は「私」にする（なるべく省く）。
        性器などの直接的な表現は婉曲に言い換える（配信向け）。
        「cap」は文脈に合うときだけ「嘘」の意味（帽子）。
        """ + "\n用語: LMB＝左クリック"
        XCTAssertEqual(prompt.gemmaSystemPrompt(for: "Hold LMB", conditional: [cap], rules: rules), before)
        XCTAssertEqual(ReadingPrompt.applyTone("チンコ", tone: .mild, rules: rules), "アレ")

        let translator = PlamoTranslator(modelURL: URL(fileURLWithPath: "/nonexistent"))
        let found = translator.conditionalSlang(in: "We moving two bricks of Snow, and a brick wall.")
        XCTAssertTrue(found.contains { $0.from == "bricks" })
        XCTAssertTrue(found.contains { $0.from == "Brick" && $0.meaning == "麻薬のブロック（1kg分）" })
        XCTAssertTrue(found.contains { $0.from == "Snow" })
        XCTAssertLessThanOrEqual(translator.conditionalSlang(in: String(repeating: "work girl boy white candy food love ", count: 5)).count, 8)
        // Speed: the ~2,100-entry lookup on a long line.
        let line = "Hey Jason. You good? I saw those assholes come at you outside the store and just wanted to say I'll go on record."
        let start = Date()
        for _ in 0..<200 { _ = translator.conditionalSlang(in: line) }
        XCTAssertLessThan(Date().timeIntervalSince(start) / 200, 0.002)
    }

    /// Note 1035 A1/A3/B8.
    func testNote1035Rules() {
        XCTAssertEqual(AppDelegate.lookupTermForTest(AppDelegate.cleanReadingLine("EXIT ONLY")), "出口専用")
        XCTAssertEqual(AppDelegate.lookupTermForTest(AppDelegate.cleanReadingLine("EXIT")), "閉じる")
        XCTAssertEqual(AppDelegate.lookupTermForTest(AppDelegate.cleanReadingLine("PARK HERE")), "ここに駐車")
        XCTAssertEqual(AppDelegate.lookupTermForTest(AppDelegate.cleanReadingLine("NO PARKING")), "駐車禁止")
        XCTAssertEqual(AppDelegate.lookupTermForTest(AppDelegate.cleanReadingLine("WORK FOR KENTON")), "ケントンの仕事をする")
        XCTAssertEqual(AppDelegate.lookupTermForTest(AppDelegate.cleanReadingLine("DISABLE AUTO DRIVE O")), "自動運転をオフ")
        XCTAssertEqual(AppDelegate.lookupTermForTest(AppDelegate.cleanReadingLine("CARL CHANT")), "カール・チャント")
        XCTAssertEqual(AppDelegate.lookupTermForTest(AppDelegate.cleanReadingLine("South Vice-Dale County")), "サウス・ヴァイスデール郡")
        XCTAssertEqual(AppDelegate.lookupTermForTest("new levels of leonida unlocked"), "レオナイダの新境地、解禁")
        XCTAssertEqual(AppDelegate.lookupTermForTest("WANTED FOR SHITTING EVERYWHERE 'THE SHIT BEAST' 999-BAD-GUYS"),
                       "指名手配：所かまわずクソをした罪で「クソの獣」 999-BAD-GUYS")
        // OCR fixes (data/ocr-fixes.json), whole tokens only.
        XCTAssertEqual(OCRFixes.apply("PSS * Extra", table: ["PSS": "PS+", "NARNING": "WARNING"]), "PS+ * Extra")
        XCTAssertEqual(OCRFixes.apply("NARNING!", table: ["NARNING": "WARNING"]), "WARNING!")
        XCTAssertEqual(OCRFixes.apply("PSSST", table: ["PSS": "PS+"]), "PSSST")
        XCTAssertEqual(AppDelegate.lookupTermForTest(AppDelegate.cleanReadingLine("PSS * Extra")), "PS Plus エクストラ")
        XCTAssertEqual(AppDelegate.cleanReadingLine("NARNING"), "WARNING")
        // B8: the 07:48 sign screen is not a message screen; phone threads still are.
        XCTAssertEqual(AppDelegate.readingLayoutKind(["NARNING\nPARK HERE® DO NOT", "NO\nSMOKING"]), .panelAndChips)
        XCTAssertEqual(AppDelegate.readingLayoutKind(["Donnie\nWe hate it.", "Cal\nKeep it down."]), .messagesPanel)
        // A2: normalization for the subtitle cache.
        XCTAssertEqual(SubtitleTranslationCache.key("Cal: So, uh -- why?"), SubtitleTranslationCache.key("cal so uh why"))
    }

    /// Note 1113: youth and gang slang.
    func testNote1113YouthAndGangSlang() {
        let translator = PlamoTranslator(modelURL: URL(fileURLWithPath: "/nonexistent"))
        XCTAssertEqual(translator.normalizeSlang("Bro got the rizz, icl."), "Bro got the charm, I can't lie.")
        XCTAssertEqual(translator.normalizeSlang("bffr"), "be for real")
        let found = translator.conditionalSlang(in: "He packing a gat in the hood, that fit is fire")
        XCTAssertTrue(found.contains { $0.from == "packing" && $0.meaning == "銃を持っている" })
        XCTAssertTrue(found.contains { $0.from == "hood" })
        let fire = translator.conditionalSlang(in: "fire").first
        XCTAssertTrue(fire?.note.contains("若者言葉では「最高・イケてる」") ?? false)
        // One- and two-letter forms are not taken (L, W, OG would match everywhere).
        XCTAssertTrue(translator.conditionalSlang(in: "W L OG").isEmpty)
        // Ordinary text is left alone.
        XCTAssertEqual(translator.normalizeSlang("The baddie is in the house."), "The baddie is in the house.")
    }

    /// Note 2352: control window, prompts, prices, scraps, controls, chips.
    func testNote2352Rules() {
        // P0-1: a saved frame taller than the screen is brought inside it.
        let visible = NSRect(x: 0, y: 25, width: 1440, height: 875)
        let f = AppDelegate.clampedFrame(NSRect(x: 100, y: -200, width: 520, height: 1400), to: visible)
        XCTAssertTrue(visible.contains(f))
        XCTAssertEqual(f.height, 875)
        // P0-6: button prompts anywhere; navigation is not a prompt.
        XCTAssertEqual(AppDelegate.buttonPromptAction("A CLOSE", standalone: true), "CLOSE")
        XCTAssertEqual(AppDelegate.buttonPromptAction("□ STOW BAG", standalone: false), "STOW BAG")
        XCTAssertEqual(AppDelegate.buttonPromptAction("STOW BAG", standalone: true), "STOW BAG")
        XCTAssertNil(AppDelegate.buttonPromptAction("SEND ×", standalone: true))
        XCTAssertNil(AppDelegate.buttonPromptAction("SCROLL B", standalone: true))
        XCTAssertNil(AppDelegate.buttonPromptAction("Close the door now please", standalone: true))
        XCTAssertNil(AppDelegate.buttonPromptAction("TAKE STASH BAG ($8,240) AND MORE", standalone: false))
        // P1-9: priced labels, demand, lockup.
        XCTAssertEqual(AppDelegate.lookupTermForTest("STOW STASH BAG ($1,280)"), "スタッシュバッグをしまう ($1,280)")
        XCTAssertEqual(AppDelegate.lookupTermForTest("TAKE STASH BAG ($8,240)"), "スタッシュバッグを取る ($8,240)")
        XCTAssertEqual(AppDelegate.lookupTermForTest("$1,280 VERY LOW"), "$1,280 需要：非常に低い")
        XCTAssertEqual(AppDelegate.lookupTermForTest("VERY LOW"), "需要：非常に低い")
        XCTAssertEqual(AppDelegate.lookupTermForTest("Brian's lockup"), "ブライアンの保管庫")
        XCTAssertTrue(PlamoTranslator.fewShotExamples.contains { $0["content"] == "よう、ジェイソン！調子はどうだ？" })
        // P1-7: scraps out, real lines in.
        XCTAssertTrue(AppDelegate.isReadingScrap("my rum i..."))
        XCTAssertTrue(AppDelegate.isReadingScrap("Cal up the kusty wnen sne's out."))
        XCTAssertTrue(AppDelegate.isReadingScrap("( lai) 123 km"))
        XCTAssertTrue(AppDelegate.isReadingScrap("cottoniou"))
        XCTAssertFalse(AppDelegate.isReadingScrap("Don't clog the toilet"))
        XCTAssertFalse(AppDelegate.isReadingScrap("We finna slide on them tonight"))
        XCTAssertFalse(AppDelegate.isReadingScrap("I know her name bro! Yo, is just reading about it! Leonida Governor...", phone: true))
        XCTAssertTrue(AppDelegate.isReadingScrap("I know her name bro! Yo, is just reading about it! Leonida Governor..."))
        XCTAssertTrue(AppDelegate.isCutPreviewLine("my rum i..."))
        XCTAssertFalse(AppDelegate.isCutPreviewLine("Jason: Not goin'... anywhere..."))
        // P1-8: controls are not read.
        XCTAssertTrue(AppDelegate.isControlLabelBlock("SCROLL B"))
        XCTAssertTrue(AppDelegate.isControlLabelBlock("SEND ×\nBACK O"))
        XCTAssertTrue(AppDelegate.isControlLabelBlock("SET DESTINATION ×"))
        XCTAssertFalse(AppDelegate.isControlLabelBlock("New messages"))
        // Top-priority live fix: "SELECT ×" alone (the bottom-right tab
        // selector, session CF4799BC) is a real prompt (buttonPromptAction
        // already treats SELECT+glyph as one, addendum 8/9), not menu-
        // traversal chrome, so it must survive into readableBlocks --
        // while menuScreenActive starves the instruction-chip path
        // (addendum 21), this is the only path left to translate it.
        XCTAssertFalse(AppDelegate.isControlLabelBlock("SELECT ×"))
        XCTAssertEqual(AppDelegate.readableBlocks([
            ScreenOCR.Block(text: "SELECT ×", bounds: CGRect(x: 0.9, y: 0.9, width: 0.05, height: 0.02))])
            .map(\.text), ["SELECT ×"])
        let readable = AppDelegate.readableBlocks([
            ScreenOCR.Block(text: "SCROLL B", bounds: CGRect(x: 0.9, y: 0.1, width: 0.05, height: 0.02)),
            ScreenOCR.Block(text: "Don't clog the toilet", bounds: CGRect(x: 0.4, y: 0.5, width: 0.1, height: 0.02)),
            ScreenOCR.Block(text: "Edge cut line", bounds: CGRect(x: 0.0, y: 0.5, width: 0.1, height: 0.02))])
        XCTAssertEqual(readable.map(\.text), ["Don't clog the toilet"])
        // P0-3: a screen that only grew is the same screen.
        XCTAssertEqual(AppDelegate.containment(["a", "b", "c"], in: ["a", "b", "c", "d", "e"]), 1)
        // P0-4: a chip must touch its text.
        let video = NSRect(x: 0, y: 0, width: 1600, height: 900)
        XCTAssertTrue(ReadingOverlayWindow.isNearForTest(NSRect(x: 106, y: 100, width: 50, height: 20), NSRect(x: 0, y: 100, width: 100, height: 20), video))
        XCTAssertFalse(ReadingOverlayWindow.isNearForTest(NSRect(x: 600, y: 100, width: 50, height: 20), NSRect(x: 0, y: 100, width: 100, height: 20), video))
    }

    /// Addendum 4 (00:32): every line of a prompt stack, no empty lines.
    func testAddendum4Prompts() {
        // TAUNT under TALK: a prompt whether its glyph was read as a symbol or not.
        XCTAssertEqual(AppDelegate.buttonPromptAction("TAUNT ○", standalone: false), "TAUNT")
        XCTAssertEqual(AppDelegate.buttonPromptAction("TAUNT Y", standalone: false), "TAUNT")
        XCTAssertEqual(AppDelegate.buttonPromptAction("TALK 8", standalone: false), "TALK")
        XCTAssertEqual(AppDelegate.buttonPromptAction("TALK &", standalone: false), "TALK")
        XCTAssertEqual(AppDelegate.buttonPromptAction("DECLINE C", standalone: false), "DECLINE")
        // An unknown word next to a real symbol is still a prompt; a name with L2 is not.
        XCTAssertEqual(AppDelegate.buttonPromptAction("SERENADE ×", standalone: false), "SERENADE")
        XCTAssertNil(AppDelegate.buttonPromptAction("MANDY (L2)", standalone: false))
        // Addendum 9: BACK beside a real glyph is a prompt too (the
        // pause menu's bottom-right cluster, user photo 2026-12-02).
        XCTAssertEqual(AppDelegate.buttonPromptAction("BACK ○", standalone: false), "BACK")
        // Addendum 9: dialogue choices are sentences/names with a hint.
        XCTAssertEqual(AppDelegate.dialogueChoiceText("HOW YOU BEEN? ✕"), "HOW YOU BEEN?")
        XCTAssertEqual(AppDelegate.dialogueChoiceText("HOW YOU BEEN? X"), "HOW YOU BEEN?")
        XCTAssertEqual(AppDelegate.dialogueChoiceText("THINK IT'LL SELL? □"), "THINK IT'LL SELL?")
        XCTAssertEqual(AppDelegate.dialogueChoiceText("MS. SHARLEEN L2"), "MS. SHARLEEN")
        XCTAssertNil(AppDelegate.dialogueChoiceText("LEONIDA STRAITS"))
        XCTAssertNil(AppDelegate.dialogueChoiceText("How you been? ✕"))
        // Addendum 8: on the phone, SELECT/EXIT beside real glyphs are prompts.
        XCTAssertEqual(AppDelegate.buttonPromptAction("SELECT ✕", standalone: false), "SELECT")
        XCTAssertEqual(AppDelegate.buttonPromptAction("EXIT ○", standalone: false), "EXIT")
        XCTAssertNil(AppDelegate.buttonPromptAction("SELECT", standalone: false))
        XCTAssertEqual(AppDelegate.promptCore("TALK Y"), "TALK")
        XCTAssertEqual(AppDelegate.promptCore("DECLINE C"), "DECLINE")
        // Prompt words fixed in the dictionary.
        XCTAssertEqual(AppDelegate.lookupTermForTest("TAUNT"), "挑発する")
        XCTAssertEqual(AppDelegate.lookupTermForTest("DROP"), "落とす")
        XCTAssertEqual(AppDelegate.lookupTermForTest("LOOT"), "奪う")
        XCTAssertEqual(AppDelegate.lookupTermForTest("PICK UP"), "拾う")
        XCTAssertEqual(AppDelegate.lookupTermForTest("TALK"), "トーク")
        XCTAssertEqual(AppDelegate.lookupTermForTest("DECLINE"), "断る")
        XCTAssertEqual(AppDelegate.lookupTermForTest("PUT DOWN"), "置く")
        XCTAssertEqual(AppDelegate.lookupTermForTest("CLOSE"), "閉じる")
    }

    /// Addendum 5 (01:00): training HUD, counters, units, workout prompts.
    func testAddendum5Gameplay() {
        XCTAssertTrue(AppDelegate.isCounterLine("REPS 1/3"))
        XCTAssertTrue(AppDelegate.isCounterLine("REPS"))
        XCTAssertTrue(AppDelegate.isCounterLine("+1 rep ++"))
        XCTAssertFalse(AppDelegate.isCounterLine("Report to the gym"))
        // The 00:58 training frame (as the OCR read it) is gameplay; a pause menu is not.
        let training = ["1.41 km", "REPS", "+1 rep ++ gr", "LOWER 12) 12)", "PUT DOWN O"]
            .map { ScreenOCR.Block(text: $0, bounds: .zero) }
        XCTAssertTrue(AppDelegate.isGameplayScreen(training))
        let pause = ["MAP", "BRIEF", "STATS", "SETTINGS", "PHOTO STUDIO", "Help"].map { ScreenOCR.Block(text: $0, bounds: .zero) }
        XCTAssertFalse(AppDelegate.isGameplayScreen(pause))
        XCTAssertEqual(AppDelegate.buttonPromptAction("LOWER 12) 12)", standalone: false), "LOWER")
        XCTAssertEqual(AppDelegate.buttonPromptAction("LIFT • ®", standalone: false), "LIFT")
        XCTAssertEqual(AppDelegate.cleanReadingLine("1.41 km"), "1.41 km")
        XCTAssertEqual(AppDelegate.lookupTermForTest("LOWER"), "下ろす")
        XCTAssertEqual(AppDelegate.lookupTermForTest("RELEASE"), "離す")
        XCTAssertEqual(AppDelegate.lookupTermForTest("LIFT"), "持ち上げる")
        XCTAssertEqual(AppDelegate.lookupTermForTest("GET UP"), "起き上がる")
        XCTAssertEqual(AppDelegate.lookupTermForTest("PULL-UPS"), "懸垂")
        XCTAssertTrue(AppDelegate.isReadingScrap("REPS 2/3"))
    }

    /// Addendum 6 (01:04): the phone's messages split the same way each time.
    func testAddendum6PhoneMessages() {
        // Andy's message as lines: the heading stays apart, the fragment joins.
        let lines = [
            ScreenOCR.Block(text: "New message", bounds: CGRect(x: 0.40, y: 0.60, width: 0.10, height: 0.025)),
            ScreenOCR.Block(text: "hey it's andy. just ask for", bounds: CGRect(x: 0.40, y: 0.565, width: 0.16, height: 0.025)),
            ScreenOCR.Block(text: "me when u get here and", bounds: CGRect(x: 0.40, y: 0.532, width: 0.16, height: 0.025)),
            ScreenOCR.Block(text: "we'll grab the clothes from", bounds: CGRect(x: 0.40, y: 0.499, width: 0.16, height: 0.025)),
            ScreenOCR.Block(text: "my car.", bounds: CGRect(x: 0.40, y: 0.466, width: 0.05, height: 0.025)),
        ]
        let messages = AppDelegate.phoneBlocks(lines).map(\.text)
        XCTAssertEqual(messages, ["New message",
                                  "hey it's andy. just ask for\nme when u get here and\nwe'll grab the clothes from\nmy car."])
        // The fragment "my car." alone, a little further down, still joins its message.
        let gapped = AppDelegate.phoneBlocks([
            ScreenOCR.Block(text: "we'll grab the clothes from", bounds: CGRect(x: 0.40, y: 0.50, width: 0.16, height: 0.025)),
            ScreenOCR.Block(text: "my car.", bounds: CGRect(x: 0.40, y: 0.455, width: 0.05, height: 0.025))])
        XCTAssertEqual(gapped.count, 1)
        XCTAssertEqual(AppDelegate.lookupTermForTest("A Messages encrypted"), "メッセージは暗号化されています")
        XCTAssertEqual(AppDelegate.lookupTermForTest("& Messages encrypted"), "メッセージは暗号化されています")
    }

    /// Addendum 6: a message read slightly differently keeps its memory.
    func testPhoneMemoryMatching() {
        let memory = ["hey it s andy just ask for me when u get here and", "we ll grab the clothes from my car", "manatee s rest"]
        XCTAssertEqual(AppDelegate.matchMemoryKey("cy is andy just ask for me when u get here and", in: memory), memory[0])
        XCTAssertEqual(AppDelegate.matchMemoryKey("hey it's andy. just ask for me wh", in: memory), memory[0])
        XCTAssertEqual(AppDelegate.matchMemoryKey("do the clothes from my car", in: memory), memory[1])
        XCTAssertNil(AppDelegate.matchMemoryKey("see you at the gym tomorrow", in: memory))
        XCTAssertTrue(AppDelegate.overlapsVertically(CGRect(x: 0.4, y: 0.5, width: 0.2, height: 0.06),
                                                     CGRect(x: 0.42, y: 0.52, width: 0.05, height: 0.025)))
        XCTAssertFalse(AppDelegate.overlapsVertically(CGRect(x: 0.4, y: 0.5, width: 0.2, height: 0.06),
                                                      CGRect(x: 0.42, y: 0.40, width: 0.05, height: 0.025)))
    }

    /// Display-lane addendum (2027-01-02): a short, distinct new bubble
    /// that vertically overlaps an already-known one must not be treated
    /// as a fragment of it just because it has fewer words — it needs to
    /// actually share most of its words with the known message. A real
    /// OCR-split fragment ("my car." of "...we'll grab the clothes from
    /// my car.") still qualifies; an unrelated short reply ("sure thing")
    /// does not, even though both satisfy the old word-count-only bound.
    func testPhoneAdoptionRequiresWordOverlapNotJustWordCount() {
        let known = "we ll grab the clothes from my car"
        XCTAssertTrue(AppDelegate.isPhoneFragment("my car.", ofKnown: known))
        XCTAssertTrue(AppDelegate.isPhoneFragment("grab the clothes", ofKnown: known))
        XCTAssertFalse(AppDelegate.isPhoneFragment("sure thing", ofKnown: known))
        XCTAssertFalse(AppDelegate.isPhoneFragment("see you later", ofKnown: known))
        // Still respects the original addendum 26 bound: more words than
        // the known message is never a fragment of it, even with overlap.
        XCTAssertFalse(AppDelegate.isPhoneFragment("we ll grab the clothes from my car today for sure",
                                                    ofKnown: known))
    }

    /// Addendum 7.
    func testAddendum7() {
        // Item 1: the plate above the English, and at least 2.5 s on screen.
        XCTAssertGreaterThan(OverlayWindow.plateBottom(subtitleTop: 0.12, height: 1080), 0.12 * 1080)
        XCTAssertEqual(DisplaySettings.minimumHold(for: "はい", factor: 1), 2.5)
        XCTAssertGreaterThan(DisplaySettings.minimumHold(for: String(repeating: "あ", count: 40), factor: 1), 2.5)
        // Item 2: sound descriptions and credits are not subtitles.
        XCTAssertTrue(AppDelegate.isSoundDescription("[♪ Had a Dad - Jane's Addiction ♪]"))
        XCTAssertTrue(AppDelegate.isSoundDescription("♪ Had a Dad - Jane's Addiction"))
        XCTAssertTrue(AppDelegate.isSoundDescription("[music ends"))
        XCTAssertTrue(AppDelegate.isSoundDescription("urinating"))
        XCTAssertFalse(AppDelegate.isSoundDescription("Cal: Music ends when the cops show up."))
        XCTAssertTrue(AppDelegate.isCreditLine("Based on an original idea by"))
        XCTAssertTrue(AppDelegate.isCreditLine("Directed by Johannes Zuch"))
        let credits = AppDelegate.stripSubtitleNoise("Based on an original idea by\nJOHANNES ZUCH")
        XCTAssertTrue(credits.kept.isEmpty)
        let speech = AppDelegate.stripSubtitleNoise("Jason: [sighs] Let's go.\n[♪ music ♪]")
        XCTAssertEqual(speech.kept, ["Jason: Let's go."])
        // Item 3: English left in the Japanese is caught; names and keys are not.
        XCTAssertEqual(PlamoTranslator.leftoverEnglish(input: "starting all the paperwork", output: "手続きを全部 starting されてるのよ"), ["starting"])
        XCTAssertTrue(PlamoTranslator.leftoverEnglish(input: "Meet Brian at Shift", output: "Brian に Shift で会え").isEmpty)
        XCTAssertEqual(PlamoTranslator.fixKnownSpeakers(source: "Brian: You got your gun on you?", output: "ジェイソン：銃を持ってるのか？"),
                       "ブライアン：銃を持ってるのか？")
        XCTAssertEqual(PlamoTranslator.speakerOf("Brian: Do what now?"), "Brian")
        XCTAssertNil(PlamoTranslator.speakerOf("and then one day"))
        XCTAssertTrue(PlamoTranslator.nearlySame("ブライアン：ああ、もちろんだ。", "ブライアン：ああ、もちろんだ！"))
        // Item 4: the priorities are in the rulebook and the reading context.
        XCTAssertTrue(ReadingRules.current.priorities.contains("辞書"))
        XCTAssertEqual(AppDelegate.lookupTermForTest("Poverty Flippers"), "ポバティ・フリッパーズ")
    }

    /// Addendum 10 (2026-12-02 (Wed) evening): the phone display.
    func testAddendum10Phone() {
        // Separator and contact-header shapes.
        XCTAssertTrue(AppDelegate.isPhoneSeparator("New message"))
        XCTAssertTrue(AppDelegate.isPhoneSeparator("New message:"))
        XCTAssertFalse(AppDelegate.isPhoneSeparator("A new message from Cal"))
        XCTAssertTrue(AppDelegate.isContactHeaderLine("Lucia (Yolanda phone)"))
        XCTAssertTrue(AppDelegate.isContactHeaderLine("Mandy"))
        XCTAssertFalse(AppDelegate.isContactHeaderLine("Jason called me"))
        XCTAssertFalse(AppDelegate.isContactHeaderLine("Outside living better than"))
        XCTAssertFalse(AppDelegate.isContactHeaderLine("PERSON unlike you. Just"))
        // A contact header glued to a message splits off as its own block.
        let glued = AppDelegate.phoneBlocks([
            ScreenOCR.Block(text: "Lucia (Yolanda phone)\nOutside living better than\nmost people I know",
                            bounds: CGRect(x: 0.40, y: 0.55, width: 0.16, height: 0.075))])
        XCTAssertEqual(glued.map(\.text), ["Lucia (Yolanda phone)",
                                           "Outside living better than\nmost people I know"])
        // A separator line inside a message block is removed.
        let withSeparator = AppDelegate.phoneBlocks([
            ScreenOCR.Block(text: "New message\nMe again. Can't wait to get\ntf out of here!!!",
                            bounds: CGRect(x: 0.40, y: 0.45, width: 0.16, height: 0.075))])
        XCTAssertEqual(withSeparator.map(\.text), ["Me again. Can't wait to get\ntf out of here!!!"])
        // A bubble cut in two that resumes in emphasis caps is one
        // bubble again (Mandy, live 2026-12-02 (Wed)).
        let cut = AppDelegate.phoneBlocks([
            ScreenOCR.Block(text: "You think you're a nice guy\nbecause you do the bare\nminimum but you're actually\nan insecure evil weirdo. If\nyou weren't such a loser I'd\ncut all your fingers off so\nI'm a GOOD",
                            bounds: CGRect(x: 0.40, y: 0.42, width: 0.16, height: 0.20)),
            ScreenOCR.Block(text: "PERSON unlike you. Just\nlet it go. You already lost\nme",
                            bounds: CGRect(x: 0.40, y: 0.345, width: 0.16, height: 0.07))])
        XCTAssertEqual(cut.count, 1)
        XCTAssertTrue(cut[0].text.contains("PERSON unlike you."))
        XCTAssertTrue(cut[0].text.hasSuffix("me"))
        // Two real bubbles a full line apart stay two.
        let two = AppDelegate.phoneBlocks([
            ScreenOCR.Block(text: "See you at the gym",
                            bounds: CGRect(x: 0.40, y: 0.55, width: 0.16, height: 0.025)),
            ScreenOCR.Block(text: "Bring the thing tomorrow morning",
                            bounds: CGRect(x: 0.40, y: 0.475, width: 0.16, height: 0.025))])
        XCTAssertEqual(two.count, 2)
        // Translation residue: a trailing source scrap is dropped;
        // a clean translation is untouched.
        XCTAssertEqual(AppDelegate.cleanReadingTranslation("お前とは違う人間だ。もういい。\nme"),
                       "お前とは違う人間だ。もういい。")
        XCTAssertEqual(AppDelegate.cleanReadingTranslation("ピニャ・コラーダ ($14)"), "ピニャ・コラーダ ($14)")
        XCTAssertEqual(AppDelegate.cleanReadingTranslation("了解。"), "了解。")
    }

    // Addendum 11 (2026-12-02 (Wed)): icon OCR noise on prompt
    // lines, and the prompt shape that must survive the subtitle
    // exclusion even when the dialogue shares its words.
    func testAddendum11Prompts() {
        XCTAssertEqual(AppDelegate.promptCore("KF* KENTON"), "KENTON")
        XCTAssertEqual(AppDelegate.promptCore("L TREASURE HUNTING"), "TREASURE HUNTING")
        XCTAssertEqual(AppDelegate.promptCore("TREASURE HUNTING"), "TREASURE HUNTING")
        XCTAssertEqual(AppDelegate.promptCore("SELL"), "SELL")
        XCTAssertTrue(AppDelegate.isPromptShaped("L TREASURE HUNTING"))
        XCTAssertTrue(AppDelegate.isPromptShaped("SELL\nL TREASURE HUNTING"))
        XCTAssertTrue(AppDelegate.isPromptShaped("KF* KENTON\nSELL"))
        XCTAssertFalse(AppDelegate.isPromptShaped("Kenton: Get to it, eh? All the riches of the world"))
        XCTAssertFalse(AppDelegate.isPromptShaped("Jason: Can't be mad at that."))
    }

    // Addendum 15 (2026-12-02 (Wed)): a sentence tail that looks
    // like a name ("Kenny.") stays with its bubble — inside one
    // OCR block and across two (recording 214221, Brian's message:
    // the tail was exiled to the side panel as 「ケニー。」).
    func testAddendum15PhoneTail() {
        let inOne = AppDelegate.phoneBlocks([
            ScreenOCR.Block(text: "One more thing, left your\npay for those packages and\nthat Mandy and Arnold\nbusiness in your mailbox.\nLmk how it goes with\nKenny.",
                            bounds: CGRect(x: 0.40, y: 0.42, width: 0.16, height: 0.15))])
        XCTAssertEqual(inOne.count, 1)
        XCTAssertTrue(inOne[0].text.hasSuffix("Kenny."))
        let inTwo = AppDelegate.phoneBlocks([
            ScreenOCR.Block(text: "One more thing, left your\npay for those packages and\nthat Mandy and Arnold\nbusiness in your mailbox.\nLmk how it goes with",
                            bounds: CGRect(x: 0.40, y: 0.42, width: 0.16, height: 0.125)),
            ScreenOCR.Block(text: "Kenny.",
                            bounds: CGRect(x: 0.40, y: 0.402, width: 0.16, height: 0.0125))])
        XCTAssertEqual(inTwo.count, 1)
        XCTAssertTrue(inTwo[0].text.hasSuffix("Kenny."))
        // A real name heading still splits a message block.
        let list = AppDelegate.phoneBlocks([
            ScreenOCR.Block(text: "First line of a long\nmessage that keeps going\nBrian\nSecond message starts",
                            bounds: CGRect(x: 0.40, y: 0.42, width: 0.16, height: 0.10))])
        XCTAssertEqual(list.count, 2)
    }

    // Addendum 16 (2026-12-02 (Wed)): letter+digit scraps off
    // plates and textures are OCR noise, not reading blocks.
    func testAddendum16NoiseBlocks() {
        XCTAssertTrue(AppDelegate.isNoiseBlock("DIT1&NOT"))
        XCTAssertTrue(AppDelegate.isNoiseBlock("NO71-"))
        XCTAssertTrue(AppDelegate.isNoiseBlock("DADR. E7K"))
        XCTAssertFalse(AppDelegate.isNoiseBlock("WASH HANDS"))
        XCTAssertFalse(AppDelegate.isNoiseBlock("COMING HOME"))
        XCTAssertFalse(AppDelegate.isNoiseBlock("CHAPTER 1"))
        XCTAssertFalse(AppDelegate.isNoiseBlock("SPEED 1/2/3 L2 R2"))
        XCTAssertFalse(AppDelegate.isNoiseBlock("ELITE"))
        XCTAssertFalse(AppDelegate.isNoiseBlock("CHAPTER 1\nCOMING HOME"))
    }

    // Addendum 19 (2026-12-02 (Wed)): the floating message card from
    // the bar cutscene (recording 215935) — a known character's name
    // over a sentence, mid-screen — is detected; signage, strangers
    // and the subtitle band are not.
    func testAddendum23PhoneListHeadings() {
        // The message list's section headings are separators:
        // glued onto a row they were translated as part of it and
        // the plate came out as 「メッセージ：…」 (addendum 23).
        XCTAssertTrue(AppDelegate.isPhoneSeparator("Messages"))
        XCTAssertTrue(AppDelegate.isPhoneSeparator("Suggested"))
        XCTAssertFalse(AppDelegate.isPhoneSeparator("Messages from Cal"))
        // A list row block loses its heading line and keeps
        // name + preview together for its plate.
        let rows = AppDelegate.phoneBlocks([
            ScreenOCR.Block(text: "Suggested\nLucia\nTired af, literally just h...",
                            bounds: CGRect(x: 0.36, y: 0.62, width: 0.26, height: 0.09)),
            ScreenOCR.Block(text: "Messages\nRusty Anchor\nGot it. Won't happen a...",
                            bounds: CGRect(x: 0.36, y: 0.50, width: 0.26, height: 0.09))]).map(\.text)
        XCTAssertFalse(rows.contains { $0.contains("Suggested") })
        XCTAssertFalse(rows.contains { $0.contains("Messages") })
        XCTAssertTrue(rows.contains { $0.contains("Lucia") && $0.contains("Tired af") })
        XCTAssertTrue(rows.contains { $0.contains("Rusty Anchor") && $0.contains("Got it") })
    }

    func testAddendum19MessageCard() {
        let card = AppDelegate.messageCardBlocks([
            ScreenOCR.Block(text: "Lucia\nHey babe! This my new number\n– Lucia Caminos.",
                            bounds: CGRect(x: 0.36, y: 0.44, width: 0.28, height: 0.12))])
        XCTAssertEqual(card.count, 2)
        XCTAssertEqual(card[0].text, "Lucia")
        XCTAssertEqual(card[1].text, "Hey babe! This my new number")
        // Two-block form: the name stands alone over the body.
        let split = AppDelegate.messageCardBlocks([
            ScreenOCR.Block(text: "Lucia",
                            bounds: CGRect(x: 0.37, y: 0.545, width: 0.10, height: 0.03)),
            ScreenOCR.Block(text: "Hey babe! This my new number",
                            bounds: CGRect(x: 0.36, y: 0.47, width: 0.28, height: 0.06))])
        XCTAssertEqual(split.count, 2)
        XCTAssertEqual(split[1].text, "Hey babe! This my new number")
        // An unknown name is not a card.
        XCTAssertTrue(AppDelegate.messageCardBlocks([
            ScreenOCR.Block(text: "Stranger\nHey babe! This my new number",
                            bounds: CGRect(x: 0.36, y: 0.44, width: 0.28, height: 0.12))]).isEmpty)
        // Bar signage with a sentence under it is not a card.
        XCTAssertTrue(AppDelegate.messageCardBlocks([
            ScreenOCR.Block(text: "RUSTY ANCHOR\nCold beer here tonight",
                            bounds: CGRect(x: 0.36, y: 0.44, width: 0.28, height: 0.12))]).isEmpty)
        // The same shape down in the subtitle band is dialogue's job.
        XCTAssertTrue(AppDelegate.messageCardBlocks([
            ScreenOCR.Block(text: "Lucia\nHey babe! This my new number",
                            bounds: CGRect(x: 0.36, y: 0.05, width: 0.28, height: 0.12))]).isEmpty)
        // A two-word body is not a message.
        XCTAssertTrue(AppDelegate.messageCardBlocks([
            ScreenOCR.Block(text: "Lucia\nHey babe!",
                            bounds: CGRect(x: 0.36, y: 0.44, width: 0.28, height: 0.08))]).isEmpty)
    }

    // Addendum 37: weapon-wheel labels are not reading material, and a
    // reading translation never gains a speaker prefix.
    func testAddendum37WeaponWheelAndSpeakerEcho() {
        XCTAssertTrue(AppDelegate.isWeaponWheelBlock("HUNTING KNIFE\nMELEE"))
        XCTAssertTrue(AppDelegate.isWeaponWheelBlock("Pistol\nPISTOL"))
        XCTAssertFalse(AppDelegate.isWeaponWheelBlock("MELEE"))
        XCTAssertFalse(AppDelegate.isWeaponWheelBlock("Melee weapons\nSee the shop"))
        let kept = AppDelegate.readableBlocks([
            ScreenOCR.Block(text: "HUNTING KNIFE\nMELEE",
                            bounds: CGRect(x: 0.44, y: 0.44, width: 0.12, height: 0.06)),
            ScreenOCR.Block(text: "Vertical Look Sensitivity",
                            bounds: CGRect(x: 0.05, y: 0.60, width: 0.20, height: 0.03)),
        ]).map(\.text)
        XCTAssertEqual(kept, ["Vertical Look Sensitivity"])
        XCTAssertEqual(AppDelegate.stripSpeakerEcho("ルシア：おはよう。", source: "Vertical Look Sensitivity"),
                       "おはよう。")
        XCTAssertEqual(AppDelegate.stripSpeakerEcho("ジェイソン：おはよう。", source: "Jason: Morning."),
                       "ジェイソン：おはよう。")
        XCTAssertEqual(AppDelegate.stripSpeakerEcho("縦方向視点感度", source: "Vertical Look Sensitivity"),
                       "縦方向視点感度")
    }

    /// Addendum 68: an instruction/gameplay prompt chip (e.g. a context
    /// interact prompt riding a moving NPC or vehicle) kept the SAME text
    /// every scan but the display never moved with it — unlike the phone
    /// (addendum 10) and menu cover plates (addendum 65), which both
    /// redraw at the candidate's current bounds once it drifts past the
    /// same 0.012/0.02 tolerance.
    func testAddendum67InstructionPromptDrift() {
        let shown = [(source: "Enter Vehicle", translation: "乗る",
                      bounds: CGRect(x: 0.40, y: 0.50, width: 0.10, height: 0.03))]
        // OCR jitter well under the tolerance: not drift.
        let jittered = [(text: "Enter Vehicle",
                         bounds: CGRect(x: 0.401, y: 0.501, width: 0.101, height: 0.03))]
        let stillCase = AppDelegate.refreshedInstructionBlocks(shown: shown, candidates: jittered)
        XCTAssertFalse(stillCase.drifted)

        // The prompt moved with its target well past the tolerance.
        let moved = [(text: "Enter Vehicle",
                     bounds: CGRect(x: 0.58, y: 0.50, width: 0.10, height: 0.03))]
        let driftedCase = AppDelegate.refreshedInstructionBlocks(shown: shown, candidates: moved)
        XCTAssertTrue(driftedCase.drifted)
        XCTAssertEqual(driftedCase.blocks.map(\.bounds), moved.map(\.bounds))
        // The translation is reused, not recomputed.
        XCTAssertEqual(driftedCase.blocks.map(\.translation), ["乗る"])

        // No matching candidate this scan (a transient OCR miss): the
        // last known bounds are kept rather than the block being dropped.
        let missingCase = AppDelegate.refreshedInstructionBlocks(shown: shown, candidates: [])
        XCTAssertFalse(missingCase.drifted)
        XCTAssertEqual(missingCase.blocks.map(\.bounds), shown.map(\.bounds))
    }

    /// Addendum 75: scanForInstruction's auto-read-empty branch used to
    /// be a hand-duplicated copy of clearReadingDisplay that only reset
    /// two of its stamps (autoReadShownFingerprint, lastAutoReadFingerprint)
    /// plus the two window-shown flags it directly order-ed out — not
    /// readingShownFingerprint, messageCardShownKey, phoneShownKeys, or
    /// phoneShownBounds. A message card or phone plate shown just before
    /// that branch fired could stay stuck behind its own stale
    /// "already shown" key even though the reading display it rode in
    /// on was gone (handleMessageCard's `if key == messageCardShownKey
    /// { return }` fires before any readingOverlayShown check). The
    /// branch now calls clearReadingDisplay directly, so this pins every
    /// stamp that function must keep resetting together.
    func testAddendum75ClearReadingDisplayResetsAllStamps() throws {
        let app = AppDelegate()
        app.logger = try DiagnosticLogger()
        defer { try? FileManager.default.removeItem(at: app.logger.url) }

        app.readingShownFingerprint = "fingerprint"
        app.autoReadShownFingerprint = "auto-fingerprint"
        app.messageCardShownKey = "card-key"
        app.messageCardShownResults = [(source: "Donnie", translation: "ドニー",
                                        bounds: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.05))]
        app.phoneShownKeys = ["phone-key"]
        app.phoneShownBounds = ["phone-key": CGRect(x: 0, y: 0, width: 1, height: 1)]
        app.readingPanelAutoShown = true
        app.readingOverlayShown = true
        app.autoReadOverlayShown = true
        app.lastAutoReadFingerprint = "last-fingerprint"
        // Speed pass (2027-01-02): phoneDriftStreak is a new stamp on the
        // same "must not survive a clear" footgun class this test already
        // guards -- a stale streak surviving a clear could make the very
        // next phone display wait out a spurious extra drift-confirm tick
        // it shouldn't need.
        app.phoneDriftStreak = 2

        app.clearReadingDisplay(reason: "test")

        XCTAssertEqual(app.readingShownFingerprint, "")
        XCTAssertEqual(app.autoReadShownFingerprint, "")
        XCTAssertEqual(app.messageCardShownKey, "")
        XCTAssertTrue(app.messageCardShownResults.isEmpty)
        XCTAssertTrue(app.phoneShownKeys.isEmpty)
        XCTAssertTrue(app.phoneShownBounds.isEmpty)
        XCTAssertEqual(app.phoneDriftStreak, 0)
        XCTAssertFalse(app.readingPanelAutoShown)
        XCTAssertFalse(app.readingOverlayShown)
        XCTAssertFalse(app.autoReadOverlayShown)
        XCTAssertEqual(app.lastAutoReadFingerprint, "")
    }

    /// Display-core Phase 2 slice 4 (docs/display-core-inventory.md §8):
    /// clearReadingDisplay is already the single canonical reset for the
    /// read/menu/phone/book lane's stamps (addendum 75; all 8 call sites
    /// in main.swift already route through it, re-verified this pass with
    /// no hand-duplicated resets found at any site). This slice only adds
    /// the coordinator's generation bookkeeping on top — this pins that
    /// every reading-content slot it is responsible for (gameplayChips,
    /// phonePlates, messageCard, book) advances on a single call. menuCover
    /// is deliberately excluded (see the function's own comment) and
    /// checked here to stay untouched, since this function never resets
    /// menuShownBounds.
    func testDisplayCoreSlice4ClearReadingDisplayAdvancesCoordinatorSlots() throws {
        let app = AppDelegate()
        app.logger = try DiagnosticLogger()
        defer { try? FileManager.default.removeItem(at: app.logger.url) }

        let menuCoverBefore = app.displayCoordinator.state(for: .readingContent(.menuCover)).generation

        app.clearReadingDisplay(reason: "test")

        XCTAssertNotEqual(
            app.displayCoordinator.state(for: .readingContent(.gameplayChips)).generation,
            DisplayGeneration())
        XCTAssertNotEqual(
            app.displayCoordinator.state(for: .readingContent(.phonePlates)).generation,
            DisplayGeneration())
        XCTAssertNotEqual(
            app.displayCoordinator.state(for: .readingContent(.messageCard)).generation,
            DisplayGeneration())
        XCTAssertNotEqual(
            app.displayCoordinator.state(for: .readingContent(.book)).generation,
            DisplayGeneration())
        XCTAssertEqual(
            app.displayCoordinator.state(for: .readingContent(.menuCover)).generation,
            menuCoverBefore)
    }

    /// Display-core Phase 2 slice 3 (docs/display-core-inventory.md §3.3,
    /// §8): a pre-slice-3 audit found the instruction lane's 4 independent
    /// hand-written clear sites (handleInstructionCandidate's empty-
    /// candidate branch, healthTick's TTL, hideAllOverlays, stopInput)
    /// did NOT all reset the same variable set — stopInput never reset
    /// instructionBounds, and hideAllOverlays/healthTick's TTL never
    /// cancelled a running instructionTask. All 4 now call
    /// clearInstructionLane, which this pins to reset every stamp
    /// together, same shape as testAddendum75ClearReadingDisplayResetsAllStamps
    /// above.
    func testDisplayCoreSlice3ClearInstructionLaneResetsAllStamps() throws {
        let app = AppDelegate()
        app.logger = try DiagnosticLogger()
        defer { try? FileManager.default.removeItem(at: app.logger.url) }

        app.instructionOverlayShown = true
        app.instructionShownText = "shown text"
        app.instructionShownResults = [(source: "Talk", translation: "話す",
                                        bounds: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.05))]
        app.instructionBounds = [CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.05)]
        app.instructionCandidateText = "candidate text"
        app.instructionTranslatingText = "translating text"
        app.instructionMissCount = 4
        let requestIDBefore = app.instructionRequestID
        let task = Task<Void, Never> { try? await Task.sleep(nanoseconds: 2_000_000_000) }
        app.instructionTask = task

        app.clearInstructionLane(reason: "test")

        XCTAssertFalse(app.instructionOverlayShown)
        XCTAssertEqual(app.instructionShownText, "")
        XCTAssertTrue(app.instructionShownResults.isEmpty)
        // The gap this slice closed in stopInput: bounds must reset too,
        // or a stale chip-avoidance rectangle outlives the input it came from.
        XCTAssertTrue(app.instructionBounds.isEmpty)
        XCTAssertEqual(app.instructionCandidateText, "")
        XCTAssertEqual(app.instructionTranslatingText, "")
        XCTAssertEqual(app.instructionMissCount, 0)
        XCTAssertNotEqual(app.instructionRequestID, requestIDBefore)
        // The gap this slice closed in hideAllOverlays/healthTick's TTL:
        // an in-flight translation must actually be cancelled, not just
        // outlive the clear relying on its completion guard to no-op.
        XCTAssertTrue(task.isCancelled)
        XCTAssertNil(app.instructionTask)
    }

    /// Display-core Phase 2 slice 3: calling clearInstructionLane with
    /// nothing currently shown or translating (the common case on every
    /// hideAllOverlays call) must not crash or misbehave — it is the
    /// unconditional call hideAllOverlays now makes every time, not just
    /// when instructionOverlayShown was already true.
    func testDisplayCoreSlice3ClearInstructionLaneIsIdempotentWhenNothingActive() throws {
        let app = AppDelegate()
        app.logger = try DiagnosticLogger()
        defer { try? FileManager.default.removeItem(at: app.logger.url) }

        app.clearInstructionLane(reason: "test")

        XCTAssertFalse(app.instructionOverlayShown)
        XCTAssertEqual(app.instructionShownText, "")
        XCTAssertTrue(app.instructionBounds.isEmpty)
        XCTAssertEqual(app.instructionCandidateText, "")
        XCTAssertNil(app.instructionTask)
    }

    /// Addendum 76 (display-lane audit): handleMessageCard's `if key ==
    /// messageCardShownKey { return }` compared the body key only and
    /// discarded the candidate's current bounds — the same bug class as
    /// addendum 68's instruction-chip fix, just on the message-card path.
    /// A card riding a cutscene camera (its key stable, its header+body
    /// bounds both sliding) never redrew. The fix reuses
    /// `refreshedInstructionBlocks` (already exercised for the
    /// instruction-chip shape above) against the card's header+body pair;
    /// this pins that the same math holds for that two-block shape.
    func testAddendum76MessageCardDriftDetected() throws {
        let shown = [(source: "Donnie", translation: "ドニー",
                      bounds: CGRect(x: 0.10, y: 0.80, width: 0.08, height: 0.03)),
                     (source: "cy is andy just ask for", translation: "手伝って",
                      bounds: CGRect(x: 0.10, y: 0.84, width: 0.30, height: 0.03))]

        // OCR jitter under tolerance: not drift.
        let jittered = [(text: "Donnie", bounds: CGRect(x: 0.101, y: 0.801, width: 0.081, height: 0.03)),
                         (text: "cy is andy just ask for",
                          bounds: CGRect(x: 0.101, y: 0.841, width: 0.301, height: 0.03))]
        XCTAssertFalse(AppDelegate.refreshedInstructionBlocks(shown: shown, candidates: jittered).drifted)

        // The card rode the camera: both blocks moved past the tolerance.
        let moved = [(text: "Donnie", bounds: CGRect(x: 0.25, y: 0.80, width: 0.08, height: 0.03)),
                     (text: "cy is andy just ask for",
                      bounds: CGRect(x: 0.25, y: 0.84, width: 0.30, height: 0.03))]
        let driftedCase = AppDelegate.refreshedInstructionBlocks(shown: shown, candidates: moved)
        XCTAssertTrue(driftedCase.drifted)
        XCTAssertEqual(driftedCase.blocks.map(\.bounds), moved.map(\.bounds))
        XCTAssertEqual(driftedCase.blocks.map(\.translation), ["ドニー", "手伝って"])
    }

    /// 2026-12-28: flush() (cf4b809) finalizes a fast-path candidate
    /// SubtitleChangeDetector is still holding at EOF/stop, but was never
    /// wired into main.swift — a held candidate on the very last frame
    /// before stopInput() was silently discarded. flushDetectorAtStop()
    /// (called from stopInput(), right before detector is replaced) now
    /// calls flush() and logs the result; this pins that a pending
    /// candidate reaches the log with its text intact.
    func testFlushDetectorAtStopLogsPendingFastPathCandidate() throws {
        let app = AppDelegate()
        app.logger = try DiagnosticLogger()
        defer { try? FileManager.default.removeItem(at: app.logger.url) }

        XCTAssertNil(app.detector.observe("Jason: Donnie!", at: 1, confidence: 0.5))

        app.flushDetectorAtStop()

        XCTAssertEqual(try Self.loggedFlushRecords(app).count, 1)
        XCTAssertEqual(try Self.loggedFlushRecords(app).first?["text"] as? String, "Jason: Donnie!")
    }

    /// Boundary: flush() itself returns nil on a second call once the
    /// held candidate is already finalized (SubtitleChangeDetectorTests
    /// pins this on the detector alone); this pins the same at the
    /// integration point so a second stopInput() in a row (or any other
    /// future caller) cannot double-log the same candidate.
    func testFlushDetectorAtStopIsIdempotentOnSecondCall() throws {
        let app = AppDelegate()
        app.logger = try DiagnosticLogger()
        defer { try? FileManager.default.removeItem(at: app.logger.url) }

        XCTAssertNil(app.detector.observe("Jason: Donnie!", at: 1, confidence: 0.5))
        app.flushDetectorAtStop()
        app.flushDetectorAtStop()

        XCTAssertEqual(try Self.loggedFlushRecords(app).count, 1)
    }

    /// Boundary: the common case — stopping with nothing held (the
    /// subtitle already confirmed normally, or none ever shown) — must
    /// not write a log record at all.
    func testFlushDetectorAtStopWithNoPendingCandidateLogsNothing() throws {
        let app = AppDelegate()
        app.logger = try DiagnosticLogger()
        defer { try? FileManager.default.removeItem(at: app.logger.url) }

        app.flushDetectorAtStop()

        XCTAssertEqual(try Self.loggedFlushRecords(app).count, 0)
    }

    private static func loggedFlushRecords(_ app: AppDelegate) throws -> [[String: Any]] {
        app.logger.flush()
        guard let data = try? Data(contentsOf: app.logger.url), !data.isEmpty else { return [] }
        return try data.split(separator: 0x0A).map {
            try JSONSerialization.jsonObject(with: Data($0)) as! [String: Any]
        }.filter { $0["phase"] as? String == "fast_path_flushed_at_stop" }
    }

    /// display-core-inventory.md §9.1 H1: `readingOverlay` and
    /// `instructionOverlay` are two `ReadingOverlayWindow` instances, but
    /// `ReadingLabelsView.mirroredChipRects` used to be a class-level
    /// `static var` both instances' `draw()` wrote into — whichever window
    /// drew most recently won, so `chipRectsForObstacles()` (read only by
    /// the instruction-chip lane, main.swift:4071, to avoid the reading
    /// lane's gameplay chips) could return the instruction lane's own last
    /// chips instead. Boundary: the instruction lane drawing AFTER the
    /// reading lane must not change what `chipRectsForObstacles()` reports.
    func testInstructionLaneDrawDoesNotOverwriteReadingLaneChipRects() throws {
        let frame = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let reading = ReadingOverlayWindow(over: frame)
        let instruction = ReadingOverlayWindow(over: frame, tracksChipObstacles: false)
        let videoSize = CGSize(width: 1920, height: 1080)

        reading.show(blocks: [(source: "ZOOM", translation: "ズーム",
                               bounds: CGRect(x: 0.10, y: 0.10, width: 0.05, height: 0.03))],
                     videoSize: videoSize)
        _ = try XCTUnwrap(reading.snapshotImage())
        let afterReadingDrew = ReadingOverlayWindow.chipRectsForObstacles()
        XCTAssertFalse(afterReadingDrew.isEmpty, "reading lane's own chip should register as an obstacle")

        instruction.show(blocks: [(source: "GO", translation: "行け",
                                   bounds: CGRect(x: 0.70, y: 0.70, width: 0.05, height: 0.03))],
                          videoSize: videoSize)
        _ = try XCTUnwrap(instruction.snapshotImage())

        XCTAssertEqual(ReadingOverlayWindow.chipRectsForObstacles(), afterReadingDrew,
                        "instruction lane's draw must not clobber the reading lane's mirrored chip rects")
    }

    /// Same boundary, the other direction: closing the instruction window
    /// (main.swift's `clearInstructionLane`, among others, calls
    /// `orderOut` on it) must not clear the reading lane's chip rects —
    /// only the reading lane's own `orderOut` may.
    func testInstructionLaneOrderOutDoesNotClearReadingLaneChipRects() throws {
        let frame = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let reading = ReadingOverlayWindow(over: frame)
        let instruction = ReadingOverlayWindow(over: frame, tracksChipObstacles: false)
        let videoSize = CGSize(width: 1920, height: 1080)

        reading.show(blocks: [(source: "ZOOM", translation: "ズーム",
                               bounds: CGRect(x: 0.10, y: 0.10, width: 0.05, height: 0.03))],
                     videoSize: videoSize)
        _ = try XCTUnwrap(reading.snapshotImage())
        let afterReadingDrew = ReadingOverlayWindow.chipRectsForObstacles()
        XCTAssertFalse(afterReadingDrew.isEmpty)

        instruction.orderOut(nil)
        XCTAssertEqual(ReadingOverlayWindow.chipRectsForObstacles(), afterReadingDrew)

        reading.orderOut(nil)
        XCTAssertTrue(ReadingOverlayWindow.chipRectsForObstacles().isEmpty,
                      "the reading lane's own orderOut still clears its chip rects")
    }

    /// §9.1 windowDidMiniaturize fix (main.swift:2503): `show()`/`showPlates()`
    /// on every lane (OverlayWindow.swift:36, ReadingOverlay.swift:81,100)
    /// already no-op while `OverlaySuppression.suppressed` is true — this is
    /// the same mechanism `alignOverlay`'s occlusion branch
    /// (main.swift:7596-7603) relies on to keep overlays from drawing over
    /// other apps while the preview isn't visible. windowDidMiniaturize now
    /// sets the same flag so a prompt scanned while minimized cannot float a
    /// chip independent of the minimized preview. Boundary: a `show()` call
    /// made while suppressed must leave the window's drawn content exactly
    /// as it was, observed via the same chip-rect side effect the two tests
    /// above use (`draw()`'s empty-items branch, ReadingOverlay.swift:240-242,
    /// clears the mirrored rects — so an un-mutated `items` list from a
    /// no-op `show()` forces the rects empty even after a forced redraw).
    func testShowNoOpsWhileOverlaySuppressed() throws {
        let wasSuppressed = OverlaySuppression.suppressed
        defer { OverlaySuppression.suppressed = wasSuppressed }

        let frame = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let reading = ReadingOverlayWindow(over: frame)
        let videoSize = CGSize(width: 1920, height: 1080)
        let block = (source: "ZOOM", translation: "ズーム",
                     bounds: CGRect(x: 0.10, y: 0.10, width: 0.05, height: 0.03))

        OverlaySuppression.suppressed = true
        reading.show(blocks: [block], videoSize: videoSize)
        _ = try XCTUnwrap(reading.snapshotImage())
        XCTAssertTrue(ReadingOverlayWindow.chipRectsForObstacles().isEmpty,
                      "show() while suppressed must not populate the chip")

        OverlaySuppression.suppressed = false
        reading.show(blocks: [block], videoSize: videoSize)
        _ = try XCTUnwrap(reading.snapshotImage())
        XCTAssertFalse(ReadingOverlayWindow.chipRectsForObstacles().isEmpty,
                       "the identical show() call succeeds once unsuppressed, confirming the prior assertion tested suppression and not an unrelated setup gap")
    }

    /// §9.1 diagnostic (display-lane audit, flapping-hypothesis
    /// candidate e, d7019c5): `elapsedOrUnset` is the shared helper
    /// behind the new auto_read_deferred_by_prompt/instruction_skipped_*/
    /// instruction_lane_cleared diagnostic fields on lastSystemScreenAt/
    /// lastPhoneScreenAt. Its only two boundaries are the never-set
    /// sentinel (.distantPast) and an actually-elapsed stamp; a sign
    /// error or an off-by-the-sentinel bug in either would silently
    /// mislabel every one of those log fields.
    func testElapsedOrUnset() {
        let now = Date()
        XCTAssertEqual(AppDelegate.elapsedOrUnset(.distantPast, now: now), -1,
                       "never-set stamp must read as -1, not a huge positive elapsed")
        XCTAssertEqual(AppDelegate.elapsedOrUnset(now, now: now), 0,
                       "a stamp equal to now elapses to exactly 0")
        let fiveAgo = now.addingTimeInterval(-5)
        XCTAssertEqual(AppDelegate.elapsedOrUnset(fiveAgo, now: now), 5, accuracy: 0.001,
                       "a stamp 5s in the past elapses to 5, not -5 or 0")
    }

    /// Phone-news regression (confirmed via live log session-747AE42C:
    /// every phone_elapsed field read -1/distantPast despite 31 confirmed
    /// `display_core_slice7_compare slot=phone existing=true` events in the
    /// same session). `lastPhoneScreenAt`'s only writer used to sit in
    /// maybeAutoRead's non-phone branch (main.swift:~3742, gated on
    /// `screen.phone`) -- unreachable in practice, since the earlier
    /// `if screen.phone, let phoneRect = screen.phoneRect { ...; return }`
    /// branch already exits whenever screen.phone is true, and
    /// applyScreenRules never returns phone: true with a nil phoneRect.
    /// `phoneScreenRecent` was therefore always false, silently defeating
    /// both the addendum 79 follow-up's `|| self.phoneScreenRecent`
    /// fallback (scanForInstruction's own text-only phone guess misses a
    /// news article or Instagram-style comments screen, which carries none
    /// of PhoneCues.isPhone's headings/app-names/send+scroll-or-back cues)
    /// and the addendum 42 exemptions that keep phone screens out of the
    /// subtitle-suppression and dialogue-started auto-read-clear paths.
    /// `noteConfirmedPhoneScreen()` is now the only writer, called from the
    /// branch where screen.phone is independently confirmed true for that
    /// scan; this pins its boundary.
    func testNoteConfirmedPhoneScreenMakesPhoneScreenRecentTrue() {
        let app = AppDelegate()
        XCTAssertFalse(app.phoneScreenRecent,
                       "a never-confirmed phone screen must not read as recent")

        app.noteConfirmedPhoneScreen()
        XCTAssertTrue(app.phoneScreenRecent,
                      "a just-confirmed phone screen must read as recent immediately")

        app.lastPhoneScreenAt = Date().addingTimeInterval(-6)
        XCTAssertFalse(app.phoneScreenRecent,
                       "the latch must expire past the 5s window, same boundary as systemScreenRecent/bookScreenRecent")
    }

    /// Pins the invariant `noteConfirmedPhoneScreen`'s placement (and a
    /// dead direct write at main.swift:~3756, removed alongside this test)
    /// both depend on: `applyScreenRules`'s only `phone: true` return is
    /// always paired with a non-nil `phoneRect`, whether the phone was
    /// found by the image cue (`analysis.phoneRect`) or the text-only cue
    /// (`PhoneCues.isPhone`/`estimatedRect`). If a future change ever broke
    /// this, `maybeAutoRead`'s `if screen.phone, let phoneRect = screen.phoneRect
    /// { ...; return }` branch would stop exiting for every phone screen,
    /// silently reviving the exact dead-code shape a899ac1 already fixed once.
    func testApplyScreenRulesNeverReturnsPhoneTrueWithNilPhoneRect() {
        let column = [ScreenOCR.Block(text: "Messages", bounds: CGRect(x: 0.3, y: 0.8, width: 0.2, height: 0.03)),
                      ScreenOCR.Block(text: "Hey, you coming?", bounds: CGRect(x: 0.32, y: 0.6, width: 0.2, height: 0.03))]

        // Image cue: analysis finds a phone rect itself.
        let imageRect = CGRect(x: 0.25, y: 0.5, width: 0.3, height: 0.4)
        let imageResult = AppDelegate.applyScreenRules(column, analysis: .init(purple: false, phoneRect: imageRect))
        XCTAssertTrue(imageResult.phone, "a block inside the image-detected rect must read as the phone")
        XCTAssertNotNil(imageResult.phoneRect, "phone: true must never ship a nil phoneRect (image cue)")

        // Text cue only: no image rect, but the "Messages" heading and a
        // narrow text column are enough (note 2352 P0-2).
        let textResult = AppDelegate.applyScreenRules(column, analysis: .init(purple: false, phoneRect: nil))
        XCTAssertTrue(textResult.phone, "the Messages heading must read as the phone with no image cue")
        XCTAssertNotNil(textResult.phoneRect, "phone: true must never ship a nil phoneRect (text cue)")
    }

    /// Display-lane audit, 2027-01-02 (Sat) 21:57 JST report ("スマホの翻訳の
    /// 点滅酷い"): live evidence in session-FF0C168A-1F6F-44F9-9451-
    /// EF908ABC85A6.jsonl showed the same 4-block phone_plates content
    /// displayed then `reading_auto_cleared reason=screen_changed` then
    /// redisplayed, 11 times in 31s (12:57:13-12:57:44Z), every
    /// `instruction_skipped_phone phone_elapsed` reading -1 throughout --
    /// the pre-a899ac1 binary installed that day at 12:54 JST never had a
    /// confirmed stamp to read. Traced against current HEAD: `maybeAutoRead`
    /// (main.swift:~3498) and `scanForInstruction` (main.swift:~4186) both
    /// feed the one shared `screenKindTracker`, on different cadences and
    /// different signal quality (image+text vs. text-only); without
    /// a899ac1's `noteConfirmedPhoneScreen()` keeping `phoneScreenRecent`
    /// true, scanForInstruction's own text-only miss (no PhoneCues heading/
    /// app-name/send+scroll-or-back on a news-article-shaped phone screen)
    /// reaches `ScreenKindTracker`'s 2-miss confirm streak and flips
    /// `stable` away from `.phone`, which `revalidateReadingChips`'s phone
    /// branch then reads as "screen changed" and clears a plate whose own
    /// content never moved. This pins that the fix holds across both call
    /// sites together, not just `phoneScreenRecent`'s own boundary (already
    /// covered by `testNoteConfirmedPhoneScreenMakesPhoneScreenRecentTrue`).
    func testConfirmedPhoneScreenSurvivesATextOnlyMissOnTheOtherCallSite() throws {
        let app = AppDelegate()
        app.logger = try DiagnosticLogger()
        defer { try? FileManager.default.removeItem(at: app.logger.url) }

        // maybeAutoRead's own two calls (noteScreenScanForMenu(phone: true)
        // immediately followed by noteConfirmedPhoneScreen(), main.swift:
        // 3498/3518) -- twice, to satisfy ScreenKindTracker's confirmStreak.
        app.noteScreenScanForMenu([], phone: true)
        app.noteConfirmedPhoneScreen()
        app.noteScreenScanForMenu([], phone: true)
        app.noteConfirmedPhoneScreen()

        // A phone plate is now memorized and on screen.
        app.phoneShownKeys = ["contact:news-article"]
        app.readingOverlayShown = true

        // scanForInstruction's own faster, text-only call site, repeated
        // several times with no new confirmation in between -- simulating
        // a news-article/comments phone screen PhoneCues.isPhone misses on
        // its own. It must fall back on phoneScreenRecent, same as the real
        // call site's `PhoneCues.isPhone(blocks) || self.phoneScreenRecent`.
        for _ in 0..<6 {
            app.noteScreenScanForMenu([], phone: PhoneCues.isPhone([]) || app.phoneScreenRecent)
        }

        app.revalidateReadingChips(screenFingerprint: "unrelated-to-this-branch")

        XCTAssertEqual(app.phoneShownKeys, ["contact:news-article"],
                       "a confirmed phone screen must not be cleared by the other call site's text-only miss")
    }

    /// §9.2: boundary for the new book-chunk cross-engine rescue
    /// (`shouldRescueWholeChunkToPlamo`) -- the mirror of the existing
    /// plamo->gemma rescue's own condition, but for a `whole: true`
    /// book/poster chunk whose Gemma-primary attempt (which already tried
    /// an in-call Plamo fallback once, see gatedTranslate's addendum-54
    /// comment) came back empty. Every clause must independently gate the
    /// rescue off, or a book-chunk failure could retry when it shouldn't
    /// (wasting a Plamo round trip) or never retry when it should (the
    /// exact silent-loss gap this rescue closes).
    func testShouldRescueWholeChunkToPlamo() {
        // All four conditions true: the rescue fires.
        XCTAssertTrue(AppDelegate.shouldRescueWholeChunkToPlamo(
            whole: true, resultEmpty: true, engine: .gemma, currentEngine: .bookGemma))
        // Not a whole/merged chunk: the ordinary per-line path already has
        // its own (plamo->gemma) rescue; this one must stay out of its way.
        XCTAssertFalse(AppDelegate.shouldRescueWholeChunkToPlamo(
            whole: false, resultEmpty: true, engine: .gemma, currentEngine: .bookGemma))
        // A non-empty result is a success, not a failure to rescue.
        XCTAssertFalse(AppDelegate.shouldRescueWholeChunkToPlamo(
            whole: true, resultEmpty: false, engine: .gemma, currentEngine: .bookGemma))
        // Already resolved to Plamo: that's the OTHER rescue's territory
        // (prompt.engine == .plamo), not this one's.
        XCTAssertFalse(AppDelegate.shouldRescueWholeChunkToPlamo(
            whole: true, resultEmpty: true, engine: .plamo, currentEngine: .bookGemma))
        // The user's raw setting is Gemma-only: respect that explicit
        // choice and never force a Plamo call, same as the existing
        // rescue's own `ReadingPrompt.current().engine != .plamo` guard
        // respects a Plamo-only setting in the other direction.
        XCTAssertFalse(AppDelegate.shouldRescueWholeChunkToPlamo(
            whole: true, resultEmpty: true, engine: .gemma, currentEngine: .gemma))
    }

    /// Wiring boundary for retryFailed (translateReadingBlock, main.swift
    /// ~5723): once retryFailed is threaded all the way down to
    /// PlamoTranslator.translate's own `retry` parameter (so a remembered
    /// per-line failure can actually be retried -- see
    /// testShouldSkipRecentFailureBoundary), this outer gate is what keeps
    /// a block that already translated fine from being resent just because
    /// the caller asked for a retry. retryFailed must only ever bypass the
    /// cache when the remembered result is empty; a non-empty cached
    /// translation is always reused, retry or not.
    func testShouldUseCachedReadingBlockBoundary() {
        XCTAssertTrue(AppDelegate.shouldUseCachedReadingBlock(retryFailed: false, cachedIsEmpty: false),
                      "no retry, cache has a value: use it")
        XCTAssertTrue(AppDelegate.shouldUseCachedReadingBlock(retryFailed: false, cachedIsEmpty: true),
                      "no retry, cache remembers an empty failure: still use it (no bypass requested)")
        XCTAssertTrue(AppDelegate.shouldUseCachedReadingBlock(retryFailed: true, cachedIsEmpty: false),
                      "retry requested, but the cached value is non-empty: never resend a block that already worked")
        XCTAssertFalse(AppDelegate.shouldUseCachedReadingBlock(retryFailed: true, cachedIsEmpty: true),
                       "retry requested against a remembered empty failure: bypass the cache and retranslate")
    }

    /// Session FF0C168A (2027-01-02, phone mistranslation report): a
    /// handle sharing its OCR line with the start of the actual message
    /// ("@senorita_calientee girl I") used to be passed through whole as
    /// an untranslated "social media handle" token, silently dropping
    /// "girl I" from the translated output. `splitHandlePrefix` carves the
    /// handle off so the trailing words reach the translator.
    func testSplitHandlePrefixDropsNoLongerLoseTrailingWords() {
        let split = AppDelegate.splitHandlePrefix("@senorita_calientee girl I", hasMoreLines: true)
        XCTAssertEqual(split?.prefix, "@senorita_calientee")
        XCTAssertEqual(split?.remainder, "girl I")
    }

    /// A bare handle with no trailing words is not a split candidate
    /// (nothing to recover) regardless of how many lines follow.
    func testSplitHandlePrefixBareHandleStaysNil() {
        XCTAssertNil(AppDelegate.splitHandlePrefix("@senorita_calientee", hasMoreLines: true))
    }

    /// A standalone single-line byline is OCR-split across spaces (note
    /// 0039's "@have a.vice day" is one mangled handle, not a handle plus
    /// a real sentence). With no further lines in the block, this must
    /// not split -- the existing handle-only pass-through keeps showing
    /// it whole.
    func testSplitHandlePrefixStandaloneBylineStaysNil() {
        XCTAssertNil(AppDelegate.splitHandlePrefix("@have a.vice day", hasMoreLines: false))
    }

    /// A line with no "@" prefix at all is never a candidate.
    func testSplitHandlePrefixNonHandleStaysNil() {
        XCTAssertNil(AppDelegate.splitHandlePrefix("dont remember much but I", hasMoreLines: true))
    }

    // MARK: - Speed/display pass (2027-01-02)

    /// Drift guard (same idiom as CaptureSource.ocrPollInterval): this was
    /// 2.0s, which silently capped maybeAutoRead's own inner cadence gate
    /// (the phone's intended 1.0s fast path could never fire faster than
    /// the outer timer tick). Measured live in session-3762CCB0
    /// (2027-01-02): reading_auto_check never fired faster than 2s even
    /// while the phone was up the whole time. 0.5s matches instructionTimer's
    /// own tick rate.
    func testAutoReadTimerIntervalIsHalfSecond() {
        XCTAssertEqual(AppDelegate.autoReadTimerInterval, 0.5)
    }

    /// reconcilePhone's two bounds-drift checks (the 0.012/0.02 exact-match
    /// bar and the 0.03 known-overlap bar) can each independently say
    /// "drifted" on a single noisy OCR bounding box even though the phone
    /// never moved -- live evidence (session-3762CCB0, 2027-01-02):
    /// identical phone_plates content (same blocks/plates/overflow counts)
    /// relaid out and redrawn roughly every 2s for 30+s straight. A single
    /// drifted reading must now hold (not redraw) and only actually redraw
    /// once the drift repeats on the very next scan -- the same 2-confirm
    /// bar ScreenKindTracker already uses elsewhere in this file.
    func testShouldRedrawForPhoneDriftRequiresTwoConsecutiveHits() {
        // Not drifted: never redraws, and always resets the streak, no
        // matter how high it had climbed.
        XCTAssertEqual(AppDelegate.shouldRedrawForPhoneDrift(drifted: false, streak: 0).redraw, false)
        XCTAssertEqual(AppDelegate.shouldRedrawForPhoneDrift(drifted: false, streak: 0).newStreak, 0)
        XCTAssertEqual(AppDelegate.shouldRedrawForPhoneDrift(drifted: false, streak: 5).newStreak, 0)

        // First drifted reading from a clean streak: holds, streak becomes 1.
        let first = AppDelegate.shouldRedrawForPhoneDrift(drifted: true, streak: 0)
        XCTAssertFalse(first.redraw, "a single noisy frame must not force a redraw")
        XCTAssertEqual(first.newStreak, 1)

        // Second drifted reading in a row: redraws, and the streak resets
        // so a third, fourth, ... drifted reading doesn't redraw every
        // single time either -- it has to earn it again.
        let second = AppDelegate.shouldRedrawForPhoneDrift(drifted: true, streak: first.newStreak)
        XCTAssertTrue(second.redraw, "two drifted readings in a row should actually correct the display")
        XCTAssertEqual(second.newStreak, 0)
    }

    /// Extracted routing decision (acquireTranslationSlot/
    /// releaseTranslationSlot): a Gemma-engine reading-block call takes
    /// gemmaBookGate (its own N-slot concurrency), never
    /// translationScheduler -- the real single Plamo llama-server slot
    /// subtitles/instructions need. Live evidence (session-3762CCB0,
    /// 2027-01-02): a 115-char Gemma call took 6823ms and a 360-char one
    /// 12063ms, both of which used to hold the shared Plamo slot the whole
    /// time with no preemption for a higher-priority request arriving
    /// mid-call.
    func testTranslationSlotUsesGemmaGateRoutesByResolvedEngine() {
        XCTAssertTrue(AppDelegate.translationSlotUsesGemmaGate(engine: .gemma))
        XCTAssertFalse(AppDelegate.translationSlotUsesGemmaGate(engine: .plamo))
        XCTAssertFalse(AppDelegate.translationSlotUsesGemmaGate(engine: .bookGemma),
                       "only the literal .gemma engine moves off the shared Plamo slot")
        XCTAssertFalse(AppDelegate.translationSlotUsesGemmaGate(engine: nil),
                       "no reading prompt in scope (e.g. a subtitle call) must stay on the Plamo slot")
    }

    /// phoneScreenRecent's 5s latch exists so a momentary miss of
    /// scanForInstruction's weaker text-only phone heuristic doesn't flip
    /// screenKindTracker away from .phone while the phone is genuinely
    /// still up (addendum 79) -- but it used to decay on a flat clock
    /// regardless of whether the phone had actually been closed seconds
    /// ago, which is what made the phone's displayed translation outlive a
    /// real close ("スマホ閉じても残り続けすぎる", user report 2027-01-02).
    /// noteUnconfirmedPhoneScreen lets maybeAutoRead's own richer
    /// (image+text) per-scan signal end the latch immediately once it
    /// disagrees twice in a row, instead of always waiting out the full 5s.
    func testNoteUnconfirmedPhoneScreenEndsLatchAfterTwoConsecutiveMisses() throws {
        let app = AppDelegate()
        app.logger = try DiagnosticLogger()
        defer { try? FileManager.default.removeItem(at: app.logger.url) }

        // A no-op while the latch is already cold (nothing confirmed yet).
        app.noteUnconfirmedPhoneScreen()
        XCTAssertEqual(app.lastPhoneScreenAt, Date.distantPast)

        app.noteConfirmedPhoneScreen()
        XCTAssertTrue(app.phoneScreenRecent)

        // One miss: still within the 5s latch, unaffected.
        app.noteUnconfirmedPhoneScreen()
        XCTAssertTrue(app.phoneScreenRecent, "a single miss must not end the latch early")

        // Two misses in a row: the latch ends immediately, not after a
        // further wait.
        app.noteUnconfirmedPhoneScreen()
        XCTAssertFalse(app.phoneScreenRecent)
        XCTAssertEqual(app.lastPhoneScreenAt, Date.distantPast)
    }

    /// A confirmed phone sighting resets the miss streak -- an isolated
    /// single miss followed by a fresh confirmation must not combine with
    /// a later single miss to end the latch early (that would defeat the
    /// "two IN A ROW" bar the test above pins).
    func testNoteConfirmedPhoneScreenResetsMissStreak() throws {
        let app = AppDelegate()
        app.logger = try DiagnosticLogger()
        defer { try? FileManager.default.removeItem(at: app.logger.url) }

        app.noteConfirmedPhoneScreen()
        app.noteUnconfirmedPhoneScreen()
        app.noteConfirmedPhoneScreen()
        app.noteUnconfirmedPhoneScreen()
        XCTAssertTrue(app.phoneScreenRecent,
                      "two misses separated by a fresh confirmation are not two in a row")
    }
}
