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
}
