import XCTest
@testable import GTAOverlay

/// Display-core Phase 2 slice 1-3 (docs/display-core-inventory.md §8).
final class DisplayCoordinatorTests: XCTestCase {
    func testClearResetsToDefaultsAndAdvancesGeneration() {
        let coordinator = DisplayCoordinator()
        let initialGeneration = coordinator.state(for: .instructionChip).generation

        coordinator.clear(.instructionChip, reason: "test")
        let afterFirstClear = coordinator.state(for: .instructionChip)
        XCTAssertNotEqual(afterFirstClear.generation, initialGeneration)
        XCTAssertFalse(afterFirstClear.isVisible)
        XCTAssertEqual(afterFirstClear.fingerprint, "")
        XCTAssertTrue(afterFirstClear.bounds.isEmpty)
        XCTAssertTrue(afterFirstClear.validatedSignature.isEmpty)
        XCTAssertNil(afterFirstClear.shownAt)

        // Each clear advances the generation again rather than resetting
        // it back to a fixed value (§6.3: generation is monotonic).
        coordinator.clear(.instructionChip, reason: "test2")
        let afterSecondClear = coordinator.state(for: .instructionChip)
        XCTAssertNotEqual(afterSecondClear.generation, afterFirstClear.generation)
    }

    func testSlotsAreIndependent() {
        let coordinator = DisplayCoordinator()
        coordinator.clear(.instructionChip, reason: "test")
        let instructionGeneration = coordinator.state(for: .instructionChip).generation
        let subtitleGeneration = coordinator.state(for: .subtitle).generation
        // .subtitle was never cleared, so it must still be untouched
        // default state, not pulled along by .instructionChip's clear.
        XCTAssertNotEqual(instructionGeneration, subtitleGeneration)
        XCTAssertFalse(coordinator.state(for: .subtitle).isVisible)
    }

    /// Display-core Phase 2 slice 7 (docs/display-core-inventory.md §8, §6.6):
    /// `isStillValid(by:echoing:)` echoes the call site's own verdict
    /// unchanged for every registered judgment — it holds no independent
    /// state yet (see the type's doc comment), so both boundary values must
    /// come back exactly as given for all five judgment kinds.
    func testIsStillValidEchoesVerdictForEveryJudgment() {
        let coordinator = DisplayCoordinator()
        let judgments: [ReadingValidityJudgment] = [
            .screenKindDebounce, .fingerprintMissCount,
            .continuationOverlap, .boundsDrift, .validationTTL,
        ]
        for judgment in judgments {
            XCTAssertTrue(coordinator.isStillValid(by: judgment, echoing: true))
            XCTAssertFalse(coordinator.isStillValid(by: judgment, echoing: false))
        }
    }

    /// docs/display-core-inventory.md §13 step (2): the first judgment
    /// whose read state moved into the coordinator (§3.2 #5,
    /// `screenKindDebounce`). Drives a real `ScreenKindTracker` — the
    /// exact type main.swift's own `screenKindTracker` field uses — through
    /// a flicker sequence, mirrors its `stable` value into the coordinator
    /// after every `observe` call via `observeScreenKind`, and asserts the
    /// coordinator's `isScreenKindValid(for:)` matches the boolean
    /// `revalidateReadingChips`'s own inline check would have produced
    /// (`stable == .book` / `stable == .phone`, main.swift:4718/4754) at
    /// every step — including the debounce boundary itself (a single
    /// contradicting scan must NOT flip the verdict; two must).
    func testScreenKindJudgmentMatchesScreenKindTrackerAtEveryStep() {
        let coordinator = DisplayCoordinator()
        let tracker = ScreenKindTracker()
        let rawSequence: [ScreenKind] = [
            .none, .book, .book, .book, .phone, // one stray phone scan: must not flip book
            .phone, .phone, .none, .book, .book, .none, .none,
        ]
        for raw in rawSequence {
            let stable = tracker.observe(raw)
            coordinator.observeScreenKind(stable)

            XCTAssertEqual(
                coordinator.isScreenKindValid(for: .readingContent(.book)),
                stable == .book
            )
            XCTAssertEqual(
                coordinator.isScreenKindValid(for: .readingContent(.phonePlates)),
                stable == .phone
            )
        }
    }

