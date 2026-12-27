import XCTest
@testable import GTAOverlay

/// Regression check for the six live "Local:" incidents (session
/// 5D64C603, id 63/154/167/265/359/361): an unnamed speaker label sent
/// in with the dialogue was sometimes answered by the model as if the
/// label itself were the line, dropping the dialogue after it
/// ("地元の安全" with nothing else). Runs only when GTA_PLAMO_LIVE=1,
/// against the Plamo server already listening on 18082.
final class UnnamedSpeakerLabelLiveTests: XCTestCase {
    func testSixLiveIncidentsNoLongerSwallowDialogue() async throws {
        guard ProcessInfo.processInfo.environment["GTA_PLAMO_LIVE"] == "1" else {
            throw XCTSkip("GTA_PLAMO_LIVE not set")
        }
        let model = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Models/plamo-3-translate-0.8b-gguf/plamo-3-translate-0.8b-Q4_K_M.gguf")
        let translator = PlamoTranslator(modelURL: model)
        let cases: [(id: Int, source: String, pastBroken: String)] = [
            (63, "Local: God damn, girl, why you so emotional? Huh?\nYour man not satisfying you?",
             "地元の安全\nあんたの男じゃ満足いかない？"),
            (154, "Local: Take a long walk off a short pier, Satan!", "地元の安全"),
            (167, "Local: Ey psycho, you're gonna kill someone!!", "地元の安全"),
            (265, "Local: Nice job, moron! You better leave your info!", "地元の安全"),
            (359, "Local: Aghh, bitch! Fuck yo' crazy ass...\nSecurity Guard: Eat a dick!",
             "地元の安全\n警備員：チンポでも食え！"),
            (361, "Local: Bruh, what the fuck? Chill!", "地元の安全")
        ]
        var fixed = 0
        for c in cases {
            let out = try await translator.translate(c.source)
            print("UNNAMED_LABEL_LIVE id=\(c.id) source=\(c.source) => \(out)")
            // The bug produced exactly one line, "地元の安全", with no
            // dialogue at all. Fixed means: more than just that label
            // translation came back, i.e. actual dialogue is present.
            let stillBroken = out == "地元の安全" || out.hasPrefix("地元の安全\n") == false
                && out.contains("地元の安全") && out.count < 20
            if out != c.pastBroken, !out.hasPrefix("地元の安全") {
                fixed += 1
            }
            XCTAssertFalse(stillBroken && out == c.pastBroken,
                            "id \(c.id) still reproduces the exact past failure: \(out)")
        }
        print("UNNAMED_LABEL_LIVE fixed \(fixed) of \(cases.count)")
        XCTAssertEqual(fixed, cases.count, "expected all six to stop swallowing dialogue")
    }
}
