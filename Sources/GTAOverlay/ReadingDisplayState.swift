import CoreGraphics

/// A screen's reading-mode kind for one scan, before any debouncing.
/// Addendum 53: this names what `applyScreenRules`'s book/phone
/// precedence and `revalidateReadingChips`'s book bypass were already
/// deciding ad hoc, so the one debounced answer (`ScreenKindTracker`
/// below) has a single type to hold instead of a scatter of booleans
/// and per-feature "recent" timers.
enum ScreenKind: Equatable {
    case none
    case phone
    case book
}

/// Debounces screen-kind flicker across scans. Before this, a single
/// dropped "HIDE TEXT" OCR word on one frame sent `applyScreenRules`
/// (main.swift:278, 293) straight into its phone heuristics with no
/// hysteresis at all — `bookScreenRecent` existed, but was wired only
/// into subtitle suppression and the instruction-candidate gate, never
/// into that branch — which is what made the PILOT WANTED poster's
/// plate flicker on and off roughly every two seconds (live
/// 2026-12-26 (Sat)). Two agreeing scans are required to adopt a new
/// kind, including leaving one for `.none`, matching the "two
/// sightings" confirmation bar already used elsewhere in this app
/// (SubtitleChangeDetector, message cards) rather than inventing a new
/// threshold.
final class ScreenKindTracker {
    private(set) var stable: ScreenKind = .none
    private var candidate: ScreenKind = .none
    private var streak = 0
    private let confirmStreak: Int

    init(confirmStreak: Int = 2) {
        self.confirmStreak = confirmStreak
    }

    @discardableResult
    func observe(_ raw: ScreenKind) -> ScreenKind {
        if raw == stable {
            streak = 0
            candidate = raw
            return stable
        }
        if raw == candidate {
            streak += 1
        } else {
            candidate = raw
            streak = 1
        }
        if streak >= confirmStreak {
            stable = candidate
            streak = 0
        }
        return stable
    }

    func reset() {
        stable = .none
        candidate = .none
        streak = 0
    }
}
