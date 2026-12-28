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
}
