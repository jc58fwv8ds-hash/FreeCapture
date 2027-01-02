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
    private var validationTimestamp: Date?
    private var validationSignature: [UInt8] = []
    private var continuationShownTexts: Set<String> = []
    private var continuationOverlayShown = false
    private var continuationPanelAutoShown = false
    private var fingerprintReadingShown: String = ""
    private var fingerprintAutoReadShown: String = ""
    private var fingerprintMissCounter: Int = 0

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

    /// §13's second read-state migration: §3.2 #3 / `.boundsDrift`'s two
    /// inputs, `menuShownBounds` (main.swift:5930, feeds
    /// `.readingContent(.menuCover)`) and `phoneShownBounds`
    /// (main.swift:5920, feeds `.readingContent(.phonePlates)`), mirrored
    /// into the slot's own `bounds` field — already in `DisplaySlotState`
    /// (§6.4) but unassigned until now, so no new storage was added.
    /// main.swift keeps its own dictionaries and is not wired to call this
    /// yet (docs §13.2's wiring-plan note).
    func observeShownBounds(_ bounds: [String: CGRect], for slot: DisplaySlot) {
        var next = state(for: slot)
        next.bounds = bounds
        slots[slot] = next
    }

    /// Independent calculation of §3.2 #3, equivalent to the three inline
    /// `abs(...) > tolerance` checks at main.swift:3567-3569 (menu_bounds),
    /// 6075-6077 (phone_bounds) and 6102-6103 (phone_bounds_known_overlap).
    /// All three share one shape per block (`guard let shown = dict[key]
    /// else { not drifted }`, then OR together one or more `abs(...) >
    /// tolerance` checks) but not one threshold set: menu_bounds and
    /// phone_bounds also bound width drift at 0.02 on top of 0.012 center
    /// drift; phone_bounds_known_overlap only bounds center drift, at
    /// 0.03, and passes `widthTolerance: nil`. Returns `nil` for slots
    /// this judgment is never applied to. A `key` missing from a
    /// populated (or empty) dictionary is "not drifted," matching the
    /// inline guard, so that case returns `true`, not `nil` — `nil` is
    /// reserved for "this judgment does not apply to this slot."
    func isBoundsDriftValid(for slot: DisplaySlot, key: String, candidate: CGRect,
                             centerTolerance: CGFloat, widthTolerance: CGFloat?) -> Bool? {
        switch slot {
        case .readingContent(.menuCover), .readingContent(.phonePlates):
            guard let shown = state(for: slot).bounds[key] else { return true }
            let drifted = abs(shown.midX - candidate.midX) > centerTolerance
                || abs(shown.midY - candidate.midY) > centerTolerance
                || (widthTolerance.map { abs(shown.width - candidate.width) > $0 } ?? false)
            return !drifted
        default:
            return nil
        }
    }

    /// §13's third read-state migration: §3.2 #4 / `.validationTTL`'s
    /// state, `lastReadingValidationAt` (main.swift:1123) and
    /// `readingValidatedSignature` (main.swift:1134), mirrored here.
    /// Unlike #5/#3 above, this judgment's state is not keyed by content
    /// kind — main.swift keeps exactly one shared timestamp/signature
    /// pair across every reading-content kind (book/phone/menu/message
    /// card all stamp the same `lastReadingValidationAt`: 9 write sites
    /// set it to `Date()` — main.swift:3321, 3527, 3545, 3890, 4769,
    /// 6044, 6063, 6242, 6244 — and 2 reset it to `nil` — main.swift:1519,
    /// 4990), so there is no per-`DisplaySlot` dimension to mirror into
    /// here, unlike `observeShownBounds`/`observeScreenKind`. Matches
    /// main.swift's own `didSet` (1123-1129) exactly: the signature is
    /// only overwritten when `date` is non-nil — a reset to `nil` leaves
    /// the previous signature in place, since main.swift's `didSet` body
    /// is itself gated on `lastReadingValidationAt != nil`. main.swift is
    /// not wired to call this yet (§13's step (2) note).
    func observeValidation(at date: Date?, signature: [UInt8]) {
        validationTimestamp = date
        if date != nil {
            validationSignature = signature
        }
    }

    /// Independent calculation of §3.2 #4, equivalent to the single
    /// call site's guard (main.swift:4952-4956, the only place this
    /// judgment is read — re-confirmed this pass by grep, unlike §13.3's
    /// boundsDrift count this one matches the existing doc's claim of
    /// "1箇所"). That guard clears the reading display only when all of:
    /// a stamp exists, more than `ttl` seconds elapsed since it, the
    /// current signature differs from the one recorded at that stamp,
    /// and the caller is not mid-retranslation (`isBusy`, main.swift's
    /// `autoReadBusy`). `isStillValid` is the negation: `true` unless
    /// every one of those holds. The signature comparison calls
    /// `CaptureSource.signatureChanged` directly (both types live in the
    /// same module) rather than transcribing its cell-threshold logic as
    /// §13.3 had to for boundsDrift's inline closures — so this half of
    /// the equivalence is exact, not just a matched copy. `ttl` defaults
    /// to 15, the literal at main.swift:4954; tests override it to probe
    /// the boundary without depending on wall-clock time. Does not take
    /// a `DisplaySlot` parameter (unlike `isBoundsDriftValid`/
    /// `isScreenKindValid`) because the judgment itself has no per-slot
    /// dimension, per `observeValidation`'s note above — this is a
    /// deliberate difference from the other two migrated judgments, not
    /// an oversight. The caller-side applicability gate (main.swift's own
    /// `readingOverlayShown || readingPanelAutoShown`) is left where it
    /// is, same as boundsDrift/screenKind leaving their own outer gates
    /// (menuScreenActive, etc.) at the call site.
    func isValidationTTLValid(now: Date, ttl: TimeInterval = 15,
                               currentSignature: [UInt8], isBusy: Bool) -> Bool {
        guard let validated = validationTimestamp else { return true }
        guard now.timeIntervalSince(validated) > ttl else { return true }
        guard CaptureSource.signatureChanged(currentSignature, validationSignature) else { return true }
        return isBusy
    }

    /// §13's fourth read-state migration: §3.2 #2 / `.continuationOverlap`'s
    /// state. Re-reading the two branches directly (main.swift:3518-3521,
    /// 3535-3539), rather than trusting §13.1's own table, found the actual
    /// stored-state inputs are `autoReadShownTexts` (main.swift:429),
    /// `autoReadOverlayShown` (main.swift:1249) and `readingPanelAutoShown`
    /// (main.swift:1252) — not `lastAutoReadFingerprint`/
    /// `pendingAutoReadTexts` as §13.1's table claimed. Neither of those two
    /// is read by either `if`; both are written only afterward, inside the
    /// branch bodies, as a side-effecting stamp once the branch has already
    /// decided "still valid" — they feed a separate dedup gate further down
    /// `maybeAutoRead` (main.swift:3633/3649, `fingerprintMatches`), not
    /// this judgment. The remaining input, `bookReader?.isVisible`, is the
    /// window's own externally-owned property (the same shape as
    /// validationTTL's `CaptureSource.signatureChanged`), so it is taken as
    /// a parameter on `isContinuationOverlapValid` below rather than
    /// mirrored — the coordinator holds no `BookReaderWindow` reference.
    func observeContinuationShownTexts(_ texts: Set<String>, overlayShown: Bool, panelAutoShown: Bool) {
        continuationShownTexts = texts
        continuationOverlayShown = overlayShown
        continuationPanelAutoShown = panelAutoShown
    }

    /// Independent calculation of §3.2 #2, equivalent to the two `if`
    /// conditions at main.swift:3518-3521 (book hold) and 3535-3539 (growth
    /// hold) — either one being satisfied means `maybeAutoRead` treats the
    /// current screen as a continuation of what is already shown, not a new
    /// screen to rebuild. Calls `AppDelegate.jaccard`/`AppDelegate.containment`
    /// directly (both non-private, same module) rather than transcribing
    /// them, so — like validationTTL's signature comparison — this half of
    /// the equivalence is exact rather than a matched copy; only the
    /// threshold literals (0.15/0.75/0.8, main.swift:3521,3538-3539) and the
    /// branch structure around them were read off main.swift and reproduced
    /// here by hand. Has no per-`DisplaySlot` dimension, matching
    /// `isValidationTTLValid` — `autoReadShownTexts`/`autoReadOverlayShown`/
    /// `readingPanelAutoShown` are each a single value shared across every
    /// reading-content kind in main.swift, not one per kind.
    func isContinuationOverlapValid(texts: Set<String>, isBookScreen: Bool, bookReaderVisible: Bool) -> Bool {
        if isBookScreen, bookReaderVisible, !continuationShownTexts.isEmpty,
           AppDelegate.jaccard(texts, continuationShownTexts) >= 0.15 {
            return true
        }
        if (continuationOverlayShown || continuationPanelAutoShown)
            && !(isBookScreen && !bookReaderVisible),
           AppDelegate.jaccard(texts, continuationShownTexts) >= 0.75
            || AppDelegate.containment(continuationShownTexts, in: texts) >= 0.8 {
            return true
        }
        return false
    }

    /// §13's fifth and final read-state migration: §3.2 #1 /
    /// `.fingerprintMissCount`'s own inputs. Re-reading `revalidateReadingChips`
    /// directly (main.swift:4791-4821, the generic path reached only after the
    /// plateTrackRef/bookReader/phoneShownKeys short-circuits above it have all
    /// fallen through) found only three persisted inputs: `readingShownFingerprint`
    /// (main.swift:4605), `autoReadShownFingerprint` (main.swift:1247), and the
    /// miss counter itself, `readingMismatchCount` (main.swift:4617) — not six.
    /// §13.1's table also listed `bookReader?.isVisible`, `phoneShownKeys` and
    /// `screenKindTracker.stable` as dependencies of this judgment; re-checking
    /// against the code found that table wrong in the same way §13.5 found it
    /// wrong for `continuationOverlap` (docs §13.5's own errata table): those
    /// three are read by the *earlier* short-circuit branches (lines 4739-4754,
    /// 4775-4790) that return before the generic path is ever reached — they
    /// gate whether this judgment runs at all (and already belong to
    /// `screenKindDebounce`, migrated in §13.1), not inputs the judgment itself
    /// reads once running, the same distinction §13.4 drew for validationTTL's
    /// `readingOverlayShown || readingPanelAutoShown` gate. See
    /// docs/display-core-inventory.md §13.6 for the corrected dependency table.
    func observeReadingFingerprint(readingShown: String, autoReadShown: String) {
        fingerprintReadingShown = readingShown
        fingerprintAutoReadShown = autoReadShown
    }

    /// Independent calculation of §3.2 #1's generic path, equivalent to
    /// main.swift:4791-4821. `current` is the candidate screen's fingerprint
    /// (computed fresh each scan, so — like boundsDrift's `candidate` — it is
    /// not persisted state and is taken as a parameter, not mirrored).
    /// Resolves `shown` with the same non-empty-preference as main.swift:4792
    /// (`readingShownFingerprint` wins over `autoReadShownFingerprint` when
    /// both are set). Returns `nil` when the resolved `shown` is empty: at
    /// that point main.swift's own `guard !shown.isEmpty else { return }`
    /// (4794) exits `revalidateReadingChips` before either log statement
    /// fires, so there is no verdict to be equivalent to — this is a
    /// different reason for `nil` than `isScreenKindValid`/`isBoundsDriftValid`
    /// returning it ("this judgment never applies to this slot"); here it
    /// means "this judgment has not yet been given enough state to apply."
    /// Otherwise mutates `fingerprintMissCounter` exactly as
    /// `readingMismatchCount` is mutated inline: a retained fingerprint
    /// (`fingerprintRetained`, transcribed below since the original is
    /// `private` to `AppDelegate` and so not callable from this file —
    /// the same limitation §13.3 hit for boundsDrift's inline closures, not
    /// validationTTL/continuationOverlap's exact-call privilege) resets the
    /// counter to 0 and returns `true`; a miss increments it and returns
    /// `true` unless the increment reaches `missThreshold` (14, the literal
    /// at main.swift:4815, not counted as a dependency per §13.1-13.5's own
    /// convention), in which case the counter resets to 0 and `false` is
    /// returned. Misses 1-13 produce no log call in main.swift either (the
    /// `guard readingMismatchCount >= 14 else { return }` at 4815 exits
    /// silently); `true` here is the correct equivalent regardless, since
    /// the display remains shown in that range.
    func isFingerprintMissCountValid(current: String, missThreshold: Int = 14) -> Bool? {
        let shown = !fingerprintReadingShown.isEmpty ? fingerprintReadingShown : fingerprintAutoReadShown
        guard !shown.isEmpty else { return nil }
        if DisplayCoordinator.fingerprintRetained(current, shown: shown) {
            fingerprintMissCounter = 0
            return true
        }
        fingerprintMissCounter += 1
        guard fingerprintMissCounter >= missThreshold else { return true }
        fingerprintMissCounter = 0
        return false
    }

    /// Transcribed from main.swift:5421-5429 (`AppDelegate.fingerprintRetained`,
    /// `private static`, hence not directly callable here) rather than called
    /// directly — see `isFingerprintMissCountValid`'s doc comment. Kept as its
    /// own function, not inlined, so the boundary tests can exercise it the
    /// same way `inlineValid` closures exercise the boundsDrift transcription.
    private static func fingerprintRetained(_ current: String, shown: String) -> Bool {
        guard !current.isEmpty, !shown.isEmpty else { return false }
        if current == shown { return true }
        let currentLines = Set(current.components(separatedBy: "\n"))
        let shownLines = Set(shown.components(separatedBy: "\n"))
        guard !shownLines.isEmpty else { return false }
        let shared = shownLines.intersection(currentLines).count
        return Double(shared) / Double(shownLines.count) >= 0.5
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
