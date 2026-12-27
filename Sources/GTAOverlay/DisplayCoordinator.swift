import CoreGraphics
import Foundation

/// Phase 2, slice 1 (docs/display-core-inventory.md §8): the unified
/// vocabulary for "what is currently shown where" that Phase 1 found
/// scattered across ~30 ad hoc variables. Nothing in the app references
/// these types yet; this slice only establishes them so the inventory's
/// own line-by-line claims about the existing state could be checked
/// again while writing it out as a type.
enum DisplaySlot: Hashable {
    case subtitle
    case instructionChip
    case readingContent(ReadingContentKind)
}

enum ReadingContentKind: Hashable {
    case gameplayChips, phonePlates, menuCover, messageCard, book
}

/// A monotonically increasing counter so a slot's state can be compared
/// against "the generation that produced it" rather than only against
/// its own previous value (the same shape as `main.swift`'s existing
/// `inputGeneration`/`autoReadGeneration`, scoped per slot instead of
/// per input).
struct DisplayGeneration: Equatable {
    private var value: UInt64 = 0
    mutating func advance() { value &+= 1 }
}

struct DisplaySlotState {
    var generation: DisplayGeneration = DisplayGeneration()
    var fingerprint: String = ""
    var shownAt: Date?
    var validatedSignature: [UInt8] = []
    var bounds: [String: CGRect] = [:]
    var isVisible: Bool = false
}

/// Phase 2, slice 2/3: the coordinator's shell. Kept here, not in
/// main.swift, for the reason §8 gives: main.swift is already the single
/// file every piece of today's scattered display state lives in, so
/// adding Phase 2's replacement to the same file would just be more of
/// the problem it is meant to fix.
///
/// Slice 3 wires `clear` in for the instruction lane only (via
/// `AppDelegate.clearInstructionLane`, main.swift). The lane's own
/// stamps (`instructionShownText` etc.) still live in `AppDelegate`, not
/// here — this mirrors just the generation/visibility bookkeeping so
/// later slices have an accurate generation counter to build on without
/// AppDelegate's stamps having to move yet. `isStillValid` is still an
/// unwired no-op (slice 7).
final class DisplayCoordinator {
    private var slots: [DisplaySlot: DisplaySlotState] = [:]

    func state(for slot: DisplaySlot) -> DisplaySlotState {
        slots[slot] ?? DisplaySlotState()
    }

    func clear(_ slot: DisplaySlot, reason: String) {
        var next = DisplaySlotState()
        next.generation = state(for: slot).generation
        next.generation.advance()
        slots[slot] = next
    }

    func isStillValid(_ slot: DisplaySlot, against fingerprint: String) -> Bool {
        // No-op placeholder: see docs/display-core-inventory.md §8 slice 7.
        true
    }
}