    func testScreenKindJudgmentIsNilForSlotsThatDoNotUseIt() {
        let coordinator = DisplayCoordinator()
        coordinator.observeScreenKind(.book)

        XCTAssertNil(coordinator.isScreenKindValid(for: .subtitle))
        XCTAssertNil(coordinator.isScreenKindValid(for: .instructionChip))
        XCTAssertNil(coordinator.isScreenKindValid(for: .readingContent(.menuCover)))
        XCTAssertNil(coordinator.isScreenKindValid(for: .readingContent(.messageCard)))
        XCTAssertNil(coordinator.isScreenKindValid(for: .readingContent(.gameplayChips)))
    }

    /// docs/display-core-inventory.md §13.3: §3.2 #3 (`boundsDrift`)'s
    /// widened variant — menu_bounds (main.swift:3567-3569) and
    /// phone_bounds (main.swift:6075-6077) both bound center drift at
    /// 0.012 and width drift at 0.02. Exercises both the menuCover and
    /// phonePlates slots, since both call sites share this exact formula.
    func testBoundsDriftValidMatchesInlineCenterAndWidthCheck() {
        for slot: DisplaySlot in [.readingContent(.menuCover), .readingContent(.phonePlates)] {
            let coordinator = DisplayCoordinator()
            let shown = CGRect(x: 0.5, y: 0.5, width: 0.2, height: 0.05)
            coordinator.observeShownBounds(["k": shown], for: slot)

            func inlineValid(_ candidate: CGRect) -> Bool {
                !(abs(shown.midX - candidate.midX) > 0.012
                    || abs(shown.midY - candidate.midY) > 0.012
                    || abs(shown.width - candidate.width) > 0.02)
            }

            let cases: [CGRect] = [
                shown,                                                    // identical: valid
                shown.offsetBy(dx: 0.012, dy: 0),                         // exactly at bar: valid (>, not >=)
                shown.offsetBy(dx: 0.0121, dy: 0),                        // just past: drifted
                shown.offsetBy(dx: 0, dy: 0.0121),                        // y just past: drifted
                CGRect(x: shown.minX, y: shown.minY, width: 0.22, height: shown.height), // width at bar: valid
                CGRect(x: shown.minX, y: shown.minY, width: 0.2201, height: shown.height), // width past: drifted
            ]
            for candidate in cases {
                XCTAssertEqual(
                    coordinator.isBoundsDriftValid(for: slot, key: "k", candidate: candidate,
                                                    centerTolerance: 0.012, widthTolerance: 0.02),
                    inlineValid(candidate),
                    "slot \(slot), candidate \(candidate)"
                )
            }

            // A key absent from a populated dictionary is "not drifted"
            // (the inline guard-let-else returns false == not drifted),
            // not unknown.
            XCTAssertEqual(
                coordinator.isBoundsDriftValid(for: slot, key: "missing",
                                                candidate: shown.offsetBy(dx: 1, dy: 1),
                                                centerTolerance: 0.012, widthTolerance: 0.02),
                true
            )
        }
    }

    /// docs/display-core-inventory.md §13.3: §3.2 #3's narrower variant —
    /// phone_bounds_known_overlap (main.swift:6102-6103) only bounds
    /// center drift, at 0.03, and never checks width.
    func testBoundsDriftValidMatchesInlineCenterOnlyCheck() {
        let coordinator = DisplayCoordinator()
        let shown = CGRect(x: 0.5, y: 0.5, width: 0.2, height: 0.05)
        coordinator.observeShownBounds(["k": shown], for: .readingContent(.phonePlates))

        func inlineValid(_ candidate: CGRect) -> Bool {
            !(abs(shown.midX - candidate.midX) > 0.03 || abs(shown.midY - candidate.midY) > 0.03)
        }

        let cases: [CGRect] = [
            shown,
            shown.offsetBy(dx: 0.03, dy: 0),                           // exactly at bar: valid
            shown.offsetBy(dx: 0.0301, dy: 0),                         // just past: drifted
            CGRect(x: shown.minX, y: shown.minY, width: 5, height: shown.height), // huge width change: still valid (not checked)
        ]
        for candidate in cases {
            XCTAssertEqual(
                coordinator.isBoundsDriftValid(for: .readingContent(.phonePlates), key: "k",
                                                candidate: candidate,
                                                centerTolerance: 0.03, widthTolerance: nil),
                inlineValid(candidate),
                "candidate \(candidate)"
            )
        }
    }

