import XCTest
import CoreImage
import AppKit
@testable import GTAOverlay

/// Notes 0140 / 0733: renders the burned-in reading displays over a plain
/// 1080p frame and writes PNGs for a visual check against
/// docs/ref-misuzu-*.jpg. Runs only with GTA_BURN_PNG set (a path prefix).
final class PanelBurnInRenderTests: XCTestCase {
    static let bookPage = [
        "溝で若い娼婦たちがジョンをボコボコにしてるのを見て、一瞬見入って思わず「俺にもできるかも」なんて考えてしまった。",
        "出版社が何ヶ月もかけて「人種なんて関係ない」って説得した、とんでもない奴の保護観察官を紹介された。そいつならいい仕事に就けると思ってたんだ。ホワイトカラーの、金融系の管理職か、あるいは法律事務所のジュニア・アソシエイトとかさ。ところが、あいつの薄汚いオフィスに座った時、あいつが聞いたのはフライヤーかドライブスルーで働きたいかってことだけだった。……それで終わりかよ、と思ったよ。",
        "何年も油まみれで働いた末に、冷凍のハッシュブラウンの中に顔を突っ込んだ状態で発見されるってわけか。クソッ、俺はありえない。「もっと犯罪」だ。",
        "もし知らなかったとしても、今この瞬間には確実に分かっていた。俺は一人なんだ。自分の人生を立て直すのは俺の責任だ。正しい道を見つけるのは、俺だけの問題だ。だが、それを見つけるにはまず金が必要だった。そんなに多くはなくていい、屋根のある場所を確保し、腹を満たし、中級から高級の服を新調するのに十分な額だ。",
        "たとえ準備はできていたとしても、まだ始まってはいなかった。だが、俺には大きな口と、ウィリス・パフォーミング・アーツ・センターで受けた数時間の演技レッスンという武器があった。",
    ]

