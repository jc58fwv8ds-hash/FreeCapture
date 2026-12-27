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
}