    func testBoundsDriftValidIsNilForSlotsThatDoNotUseIt() {
        let coordinator = DisplayCoordinator()
        coordinator.observeShownBounds(["k": CGRect(x: 0, y: 0, width: 1, height: 1)],
                                        for: .readingContent(.menuCover))
        let candidate = CGRect(x: 10, y: 10, width: 1, height: 1)

        for slot: DisplaySlot in [.subtitle, .instructionChip, .readingContent(.book),
                                   .readingContent(.messageCard), .readingContent(.gameplayChips)] {
            XCTAssertNil(coordinator.isBoundsDriftValid(for: slot, key: "k", candidate: candidate,
                                                         centerTolerance: 0.012, widthTolerance: 0.02))
        }
    }

    /// docs/display-core-inventory.md §13.4: §3.2 #4's single call site
    /// (main.swift:4952-4956) clears only when stamp exists, elapsed > ttl,
    /// signature changed, and not busy — all four must hold. This drives
    /// the elapsed-time boundary (exactly at ttl / just before / just
    /// after) with signature-changed and not-busy held fixed, matching
    /// the inline `>` (not `>=`) operator.
    func testValidationTTLValidMatchesInlineElapsedBoundary() {
        let coordinator = DisplayCoordinator()
        let start = Date(timeIntervalSince1970: 1_000_000)
        let unchanged: [UInt8] = [10, 10, 10]
        let changed: [UInt8] = [200, 200, 200]
        coordinator.observeValidation(at: start, signature: unchanged)

        func inlineValid(elapsed: TimeInterval, changed isChanged: Bool, busy: Bool) -> Bool {
            !(elapsed > 15 && isChanged && !busy)
        }

        for elapsed in [0.0, 14.999, 15.0, 15.001, 100.0] {
            let now = start.addingTimeInterval(elapsed)
            XCTAssertEqual(
                coordinator.isValidationTTLValid(now: now, currentSignature: changed, isBusy: false),
                inlineValid(elapsed: elapsed, changed: true, busy: false),
                "elapsed \(elapsed)"
            )
        }
    }

    /// Signature-unchanged and isBusy both independently keep the
    /// display valid even once the TTL has elapsed, matching the
    /// `screenChangedSinceReadingValidation()`/`!autoReadBusy` guards.
    func testValidationTTLValidRespectsSignatureAndBusyGuards() {
        let coordinator = DisplayCoordinator()
        let start = Date(timeIntervalSince1970: 2_000_000)
        let signature: [UInt8] = [50, 60, 70]
        coordinator.observeValidation(at: start, signature: signature)
        let longAfter = start.addingTimeInterval(100)

        // Unchanged signature (per CaptureSource.signatureChanged's own
        // rule: fewer than 3 cells differing by more than 24 levels) ->
        // still valid even though the TTL elapsed.
        XCTAssertTrue(coordinator.isValidationTTLValid(now: longAfter, currentSignature: signature, isBusy: false))

        // Changed signature but busy (mid-retranslation) -> still valid.
        let changedSignature: [UInt8] = [255, 255, 255]
        XCTAssertTrue(coordinator.isValidationTTLValid(now: longAfter, currentSignature: changedSignature, isBusy: true))

        // Changed signature, not busy, TTL elapsed -> invalid (clear).
        XCTAssertFalse(coordinator.isValidationTTLValid(now: longAfter, currentSignature: changedSignature, isBusy: false))
    }

    /// No stamp yet (`nil`, matching `lastReadingValidationAt == nil`,
    /// either never-validated or just reset by a prior clear) -> the
    /// inline guard-let fails, so the TTL branch never fires -> valid.
    func testValidationTTLValidWhenNeverStamped() {
        let coordinator = DisplayCoordinator()
        XCTAssertTrue(coordinator.isValidationTTLValid(now: Date(), currentSignature: [1, 2, 3], isBusy: false))
    }

    /// `observeValidation(at: nil, ...)` mirrors main.swift's own
    /// `didSet`: resetting the timestamp to `nil` must NOT also clear
    /// the previously recorded signature (the `didSet` body that updates
    /// `readingValidatedSignature` is itself gated on the new value being
    /// non-nil, main.swift:1125-1127) — only the timestamp goes away.
    func testObserveValidationResetDoesNotClearSignature() {
        let coordinator = DisplayCoordinator()
        let start = Date(timeIntervalSince1970: 3_000_000)
        let signature: [UInt8] = [90, 90, 90]
        coordinator.observeValidation(at: start, signature: signature)
        coordinator.observeValidation(at: nil, signature: [1, 1, 1])

        // No stamp -> valid regardless of signature state.
        XCTAssertTrue(coordinator.isValidationTTLValid(now: start.addingTimeInterval(100),
                                                         currentSignature: [1, 1, 1], isBusy: false))

        // Re-stamping without passing a signature argument that matters
        // (nil path ignored it) then confirms the retained signature is
        // still the original `signature`, not `[1, 1, 1]`, by checking
        // that a currentSignature equal to the ignored `[1,1,1]` argument
        // still reads as "changed" against the retained original.
        coordinator.observeValidation(at: start, signature: signature)
        XCTAssertFalse(coordinator.isValidationTTLValid(now: start.addingTimeInterval(100),
                                                          currentSignature: [1, 1, 1], isBusy: false))
    }