    private func write(_ image: CIImage, suffix: String) throws {
        guard let prefix = ProcessInfo.processInfo.environment["GTA_BURN_PNG"] else { return }
        let frame = CIImage(color: CIColor(red: 0.3, green: 0.4, blue: 0.5))
            .cropped(to: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let rep = NSBitmapImageRep(ciImage: image.composited(over: frame))
        try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: prefix + suffix + ".png"))
    }

    func testRenderBurnedBookAndPanel() throws {
        guard ProcessInfo.processInfo.environment["GTA_BURN_PNG"] != nil else {
            throw XCTSkip("GTA_BURN_PNG not set")
        }
        let pending = Self.bookPage.map { (translation: $0, source: "x") } + [(translation: "", source: "")]
        try write(XCTUnwrap(CaptureSource.renderReadingPanel(pending, frameWidth: 1920, frameHeight: 1080,
                                                             book: true)), suffix: "-book")
        let lines = ["ブライアン・カルの釣りスポット", "メッセージ", "カル：控えめに。あと10分。",
                     "ドニー：俺たちが嫌悪する。俺たちの再会を祝おうぜ、今度の週末にでも。",
                     "ルシア（ヨランダの電話）：外で暮らす方がいいって言ったでしょ、何度も。",
                     "シャーリー：それはいいわね。あなたちょっと年じゃない？", "ラスティ・アンカー"]
        let panel = try XCTUnwrap(CaptureSource.renderReadingPanel(lines.map { (translation: $0, source: "x") },
                                                                   frameWidth: 1920, frameHeight: 1080))
        let plate = try XCTUnwrap(CaptureSource.renderSubtitlePlate(
            text: "ジェイソン：わかった。レジの中身を全部出せ。", frameWidth: 1920, frameHeight: 1080))
        try write(plate.composited(over: panel), suffix: "-panel")
    }

    /// The on-screen windows, drawn off screen at a 1280x720 preview.
    func testRenderWindows() throws {
        guard let prefix = ProcessInfo.processInfo.environment["GTA_BURN_PNG"] else {
            throw XCTSkip("GTA_BURN_PNG not set")
        }
        let preview = NSRect(x: 0, y: 0, width: 1280, height: 720)
        let book = BookReaderWindow()
        book.align(to: preview)
        book.beginPage(expectedBlocks: Self.bookPage.count + 2)
        for paragraph in Self.bookPage { book.append(translation: paragraph, source: "x") }
        let bookImage = try XCTUnwrap(book.renderContent())
        try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(bookImage.tiffRepresentation))?
            .representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: prefix + "-window-book.png"))
        let panel = ReadingPanel()
        panel.align(to: preview)
        panel.setBlocks([(source: "Messages", translation: "メッセージ", bounds: CGRect(x: 0.6, y: 0.9, width: 0.1, height: 0.02)),
                         (source: "Cal\nKeep it down. 10 more minutes.", translation: "カル\n控えめに。あと10分。",
                          bounds: CGRect(x: 0.6, y: 0.8, width: 0.2, height: 0.05)),
                         (source: "Donnie\nWe hate it. Let's celebrate our reunion next weekend.",
                          translation: "ドニー\n俺たちが嫌悪する。俺たちの再会を今度の週末に祝おうぜ。",
                          bounds: CGRect(x: 0.6, y: 0.7, width: 0.2, height: 0.05))])
        let panelImage = try XCTUnwrap(panel.renderContent())
        try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(panelImage.tiffRepresentation))?
            .representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: prefix + "-window-panel.png"))
    }

    private func writeImage(_ image: NSImage, suffix: String) throws {
        guard let prefix = ProcessInfo.processInfo.environment["GTA_BURN_PNG"] else { return }
        try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation))?
            .representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: prefix + suffix + ".png"))
    }

    /// Item 4 of the 2026-12-26 (Sat) brief: visual check of the two
    /// screens actually reported that night, using the real translated
    /// text from each (the poster from a live Gemma benchmark run
    /// during this session's investigation; the memorial panel's first
    /// chunk from the live diagnostic log, session 7F4669B3). A 1080p
    /// preview, the same size BookReaderWindow aligns to in production.
    func testRenderReportedPosterAndMemorialPanel() throws {
        guard ProcessInfo.processInfo.environment["GTA_BURN_PNG"] != nil else {
            throw XCTSkip("GTA_BURN_PNG not set")
        }
        let preview = NSRect(x: 0, y: 0, width: 1920, height: 1080)

        // PILOT WANTED poster (~120 source chars, addendum 52's "poster
        // panel is a book page"), translated live via Gemma tonight.
        let poster = BookReaderWindow()
        poster.align(to: preview)
        let posterParagraphs = [
            "パイロット募集",
            "自前の機体が必要。経験不問、必要なのは度胸だけ。口を閉ざしていれば、報酬は良い。",
        ]
        poster.beginPage(expectedBlocks: posterParagraphs.count)
        for p in posterParagraphs { poster.append(translation: p, source: "x") }
        try writeImage(XCTUnwrap(poster.renderContent()), suffix: "-poster-book")

        // Memorial panel (~1100 source chars, addendum 49's 700-char
        // chunks): two chunks, the first exactly as Gemma returned it
        // live tonight (session 7F4669B3, reading_engine_timing
        // chars=225/203), the second a representative continuation.
        let memorial = BookReaderWindow()
        memorial.align(to: preview)
        let memorialParagraphs = [
            "記念館の薄暗い光の中で、来訪者は3世紀前にこの土地を最初に開拓した入植者たちの歴史を辿ることができる。"
                + "錆びつき使い古された彼らの道具は、現代都市の基礎を築いた労働の証として、ガラスケースの中に並んでいる。",
            "それぞれの説明板は、苦難と野心、そして沼地が近代的なスカイラインへと変貌していく緩やかな過程を物語っている。"
                + "開拓者たちは進歩には犠牲が伴うと信じており、ここに残る記録は、選択の余地を与えられなかった人々が払った代償を"
                + "一切包み隠していない。",
        ]
        memorial.beginPage(expectedBlocks: memorialParagraphs.count)
        for p in memorialParagraphs { memorial.append(translation: p, source: "x") }
        try writeImage(XCTUnwrap(memorial.renderContent()), suffix: "-memorial-book")

        // Bottom-right corner labels (addendum 55's fix target),
        // rendered as reading-mode chips beside made-up source blocks,
        // to check size and overlap against neighbouring UI text.
        let overlay = ReadingOverlayWindow(over: preview)
        let labels: [(source: String, translation: String, bounds: CGRect)] = [
            (source: "ZOOM", translation: "ズーム", bounds: CGRect(x: 0.90, y: 0.08, width: 0.05, height: 0.03)),
            (source: "ROTATE", translation: "回転", bounds: CGRect(x: 0.90, y: 0.12, width: 0.05, height: 0.03)),
            (source: "FLIP", translation: "裏返す", bounds: CGRect(x: 0.90, y: 0.16, width: 0.05, height: 0.03)),
        ]
        overlay.show(blocks: labels, videoSize: CGSize(width: 1920, height: 1080))
        try writeImage(XCTUnwrap(overlay.snapshotImage()), suffix: "-corner-labels")
    }
}
