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
    private var observedScreenKind: ScreenKind = .none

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

    /// §13's first read-state migration: §3.2 #5 / `ReadingValidityJudgment
    /// .screenKindDebounce`'s only input, `ScreenKindTracker.stable`
    /// (ReadingDisplayState.swift), mirrored here so the coordinator can
    /// compute that one judgment unaided. Unlike the other four, this
    /// judgment's read state was already a single debounced value in its
    /// own type rather than loose AppDelegate fields, so there is nothing
    /// to add to `DisplaySlotState` for it — mirroring `stable` after each
    /// `screenKindTracker.observe(...)` call is the whole migration.
    /// main.swift is not wired to call this yet (§13's step (2) note).
    func observeScreenKind(_ kind: ScreenKind) {
        observedScreenKind = kind
    }

    /// Independent calculation of §3.2 #5, equivalent to the book/phone
    /// branches in `revalidateReadingChips` (main.swift:4718, 4754):
    /// `screenKindTracker.stable == .book` / `== .phone`. Returns `nil` for
    /// every other slot, since no call site applies this judgment to them
    /// (`.readingContent(.menuCover/.messageCard/.gameplayChips)` and
    /// `.subtitle`/`.instructionChip` are all decided by the other four
    /// judgments instead — see §3.2).
    func isScreenKindValid(for slot: DisplaySlot) -> Bool? {
        switch slot {
        case .readingContent(.book):
            return observedScreenKind == .book
        case .readingContent(.phonePlates):
            return observedScreenKind == .phone
        default:
            return nil
        }
    }
}

/// Phase 2, slice 7 (docs/display-core-inventory.md §8, §6.6): names the
/// §3.2 judgment a call site's own inline verdict came from, so the
/// comparison log below carries which of the five algorithms is being
/// echoed rather than just a bare bool. `screenKindTracker.stable` (§3.2
/// #5) has no case of its own here — it is never itself the answer to
/// "is this slot still valid," only an input `revalidateReadingChips`
/// reads on the way to its own verdict (the `screenKindDebounce` case
/// below *is* that reading, not a sixth judgment).
enum ReadingValidityJudgment: String {
    /// §3.2 #1's book/phone short-circuit (`screenKindTracker.stable`).
    case screenKindDebounce
    /// §3.2 #1's generic 14-consecutive-miss fingerprint path.
    case fingerprintMissCount
    /// §3.2 #2: `maybeAutoRead`'s own jaccard/containment hold.
    case continuationOverlap
    /// §3.2 #3: `reconcilePhone`/the menu-drift branch's bounds comparison.
    case boundsDrift
    /// §3.2 #4: `healthTick`'s 15 s TTL.
    case validationTTL
}

extension DisplayCoordinator {
    /// Echoes `verdict` — the value the call site already computed through
    /// its own, still-authoritative inline logic — unchanged. The
    /// coordinator does not hold the fingerprint/bounds/timestamp state
    /// those five judgments actually read (slices 3-5 only unified each
    /// lane's *clear*, not its *read* — see §3.1's slice-4 note), so it has
    /// nothing independent to decide with yet; this exists only so call
    /// sites have one named entry point to log against before a later
    /// slice gives it real state and lets it decide unaided. Always equal
    /// to its own input by construction — a mismatch in the log would mean
    /// a bug in the call site's own log statement, not a real disagreement.
    func isStillValid(by judgment: ReadingValidityJudgment, echoing verdict: Bool) -> Bool {
        verdict
    }
}