    /// docs/display-core-inventory.md §13.5: §3.2 #2 (`continuationOverlap`)'s
    /// book-hold branch (main.swift:3518-3521) — requires a book screen, a
    /// visible book reader, non-empty prior shown texts, and jaccard >= 0.15
    /// against those texts. Drives the jaccard boundary exactly at, just
    /// below, and just above the 0.15 bar with the other three gates held
    /// true, matching the inline `>=` operator.
    func testContinuationOverlapValidMatchesBookHoldJaccardBoundary() {
        let coordinator = DisplayCoordinator()
        // 0.15 = 3/20 is not reachable exactly from small finite sets, so
        // this brackets the bar as tightly as integer set sizes allow
        // instead of landing on it exactly.
        let shown: Set<String> = ["a", "b", "c", "d", "e", "f"] // 6 elements
        coordinator.observeContinuationShownTexts(shown, overlayShown: false, panelAutoShown: false)

        func inlineValid(_ texts: Set<String>) -> Bool {
            AppDelegate.jaccard(texts, shown) >= 0.15
        }

        // intersection 1 ("a"), union 7 (6 + 2 - 1) -> 1/7 ~= 0.1429: below bar.
        let below: Set<String> = ["a", "x1"]
        // intersection 1 ("a"), union 6 (6 + 1 - 1) -> 1/6 ~= 0.1667: above bar.
        let above: Set<String> = ["a"]
        for texts in [below, above] {
            XCTAssertEqual(
                coordinator.isContinuationOverlapValid(texts: texts, isBookScreen: true, bookReaderVisible: true),
                inlineValid(texts),
                "texts \(texts)"
            )
        }
        XCTAssertFalse(coordinator.isContinuationOverlapValid(texts: below, isBookScreen: true, bookReaderVisible: true))
        XCTAssertTrue(coordinator.isContinuationOverlapValid(texts: above, isBookScreen: true, bookReaderVisible: true))
    }

    /// Book hold requires every one of its four gates — a non-book screen,
    /// an invisible reader, or empty prior shown texts must each
    /// independently fail it even when the jaccard bar would otherwise be
    /// cleared (main.swift:3518-3521's comma-chained `if` short-circuits on
    /// any one of them).
    func testContinuationOverlapBookHoldRequiresEveryGate() {
        let coordinator = DisplayCoordinator()
        let shown: Set<String> = ["a", "b", "c"]
        coordinator.observeContinuationShownTexts(shown, overlayShown: false, panelAutoShown: false)
        let texts = shown // jaccard 1.0, would clear the bar on its own

        XCTAssertFalse(coordinator.isContinuationOverlapValid(texts: texts, isBookScreen: false, bookReaderVisible: true))
        XCTAssertFalse(coordinator.isContinuationOverlapValid(texts: texts, isBookScreen: true, bookReaderVisible: false))

        let emptyShownCoordinator = DisplayCoordinator()
        emptyShownCoordinator.observeContinuationShownTexts([], overlayShown: false, panelAutoShown: false)
        XCTAssertFalse(emptyShownCoordinator.isContinuationOverlapValid(texts: texts, isBookScreen: true, bookReaderVisible: true))
    }

    /// docs/display-core-inventory.md §13.5: §3.2 #2's growth-hold branch
    /// (main.swift:3535-3539) — requires `autoReadOverlayShown ||
    /// readingPanelAutoShown`, is suppressed only when the screen is a book
    /// screen with no visible reader, and then needs jaccard >= 0.75 OR
    /// containment >= 0.8 against the shown texts. Drives both thresholds'
    /// boundaries independently (one held below bar while the other
    /// crosses it), matching the inline `||`.
    func testContinuationOverlapValidMatchesGrowthHoldThresholds() {
        let coordinator = DisplayCoordinator()
        let shown: Set<String> = ["a", "b", "c", "d"]
        coordinator.observeContinuationShownTexts(shown, overlayShown: true, panelAutoShown: false)

        func inlineValid(_ texts: Set<String>) -> Bool {
            AppDelegate.jaccard(texts, shown) >= 0.75 || AppDelegate.containment(shown, in: texts) >= 0.8
        }

        // jaccard 3/4 = 0.75 (at bar), containment 3/4 = 0.75 (below bar) -> valid via jaccard.
        let atJaccardBar: Set<String> = ["a", "b", "c"]
        // jaccard 4/6 ~= 0.667 (below bar), containment 4/4 = 1.0 (above bar) -> valid via containment.
        let aboveContainmentBar: Set<String> = ["a", "b", "c", "d", "x1", "x2"]
        // jaccard 2/5 = 0.4, containment 2/4 = 0.5 -> both below bar -> invalid.
        let belowBoth: Set<String> = ["a", "b", "x1", "x2", "x3"]
        for texts in [atJaccardBar, aboveContainmentBar, belowBoth] {
            XCTAssertEqual(
                coordinator.isContinuationOverlapValid(texts: texts, isBookScreen: false, bookReaderVisible: false),
                inlineValid(texts),
                "texts \(texts)"
            )
        }
        XCTAssertTrue(coordinator.isContinuationOverlapValid(texts: atJaccardBar, isBookScreen: false, bookReaderVisible: false))
        XCTAssertTrue(coordinator.isContinuationOverlapValid(texts: aboveContainmentBar, isBookScreen: false, bookReaderVisible: false))
        XCTAssertFalse(coordinator.isContinuationOverlapValid(texts: belowBoth, isBookScreen: false, bookReaderVisible: false))
    }

    /// Growth hold's own gates: neither flag set -> invalid regardless of
    /// overlap; a book screen with no visible reader suppresses it even
    /// when a flag is set and the overlap would otherwise clear the bar
    /// (main.swift:3535-3537's `!(isBookScreen && !bookReaderVisible)`).
    func testContinuationOverlapGrowthHoldRequiresFlagAndSuppressesForUnseenBook() {
        let coordinator = DisplayCoordinator()
        let shown: Set<String> = ["a", "b", "c", "d"]
        coordinator.observeContinuationShownTexts(shown, overlayShown: false, panelAutoShown: false)
        XCTAssertFalse(coordinator.isContinuationOverlapValid(texts: shown, isBookScreen: false, bookReaderVisible: false))

        let panelCoordinator = DisplayCoordinator()
        panelCoordinator.observeContinuationShownTexts(shown, overlayShown: false, panelAutoShown: true)
        XCTAssertTrue(panelCoordinator.isContinuationOverlapValid(texts: shown, isBookScreen: false, bookReaderVisible: false))

        let unseenBookCoordinator = DisplayCoordinator()
        unseenBookCoordinator.observeContinuationShownTexts(shown, overlayShown: true, panelAutoShown: false)
        XCTAssertFalse(unseenBookCoordinator.isContinuationOverlapValid(texts: shown, isBookScreen: true, bookReaderVisible: false))
        // Same flags/texts, reader visible -> book-hold branch can now apply
        // too, and growth-hold's suppression no longer fires either way.
        XCTAssertTrue(unseenBookCoordinator.isContinuationOverlapValid(texts: shown, isBookScreen: true, bookReaderVisible: true))
    }

    /// docs/display-core-inventory.md §13.6: §3.2 #1's generic fingerprint
    /// path (main.swift:4791-4821) — a retained fingerprint (overlap
    /// coefficient against the shown lines >= 0.5, matching `fingerprintRetained`)
    /// resets the miss counter and stays valid.
    func testFingerprintMissCountValidWhenRetained() {
        let coordinator = DisplayCoordinator()
        coordinator.observeReadingFingerprint(readingShown: "a\nb\nc\nd", autoReadShown: "")

        // Exactly at the 0.5 overlap bar (2 of 4 shown lines retained): valid.
        XCTAssertEqual(coordinator.isFingerprintMissCountValid(current: "a\nb\nx\ny"), true)
        // Below the bar (1 of 4): still valid on its own (not yet 14 misses),
        // but this is now consuming the miss budget.
        XCTAssertEqual(coordinator.isFingerprintMissCountValid(current: "a\nx\ny\nz"), true)
    }

    /// `readingMismatchCount`'s 14-consecutive-miss threshold
    /// (main.swift:4803,4815-4816): the 13th straight miss must still read
    /// valid (main.swift's own guard exits silently without clearing), the
    /// 14th must flip to invalid and reset the counter, and the 15th miss
    /// after that reset starts a fresh count rather than clearing again
    /// immediately.
    func testFingerprintMissCountValidThresholdBoundary() {
        let coordinator = DisplayCoordinator()
        coordinator.observeReadingFingerprint(readingShown: "a\nb", autoReadShown: "")
        let miss = "z" // shares nothing with "a\nb" -> always a miss

        for n in 1...13 {
            XCTAssertEqual(coordinator.isFingerprintMissCountValid(current: miss), true, "miss #\(n)")
        }
        // 14th consecutive miss: invalid, counter resets.
        XCTAssertEqual(coordinator.isFingerprintMissCountValid(current: miss), false, "miss #14")
        // Counter restarted at 0 -> the very next miss is only #1 again, not
        // an immediate re-clear.
        XCTAssertEqual(coordinator.isFingerprintMissCountValid(current: miss), true, "miss #1 after reset")
    }

    /// A hit partway through a miss streak resets the counter just like
    /// main.swift:4800 does, so a streak of 13 misses followed by a hit does
    /// not carry over into the next miss streak reaching 14 after only one
    /// more miss.
    func testFingerprintMissCountValidHitResetsStreak() {
        let coordinator = DisplayCoordinator()
        coordinator.observeReadingFingerprint(readingShown: "a\nb\nc\nd", autoReadShown: "")
        let hit = "a\nb\nx\ny" // overlap 2/4 = 0.5: at the retained bar
        let miss = "z"

        for _ in 1...13 {
            XCTAssertEqual(coordinator.isFingerprintMissCountValid(current: miss), true)
        }
        XCTAssertEqual(coordinator.isFingerprintMissCountValid(current: hit), true) // resets counter
        for n in 1...13 {
            XCTAssertEqual(coordinator.isFingerprintMissCountValid(current: miss), true, "post-hit miss #\(n)")
        }
        XCTAssertEqual(coordinator.isFingerprintMissCountValid(current: miss), false, "post-hit miss #14")
    }

    /// `autoReadShownFingerprint` is only consulted when
    /// `readingShownFingerprint` is empty (main.swift:4792's `!shown.isEmpty
    /// ? shown : autoReadShownFingerprint`), and when both are empty the
    /// judgment never applies (main.swift's own `guard !shown.isEmpty else
    /// { return }` at 4794 exits before any verdict is produced) — `nil`
    /// marks that, distinct from the slot-based `nil` of
    /// `isScreenKindValid`/`isBoundsDriftValid`.
    func testFingerprintMissCountPrefersReadingShownAndNilWhenBothEmpty() {
        let coordinator = DisplayCoordinator()
        XCTAssertNil(coordinator.isFingerprintMissCountValid(current: "anything"))

        coordinator.observeReadingFingerprint(readingShown: "", autoReadShown: "p\nq")
        XCTAssertEqual(coordinator.isFingerprintMissCountValid(current: "p\nq"), true)

        let preferCoordinator = DisplayCoordinator()
        preferCoordinator.observeReadingFingerprint(readingShown: "a\nb", autoReadShown: "p\nq")
        // readingShownFingerprint ("a\nb") wins even though current matches
        // autoReadShownFingerprint ("p\nq") exactly.
        XCTAssertEqual(preferCoordinator.isFingerprintMissCountValid(current: "p\nq"), true)
        // The preference check above already consumed miss #1; 12 more here
        // brings the streak to 13 before the final call below is the 14th.
        for _ in 1...12 {
            _ = preferCoordinator.isFingerprintMissCountValid(current: "p\nq")
        }
        XCTAssertEqual(preferCoordinator.isFingerprintMissCountValid(current: "p\nq"), false)
    }

    /// An identical current/shown fingerprint is retained even when both
    /// happen to be a single line (main.swift:5423's `current == shown`
    /// short-circuit, taken before the line-set overlap math that would
    /// otherwise divide by the line count).
    func testFingerprintMissCountValidExactMatchShortCircuit() {
        let coordinator = DisplayCoordinator()
        coordinator.observeReadingFingerprint(readingShown: "solo-line", autoReadShown: "")
        XCTAssertEqual(coordinator.isFingerprintMissCountValid(current: "solo-line"), true)
    }
}
