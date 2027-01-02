import AppKit
import AVFoundation
import Darwin
import Foundation
import UniformTypeIdentifiers

private struct TranslationJob {
    let id: Int
    let text: String
    let seconds: TimeInterval
    let confidence: Float
    let top: CGFloat
    let videoSize: CGSize
    let lineCount: Int
    let generation: Int
    let detectedAt: Date
    let frameAgeMilliseconds: Double
    // SubtitleChangeDetector.lastConfirmLatencyMs at the moment this job's
    // text was confirmed (nil until the detector's first confirm) -- the
    // first-sighting-to-confirm gap addendum 81's sibling fix surfaced but
    // left unwired; carried on the job so it reads the same value at
    // "displayed" time that it read at "detected" time, not whatever the
    // detector has moved on to since.
    let confirmLatencyMs: Double?
    var attempt = 1
}

/// Priority gate for the one translation server (fourth review
/// 4R.1, replacing the waitForSubtitlePriority poll): every
/// translation request — subtitle, instruction, reading —
/// acquires the gate first, so requests to Plamo are
/// serialized in urgency order instead of racing. Priorities:
/// subtitle > instruction > manual reading > auto reading,
/// FIFO within a priority. Release hands the slot directly to
/// the best waiter — exactly one continuation is resumed — so
/// no polling exists anywhere. A waiter whose task is
/// cancelled removes itself and reports false; a waiter that
/// exceeds its timeout does the same.
private final class TranslationScheduler {
    enum Priority: Int, Comparable {
        case autoReading = 0
        case manualReading = 1
        case instruction = 2
        case subtitle = 3
        static func < (lhs: Priority, rhs: Priority) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    private struct Waiter {
        let id: UInt64
        let priority: Priority
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let lock = NSLock()
    private var busy = false
    private var waiters: [Waiter] = []
    private var nextID: UInt64 = 0

    /// Claims the next waiter ID. Synchronous on purpose:
    /// NSLock is unavailable from asynchronous contexts, so
    /// every lock use in this class sits in a synchronous
    /// helper or closure.
    private func claimWaiterID() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let id = nextID
        nextID += 1
        return id
    }

    func acquire(priority: Priority, timeout: TimeInterval? = nil) async -> Bool {
        let id = claimWaiterID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // An already-cancelled task never registers:
                // its cancellation handler may already have
                // run and found no waiter to remove.
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                lock.lock()
                if !busy {
                    busy = true
                    lock.unlock()
                    continuation.resume(returning: true)
                    return
                }
                waiters.append(Waiter(id: id, priority: priority,
                                      continuation: continuation))
                lock.unlock()
                if let timeout {
                    Task { [weak self] in
                        try? await Task.sleep(
                            nanoseconds: UInt64(timeout * 1_000_000_000))
                        self?.removeWaiter(id: id)
                    }
                }
            }
        } onCancel: {
            removeWaiter(id: id)
        }
    }

    /// Removes a waiter (timeout or cancellation) and resumes
    /// it with false. A waiter that already took the slot is
    /// not in the list, so this is a no-op for it; the removal
    /// under the lock is what guarantees each continuation is
    /// resumed exactly once.
    private func removeWaiter(id: UInt64) {
        lock.lock()
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return
        }
        let waiter = waiters.remove(at: index)
        lock.unlock()
        waiter.continuation.resume(returning: false)
    }

    func release() {
        lock.lock()
        // The slot goes to the highest-priority waiter, the
        // earliest arrival among equals: exactly one
        // continuation is resumed and the slot stays busy —
        // ownership moves, it is never dropped and retaken.
        var best: Int? = nil
        for (index, waiter) in waiters.enumerated() {
            if let current = best,
               waiter.priority <= waiters[current].priority { continue }
            best = index
        }
        if let best {
            let waiter = waiters.remove(at: best)
            lock.unlock()
            waiter.continuation.resume(returning: true)
        } else {
            busy = false
            lock.unlock()
        }
    }
}

/// An N-slot concurrency gate (addendum 54) for book/poster chunks
/// (`whole: true`), separate from TranslationScheduler's single Plamo
/// slot above. Those chunks go to Gemma, whose server batches real
/// concurrent requests at no extra wall-clock cost up to at least four
/// (measured 2026-12-26 (Sat): ~13 tok/s for one request, ~53-57 tok/s
/// aggregate at four concurrent — one request's wall time, not four
/// times it). Plamo's llama-server runs a single generation slot and
/// genuinely needs TranslationScheduler's serialized, priority-aware
/// gate so a subtitle can preempt a slow background read; Gemma has no
/// such priority need among book chunks (they are all background
/// reading work) and no such capacity limit, so queuing them one at a
/// time behind the Plamo gate — as they were before this addendum —
/// wasted exactly the concurrency the addendum-40 dispatch loop below
/// ("four blocks in flight") was already sized for.
actor ConcurrencyGate {
    /// Addendum 65: slots is now the dynamic ceiling (resize(to:)), not a
    /// fixed constant, so acquire/release count in-use slots against it
    /// rather than decrementing a single counter. inUse can briefly sit
    /// above a newly-lowered ceiling (existing holders finish normally);
    /// nothing is preempted. Raising the ceiling wakes queued waiters
    /// immediately.
    private var maxSlots: Int
    private var inUse = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(slots: Int) { maxSlots = slots }

    func acquire() async {
        if inUse < maxSlots { inUse += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        inUse -= 1
        // Only admit a queued waiter once freeing this slot actually
        // brings inUse back under the ceiling — after resize(to:) lowers
        // it while slots are held, inUse can sit above maxSlots for a
        // while, and releases must drain it down before anyone new gets
        // in (a plain 1-for-1 handoff here would just keep inUse pinned
        // at the old, too-high level forever).
        if inUse < maxSlots, !waiters.isEmpty {
            inUse += 1
            waiters.removeFirst().resume()
        }
    }

    /// Returns true if the ceiling actually changed, so the caller can
    /// log only real transitions instead of every health-tick poll.
    @discardableResult
    func resize(to newMax: Int) -> Bool {
        guard newMax != maxSlots else { return false }
        let delta = newMax - maxSlots
        maxSlots = newMax
        if delta > 0 {
            var remaining = delta
            while remaining > 0, !waiters.isEmpty {
                inUse += 1
                waiters.removeFirst().resume()
                remaining -= 1
            }
        }
        return true
    }
}

/// Addendum 65: live free-memory / swap-pressure read, used to throttle
/// gemmaBookGate's slot count instead of the fixed 4 sized by addendum 54
/// before the swap pressure documented in the performance-optimization
/// notes was observed. host_statistics64's free+speculative page count
/// matches what `vm_stat`'s "Pages free"/"Pages speculative" report;
/// vm.swapusage's used/total fraction matches `sysctl vm.swapusage`.
/// Both calls are cheap (no allocation, no disk I/O) so healthTick can
/// poll every tick without cost.
enum MemoryPressure {
    struct Snapshot {
        let freeMB: Double
        let swapUsedFraction: Double
    }

    static func snapshot() -> Snapshot? {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let freeMB = Double(UInt64(stats.free_count) + UInt64(stats.speculative_count))
            * Double(pageSize) / 1_048_576.0

        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0, usage.xsu_total > 0 else {
            return Snapshot(freeMB: freeMB, swapUsedFraction: 0)
        }
        let swapUsedFraction = Double(usage.xsu_used) / Double(usage.xsu_total)
        return Snapshot(freeMB: freeMB, swapUsedFraction: swapUsedFraction)
    }

    /// Four tiers between 1 and gemmaBookGate's addendum-54 ceiling of 4.
    /// Whichever signal (low free RAM or high swap fill) is worse wins,
    /// since either one alone can indicate the Mac is about to thrash —
    /// live 2026-12-27 readings on this machine ranged from ~240MB free
    /// (severe) up to >1GB free with swap still near-full from a prior
    /// spike, so both signals are checked rather than just one.
    static func gemmaSlots(for snapshot: Snapshot, ceiling: Int) -> Int {
        let byFree: Int
        switch snapshot.freeMB {
        case ..<256: byFree = 1
        case ..<512: byFree = 2
        case ..<1024: byFree = 3
        default: byFree = ceiling
        }
        let bySwap: Int
        switch snapshot.swapUsedFraction {
        case 0.9...: bySwap = 1
        case 0.75..<0.9: bySwap = 2
        case 0.5..<0.75: bySwap = 3
        default: bySwap = ceiling
        }
        return min(byFree, bySwap, ceiling)
    }
}

/// Debounces MemoryPressure.gemmaSlots so transient noise doesn't thrash
/// gemmaBookGate's ceiling. Live 2026-12-27 session logs showed the raw
/// tier flapping between adjacent values (e.g. 1↔2) on back-to-back 2s
/// health ticks as freeMB wandered within ~150MB of a tier boundary
/// (observed swinging between 165MB and 309MB around the 256MB cutoff
/// over a few ticks) — 321 gemma_gate_resize transitions in under 20
/// minutes, most reverting within one tick. Every one of those narrows
/// the ceiling for any book chunk that happens to be queued at that
/// instant, serializing work that would otherwise run in parallel — a
/// plausible cause of the 52s single-chunk max seen in that same window
/// (median was ~11s). A tier only takes effect once it has been the raw
/// answer for `requiredStreak` consecutive ticks (3 ticks = ~6s at the
/// 2s health-tick cadence), long enough to tell sustained pressure from
/// noise while still reacting within roughly one reading block.
final class GemmaTierDebouncer {
    private let requiredStreak: Int
    private var applied: Int
    private var candidate: Int?
    private var streak = 0

    init(initial: Int, requiredStreak: Int = 3) {
        self.applied = initial
        self.requiredStreak = requiredStreak
    }

    /// Returns the currently-applied tier, updated in light of this new
    /// raw reading.
    func update(_ raw: Int) -> Int {
        guard raw != applied else {
            candidate = nil
            streak = 0
            return applied
        }
        if candidate == raw {
            streak += 1
        } else {
            candidate = raw
            streak = 1
        }
        if streak >= requiredStreak {
            applied = raw
            candidate = nil
            streak = 0
        }
        return applied
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var preview: NSWindow!
    private var overlay: OverlayWindow!
    private var source: InputSource!
    // internal, not private: exercised directly by
    // testDisplayCoreFlushDetectorAtStop* (ReadingCleanupTests.swift).
    var detector = SubtitleChangeDetector()
    private var translator: PlamoTranslator!
    /// Serializes access to the one translation server by
    /// priority (fourth review 4R.1).
    private let translationScheduler = TranslationScheduler()
    /// Addendum 54: book/poster chunks' real concurrency slot, separate
    /// from the Plamo-only gate above (see ConcurrencyGate). Addendum 65
    /// throttles its live ceiling down from gemmaBookGateCeiling under
    /// memory/swap pressure (see adjustGemmaConcurrency); the 4 here is
    /// that ceiling, unchanged from addendum 54's own measurement.
    private static let gemmaBookGateCeiling = 4
    private let gemmaBookGate = ConcurrencyGate(slots: gemmaBookGateCeiling)
    /// Addendum 70 (speed pass): smooths MemoryPressure's raw tier
    /// before it reaches gemmaBookGate — see GemmaTierDebouncer.
    private let gemmaTierDebouncer = GemmaTierDebouncer(initial: gemmaBookGateCeiling)
    // Internal, not private: ReadingCleanupTests exercises
    // clearReadingDisplay() directly against a real AppDelegate
    // instance to pin every stamp it resets together (addendum 75) —
    // that needs this and the stamp properties below visible outside
    // this file.
    var logger: DiagnosticLogger!
    private var pending: [TranslationJob] = []
    private var translating = false
    /// Bumped on every input start/stop. Jobs and source callbacks carry
    /// the generation they were created under; anything arriving from an
    /// older generation is stale and dropped, so a late callback from a
    /// stopped input can never touch the new input's windows (which the
    /// stop path nils out) or show its translation over the new video.
    private var inputGeneration = 0
    private var sourceEnded = false
    private var summaryWritten = false
    private var nextID = 0
    private var detectedLines = 0
    private var displayedLines = 0
    private var failedLines = 0
    private var discardedLines = 0
    private var translatedLines = 0
    private var lateLines = 0
    /// The in-flight subtitle translation, kept so stopInput can cancel
    /// it instead of letting it finish into a session that no longer
    /// exists (review item 8). Its completion is also generation-
    /// guarded; cancellation stops the HTTP wait itself.
    private var translationTask: Task<Void, Never>?
    /// The in-flight reading-mode translation; same reasoning.
    private var readingTask: Task<Void, Never>?
    /// The in-flight automatic-read translation; kept so stopInput
    /// and the auto-read watchdog can cancel it instead of letting
    /// it apply results for a screen that is gone (second review
    /// P1-04). The manual read shares readingTask above.
    private var autoReadTask: Task<Void, Never>?
    /// The in-flight instruction translation; same reasoning.
    var instructionTask: Task<Void, Never>?
    /// Display-core Phase 2 slice 3 (docs/display-core-inventory.md §8):
    /// the instruction lane's clears route through this so the coordinator's
    /// mirrored slot state (generation/visibility) stays current for later
    /// slices, even though the lane's own stamps below still live here.
    /// internal (not private), same as the 8 stamp properties addendum 75
    /// loosened, so a test can assert the generation actually advances.
    let displayCoordinator = DisplayCoordinator()
    private var speakerLabels: [String: String] = [:]
    /// The subtitle shown last, for the next line's context (note 1035 A4).
    private var lastSubtitleForContext: (source: String, translation: String, at: Date)?
    /// The text of the last auto scan, for the stability gate (note 2352 P0-5).
    private var autoReadStableTexts: Set<String> = []
    /// Addendum 16: the stability gate's wait anchor — the first
    /// text set of a screen that keeps failing the gate, and when
    /// the wait began. A moving screen (a cutscene: the camera
    /// sways, background text churns) never matches scan to scan,
    /// so once a similar set has persisted a while the latest
    /// snapshot is read anyway.
    private var autoReadWaitAnchor: Set<String> = []
    private var autoReadWaitSince: Date?
    /// The phone (addendum 6).
    private var phoneSeenAt: Date = .distantPast
    /// Each message's translation, kept so a re-check never changes it.
    private var phoneMemory: [String: String] = [:]
    var phoneShownKeys: [String] = []
    /// Speed pass (2027-01-02): consecutive reconcilePhone scans in a row
    /// that found the known-message bounds drifted past the noise bar with
    /// no genuinely new content (see reconcilePhone's use below). A single
    /// noisy OCR bounding box no longer forces a relayout+redraw by itself;
    /// reset to 0 every time a scan finds no drift, or finds real new
    /// content instead.
    var phoneDriftStreak = 0
    /// When a button prompt was last seen (addendum 5).
    private var promptSeenAt: Date = .distantPast
    private var instructionTick = 0
    /// How long the subtitle on screen stays at least (note 1035 B6).
    private var minimumHold: TimeInterval = 0.7
    static let subtitleCache = SubtitleTranslationCache()

    /// The previous line, if it was shown within the last 20 seconds
    /// (an older line belongs to another conversation).
    private func previousSubtitleContext() -> PlamoTranslator.PreviousLine? {
        guard let last = lastSubtitleForContext, Date().timeIntervalSince(last.at) < 20 else { return nil }
        return PlamoTranslator.PreviousLine(source: last.source, translation: last.translation)
    }
    private var consecutiveOCRErrors = 0
    private var lastDisplayAt = Date.distantPast
    private var captureAlertShown = false
    private var autoReadEmptyStreak = 0
    /// Book / magazine reading view (note 0227).
    private var bookReader: BookReaderWindow?
    /// All text blocks of the latest instruction scan (chip obstacles).
    private var instructionObstacles: [CGRect] = []
    /// Bounds of the button prompts currently shown; the subtitle
    /// plate lifts above them instead of covering them (addendum 45).
    var instructionBounds: [CGRect] = []
    private var autoReadShownTexts: Set<String> = []
    private var pendingAutoReadTexts: Set<String> = []

    /// The readable words of a scan, for comparing screens by content:
    /// lowercased lines of three or more characters that are not just
    /// amounts.
    static func readingTextSet(_ blocks: [ScreenOCR.Block]) -> Set<String> {
        Set(blocks.flatMap { $0.text.components(separatedBy: "\n") }
            .map { $0.lowercased().trimmingCharacters(in: .whitespaces) }
            .filter { $0.count >= 3 && !$0.split(separator: " ").allSatisfy { isPriceToken(String($0)) } })
    }

    /// A reading result worth a display: after the panel's own filtering,
    /// a block of three or more words, or at least 20 letters in all.
    static func worthShowing(_ results: [(source: String, translation: String, bounds: CGRect)]) -> Bool {
        let blocks = ReadingPanel.panelBlocks(results)
        if blocks.contains(where: { $0.source.split(whereSeparator: { $0 == " " || $0 == "\n" }).count >= 3 }) {
            return true
        }
        // A menu column (addendum 9): three or more short label rows
        // are a menu, not scraps — the pause menu's Game / Store /
        // Help (13 letters total) was suppressed as fragments, while
        // the same menu in a scan that also caught Settings reached
        // 20 letters and showed (live 2026-12-02 (Wed)). The 0232
        // fragment rule was about a lone scrap name, not a column.
        if blocks.count >= 3,
           blocks.allSatisfy({ $0.source.split(whereSeparator: { $0 == " " || $0 == "\n" }).count <= 3 }) {
            return blocks.reduce(0) { $0 + $1.source.filter(\.isLetter).count } >= 12
        }
        return blocks.reduce(0) { $0 + $1.source.filter(\.isLetter).count } >= 20
    }

    /// Note 0746 screen rules for the automatic read.
    /// - phone: when a lit phone screen stands in the frame and holds two
    ///   or more blocks, only the blocks inside it are read.
    /// - system: a console / store screen (purple, or PlayStation store /
    ///   settings words): one- and two-word scraps that are not dictionary
    ///   terms are not read ("PSS * Extra" -> 「追伸：おまけ」, this morning).
    static let systemScreenMarkers = ["playstation", "ps plus", "ps store", "add to cart", "add to library",
                                      "game library", "system software", "accessibility", "network settings"]
    /// Screen rules on the raw OCR lines, then sentence joining only where
    /// it belongs (note 0022): never on the phone (separate bubbles stay
    /// separate; a bubble's own wrapped lines are joined by phoneBlocks).
    static func screenRulesThenJoin(_ raw: [ScreenOCR.Block], analysis: ScreenAnalysis.Result,
                                    recentBook: Bool = false)
        -> (blocks: [ScreenOCR.Block], phone: Bool, system: Bool, phoneRect: CGRect?) {
        let ruled = applyScreenRules(raw, analysis: analysis, recentBook: recentBook)
        guard !ruled.phone else { return ruled }
        return (ScreenOCR.mergeSentenceBlocks(ruled.blocks), ruled.phone, ruled.system, ruled.phoneRect)
    }

    /// `recentBook` (addendum 53): the debounced ScreenKindTracker's
    /// current answer for "was this a book screen a moment ago". A
    /// single frame where OCR drops "HIDE TEXT" (small in-world text,
    /// common on a poster) must not fall through into the phone
    /// heuristics below just because THIS frame's isBookScreen(blocks)
    /// came back false — that one dropped word is exactly what made
    /// the PILOT WANTED poster's plate flicker on and off every two
    /// seconds (live 2026-12-26 (Sat)). Defaults to false so every
    /// existing caller (and test) that does not pass it keeps the
    /// original, undebounced behavior.
    static func applyScreenRules(_ blocks: [ScreenOCR.Block], analysis: ScreenAnalysis.Result,
                                 recentBook: Bool = false)
        -> (blocks: [ScreenOCR.Block], phone: Bool, system: Bool, phoneRect: CGRect?) {
        var kept = blocks
        var phoneRect: CGRect?
        let book = isBookScreen(blocks) || recentBook
        // Note 2352 P0-2: the phone comes first. The image test, or else
        // the phone's own text (SEND / SCROLL / BACK, list headings) with
        // the column its text stands in.
        if !book, let rect = analysis.phoneRect?.insetBy(dx: -0.02, dy: -0.02) {
            let inside = blocks.filter { rect.contains(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY)) }
            if inside.count >= 2, !inside.contains(where: { isWeaponWheelBlock($0.text) }) {
                kept = inside; phoneRect = rect
            }
        }
        // Addendum 21: on a purple system screen the text cues do not
        // get to claim the phone. The game's own settings pages are
        // purple end to end and hold phone-shaped words (a "Camera"
        // item, a BACK prompt), and their left column fits the
        // estimated-rect shape — on 2026-12-03 (Thu) the settings
        // screen flip-flopped between phone plates and the book view
        // for minutes. The image test (a bright portrait rectangle
        // standing in a scene) may still claim the phone here; a
        // column of menu text may not.
        if phoneRect == nil, !book, !analysis.purple, PhoneCues.isPhone(blocks), let rect = PhoneCues.estimatedRect(blocks) {
            let inside = blocks.filter { rect.contains(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY)) }
            if inside.count >= 2, !inside.contains(where: { isWeaponWheelBlock($0.text) }) {
                kept = inside; phoneRect = rect
            }
        }
        if phoneRect != nil {
            kept = phoneBlocks(kept)
            return (kept, true, false, phoneRect)
        }
        let lower = kept.map { $0.text.lowercased() }.joined(separator: "\n")
        let system = analysis.purple || systemScreenMarkers.contains { lower.contains($0) }
        if system {
            kept = kept.filter { block in
                let line = block.text.components(separatedBy: .newlines).map(cleanReadingLine)
                    .filter { !$0.isEmpty }.joined(separator: " ")
                if lookupReadingTerm(line) != nil { return true }
                let words = line.split(separator: " ").filter { $0.contains(where: \.isLetter) }.count
                return words >= 3 || line.filter(\.isLetter).count >= 12
            }
        }
        return (kept, false, system, nil)
    }

    /// The phone's text made ready to translate (note 2352 P0-2, P1-6, P1-8,
    /// P1-9): the control row goes; a bubble the OCR cut in two is joined
    /// ("Beers in your fridge and me" + "in your pad." came out as two
    /// separate translations); a list block holding the next person's name
    /// ("Donnie / Go get em / Kenton") is split at that name.
    static func phoneBlocks(_ blocks: [ScreenOCR.Block]) -> [ScreenOCR.Block] {
        // Control row out.
        var list = blocks.filter { !isControlLabelBlock($0.text) }
        // Addendum 10: a separator line ("New message") inside a
        // multi-line block is UI chrome the OCR glued to a message:
        // its fixed translation came back glued onto the message's
        // own. Out at line level. A separator standing as its own
        // block stays (addendum 6 keeps it apart as a heading); the
        // phone branch now refuses it as contact and as a message.
        list = list.compactMap { block in
            let lines = block.text.components(separatedBy: "\n")
            guard lines.count >= 2 else { return block }
            let kept = lines.filter { !isPhoneSeparator($0) }
            guard kept.count != lines.count else { return block }
            guard !kept.isEmpty else { return nil }
            return ScreenOCR.Block(text: kept.joined(separator: "\n"), bounds: block.bounds)
        }
        // Addendum 10: a contact header line glued to the top of a
        // message block ("Lucia (Yolanda phone)" over "Outside living
        // better than...") becomes its own block, so the phone branch
        // can treat it as the heading it is instead of translating it
        // as part of the message.
        list = list.flatMap { block -> [ScreenOCR.Block] in
            let lines = block.text.components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            // Only a header over a whole message: a list row (name +
            // one preview line) keeps its name, and a block holding a
            // later name line is a list the name split below owns.
            guard lines.count >= 3, isContactHeaderLine(lines[0]),
                  !lines.dropFirst().contains(where: { Self.isNameFragment($0) }) else { return [block] }
            let step = block.bounds.height / CGFloat(lines.count)
            let head = ScreenOCR.Block(text: lines[0], bounds: CGRect(x: block.bounds.minX,
                y: block.bounds.maxY - step, width: block.bounds.width, height: step))
            let rest = ScreenOCR.Block(text: lines.dropFirst().joined(separator: "\n"),
                bounds: CGRect(x: block.bounds.minX, y: block.bounds.minY,
                               width: block.bounds.width, height: block.bounds.height - step))
            return [head, rest]
        }
        // Split at a name line that is not the first line.
        list = list.flatMap { block -> [ScreenOCR.Block] in
            let lines = block.text.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            guard lines.count >= 3 else { return [block] }
            var groups: [[String]] = []
            for (index, line) in lines.enumerated() {
                // Addendum 15: a line that ENDS a sentence is the tail
                // of the message above, never a name heading —
                // "Lmk how it goes with" + "Kenny." split because
                // isNameFragment allows the period, and the tail was
                // exiled to the side panel alone (recording 214221,
                // Brian's message). A name heading carries no
                // terminal punctuation.
                let prevEndsSentence = groups.last?.last.map {
                    $0.trimmingCharacters(in: .whitespaces).last.map { ".!?…".contains($0) } ?? true
                } ?? true
                let sentenceTail = !prevEndsSentence
                    && (line.trimmingCharacters(in: .whitespaces).last.map { ".!?…".contains($0) } ?? false)
                // Addendum 10: the split needs a strict name (every
                // word capitalised or a connector) or a name with a
                // parenthetical. The loose test also split on sentence
                // fragments ("Work for you", "I'm a GOOD"), which
                // broke both list blocks and cut bubbles apart.
                if index > 0, !sentenceTail, Self.isNameFragment(line) || (ReadingLayout.looksLikeName(line) && line.contains("(")),
                   groups.last.map({ $0.count >= 2 }) ?? false {
                    groups.append([line])
                } else if groups.isEmpty {
                    groups.append([line])
                } else {
                    groups[groups.count - 1].append(line)
                }
            }
            guard groups.count > 1 else { return [block] }
            let step = block.bounds.height / CGFloat(lines.count)
            var top = block.bounds.maxY
            return groups.map { group in
                let height = step * CGFloat(group.count)
                defer { top -= height }
                return ScreenOCR.Block(text: group.joined(separator: "\n"),
                                       bounds: CGRect(x: block.bounds.minX, y: top - height,
                                                      width: block.bounds.width, height: height))
            }
        }
        // Join a bubble cut in two: the upper part does not end a sentence,
        // the lower part starts in lowercase, directly below and overlapping
        // in x.
        let ordered = list.sorted { $0.bounds.maxY > $1.bounds.maxY }
        var merged: [ScreenOCR.Block] = []
        for block in ordered {
            if let last = merged.last {
                let lastLine = last.text.components(separatedBy: "\n").last?.trimmingCharacters(in: .whitespaces) ?? ""
                let firstChar = block.text.trimmingCharacters(in: .whitespaces).first
                let gap = last.bounds.minY - block.bounds.maxY
                let lineHeight = last.bounds.height / CGFloat(max(1, last.text.components(separatedBy: "\n").count))
                let overlapX = min(last.bounds.maxX, block.bounds.maxX) - max(last.bounds.minX, block.bounds.minX)
                // A heading ("New message", "Messages encrypted", the contact's
                // name) never takes the message under it (addendum 6: it made
                // the same message split differently on each check).
                let lastIsHeading = last.text.components(separatedBy: "\n").count == 1
                    && (lookupReadingTerm(cleanReadingLine(last.text)) != nil || ReadingLayout.looksLikeName(last.text))
                // Lines of one bubble sit close (about a third of a line
                // apart); the next bubble is a line or more away.
                // 0.9 (addendum 6, recording 005810: a bubble's lines sat
                // 0.7-0.9 apart while the phone shook; bubbles are ~1.07).
                let gapOK = gap >= -lineHeight * 0.5 && gap <= lineHeight * 0.9 && overlapX > 0
                let sentenceJoin = !lastIsHeading
                    && (lastLine.last.map { !".!?…:".contains($0) } ?? false)
                    && (firstChar?.isLowercase ?? false) && gapOK
                // A proper noun split across lines never joins by the
                // lowercase rule — its continuation is capitalised too
                // (addendum 8: "Nuestra Señora de la" + "Ética Laxa" were
                // translated as separate fragments, into nonsense). Both
                // pieces must be name fragments, so a heading can never
                // absorb the sentence under it this way.
                let nameJoin = Self.isNameFragment(last.text) && Self.isNameFragment(block.text) && gapOK
                // Addendum 10: a bubble the OCR cut in two does not
                // always resume in lowercase — emphasis caps resume
                // capitalised ("...I'm a GOOD" / "PERSON unlike you...",
                // live 2026-12-02 (Wed): the tail was exiled to the side
                // panel). When the upper part ends mid-sentence and the
                // gap is a line gap, it is one bubble whatever case it
                // resumes in; headings and names never join this way.
                let lowerIsHeading = (block.text.components(separatedBy: "\n").count == 1
                    && (Self.isContactHeaderLine(block.text) || ReadingLayout.looksLikeName(block.text)))
                    || Self.isNameFragment(block.text.components(separatedBy: "\n").first ?? "")
                // Addendum 15: the same sentence tail arriving as its
                // own OCR block ("Kenny." under "Lmk how it goes
                // with") reads as a name to the heading test above;
                // a short block that ends a sentence the block above
                // left unfinished is a tail, not a heading.
                let tailWords = block.text.split(whereSeparator: { $0 == " " || $0 == "\n" }).count
                let sentenceTailBlock = tailWords <= 3
                    && (block.text.trimmingCharacters(in: .whitespaces).last.map { ".!?…".contains($0) } ?? false)
                    && (lastLine.last.map { !".!?…:".contains($0) } ?? false)
                let continuationJoin = !lastIsHeading && (!lowerIsHeading || sentenceTailBlock)
                    && (lastLine.last.map { !".!?…:".contains($0) } ?? false) && gapOK
                if sentenceJoin || nameJoin || continuationJoin {
                    merged[merged.count - 1] = ScreenOCR.Block(text: last.text + "\n" + block.text,
                                                               bounds: last.bounds.union(block.bounds))
                    continue
                }
            }
            merged.append(block)
        }
        // A short lowercase fragment left alone ("my car.") belongs to the
        // message above when that one has not finished its sentence, even a
        // little further down (addendum 6: it was translated on its own).
        var result: [ScreenOCR.Block] = []
        for block in merged {
            let words = block.text.split(whereSeparator: { $0 == " " || $0 == "\n" }).count
            if let last = result.last, words <= 3, block.text.first?.isLowercase == true,
               let end = last.text.trimmingCharacters(in: .whitespaces).last, !".!?…:".contains(end),
               last.bounds.minY - block.bounds.maxY <= last.bounds.height {
                result[result.count - 1] = ScreenOCR.Block(text: last.text + "\n" + block.text,
                                                           bounds: last.bounds.union(block.bounds))
                continue
            }
            result.append(block)
        }
        return result
    }

    /// A line that is only a piece of a proper noun: every word is
    /// capitalised or a Spanish/English name connector (de, la, del,
    /// of, the…), with no sentence punctuation (addendum 8).
    static func isNameFragment(_ text: String) -> Bool {
        let connectors: Set<String> = ["de", "la", "del", "el", "los", "las", "y", "of", "the", "di", "da"]
        let lines = text.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !lines.isEmpty else { return false }
        return lines.allSatisfy { line in
            let words = line.split(separator: " ").map(String.init)
            guard (1...6).contains(words.count) else { return false }
            return words.allSatisfy { word in
                if connectors.contains(word.lowercased()) { return true }
                guard let first = word.first, first.isUppercase else { return false }
                return word.allSatisfy { $0.isLetter || $0 == "'" || $0 == "’" || $0 == "-" || $0 == "." }
            }
        }
    }

    /// A chat separator line ("New message"): UI chrome, never message
    /// content and never the contact (addendum 10).
    static func isPhoneSeparator(_ line: String) -> Bool {
        let t = cleanReadingLine(line).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: " :\u{FF1A}\u{30FB}-\u{2014}"))
        if t == "new message" || t == "new messages" { return true }
        // Addendum 23: the message LIST's section headings are UI
        // chrome too. Glued onto the first row's block, "Messages"
        // and "Suggested" were translated as part of the row and
        // the plate came out as a two-row sticker reading
        // "メッセージ：…" (session C6C784D5, 2026-12-03 (Thu)).
        return ["messages", "suggested", "recent", "recents",
                "conversations", "chats", "inbox", "contacts",
                "favorites", "favourites"].contains(t)
    }

    /// A contact header line standing over a message ("Lucia (Yolanda
    /// phone)", "Mandy"): name-shaped — capitalised words and name
    /// connectors only, or a name with a parenthetical suffix — and
    /// never a sentence ("Jason called me" has lowercase verbs and is
    /// content) (addendum 10).
    static func isContactHeaderLine(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, t.count <= 40, let last = t.last, !".!?\u{2026}".contains(last) else { return false }
        let words = t.split(separator: " ").map(String.init)
        guard (1...7).contains(words.count) else { return false }
        let connectors: Set<String> = ["de", "la", "del", "el", "los", "las", "y", "of", "the", "di", "da"]
        func nameWord(_ w: String) -> Bool {
            let s = w.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            if connectors.contains(s.lowercased()) { return true }
            guard let f = s.first, f.isUppercase else { return false }
            return s.allSatisfy { $0.isLetter || $0 == "'" || $0 == "\u{2019}" || $0 == "-" || $0 == "." }
        }
        if t.contains("(") {
            let head = t.components(separatedBy: "(")[0].trimmingCharacters(in: .whitespaces)
            let headWords = head.split(separator: " ").map(String.init)
            return !headWords.isEmpty && headWords.allSatisfy(nameWord)
        }
        return words.allSatisfy(nameWord)
    }

    /// Blocks worth reading on a non-book screen (note 2352 P1-7, P1-8):
    /// no screen controls, nothing cut by the picture's left or right edge,
    /// and per line no truncated previews ("my rum i..."), no scraps with a
    /// stray bracket ("( lai) 123 km"), no lone non-words ("cottoniou",
    /// "ento") and no lines made mostly of misread words ("Cal up the kusty
    /// wnen sne's out.").
    static func readableBlocks(_ blocks: [ScreenOCR.Block], phone: Bool = false) -> [ScreenOCR.Block] {
        // A credits screen is not read at all (addendum 7).
        if blocks.contains(where: { $0.text.components(separatedBy: "\n").contains(where: isCreditLine) }) { return [] }
        return blocks.compactMap { block -> ScreenOCR.Block? in
            if isControlLabelBlock(block.text) { return nil }
            if isWeaponWheelBlock(block.text) { return nil }
            if block.bounds.minX < 0.004 || block.bounds.maxX > 0.996 { return nil }
            let lines = block.text.components(separatedBy: "\n").filter { !isReadingScrap($0, phone: phone) }
            guard !lines.isEmpty else { return nil }
            return ScreenOCR.Block(text: lines.joined(separator: "\n"), bounds: block.bounds)
        }
    }

    /// Words the slang list knows ("finna", "icl"): not misreads.
    static let slangWords: Set<String> = {
        let url = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/GTAOverlay/slang.json")
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return Set(entries.compactMap { ($0["from"] as? String)?.lowercased() }
            .flatMap { $0.split(separator: " ").map(String.init) })
    }()

    /// `phone`: a message list's previews are cut with "..." by design;
    /// there only a short cut line (four words or fewer) is a scrap.
    static func isReadingScrap(_ raw: String, phone: Bool = false) -> Bool {
        // A footer of controls with a screen title mixed in ("PHOTO STUDIO •
        // SELECT X BACK", addendum 2 item 4): not read. Checked on the raw
        // line, before cleaning reshapes it.
        if isMostlyControlRow(raw) || isCounterLine(raw) || isCreditLine(raw) || isSoundDescription(raw) { return true }
        let line = cleanReadingLine(raw).trimmingCharacters(in: .whitespaces)
        if line.isEmpty { return true }
        if lookupReadingTerm(line) != nil { return false }
        let tokens = line.split(separator: " ").map(String.init)
        if line.hasSuffix("...") || line.hasSuffix("…") {
            if !phone || tokens.count <= 4 { return true }
        }
        let opens = line.filter { "([{".contains($0) }.count, closes = line.filter { ")]}".contains($0) }.count
        if opens != closes, tokens.count <= 4 { return true }
        let words = tokens.map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { $0.count >= 3 && $0.allSatisfy { $0.isLetter || $0 == "'" || $0 == "’" } }
        func misspelled(_ word: String) -> Bool {
            let lower = word.lowercased()
            if slangWords.contains(lower) || readingTerms[lower] != nil { return false }
            let check = { NSSpellChecker.shared.checkSpelling(of: lower, startingAt: 0).location != NSNotFound }
            return Thread.isMainThread ? check() : DispatchQueue.main.sync(execute: check)
        }
        // Addendum 71 (display/translation audit): this used to require
        // `word == word.lowercased()`, so an all-caps scrap ("CYLI",
        // live report, session 9323D9DC) skipped the misspelling check
        // entirely and reached the translator, which hallucinated a
        // fluent, unrelated Japanese sentence for it — not a cache
        // collision (the cache faithfully replayed the same bad result
        // the second time the identical scrap recurred), but garbage
        // input never being screened out before translation in the
        // first place. misspelled() already lowercases before checking,
        // so dropping the restriction catches caps/mixed-case scraps too
        // without changing lowercase behavior.
        if tokens.count == 1, let word = words.first, misspelled(word) { return true }
        // Lowercase words only: names are capitalised and often "misspelled".
        let lowercase = words.filter { $0 == $0.lowercased() }
        let bad = lowercase.filter(misspelled).count
        if bad >= 2, Double(bad) / Double(max(1, words.count)) >= 0.3 { return true }
        return false
    }

    /// A rep counter or tally (addendum 5): "REPS 1/3", "REPS", "+1 rep ++".
    /// Never translated or shown.
    static func isCounterLine(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces).lowercased()
        if t.range(of: #"^reps?(\s+\d+\s*/\s*\d+)?\s*[^a-z0-9]*$"#, options: .regularExpression) != nil { return true }
        if t.range(of: #"^\+\s*\d+\s*reps?\b"#, options: .regularExpression) != nil { return true }
        return t.range(of: #"^\d+\s*/\s*\d+$"#, options: .regularExpression) != nil
    }

    /// Weapon-wheel labels (addendum 37): a weapon name over its
    /// category ("HUNTING KNIFE" / "MELEE"). Transient HUD, never
    /// reading material; live 2026-12-26 (Sat) it was claimed as the
    /// phone and plated over the wheel.
    static let weaponCategoryLines: Set<String> = [
        "melee", "unarmed", "pistol", "pistols", "shotgun", "shotguns",
        "smg", "smgs", "rifle", "rifles", "assault rifle", "sniper",
        "sniper rifle", "lmg", "heavy", "thrown", "throwable",
        "machine gun", "submachine gun",
    ]
    static func isWeaponWheelBlock(_ text: String) -> Bool {
        let lines = text.components(separatedBy: "\n")
            .map { cleanReadingLine($0).trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
        guard lines.count >= 2 else { return false }
        return lines.contains { weaponCategoryLines.contains($0) }
    }

    /// A gameplay screen (addendum 5): a button prompt, a counter or the
    /// minimap's distance on screen. Covering is for screens where the game
    /// stands still (pause menu, settings, map); here prompts go to the
    /// prompt chips and the rest gets chips beside its text.
    static func isGameplayScreen(_ blocks: [ScreenOCR.Block]) -> Bool {
        let lines = blocks.flatMap { $0.text.components(separatedBy: "\n") }
        return lines.contains { line in
            buttonPromptAction(line, standalone: false) != nil || isCounterLine(line)
                || line.trimmingCharacters(in: .whitespaces)
                    .range(of: #"^\d+([.,]\d+)?\s?(km|mi)$"#, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    /// A row whose parts are mostly controls (addendum 2 item 4): split at
    /// bullets, bars and button glyphs; half or more of the parts (two at
    /// least) are navigation labels.
    static func isMostlyControlRow(_ line: String) -> Bool {
        var parts: [String] = []
        var current: [String] = []
        for token in line.split(separator: " ").map(String.init) {
            let core = token.filter { $0.isLetter || $0.isNumber }.lowercased()
            let separator = core.isEmpty || core.count == 1 || promptGlyphs.contains(token.lowercased())
            if separator {
                if !current.isEmpty { parts.append(current.joined(separator: " ")); current = [] }
            } else {
                current.append(core)
            }
        }
        if !current.isEmpty { parts.append(current.joined(separator: " ")) }
        guard parts.count >= 2 else { return false }
        let controls = parts.filter { navigationLabels.contains($0) || bookControlLabels.contains($0) }.count
        return controls >= 2 && Double(controls) / Double(parts.count) >= 0.5
    }

    /// A block that is only screen controls (note 2352 P1-8): SCROLL, SEND,
    /// BACK, EXIT and the like, with or without their button glyphs.
    static func isControlLabelBlock(_ text: String) -> Bool {
        // A real button prompt ("SELECT ×" alone, the bottom-right tab
        // selector) is not disposable chrome even though its only word
        // is a navigation label -- buttonPromptAction already knows the
        // difference (addendum 8/9: SELECT/EXIT/BACK next to a real
        // glyph are prompts, not menu traversal). This block is exactly
        // what the reading display must carry while the instruction-chip
        // path is starved by the menu gate (addendum 21); dropping it
        // here left it translated by neither path (live: instruction_
        // skipped_menu fired for 18s with no reading_block_translated to
        // follow, session CF4799BC 2026-12-27 04:37:42-04:38:00,
        // candidate "SELECT ×\nCOSMETICS").
        let rawLines = text.components(separatedBy: "\n")
        if rawLines.contains(where: { buttonPromptAction($0, standalone: rawLines.count == 1) != nil }) {
            return false
        }
        let lines = text.components(separatedBy: "\n").map { line -> String in
            line.lowercased().split(separator: " ")
                .filter { token in
                    // Single letters are button glyphs as read ("SCROLL B").
                    token.filter(\.isLetter).count >= 2 && !promptGlyphs.contains(String(token))
                }
                .joined(separator: " ")
        }.filter { !$0.isEmpty }
        guard !lines.isEmpty else { return true }
        return lines.allSatisfy { line in
            navigationLabels.contains(line) || bookControlLabels.contains(line)
                || line.split(separator: " ").allSatisfy { navigationLabels.contains(String($0)) || bookControlLabels.contains(String($0)) }
        }
    }

    /// How much of `a` is in `b` (note 2352 P0-3).
    static func containment(_ a: Set<String>, in b: Set<String>) -> Double {
        guard !a.isEmpty else { return 0 }
        return Double(a.intersection(b).count) / Double(a.count)
    }

    static func jaccard(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        return Double(a.intersection(b).count) / Double(a.union(b).count)
    }

    /// The game's book / magazine controls (note 0227). Two of the
    /// distinctive ones on screen mark a reading page.
    static let bookControlLabels: Set<String> = [
        "close", "next page", "previous page", "prev page", "scroll", "hide text", "show text",
        "put back", "put down", "back", "zoom", "turn page", "exit"]
    private static let distinctiveBookControls: Set<String> = [
        "next page", "previous page", "prev page", "hide text", "show text", "put back", "turn page"]

    static func isBookScreen(_ blocks: [ScreenOCR.Block]) -> Bool {
        var found = Set<String>()
        for line in blocks.flatMap({ $0.text.components(separatedBy: "\n") }) {
            let key = ReadingTranslationCache.key(cleanReadingLine(line))
            for label in distinctiveBookControls where key.contains(label) {
                found.insert(label)
            }
        }
        if found.count >= 2 { return true }
        // Addendum 46: the memorial plaque panel (ZOOM / SCROLL /
        // HIDE TEXT over ~1100 chars of prose, live 2026-12-26
        // (Sat)) has only "hide text" of the distinctive controls.
        // Hide/show-text plus a long prose body is a book page.
        let proseChars = blocks.reduce(0) { $0 + $1.text.count }
        return (found.contains("hide text") || found.contains("show text"))
            && proseChars >= 100
    }

    /// Two OCR hits on the same line (overlapping bounding boxes, a
    /// common Vision artifact on a short caption or title) reached
    /// translation as two separate blocks and were both shown — in book
    /// mode as two near-identical paragraphs, the second overflowing
    /// into the right column next to the first (live report: a short
    /// sentence split into "two patterns" left/right; the same gap also
    /// let a duplicate show twice in the panel/plate paths). Compares
    /// cleaned text per line, independent of bounds, and keeps the
    /// first hit.
    static func dedupedBlocks(_ blocks: [ScreenOCR.Block]) -> [ScreenOCR.Block] {
        var seen = Set<String>()
        return blocks.filter { block in
            let key = block.text.components(separatedBy: .newlines)
                .map { cleanReadingLine($0).trimmingCharacters(in: .whitespaces).lowercased() }
                .joined(separator: "\n")
            guard !key.isEmpty else { return true }
            return seen.insert(key).inserted
        }
    }

    /// Consecutive book blocks merged into ~700-char chunks,
    /// paragraph breaks kept, bounds unioned.
    static func mergedBookChunks(_ blocks: [ScreenOCR.Block]) -> [ScreenOCR.Block] {
        var chunks: [ScreenOCR.Block] = []
        for block in blocks {
            if let last = chunks.last, last.text.count + block.text.count <= 700 {
                chunks[chunks.count - 1] = ScreenOCR.Block(
                    text: last.text + "\n\n" + block.text,
                    bounds: last.bounds.union(block.bounds))
            } else {
                chunks.append(block)
            }
        }
        return chunks
    }

    /// The page's own text: control labels, button rows, amounts and
    /// scraps removed line by line, empty blocks dropped, reading order kept.
    static func bookContentBlocks(_ blocks: [ScreenOCR.Block]) -> [ScreenOCR.Block] {
        let controlWords: Set<String> = ["close", "next", "previous", "prev", "page", "scroll",
                                         "hide", "show", "text", "put", "back", "down", "zoom", "turn", "exit"]
        return blocks.compactMap { block in
            let lines = block.text.components(separatedBy: "\n").filter { line in
                let cleaned = cleanReadingLine(line)
                guard cleaned.filter({ $0.isLetter }).count >= 3 else { return false }
                let key = ReadingTranslationCache.key(cleaned)
                if bookControlLabels.contains(key) { return false }
                let words = Set(key.split(separator: " ").map(String.init))
                return !(words.isEmpty || words.isSubset(of: controlWords))
            }
            guard !lines.isEmpty else { return nil }
            return ScreenOCR.Block(text: lines.joined(separator: "\n"), bounds: block.bounds)
        }
    }

    static func overlap(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        return Double(a.intersection(b).count) / Double(min(a.count, b.count))
    }
    /// Windows closed mid-transition, held for a while (see stopInput).
    private var retiredWindows: [NSWindow] = []
    private func retainRetiredWindow(_ window: NSWindow) {
        retiredWindows.append(window)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            self?.retiredWindows.removeAll { $0 === window }
        }
    }
    private var controlWindow: NSWindow?
    private var inputStatusLabel: NSTextField?
    private var captureStartButton: NSButton?
    private var fileStartButton: NSButton?
    private var subtitleToggle: NSButton?
    private var subtitlesEnabled = UserDefaults.standard.object(forKey: "subtitlesEnabled") == nil
        || UserDefaults.standard.bool(forKey: "subtitlesEnabled")
    /// Note 0232: one switch for every overlay (subtitles, prompt chips,
    /// reading display and the book view, automatic ones included).
    /// Kept across launches; on by default.
    /// 「看板・ポスター・ネオンは訳さない」 (note 0746).
    private var signsExcluded = UserDefaults.standard.bool(forKey: "signsExcluded")
    private var atmosphereField: NSTextField?
    private var gemmaMemoryLabel: NSTextField?
    private var tonePopUp: NSPopUpButton?
    private var enginePopUp: NSPopUpButton?
    private var overlayEnabled = UserDefaults.standard.object(forKey: "overlayEnabled") == nil
        || UserDefaults.standard.bool(forKey: "overlayEnabled")
    private var overlayToggle: NSButton?
    /// Overlays appear only with the master switch AND "字幕を表示" on;
    /// the automatic reads and prompt scans follow the same switch.
    private var overlaysActive: Bool { overlayEnabled && subtitlesEnabled }
    private var snapshotButton: NSButton?
    private var snapshotStatus: NSTextField?
    private var readingButton: NSButton?
    private var readingStatus: NSTextField?
    private var readingPanel: ReadingPanel?
    private var readingOverlay: ReadingOverlayWindow?
    var readingOverlayShown = false
    private var instructionOverlay: ReadingOverlayWindow?
    var instructionOverlayShown = false
    private var instructionTimer: Timer?
    private var instructionBusy = false
    /// Full-screen OCR is shared between the instruction scan and
    /// the auto reader, and only one may run at a time: when a slow
    /// scan's watchdog reset its busy flag while the OCR was still
    /// running, the next tick launched another one, and the pile-up
    /// starved the whole Vision pipeline until the capture froze
    /// (2026-11-28 (Sat), 41 wedged scans in one session). This
    /// gate is only cleared by the OCR's own completion, never by
    /// a watchdog.
    private var screenOCRInFlight = false
    /// When the current gate owner took it, and its dispatch id.
    /// The gate is released only by its owner's completion: a
    /// Vision call that never returns would otherwise lock every
    /// full-screen scan (auto read, instruction scan, chip
    /// revalidation) forever — a book's translation chips stayed
    /// on screen for minutes on 2026-11-28 (Sat) because the
    /// scan layer behind the revalidation died this way (review
    /// item P2-06). The gate is deliberately NOT force-released
    /// on a timer (third review, P1 priority 1); see
    /// screenOCRStalled for how a hang is handled instead.
    private var screenOCRGateTakenAt: Date?
    private var screenOCRDispatchID = 0
    /// Last time a full-screen OCR completed SUCCESSFULLY; the
    /// health tick uses it to tell a live scan layer from a
    /// wedged one. Failures never stamp it (third review NEW-03):
    /// an OCR that throws on every frame is a dead scan layer,
    /// not a heartbeat.
    private var lastScreenOCRSuccessAt = Date()
    /// True once the current gate owner has held the gate for
    /// over 45 seconds without completing. The gate is NOT
    /// force-released (third review, P1 priority 1): releasing
    /// it would let a second Vision pass start while the hung
    /// one is still inside the framework — the pile-up that
    /// froze the app on 2026-11-28 (Sat). While stalled, new
    /// dispatches stay turned away by the held gate, the shown
    /// displays age out through their TTLs, and the health
    /// tick's 90-second no-success relaunch is the cure.
    private var screenOCRStalled = false
    /// The scan layer is stalled and the relaunch cure is being
    /// suppressed (a recording is in flight, or collection mode
    /// is on): the recovery is PENDING, not forgotten (fourth
    /// review R4-01). The health tick performs it on the first
    /// tick after the suppression lifts. Without this, a Vision
    /// hang during a long recording left reading mode dead
    /// until the recording ended — and nothing remembered to
    /// recover it afterwards.
    private var screenOCRRecoveryPending = false
    /// Same idea for the Vision-wedge relaunch: a subtitle
    /// OCR wedge confirmed during a recording is remembered
    /// and performed on the first tick after the recording
    /// guard lifts (the wedge condition itself persists, so
    /// the branch below re-enters on its own).
    private var visionRelaunchPending = false
    /// Throttle for screen_ocr_failed records: a scan layer
    /// that fails on every frame must not flood the log.
    private var lastScreenOCRFailureLoggedAt = Date.distantPast
    /// Last time the shown reading display was revalidated (or
    /// shown); if this goes stale the display is stale by
    /// definition, whatever the scan layer is doing.
    private var lastReadingValidationAt: Date? {
        didSet {
            if lastReadingValidationAt != nil {
                readingValidatedSignature = (source as? CaptureSource)?.latestFullSignature ?? []
            }
        }
    }
    /// The picture's luma grid when the reading display was last
    /// confirmed. During a scan stall the display is kept as long as
    /// the picture has not changed since (note 2215: 64 clears with
    /// reason vision_stalled read as "translation abandoned").
    private var readingValidatedSignature: [UInt8] = []
    private func screenChangedSinceReadingValidation() -> Bool {
        guard let capture = source as? CaptureSource else { return true }
        return CaptureSource.signatureChanged(capture.latestFullSignature, readingValidatedSignature)
    }
    private var healthTimer: Timer?

    /// Notes that the gate has been held for over 45 seconds
    /// without its owner completing, and records the stall
    /// once. It NEVER releases the gate (third review, P1
    /// priority 1): only the owner's own completion may do
    /// that, because a Vision call that never returns is still
    /// inside the framework, and admitting a second one is how
    /// the 41-scan pile-up happened. (45, not 20: a dense menu
    /// screen can keep accurate OCR busy for tens of seconds
    /// legitimately — those dispatches complete and clear the
    /// flag through the normal release.)
    private func noteScreenOCRGateAge() {
        guard screenOCRInFlight, !screenOCRStalled,
              let takenAt = screenOCRGateTakenAt,
              Date().timeIntervalSince(takenAt) > 45 else { return }
        screenOCRStalled = true
        logger.record("screen_ocr_stalled", fields: [:])
    }

    /// Records a full-screen OCR failure, throttled to one
    /// record per minute. A failure is not a success heartbeat
    /// (third review NEW-03): lastScreenOCRSuccessAt is left
    /// alone, so the health tick sees the scan layer as it is.
    private func noteScreenOCRFailure(path: String, error: Error) {
        let now = Date()
        guard now.timeIntervalSince(lastScreenOCRFailureLoggedAt) > 60 else { return }
        lastScreenOCRFailureLoggedAt = now
        logger.record("screen_ocr_failed",
                      fields: ["path": path,
                               "reason": error.localizedDescription])
    }

    /// Takes the gate for a new dispatch and returns its id.
    private func takeScreenOCRGate() -> Int {
        screenOCRInFlight = true
        screenOCRGateTakenAt = Date()
        screenOCRDispatchID += 1
        return screenOCRDispatchID
    }

    /// Releases the gate when the caller still owns it; a stale
    /// completion (its dispatch was invalidated by a recovery)
    /// gets false and must drop its results.
    private func releaseScreenOCRGate(dispatchID: Int) -> Bool {
        guard dispatchID == screenOCRDispatchID else { return false }
        screenOCRInFlight = false
        screenOCRGateTakenAt = nil
        screenOCRStalled = false
        return true
    }
    /// The instruction prompt's three states, kept separate
    /// (third review P1-07): candidate = seen on screen, not
    /// yet stable; translating = a translation is in flight
    /// for exactly this text; shown = its chip is on screen.
    /// Setting the shown text before the translation landed
    /// (the old behaviour) let a vanished prompt's late
    /// translation pass the display guard on stale state.
    var instructionCandidateText = ""
    /// Subtitle lines detected in the last few seconds. The prompt
    /// scan reads the whole screen, so a subtitle's lines appear in
    /// its blocks too; a two-line subtitle splits into one block per
    /// line, and the second line (no speaker colon, too few shared
    /// words with the whole subtitle) passed as an instruction chip
    /// (live 2026-11-28 (Sat) 18:41, "I got a runaway crackhead on
    /// the loose." shown as a chip with the meaning reversed).
    private var recentSubtitleLines: [(at: Date, line: String)] = []
    var instructionTranslatingText = ""
    var instructionShownText = ""
    /// The blocks instructionShownText was last drawn with (source,
    /// translation, bounds) — kept so a prompt whose text stays the same
    /// (promptMatches keeps returning true) but whose bounds move can be
    /// redrawn at its current position without a retranslation. Reset
    /// everywhere instructionShownText is reset.
    var instructionShownResults: [(source: String, translation: String, bounds: CGRect)] = []
    /// Identity of the current instruction translation request
    /// (fourth review P1-07). Text similarity cannot identify a
    /// request: a prompt replaced by a similar one (ABA) would
    /// inherit the old translation. Bumped whenever a request
    /// starts, is cancelled, or its state is cleared.
    var instructionRequestID: UInt64 = 0
    var instructionMissCount = 0
    private var readingBusy = false
    private var collectionToggle: NSButton?
    private var collectionStatus: NSTextField?
    private var collectionMode = false
    private var lastGarbageFrameLogAt: Date = .distantPast
    // Previous ocr_frame's CPU sample, diffed against the current one to
    // log a real per-frame CPU utilization (speed35). nil until the first
    // frame has been sampled, so the first ocr_frame of a run logs
    // cpu_utilization: nil rather than a bogus zero-width delta.
    private var lastCPUSample: ProcessCPUSample?
    private var collectedLines = 0
    private var corpusHandle: FileHandle?
    /// The date stamp of the file corpusHandle writes to; a
    /// session that runs past midnight must roll over to the new
    /// day's file instead of appending to yesterday's (review
    /// item 36).
    private var corpusDateStamp = ""
    /// Corpus durability bookkeeping (fourth review 4R.1):
    /// appends are synchronized in batches, not per entry.
    private var corpusWritesSinceSync = 0
    private var corpusLastSyncAt = Date.distantPast
    private var autoReadTimer: Timer?
    /// Drift guard for the literal at the autoReadTimer call site below
    /// (same pattern as CaptureSource.ocrPollInterval) -- see that call
    /// site's comment for why this is 0.5s, not the previous 2.0s.
    static let autoReadTimerInterval: TimeInterval = 0.5
    private var autoReadBusy = false
    var lastAutoReadFingerprint = ""
    private var autoReadBusySince: Date?
    private var autoReadGeneration = 0
    var autoReadShownFingerprint = ""
    private var autoReadMismatchCount = 0
    var autoReadOverlayShown = false
    private var lastAutoReadAttemptAt = Date.distantPast
    private var lastDetectionAt = Date.distantPast
    var readingPanelAutoShown = false
    private var recordButton: NSButton?
    private var muteRecordToggle: NSButton?
    private var recordDestLabel: NSTextField?
    private var recordingMute = false {
        didSet {
            recordingMuteLock.lock()
            recordingMuteMirror = recordingMute
            recordingMuteLock.unlock()
        }
    }
    private var timerPopUp: NSPopUpButton?
    private var durationField: NSTextField?
    private var durationUnitPopUp: NSPopUpButton?
    private var endTimeField: NSTextField?
    private var recordStatus: NSTextField?
    private var recordTimer: Timer?
    private var recordingStartedAt: Date?
    private var recordingPlannedEnd: Date?
    private var recordingFailureReason: String?
    /// The recording the UI's state belongs to. A result from
    /// any other (detached) recording is logged but never
    /// applied to the live recording's timer or state (third
    /// review P0-02).
    private var currentRecordingID: UUID?
    /// Recordings whose outcome has already been applied, so a
    /// result delivered twice — a manual stop coalescing with
    /// the source's internal stop — is applied exactly once
    /// (third review P0-02). Bounded: only a recent result can
    /// ever be redelivered.
    private var settledRecordingIDs: [UUID] = []
    private func markRecordingSettled(_ id: UUID) {
        settledRecordingIDs.append(id)
        if settledRecordingIDs.count > 16 {
            settledRecordingIDs.removeFirst(settledRecordingIDs.count - 16)
        }
    }
    private var pendingTestSeconds: Double?

    /// SIGUSR1 forces a capture restart (verification of note 2151:
    /// capture and recording must survive a restart). Kept as a
    /// debug hook; nothing in normal use sends this signal.
    private var debugRestartSignal: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGUSR1, SIG_IGN)
        let restartSignal = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        restartSignal.setEventHandler { [weak self] in
            guard let self, let capture = self.source as? CaptureSource else { return }
            self.logger.record("debug_capture_restart_requested", fields: [:])
            capture.debugForceRestart()
        }
        restartSignal.resume()
        debugRestartSignal = restartSignal
        let arguments = CommandLine.arguments
        NSApp.activate(ignoringOtherApps: true)

        do { logger = try DiagnosticLogger() }
        catch {
            let alert = NSAlert()
            alert.messageText = "Diagnostic log could not be created"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        print("Diagnostic log: \(logger.url.path)")
        fflush(stdout)
        collectionMode = UserDefaults.standard.bool(forKey: "collectionMode")
        // Addendum 62: repopulate the reading-mode cache from the last
        // process's disk copy, so a menu/label/book page this Mac already
        // translated does not pay Plamo or Gemma again just because a
        // self-restart or Vision-wedge relaunch happened in between.
        Self.readingCache.load(signature: ReadingPrompt.cacheSignature())

        buildMenu()
        buildControlWindow()

        let model = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Models/plamo-3-translate-0.8b-gguf/plamo-3-translate-0.8b-Q4_K_M.gguf")
        translator = PlamoTranslator(modelURL: model)
        ScreenOCRService.shared.onDiagnostic = { [weak self] name, fields in
            self?.logger.record(name, fields: fields)
        }
        translator.onDiscardedLine = { [weak self] line in
            self?.logger.record("translation_line_discarded", fields: ["text": line])
        }
        translator.onFailedLine = { [weak self] line in
            self?.logger.record("translation_line_failed", fields: ["text": line])
        }
        translator.onNormalized = { [weak self] original, normalized in
            self?.logger.record("slang_normalized",
                                fields: ["original": original, "normalized": normalized])
        }
        translator.onDiagnostic = { [weak self] phase, fields in
            self?.logger.record(phase, fields: fields)
        }
        translator.gemma.onDiagnostic = { [weak self] phase, fields in
            self?.logger.record(phase, fields: fields)
        }
        // Note 1035 C9: with Gemma in use for reading, it is loaded now,
        // not on the first book page. 「Plamo のみ」 never starts it.
        prewarmGemmaIfUsed()
        let gemmaTimer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.updateGemmaStatus() }
        RunLoop.main.add(gemmaTimer, forMode: .common)
        do { try translator.start() }
        catch {
            fputs("Translation startup: \(error.localizedDescription)\n", stderr)
            let alert = NSAlert()
            alert.messageText = "Translation could not start"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        if arguments.dropFirst().first == "--capture" {
            let name: String?
            if let index = arguments.firstIndex(of: "--device"), index + 1 < arguments.count {
                name = arguments[index + 1]
            } else { name = nil }
            startCapture(matching: name)
        } else if let url = fileArgument(arguments: arguments) {
            startFile(url)
        }
        controlWindow?.makeKeyAndOrderFront(nil)
        updateControlUI()
    }

    // MARK: - Input lifecycle

    private func startCapture(matching name: String?) {
        if source != nil { stopInput() }
        let capture: CaptureSource
        do {
            capture = try CaptureSource(matching: name)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Capture device unavailable"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return
        }
        source = capture
        capture.onDiagnostic = { [weak self] name, fields in
            guard let self else { return }
            self.logger.record(name, fields: fields)
            if name == "recording_finish_stalled" {
                // The save is not forced and may still land;
                // this only tells the user it is taking
                // abnormally long (fourth review 1R.2 item 8).
                DispatchQueue.main.async {
                    self.recordStatus?.stringValue =
                        "録画の保存に時間がかかっています…"
                }
            }
        }
        capture.onRecordingFailure = { [weak self] id, reason in
            DispatchQueue.main.async {
                guard let self else { return }
                if let id {
                    // A result or failure for this recording was
                    // already applied: this is a late duplicate
                    // (third review P0-02).
                    if self.settledRecordingIDs.contains(id) { return }
                    if let current = self.currentRecordingID, current != id {
                        // A detached recording failed: log it, but
                        // never disturb the live recording.
                        self.logger.record("recording_failed",
                                           fields: ["reason": reason,
                                                    "detached": true])
                        self.markRecordingSettled(id)
                        return
                    }
                }
                guard self.recordingFailureReason == nil else { return }
                self.recordingFailureReason = reason
                if (self.source as? CaptureSource)?.hasUnfinishedRecording == true {
                    // A finish is still in flight (or not yet
                    // started): join it and let its result carry
                    // the failure reason into the UI.
                    self.finishRecording()
                } else {
                    // The stop already completed through the
                    // source's internal funnel: apply the failure
                    // outcome directly. The outcome carries the
                    // recording's ID; applying it settles the ID
                    // and routes a detached recording's failure
                    // to the log only (fourth review P0).
                    if let id {
                        self.applyRecordingOutcome(.failed(id: id, reason: reason))
                    } else if let current = self.currentRecordingID {
                        self.applyRecordingOutcome(.failed(id: current, reason: reason))
                    } else {
                        self.logger.record("recording_failed",
                                           fields: ["reason": reason])
                    }
                }
            }
        }
        capture.onRecordingFinished = { [weak self] result in
            DispatchQueue.main.async {
                self?.applyRecordingOutcome(.saved(result))
            }
        }
        capture.subtitleTopProvider = { [weak self] in self?.subtitleTopForRecording() ?? 0.16 }
        capture.subtitleTextProvider = { [weak self] in
            self?.subtitleTextForRecording() ?? ""
        }
        // Note 0140: the reading panel is burned in too, unless the
        // "pause subtitles and translation while recording" option is on.
        capture.readingPanelProvider = { [weak self] in
            guard let self, !self.recordingMuteForRecording() else { return [] }
            return ReadingPanel.blocksForRecording()
        }
        capture.platesProvider = { [weak self] in
            guard let self, !self.recordingMuteForRecording() else { return [] }
            return ReadingOverlayWindow.platesForRecording()
        }
        capture.bookProvider = { [weak self] in
            guard let self, !self.recordingMuteForRecording() else { return [] }
            return BookReaderWindow.blocksForRecording()
        }
        logger.record("input_selected", fields: ["kind": "capture",
                                                 "device": capture.deviceName])
        beginInput()
        if let index = CommandLine.arguments.firstIndex(of: "--record-test"),
           index + 1 < CommandLine.arguments.count,
           let seconds = Double(CommandLine.arguments[index + 1]) {
            pendingTestSeconds = seconds
            startRecordTimer()
        }
    }

    private func startFile(_ url: URL) {
        if source != nil { stopInput() }
        source = VideoSource(url: url)
        logger.record("input_selected", fields: ["kind": "recording"])
        beginInput()
    }

    /// A fast-path candidate still held by `detector` when input stops
    /// (EOF or user stop) would otherwise be discarded with no trace at
    /// all: `flush()` finalizes it, but only as text — it carries
    /// neither the confidence nor the top/videoSize a `TranslationJob`
    /// or corpus entry needs, and nothing here tracks a "last" value
    /// for those to substitute safely. Recording it to the diagnostic
    /// log is the one confirmed-subtitle step every other branch
    /// (translation, collection, menu-suppress) already shares, so
    /// this is the furthest it can go without fabricating data.
    /// Not private so it can be driven directly in tests without a
    /// full capture session.
    func flushDetectorAtStop() {
        guard let flushedCandidate = detector.flush() else { return }
        logger.record("fast_path_flushed_at_stop", fields: ["text": flushedCandidate])
    }

    private func stopInput() {
        inputGeneration += 1
        recordTimer?.invalidate()
        recordTimer = nil
        autoReadTimer?.invalidate()
        autoReadTimer = nil
        instructionTimer?.invalidate()
        instructionTimer = nil
        healthTimer?.invalidate()
        healthTimer = nil
        lastReadingValidationAt = nil
        // Display-core slice 3: this hand-written reset never cleared
        // instructionBounds, unlike the other 3 clear sites — a stale
        // chip-avoidance rectangle from this input could then outlive it
        // into the next beginInput (neither stopInput nor beginInput
        // otherwise touches instructionBounds). clearInstructionLane also
        // cancels instructionTask, making the separate cancel further
        // below redundant (removed there).
        clearInstructionLane(reason: "stop_input")
        lastAutoReadFingerprint = ""
        readingPanelAutoShown = false
        pendingTestSeconds = nil
        recordingMute = false
        source?.stop()
        source = nil
        noteSubtitleCleared()
        overlay?.close()
        overlay = nil
        readingOverlay?.close()
        readingOverlay = nil
        readingOverlayShown = false
        instructionOverlay?.close()
        instructionOverlay = nil
        instructionOverlayShown = false
        if let preview {
            preview.delegate = nil
            // A window closed in (or on its way out of) full screen
            // still has an AppKit transition pointing at it: keep
            // it alive well past that transition.
            if preview.styleMask.contains(.fullScreen) {
                retainRetiredWindow(preview)
            }
            preview.close()
        }
        preview = nil
        flushDetectorAtStop()
        detector = SubtitleChangeDetector()
        pending.removeAll()
        translating = false
        // Cancel in-flight work too (review item 8): clearing the queue
        // alone let a running translation finish into the next input.
        translationTask?.cancel()
        translationTask = nil
        readingTask?.cancel()
        readingTask = nil
        autoReadTask?.cancel()
        autoReadTask = nil
        // instructionTask was already cancelled by clearInstructionLane
        // above.
        // The scan busy flags belong to this input; with their
        // tasks cancelled, the flags reset here rather than in
        // the tasks' completions, which must never touch a later
        // input's state (second review P1-02/P1-03). The auto-read
        // generation bump likewise invalidates any completion
        // that outlives its task.
        readingBusy = false
        autoReadBusy = false
        autoReadBusySince = nil
        autoReadGeneration += 1
        instructionBusy = false
        instructionBusySince = nil
        sourceEnded = false
        summaryWritten = false
        updateControlUI()
    }

    private func beginInput() {
        ScreenOCRService.shared.prewarm()
        inputGeneration += 1
        sourceEnded = false
        summaryWritten = false
        speakerLabels = [:]
        // Per-input metrics (review item 30): without a reset, the
        // summary at the end of a video or capture mixed every
        // previous input's counts into this one's.
        detectedLines = 0
        displayedLines = 0
        failedLines = 0
        discardedLines = 0
        translatedLines = 0
        lateLines = 0
        preview = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 960, height: 540),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable],
                           backing: .buffered, defer: false)
        // A programmatic NSWindow releases itself on close() by
        // default; under ARC that is one release too many. Every
        // other window here already opts out; the preview did not,
        // and closing it while it was full screen freed it under
        // the exit transition, whose completion then messaged the
        // dead window: the "group B" crashes in
        // _NSExitFullScreenTransitionController (16:22, 16:32,
        // 16:37, 18:21:58, 20:43:56) and the over-release in the
        // autorelease pool drain ("group A", incl. 19:05).
        preview.isReleasedWhenClosed = false
        preview.title = "FreeCapture — Preparing Vision OCR…"
        preview.contentView = source.contentView
        preview.delegate = self
        preview.center()
        preview.makeKeyAndOrderFront(nil)
        overlay = OverlayWindow(over: preview.contentRect(forFrameRect: preview.frame))
        readingOverlay = ReadingOverlayWindow(over: preview.contentRect(forFrameRect: preview.frame))
        // tracksChipObstacles: false — display-core-inventory.md §9.1 H1.
        // instructionOverlay is the sole reader of chipRectsForObstacles()
        // (main.swift:4071); it must not also write mirroredChipRects or it
        // reads back its own last-drawn chips instead of readingOverlay's.
        instructionOverlay = ReadingOverlayWindow(over: preview.contentRect(forFrameRect: preview.frame),
                                                   tracksChipObstacles: false)

        let generation = inputGeneration
        source.onResult = { [weak self] result, seconds in
            guard let self, self.inputGeneration == generation else { return }
            self.consecutiveOCRErrors = 0
            let cpuSample = ProcessCPUSample.current()
            let cpuUtilization = self.lastCPUSample.flatMap {
                ProcessCPUSampler.utilization(from: $0, to: cpuSample)
            }
            self.lastCPUSample = cpuSample
            self.logger.record("ocr_frame", seconds: seconds,
                               fields: ["text": result.text, "confidence": result.confidence,
                                        "ocr_ms": result.ocrMilliseconds,
                                        "textiness": result.textiness,
                                        "frame_age_ms": result.frameAgeMilliseconds,
                                        "frame_width": result.videoSize.width,
                                        "frame_height": result.videoSize.height,
                                        "cpu_utilization": cpuUtilization as Any,
                                        "boxes": result.lineBoxes.count >= 2
                                            ? result.lineBoxes.map { $0.map { ($0 * 1000).rounded() / 1000 } }
                                            : []])
            // While recording with the mute option on, detection and
            // translation pause entirely: the recording keeps the game's
            // own picture and sound, and the CPU stays free for encoding.
            // Garbage lines are stripped BEFORE change detection
            // (remaining task 3, live 2026-11-28 (Sat) 19:38:58).
            // Signage above the subtitle reads a little differently
            // every frame; while it was part of the detector's input,
            // each jitter counted as a new subtitle and the same
            // dialogue line was retranslated and redisplayed six
            // times in three seconds. Collection mode reads Japanese
            // and keeps the raw text.
            var observedText = result.text
            var frameDropped: [String] = []
            // The plate follows the English's current top (addendum 7).
            if !result.text.isEmpty { self.noteSubtitleTop(result.top) }
            if !self.collectionMode {
                let stripped = Self.stripSubtitleNoise(result.text)
                observedText = stripped.kept.joined(separator: "\n")
                frameDropped = stripped.dropped
                if stripped.kept.isEmpty, !stripped.dropped.isEmpty,
                   Date().timeIntervalSince(self.lastGarbageFrameLogAt) >= 5 {
                    self.lastGarbageFrameLogAt = Date()
                    self.discardedLines += stripped.dropped.count
                    self.logger.record("ui_fragment_discarded", seconds: seconds,
                                       fields: ["text": stripped.dropped.joined(separator: "\n"),
                                                "lines": stripped.dropped.count])
                }
            }
            if !self.recordingMute,
               let changed = self.detector.observe(observedText, at: seconds,
                                                   confidence: result.confidence) {
                print(String(format: "[%7.2f] OCR (%.2f): %@", seconds, result.confidence, changed.replacingOccurrences(of: "\n", with: " | ")))
                self.lastDetectionAt = Date()
                if self.menuScreenActive, Self.looksLikeDialogue(changed) || Self.looksLikeLiveSentence(changed) {
                    // The gate also arms on the in-game phone
                    // (dense and static), where the game renders
                    // real call dialogue as subtitles. A block
                    // carrying a speaker label is live dialogue,
                    // not menu text, and must not be dropped
                    // (supervision check 2026-11-28 (Sat) 17:12:
                    // "You want a problem with me, bro?" was
                    // swallowed whole on the phone screen). The
                    // trade-off — a dialogue-log line with a
                    // label can slip through as a subtitle — is
                    // accepted: the log is a rare, static screen
                    // the reading mode covers, while phone
                    // dialogue is core gameplay.
                    self.logger.record("menu_gate_dialogue_passed", seconds: seconds,
                                       fields: ["text": changed])
                }
                if (self.menuScreenActive || self.bookScreenRecent), !self.phoneScreenRecent,
                   !(Self.looksLikeDialogue(changed) || Self.looksLikeLiveSentence(changed)) {
                    // A text-dense screen (menu, map, dialogue
                    // log) is reading-mode territory: its lines
                    // are not live dialogue. Dropping the job
                    // here keeps a log line from being plastered
                    // over the menu as a subtitle, and keeps the
                    // phantom job from aborting the menu's own
                    // auto read (user report with photo,
                    // 2026-11-28 (Sat)).
                    // Display-lane audit (2026-12-27): !phoneScreenRecent
                    // joined this guard the same way it already guards the
                    // auto-read clear a few lines down (addendum 42). The
                    // menu gate arms on any dense, static screen, phone
                    // included (comment above), and the dialogue/
                    // live-sentence exemption above only catches a
                    // colon-labelled or 5+-word caption — a short video
                    // caption on the phone ("Yeah.", "lol true") is
                    // neither, so it was silently swallowed here as
                    // "menu text" and never reached the subtitle
                    // translator at all, the same root cause addendum 42
                    // already fixed for auto-read's own clear.
                    self.logger.record("subtitle_menu_suppressed", seconds: seconds,
                                       fields: ["text": changed])
                } else if self.collectionMode {
                    self.collectLine(changed, confidence: result.confidence,
                                     top: result.top, videoSize: result.videoSize,
                                     seconds: seconds)
                } else {
                // Interface fragments (weapon names, prompts, signage) are
                // not dialogue: feeding them to the subtitle translator only
                // produces failures and noise, so they are dropped here and
                // left for the future reading mode to handle properly.
                // `changed` is already stripped (see above); the
                // pass here is a no-op guard, and the lines dropped
                // from this frame are reported with the detection.
                let allLines = changed.components(separatedBy: "\n")
                let stripped = Self.stripSubtitleNoise(changed)
                let keptLines = stripped.kept
                let droppedLines = frameDropped + stripped.dropped
                if keptLines.isEmpty {
                    self.discardedLines += allLines.count
                    self.logger.record("ui_fragment_discarded", seconds: seconds,
                                       fields: ["text": changed, "lines": allLines.count])
                } else {
                    if !droppedLines.isEmpty {
                        self.logger.record("ui_fragment_lines", seconds: seconds,
                                           fields: ["dropped": droppedLines.joined(separator: "\n"),
                                                    "from": changed])
                    }
                    let text = keptLines.joined(separator: "\n")
                    self.nextID += 1
                    let job = TranslationJob(id: self.nextID, text: text, seconds: seconds,
                                             confidence: result.confidence, top: result.top,
                                             videoSize: result.videoSize,
                                             lineCount: keptLines.count,
                                             generation: generation,
                                             detectedAt: Date(),
                                             frameAgeMilliseconds: result.frameAgeMilliseconds,
                                             confirmLatencyMs: self.detector.lastConfirmLatencyMs)
                    self.detectedLines += job.lineCount
                    self.noteSubtitleLines(keptLines)
                    // Dialogue started over an auto-read display of
                    // scene text: the display is cleared (menus excepted).
                    // Addendum 42: a phone screen (an email during a
                    // movie, live 2026-12-26 (Sat)) is not scene text;
                    // clearing it 3 s after display made it unreadable.
                    if self.autoReadOverlayShown, !self.menuScreenActive,
                       !self.phoneScreenRecent {
                        self.clearReadingDisplay(reason: "dialogue_started")
                    }
                    self.enqueueTranslationJob(job, atFront: false)
                    self.logger.record("detected", id: job.id, seconds: seconds,
                                       fields: ["text": text, "lines": job.lineCount,
                                                "queue_depth": self.pending.count,
                                                "confirm_latency_ms": job.confirmLatencyMs as Any])
                    self.processNextTranslation()
                }
                }
            } else if self.detector.current.isEmpty {
                // Note 1035 B6: a translation stays long enough to be read
                // (by its length and the user's setting), not just 0.7 s.
                if Date().timeIntervalSince(self.lastDisplayAt) > self.minimumHold {
                    self.overlay?.clear()
                    self.noteSubtitleCleared()
                }
            }
        }
        source.onError = { [weak self] error in
            guard let self, self.inputGeneration == generation else { return }
            fputs("Vision OCR: \(error)\n", stderr)
            self.logger.record("ocr_error", fields: ["reason": error.localizedDescription])
            // Watchdog: a run of OCR failures means the Vision stack is
            // stuck, not that one frame was bad. Reset the OCR engine and
            // keep going instead of failing every later frame the same way.
            if !(error is CaptureError) {
                self.consecutiveOCRErrors += 1
                if self.consecutiveOCRErrors >= 5 {
                    self.logger.record("ocr_watchdog",
                                       fields: ["consecutive_errors": self.consecutiveOCRErrors,
                                                "action": "reset_ocr"])
                    self.source.resetOCR()
                    self.consecutiveOCRErrors = 0
                }
            }
            // Capture restarts exhausted: twice on 2026-11-28 (Sat)
            // (18:20, 20:43) a relaunched successor lost its frames
            // 16 s in, while a fresh process captured normally right
            // after. Hand over to a fresh process instead of
            // stopping at a modal alert — unless a recording needs
            // this process, or one such relaunch already happened in
            // the last two minutes (no loop); then the alert path.
            if case CaptureError.restartExhausted = error,
               !self.recordingMute, !CaptureRecorder.hasAnyUnfinishedRecording,
               Date().timeIntervalSince1970
                   - UserDefaults.standard.double(forKey: "lastCaptureRelaunchAt") > 120 {
                UserDefaults.standard.set(Date().timeIntervalSince1970,
                                          forKey: "lastCaptureRelaunchAt")
                // Note 2151: no app relaunch for capture exhaustion;
                // CaptureSource keeps restarting with a backoff and
                // never delivers this error any more.
                return
            }
            if error is CaptureError, !self.captureAlertShown {
                self.captureAlertShown = true
                let alert = NSAlert()
                alert.messageText = "Capture failed"
                alert.informativeText = error.localizedDescription
                alert.runModal()
                // Clear the dead input so the user can start again right
                // away (e.g. after approving a permission prompt) instead
                // of having to quit the app first.
                self.captureAlertShown = false
                self.stopInput()
                self.updateControlUI()
            }
        }
        source.onReady = { [weak self] in
            guard let self, self.inputGeneration == generation else { return }
            self.preview.title = self.source is CaptureSource ?
                "FreeCapture — Live Capture" : "FreeCapture — Recording"
            self.logger.record("input_ready")
        }
        source.onEnd = { [weak self] in
            // A late end notification from a replaced source
            // must not mark the NEW input ended (third review
            // P2-15): every stop and begin bumps the
            // generation, so a stale notification is
            // recognised by it alone.
            guard let self, self.inputGeneration == generation else { return }
            self.sourceEnded = true
            self.logger.record("source_end")
            self.writeSummaryIfReady()
            self.updateControlUI()
        }
        source.setJapaneseOCR(collectionMode)
        autoReadTimer?.invalidate()
        // Speed pass (2027-01-02): this was 2.0s, which silently capped
        // every cadence maybeAutoRead's own inner gate (lastAutoReadAttemptAt,
        // ~line 3446) tries to run at -- including the phone's intended 1.0s
        // fast path (addendum 6), which could never fire faster than this
        // outer tick regardless of its own threshold. 0.5s matches
        // instructionTimer's own tick rate just below; the inner gate still
        // enforces the real 1.0s/2.5s minimum spacing before any OCR is
        // dispatched, so this only lets that existing throttle actually
        // reach its own intended cadence instead of being rounded up to the
        // next 2-second boundary. Measured live (session-3762CCB0,
        // 2027-01-02): phone_plates content repeating unchanged every ~2s
        // for 30+s, and reading_auto_check itself never firing faster than
        // 2s even while phoneScreenRecent was true throughout.
        autoReadTimer = Timer.scheduledTimer(withTimeInterval: Self.autoReadTimerInterval, repeats: true) {
            [weak self] _ in self?.maybeAutoRead()
        }
        instructionTimer?.invalidate()
        // 0.5 s while prompts are on screen, 1 s otherwise (addendum 5).
        instructionTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.instructionTick += 1
            if self.instructionTick % 2 == 0 || Date().timeIntervalSince(self.promptSeenAt) < 5 {
                self.scanForInstruction()
            }
        }
        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) {
            [weak self] _ in self?.healthTick()
        }
        source.start()
        updateControlUI()
    }

    /// The one way into the subtitle queue (third review
    /// P2-01): fresh detections and retries alike pass the same
    /// cap and the same expiry. Retries used to re-enter with a
    /// bare insert at the front — no cap, no age check — so a
    /// struggling translator could pile stale retries ahead of
    /// live dialogue. The cap itself is review item 16: a
    /// stalled translator otherwise lets the queue grow without
    /// bound. A job older than twenty seconds is not a live
    /// subtitle anymore; either way the dropped job is counted
    /// as late, never silently.
    /// Whether a job's source line is still the subtitle on screen.
    /// A late translation is shown as long as this holds (note 2157:
    /// a line whose translation never comes reads as abandoned).
    private func isOnScreen(_ job: TranslationJob) -> Bool {
        let current = detector.current.components(separatedBy: "\n")
        return Self.matchesSubtitleLines(job.text, current)
    }

    /// Expired: older than twenty seconds AND no longer on screen.
    private func isExpired(_ job: TranslationJob) -> Bool {
        Date().timeIntervalSince(job.detectedAt) > 20 && !isOnScreen(job)
    }

    private func enqueueTranslationJob(_ job: TranslationJob, atFront: Bool) {
        if isExpired(job) {
            lateLines += job.lineCount
            logger.record("translation_dropped_late", id: job.id,
                          seconds: job.seconds,
                          fields: ["text": job.text,
                                   "lines": job.lineCount,
                                   "reason": "expired"])
            return
        }
        if pending.count >= 24 {
            // Drop the oldest job whose line has left the screen;
            // only if every queued line is still showing, the oldest.
            let index = pending.firstIndex(where: { !isOnScreen($0) }) ?? 0
            let stale = pending.remove(at: index)
            lateLines += stale.lineCount
            logger.record("translation_dropped_late", id: stale.id,
                          seconds: stale.seconds,
                          fields: ["text": stale.text,
                                   "lines": stale.lineCount,
                                   "reason": "queue_cap"])
        }
        if atFront {
            pending.insert(job, at: 0)
        } else {
            pending.append(job)
        }
    }

    private func processNextTranslation() {
        guard !translating else { return }
        guard !pending.isEmpty else { writeSummaryIfReady(); return }
        let job = pending.removeFirst()
        // Expiry is verified again at dequeue (fourth review
        // 4R.1): a job that was fresh when enqueued can wait
        // behind a struggling translator past its twenty
        // seconds, and translating it would only produce a
        // stale line. It is counted late, never silently, and
        // the next job gets its turn.
        if isExpired(job) {
            lateLines += job.lineCount
            logger.record("translation_dropped_late", id: job.id,
                          seconds: job.seconds,
                          fields: ["text": job.text,
                                   "lines": job.lineCount,
                                   "reason": "expired_at_dequeue"])
            processNextTranslation()
            return
        }
        translating = true
        logger.record("translation_started", id: job.id, seconds: job.seconds,
                      fields: ["attempt": job.attempt, "queue_depth": pending.count])
        translationTask = Task { [weak self] in
            guard let self else { return }
            do {
                // Plamo access is serialized by priority
                // (fourth review 4R.1): subtitles hold the top
                // priority, so this waits only for a lower-
                // priority request already in flight. A
                // cancelled wait is a cancellation, not a
                // translation failure.
                // Same line, same translation (note 1035 A2): a line
                // read again (the same speech re-detected two seconds
                // later came back with another wording at 07:44) reuses
                // its first translation for fifteen minutes.
                let rawTranslation: String
                if let reused = Self.subtitleCache.value(for: job.text) {
                    rawTranslation = reused
                    self.logger.record("subtitle_translation_reused", id: job.id, seconds: job.seconds, fields: [:])
                } else {
                    guard await self.translationScheduler.acquire(priority: .subtitle) else {
                        throw CancellationError()
                    }
                    let previous = await MainActor.run { self.previousSubtitleContext() }
                    do {
                        rawTranslation = try await PlamoTranslator.$previousSubtitle.withValue(previous) {
                            try await self.translator.translate(job.text)
                        }
                    } catch {
                        self.translationScheduler.release()
                        throw error
                    }
                    self.translationScheduler.release()
                    Self.subtitleCache.store(rawTranslation, for: job.text)
                }
                await MainActor.run {
                    // The input was stopped or replaced while this job
                    // was translating: its result belongs to a video that
                    // is gone, so it is dropped, never displayed. The
                    // stale completion changes NOTHING else (fourth
                    // review 2R.2): the newer input owns the translating
                    // flag and the queue — clearing the flag here let
                    // this old task start a second translation alongside
                    // the new input's.
                    guard job.generation == self.inputGeneration else {
                        return
                    }
                    // Expiry is verified a third time, at the
                    // display gate (fourth review 4R.1): a
                    // translation that finished past the job's
                    // twenty seconds is not shown, however good
                    // it is — the moment it belonged to is gone.
                    // The job is counted late and the queue
                    // moves on.
                    if self.isExpired(job) {
                        self.lateLines += job.lineCount
                        self.logger.record("translation_dropped_late", id: job.id,
                                           seconds: job.seconds,
                                           fields: ["text": job.text,
                                                    "lines": job.lineCount,
                                                    "reason": "expired_at_display"])
                        self.translating = false
                        self.processNextTranslation()
                        return
                    }
                    let translation = Self.normalizeKnownNames(Self.normalizeSpanishCue(
                        self.unifySpeakerLabels(source: job.text,
                                                translation: rawTranslation,
                                                jobID: job.id)))
                    // The translation exists from here on, whether
                    // or not it ends up on screen (review: keep
                    // translated and displayed as separate metrics).
                    self.translatedLines += translation
                        .components(separatedBy: "\n").count
                    if Self.hasPoliteForm(translation) {
                        self.logger.record("quality_note", id: job.id, seconds: job.seconds,
                                           fields: ["kind": "polite_form",
                                                    "translation": translation])
                    }
                    if self.overlaysActive {
                        self.overlay?.show(translation, above: job.top, videoSize: job.videoSize,
                                           avoiding: self.instructionOverlayShown
                                               ? self.instructionBounds : [])
                        self.noteSubtitleShown(translation)
                        // Counted only when actually shown, by the
                        // lines of the translation itself (review
                        // item 29): with subtitles off this used to
                        // count displays that never happened.
                        self.displayedLines += translation
                            .components(separatedBy: "\n").count
                    }
                    self.lastDisplayAt = Date()
                    // Dialogue is back on screen: an auto-shown reading
                    // panel is stale now, so it steps aside. A panel the
                    // user opened manually stays.
                    if self.readingPanelAutoShown {
                        self.readingPanel?.orderOut(nil)
                        self.readingPanelAutoShown = false
                        self.lastAutoReadFingerprint = ""
                    }
                    // The in-place chips sit on the video itself, so a
                    // subtitle display replaces them (for a manual read
                    // the panel still holds the text).
                    if self.readingOverlayShown {
                        self.readingOverlay?.orderOut(nil)
                        self.bookReader?.orderOut(nil)
                        self.readingOverlayShown = false
                    }
                    self.logger.record("displayed", id: job.id, seconds: job.seconds,
                                       fields: ["translation": translation, "lines": job.lineCount,
                                                "overlay_visible": self.overlay?.isVisible ?? false,
                                                "queue_depth": self.pending.count,
                                                "display_latency_ms": job.frameAgeMilliseconds +
                                                    Date().timeIntervalSince(job.detectedAt) * 1_000,
                                                "confirm_latency_ms": job.confirmLatencyMs as Any])
                    print("Translation: \(translation)")
                    self.lastSubtitleForContext = (job.text, translation, Date())
                    self.minimumHold = DisplaySettings.minimumHold(for: translation)
                    self.translating = false
                    // Every detected block gets a visible interval, including fast changes.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                        self?.processNextTranslation()
                    }
                }
            } catch {
                await MainActor.run {
                    // Same ownership rule as the success path
                    // (fourth review 2R.2): a stale failure
                    // changes nothing — no flag reset, no retry,
                    // no failure count against the new input.
                    guard job.generation == self.inputGeneration else {
                        return
                    }
                    // A cancelled job is neither garbage nor a
                    // failure and is never retried (third review,
                    // cancellation propagation): the underlying
                    // URLSession request was already cancelled
                    // with the task.
                    if error is CancellationError {
                        self.translating = false
                        self.processNextTranslation()
                        return
                    }
                    // OCR noise is not a translation failure: the block was
                    // never a subtitle, so it leaves the queue quietly and is
                    // counted separately in the summary.
                    if case TranslationError.garbageInput = error {
                        self.discardedLines += job.lineCount
                        self.logger.record("translation_discarded", id: job.id,
                                           seconds: job.seconds,
                                           fields: ["text": job.text])
                        self.translating = false
                        self.processNextTranslation()
                        return
                    }
                    self.logger.record("translation_error", id: job.id, seconds: job.seconds,
                                       fields: ["attempt": job.attempt,
                                                "reason": error.localizedDescription])
                    // Note 2157: a detected line must not vanish
                    // silently. OCR junk is still dropped (showing it
                    // would be worse). A transport or server failure
                    // (e.g. HTTP 500) keeps retrying while the line is
                    // on screen; a line the model will not render in
                    // Japanese is not shown at all (addendum 34
                    // supersedes the shown-as-original rule).
                    let isGarbage: Bool
                    if case TranslationError.garbageInput = error { isGarbage = true } else { isGarbage = false }
                    let isContent: Bool
                    if case TranslationError.untranslatedOutput = error { isContent = true } else { isContent = false }
                    if isGarbage {
                        self.failedLines += job.lineCount
                    } else if job.attempt < 2
                                || (!isContent && job.attempt < 6 && self.isOnScreen(job)) {
                        var retry = job
                        retry.attempt += 1
                        self.enqueueTranslationJob(retry, atFront: job.attempt < 2)
                    } else {
                        self.failedLines += job.lineCount
                        // Addendum 34 (user decision 2026-12-08
                        // (Tue)): a line that never became Japanese
                        // is not shown. The （英語のまま） fallback
                        // put the failure itself on screen; the
                        // previous subtitle stays until its own
                        // expiry instead, and the line is logged
                        // for the post-play mining pass.
                        self.logger.record("translation_not_shown", id: job.id,
                                           seconds: job.seconds,
                                           fields: ["text": job.text,
                                                    "reason": error.localizedDescription])
                        fputs("Translation failed for line \(job.id): \(error.localizedDescription)\n", stderr)
                    }
                    self.translating = false
                    self.processNextTranslation()
                }
            }
        }
    }

    /// True when a detected block carries a speaker-labelled
    /// dialogue line ("Local: You want a problem with me, bro?").
    /// Menu and map text in the subtitle band is labels, prices
    /// and place cards — a 1–3 word capitalized label, a colon
    /// and actual speech after it is the shape of a subtitle,
    /// not of a menu row. Used to exempt live dialogue from the
    /// menu gate (see the onResult handler).
    private static func looksLikeDialogue(_ text: String) -> Bool {
        for rawLine in text.components(separatedBy: "\n") {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("-") {
                line = String(line.dropFirst())
                    .trimmingCharacters(in: .whitespaces)
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let label = line[line.startIndex..<colon]
            let rest = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
            guard rest.count >= 2 else { continue }
            let words = label.split(separator: " ")
            guard (1...3).contains(words.count) else { continue }
            let labelOK = words.allSatisfy { word in
                word.first?.isUppercase == true
                    && word.allSatisfy {
                        $0.isLetter || $0 == "'" || $0 == "-" || $0 == "."
                    }
            }
            if labelOK { return true }
        }
        return false
    }

    /// A full sentence is live speech even without a speaker label:
    /// TV news and most mission dialogue carry none, and the menu
    /// gate dropped them wholesale whenever a static screen (the
    /// room with the TV on) kept the gate armed (live 2026-12-02
    /// (Wed): 18 Weazel News lines eaten as subtitle_menu_suppressed
    /// while the gate was armed by the unchanging room). Menu rows
    /// are short capitalised labels; a line of five or more words
    /// whose letters are mostly lowercase is a sentence, not a row.
    /// A dialogue-log line can pass too — the same accepted
    /// trade-off as the speaker-label exemption above: live speech
    /// matters more than the rare log line that slips through.
    private static func looksLikeLiveSentence(_ text: String) -> Bool {
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard words.count >= 5 else { continue }
            let letters = line.filter(\.isLetter)
            guard letters.count >= 15 else { continue }
            let lower = letters.filter(\.isLowercase).count
            if lower * 2 > letters.count { return true }
        }
        return false
    }

    /// True when a line is a user-interface fragment rather than dialogue:
    /// a few words with no lowercase letters and no sentence punctuation
    /// ("PICK UP", "RANGE", "L1 BASEBALL BAT"), or a short parenthesized
    /// scrap such as "(Ti)". Shouted dialogue keeps its punctuation and
    /// speaker lines keep their colon, so both survive the filter.
    /// Splits OCR text into dialogue lines and screen-text lines:
    /// the per-line UI and garbage rules, then the block-level stray
    /// rules (SubtitleNoiseFilter).
    static func stripSubtitleNoise(_ text: String) -> (kept: [String], dropped: [String]) {
        // A lone letter after the sentence's end is an OCR scrap
        // ("…I have to know. o" -> 「知らなきゃ。o」, note 0109).
        // Sound descriptions in square brackets ("[glass shatters]",
        // note 0213) are removed; a line that was only that goes.
        let lines = text.components(separatedBy: "\n")
            .map { line -> String in
                line.replacingOccurrences(of: #"\s*\[[^\]]*\]\s*"#, with: " ",
                                          options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
            }
            .filter { !$0.isEmpty }
            .map { line -> String in
                line.replacingOccurrences(of: #"([.!?…])\s+[A-Za-z]$"#, with: "$1",
                                          options: .regularExpression)
            }
        let isFragment: (String) -> Bool = {
            isUIFragmentLine($0) || SubtitleNoiseFilter.isGarbageLine($0) || isCutPreviewLine($0)
                || isSoundDescription($0) || isCreditLine($0)
        }
        var kept = lines.filter { !isFragment($0) }
        var dropped = lines.filter { isFragment($0) }
        // A credits frame: the names around a role line go too (addendum 7).
        if lines.contains(where: isCreditLine) {
            dropped += kept.filter { !$0.contains(":") }
            kept = kept.filter { $0.contains(":") }
        }
        let strays = Set(SubtitleNoiseFilter.strayLineIndices(kept))
        if !strays.isEmpty {
            dropped += strays.sorted().map { kept[$0] }
            kept = kept.enumerated().filter { !strays.contains($0.offset) }.map(\.element)
        }
        return (kept, dropped)
    }

    /// A sound or music description (addendum 7): "[♪ Had a Dad - Jane's
    /// Addiction ♪]" was shown as 「♪ 親父がいる － ジェーンの中毒 ♪」, "[music
    /// ends] S" as 「音楽は終わる S」. Music marks, a line wrapped in brackets
    /// (even with one bracket lost), or a bare sound word with no speaker.
    static let soundWords: Set<String> = [
        "music", "song", "laughs", "laughing", "chuckles", "sighs", "grunts", "groans", "screams", "screaming",
        "panting", "gasps", "coughs", "sniffs", "crying", "sobbing", "whispers", "whistles", "urinating",
        "vomiting", "snoring", "applause", "cheering", "gunshot", "gunshots", "explosion", "siren", "sirens",
        "phone rings", "phone ringing", "doorbell", "knocking", "engine", "tires screech", "glass shatters",
        "music ends", "music playing", "music continues", "music stops", "indistinct chatter", "chatter",
        "static", "beeping", "silence", "inaudible", "indistinct"]
    static func isSoundDescription(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.contains("♪") || t.contains("♫") { return true }
        if t.hasPrefix("[") || t.hasSuffix("]") || (t.hasPrefix("(") && t.hasSuffix(")")) { return true }
        guard !t.contains(":") else { return false }
        let letters = String(t.lowercased().filter { (c: Character) in c.isLetter || c == " " })
        let words: [String] = letters.components(separatedBy: " ").filter { $0.count > 1 }
        let core = words.joined(separator: " ")
        return soundWords.contains(core)
    }

    /// Film or show credits (addendum 7: an in-game film's credits got a
    /// reading plate, 「オリジナルアイデアに基づく ヨハネス ZUCH」).
    static let creditWords = ["written by", "directed by", "starring", "produced by", "executive producer",
                              "music by", "screenplay", "based on an original idea", "original idea by",
                              "director of photography", "edited by", "casting by", "story by", "created by",
                              "co-starring", "featuring", "special thanks", "in association with", "presents"]
    static func isCreditLine(_ line: String) -> Bool {
        let t = line.lowercased()
        return creditWords.contains { t.contains($0) }
    }

    /// A phone list preview read as a subtitle (note 2352 P1-7: "my rum i..."
    /// became the subtitle 「俺のラムを…」 over Shirley's row): no speaker,
    /// starts in lowercase, four words or fewer, cut with "...".
    static func isCutPreviewLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasSuffix("...") || trimmed.hasSuffix("…"), !trimmed.contains(":"),
              let first = trimmed.first, first.isLowercase else { return false }
        return trimmed.split(separator: " ").count <= 4
    }

    private static func isUIFragmentLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        // Prices, clocks and handles are machine tokens, not dialogue:
        // strip digits, currency signs and punctuation and at most one
        // letter remains ("$10,016", "12:27", "$856 C"). The comma in
        // "$10,016" used to exempt it via the punctuation rule below,
        // so this check has to run first. A lone "@handle" is the same
        // kind of token (in-game social-media bylines ride the subtitle
        // band and burned a translation attempt every few seconds).
        let lettersOnly = trimmed.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        if lettersOnly.count <= 1 { return true }
        if trimmed.hasPrefix("@"), !trimmed.contains(" ") { return true }
        if trimmed.range(of: #"^\([A-Za-z0-9]{1,3}\)$"#, options: .regularExpression) != nil {
            return true
        }
        if trimmed.range(of: #"^[^:]{1,24}:\s"#, options: .regularExpression) != nil {
            return false
        }
        let words = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard trimmed.range(of: "[.!?,]", options: .regularExpression) == nil else { return false }
        // Title-Case screen text: place-name cards and labels ("Laval 214",
        // "Pelican Valley", "48 Te") are not all-caps, so the rule below
        // misses them. When every word starts with a capital (or has no
        // letters, like a route number) and none starts lowercase, it is
        // signage, not dialogue: real dialogue almost always carries a
        // lowercase function word or sentence punctuation. The cap is
        // six words, not four: a weapon pickup prompt carries a
        // button hint in front ("+ L1 KLOSE K17 PISTOL" is five
        // words) and the old cap let it through as a subtitle five
        // times in one session (2026-11-28 (Sat)).
        if (2...6).contains(words.count),
           words.allSatisfy({ word in
               guard let first = word.first else { return true }
               return first.isUppercase || !first.isLetter
           }) {
            return true
        }
        // A single Title-Case word is a place card too:
        // "Crosstown" and "Downtown" were shown as subtitles
        // on 2026-11-28 (Sat) 16:47 because the rule above
        // starts at two words. The six-letter floor keeps
        // one-word dialogue and character names ("Jason",
        // "Lucia", "Sorry") out of the filter; district
        // names are longer.
        if words.count == 1, let word = words.first,
           word.count >= 6,
           let first = word.first, first.isUppercase,
           word.dropFirst().contains(where: { $0.isLowercase }) {
            return true
        }
        guard words.count <= 4 else { return false }
        guard trimmed.range(of: "[a-z]", options: .regularExpression) == nil else { return false }
        guard trimmed.range(of: "[A-Z0-9]", options: .regularExpression) != nil else { return false }
        return true
    }

    /// Keeps one Japanese rendering per English speaker label for the whole
    /// session: the first translation seen wins, and later variants are
    /// rewritten to it before display, so a character never changes name
    /// between lines.
    private func unifySpeakerLabels(source: String, translation: String, jobID: Int) -> String {
        let sourceLines = source.components(separatedBy: "\n")
        var translatedLines = translation.components(separatedBy: "\n")
        guard sourceLines.count == translatedLines.count else { return translation }
        for index in sourceLines.indices {
            guard let speaker = Self.speakerLabel(of: sourceLines[index]) else { continue }
            let line = translatedLines[index]
            guard let separator = line.range(of: "：") ?? line.range(of: ": ") else { continue }
            var label = String(line[line.startIndex..<separator.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            var prefix = ""
            if label.hasPrefix("- ") {
                prefix = "- "
                label = String(label.dropFirst(2))
            }
            guard !label.isEmpty, label.count <= 16 else { continue }
            let rest = String(line[separator.upperBound...])
                .trimmingCharacters(in: .whitespaces)
            if let canonical = speakerLabels[speaker] {
                if canonical != label {
                    translatedLines[index] = prefix + canonical + "：" + rest
                    logger.record("speaker_unified", id: jobID,
                                  fields: ["speaker": speaker, "from": label, "to": canonical])
                }
            } else {
                speakerLabels[speaker] = label
            }
        }
        return translatedLines.joined(separator: "\n")
    }

    /// The game's "In Spanish:" cue comes back as 「スペイン語で：」, a
    /// second colon right after the speaker's that reads like another
    /// name (「地元の連中：スペイン語で：運転がクソだな！」). It is
    /// rendered as a bracketed cue instead: 「地元の連中：（スペイン語）運転がクソだな！」 (C6).
    static func normalizeSpanishCue(_ translation: String) -> String {
        translation.replacingOccurrences(
            of: #"スペイン語で\s*[：:]\s*"#, with: "（スペイン語）",
            options: .regularExpression)
    }

    /// The English speaker label at the start of a source line, if any
    /// ("Manager" in "Manager: Please...", also after a "- " marker).
    private static func speakerLabel(of line: String) -> String? {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("- ") { text = String(text.dropFirst(2)) }
        guard let colon = text.range(of: ": ") else { return nil }
        let label = String(text[text.startIndex..<colon.lowerBound])
        // "In Spanish:" is a cue in front of the line, not a speaker
        // (C6, 2026-11-28 (Sat)): it must not claim a name slot.
        if label.lowercased() == "in spanish" { return nil }
        guard !label.isEmpty, label.count <= 24,
              label.range(of: #"^[A-Za-z0-9][A-Za-z0-9 .'-]*$"#, options: .regularExpression) != nil
        else { return nil }
        return label
    }

    /// Polite です/ます endings read as a register slip in shouted or
    /// pleading dialogue. Flagged in the log for the quality audit only;
    /// the displayed text is not altered.
    private static func hasPoliteForm(_ translation: String) -> Bool {
        translation.components(separatedBy: "\n").contains {
            $0.contains("です") || $0.contains("ます。") || $0.contains("ます！") ||
                $0.hasSuffix("ます") || $0.contains("ました")
        }
    }

    private func writeSummaryIfReady() {
        guard sourceEnded, !translating, pending.isEmpty, !summaryWritten else { return }
        summaryWritten = true
        logger.record("summary", fields: ["detected_lines": detectedLines,
                                          "displayed_lines": displayedLines,
                                          "translated_lines": translatedLines,
                                          "failed_lines": failedLines,
                                          "discarded_lines": discardedLines,
                                          "late_lines": lateLines])
    }

    /// A video file named on the command line, if any. Interactive use goes
    /// through the control window's open panel; launch never forces a dialog.
    private func fileArgument(arguments: [String]) -> URL? {
        if let path = arguments.dropFirst().first(where: { !$0.hasPrefix("--") }) {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            if FileManager.default.fileExists(atPath: url.path) { return url }
            let alert = NSAlert()
            alert.messageText = "Recording not found"
            alert.informativeText = url.path
            alert.runModal()
            return nil
        }
        let local = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("misuzu_demo.mp4")
        if FileManager.default.fileExists(atPath: local.path) { return local }
        return nil
    }

    func windowWillClose(_ notification: Notification) {
        // Closing the preview stops the input and returns to the control
        // window; quitting is explicit (menu, Cmd+Q, or the 終了 button).
        if (notification.object as? NSWindow) === preview {
            stopInput()
            controlWindow?.makeKeyAndOrderFront(nil)
        }
    }

    /// Quitting mid-recording must not kill the writer before it has
    /// finished: an unfinished MP4 has no index and will not play.
    /// Termination waits (through .terminateLater) until the recording
    /// is safely on disk.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Any unfinished recording holds the quit, not just the
        // current input's: a recording detached by an input switch
        // or a closed preview is unreachable through `source`, and
        // quitting used to kill its save mid-write (third review
        // P0-01). The current input's recording is stopped here;
        // detached finishes complete on their own, and the wait
        // ends when the process-wide registry empties.
        guard CaptureRecorder.hasAnyUnfinishedRecording else {
            logger.flush()
            return .terminateNow
        }
        recordTimer?.invalidate()
        recordTimer = nil
        if let capture = source as? CaptureSource, capture.hasUnfinishedRecording {
            capture.stopRecording { [weak self] outcome in
                self?.applyRecordingOutcome(outcome)
            }
        }
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { timer in
            guard !CaptureRecorder.hasAnyUnfinishedRecording else { return }
            timer.invalidate()
            self.logger.flush()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        source?.stop()
        translator?.stop()
        overlay?.close()
        // close(), not flush() (fourth review 4R.1): logging
        // ends here — drain, synchronize and close the file
        // in order instead of leaving the handle to deinit.
        logger.close()
    }

    func applicationDidResignActive(_ notification: Notification) {
        // The overlays deliberately stay up while the app is
        // inactive: during play the user is on the PS5, not on
        // this Mac, and any click on another Mac window used to
        // order the subtitle overlay out — translations kept
        // being produced but were never seen (overlay_visible=
        // false for whole dialogue scenes, 2026-11-28 (Sat),
        // reported live as the subtitles having "died"). The
        // panels are click-through and non-activating with
        // hidesOnDeactivate = false; persistence is their design.
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        alignOverlay()
    }

    func windowDidMove(_ notification: Notification) { alignOverlay() }
    func windowDidResize(_ notification: Notification) { alignOverlay() }
    func windowDidMiniaturize(_ notification: Notification) {
        guard (notification.object as? NSWindow) == preview else { return }
        // §9.1 fix: this orderOut used to leave OverlaySuppression.suppressed
        // untouched (alignOverlay's own occlusion-driven suppression returns
        // at its isMiniaturized guard, main.swift:7587, before ever reaching
        // its `suppressed = !previewVisible` line) and never called
        // clearInstructionLane. scanForInstruction does not check
        // isMiniaturized, so a candidate scanned while minimized could still
        // reach handleInstructionCandidate's instructionOverlay?.show() call
        // (main.swift:4288, 4401) and have it actually draw/orderFrontRegardless
        // — a chip floating independent of the minimized preview, on top of
        // whatever app is now in front. Fixed by setting `suppressed = true`
        // here too, matching alignOverlay's occlusion branch (7597-7603)
        // exactly: show()/showPlates() on all three lanes (OverlayWindow.swift:36,
        // ReadingOverlay.swift:81,100) no-op while suppressed, same as when the
        // preview is merely occluded. Deliberately NOT calling
        // clearInstructionLane: the occlusion branch doesn't reset
        // instructionOverlayShown/instructionBounds/instructionMissCount
        // either (7598-7603 only orderOut's and returns), so lane state is
        // preserved the same way here — clearInstructionLane is reserved for
        // the empty-candidate/TTL/hideAllOverlays/stopInput sites (main.swift:4191),
        // a different, heavier reset this path has never used. On
        // windowDidDeminiaturize, alignOverlay() (called below) recomputes
        // `suppressed = !previewVisible` from the live occlusion state and
        // re-fronts each window whose Shown flag is still true (7623-7630) —
        // no separate unsuppress step needed here.
        if instructionOverlayShown {
            logger.record("instruction_hidden_miniaturize",
                          fields: ["chip_shown": instructionOverlayShown,
                                   "miss_count": instructionMissCount])
        }
        OverlaySuppression.suppressed = true
        overlay.orderOut(nil); readingOverlay?.orderOut(nil); instructionOverlay?.orderOut(nil)
    }
    func windowDidDeminiaturize(_ notification: Notification) { alignOverlay() }
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard (notification.object as? NSWindow) == preview else { return }
        logger.record("overlay_occlusion",
                      fields: ["visible": preview?.occlusionState.contains(.visible) ?? false])
        alignOverlay()
    }
    func windowDidEnterFullScreen(_ notification: Notification) { alignOverlay() }
    func windowDidExitFullScreen(_ notification: Notification) { alignOverlay() }

    // MARK: - Control window and menu

    private func heading(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func caption(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .tertiaryLabelColor
        return label
    }

    private func buildMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(NSMenuItem(title: "FreeCaptureについて",
                                   action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                                   keyEquivalent: ""))
        appMenu.addItem(.separator())
        let show = NSMenuItem(title: "コントロールを表示", action: #selector(showControlWindow),
                              keyEquivalent: "0")
        show.target = self
        appMenu.addItem(show)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "FreeCaptureを終了",
                                   action: #selector(NSApplication.terminate(_:)),
                                   keyEquivalent: "q"))
        NSApp.mainMenu = mainMenu
    }

    private func buildControlWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "FreeCapture"
        window.isReleasedWhenClosed = false

        let titleLabel = NSTextField(labelWithString: "FreeCapture")
        titleLabel.font = .systemFont(ofSize: 22, weight: .bold)
        let subtitleLabel = caption("キャプチャ映像の英語字幕を、その場で日本語に訳して重ねます")
        let header = NSStackView(views: [titleLabel, subtitleLabel])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 2

        let captureButton = NSButton(title: "キャプチャで開始（PS5）", target: self,
                                     action: #selector(startCaptureFromUI))
        captureButton.bezelStyle = .rounded
        captureButton.bezelColor = .controlAccentColor
        captureStartButton = captureButton
        let fileButton = NSButton(title: "動画ファイルを開く…", target: self,
                                  action: #selector(openFileFromUI))
        fileButton.bezelStyle = .rounded
        fileStartButton = fileButton
        let inputRow = NSStackView(views: [captureButton, fileButton])
        inputRow.orientation = .horizontal
        inputRow.spacing = 8

        let status = NSTextField(labelWithString: "入力を選んでください")
        status.textColor = .secondaryLabelColor
        inputStatusLabel = status

        let toggle = NSButton(checkboxWithTitle: "字幕を表示", target: self,
                              action: #selector(toggleSubtitles))
        toggle.state = subtitlesEnabled ? .on : .off
        subtitleToggle = toggle
        let masterToggle = NSButton(checkboxWithTitle: "翻訳の表示（字幕・チップ・読む表示）をオンにする",
                                    target: self, action: #selector(toggleOverlay))
        masterToggle.state = overlayEnabled ? .on : .off
        overlayToggle = masterToggle

        let snapButton = NSButton(title: "表示中を画像で保存", target: self,
                                  action: #selector(saveSnapshot))
        snapButton.bezelStyle = .rounded
        snapButton.isEnabled = false
        snapshotButton = snapButton
        let snapStatus = caption("")
        snapshotStatus = snapStatus
        let snapRow = NSStackView(views: [snapButton, snapStatus])
        snapRow.orientation = .horizontal
        snapRow.spacing = 8

        let collectToggle = NSButton(checkboxWithTitle: "収集モード（日本語字幕を記録）",
                                     target: self, action: #selector(toggleCollection))
        collectToggle.state = UserDefaults.standard.bool(forKey: "collectionMode") ? .on : .off
        collectionToggle = collectToggle
        let collectStatus = caption(UserDefaults.standard.bool(forKey: "collectionMode")
            ? "日本語字幕を記録します" : Self.collectionHint)
        collectionStatus = collectStatus

        let readButton = NSButton(title: "画面の文字を翻訳", target: self,
                                  action: #selector(translateScreen))
        readButton.bezelStyle = .rounded
        readButton.isEnabled = false
        readingButton = readButton
        let readStatus = caption("")
        readingStatus = readStatus
        let readingRow = NSStackView(views: [readButton, readStatus])
        readingRow.orientation = .horizontal
        readingRow.spacing = 8
        let readingCaption = caption("メニュー・店舗の購入画面・ゲーム内スマホなど、字幕以外の画面の文字をまとめて訳し、画面上の原文の隣と別パネルに表示します")
        let readingSettings = buildReadingSettings()

        let quitButton = NSButton(title: "終了", target: self, action: #selector(quitApp))
        quitButton.bezelStyle = .rounded

        var views: [NSView] = [header,
                               NSBox(), heading("入力"), inputRow, status,
                               NSBox(), heading("字幕と翻訳"), masterToggle, toggle, snapRow, collectToggle, collectStatus,
                               NSBox(), heading("読むモード（画面全体の文字）"), readingRow, readingCaption]
        views += readingSettings
        views += [NSBox(), heading("表示（文字の大きさと表示時間）")] + buildDisplaySettings()
        views += [
                               NSBox(), heading("録画（キャプチャ入力のとき）")]
        views += buildRecordControls()
        views += [NSBox(), quitButton]

        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        // Note 2352 P0-1: the controls grew taller than the screen and the
        // lower settings (display, recording) could not be reached. They
        // now sit in a scroll view; the window is resizable, never taller
        // than the screen's visible area, and keeps its place and size
        // across launches.
        let content = FlippedView()
        content.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = content
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            content.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            content.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
        ])
        window.contentView = scroll
        let fitting = stack.fittingSize
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        window.contentMinSize = NSSize(width: max(500, fitting.width + 40), height: 300)
        window.setContentSize(NSSize(width: max(500, fitting.width + 40),
                                     height: min(visible.height - 40, fitting.height + 32)))
        window.center()
        // Saved position and size, then clamped to the screen in case the
        // display changed since (or the saved frame came from an older,
        // taller window).
        window.setFrameAutosaveName("FreeCaptureControlWindow")
        window.setFrame(Self.clampedFrame(window.frame, to: visible), display: false)
        controlWindow = window
    }

    /// A frame moved and shrunk to lie inside `visible` (note 2352 P0-1).
    static func clampedFrame(_ frame: NSRect, to visible: NSRect) -> NSRect {
        var f = frame
        f.size.height = min(f.height, visible.height)
        f.size.width = min(f.width, visible.width)
        f.origin.y = min(max(f.origin.y, visible.minY), visible.maxY - f.height)
        f.origin.x = min(max(f.origin.x, visible.minX), visible.maxX - f.width)
        return f
    }

    private func updateControlUI() {
        let canStart = source == nil || sourceEnded
        captureStartButton?.isEnabled = canStart
        fileStartButton?.isEnabled = canStart
        snapshotButton?.isEnabled = source != nil
        readingButton?.isEnabled = source != nil && !readingBusy
        let isCapture = source is CaptureSource
        recordButton?.isEnabled = isCapture
        timerPopUp?.isEnabled = isCapture
        durationField?.isEnabled = isCapture
        durationUnitPopUp?.isEnabled = isCapture
        endTimeField?.isEnabled = isCapture
        if let capture = source as? CaptureSource {
            inputStatusLabel?.stringValue = "キャプチャ中: \(capture.deviceName)"
        } else if source != nil {
            inputStatusLabel?.stringValue = sourceEnded ? "再生が終了しました" : "動画ファイルを再生中"
        } else {
            inputStatusLabel?.stringValue = "入力を選んでください"
        }
    }

    @objc private func startCaptureFromUI() { startCapture(matching: nil) }

    @objc private func openFileFromUI() {
        let panel = NSOpenPanel()
        panel.message = "Choose a recording with English subtitles"
        panel.allowedContentTypes = [.movie, .mpeg4Movie]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { startFile(url) }
    }

    /// Reading-mode settings (note 0746): the work's atmosphere (always in
    /// the reading prompt), the tone, the reading engine, and the switch
    /// that keeps scene text (signs, posters, neon) out of the auto read.
    private func buildReadingSettings() -> [NSView] {
        let prompt = ReadingPrompt.current()
        let atmosphereLabel = caption("作品の雰囲気（読むモードの翻訳に毎回渡します。登場人物と一人称のルールは自動で足します）")
        let field = NSTextField(string: prompt.atmosphere)
        field.usesSingleLineMode = false
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.lineBreakMode = .byWordWrapping
        field.font = .systemFont(ofSize: 12)
        field.target = self
        field.action = #selector(saveAtmosphere)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: 440).isActive = true
        field.heightAnchor.constraint(equalToConstant: 62).isActive = true
        atmosphereField = field
        let save = NSButton(title: "雰囲気を保存", target: self, action: #selector(saveAtmosphere))
        save.bezelStyle = .rounded
        let reset = NSButton(title: "初期の文に戻す", target: self, action: #selector(resetAtmosphere))
        reset.bezelStyle = .rounded
        let buttons = NSStackView(views: [save, reset])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let tone = NSPopUpButton(frame: .zero, pullsDown: false)
        tone.addItems(withTitles: ["原文通り", "控えめ（性器などの直接表現を言い換える・配信向け）"])
        tone.selectItem(at: prompt.tone == .mild ? 1 : 0)
        tone.target = self
        tone.action = #selector(changeTone)
        tonePopUp = tone
        let toneRow = NSStackView(views: [NSTextField(labelWithString: "セリフのトーン"), tone])
        toneRow.orientation = .horizontal
        toneRow.spacing = 8

        let engine = NSPopUpButton(frame: .zero, pullsDown: false)
        engine.addItems(withTitles: ["本・雑誌は Gemma 4 12B、他は Plamo（既定）",
                                     "Plamo 0.8B のみ",
                                     "Gemma 4 12B（読むモードすべて・試験）"])
        engine.selectItem(at: prompt.engine == .bookGemma ? 0 : prompt.engine == .plamo ? 1 : 2)
        engine.item(at: 2)?.isEnabled = GemmaEngine.isInstalled
        engine.autoenablesItems = false
        engine.target = self
        engine.action = #selector(changeEngine)
        enginePopUp = engine
        let engineRow = NSStackView(views: [NSTextField(labelWithString: "読むモードの翻訳エンジン"), engine])
        engineRow.orientation = .horizontal
        engineRow.spacing = 8

        let gemmaLabel = caption("")
        gemmaMemoryLabel = gemmaLabel
        let signs = NSButton(checkboxWithTitle: "看板・ポスター・ネオンは訳さない（メニュー・スマホ・本・本体の画面だけ自動で読む）",
                             target: self, action: #selector(toggleSigns))
        signs.state = signsExcluded ? .on : .off
        return [atmosphereLabel, field, buttons, caption(ReadingPrompt.firstPersonRule), toneRow, engineRow,
                gemmaLabel, signs]
    }

    /// Display settings (note 1035 B7): sizes and times the user picks.
    private func buildDisplaySettings() -> [NSView] {
        func row(_ title: String, _ choices: [(String, Double)], key: String, fallback: Double) -> NSView {
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            let current = UserDefaults.standard.double(forKey: key) > 0 ? UserDefaults.standard.double(forKey: key) : fallback
            for (index, choice) in choices.enumerated() {
                popup.addItem(withTitle: choice.0)
                popup.lastItem?.representedObject = [key, choice.1] as [Any]
                if abs(choice.1 - current) < 0.001 { popup.selectItem(at: index) }
            }
            popup.target = self
            popup.action = #selector(changeDisplaySetting(_:))
            let stack = NSStackView(views: [NSTextField(labelWithString: title), popup])
            stack.orientation = .horizontal
            stack.spacing = 8
            return stack
        }
        return [row("字幕の文字サイズ", DisplaySettings.scaleChoices, key: DisplaySettings.subtitleScaleKey, fallback: 1),
                row("字幕の最低表示時間", DisplaySettings.holdChoices, key: DisplaySettings.subtitleHoldKey, fallback: 1),
                row("読む表示の文字サイズ", DisplaySettings.scaleChoices, key: DisplaySettings.readingScaleKey, fallback: 1),
                row("読む表示のページ送り", DisplaySettings.pageChoices, key: DisplaySettings.pageSecondsKey, fallback: 8),
                caption("読む表示は文字を下限より小さくせず、入りきらない分はページに分けて自動で送ります")]
    }

    @objc private func changeDisplaySetting(_ sender: NSPopUpButton) {
        guard let pair = sender.selectedItem?.representedObject as? [Any],
              let key = pair.first as? String, let value = pair.last as? Double else { return }
        UserDefaults.standard.set(value, forKey: key)
        logger.record("display_setting_changed", fields: ["setting": key, "value": value])
        overlay?.contentView?.needsDisplay = true
    }

    private func prewarmGemmaIfUsed() {
        guard ReadingPrompt.current().engine != .plamo, GemmaEngine.isInstalled, let translator else { return }
        Task.detached { await translator.gemma.prewarm() }
    }

    private func updateGemmaStatus() {
        guard let label = gemmaMemoryLabel, let translator else { return }
        switch translator.gemma.status {
        case .stopped:
            label.stringValue = ReadingPrompt.current().engine == .plamo
                ? "Gemma 4 12B: 停止中（Plamo のみ）" : "Gemma 4 12B: 停止中"
        case .starting:
            label.stringValue = "Gemma 4 12B: 読み込み中…"
        case .ready(let bytes):
            label.stringValue = String(format: "Gemma 4 12B: 待機中・メモリ約 %.1f GB", Double(bytes) / 1_073_741_824)
        }
    }

    @objc private func saveAtmosphere() {
        let text = atmosphereField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        UserDefaults.standard.set(text, forKey: ReadingPrompt.atmosphereKey)
        Self.readingCache.clear()
        logger.record("reading_setting_changed", fields: ["setting": "atmosphere", "chars": text.count])
    }

    @objc private func resetAtmosphere() {
        UserDefaults.standard.removeObject(forKey: ReadingPrompt.atmosphereKey)
        atmosphereField?.stringValue = ReadingPrompt.defaultAtmosphere
        Self.readingCache.clear()
        logger.record("reading_setting_changed", fields: ["setting": "atmosphere", "reset": true])
    }

    @objc private func changeTone() {
        let tone: ReadingPrompt.Tone = tonePopUp?.indexOfSelectedItem == 1 ? .mild : .original
        UserDefaults.standard.set(tone.rawValue, forKey: ReadingPrompt.toneKey)
        Self.readingCache.clear()
        logger.record("reading_setting_changed", fields: ["setting": "tone", "value": tone.rawValue])
    }

    @objc private func changeEngine() {
        let index = enginePopUp?.indexOfSelectedItem ?? 0
        let engine: ReadingPrompt.Engine = index == 0 ? .bookGemma : index == 1 ? .plamo : .gemma
        UserDefaults.standard.set(engine.rawValue, forKey: ReadingPrompt.engineKey)
        Self.readingCache.clear()
        if engine == .plamo { translator?.gemma.stop() } else { prewarmGemmaIfUsed() }
        updateGemmaStatus()
        logger.record("reading_setting_changed", fields: ["setting": "engine", "value": engine.rawValue])
    }

    @objc private func toggleSigns(_ sender: NSButton) {
        signsExcluded = sender.state == .on
        UserDefaults.standard.set(signsExcluded, forKey: "signsExcluded")
        logger.record("reading_setting_changed", fields: ["setting": "signs_excluded", "value": signsExcluded])
    }

    @objc private func toggleSubtitles() {
        subtitlesEnabled = subtitleToggle?.state == .on
        UserDefaults.standard.set(subtitlesEnabled, forKey: "subtitlesEnabled")
        if !overlaysActive { hideAllOverlays(reason: "subtitles_off") }
    }

    @objc private func toggleOverlay() {
        overlayEnabled = overlayToggle?.state == .on
        UserDefaults.standard.set(overlayEnabled, forKey: "overlayEnabled")
        logger.record("overlay_switch", fields: ["on": overlayEnabled])
        if !overlaysActive { hideAllOverlays(reason: "overlay_off") }
    }

    /// Everything off the screen at once (note 0232).
    private func hideAllOverlays(reason: String) {
        overlay?.clear()
        noteSubtitleCleared()
        overlay?.orderOut(nil)
        if readingOverlayShown || readingPanelAutoShown { clearReadingDisplay(reason: reason) }
        readingPanel?.orderOut(nil)
        readingOverlay?.orderOut(nil)
        bookReader?.orderOut(nil)
        // Display-core slice 3: this used to be gated on
        // instructionOverlayShown alone, so a candidate/translating-only
        // state (no chip drawn yet) survived this call untouched — its
        // in-flight instructionTask could still land after overlays were
        // turned off and pass the completion guard (requestID/
        // candidateText both still matching), redisplaying the chip.
        // clearInstructionLane is unconditional and idempotent, so this
        // now also catches that case.
        clearInstructionLane(reason: reason)
    }

    @objc private func showControlWindow() {
        controlWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func quitApp() { NSApp.terminate(nil) }

    // MARK: - Collection mode

    @objc private func toggleCollection() {
        collectionMode = collectionToggle?.state == .on
        UserDefaults.standard.set(collectionMode, forKey: "collectionMode")
        source?.setJapaneseOCR(collectionMode)
        // The detector's confirmation state is language-specific; start
        // clean so half-confirmed English candidates cannot leak through.
        // flush() is deliberately not called here: this is a live mode
        // switch, not the EOF/stop flush() is documented for, and a
        // candidate flushed here would have to skip the translation/
        // corpus pipeline outside the OCR closure anyway (no confidence/
        // top/videoSize available at this call site).
        detector = SubtitleChangeDetector()
        logger.record("collection_mode", fields: ["on": collectionMode])
        collectionStatus?.stringValue = collectionMode
            ? "日本語字幕を記録します" : Self.collectionHint
    }

    private static let collectionHint =
        "日本語版を遊ぶときにONにすると、日本語字幕をそのまま記録します（翻訳はしません）。用語辞典のもとになります"

    /// Collection mode: the Japanese edition is on screen, so a confirmed
    /// subtitle block is recorded to the corpus instead of translated,
    /// and shown as-is so the user can see what was captured.
    private func collectLine(_ text: String, confidence: Float, top: CGFloat,
                             videoSize: CGSize, seconds: TimeInterval) {
        // Only lines actually written count as recorded: a failed write
        // used to be counted anyway, reporting a corpus that was not
        // there.
        if appendCorpus(text: text, confidence: confidence) {
            collectedLines += text.components(separatedBy: "\n").count
        }
        if overlaysActive {
            overlay?.show(text, above: top, videoSize: videoSize)
            noteSubtitleShown(text)
        }
        lastDisplayAt = Date()
        logger.record("collected", seconds: seconds,
                      fields: ["text": text, "confidence": confidence,
                               "total": collectedLines])
        collectionStatus?.stringValue = "記録済み \(collectedLines) 行（Application Support/GTAOverlay/corpus）"
    }

    /// Appends one entry to today's corpus file
    /// (~/Library/Application Support/GTAOverlay/corpus/corpus-<date>.jsonl).
    /// Corpus data stays on this machine, like the slang dictionary; it is
    /// never part of the repository.
    private func appendCorpus(text: String, confidence: Float) -> Bool {
        let stampFormatter = DateFormatter()
        stampFormatter.dateFormat = "yyyy-MM-dd"
        stampFormatter.locale = Locale(identifier: "en_US_POSIX")
        let todayStamp = stampFormatter.string(from: Date())
        do {
            if corpusHandle != nil, corpusDateStamp != todayStamp {
                // The session crossed midnight: yesterday's file
                // stops here (review item 36).
                try? corpusHandle?.close()
                corpusHandle = nil
            }
            if corpusHandle == nil {
                try openCorpusFile(stamp: todayStamp)
            }
            let entry: [String: Any] = ["ts": ISO8601DateFormatter().string(from: Date()),
                                        "text": text, "confidence": confidence]
            var data = try JSONSerialization.data(withJSONObject: entry)
            data.append(contentsOf: [0x0A])
            do {
                // The throwing write replaces FileHandle.write, whose
                // failure was invisible here: the entry was counted as
                // recorded whether it reached the disk or not.
                try writeCorpus(data)
            } catch {
                // One reopen-and-retry (fourth review 4R.1): a
                // handle can go stale under a live session, and a
                // single transient failure should not end
                // collection for the day.
                try? corpusHandle?.close()
                corpusHandle = nil
                try openCorpusFile(stamp: todayStamp)
                try writeCorpus(data)
            }
            return true
        } catch {
            // A write that fails even after the reopen is not
            // transient: record it and stop collecting, rather
            // than failing every line for the rest of the
            // session (fourth review 4R.1).
            logger.record("corpus_error", fields: ["reason": error.localizedDescription])
            try? corpusHandle?.close()
            corpusHandle = nil
            collectionMode = false
            collectionStatus?.stringValue = "記録を停止しました（書き込みエラー）"
            return false
        }
    }

    /// Opens today's corpus file for appending, validating its
    /// tail first (see validateCorpusTail).
    private func openCorpusFile(stamp: String) throws {
        let dir = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/GTAOverlay/corpus")
        try FileManager.default.createDirectory(at: dir,
                                                withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("corpus-\(stamp).jsonl")
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: file)
        validateCorpusTail(file: file, handle: handle, stamp: stamp)
        handle.seekToEndOfFile()
        corpusHandle = handle
        corpusDateStamp = stamp
        corpusWritesSinceSync = 0
        corpusLastSyncAt = Date()
    }

    /// Validates the tail of a corpus file before appending
    /// (fourth review 4R.1): a crash mid-write leaves a torn
    /// final line with no closing newline, and appending behind
    /// it would glue the next entry onto the fragment and
    /// corrupt both. The fragment is moved aside to
    /// corpus-quarantine-<date>.log and the file is truncated
    /// at the last complete line. Only the last 64 KB are
    /// examined; if no newline exists in that window the cut
    /// point cannot be located safely and the file is left as
    /// it is.
    private func validateCorpusTail(file: URL, handle: FileHandle, stamp: String) {
        let size = handle.seekToEndOfFile()
        guard size > 0 else { return }
        let tailStart = size > 65_536 ? size - 65_536 : 0
        handle.seek(toFileOffset: tailStart)
        guard let tail = try? handle.read(upToCount: Int(size - tailStart)),
              !tail.isEmpty, tail.last != 0x0A else { return }
        guard let newline = tail.lastIndex(of: 0x0A) else {
            // No complete line inside the examined window:
            // only a fully examined file (tailStart == 0) has a
            // known cut point — the whole file is one fragment.
            guard tailStart == 0 else { return }
            quarantineCorpusFragment(tail, stamp: stamp)
            handle.truncateFile(atOffset: 0)
            logger.record("corpus_quarantined", fields: ["bytes": tail.count])
            return
        }
        let cut = tailStart + UInt64(newline + 1)
        let fragment = tail.suffix(from: newline + 1)
        guard !fragment.isEmpty else { return }
        quarantineCorpusFragment(Data(fragment), stamp: stamp)
        handle.truncateFile(atOffset: cut)
        logger.record("corpus_quarantined", fields: ["bytes": fragment.count])
    }

    private func quarantineCorpusFragment(_ fragment: Data, stamp: String) {
        let dir = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/GTAOverlay/corpus")
        let file = dir.appendingPathComponent("corpus-quarantine-\(stamp).log")
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        handle.seekToEndOfFile()
        try? handle.write(contentsOf: fragment + Data([0x0A]))
        try? handle.close()
    }

    /// Writes one corpus entry, synchronizing in batches
    /// (fourth review 4R.1): every 32 entries or 5 seconds, so
    /// a crash loses at most a few seconds of collection
    /// instead of everything since the file was opened.
    private func writeCorpus(_ data: Data) throws {
        guard let handle = corpusHandle else {
            throw CocoaError(.fileWriteUnknown)
        }
        try handle.write(contentsOf: data)
        corpusWritesSinceSync += 1
        if corpusWritesSinceSync >= 32
            || Date().timeIntervalSince(corpusLastSyncAt) >= 5 {
            try handle.synchronize()
            corpusWritesSinceSync = 0
            corpusLastSyncAt = Date()
        }
    }

    // MARK: - Reading mode

    /// Whole-screen UI labels whose natural Japanese is a fixed phrase,
    /// not a literal translation (the user's rule: no katakana calques
    /// like ロック for LOCKED). Matched per line, case-insensitively,
    /// before the line is sent to the translator.
    private static let readingFixedTerms: [String: String] = [
        "locked": "施錠中",
        "unlocked": "施錠が外れている",
        "sold out": "売り切れ",
        "equipped": "装備中",
        "back": "戻る",
        "confirm": "決定",
        "cancel": "キャンセル",
        "select": "選択",
        "buy": "購入する",
        "sell": "売却する",
        "exit": "閉じる",
        // Map location card heading (user decision 2026-11-28 (Sat) 19:36).
        "features": "特徴",
        "open": "開く",
        "close": "閉じる"
    ]

    /// The fixed terms actually used: the built-ins above, overridden and
    /// extended by reading-terms.json in Application Support when present
    /// (same pattern as slang.json), so the dictionary can grow without a
    /// rebuild. Keys in the file are matched case-insensitively.
    private static let readingTerms: [String: String] = {
        var terms = readingFixedTerms
        let url = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/GTAOverlay/reading-terms.json")
        if let data = try? Data(contentsOf: url),
           let extra = try? JSONDecoder().decode([String: String].self, from: data) {
            for (key, value) in extra { terms[key.lowercased()] = value }
        }
        return terms
    }()

    /// Known wrong renderings of a proper noun already fixed in
    /// reading-terms.json, keyed by the garbled form that reached
    /// display ("ゲルホ恩" for ゲルホーン, live report): the model (or a
    /// retranslation of the same line later in a session) does not
    /// always use the dictionary's exact katakana even when the source
    /// term is known, so the garbled form is caught and rewritten here
    /// after translation rather than before it. Same Application
    /// Support override pattern as reading-terms.json / slang.json.
    private static let nameVariants: [String: String] = {
        var variants = ["ゲルホ恩": "ゲルホーン"]
        let url = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/GTAOverlay/name-variants.json")
        if let data = try? Data(contentsOf: url),
           let extra = try? JSONDecoder().decode([String: String].self, from: data) {
            for (key, value) in extra { variants[key] = value }
        }
        return variants
    }()

    /// Rewrites any known garbled proper-noun spelling to its dictionary
    /// form, wherever it appears in already-translated Japanese text —
    /// subtitles and reading mode alike, since both can retranslate the
    /// same source term independently and get different spellings.
    static func normalizeKnownNames(_ translation: String) -> String {
        var result = translation
        for (variant, canonical) in nameVariants where result.contains(variant) {
            result = result.replacingOccurrences(of: variant, with: canonical)
        }
        return result
    }

    /// Reading mode, manual trigger: OCR the whole current frame,
    /// translate every text block, and list source + translation in the
    /// side panel. Shop screens and menus stay out of the subtitle
    /// pipeline; this is where they belong.
    @objc private func translateScreen() {
        guard let source, let frame = source.latestFrame, !readingBusy else { return }
        // Note 2352 P0-3: an automatic read already translating this screen
        // is joined, not run a second time (at 14:46:24 every block was
        // translated twice, once by each).
        if autoReadBusy {
            readingStatus?.stringValue = "自動の読み取りに合流しました（表示まで少しお待ちください）"
            logger.record("reading_manual_joined_auto", fields: [:])
            return
        }
        // The manual read shares the one-at-a-time full-screen OCR
        // gate with the auto reader and the instruction scan
        // (second review P1-01): concurrent Vision passes starved
        // the pipeline into a freeze once before, so a press that
        // finds the gate taken is dropped — with the status saying
        // why — instead of piling another OCR onto the stack.
        noteScreenOCRGateAge()
        guard !screenOCRInFlight else {
            readingStatus?.stringValue = screenOCRStalled
                ? "読み取りが応答していません（自動で復旧します）"
                : "他の読み取りが実行中です"
            return
        }
        let dispatchID = takeScreenOCRGate()
        // The generation is captured before the OCR starts, not
        // after it completes (second review P1-02): a completion
        // from a previous input must neither show its results nor
        // reset the new input's busy state.
        let generation = inputGeneration
        readingBusy = true
        readingButton?.isEnabled = false
        readingStatus?.stringValue = "読み取り中…"
        logger.record("reading_started", fields: [:])
        let recentBook = screenKindTracker.stable == .book
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let ocrBlocks: [ScreenOCR.Block]
            do {
                // Raw lines; joining comes after the screen rules (note 0022:
                // joined before them, two phone bubbles became one block).
                ocrBlocks = try ScreenOCRService.shared.recognizeBlocks(frame)
            } catch {
                DispatchQueue.main.async {
                    guard self.releaseScreenOCRGate(dispatchID: dispatchID) else { return }
                    // A failed OCR is not a success heartbeat
                    // (third review NEW-03): the failure is
                    // recorded as scan-layer health regardless of
                    // generation, but the UI below belongs to the
                    // input that asked for the read.
                    self.noteScreenOCRFailure(path: "manual", error: error)
                    guard self.inputGeneration == generation else { return }
                    self.readingBusy = false
                    self.readingButton?.isEnabled = true
                    self.readingStatus?.stringValue = "読み取りに失敗しました"
                    self.logger.record("reading_error",
                                       fields: ["reason": error.localizedDescription])
                }
                return
            }
            // The same screen rules as the automatic read (note 2352).
            let manualScreen = Self.screenRulesThenJoin(ocrBlocks, analysis: ScreenAnalysis.analyze(frame),
                                                        recentBook: recentBook)
            // Note (display-core-inventory.md §9.2 H1): the auto-read sweep
            // (maybeAutoRead) already runs its selected blocks through
            // dedupedBlocks before translation, dropping Vision's duplicate
            // overlapping-box OCR of the same line. This manual read built
            // its block list the same way but never did — a manual press on
            // a screen with that OCR artifact showed the line twice (a
            // short sentence split "two patterns, left and right" in book
            // mode, or a repeated plate/chip elsewhere). No downstream step
            // here removes same-text duplicates by content: CoverPlates and
            // PhonePlates only skip a candidate whose bounds overlap one
            // already placed, which a non-overlapping duplicate box slips
            // past, and the gameplay chip view (ReadingLabelsView) draws
            // every item it is given with no content-based filtering at
            // all.
            let blocks = Self.dedupedBlocks(Self.isBookScreen(manualScreen.blocks) ? manualScreen.blocks
                : Self.readableBlocks(manualScreen.blocks, phone: manualScreen.phone))
            DispatchQueue.main.async {
                guard self.releaseScreenOCRGate(dispatchID: dispatchID) else { return }
                // The success stamp belongs to the input that
                // asked for the read: a stale completion releases
                // the gate and nothing more (third review NEW-04).
                guard self.inputGeneration == generation else { return }
                self.lastScreenOCRSuccessAt = Date()
                let bookPage = Self.isBookScreen(blocks)
                self.readingTask = Task { [weak self] in
                    guard let self else { return }
                    var results: [(source: String, translation: String, bounds: CGRect)] = []
                    for block in blocks {
                        if Task.isCancelled { return }
                        var translation = await self.translateReadingBlock(block.text,
                                                                           priority: .manualReading,
                                                                           book: bookPage)
                        // acc26: a manual re-read of the same screen within
                        // the cache's failure TTL otherwise got the stored
                        // "" back silently, with no retry at all -- unlike
                        // every auto-reading call site, which already tries
                        // once more (retryFailed: true) when the first
                        // result is empty.
                        if translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            translation = await self.translateReadingBlock(block.text,
                                                                           priority: .manualReading,
                                                                           book: bookPage, retryFailed: true)
                        }
                        results.append((source: block.text, translation: translation,
                                        bounds: block.bounds))
                    }
                    DispatchQueue.main.async {
                        // The input changed while this screen was
                        // being translated: these results describe
                        // a screen that is gone (review item 28).
                        // They are dropped without touching the new
                        // input's state; stopInput owns the flags.
                        guard self.inputGeneration == generation else { return }
                        self.readingBusy = false
                        self.readingButton?.isEnabled = true
                        self.readingStatus?.stringValue = "\(results.count)件のテキストを訳しました"
                        self.logger.record("reading_displayed", fields: ["blocks": results.count])
                        self.presentReading(results, phoneRect: manualScreen.phoneRect, ocrFrame: frame,
                                            gameplay: !manualScreen.phone && Self.isGameplayScreen(blocks),
                                            videoSize: CGSize(width: CGFloat(frame.width),
                                                                       height: CGFloat(frame.height)))
                        self.readingOverlayShown = true
                        self.lastReadingValidationAt = Date()
                        self.readingShownFingerprint = Self.screenFingerprint(blocks)
                        self.readingMismatchCount = 0
                        self.logger.record("reading_overlay_displayed",
                                           fields: ["blocks": results.count, "manual": true,
                                                    "window": "manual",
                                                    "generation": self.inputGeneration])
                    }
                }
            }
        }
    }

    /// Automatic reading mode: menu, shop and phone screens must be
    /// translated like subtitles, without the user pressing anything
    /// (user requirement). While the subtitle pipeline is idle, the
    /// current frame is OCR'd whole every few seconds; when the screen
    /// holds a menu-like amount of text whose content changed since the
    /// last auto-read, it is translated and shown in the panel. When the
    /// text goes away, the auto-shown panel hides itself.
    /// Idle thinning for the full-screen scans (note 2158): with no
    /// subtitle text for 8 s and no reading chip, panel or
    /// instruction chip up (those need their revalidating scans),
    /// a scan is skipped while the whole picture has not changed
    /// since this path's last scan — but never for more than 5 s.
    private var lastScanSignature: [String: [UInt8]] = [:]
    private var lastScanAt: [String: Date] = [:]
    private var scanSkipLogged: [String: Date] = [:]
    private func screenScanIdleSkip(path: String) -> Bool {
        guard let capture = source as? CaptureSource else { return false }
        let signature = capture.latestFullSignature
        let idle = capture.secondsSinceSubtitleText > 8
            && !readingOverlayShown && !readingPanelAutoShown && !instructionOverlayShown
        let recent = Date().timeIntervalSince(lastScanAt[path] ?? .distantPast) < 5
        if idle, recent, let previous = lastScanSignature[path],
           !CaptureSource.signatureChanged(signature, previous) {
            if Date().timeIntervalSince(scanSkipLogged[path] ?? .distantPast) > 30 {
                scanSkipLogged[path] = Date()
                logger.record("screen_scan_idle_skip", fields: ["path": path])
            }
            return true
        }
        lastScanSignature[path] = signature
        lastScanAt[path] = Date()
        return false
    }

    private func maybeAutoRead() {
        // Note 0232: the automatic read follows the overlay switch and
        // "字幕を表示"; with either off it does not even scan.
        guard overlaysActive else { return }
        // Addendum 5: while gameplay prompts are on screen, the prompt scan
        // has the screen OCR to itself (LIFT / LOWER switch in about a second).
        // Addendum 10: a menu / map screen keeps its prompts up the whole
        // time it is open, so the deferral starved its auto read entirely —
        // the map's tooltip card was never read on 2026-12-02 (Wed) while
        // RECENTER / 2D VIEW kept promptSeenAt fresh. Menu screens are the
        // reading path's own territory; the deferral is for gameplay only.
        if Date().timeIntervalSince(promptSeenAt) < 3, !menuScreenActive {
            // §9.1 diagnostic (display-lane audit, flapping-hypothesis
            // candidate e, d7019c5): this early return is the only
            // thing standing between this autoReadTimer tick (0.5s as
            // of the 2027-01-02 speed pass, was 2.0s) and the OCR pass
            // below that refreshes lastSystemScreenAt/lastPhoneScreenAt
            // (3697-3698 as of d7019c5) — while promptSeenAt keeps
            // resetting, those two stamps can go stale without the code
            // that would refresh them ever running. Logging their
            // elapsed time here, alongside the return, lets a future
            // log readthrough line this run of returns up against a
            // stale-looking systemScreenRecent/phoneScreenRecent read
            // at instruction_skipped_menu, instruction_skipped_phone
            // or instruction_lane_cleared. Bounded at 1 record per
            // autoReadTimer tick (2/s max now, never tighter). No
            // behavior change: the return itself is unchanged.
            let now = Date()
            logger.record("auto_read_deferred_by_prompt",
                          fields: ["prompt_elapsed": now.timeIntervalSince(promptSeenAt),
                                   "menu_active": menuScreenActive,
                                   "system_elapsed": Self.elapsedOrUnset(lastSystemScreenAt, now: now),
                                   "phone_elapsed": Self.elapsedOrUnset(lastPhoneScreenAt, now: now)])
            return
        }
        // Watchdog: a translation task that never finishes would wedge
        // autoReadBusy forever and freeze whatever chips are on screen.
        // Addendum 39: 25 s abandoned a 17-block Gemma book page after
        // 4 blocks (live 2026-12-26 (Sat)); book pages display
        // progressively, so long is not wedged. And a watchdog cancel
        // clears the fingerprint, or the same screen is never retried.
        if autoReadBusy, let since = autoReadBusySince,
           Date().timeIntervalSince(since) > 180 {
            autoReadGeneration += 1
            autoReadTask?.cancel()
            autoReadTask = nil
            autoReadBusy = false
            autoReadBusySince = nil
            lastAutoReadFingerprint = ""
            logger.record("reading_auto_watchdog", fields: [:])
        }
        noteScreenOCRGateAge()
        guard let source, !collectionMode, !recordingMute,
              !readingBusy, !autoReadBusy, !screenOCRInFlight,
              !translating, pending.isEmpty,
              (detector.current.isEmpty || menuScreenActive),
              // Not during dialogue (23:10-23:19: scene text in a
              // shop scene was auto-read in the gaps between lines and
              // redrawn 84 times over 9 minutes). The phone and other
              // menus count as menus and stay readable.
              menuScreenActive || Date().timeIntervalSince(lastDetectionAt) > 10,
              // 2.5s, was 5: with the 2s timer the old value
              // put a fresh menu's translation up to ~6s out
              // ("display is slow", user report 2026-11-28
              // (Sat) 16:46). Scans are Vision-gated now, so
              // the extra attempts cannot pile up performs.
              // 1 s while the phone is up (addendum 6: fast path), else 2.5 s.
              Date().timeIntervalSince(lastAutoReadAttemptAt) > (Date().timeIntervalSince(phoneSeenAt) < 5 ? 1.0 : 2.5),
              !screenScanIdleSkip(path: "auto_read"),
              let frame = source.latestFrame else { return }
        autoReadBusy = true
        autoReadBusySince = Date()
        lastAutoReadAttemptAt = Date()
        let dispatchID = takeScreenOCRGate()
        // Captured before the OCR, like the manual read: the
        // completion must be able to tell its results belong to
        // an input that is already gone (second review P1-03).
        let generation = inputGeneration
        // Read on the main thread, like every other flag this closure
        // captures: screenKindTracker is written from noteScreenScanForMenu
        // on the main thread too, and this block runs on a background queue.
        let recentBook = screenKindTracker.stable == .book
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let ocrBlocks: [ScreenOCR.Block]
            do {
                // Raw lines; joining comes after the screen rules (note 0022:
                // joined before them, two phone bubbles became one block).
                ocrBlocks = try ScreenOCRService.shared.recognizeBlocks(frame)
            } catch {
                DispatchQueue.main.async {
                    guard self.releaseScreenOCRGate(dispatchID: dispatchID) else { return }
                    // A failure is not a success heartbeat
                    // (third review NEW-03): record it as such
                    // and leave the success stamp alone.
                    self.noteScreenOCRFailure(path: "auto", error: error)
                    guard self.inputGeneration == generation else { return }
                    self.autoReadBusy = false
                    self.autoReadBusySince = nil
                }
                return
            }
            // Screen-type rules (note 0746): the phone's screen only, when
            // one stands in the frame; short scraps of console / store
            // screens are not auto-read.
            let analysis = ScreenAnalysis.analyze(frame)
            let screen = Self.screenRulesThenJoin(ocrBlocks, analysis: analysis, recentBook: recentBook)
            let blocks = screen.blocks
            let totalChars = blocks.reduce(0) { $0 + $1.text.count }
            let fingerprint = Self.screenFingerprint(blocks)
            DispatchQueue.main.async {
                guard self.releaseScreenOCRGate(dispatchID: dispatchID) else { return }
                // A completion from a previous input drops its
                // results here (second review P1-03); stopInput
                // already reset that input's busy flags, and this
                // completion must not touch the new input's —
                // including its health stamp (third review NEW-04).
                guard self.inputGeneration == generation else { return }
                self.lastScreenOCRSuccessAt = Date()
                self.noteScreenScanForMenu(blocks, phone: screen.phone)
                self.logger.record("reading_auto_check",
                                   fields: ["blocks": blocks.count, "chars": totalChars])
                // The phone (addendum 6): reconciled on every check, no
                // stability wait, no same-screen tests by block count.
                if screen.phone, let phoneRect = screen.phoneRect {
                    self.phoneSeenAt = Date()
                    // lastPhoneScreenAt (read by phoneScreenRecent) used to be
                    // stamped only at main.swift:~3742, inside the non-phone
                    // branch below — unreachable here since this `return`
                    // already exits whenever screen.phone is true, and
                    // applyScreenRules never returns phone: true with a nil
                    // phoneRect. So lastPhoneScreenAt was never actually
                    // written (confirmed: every phone_elapsed field in a real
                    // session's log read -1/distantPast despite dozens of
                    // confirmed phone detections), silently defeating the
                    // addendum 79 follow-up's `|| self.phoneScreenRecent`
                    // fallback and the addendum 42 exemptions at lines ~1697
                    // and ~1765 alike. Stamped where screen.phone is actually
                    // true.
                    self.noteConfirmedPhoneScreen()
                    self.reconcilePhone(Self.readableBlocks(blocks, phone: true), phone: phoneRect, frame: frame)
                    return
                }
                self.noteUnconfirmedPhoneScreen()
                // Same screen by its words (note 2259): the fingerprint
                // includes block positions, and a pause menu whose
                // selection or numbers shift slightly read as a new
                // screen every 4 s and was retranslated and redrawn
                // 30+ times. If the readable texts overlap what is on
                // display by 85 % or more, only the timestamps move.
                // Jaccard, not overlap-with-the-smaller-set, and without the
                // book's own control labels: right after a page turn the
                // scan held a few blocks, mostly CLOSE / NEXT PAGE / SCROLL
                // shared by every page, so the new page scored 100 % "the
                // same" and the old page's translation stayed (note 0227,
                // "one page behind").
                let texts = Self.readingTextSet(blocks).subtracting(Self.bookControlLabels)
                // Addendum 48: a finished book page stays. OCR
                // variance on the memorial panel dropped the
                // same-screen overlap under the bar seconds after
                // the page finished, and the whole page was
                // cleared and retranslated (live 2026-12-26
                // (Sat)). While the book reader is up and this is
                // still a book screen, only a page turn (overlap
                // under 0.35) starts a new read.
                if Self.isBookScreen(blocks),
                   self.bookReader?.isVisible ?? false,
                   !self.autoReadShownTexts.isEmpty,
                   Self.jaccard(texts, self.autoReadShownTexts) >= 0.15 {
                    self.logger.record("display_core_slice7_compare", fields: [
                        "slot": "auto_read_book_hold", "existing": true,
                        "coordinator": self.displayCoordinator.isStillValid(by: .continuationOverlap, echoing: true),
                    ])
                    self.lastAutoReadFingerprint = fingerprint
                    self.lastReadingValidationAt = Date()
                    self.autoReadBusy = false
                    self.autoReadBusySince = nil
                    return
                }
                // Note 2352 P0-3: a screen that only GREW (the map picked up
                // more labels: 13 -> 18 -> 25 blocks, redrawn three times
                // over the reader) still holds what is shown: same screen.
                if (self.autoReadOverlayShown || self.readingPanelAutoShown)
                    && !(Self.isBookScreen(blocks)
                         && !(self.bookReader?.isVisible ?? false)),
                   Self.jaccard(texts, self.autoReadShownTexts) >= 0.75
                    || Self.containment(self.autoReadShownTexts, in: texts) >= 0.8 {
                    self.logger.record("display_core_slice7_compare", fields: [
                        "slot": "auto_read_growth_hold", "existing": true,
                        "coordinator": self.displayCoordinator.isStillValid(by: .continuationOverlap, echoing: true),
                    ])
                    self.lastAutoReadFingerprint = fingerprint
                    self.lastReadingValidationAt = Date()
                    // Addendum 3: the shown screen is never rebuilt. Blocks
                    // without a plate yet (a new message, or a line whose
                    // translation came back empty) are translated and added;
                    // the plates already shown stay where they are.
                    let candidates = Self.isBookScreen(blocks) ? [] : Self.readableBlocks(blocks, phone: screen.phone)
                    // Addendum 65 (display lane): the phone's hand-held
                    // drift gets phoneShownBounds (addendum 10); a menu
                    // cover plate sits on its block's own rectangle too,
                    // and a panel that reflows or an animated screen that
                    // nudges a label left the plate behind on the old
                    // spot until the fingerprint finally missed and
                    // forced a full rebuild — addendum 64 flagged this
                    // and left it for here. Checked only for a block
                    // already plated (matchMemoryKey against platedKeys,
                    // same fuzz as addendum 64's identity match); a
                    // genuinely new block has no prior bounds to drift
                    // from and is handled by `missing` below instead.
                    if !screen.phone {
                        let drifted = candidates.contains { block in
                            guard let key = Self.matchMemoryKey(block.text, in: self.platedKeys),
                                  let shown = self.menuShownBounds[key] else { return false }
                            return abs(shown.midX - block.bounds.midX) > 0.012
                                || abs(shown.midY - block.bounds.midY) > 0.012
                                || abs(shown.width - block.bounds.width) > 0.02
                        }
                        self.logger.record("display_core_slice7_compare", fields: [
                            "slot": "menu_bounds", "existing": !drifted,
                            "coordinator": self.displayCoordinator.isStillValid(by: .boundsDrift, echoing: !drifted),
                        ])
                        if drifted {
                            self.reconcileMenu(candidates, frame: frame)
                            return
                        }
                    }
                    let missing = candidates.filter { block in
                        // Addendum 60 gave the gameplay chip's position
                        // memory a fuzzy match so ordinary OCR noise on
                        // a short label did not look like a brand new
                        // chip every scan; cover-plate identity here
                        // had no such tolerance (exact key only), so a
                        // menu label OCR'd slightly differently between
                        // scans could be retranslated and replated as
                        // "new" while the stale plate lingered. Reuses
                        // the same word-overlap matcher the phone's
                        // identity already relies on.
                        guard Self.matchMemoryKey(block.text, in: self.platedKeys) == nil else { return false }
                        let key = ReadingTranslationCache.key(block.text)
                        return (self.retryCounts[key] ?? 0) < 2
                    }
                    if !missing.isEmpty, missing.count <= 8, !ReadingOverlayWindow.platesForRecording().isEmpty {
                        self.addPlates(for: missing, phoneRect: screen.phoneRect, frame: frame)
                        return
                    }
                    self.autoReadBusy = false
                    self.autoReadBusySince = nil
                    return
                }
                // Addendum 16: a screen that never sits still (a
                // cutscene — the camera sways, background text churns)
                // failed the stability gate below forever: two
                // consecutive scans never matched at 0.6, so nothing
                // was read for minutes at a time (2026-12-02 (Wed)
                // bar interior; the bathroom scene where the phone's
                // own text went unread). If a similar text set keeps
                // coming back, read the latest snapshot anyway once
                // it has persisted a while.
                let gateNow = Date()
                var gatePersisted = false
                if !self.autoReadWaitAnchor.isEmpty, let waitSince = self.autoReadWaitSince,
                   Self.jaccard(texts, self.autoReadWaitAnchor) >= 0.35 {
                    gatePersisted = gateNow.timeIntervalSince(waitSince) >= 6
                } else if blocks.count >= 1, totalChars >= 30 {
                    self.autoReadWaitAnchor = texts
                    self.autoReadWaitSince = gateNow
                }
                // Note 2352 P0-5: what is on screen for a moment is not read.
                // A new screen is read only when the next scan (0.8 s later)
                // finds the same text again.
                // Addendum 22: a menu list being browsed changes a
                // few rows per step, so at the 0.6 bar two
                // consecutive scans never matched while scrolling
                // and settings showed nothing for minutes at a
                // time (recording 214218, 2026-12-03 (Thu)).
                // System screens take the persisted-fallback bar;
                // a successful read still replaces wholesale.
                let stableThreshold = screen.system ? 0.35 : 0.6
                if blocks.count >= 1, totalChars >= 30,
                   !Self.fingerprintMatches(fingerprint, self.lastAutoReadFingerprint),
                   Self.jaccard(texts, self.autoReadStableTexts) < stableThreshold,
                   !gatePersisted {
                    self.autoReadStableTexts = texts
                    self.lastAutoReadAttemptAt = Date().addingTimeInterval(-1.7)
                    self.autoReadBusy = false
                    self.autoReadBusySince = nil
                    self.logger.record("reading_auto_waiting_stable", fields: ["blocks": blocks.count])
                    return
                }
                if gatePersisted {
                    self.logger.record("reading_auto_stable_fallback", fields: ["blocks": blocks.count])
                    self.autoReadWaitAnchor = []
                    self.autoReadWaitSince = nil
                }
                if blocks.count >= 1, totalChars >= 30,
                   !Self.fingerprintMatches(fingerprint, self.lastAutoReadFingerprint) {
                    self.pendingAutoReadTexts = texts
                    self.autoReadWaitAnchor = []
                    self.autoReadWaitSince = nil
                    self.lastAutoReadFingerprint = fingerprint
                    let autoGeneration = self.autoReadGeneration
                    // The busy watchdog measures the TRANSLATION
                    // phase from here; the OCR phase that led to
                    // this point is bounded separately by the
                    // gate stall and the health tick (third
                    // review P1-04 note: manage OCR time and
                    // translation time separately).
                    self.autoReadBusySince = Date()
                    // A book or magazine page gets the two-column reading
                    // view over the picture instead of chips and the panel
                    // (notes 0227 / 0733), without the game's control labels.
                    // A purple console settings / store screen gets the
                    // full-picture reading view too, never a scrap panel
                    // (note 0746, continuing 0232's fragment rule).
                    // Addendum 21: purple system screens are menus,
                    // not books. This clause sent every purple screen
                    // (the game's own settings included — its UI is
                    // purple end to end) to the book view, against the
                    // standing decision that menus and settings are
                    // covered in place (note 2026-12-01-0019).
                    let bookMode = Self.isBookScreen(blocks)
                    let bookPage = Self.isBookScreen(blocks)
                    // Not book pages: screen controls and OCR scraps are not
                    // read at all (note 2352 P1-7, P1-8).
                    let rawReadBlocks = Self.dedupedBlocks(bookPage ? Self.bookContentBlocks(blocks)
                        : Self.readableBlocks(blocks, phone: screen.phone))
                    // Addendum 16: OCR noise that mixes letters and
                    // digits inside a word ("DIT1&NOT", "NO71-") was
                    // translated into fluent invented Japanese
                    // (「マジかよ。」 from a license plate behind the
                    // pause menu, 2026-12-02 (Wed)). A block with a
                    // fixed-term hit is exempt: real UI text lives
                    // there, not on plates.
                    var readBlocks = rawReadBlocks.filter { block in
                        !Self.isNoiseBlock(block.text)
                            || block.text.components(separatedBy: "\n").contains {
                                Self.lookupReadingTerm($0) != nil
                            }
                    }
                    // Addendum 56: a control row ("PHOTO STUDIO • SELECT
                    // X BACK") or a contextual prompt ("Drink with Cal
                    // and Rhonda") can be picked up by BOTH this sweep
                    // and the live instruction-chip system at once —
                    // they are separate ReadingOverlayWindow instances
                    // with no shared state, so both translated and
                    // displayed the same line independently, at the
                    // same timestamp (confirmed live, tonight's logs:
                    // identical source/translation/second from
                    // instruction_displayed and reading_block_translated
                    // — the "same translation twice" report). The
                    // instruction system already owns a live button
                    // prompt; this sweep yields to it instead of
                    // duplicating it.
                    readBlocks = readBlocks.filter { block in
                        !Self.promptMatches(block.text, self.instructionShownText)
                            && !Self.promptMatches(block.text, self.instructionCandidateText)
                    }
                    // Addendum 49: book blocks merge into ~700-char
                    // chunks; eleven small Gemma calls took 45 s on
                    // the memorial page (live 2026-12-26 (Sat)).
                    readBlocks = bookMode
                        ? Self.mergedBookChunks(readBlocks) : readBlocks
                    if readBlocks.count != rawReadBlocks.count {
                        self.logger.record("reading_noise_blocks_skipped",
                                           fields: ["count": rawReadBlocks.count - readBlocks.count])
                    }
                    // 「看板・ポスター・ネオンは訳さない」: outside menus, the
                    // phone, books and console screens, nothing is auto-read.
                    if self.signsExcluded, !self.menuScreenActive, !bookMode,
                       !screen.phone, !screen.system {
                        self.logger.record("reading_auto_skipped_scene_text", fields: ["blocks": blocks.count])
                        self.autoReadBusy = false
                        self.autoReadBusySince = nil
                        return
                    }
                    if screen.phone || screen.system {
                        if screen.system { self.lastSystemScreenAt = Date() }
                        // screen.phone is never true here: the earlier
                        // `if screen.phone, let phoneRect = screen.phoneRect
                        // { ...; return }` (main.swift:~3503) already exits
                        // whenever screen.phone is true, since
                        // applyScreenRules's only `phone: true` return is
                        // always paired with a non-nil phoneRect (same
                        // invariant a899ac1 established). A direct
                        // `lastPhoneScreenAt = Date()` write used to sit
                        // here too, dead since that commit, left behind by
                        // mistake; noteConfirmedPhoneScreen() is the one
                        // real writer now.
                        self.logger.record("reading_screen_rules", fields: [
                            "phone_source": analysis.phoneRect != nil ? "image" : (screen.phone ? "text" : "none"),
                            "phone": screen.phone, "system": screen.system, "purple": analysis.purple,
                            "kept": blocks.count, "dropped": ocrBlocks.count - blocks.count])
                    }
                    if bookMode {
                        if self.bookReader == nil { self.bookReader = BookReaderWindow() }
                        if let preview = self.preview {
                            self.bookReader?.align(to: preview.contentRect(forFrameRect: preview.frame))
                        }
                        self.bookReader?.beginPage(expectedBlocks: readBlocks.count)
                        self.readingPanel?.orderOut(nil)
                        self.readingOverlay?.orderOut(nil)
                        self.logger.record("book_view_started", fields: ["blocks": readBlocks.count])
                    }
                    self.autoReadTask = Task { [weak self] in
                        guard let self else { return }
                        var results: [(source: String, translation: String, bounds: CGRect)] = []
                        var abandoned = false
                        // Addendum 40: four blocks in flight (the Gemma
                        // server batches: 13 tok/s single, 57 tok/s at
                        // four concurrent, measured 2026-12-26 (Sat)),
                        // delivered in reading order so the progressive
                        // book display keeps its sequence.
                        var inFlight: [(index: Int, task: Task<String, Never>)] = []
                        var nextToStart = 0
                        func startNext() {
                            guard nextToStart < readBlocks.count else { return }
                            let index = nextToStart
                            nextToStart += 1
                            let text = readBlocks[index].text
                            inFlight.append((index, Task {
                                var value = await self.translateReadingBlock(text,
                                                                 priority: .autoReading,
                                                                 book: bookPage,
                                                                 whole: bookMode)
                                // acc26: same retry-on-empty idiom as every
                                // other auto-reading call site -- without
                                // it, a page revisited inside the cache's
                                // failure TTL stayed blank with no retry.
                                if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    value = await self.translateReadingBlock(text,
                                                                     priority: .autoReading,
                                                                     book: bookPage, retryFailed: true,
                                                                     whole: bookMode)
                                }
                                return value
                            }))
                        }
                        for _ in 0..<min(4, readBlocks.count) { startNext() }
                        while !inFlight.isEmpty {
                            if Task.isCancelled {
                                inFlight.forEach { $0.task.cancel() }
                                return
                            }
                            // Dialogue outranks reading: while this
                            // screen was being read, a subtitle may
                            // have arrived — the translator is one
                            // shared server, so stop feeding the
                            // reading queue and drop the partial read
                            // instead of making subtitles wait behind
                            // a whole menu (user report, 2026-11-28
                            // (Sat): subtitles abandoned while menu
                            // chips were up).
                            // Addendum 42: phone and book reading do
                            // not abandon for dialogue; during a movie
                            // subtitles arrive constantly and the email
                            // translation restarted until it landed in
                            // a gap, then was cleared by the next line.
                            if (!self.pending.isEmpty || self.translating),
                               !bookMode, !screen.phone {
                                abandoned = true
                                inFlight.forEach { $0.task.cancel() }
                                break
                            }
                            let head = inFlight.removeFirst()
                            let block = readBlocks[head.index]
                            let translation = await head.task.value
                            startNext()
                            results.append((source: block.text, translation: translation,
                                            bounds: block.bounds))
                            if bookMode {
                                let source = block.text
                                DispatchQueue.main.async {
                                    guard self.autoReadGeneration == autoGeneration else { return }
                                    self.bookReader?.append(translation: translation, source: source)
                                }
                            }
                        }
                        DispatchQueue.main.async {
                            // A completion from a previous input
                            // changes nothing here: stopInput owns
                            // that input's flags now (P1-03).
                            guard self.inputGeneration == generation else { return }
                            // The request generation is verified
                            // BEFORE any busy flag or fingerprint
                            // is touched (fourth review P1-03): a
                            // watchdog reset or a newer cycle owns
                            // those now, and this stale completion
                            // must not clear them.
                            guard self.autoReadGeneration == autoGeneration else { return }
                            self.autoReadBusy = false
                            self.autoReadBusySince = nil
                            if abandoned {
                                // Not read after all: let a later
                                // idle moment retry this screen.
                                if self.lastAutoReadFingerprint == fingerprint {
                                    self.lastAutoReadFingerprint = ""
                                }
                                self.logger.record(
                                    "reading_auto_aborted",
                                    fields: ["reason": "subtitle_priority"])
                                return
                            }
                            // (The request generation was already
                            // verified at the top of this completion,
                            // before any state was touched.)
                            if bookMode {
                                self.bookReader?.finishPage()
                                self.logger.record("book_view_finished",
                                                   fields: ["blocks": results.count])
                            } else if !Self.worthShowing(results) {
                                // Only scraps or single names (the PS5
                                // settings screen gave a panel reading
                                // 「アリステ」, note 0232): nothing shown.
                                self.logger.record("reading_auto_suppressed_fragments",
                                                   fields: ["blocks": results.count])
                                return
                            } else {
                                self.bookReader?.orderOut(nil)
                                self.presentReading(results, phoneRect: screen.phoneRect, ocrFrame: frame,
                                                    gameplay: !screen.phone && !self.menuScreenActive && Self.isGameplayScreen(blocks),
                                                    videoSize: CGSize(width: CGFloat(frame.width),
                                                                               height: CGFloat(frame.height)))
                                self.readingPanelAutoShown = true
                            }
                            self.readingOverlayShown = true
                            self.autoReadOverlayShown = true
                            self.autoReadShownFingerprint = fingerprint
                            // Revalidation asks "are the chipped
                            // items still on screen?", so its
                            // fingerprint is the translated blocks
                            // themselves — the whole-screen print
                            // includes background lines that churn
                            // behind a translucent menu and kept
                            // failing the match on a static screen.
                            self.readingShownFingerprint = results
                                .flatMap { Self.fingerprintUnits(text: $0.source,
                                                                 bounds: $0.bounds) }
                                .joined(separator: "\n")
                            self.readingMismatchCount = 0
                            self.autoReadMismatchCount = 0
                            // Display-lane audit (2026-12-27): every other
                            // display path (showPhone, handleMessageCard,
                            // reconcilePhone) stamps lastReadingValidationAt
                            // at the moment it displays; this one, the main
                            // auto-read/book completion, never did. The
                            // 15 s TTL in healthTick measures staleness from
                            // that stamp, so a slow translation (the Gemma
                            // queue/model latency this same completion just
                            // waited out) ate straight into the TTL window
                            // before the page ever appeared — confirmed live
                            // (session D14651AA, 2026-12-27): a book page
                            // that took 6 s to translate displayed at
                            // 10:45:04 and was TTL-cleared at 10:45:06, two
                            // scans later, because the stamp was already
                            // 15+ s stale by the time this ran. Stamping it
                            // here means the TTL clock starts from the
                            // actual display, like every other lane.
                            self.lastReadingValidationAt = Date()
                            self.logger.record("reading_overlay_displayed",
                                               fields: ["blocks": results.count, "manual": false,
                                                        "window": "auto",
                                                        "generation": self.inputGeneration])
                            self.readingStatus?.stringValue =
                                "メニュー画面を自動で訳しました（\(results.count)件）"
                            self.autoReadShownTexts = self.pendingAutoReadTexts
                            self.logger.record("reading_auto_displayed",
                                               fields: ["blocks": results.count])
                        }
                    }
                } else {
                    // Clear only when the screen no longer
                    // qualifies for auto-reading at all. The old
                    // condition (fewer than three blocks) also
                    // fired when the SAME sparse menu was still
                    // on screen — its fingerprint matched, so
                    // control landed here — and the display was
                    // cleared, the fingerprint reset, and the
                    // menu retranslated and redisplayed in a
                    // loop (third review NEW-02). A screen that
                    // still qualifies but is unchanged belongs
                    // to revalidation, not to this branch.
                    // One empty scan is not enough to clear: a single
                    // blank read of the same map screen cleared it and
                    // the next scan translated and showed it again, 25
                    // times in one session (note 2241). Two in a row.
                    if blocks.isEmpty || totalChars < 30 {
                        self.autoReadEmptyStreak += 1
                        // Addendum 16: an empty screen ends any
                        // stability-gate wait; the next screen starts
                        // its own wait, it does not inherit this one.
                        self.autoReadWaitAnchor = []
                        self.autoReadWaitSince = nil
                    } else {
                        self.autoReadEmptyStreak = 0
                    }
                    // This used to be a hand-duplicated copy of
                    // clearReadingDisplay's job (same orderOut calls,
                    // same two fingerprint resets) that drifted out of
                    // sync with it: it never reset readingShownFingerprint,
                    // messageCardShownKey, phoneShownKeys, or
                    // phoneShownBounds, so a message card or phone plate
                    // shown just before this auto-read clear could stay
                    // stuck behind its own stale "already shown" stamp
                    // (handleMessageCard's `if key == messageCardShownKey
                    // { return }` fires before any readingOverlayShown
                    // check) even though the reading display it rode in
                    // on was gone. Routing through the single canonical
                    // clear function keeps every stamp it resets in sync
                    // by construction.
                    if blocks.isEmpty || totalChars < 30,
                       self.autoReadEmptyStreak >= 2,
                       self.readingPanelAutoShown {
                        self.clearReadingDisplay(reason: "auto_read_empty")
                    }
                    self.autoReadBusy = false
                    self.autoReadBusySince = nil
                }
            }
        }
    }

    /// On-screen instructions — mission prompts such as "You have
    /// received a text from Lester. Open your phone and read the
    /// text." — sit at the top-left of the screen, outside the subtitle
    /// band, and reading mode's auto trigger ignores a lone short
    /// prompt (it wants several blocks and stays out of the way while
    /// dialogue shows), so instructions were never translated at all
    /// (user report, 2026-11-28 (Sat)). This scan watches the top-left
    /// and bottom prompt regions on its own one-second cadence,
    /// independent of the subtitle pipeline, and revalidates the auto
    /// reading display against the live screen while it is up: a
    /// prompt seen unchanged on two consecutive
    /// scans is translated once and shown as a chip beside the
    /// original; when the prompt leaves the screen, the chip leaves
    /// with it.
    private func scanForInstruction() {
        // Note 0232: no prompt chips (and no scan) with the overlays off.
        guard overlaysActive else { return }
        // Watchdog: a wedged scan would leave instructionBusy set
        // forever, silently stopping prompt translation AND the
        // reading-chip revalidation that rides this scan — one way
        // stale menu chips could survive a screen change.
        if instructionBusy, let since = instructionBusySince,
           Date().timeIntervalSince(since) > 10 {
            instructionBusy = false
            instructionBusySince = nil
            instructionTask?.cancel()
            instructionTask = nil
            instructionTranslatingText = ""
            logger.record("instruction_watchdog", fields: [:])
        }
        noteScreenOCRGateAge()
        guard let source, !collectionMode, !recordingMute,
              !instructionBusy, !screenOCRInFlight,
              !screenScanIdleSkip(path: "instruction"),
              let frame = source.latestFrame else { return }
        instructionBusy = true
        instructionBusySince = Date()
        let dispatchID = takeScreenOCRGate()
        let generation = inputGeneration
        let subtitleText = detector.current
        let subtitleLines = currentSubtitleLines()
        // Name cards ("Uncle Donnie") come with dialogue; a map's place
        // labels ("Pelican Valley", "Cottonmouth Lake") have the same
        // shape but appear with none (notes 2223, 2231, 2241).
        let nameCardsAllowed = !menuScreenActive
            && Date().timeIntervalSince(lastDetectionAt) < 15
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let blocks: [ScreenOCR.Block]
            do {
                blocks = ScreenOCR.mergeSentenceBlocks(
                    try ScreenOCRService.shared.recognizeBlocks(frame))
            } catch {
                DispatchQueue.main.async {
                    guard self.releaseScreenOCRGate(dispatchID: dispatchID) else { return }
                    // A failure is not a success heartbeat
                    // (third review NEW-03): record it as such
                    // and leave the success stamp alone.
                    self.noteScreenOCRFailure(path: "instruction", error: error)
                    guard self.inputGeneration == generation else { return }
                    self.instructionBusy = false
                    self.instructionBusySince = nil
                }
                return
            }
            // Two watch areas. Top-left: help and mission prompts,
            // keyed on the block's TOP edge because a three-line hint
            // box dips well below the old bottom-edge cutoff (the
            // flight rudder hint was missed that way). Money, ammo and
            // the wanted level live top-right, excluded by the x
            // limit. Bottom band: contextual prompts and name cards
            // sitting above the subtitle line; whatever the subtitle
            // pipeline is already showing is excluded so dialogue is
            // never translated twice.
            // Addendum 13 (2026-12-02): the top edge threshold drops
            // from 0.82 to 0.60 — tutorial notifications sit lower
            // (top edge 0.63–0.72, recording 004859 at 394 s) and were
            // never watched (addendum 7 item 6). The minY floor and
            // the instruction-shape test stay as the guards.
            let topBlocks = blocks.filter {
                $0.bounds.maxY >= 0.60 && $0.bounds.minY >= 0.58
                    && $0.bounds.minX <= 0.55
                    && Self.looksLikeInstruction($0.text)
                    && !Self.matchesSubtitleLines($0.text, subtitleLines)
            }
            // Addendum 14 (2026-12-02): the bottom band reaches to
            // midX 0.98 and admits prompt-shaped lines. In the phone
            // scene of recording 214026 the bottom-right cluster
            // (SCROLL / BACK ○, midX about 0.93) sat outside the old
            // 0.85 cap, is no sentence for looksLikeInstruction, and
            // the prompt-block path alone never landed it — the
            // cluster got no chip for the whole scene.
            let bottomBlocks = blocks.filter { block in
                block.bounds.minY <= 0.12 && block.bounds.maxY <= 0.30
                    && block.bounds.midX >= 0.15 && block.bounds.midX <= 0.98
                    && !block.text.contains(":")
                    && (Self.looksLikeInstruction(block.text)
                        || block.text.components(separatedBy: "\n").contains {
                            Self.buttonPromptAction($0, standalone: false) != nil
                        }
                        || Self.contextPromptAction(block.text) != nil
                        || (nameCardsAllowed && Self.looksLikeNameCard(block.text)))
                    && !Self.promptMatches(block.text, subtitleText)
                    && !Self.matchesSubtitleLines(block.text, subtitleLines)
            }
            // Note 2352 P0-6: button prompts anywhere on screen (the trunk's
            // "△ CLOSE" / "□ STOW BAG" sit by the car, outside both
            // areas above, and got no chip). Only the prompt lines of a
            // block are taken; menu navigation (SCROLL, SEND, BACK…) is not.
            let promptBlocks: [ScreenOCR.Block] = blocks.compactMap { block in
                let lines = block.text.components(separatedBy: "\n")
                guard lines.count <= 3 else { return nil }
                let prompts = lines.compactMap { Self.buttonPromptAction($0, standalone: lines.count == 1) }
                guard !prompts.isEmpty, !Self.matchesSubtitleLines(block.text, subtitleLines) else { return nil }
                return ScreenOCR.Block(text: prompts.joined(separator: "\n"), bounds: block.bounds)
            }.filter { prompt in
                !(topBlocks + bottomBlocks).contains { $0.bounds.intersects(prompt.bounds) }
            }
            // Addendum 9: dialogue choices in the lower right (see
            // dialogueChoiceText). A name row ("MS. SHARLEEN") counts
            // only beside a sentence choice in the same block — it is
            // the L2/R2 switch target of the same list.
            let choiceBlocks: [ScreenOCR.Block] = blocks.compactMap { block in
                guard block.bounds.minY <= 0.38, block.bounds.midX >= 0.38,
                      !Self.matchesSubtitleLines(block.text, subtitleLines) else { return nil }
                let lines = block.text.components(separatedBy: "\n")
                guard lines.count <= 4 else { return nil }
                let choices = lines.compactMap { Self.dialogueChoiceText($0) }
                let hasSentence = choices.contains { choice in
                    let words = choice.split(separator: " ").count
                    return words >= 3 || (words == 2 && choice.hasSuffix("?"))
                }
                guard hasSentence else { return nil }
                return ScreenOCR.Block(text: choices.joined(separator: "\n"), bounds: block.bounds)
            }.filter { choice in
                !(topBlocks + promptBlocks).contains { $0.bounds.intersects(choice.bounds) }
            }
            // Addendum 19: a floating message card (see
            // messageCardBlocks). Only the body is checked against the
            // subtitle lines — the bare name header would match any
            // dialogue line the character speaks.
            let rawCard = Self.messageCardBlocks(blocks)
            let cardBlocks = (rawCard.count == 2
                && !Self.matchesSubtitleLines(rawCard[1].text, subtitleLines)) ? rawCard : []
            let subtitleExcluded = blocks.filter {
                Self.looksLikeInstruction($0.text)
                    && Self.matchesSubtitleLines($0.text, subtitleLines)
                    && !Self.isPromptShaped($0.text)
            }.map(\.text)
            // A map label riding in a prompt block ("Pawn a Collectible
            // Card" / "Leonida Straits", note 2231) is dropped from the
            // candidate when the block also holds a sentence line.
            let promptsSeen = !promptBlocks.isEmpty
            let candidates = (topBlocks + bottomBlocks + promptBlocks.prefix(4) + choiceBlocks.prefix(2)).map { block -> (text: String, bounds: CGRect) in
                let lines = block.text.components(separatedBy: "\n")
                let sentences = lines.filter { !Self.isStandaloneLabel($0) }
                guard lines.count > 1, !sentences.isEmpty, sentences.count < lines.count else {
                    return (text: block.text, bounds: block.bounds)
                }
                return (text: sentences.joined(separator: "\n"), bounds: block.bounds)
            }
            let screenFingerprint = Self.screenFingerprint(blocks)
            let videoSize = CGSize(width: CGFloat(frame.width),
                                   height: CGFloat(frame.height))
            DispatchQueue.main.async {
                guard self.releaseScreenOCRGate(dispatchID: dispatchID) else { return }
                // Gate release first; the success stamp and the
                // busy flags belong to the input that asked for
                // the scan, so a stale completion changes
                // nothing else (third review NEW-04).
                guard self.inputGeneration == generation else { return }
                self.lastScreenOCRSuccessAt = Date()
                if !subtitleExcluded.isEmpty {
                    self.logger.record("instruction_subtitle_excluded",
                                       fields: ["text": subtitleExcluded.joined(separator: "\n"),
                                                "stage": "candidate"])
                }
                // Addendum 79 (display-lane audit): OR in phoneScreenRecent,
                // the reading-auto scan's own confirmed image+text phone
                // signal (held for 5s). The text-only PhoneCues.isPhone
                // guess here missed phone screens without "messages"/
                // "send"/"scroll"/"back" visible (a news article, an
                // Instagram-style comments view), which kept
                // screenKindTracker from settling on .phone and made
                // revalidateReadingChips's phone branch treat the screen
                // as changed, clearing the plate almost every cycle.
                self.noteScreenScanForMenu(blocks, phone: PhoneCues.isPhone(blocks) || self.phoneScreenRecent)
                self.instructionBusy = false
                self.instructionBusySince = nil
                self.revalidateReadingChips(screenFingerprint: screenFingerprint)
                // Addendum 58 made the gameplay reading chips avoid the
                // instruction overlay's bounds; this is the reverse,
                // closing the one direction that addendum left open —
                // a reading chip is placed beside/below/above its
                // source text, a spot no raw OCR block covers, so the
                // instruction overlay never knew to avoid it.
                self.instructionObstacles = blocks.map(\.bounds) + ReadingOverlayWindow.chipRectsForObstacles()
                if promptsSeen { self.promptSeenAt = Date() }
                // Addendum 21: while a menu owns the screen, its text
                // is the reading display's job (cover plates, the
                // bottom prompt rows included). The instruction chips
                // also fired on the same items, translated them a
                // second time and stacked the results over the plates
                // (settings screen, 2026-12-03 (Thu): 30 chips in two
                // minutes). Feeding an empty candidate still runs the
                // clearing path for a chip left over from gameplay.
                // Addendum 22: the system-screen flag joins the gate
                // here — on scrolled settings lists the timed gate
                // alone flickered off between scans and the chips
                // leaked anyway (session 6D6DD721).
                // §9.1 diagnostic (display-lane audit, undated candidate
                // kept open since 5ccbada): chip_shown/miss_count let a
                // future log read see, at the exact tick this gate went
                // true, whether the app still believes a chip is shown/
                // translating and how many misses it has already counted —
                // without these, a multi-scan delay between this skip log
                // and the eventual instruction_cleared can't be told apart
                // from a clear-then-redisplay flap. No behavior change.
                if self.menuScreenActive || self.systemScreenRecent {
                    // §9.1 diagnostic (display-lane audit, flapping-
                    // hypothesis candidate e, d7019c5): system_elapsed/
                    // phone_elapsed let a log readthrough see how
                    // fresh the latch actually was at this gate read,
                    // not just that it was still within the 5s window
                    // — cross-reference against auto_read_deferred_by_
                    // prompt. No behavior change.
                    let now = Date()
                    self.logger.record("instruction_skipped_menu",
                                       fields: ["candidates": candidates.count,
                                                "system": self.systemScreenRecent,
                                                "system_elapsed": Self.elapsedOrUnset(self.lastSystemScreenAt, now: now),
                                                "phone_elapsed": Self.elapsedOrUnset(self.lastPhoneScreenAt, now: now),
                                                "chip_shown": self.instructionOverlayShown,
                                                "miss_count": self.instructionMissCount])
                }
                // Addendum 23: a phone screen's text belongs to the
                // phone plates alone. The instruction path kept
                // translating it too, and the chips landed on the
                // NEXT screen when the player navigated away
                // (session C6C784D5).
                if self.phoneScreenRecent {
                    // §9.1 diagnostic (display-lane audit, flapping-
                    // hypothesis candidate e, d7019c5): same elapsed
                    // fields as instruction_skipped_menu, for the
                    // phone-latch branch. No behavior change.
                    let now = Date()
                    self.logger.record("instruction_skipped_phone",
                                       fields: ["candidates": candidates.count,
                                                "system_elapsed": Self.elapsedOrUnset(self.lastSystemScreenAt, now: now),
                                                "phone_elapsed": Self.elapsedOrUnset(self.lastPhoneScreenAt, now: now),
                                                "chip_shown": self.instructionOverlayShown,
                                                "miss_count": self.instructionMissCount])
                }
                // Addendum 25: the latches above engage only seconds
                // after a UI screen opens. In that window the phone's
                // own chat text was chipped a second before the first
                // phone plate (session 78248716), and a banking app's
                // ad copy was chipped four times before the menu gate
                // latched (session 8CAF7492). Two guards on the
                // CURRENT frame: phone cues, and a dense central text
                // cluster — when a document/UI screen fills the
                // centre, its text belongs to the reading plates
                // alone; corner prompts still chip.
                let phoneNow = PhoneCues.isPhone(blocks)
                if phoneNow, !self.phoneScreenRecent {
                    let now = Date()
                    self.logger.record("instruction_skipped_phone",
                                       fields: ["candidates": candidates.count,
                                                "current_frame": true,
                                                "system_elapsed": Self.elapsedOrUnset(self.lastSystemScreenAt, now: now),
                                                "phone_elapsed": Self.elapsedOrUnset(self.lastPhoneScreenAt, now: now),
                                                "chip_shown": self.instructionOverlayShown,
                                                "miss_count": self.instructionMissCount])
                }
                let centralCount = blocks.filter {
                    $0.bounds.midX >= 0.25 && $0.bounds.midX <= 0.75 && $0.bounds.width <= 0.5
                }.count
                let liveCandidates = centralCount >= 6 ? candidates.filter {
                    $0.bounds.midX < 0.25 || $0.bounds.midX > 0.75
                } : candidates
                if liveCandidates.count < candidates.count {
                    self.logger.record("instruction_skipped_cluster",
                                       fields: ["dropped": candidates.count - liveCandidates.count])
                }
                let screenOwnedElsewhere = self.menuScreenActive || self.systemScreenRecent || self.phoneScreenRecent || phoneNow || self.bookScreenRecent
                self.handleInstructionCandidate(blocks: screenOwnedElsewhere ? [] : liveCandidates,
                                                videoSize: videoSize,
                                                immediateClear: screenOwnedElsewhere)
                self.handleMessageCard(blocks: cardBlocks, videoSize: videoSize)
            }
        }
    }

    /// Display-core Phase 2 slice 3 (docs/display-core-inventory.md §3.3,
    /// §6.5, §8): the single reset for the instruction lane's stamps,
    /// replacing the 4 independent hand-written copies that §3.3's audit
    /// found did not all reset the same variable set
    /// (`handleInstructionCandidate`'s empty-candidate branch below,
    /// `healthTick`'s instruction TTL, `hideAllOverlays`, `stopInput`).
    /// Callers keep their own distinct log events (the reason a clear
    /// happened varies site to site); this only owns which stamps reset.
    /// Idempotent: safe to call even when nothing is currently shown or
    /// translating.
    func clearInstructionLane(reason: String) {
        // §9.1 diagnostic (display-lane audit): stopInput and
        // hideAllOverlays call this with their own `reason` but emit no
        // event of their own, so a log read could not tell their clears
        // apart from each other or from a no-op call (TTL and the
        // empty-candidate branch already log their own event name, with
        // their own gating, at their call sites — unchanged). Gated the
        // same way instruction_cleared is (only when something was
        // actually active) so an idempotent call stays silent. No
        // behavior change: this never feeds a condition, only a log.
        let wasActive = instructionOverlayShown || !instructionTranslatingText.isEmpty
        if wasActive {
            // §9.1 diagnostic (display-lane audit, flapping-hypothesis
            // candidate e, d7019c5): menu_active/system_elapsed/
            // phone_elapsed at the moment of the clear, so a log
            // readthrough can tell which latch (if any) was actually
            // fresh here versus stale-but-still-believed-recent. No
            // behavior change.
            let now = Date()
            logger.record("instruction_lane_cleared",
                          fields: ["reason": reason, "chip_shown": instructionOverlayShown,
                                   "miss_count": instructionMissCount,
                                   "menu_active": menuScreenActive,
                                   "system_elapsed": Self.elapsedOrUnset(lastSystemScreenAt, now: now),
                                   "phone_elapsed": Self.elapsedOrUnset(lastPhoneScreenAt, now: now)])
        }
        if instructionOverlayShown {
            instructionOverlay?.orderOut(nil)
        }
        instructionOverlayShown = false
        instructionShownText = ""
        instructionShownResults = []
        instructionBounds = []
        instructionCandidateText = ""
        instructionMissCount = 0
        instructionRequestID += 1
        instructionTask?.cancel()
        instructionTask = nil
        instructionTranslatingText = ""
        displayCoordinator.clear(.instructionChip, reason: reason)
    }

    private func handleInstructionCandidate(
        blocks candidates: [(text: String, bounds: CGRect)],
        videoSize: CGSize,
        immediateClear: Bool = false) {
        let text = candidates.map(\.text).joined(separator: "\n")
        // Addendum 21 backstop: a candidate taller than six lines is
        // a screenful of menu items the watch bands swept up, not a
        // prompt. Real prompts (a tutorial box, a prompt row, a
        // choice list) stay well under that.
        if text.components(separatedBy: "\n").count > 6 {
            logger.record("instruction_skipped_tall",
                          fields: ["lines": text.components(separatedBy: "\n").count])
            return handleInstructionCandidate(blocks: [], videoSize: videoSize)
        }
        guard !candidates.isEmpty else {
            instructionCandidateText = ""
            if instructionOverlayShown || !instructionTranslatingText.isEmpty {
                instructionMissCount += 1
                // Addendum 78: an empty candidate list means one of
                // two very different things — OCR missed a prompt
                // that is still on screen (grace period: wait for 6
                // misses so a real prompt doesn't flicker away), or
                // the screen has just become owned by the menu/phone/
                // book/system display path (call site passes
                // immediateClear: true). The grace period was applied
                // to both cases alike, so a stale instruction chip
                // (e.g. phone dialogue OCR'd once before phone cues
                // were detected) stayed on screen for up to 6 scans
                // after the phone plates had already taken over the
                // same text — a visible double-display/overlap
                // (session-CF4799BC, 04:46:08-04:46:15: "Bad news..."
                // chipped once, then redisplayed complete as a phone
                // plate while the stale chip was still up). The
                // owning screen already has its own display; the chip
                // must yield on the first frame, not the sixth.
                if immediateClear || instructionMissCount >= 6 {
                    let wasShown = instructionOverlayShown
                    // A prompt that left the screen while its
                    // translation was in flight takes the
                    // translation with it (third review P1-07:
                    // candidate / translating / displayed are
                    // separate states) — clearInstructionLane cancels
                    // instructionTask unconditionally, covering that too.
                    clearInstructionLane(reason: "instruction_cleared")
                    if wasShown {
                        logger.record("instruction_cleared", fields: [:])
                    }
                }
            }
            return
        }
        instructionMissCount = 0
        if Self.promptMatches(text, instructionShownText) {
            instructionCandidateText = text
            // Addendum 68: the same prompt text stays matched here
            // indefinitely while a camera pan or a moving target (a
            // vehicle door, an NPC) carries the prompt's actual on-screen
            // position away from where it was first drawn — phone plates
            // (addendum 10) and menu cover plates (addendum 65) both got
            // this same drift correction; the instruction/chip overlay
            // never did, because this early return only ever compared
            // text and discarded the candidate's current bounds.
            let refreshed = Self.refreshedInstructionBlocks(shown: instructionShownResults, candidates: candidates)
            if refreshed.drifted {
                alignOverlay()
                instructionOverlay?.show(blocks: refreshed.blocks, videoSize: videoSize,
                                         obstacles: instructionObstacles)
                instructionBounds = refreshed.blocks.map(\.bounds)
                instructionShownResults = refreshed.blocks
                alignOverlay()
                logger.record("instruction_redrifted", fields: ["blocks": refreshed.blocks.count])
            }
            return
        }
        // Already being translated: keep the candidate fresh
        // and let the in-flight task finish (third review P1-07).
        if Self.promptMatches(text, instructionTranslatingText) {
            instructionCandidateText = text
            return
        }
        // Tutorial boxes vanish within seconds (user report,
        // 2026-11-28 (Sat)), so a substantial sentence — eight or
        // more words across the candidate — is translated on first
        // sight instead of waiting for a second stable scan; short
        // candidates (name cards, labels) still need two sightings
        // before they earn a translation.
        let substantial = text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }.count >= 8
        // Addendum 5: prompts the dictionary knows ("LIFT", "LOWER") are shown
        // at first sight — no second scan, no model call.
        let allKnown = candidates.allSatisfy { candidate in
            candidate.text.components(separatedBy: "\n").allSatisfy { line in
                Self.lookupReadingTerm(Self.buttonPromptAction(line, standalone: false) ?? Self.promptCore(line)) != nil
            }
        }
        guard substantial || allKnown || Self.promptMatches(text, instructionCandidateText) else {
            instructionCandidateText = text
            logger.record("instruction_detected", fields: ["text": text])
            return
        }
        // The same prompt on two consecutive scans: stable, translate.
        // It enters the TRANSLATING state here; the SHOWN text is
        // set only when the translation actually lands on screen
        // (third review P1-07).
        instructionCandidateText = text
        instructionTranslatingText = text
        let generation = inputGeneration
        instructionRequestID += 1
        let requestID = instructionRequestID
        instructionTask?.cancel()
        instructionTask = Task { [weak self] in
            guard let self else { return }
            var results: [(source: String, translation: String, bounds: CGRect)] = []
            for candidate in candidates {
                if Task.isCancelled { return }
                let translation = await self.translateInstruction(candidate.text)
                results.append((source: candidate.text, translation: translation,
                                bounds: candidate.bounds))
            }
            DispatchQueue.main.async {
                // The prompt must still be the live candidate
                // AND still the text this translation was started
                // for: one that left the screen while its
                // translation was in flight is never shown late
                // (second review P1-07, third review P1-07).
                // Identity is the request ID, not text
                // similarity (fourth review P1-07): a prompt
                // replaced by a similar one must not inherit
                // this translation. The candidate match stays
                // as a display check — the prompt must still
                // be on screen to be shown.
                guard self.inputGeneration == generation,
                      requestID == self.instructionRequestID,
                      Self.promptMatches(text, self.instructionCandidateText)
                else { return }
                // The scan can read a subtitle before the subtitle
                // pipeline has detected it (both run on their own
                // cadence); by the time the translation lands the
                // subtitle is known, so check again and drop any
                // result that is really a subtitle line.
                let liveSubtitleLines = self.currentSubtitleLines()
                let lateSubtitle = results.filter {
                    Self.matchesSubtitleLines($0.source, liveSubtitleLines)
                        && !Self.isPromptShaped($0.source)
                }
                let results = results.filter {
                    !(Self.matchesSubtitleLines($0.source, liveSubtitleLines)
                        && !Self.isPromptShaped($0.source))
                }
                if !lateSubtitle.isEmpty {
                    self.logger.record("instruction_subtitle_excluded",
                                       fields: ["text": lateSubtitle.map(\.source)
                                                    .joined(separator: "\n"),
                                                "stage": "display"])
                    if results.isEmpty {
                        self.instructionTranslatingText = ""
                        return
                    }
                }
                // An empty translation is not a display: the
                // prompt must not be marked shown when nothing
                // was actually translated (fourth review P1-07).
                let hasTranslation = results.contains {
                    !$0.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                guard hasTranslation else {
                    self.instructionTranslatingText = ""
                    self.logger.record("instruction_translation_empty",
                                       fields: ["source": text])
                    return
                }
                self.instructionShownText = text
                self.instructionShownResults = results
                self.instructionTranslatingText = ""
                // Addendum 9: align BEFORE the show orders the window
                // front, not after (the post-show call below stays as
                // the panel/book alignment).
                self.alignOverlay()
                self.instructionOverlay?.show(blocks: results, videoSize: videoSize,
                                              obstacles: self.instructionObstacles)
                self.instructionBounds = results.map(\.bounds)
                self.instructionOverlayShown = true
                self.alignOverlay()
                self.logger.record(
                    "instruction_displayed",
                    fields: ["source": text,
                             "translation": results.map(\.translation)
                                 .joined(separator: "\n"),
                             "window": "instruction",
                             "generation": self.inputGeneration])
            }
        }
    }

    private func noteSubtitleLines(_ lines: [String]) {
        let now = Date()
        recentSubtitleLines.removeAll { now.timeIntervalSince($0.at) > 12 }
        for line in lines where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            recentSubtitleLines.append((at: now, line: line))
        }
        if recentSubtitleLines.count > 64 {
            recentSubtitleLines.removeFirst(recentSubtitleLines.count - 64)
        }
    }

    /// Lines of the live subtitle plus those detected in the last
    /// twelve seconds (a chip candidate may outlive the subtitle by
    /// a scan or two). Main thread only.
    private func currentSubtitleLines() -> [String] {
        let now = Date()
        var lines = recentSubtitleLines
            .filter { now.timeIntervalSince($0.at) <= 12 }
            .map(\.line)
        lines += detector.current.components(separatedBy: "\n")
        return lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private static func normalizedWords(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics
                .union(CharacterSet(charactersIn: "'")).inverted)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty }
    }

    /// True when every line of `text` is (fuzzily) one of the given
    /// subtitle lines: at least 60 % of the line's words occur in a
    /// single subtitle line. Containment, not Jaccard — a block that
    /// is one line of a longer subtitle has few words relative to
    /// the whole, which is how the second line of a two-line
    /// subtitle slipped past promptMatches (8/14 = 0.57 < 0.6).
    /// A line of one or two words needs all of them to match.
    static func matchesSubtitleLines(_ text: String, _ subtitleLines: [String]) -> Bool {
        let subtitleSets = subtitleLines.map { Set(normalizedWords($0)) }
            .filter { !$0.isEmpty }
        guard !subtitleSets.isEmpty else { return false }
        let lines = text.components(separatedBy: "\n")
            .map(normalizedWords).filter { !$0.isEmpty }
        guard !lines.isEmpty else { return false }
        return lines.allSatisfy { words in
            let needed = words.count <= 2 ? 1.0 : 0.6
            return subtitleSets.contains { set in
                Double(words.filter { set.contains($0) }.count) / Double(words.count) >= needed
            }
        }
    }

    /// A name card ("Uncle Donnie") is a short Title Case label of
    /// two to four words, each capitalised with lowercase following —
    /// which separates it from all-caps button bars ("SELECT X
    /// BACK") and from sentence-case prompts (looksLikeInstruction).
    private static func looksLikeNameCard(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains("\n"),
              trimmed.count >= 4, trimmed.count <= 30 else { return false }
        let words = trimmed.components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
        guard (2...4).contains(words.count) else { return false }
        return words.allSatisfy { word in
            guard let first = word.first, first.isUppercase else { return false }
            return word.dropFirst().contains { $0.isLowercase }
        }
    }

    /// Auto-shown reading chips and the panel describe the screen
    /// they were translated from; when the screen moves on, they
    /// must not linger (user report, 2026-11-28 (Sat): pause-menu
    /// chips stayed over gameplay). Auto-read itself only runs while
    /// the subtitle pipeline is idle and needs seconds to translate,
    /// so this revalidation rides the instruction scan's one-second
    /// OCR instead: the display is cleared only after several
    /// consecutive scans in which most of the shown lines are
    /// gone (see fingerprintRetained). Navigating a menu moves
    /// the selection highlight and makes single scans misread a
    /// row or two; the two-miss version cleared live menu
    /// translations while the user was still reading them
    /// (user report, 2026-11-28 (Sat)).
    /// Fingerprint of the screen the currently shown reading chips
    /// were translated from, whichever path showed them (auto or the
    /// manual button), with its own mismatch counter. The first
    /// version of this check only tracked auto-shown chips, so a
    /// manual display's chips outlived their menu indefinitely
    /// (user report, 2026-11-28 (Sat), third report of lingering
    /// menu translations).
    var readingShownFingerprint = ""
    /// Addendum 19: the floating message card currently plated, if any
    /// (normalized body key), plus its two-sighting stability state.
    var messageCardShownKey = ""
    /// Addendum 76 (display-lane audit): the header/body blocks the
    /// message card is currently plated with, so a drift check has
    /// something to compare the live candidate against (see
    /// `handleMessageCard`'s use of `refreshedInstructionBlocks`).
    var messageCardShownResults: [(source: String, translation: String, bounds: CGRect)] = []
    private var messageCardCandidateKey = ""
    private var messageCardCandidateCount = 0
    private var messageCardBusy = false
    private var readingMismatchCount = 0
    /// When the current instruction scan started; the scan's busy
    /// flag has a watchdog because revalidation rides on it.
    private var instructionBusySince: Date?

    /// Until when the screen is treated as text-dense (a menu,
    /// the map, a dialogue log) for subtitle purposes. The
    /// full-screen scans keep extending the window while the
    /// screen stays dense; see noteScreenScanForMenu.
    private var menuScreenActiveUntil: Date = .distantPast
    private var menuScreenActive: Bool { Date() < menuScreenActiveUntil }
    /// Addendum 22: the timed menu gate above flickers on system
    /// screens — it needs two consecutive dense scans with a
    /// matching fingerprint, and a settings list being scrolled
    /// never matches, so the gate kept dropping between scans and
    /// instruction chips leaked in bursts (session 6D6DD721,
    /// 2026-12-03 (Thu)). The screen-rules pass runs on its own
    /// cadence and flags these screens directly; remember when it
    /// last did, and let the chip suppression ride on that too.
    private var lastSystemScreenAt: Date = .distantPast
    private var systemScreenRecent: Bool { Date().timeIntervalSince(lastSystemScreenAt) < 5 }
    /// §9.1 diagnostic (display-lane audit, flapping-hypothesis
    /// candidate e, d7019c5): elapsed seconds since a recency stamp,
    /// or -1 when it was never set (.distantPast). Shared by the
    /// diagnostic fields on lastSystemScreenAt/lastPhoneScreenAt so a
    /// log readthrough can tell "never updated" from "updated a long
    /// time ago" at a glance. Pure and read-only — feeds no condition.
    static func elapsedOrUnset(_ stamp: Date, now: Date) -> Double {
        stamp == .distantPast ? -1 : now.timeIntervalSince(stamp)
    }
    /// Addendum 23: the same memory for phone screens. The
    /// instruction scan kept translating the phone's own text and
    /// showing it as chips next to (and after) the phone plates —
    /// the conversation's lines reappeared as chips over the
    /// message list the player had already navigated to
    /// (session C6C784D5, 2026-12-03 (Thu)).
    var lastPhoneScreenAt: Date = .distantPast
    var phoneScreenRecent: Bool { Date().timeIntervalSince(lastPhoneScreenAt) < 5 }
    /// Speed pass (2027-01-02): consecutive maybeAutoRead scans in a row
    /// whose own rich (image+text) screen.phone check came back false while
    /// the latch above was still covering for it. The 5s latch exists so a
    /// momentary miss of scanForInstruction's weaker text-only heuristic
    /// (addendum 79) doesn't flip screenKindTracker away from .phone while
    /// the phone is still genuinely up — but it decays on a flat clock
    /// regardless of whether the phone was actually closed seconds ago,
    /// which is what "残留" (the display outliving a real phone-close) was
    /// traced to: the richer per-scan signal already knows the phone is
    /// gone, yet phoneScreenRecent (and the instruction-lane's OR'd read of
    /// it) still reports true for up to 5 more seconds regardless. Two
    /// agreeing misses from maybeAutoRead's own stronger signal (same
    /// 2-confirm bar as ScreenKindTracker/phoneDriftStreak above, not a new
    /// threshold) end the latch immediately instead of waiting it out.
    private var phoneMissStreak = 0
    /// The only writer of `lastPhoneScreenAt`: called from maybeAutoRead's
    /// `if screen.phone, let phoneRect = screen.phoneRect { ...; return }`
    /// branch, where screen.phone was independently (image+text) confirmed
    /// true for THIS scan — never from scanForInstruction's own noteScreen-
    /// ScanForMenu call, whose `phone` argument already ORs in
    /// phoneScreenRecent (addendum 79 follow-up); stamping from there would
    /// make the latch re-arm itself forever once triggered once.
    func noteConfirmedPhoneScreen() {
        lastPhoneScreenAt = Date()
        phoneMissStreak = 0
    }
    /// Speed pass (2027-01-02): called from maybeAutoRead's non-phone
    /// branch (the rich scan just confirmed this frame is NOT a phone
    /// screen) to end the phoneScreenRecent latch early once that happens
    /// twice in a row, instead of always waiting out the full 5s decay —
    /// see phoneMissStreak's doc comment for why two agreeing misses, not
    /// one, is the bar. A no-op once the latch is already cold.
    func noteUnconfirmedPhoneScreen() {
        guard lastPhoneScreenAt != .distantPast else { return }
        phoneMissStreak += 1
        guard phoneMissStreak >= 2 else { return }
        lastPhoneScreenAt = .distantPast
        phoneMissStreak = 0
    }
    /// Addendum 47: the same memory for book pages. The memorial
    /// plaque panel's text was chipped by the instruction path and
    /// plastered as subtitles over the reading display (live
    /// 2026-12-26 (Sat)); a book page's text belongs to the book
    /// view alone.
    private var lastBookScreenAt: Date = .distantPast
    private var bookScreenRecent: Bool { Date().timeIntervalSince(lastBookScreenAt) < 5 }
    /// Addendum 53: debounced book/phone classification, fed every
    /// scan by noteScreenScanForMenu and read by applyScreenRules's
    /// callers so a single dropped OCR frame cannot flip a book page
    /// into the phone heuristics (see ScreenKindTracker).
    private let screenKindTracker = ScreenKindTracker()

    /// A screen full of text blocks is reading-mode territory:
    /// its lines are not live dialogue. The dialogue log's last
    /// line sits inside the subtitle band, so without this gate
    /// it was translated and plastered over the menu as a
    /// subtitle, and the phantom job kept aborting the menu's
    /// own auto read via the subtitle-priority check (user
    /// report with photo, 2026-11-28 (Sat)).
    /// Fingerprint of the previous text-dense scan. The gate
    /// arms only when two consecutive dense scans show the
    /// SAME screen: menus are static, gameplay is not. The
    /// density-only versions armed mid-drive whenever the
    /// HUD cluster (objective text, distance marker, street
    /// name, the subtitle itself) crossed the block count,
    /// and ate live dialogue in bursts (session 08E06198,
    /// 2026-11-28 (Sat): eight lines suppressed while
    /// driving). A scan that is sparse, or dense but
    /// different from the last one, releases the gate at
    /// once — leaving a menu must not mute the first lines
    /// spoken either (first version, same day 16:18).
    private var lastDenseScanFingerprint = ""

    func noteScreenScanForMenu(_ blocks: [ScreenOCR.Block], phone: Bool = false) {
        if Self.isBookScreen(blocks) { lastBookScreenAt = Date() }
        // Book takes precedence over phone, matching applyScreenRules's
        // own precedence (main.swift:~289: !book guards the phone
        // branches there too).
        screenKindTracker.observe(Self.isBookScreen(blocks) ? .book : (phone ? .phone : .none))
        let totalChars = blocks.reduce(0) { $0 + $1.text.count }
        guard blocks.count >= 6, totalChars >= 60 else {
            lastDenseScanFingerprint = ""
            menuScreenActiveUntil = .distantPast
            return
        }
        let fingerprint = Self.screenFingerprint(blocks)
        if !lastDenseScanFingerprint.isEmpty,
           Self.fingerprintMatches(fingerprint, lastDenseScanFingerprint) {
            menuScreenActiveUntil = Date().addingTimeInterval(3)
        } else {
            menuScreenActiveUntil = .distantPast
        }
        lastDenseScanFingerprint = fingerprint
    }

    func revalidateReadingChips(screenFingerprint: String) {
        guard readingOverlayShown || readingPanelAutoShown else {
            readingMismatchCount = 0
            return
        }
        // Plates are tracked against the picture (PlateTracker): they move
        // with the phone and go when it goes. The old fingerprint test cleared
        // the phone every seven seconds as its text shifted (addendum 6).
        if plateTrackRef != nil { readingMismatchCount = 0; return }
        // A book page's own jaccard hold in maybeAutoRead (addendum 48,
        // 0.15 bar) tolerates OCR noise on a long prose block far better
        // than this fingerprint's exact-text/position comparison — the
        // 14-miss counter below used to clear a book page on pure OCR
        // jitter alone, roughly every 8 s (live 2026-12-26 (Sat), session
        // 7F4669B3), while the hold check still considered it unchanged.
        // But bypassing this path OUTRIGHT whenever the book reader is
        // visible (the first fix tonight) swapped that bug for a slower
        // one: once the screen genuinely moved on, nothing caught it
        // except the 4 s auto-read loop's own lenient hold check or, in
        // one live case, the 15 s health-tick TTL backstop — a book page
        // stayed up 36+ s after the poster was gone, overlapping an OPEN
        // prompt chip the player had walked up to (session
        // 980E5CB0, 2026-12-26 (Sat) 21:4x). screenKindTracker is the
        // fix for both: it is already debounced (two confirmed scans),
        // so trust it instead of re-counting misses here. While it still
        // says .book, hold; once it has confirmed the screen is no
        // longer a book screen, clear immediately rather than waiting on
        // either slower path.
        if bookReader?.isVisible ?? false {
            if screenKindTracker.stable == .book {
                logger.record("display_core_slice7_compare", fields: [
                    "slot": "book", "existing": true,
                    "coordinator": displayCoordinator.isStillValid(by: .screenKindDebounce, echoing: true),
                ])
                readingMismatchCount = 0; return
            }
            logger.record("display_core_slice7_compare", fields: [
                "slot": "book", "existing": false,
                "coordinator": displayCoordinator.isStillValid(by: .screenKindDebounce, echoing: false),
            ])
            readingMismatchCount = 0
            clearReadingDisplay(reason: "screen_changed")
            return
        }
        // The phone has the exact same two-authorities defect the book
        // page had, and far more often: reconcilePhone (its own
        // memory + bounds-drift check, addendum 10/50) is the one
        // place that decides whether the phone display is still
        // correct, and routinely judges it fine — unchanged messages,
        // no drift — while this function, running independently on
        // the faster instruction-scan cadence, counted its own
        // mismatches against the exact-text/position fingerprint and
        // cleared it anyway. Confirmed live across many sessions that
        // night (e.g. session 9323D9DC, 11:57:42-11:58:57Z): phone
        // plates cleared and were redisplayed every 2-4 s continuously
        // for over a minute, every single "reading_auto_cleared" tagged
        // screen_changed, while reconcilePhone's own log (reading_layout
        // kind=phone_plates) kept reporting materially the same 1-2
        // blocks the whole time. Addendum 10 deliberately left pixel
        // tracking (PlateTracker, startPlateTracking) disabled for the
        // phone — a hand-held phone's animated background (water, idle
        // motion) gave false "content gone" pixel reads — so the kind
        // tracker (OCR-based, not pixel-based) is the right authority
        // here too, same as the book.
        if !phoneShownKeys.isEmpty {
            if screenKindTracker.stable == .phone {
                logger.record("display_core_slice7_compare", fields: [
                    "slot": "phone", "existing": true,
                    "coordinator": displayCoordinator.isStillValid(by: .screenKindDebounce, echoing: true),
                ])
                readingMismatchCount = 0; return
            }
            logger.record("display_core_slice7_compare", fields: [
                "slot": "phone", "existing": false,
                "coordinator": displayCoordinator.isStillValid(by: .screenKindDebounce, echoing: false),
            ])
            readingMismatchCount = 0
            clearReadingDisplay(reason: "screen_changed")
            return
        }
        lastReadingValidationAt = Date()
        let shown = !readingShownFingerprint.isEmpty
            ? readingShownFingerprint : autoReadShownFingerprint
        guard !shown.isEmpty else { return }
        if Self.fingerprintRetained(screenFingerprint, shown: shown) {
            logger.record("display_core_slice7_compare", fields: [
                "slot": "generic", "existing": true,
                "coordinator": displayCoordinator.isStillValid(by: .fingerprintMissCount, echoing: true),
            ])
            readingMismatchCount = 0
            return
        }
        readingMismatchCount += 1
        // Hold the display through brief churn: a retranslation
        // of the new screen usually lands within a few scans and
        // replaces the chips wholesale, so clearing at the old
        // two-miss threshold only bought a blank gap on every
        // menu pan (user report, 2026-11-28 (Sat)). Fourteen straight
        // misses (addendum 51) still bound how long a stale display
        // can linger — about 8 s at this scan's measured cadence
        // (session 7F4669B3, live 2026-12-26 (Sat)) — and the
        // 15-second TTL in the health tick remains the backstop. A
        // book page never reaches this bar at all now: see the
        // bookReader check above.
        guard readingMismatchCount >= 14 else { return }
        readingMismatchCount = 0
        logger.record("display_core_slice7_compare", fields: [
            "slot": "generic", "existing": false,
            "coordinator": displayCoordinator.isStillValid(by: .fingerprintMissCount, echoing: false),
        ])
        clearReadingDisplay(reason: "screen_changed")
    }

    /// Drops the reading display (chips and panel) and logs
    /// why. Shared by the revalidation path and the
    /// Vision-stall path below.
    func clearReadingDisplay(reason: String) {
        readingShownFingerprint = ""
        autoReadShownFingerprint = ""
        messageCardShownKey = ""
        messageCardShownResults = []
        // A cleared phone display must be showable again while the
        // phone is still up (addendum 10).
        phoneShownKeys = []
        phoneShownBounds = [:]
        phoneDriftStreak = 0
        if readingPanelAutoShown {
            readingPanel?.orderOut(nil)
            readingPanelAutoShown = false
        }
        if readingOverlayShown {
            readingOverlay?.orderOut(nil)
            bookReader?.orderOut(nil)
            readingOverlayShown = false
            autoReadOverlayShown = false
        }
        // Both display paths must drop the stamp a fresh read is gated
        // on. Scoping this to only the panel path (as it was) meant a
        // cleared book page's fingerprint stayed in lastAutoReadFingerprint;
        // maybeAutoRead's own "same screen as last time" check
        // (fingerprintMatches) then saw its stale stamp still matching
        // the unchanged screen and never re-read it — the display was
        // gone but every later scan treated the screen as already
        // handled, forever (live report, reading_auto_displayed at
        // 12:15:47Z, cleared 12:15:55Z, never redisplayed despite
        // repeated reading_auto_check / reading_auto_stable_fallback).
        lastAutoReadFingerprint = ""
        logger.record("reading_auto_cleared", fields: ["reason": reason])
        // Display-core Phase 2 slice 4 (docs/display-core-inventory.md §8):
        // mirrors the stamp reset above into the coordinator's own
        // generation bookkeeping, same spirit as slice 3's
        // clearInstructionLane. menuCover is deliberately excluded: this
        // function never touches menuShownBounds (§3.1), so clearing that
        // slot here would claim an effect this function doesn't have.
        displayCoordinator.clear(.readingContent(.gameplayChips), reason: reason)
        displayCoordinator.clear(.readingContent(.phonePlates), reason: reason)
        displayCoordinator.clear(.readingContent(.messageCard), reason: reason)
        displayCoordinator.clear(.readingContent(.book), reason: reason)
    }

    /// Display-lifetime guarantee and scan-health escalation,
    /// ticked every two seconds independently of the OCR layer.
    /// A reading display whose revalidation has not run for
    /// 15 seconds is stale by definition: the full-screen OCR
    /// can wedge inside Vision while capture and subtitles keep
    /// running (seen twice on 2026-11-28 (Sat)), and the chips
    /// must not outlive their screen just because their janitor
    /// died. If the wedge persists for 90 seconds, only a fresh
    /// process cures it, so the app relaunches itself once —
    /// never while a recording is unfinished, never in
    /// collection mode (where the scans are intentionally
    /// idle), and at most once per ten minutes.
    /// Addendum 65: polls free memory / swap fill every health tick (2s)
    /// and throttles gemmaBookGate's ceiling to match — deferred by
    /// addendum 54/62 pending its own measurement, now that live swap
    /// pressure is confirmed on this machine (see performance notes).
    /// Logs only on an actual tier change, not every poll. Addendum 70:
    /// the raw tier is debounced (GemmaTierDebouncer) before being
    /// applied, so noise near a boundary no longer resizes the gate.
    private func adjustGemmaConcurrency() {
        guard let snapshot = MemoryPressure.snapshot() else { return }
        let raw = MemoryPressure.gemmaSlots(for: snapshot, ceiling: Self.gemmaBookGateCeiling)
        let desired = gemmaTierDebouncer.update(raw)
        Task { [weak self, logger] in
            guard let self else { return }
            let changed = await self.gemmaBookGate.resize(to: desired)
            if changed {
                logger?.record("gemma_gate_resize", fields: [
                    "slots": desired,
                    "free_mb": Int(snapshot.freeMB.rounded()),
                    "swap_used_pct": Int((snapshot.swapUsedFraction * 100).rounded()),
                ])
            }
        }
    }

    private func healthTick() {
        let now = Date()
        // Addendum 9: keep the overlay windows on the preview's
        // current frame (and the occlusion suppression current) even
        // when no window delegate event fires — a cross-display move
        // of the preview can otherwise leave a hidden overlay behind
        // on the wrong display until it is next shown.
        alignOverlay()
        noteScreenOCRGateAge()
        // Addendum 62: cheap no-op (lock + bool/date read) unless the
        // cache gained new entries and at least 20 s passed since the
        // last write — a backstop for a crash or kill between health
        // ticks; the self-relaunch handover below saves unconditionally.
        Self.readingCache.saveIfDue(signature: ReadingPrompt.cacheSignature())
        adjustGemmaConcurrency()
        // Independent video health check (fourth review 3R.2):
        // a capture session that wedges silently — no runtime
        // error, no disconnect, frames simply stop — is
        // restarted by the source itself, on the same budget
        // as the notification-driven recoveries.
        (source as? CaptureSource)?.recoverIfFramesStalled()
        // Subtitle OCR silence is a separate failure from a
        // frame stall and from the screen-OCR stall below:
        // the Vision call wedges inside recognize() and no
        // subtitle is ever produced again while the picture
        // keeps flowing (session A87FBAA1, 2026-11-28 (Sat)).
        // The source abandons the wedged queue/engine itself.
        (source as? CaptureSource)?.recoverIfSubtitleOCRStalled()
        // While the subtitle OCR is stalled, the scans that
        // revalidate the reading display cannot complete
        // either (same Vision wedge), so a menu's chips would
        // sit frozen over gameplay until the 15-second TTL.
        // Drop them at detection instead (user report,
        // 2026-11-28 (Sat) 16:38).
        if let capture = source as? CaptureSource,
           capture.isSubtitleOCRStalled,
           readingOverlayShown || readingPanelAutoShown,
           screenChangedSinceReadingValidation() {
            clearReadingDisplay(reason: "screen_changed_during_stall")
        }
        // If the subtitle OCR's own recoveries restore
        // nothing — two queue/engine swaps with no completion
        // in between — the wedge is not in the engine but in
        // Vision's process-wide capacity queue (stack sample
        // 2026-11-28 (Sat) 16:32: every wedged thread parked
        // in VNControlledCapacityTasksQueue waiting for a
        // slot that never frees), and only a fresh process
        // clears it. Escalate to a self-relaunch on its own
        // cooldown, under the same recording guard as the
        // screen-OCR path below.
        if let capture = source as? CaptureSource, !collectionMode,
           capture.subtitleOCRWedgeSuspected {
            if recordingMute || CaptureRecorder.hasAnyUnfinishedRecording {
                if !visionRelaunchPending {
                    visionRelaunchPending = true
                    logger.record("vision_relaunch_pending", fields: [:])
                    readingStatus?.stringValue =
                        "読み取りが応答していません（録画終了後に復旧します）"
                }
            } else if !visionRelaunchPending {
                // Note 2151: no app relaunch for an OCR wedge. This
                // path is reached only with the workers explicitly
                // off (in-process Vision); subtitles stay stopped and
                // the state is recorded once.
                visionRelaunchPending = true
                logger.record("vision_wedged_no_relaunch", fields: [:])
            }
        }
        if readingOverlayShown || readingPanelAutoShown,
           let validated = lastReadingValidationAt,
           now.timeIntervalSince(validated) > 15,
           screenChangedSinceReadingValidation(),
           !autoReadBusy {
            // Display-lane audit (2026-12-27), live evidence session
            // 5D64C603: a book page that grew from 233 to 410 chars
            // (a longer page turned to) was already being retranslated
            // (book_view_started at :37, autoReadBusy true) when this
            // TTL fired on the OLD page's stale validation stamp at
            // :47 and tore the overlay down — ten seconds before the
            // in-flight gemma call (10374ms) finished and would have
            // replaced it anyway. The gap between the tear-down and the
            // replacement left the raw English page fully uncovered.
            // The in-flight translation's own completion already owns
            // clearing/redisplaying this screen (bookReader?.orderOut
            // + presentReading/append), so the TTL has nothing to add
            // here but an early, needless blank window — skip it while
            // autoReadBusy is true and let the completion land.
            // Addendum 61: this TTL path duplicated clearReadingDisplay's
            // clearing logic inline instead of calling it, and still had
            // the bug addendum 31 already fixed there — lastAutoReadFingerprint
            // was only reset under readingPanelAutoShown, never under
            // readingOverlayShown (the book/chip overlay path). A book or
            // menu page displayed once via that path, then TTL-cleared off
            // screen while the player sat on the same unchanged scene, left
            // its stale fingerprint in place forever: maybeAutoRead's
            // fingerprintMatches saw the (unchanged) screen as already
            // handled and never re-read it, so reading_auto_check kept
            // firing with nothing ever shown again (live, session
            // B3616E16, 2026-12-26 (Sat) 16:23-16:31, one static menu).
            logger.record("reading_ttl_cleared", fields: [:])
            logger.record("display_core_slice7_compare", fields: [
                "slot": "reading_ttl", "existing": false,
                "coordinator": displayCoordinator.isStillValid(by: .validationTTL, echoing: false),
            ])
            clearReadingDisplay(reason: "ttl")
            readingMismatchCount = 0
            lastReadingValidationAt = nil
        }
        if instructionOverlayShown,
           now.timeIntervalSince(lastScreenOCRSuccessAt) > 15 {
            // Display-core slice 3: this used to leave instructionTask
            // running — its completion guard (requestID/candidateText,
            // both reset here) already blocked it from displaying late,
            // so this only stops a now-pointless translation early.
            clearInstructionLane(reason: "ttl")
            logger.record("instruction_ttl_cleared", fields: [:])
        }
        // A pending recovery clears itself if the scan layer
        // recovered on its own in the meantime.
        if screenOCRRecoveryPending,
           now.timeIntervalSince(lastScreenOCRSuccessAt) <= 90 {
            screenOCRRecoveryPending = false
        }
        guard source is CaptureSource, !collectionMode,
              now.timeIntervalSince(lastScreenOCRSuccessAt) > 90
        else { return }
        // While a recording (or the mute state) suppresses the
        // relaunch, a REAL stall is remembered as pending
        // (fourth review R4-01) and performed on the first tick
        // after the suppression lifts. The stall flag means the
        // gate is held by a hung dispatch; during a plain mute
        // no dispatch runs, so nothing becomes pending.
        if recordingMute || CaptureRecorder.hasAnyUnfinishedRecording {
            if screenOCRStalled, !screenOCRRecoveryPending {
                screenOCRRecoveryPending = true
                logger.record("screen_ocr_recovery_pending", fields: [:])
                readingStatus?.stringValue =
                    "読み取りが応答していません（録画終了後に復旧します）"
            }
            return
        }
        // Note 2151: no app relaunch for a screen-OCR stall. With
        // the screen worker, a hung scan times out in 8 s and the
        // worker is replaced; the stall is only recorded here.
        if !screenOCRRecoveryPending {
            screenOCRRecoveryPending = true
            logger.record("screen_ocr_stalled_no_relaunch", fields: [:])
        }
    }

    /// The relaunch handover, shared by the screen-OCR stall
    /// path above and the Vision-wedge path. Handover order
    /// (fourth review 3R.2): the successor's executable is
    /// confirmed BEFORE anything is torn down — the old
    /// order stopped the input first and only then
    /// discovered a nil executableURL, returning with the
    /// input dead and no relaunch at all.
    private func performSelfRelaunch(reason: String) {
        guard let executable = Bundle.main.executableURL else {
            logger.record("app_self_relaunch_failed",
                          fields: ["reason": "no_executable"])
            return
        }
        logger.record("app_self_relaunch", fields: ["reason": reason])
        logger.flush()
        // Hand over, don't share: the recording guard above
        // already proves no save is in flight. The capture
        // device is released and CONFIRMED stopped, then the
        // translation server is stopped so its port is free,
        // and only then does the successor start — the two
        // processes never configure the same device or fight
        // over the port. The chain runs on a background queue:
        // the server stop can block for seconds and must not
        // freeze the UI. If the successor fails to start, our
        // own input is brought back instead of sitting stopped
        // (the ten-minute cooldown above prevents a relaunch
        // loop); the translation server then restarts itself
        // through ensureServer's restart claim, because the
        // handover stop is not terminal.
        //
        // The teardown here deliberately avoids two things
        // that killed this process on 2026-11-28 (Sat),
        // proven by the crash reports: stopInput() (its
        // window closes start a full-screen exit transition
        // whose AppKit completion messages a dying object —
        // GTAOverlay-2026-11-28-162228.ips and two siblings,
        // all on the main thread in _NSExitFullScreen-
        // TransitionController) and NSApp.terminate (the
        // same teardown family; four more reports fault in
        // the timer callback's autorelease pool drain).
        // Instead only the capture source stops — no windows,
        // no timers — and once a live successor is confirmed
        // this process leaves through exit(0), which runs no
        // AppKit teardown at all. If the successor fails,
        // startCapture performs the full stopInput itself
        // and the app carries on in-process.
        let capture = source as? CaptureSource
        let translator = self.translator
        DispatchQueue.global(qos: .utility).async {
            capture?.stop()
            if let capture {
                let stopped = DispatchSemaphore(value: 0)
                let waitStart = CFAbsoluteTimeGetCurrent()
                capture.whenStopped { stopped.signal() }
                let confirmed = stopped.wait(timeout: .now() + 5) == .success
                // Whether the device was really released before the
                // successor configures it (two successors lost their
                // frames 16 s in; the handover never recorded this).
                self.logger.record("app_self_relaunch_capture_stopped",
                                   fields: ["confirmed": confirmed,
                                            "wait_ms": (CFAbsoluteTimeGetCurrent() - waitStart) * 1_000])
            }
            translator?.stopForHandover()
            let process = Process()
            process.executableURL = executable
            process.arguments = ["--capture"]
            guard (try? process.run()) != nil else {
                DispatchQueue.main.async {
                    self.logger.record("app_self_relaunch_failed", fields: [:])
                    self.startCapture(matching: nil)
                }
                return
            }
            // A successful spawn proves the child exists, not
            // that it survived startup: in the field
            // (2026-11-28 (Sat) 16:22) the successor died in
            // its first seconds and this process terminated
            // anyway, leaving nothing running at all. Watch
            // the child briefly; only a live successor earns
            // our exit. If it is gone, stay alive and bring
            // our own input back, like the spawn-failure path
            // above (the ten-minute cooldown prevents a loop;
            // the translation server restarts itself through
            // ensureServer's claim, as there).
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
                if process.isRunning {
                    // exit(0), not NSApp.terminate: see the
                    // crash note above. The logger is flushed
                    // first so the handover stays on record.
                    // Addendum 62: the reading cache is saved
                    // unconditionally here too — this exit runs no
                    // AppKit teardown, so the periodic save in
                    // healthTick (up to 20 s stale) is the only other
                    // chance, and a handover is exactly the moment
                    // this cache's whole value (surviving the restart)
                    // is at stake.
                    self.logger.record("app_self_relaunch_exit", fields: [:])
                    self.logger.flush()
                    Self.readingCache.save(signature: ReadingPrompt.cacheSignature())
                    exit(0)
                } else {
                    DispatchQueue.main.async {
                        self.logger.record("app_self_relaunch_failed",
                                           fields: ["reason": "successor_died"])
                        self.startCapture(matching: nil)
                    }
                }
            }
        }
    }

    /// Note 2352 P0-6/P1-8: the action of a button-prompt line, or nil.
    /// A prompt is a button glyph (△ □ ○ ×, often read as A / D / O / X)
    /// next to an ALL-CAPS action of one to four words starting with an
    /// action verb ("A CLOSE" -> "CLOSE", "STOW BAG □" -> "STOW BAG").
    /// Without a glyph only a standalone line of up to three words counts.
    /// Menu navigation is never a prompt.
    static let promptGlyphs: Set<String> = ["△", "□", "○", "×", "✕", "◯", "⊗", "▢", "a", "o", "x", "d", "®",
                                            "l1", "l2", "l3", "r1", "r2", "r3", "(l1", "(l2", "(l3", "(r1", "(r2", "(r3",
                                            // × and ○ as the OCR read them next to TALK (addendum 4):
                                            // "TALK Y", "TALK 8", "TALK *", "TALK &", "DECLINE C".
                                            "y", "8", "*", "&", "c", "b", "•", "(r)", "(r))", "(l)"]
    /// Glyphs that are only symbols: next to one of these any ALL-CAPS
    /// action is a prompt, verb list or not (addendum 4: TAUNT was not in
    /// the list and never got a chip, while TALK above it did).
    static let symbolGlyphs: Set<String> = ["△", "□", "○", "×", "✕", "◯", "⊗", "▢", "®"]
    static let promptVerbs: Set<String> = [
        "close", "open", "stow", "take", "enter", "pick", "drop", "search", "loot", "talk", "buy", "sell",
        "use", "hold", "change", "swap", "store", "put", "remove", "equip", "interact", "get", "carry",
        "lock", "unlock", "sit", "leave", "shower", "scrub", "move", "rob", "steal", "hide", "reload",
        "call", "answer", "accept", "decline", "start", "stop", "skip", "refuel", "repair", "wash", "eat",
        "drink", "smoke", "dance", "rest", "sleep", "inspect", "check", "read", "collect", "grab", "give",
        "pay", "wear", "try", "browse", "cash", "rent", "hire", "climb", "jump", "push", "pull", "knock",
        "ring", "flip", "turn", "toggle", "deposit", "withdraw", "sit", "stand", "lie", "play", "watch",
        // Addendum 4: interaction prompts beside TALK.
        "taunt", "greet", "insult", "flirt", "threaten", "compliment", "apologize", "ask", "tell", "hug",
        "kiss", "wave", "follow", "wait", "help", "ignore", "intimidate", "show", "drive", "ride", "park",
        "honk", "crouch", "cover", "pet", "feed", "fill", "plant", "detonate", "throw", "inspect", "dive",
        // Addendum 5: the workout prompts.
        "lower", "release", "lift", "raise", "press", "squat", "rep"]
    static let navigationLabels: Set<String> = [
        "scroll", "send", "back", "exit", "select", "zoom", "navigate", "confirm", "cancel", "next", "previous",
        "prev", "next page", "previous page", "hide text", "show text", "put back", "set destination", "menu",
        "options", "continue", "quit", "go back", "return", "tab", "page", "filter", "sort", "details", "info",
        "view on map", "waypoint", "set waypoint", "legend", "close menu"]

    static func buttonPromptAction(_ line: String, standalone: Bool) -> String? {
        var tokens = line.trimmingCharacters(in: .whitespaces).split(separator: " ").map(String.init)
        var glyph = false
        var symbol = false
        // A token with no letters is a glyph as read too ("LOWER 12) 12)"
        // is LOWER with L2, addendum 5).
        let isGlyph: (String) -> Bool = { promptGlyphs.contains($0.lowercased()) || !$0.contains(where: \.isLetter) }
        while let first = tokens.first, isGlyph(first) {
            symbol = symbol || symbolGlyphs.contains(first); tokens.removeFirst(); glyph = true
        }
        while let last = tokens.last, isGlyph(last) {
            symbol = symbol || symbolGlyphs.contains(last); tokens.removeLast(); glyph = true
        }
        guard (1...4).contains(tokens.count), let verb = tokens.first?.lowercased() else { return nil }
        let action = tokens.joined(separator: " ")
        let letters = action.filter(\.isLetter)
        guard letters.count >= 3, letters == letters.uppercased() else { return nil }
        // SELECT and EXIT are the exception (addendum 8): beside a real
        // glyph on the phone they are the primary actions, and this
        // morning only REMINDERS earned a chip. BACK joins them
        // (addendum 9): the pause menu's bottom-right cluster
        // ("PHOTO STUDIO △ SELECT ✕ BACK ○", user photo 2026-12-02
        // (Wed)) is a prompt row, not menu traversal, and the user
        // requires bottom-right prompts to be chipped. The other
        // navigation labels stay excluded even with a glyph
        // (2352 P0-6, addendum 4: "SEND ×" is menu traversal).
        guard !navigationLabels.contains(action.lowercased())
                || (symbol && ["select", "exit", "back"].contains(action.lowercased())) else { return nil }
        // A known action verb, or any action next to a real button symbol,
        // or a word the dictionary knows as a prompt (TAUNT, LOOT, ...).
        let known = promptVerbs.contains(verb) || readingTerms[action.lowercased()] != nil
        guard known || symbol else { return nil }
        guard glyph || (standalone && tokens.count <= 3) else { return nil }
        return action
    }

    /// Addendum 32: a sentence-case contextual prompt ("Talk to
    /// Brian", live 2026-12-07 (Mon), recording 214806 at 254 s). It
    /// fell through every existing test: too few words for
    /// looksLikeInstruction, not ALL-CAPS for buttonPromptAction, and
    /// no button glyph beside it -- yet its position passed the
    /// bottom band, so only the shape tests stood in the way. The
    /// shape asked for here: one line of two to five words in
    /// sentence case, opening with a known prompt verb, with no
    /// colon (a name card or dialogue line has one) and no trailing
    /// period (a subtitle sentence has one). Subtitle lines are
    /// still excluded by the caller's subtitle matching.
    static func contextPromptAction(_ text: String) -> String? {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.contains("\n"), !line.contains(":"), !line.hasSuffix(".") else { return nil }
        let words = line.split(separator: " ").map(String.init)
        guard (2...5).contains(words.count), let first = words.first else { return nil }
        guard promptVerbs.contains(first.lowercased()) else { return nil }
        guard let firstLetter = first.first(where: { $0.isLetter }),
              firstLetter.isUppercase else { return nil }
        // Not Title Case throughout: a place name ("South Vice-Dale
        // County") capitalizes every word, a prompt keeps its
        // function words lowercase ("to", "the", "on"...).
        guard words.dropFirst().contains(where: { word in
            guard let c = word.first(where: { $0.isLetter }) else { return false }
            return c.isLowercase
        }) else { return nil }
        let letters = line.filter(\.isLetter)
        guard !letters.isEmpty, letters != letters.uppercased() else { return nil }
        return line
    }

    /// Addendum 9: the text of a dialogue-choice line without its
    /// button hint, or nil. A choice is an ALL-CAPS sentence or name
    /// with a button hint at an edge ("HOW YOU BEEN? ✕", "THINK
    /// IT'LL SELL? □", "MS. SHARLEEN L2"). Unlike buttonPromptAction
    /// it asks for no known verb and no true symbol glyph: a choice's
    /// ✕ is often read as the letter X, which is a hint token but not
    /// a symbol, and "how" / "think" start no verb list — so the
    /// whole choice list fell out of the prompt path while GREET /
    /// TAUNT beside the same conversation were chipped (live
    /// 2026-12-02 (Wed), user photo; the choices appear in no log
    /// event of the session at all).
    static func dialogueChoiceText(_ line: String) -> String? {
        var tokens = line.trimmingCharacters(in: .whitespaces).split(separator: " ").map(String.init)
        var hint = false
        let isHint: (String) -> Bool = { promptGlyphs.contains($0.lowercased()) || !$0.contains(where: \.isLetter) }
        while let first = tokens.first, isHint(first) { tokens.removeFirst(); hint = true }
        while let last = tokens.last, isHint(last) { tokens.removeLast(); hint = true }
        guard hint, !tokens.isEmpty else { return nil }
        let text = tokens.joined(separator: " ")
        let letters = text.filter(\.isLetter)
        guard letters.count >= 3, letters == letters.uppercased() else { return nil }
        return text
    }

    /// An instruction is a sentence, not a HUD label: the weapon
    /// wheel's "WEAPONS ITEMS" header and the money counter live in
    /// the same top band and were translated on the first live run.
    /// Require several words with real lowercase letters in them —
    /// prompts are written in sentence case, labels are not.
    private static func looksLikeInstruction(_ text: String) -> Bool {
        let words = text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        guard words.count >= 4, text.count >= 15 else { return false }
        let lowercaseWords = words.filter { word in
            word.unicodeScalars.contains {
                CharacterSet.lowercaseLetters.contains($0)
            }
        }
        guard lowercaseWords.count >= 2 else { return false }
        // A sentence prompt always has a word that STARTS
        // lowercase ("to", "and", "the", ...). A map heading
        // ("JASON & LUCIA MAP BRIEF PROGRESS") or a place name
        // ("South Vice-Dale County") has every word starting
        // uppercase — labels, not sentences — and passed the
        // lowercase test only because Title Case words contain
        // lowercase letters inside (live 2026-11-28 (Sat): the
        // map heading was translated as an instruction chip).
        guard words.contains(where: { word in
            guard let first = word.unicodeScalars.first else { return false }
            return CharacterSet.lowercaseLetters.contains(first)
        }) else { return false }
        // General-case guard: a candidate whose letters are mostly
        // uppercase is a heading or signage, not a sentence, even
        // when OCR noise mixes a few lowercase letters into it
        // (live 2026-11-28 (Sat): "JASON & LUCIA MAP BRIEF
        // PROGRESS grine Bay" — the place name OCR'd with a
        // lowercase first letter slipped past the rule above).
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        if letters.count >= 10 {
            let upper = letters.filter { CharacterSet.uppercaseLetters.contains($0) }.count
            if Double(upper) / Double(letters.count) >= 0.6 { return false }
        }
        return true
    }

    /// Prompt matching tolerant of OCR jitter: word-level overlap,
    /// because a two-line prompt has too few lines for the line-based
    /// fingerprint used for whole screens.
    private static func promptMatches(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        let wa = Set(a.lowercased().components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty })
        let wb = Set(b.lowercased().components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty })
        guard !wa.isEmpty, !wb.isEmpty else { return false }
        return Double(wa.intersection(wb).count) / Double(wa.union(wb).count) >= 0.6
    }

    /// Addendum 68: refreshes an already-shown instruction prompt's
    /// blocks to the bounds its matching candidate has NOW, the same
    /// tolerance reconcilePhone (addendum 10) and reconcileMenu
    /// (addendum 65) already use for their own drift correction (0.012
    /// center, 0.02 width) — kept as one shared bar rather than a new
    /// one invented for this third path. A shown block with no
    /// same-source candidate this scan (the OCR briefly missed a line)
    /// keeps its last known bounds rather than being dropped.
    static func refreshedInstructionBlocks(
        shown: [(source: String, translation: String, bounds: CGRect)],
        candidates: [(text: String, bounds: CGRect)]
    ) -> (blocks: [(source: String, translation: String, bounds: CGRect)], drifted: Bool) {
        var drifted = false
        let blocks = shown.map { item -> (source: String, translation: String, bounds: CGRect) in
            guard let candidate = candidates.first(where: { $0.text == item.source }) else { return item }
            if abs(item.bounds.midX - candidate.bounds.midX) > 0.012
                || abs(item.bounds.midY - candidate.bounds.midY) > 0.012
                || abs(item.bounds.width - candidate.bounds.width) > 0.02 {
                drifted = true
            }
            return (source: item.source, translation: item.translation, bounds: candidate.bounds)
        }
        return (blocks, drifted)
    }

    /// One fingerprint unit: a text line with the quantized
    /// center of the block it came from (fourth review 4R.1).
    /// Text alone called the same words at a different place
    /// the same screen content — a scrolled menu, a repeated
    /// label in another column. Centers are quantized to a
    /// twentieth of the frame so bounds jitter from OCR does
    /// not churn the units.
    private static func fingerprintUnits(text: String, bounds: CGRect) -> [String] {
        let cx = Int((bounds.midX * 20).rounded())
        let cy = Int((bounds.midY * 20).rounded())
        return text.components(separatedBy: "\n").map { "\($0)@\(cx),\(cy)" }
    }

    private static func screenFingerprint(_ blocks: [ScreenOCR.Block]) -> String {
        blocks.flatMap { fingerprintUnits(text: $0.text, bounds: $0.bounds) }
            .joined(separator: "\n")
    }

    /// OCR jitter makes the same screen read slightly differently
    /// between polls; two fingerprints count as the same screen
    /// when most of the smaller line set is shared. This is the
    /// overlap coefficient, not Jaccard: background text seen
    /// through a translucent menu changes from scan to scan, so
    /// Jaccard kept calling one static menu a different screen —
    /// the auto reader retranslated and redisplayed it every few
    /// seconds while revalidation kept clearing it in between
    /// (the churn loop seen live on 2026-11-28 (Sat)). Tolerating
    /// lines that arrive or leave on either side keeps a static
    /// screen "the same" while a real menu change, which swaps
    /// most of the item list, still reads as different.
    private static func fingerprintMatches(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        let sa = Set(a.components(separatedBy: "\n"))
        let sb = Set(b.components(separatedBy: "\n"))
        guard !sa.isEmpty, !sb.isEmpty else { return false }
        let shared = sa.intersection(sb).count
        return Double(shared) / Double(min(sa.count, sb.count)) >= 0.7
    }

    /// Display continuation is a different question from "is this
    /// the same screen" (second review, P1-06): the shown lines
    /// are the denominator, and the display survives while at
    /// least half of them are still on screen. The overlap
    /// coefficient above uses the smaller set, so a nearly empty
    /// current scan that shares its few lines with the shown set
    /// counted as a match; and at 0.7, a menu whose selection
    /// highlight hides a row or two per scan failed the check
    /// twice running and lost its translation while the user
    /// was still in the menu (2026-11-28 (Sat)).
    private static func fingerprintRetained(_ current: String, shown: String) -> Bool {
        guard !current.isEmpty, !shown.isEmpty else { return false }
        if current == shown { return true }
        let currentLines = Set(current.components(separatedBy: "\n"))
        let shownLines = Set(shown.components(separatedBy: "\n"))
        guard !shownLines.isEmpty else { return false }
        let shared = shownLines.intersection(currentLines).count
        return Double(shared) / Double(shownLines.count) >= 0.5
    }

    /// One gated reading-path translation (fourth review
    /// 4R.1): acquire the scheduler slot at the caller's
    /// priority — reading waits at most thirty seconds —
    /// translate, release. nil when the slot was not granted
    /// in time or the translation itself failed; the reading
    /// paths already treat nil as "no translation for this
    /// unit". This replaces the waitForSubtitlePriority poll
    /// (third review P1-05): instead of spinning until the
    /// subtitle queue drains, requests now queue by priority
    /// and a subtitle that arrives mid-read is next in line
    /// the moment the current request returns.
    /// Generation cap for one reading request (note 1035 C10): a Japanese
    /// rendering runs well under one token per English character, so the
    /// source length plus a margin bounds a runaway generation (a looping
    /// model held the shared server for the whole cap before: 1,024 tokens
    /// for any block) without cutting a real translation.
    static func isStandaloneLabelForBench(_ line: String) -> Bool { isStandaloneLabel(line) }

    static func readingTokenLimit(for text: String) -> Int {
        // Addendum 31: the old cap (source characters + 32) starved
        // long blocks -- Japanese needs well over one token per source
        // character, and magazine blocks came back cut mid-word
        // (session EEF80AF6). The cap only bounds runaway output; a
        // finished translation stops at EOS long before it.
        max(64, min(1024, Int(Double(text.count) * 1.6) + 64))
    }

    /// An instruction chip's text (addendum 4). Button-prompt lines are
    /// translated one by one: the button glyph as the OCR read it ("TALK Y",
    /// "TALK 8", "DECLINE C") is stripped, the dictionary is tried, and an
    /// empty result is retried once without the remembered failure. A line
    /// still empty is left out — no blank line in a chip ("承諾\n" for
    /// "ACCEPT / DECLINE C"). Sentences go as one block, as before.
    private func translateInstruction(_ text: String) async -> String {
        let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let prompts = lines.map { Self.buttonPromptAction($0, standalone: lines.count == 1) ?? Self.promptCore($0) }
        let isPromptList = !lines.isEmpty && prompts.allSatisfy { core in
            core.split(separator: " ").count <= 4 && core.filter(\.isLetter) == core.filter(\.isLetter).uppercased()
        }
        guard isPromptList else {
            var result = await translateReadingBlock(text, priority: .instruction)
            if result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result = await translateReadingBlock(text, priority: .instruction, retryFailed: true)
            }
            return result.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .joined(separator: "\n")
        }
        var out: [String] = []
        for core in prompts {
            if let term = Self.lookupReadingTerm(core) { out.append(term); continue }
            var value = await translateReadingBlock(core, priority: .instruction)
            if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                value = await translateReadingBlock(core, priority: .instruction, retryFailed: true)
            }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                // Addendum 11: a prompt line whose translation
                // comes back empty still gets a chip with the
                // source text — a person's name (KENTON) needs no
                // translation, and a silently missing chip reads
                // as "the app gave up" (live report, 2026-12-02).
                logger.record("instruction_line_shown_source", fields: ["source": core])
                out.append(core)
            } else {
                out.append(trimmed)
            }
        }
        return out.joined(separator: "\n")
    }

    /// A prompt line without stray one-character tokens at either end.
    static func promptCore(_ line: String) -> String {
        // Addendum 11: an edge token carrying symbol noise from an
        // icon OCR ("KF*" from the person icon) is stray too — it
        // kept the core untranslatable and the line was dropped.
        func isStray(_ token: String) -> Bool {
            token.filter({ $0.isLetter || $0.isNumber }).count <= 1
                || promptGlyphs.contains(token.lowercased())
                || token.contains(where: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "-" })
        }
        var tokens = line.split(separator: " ").map(String.init)
        while let last = tokens.last, isStray(last), tokens.count > 1 { tokens.removeLast() }
        while let first = tokens.first, isStray(first), tokens.count > 1 { tokens.removeFirst() }
        return tokens.joined(separator: " ")
    }

    /// A short all-caps prompt list (addendum 11). Dialogue that
    /// happens to share words with a prompt on screen ("treasure
    /// hunting" talked about while the TREASURE HUNTING prompt is
    /// up) must not get the prompt excluded as a subtitle line.
    static func isPromptShaped(_ text: String) -> Bool {
        let lines = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !lines.isEmpty else { return false }
        return lines.allSatisfy { line in
            let core = buttonPromptAction(line, standalone: lines.count == 1) ?? promptCore(line)
            let letters = core.filter(\.isLetter)
            return core.split(separator: " ").count <= 4 && !letters.isEmpty
                && letters == letters.uppercased()
        }
    }

    /// Addendum 16: a lone scrap that mixes letters and digits
    /// inside a word ("DIT1&NOT", "NO71-", "TУ51КT1") is OCR noise
    /// off plates and textures, not UI text. Real prompts keep
    /// digits in their own tokens ("CHAPTER 1") or spread them
    /// over several tokens ("SPEED 1/2/3 L2 R2").
    static func isNoiseBlock(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains("\n") else { return false }
        let tokens = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard tokens.count <= 2 else { return false }
        return tokens.contains { token in
            token.count >= 3
                && token.contains(where: { $0.isLetter })
                && token.contains(where: { $0.isNumber })
        }
    }

    /// Addendum 19 (2026-12-02): floating message cards. In a cutscene
    /// a text message can appear as a card floating mid-screen
    /// (Lucia's "Hey babe! This my new number – Lucia Caminos." over
    /// the bar scene, recording 215935): it is not on a phone, not in
    /// the subtitle band, and the auto-read path stays out of dialogue
    /// scenes, so nothing ever translated it (user report, 2026-12-02
    /// (Wed) 22:39; the element was identified from the reference
    /// software's stream and the user's own recording). The shape is
    /// strict: a known character's name as the header line, one or
    /// more sentence lines under it, an optional signature line
    /// repeating the name, all inside a compact block in the screen's
    /// central band. Returns the header and body as separate blocks
    /// (bounds sliced from the card) so the caller can plate them like
    /// a menu cover — the reference software covers the card with its
    /// translation the same way.
    static func messageCardBlocks(_ blocks: [ScreenOCR.Block]) -> [ScreenOCR.Block] {
        let names = ReadingPrompt.maleCharacters.map { $0.0 } + ReadingPrompt.femaleCharacters.map { $0.0 }
        func headerName(_ line: String) -> String? {
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard !tokens.isEmpty, tokens.count <= 4 else { return nil }
            for start in tokens.indices {
                if names.contains(tokens[start]) { return tokens[start] }
                let suffix = tokens[start...].joined(separator: " ")
                if names.contains(suffix) { return suffix }
            }
            return nil
        }
        func bodyText(_ lines: [String], name: String) -> String? {
            var body = lines
            if let last = body.last {
                let dashed = last.hasPrefix("–") || last.hasPrefix("-") || last.hasPrefix("—")
                if dashed, last.lowercased().contains(String(name.lowercased().prefix(3))) {
                    body.removeLast()
                }
            }
            guard !body.isEmpty, body.count <= 3 else { return nil }
            let text = body.joined(separator: "\n")
            let words = text.split(whereSeparator: { $0 == " " || $0 == "\n" }).count
            guard words >= 4, text.contains(where: { $0.isLowercase }) else { return nil }
            return text
        }
        func inBand(_ bounds: CGRect) -> Bool {
            bounds.midX >= 0.15 && bounds.midX <= 0.85
                && bounds.minY >= 0.22 && bounds.maxY <= 0.78
                && bounds.width >= 0.10 && bounds.width <= 0.55
                && bounds.height <= 0.30
        }
        func lines(_ text: String) -> [String] {
            text.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        // Single-block form: header and body OCR'd as one block.
        for block in blocks {
            let blockLines = lines(block.text)
            guard (2...5).contains(blockLines.count), inBand(block.bounds),
                  let name = headerName(blockLines[0]),
                  let body = bodyText(Array(blockLines.dropFirst()), name: name) else { continue }
            let lineHeight = block.bounds.height / CGFloat(blockLines.count)
            let headerBounds = CGRect(x: block.bounds.minX, y: block.bounds.maxY - lineHeight,
                                      width: block.bounds.width, height: lineHeight)
            let bodyBounds = CGRect(x: block.bounds.minX, y: block.bounds.minY,
                                    width: block.bounds.width,
                                    height: block.bounds.height - lineHeight)
            return [ScreenOCR.Block(text: name, bounds: headerBounds),
                    ScreenOCR.Block(text: body, bounds: bodyBounds)]
        }
        // Two-block form: a name-only block with the body directly under it.
        for (index, header) in blocks.enumerated() {
            let headerLines = lines(header.text)
            guard headerLines.count == 1, let name = headerName(headerLines[0]) else { continue }
            for (otherIndex, bodyBlock) in blocks.enumerated() where otherIndex != index {
                let bodyLines = lines(bodyBlock.text)
                guard (1...3).contains(bodyLines.count),
                      let body = bodyText(bodyLines, name: name) else { continue }
                let gap = header.bounds.minY - bodyBlock.bounds.maxY
                let overlap = min(header.bounds.maxX, bodyBlock.bounds.maxX)
                    - max(header.bounds.minX, bodyBlock.bounds.minX)
                let narrower = min(header.bounds.width, bodyBlock.bounds.width)
                guard gap >= -0.01, gap <= 0.05, narrower > 0,
                      overlap >= narrower * 0.5 else { continue }
                guard inBand(header.bounds.union(bodyBlock.bounds)) else { continue }
                return [ScreenOCR.Block(text: name, bounds: header.bounds),
                        ScreenOCR.Block(text: body, bounds: bodyBlock.bounds)]
            }
        }
        return []
    }

    private func gatedTranslate(_ text: String, maxTokens: Int,
                                priority: TranslationScheduler.Priority, whole: Bool = false,
                                retry: Bool = false) async -> String? {
        // Addendum 54: a whole book/poster chunk takes the Gemma
        // concurrency gate, not the single Plamo slot — see
        // ConcurrencyGate and gemmaBookGate's declaration. The rare
        // in-call fallback to Plamo (inside PlamoTranslator.
        // requestTranslation, when Gemma's answer fails validation)
        // still reaches the real single-slot llama-server without
        // going through TranslationScheduler's accounting; today that
        // fallback already runs while holding the OLD single global
        // gate for the whole, much longer Gemma attempt too, so this
        // is a narrower window of unaccounted Plamo traffic than
        // before, not a new one.
        if whole {
            // Speed pass (2026-12-27): reading_engine_timing's "ms" starts
            // before this acquire, so under memory-pressure throttling
            // (MemoryPressure/GemmaTierDebouncer above) its long tail was
            // unexplained — a 9430ms sample that session could have been
            // model latency or queue wait with no way to tell apart. Logged
            // separately so the next concurrency change can be judged
            // against real wait-vs-inference numbers instead of a guess.
            let waitStart = Date()
            await gemmaBookGate.acquire()
            let waitMs = Int(Date().timeIntervalSince(waitStart) * 1000)
            defer { Task { await gemmaBookGate.release() } }
            logger.record("gemma_gate_wait", fields: ["ms": waitMs, "chars": text.count])
            return try? await translator.translate(text, maxTokens: maxTokens, whole: true, retry: retry)
        }
        guard await acquireTranslationSlot(priority: priority, timeout: 30) else {
            return nil
        }
        defer { releaseTranslationSlot() }
        return try? await translator.translate(text, maxTokens: maxTokens, retry: retry)
    }

    /// Speed pass (2027-01-02): a single (non-`whole`) reading-block
    /// translation used to always take `translationScheduler` -- the real
    /// single-slot Plamo llama-server's own serialization gate -- even when
    /// `ReadingPrompt`'s resolved engine for this call is Gemma (any block
    /// >=80 chars or book/poster text, `translateReadingBlock`'s `prompt`
    /// computation a few hundred lines up). Live measurement
    /// (session-3762CCB0, 2027-01-02): a 115-char Gemma call took 6823ms
    /// and a 360-char one took 12063ms end to end, both of them holding
    /// this slot the whole time. Since the scheduler has no preemption,
    /// any subtitle/instruction request arriving during that window --
    /// both higher priority -- had to wait out the entire Gemma generation
    /// with no way to cut in, defeating the priority ordering entirely
    /// whenever a slow Gemma call already held the slot. `gemmaBookGate`
    /// (addendum 54) already exists for exactly this -- its own N-slot
    /// concurrency, sized/throttled independently by memory pressure --
    /// but was wired only to `whole: true` (merged book/poster chunks),
    /// never to this single-block path, even though the underlying model
    /// call is the same Gemma server either way. Routes by the task-local
    /// `PlamoTranslator.readingPrompt.engine` that's already the
    /// authoritative answer to "which engine will this call actually use"
    /// (set by the caller before reaching here; `PlamoTranslator.
    /// requestTranslation` reads the exact same task-local to decide).
    /// The rare in-call Gemma-validation-failure fallback to Plamo inside
    /// `requestTranslation` still reaches the real single-slot server
    /// without going through `translationScheduler` either way -- the same
    /// accepted, already-shipped tradeoff `gatedTranslate`'s `whole: true`
    /// branch above documents, just no longer scoped to whole chunks only.
    /// Extracted so the routing decision can be asserted on its own
    /// (same idiom as shouldRescueWholeChunkToPlamo/
    /// shouldUseCachedReadingBlock above) without a real gate/network
    /// round trip: true means this call takes gemmaBookGate, false means
    /// it takes translationScheduler's single real Plamo slot.
    static func translationSlotUsesGemmaGate(engine: ReadingPrompt.Engine?) -> Bool {
        engine == .gemma
    }

    private func acquireTranslationSlot(priority: TranslationScheduler.Priority, timeout: TimeInterval?) async -> Bool {
        if Self.translationSlotUsesGemmaGate(engine: PlamoTranslator.readingPrompt?.engine) {
            await gemmaBookGate.acquire()
            return true
        }
        return await translationScheduler.acquire(priority: priority, timeout: timeout)
    }

    private func releaseTranslationSlot() {
        if Self.translationSlotUsesGemmaGate(engine: PlamoTranslator.readingPrompt?.engine) {
            Task { await gemmaBookGate.release() }
        } else {
            translationScheduler.release()
        }
    }

    /// Addendum 55: a bare UI label (ZOOM, ROTATE, FLIP, PUT BACK, ...)
    /// sent to Plamo under its dialogue-tuned prompt and few-shot
    /// examples is echoed back in English unchanged — confirmed live
    /// (benchmark 2026-12-26 (Sat): Plamo 0/6 on ROTATE / FLIP / ZOOM
    /// IN / ZOOM OUT / PUT BACK / TURN PAGE, Gemma 6/6 correct in
    /// 0.5-1.7 s each) — which is why every one of these needed a
    /// manual entry in reading-terms.json before it could ever show in
    /// Japanese: the 0.8B model has no few-shot shape for "one bare
    /// imperative label, no dialogue, no speaker" and just gives up.
    /// Goes straight to Gemma with a prompt shaped for exactly that
    /// input instead of growing the fixed dictionary further; nil
    /// (Gemma not installed, or its own answer unusable) lets the
    /// caller fall back to the dictionary/Plamo path as before. The
    /// per-word cost here is paid once per distinct label this
    /// session — the caller's block-level result (the whole label row)
    /// is cached by translateReadingBlock same as any other block.
    private func translateUILabel(_ word: String) async -> String? {
        guard GemmaEngine.isInstalled else { return nil }
        // Speed pass (2026-12-27): this used to acquire gemmaBookGate
        // before ever checking the cache, so a repeat label (a word that
        // isn't in reading-terms.json but recurs across screens, since
        // the outer block cache in translateReadingBlock keys on the
        // whole row, not the word) held a gate slot just to hand back a
        // value already known. Checked here, against the same
        // readingCache a block-level translation already populates.
        if let cached = Self.readingCache.value(for: word), !cached.isEmpty {
            return cached
        }
        await gemmaBookGate.acquire()
        defer { Task { await gemmaBookGate.release() } }
        let system = "ゲーム画面の短いUI表示（ボタン名・メニュー項目・操作指示・人名や店名の表示など）"
            + "です。人名・店名はカタカナ表記にすること。それ以外は自然な日本語に訳すこと。"
            + "説明・注釈・原文は書かず、結果だけを出力してください。"
        guard let value = try? await translator.gemma.translate(word, system: system, maxTokens: 24),
              PlamoTranslator.containsJapanese(value), !PlamoTranslator.containsForeignScript(value)
        else { return nil }
        Self.readingCache.store(value, for: word)
        return value
    }

    /// Gemma's label-shaped prompt first (addendum 55), falling back to
    /// the ordinary Plamo path when Gemma is unavailable or unusable.
    private func resolveLabelTranslation(_ word: String, priority: TranslationScheduler.Priority) async -> String? {
        if let value = await translateUILabel(word) { return value }
        return await gatedTranslate(word, maxTokens: Self.readingTokenLimit(for: word), priority: priority)
    }

    /// §9.2: whether a book/poster `whole` chunk that came back empty
    /// should get the one Plamo-forced rescue attempt below. Extracted so
    /// the boundary (the mirror image of the plamo->gemma rescue's own
    /// `prompt.engine == .plamo, ReadingPrompt.current().engine != .plamo`
    /// pair) can be asserted directly rather than only indirectly through
    /// a network-dependent integration path.
    static func shouldRescueWholeChunkToPlamo(whole: Bool, resultEmpty: Bool,
                                              engine: ReadingPrompt.Engine,
                                              currentEngine: ReadingPrompt.Engine) -> Bool {
        whole && resultEmpty && engine == .gemma && currentEngine != .gemma
    }

    /// Whether translateReadingBlock's outer ReadingTranslationCache check
    /// (note 0119: same source, same translation) should hand back the
    /// cached value as-is instead of falling through to retranslate.
    /// `retryFailed` (main.swift's caller-facing retry flag, now threaded
    /// down to PlamoTranslator.translate's own `retry` parameter) only
    /// matters when the remembered result is itself empty -- a retry of a
    /// block that already translated fine is still served from cache, not
    /// resent. Extracted so this gate can be asserted without reaching the
    /// translator at all (same reasoning as shouldRescueWholeChunkToPlamo).
    static func shouldUseCachedReadingBlock(retryFailed: Bool, cachedIsEmpty: Bool) -> Bool {
        !(retryFailed && cachedIsEmpty)
    }

    /// Speed pass (2027-01-02): whether reconcilePhone should actually pay
    /// for a relayout+redraw given this scan's own drift-check result and
    /// the streak of drifted scans seen so far (phoneDriftStreak), and what
    /// the streak should become next. `drifted: false` always resets the
    /// streak and never redraws (the display already matches). `drifted:
    /// true` only redraws once it has been seen twice in a row -- a single
    /// noisy OCR bounding box flip is held, not redrawn -- matching the
    /// same 2-confirm bar ScreenKindTracker already uses. Extracted so the
    /// bar itself can be asserted without a real OCR/translate round trip
    /// (same reasoning as shouldRescueWholeChunkToPlamo above).
    static func shouldRedrawForPhoneDrift(drifted: Bool, streak: Int) -> (redraw: Bool, newStreak: Int) {
        guard drifted else { return (false, 0) }
        let next = streak + 1
        guard next >= 2 else { return (false, next) }
        return (true, 0)
    }

    /// Translates one reading-mode block at the given scheduler
    /// priority (fourth review 4R.1). Lines that exactly match a
    /// fixed UI term never reach the translator; the remaining lines go
    /// as one unit so the model keeps the block's context.
    private func translateReadingBlock(_ text: String,
                                       priority: TranslationScheduler.Priority,
                                       book: Bool = false, retryFailed: Bool = false,
                                       whole: Bool = false) async -> String {
        // Same source, same translation (note 0119): a magazine page
        // re-read every few seconds was retranslated each time — 269
        // translations of 128 distinct blocks in two minutes — and the
        // wording changed between passes (three versions of one block).
        // A retry (addendum 3) skips a remembered failure, not a translation.
        if let cached = Self.readingCache.value(for: text),
           Self.shouldUseCachedReadingBlock(retryFailed: retryFailed, cachedIsEmpty: cached.isEmpty) {
            return Self.stripSpeakerEcho(Self.cleanReadingTranslation(cached), source: text)
        }
        // Note 0746: the work's atmosphere, characters, first-person rule,
        // tone and engine ride along with every reading translation.
        // Book / magazine pages may go to Gemma (engine setting).
        // Addendum 43: so does any long prose block — a phone email
        // (88 chars, live 2026-12-26 (Sat)) is book material wherever
        // it sits, and Plamo flattened it and invented a speaker.
        let prompt = ReadingPrompt.current().resolved(book: book || text.count >= 80)
        let started = Date()
        // Addendum 49: a merged book chunk is one request; the
        // line-unit splitter would cut it back into sentences.
        var result = whole
            ? await PlamoTranslator.$readingPrompt.withValue(prompt) {
                await gatedTranslate(text,
                                     maxTokens: Self.readingTokenLimit(for: text),
                                     priority: priority, whole: true, retry: retryFailed) ?? ""
            }
            : await PlamoTranslator.$readingPrompt.withValue(prompt) {
                await translateReadingBlockUncached(text, priority: priority, retry: retryFailed)
            }
        // Note 1035 C11: where Plamo gave nothing ("LT DUKE 556 ASSAULT
        // RIFLE", "CIGARETTES (FULL)" in the benchmark) and Gemma is already
        // loaded for books, the block is tried once more on Gemma. Gemma is
        // not made the engine for menus and the phone: re-measured, it only
        // just met the 1 s / 1.5 s marks and was not clearly better there.
        if result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !Task.isCancelled,
           prompt.engine == .plamo, ReadingPrompt.current().engine != .plamo,
           case .ready = translator.gemma.status {
            var gemmaPrompt = prompt
            gemmaPrompt.engine = .gemma
            result = await PlamoTranslator.$readingPrompt.withValue(gemmaPrompt) {
                await translateReadingBlockUncached(text, priority: priority, retry: retryFailed)
            }
            logger.record("reading_gemma_rescue", fields: ["ok": !result.isEmpty, "chars": text.count])
        }
        // §9.2 (display, 2026-12-28): a book/poster chunk's `whole: true`
        // guard (PlamoTranslator.translate) has no per-line repair at all --
        // unlike the rescue above, which lands on the ordinary per-line path
        // (real sentence-split/rejoin repair) when Plamo-primary gives
        // nothing. A whole-chunk rejection already tried Gemma AND its own
        // in-call Plamo fallback inside that one request (gatedTranslate's
        // addendum-54 comment, requestTranslation's unconditional fall-
        // through below the `prompt.engine == .gemma` branch) and skips
        // straight to throwing -- so this is the only gap left: the merged
        // chunk is retried once, split into lines through the same
        // translateReadingBlockUncached path the rescue above uses, forcing
        // Plamo explicitly (not a bare retry of the same deterministic
        // whole-mode call, which addendum 83's retryFailed note already
        // established is a no-op at temperature 0). One attempt per block
        // (this `if`, no loop); the single gate it touches is
        // translationScheduler's existing 30 s acquire timeout inside
        // translateReadingBlockUncached, not gemmaBookGate -- so this can't
        // hold a book-chunk's Gemma slot hostage, only add up to its own
        // per-line Plamo requests (15 s HTTP timeout each, same budget
        // every other Plamo call already uses) on top of the display delay
        // that already happened waiting for the whole-chunk attempt to fail.
        if !Task.isCancelled, Self.shouldRescueWholeChunkToPlamo(
            whole: whole, resultEmpty: result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            engine: prompt.engine, currentEngine: ReadingPrompt.current().engine) {
            var plamoPrompt = prompt
            plamoPrompt.engine = .plamo
            result = await PlamoTranslator.$readingPrompt.withValue(plamoPrompt) {
                await translateReadingBlockUncached(text, priority: priority, retry: retryFailed)
            }
            logger.record("reading_whole_plamo_rescue", fields: ["ok": !result.isEmpty, "chars": text.count])
        }
        // Addendum 10: a translation that ends in a scrap of the
        // source the model echoed instead of translating (the Mandy
        // message ended "...dakara.\nme" in Japanese + "me", live
        // 2026-12-02 (Wed)) loses the scrap here, once, so the
        // cached value is clean too.
        result = Self.normalizeKnownNames(Self.stripSpeakerEcho(Self.cleanReadingTranslation(result), source: text))
        logger.record("reading_engine_timing", fields: [
            "engine": prompt.engine.rawValue, "ms": Int(Date().timeIntervalSince(started) * 1000),
            "chars": text.count, "book": book])
        // A cancelled read is not a failure; anything else is cached,
        // failures included (see ReadingTranslationCache).
        if !Task.isCancelled {
            Self.readingCache.store(result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                        ? "" : result, for: text)
        }
        return result
    }

    static let readingCache = ReadingTranslationCache()

    /// Addendum 37: the subtitle engine echoes its few-shot dialogue
    /// into short reading labels ("Vertical Look Sensitivity" came
    /// back 「ルシア：おはよう。」, live 2026-12-26 (Sat)). A source
    /// without a speaker colon loses any 「名前：」 prefix; a source
    /// with one keeps its translation untouched.
    static func stripSpeakerEcho(_ translation: String, source: String) -> String {
        guard !source.contains(":"), !source.contains("：") else { return translation }
        // Addendum 44: the echo also lands mid-line ("LOOK DOWN ON"
        // -> 「見てくれ ルシア：おはよう。 ON」, live 2026-12-26
        // (Sat)). Remove a known name + ： + short greeting anywhere.
        var cleaned = translation
        let trimmedWhole = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        for name in ["ジェイソン", "ルシア", "ブライアン", "ドニー", "カル", "ジョーイ"] {
            let pattern = "\(name)：[^。\n]{0,12}。"
            // When the match is the *entire* translation (not embedded
            // mid-line), the name+colon is a hallucinated speaker label on
            // otherwise speaker-less reading-mode text, but the greeting
            // after it is the only content there is — deleting the whole
            // match left nothing ("" instead of the greeting, live
            // session-BCE2638E: "GRASS" -> "ルシア：おはよう。"). Leaving it
            // alone here lets the per-line "：" splitter below strip just
            // the name prefix and keep the rest, same as any other
            // speaker-prefixed line.
            if trimmedWhole.range(of: "^\(pattern)$", options: .regularExpression) != nil { continue }
            cleaned = cleaned.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return cleaned.components(separatedBy: "\n").map { line in
            guard let colon = line.firstIndex(of: "：") else { return line }
            let head = line[..<colon]
            guard head.count <= 12, !head.contains(where: { "。、！？!? ".contains($0) }) else { return line }
            return String(line[line.index(after: colon)...])
        }.joined(separator: "\n")
    }

    /// Which blocks get an on-screen chip (note 0119). A page with 15 or
    /// more blocks (a book or magazine spread) gets none: chips there
    /// could not avoid the text and covered it and each other, and the
    /// side panel lists the page anyway. Heading scraps ("TH HIS",
    /// "NG") get no chip either.
    /// Note 0733 (misuzu layout): a comment feed gets a chip on each
    /// comment and no panel; a message screen gets the right-hand list
    /// only; anything else gets the list and the chips, as before.
    enum ReadingLayoutKind: String { case snsChips = "sns_chips", messagesPanel = "messages_panel",
                                          panelAndChips = "panel_and_chips" }
    static func readingLayoutKind(_ sources: [String]) -> ReadingLayoutKind {
        if ReadingLayout.isSNSScreen(sources) { return .snsChips }
        if ReadingLayout.isMessageScreen(sources) { return .messagesPanel }
        return .panelAndChips
    }

    // MARK: Plate tracking (addendum 3, 00:22)

    private var plateTrackRef: [UInt8]?
    private var plateTrackRegion = CGRect.zero
    private var plateTrackMisses = 0
    private var plateTrackTimer: Timer?
    private var plateTrackBusy = false
    private let plateTrackQueue = DispatchQueue(label: "plate-track", qos: .userInitiated)

    /// Plates follow what they cover and go as soon as it is gone.
    private func startPlateTracking(ocrFrame: CGImage?, plates: [PhonePlates.Plate]) {
        plateTrackTimer?.invalidate()
        plateTrackTimer = nil
        guard let ocrFrame, let first = plates.first, let reference = PlateTracker.gray(ocrFrame) else { return }
        plateTrackRef = reference
        plateTrackRegion = plates.dropFirst().reduce(first.rect) { $0.union($1.rect) }.insetBy(dx: -0.004, dy: -0.004)
        plateTrackMisses = 0
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in self?.trackPlatesTick() }
        RunLoop.main.add(timer, forMode: .common)
        plateTrackTimer = timer
    }

    private func stopPlateTracking() {
        plateTrackTimer?.invalidate()
        plateTrackTimer = nil
        plateTrackRef = nil
    }

    private func trackPlatesTick() {
        guard let overlay = readingOverlay, overlay.isVisible, !ReadingOverlayWindow.platesForRecording().isEmpty,
              let reference = plateTrackRef else { stopPlateTracking(); return }
        guard !plateTrackBusy, let frame = source?.latestFrame else { return }
        plateTrackBusy = true
        let region = plateTrackRegion
        plateTrackQueue.async { [weak self] in
            let match = PlateTracker.gray(frame).map { PlateTracker.match(reference: reference, current: $0, region: region) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.plateTrackBusy = false
                guard let match, self.plateTrackRef != nil else { return }
                if match.mad > PlateTracker.goneThreshold {
                    self.plateTrackMisses += 1
                    if self.plateTrackMisses >= 2 { self.clearPlates(reason: "content_gone", mad: match.mad) }
                } else {
                    self.plateTrackMisses = 0
                    self.readingOverlay?.setPlateOffset(CGPoint(x: match.dx, y: match.dy))
                }
            }
        }
    }

    /// Keys of the blocks the current display already covers (a plate, or
    /// the panel), so a later scan adds only what is new (addendum 3).
    private var platedKeys: Set<String> = []
    private var retryCounts: [String: Int] = [:]
    private var lastPhoneContact: String?
    /// Bounds the phone's messages were last shown at, by memory key
    /// (addendum 10): a hand-held phone drifts, and a drift past the
    /// tolerance re-lays the same translations at the new bounds.
    var phoneShownBounds: [String: CGRect] = [:]
    /// Same idea as phoneShownBounds, but for menu/settings/map cover
    /// plates (addendum 64 flagged this gap and left it for its own
    /// addendum): a menu cover plate sits on the block's own rectangle,
    /// so an animated panel or a reflowing list that shifts a block a
    /// little left the plate on stale ground until the whole screen's
    /// fingerprint finally missed and forced a full rebuild. Keyed the
    /// same way platedKeys is (ReadingTranslationCache.key), so
    /// matchMemoryKey's fuzzy lookup against platedKeys resolves straight
    /// to the bounds too.
    private var menuShownBounds: [String: CGRect] = [:]

    private func addPlates(for blocks: [ScreenOCR.Block], phoneRect: CGRect?, frame: CGImage) {
        autoReadBusySince = Date()
        let generation = inputGeneration
        let autoGeneration = autoReadGeneration
        for block in blocks {
            let key = ReadingTranslationCache.key(block.text)
            retryCounts[key, default: 0] += 1
        }
        autoReadTask = Task { [weak self] in
            guard let self else { return }
            var results: [(source: String, translation: String, bounds: CGRect)] = []
            for block in blocks {
                if Task.isCancelled { return }
                let translation = await self.translateReadingBlock(block.text, priority: .autoReading, retryFailed: true)
                results.append((source: block.text, translation: translation, bounds: block.bounds))
            }
            DispatchQueue.main.async {
                guard self.inputGeneration == generation, self.autoReadGeneration == autoGeneration else { return }
                self.autoReadBusy = false
                self.autoReadBusySince = nil
                let existing = ReadingOverlayWindow.platesForRecording()   // already moved with the content
                let useful = ReadingPanel.panelBlocks(results)
                let inputs = useful.map { block -> CoverPlates.Input in
                    let text = phoneRect.map { PhonePlates.plateText(source: block.source, translation: block.translation,
                                                                     bounds: block.bounds, phone: $0, contact: self.lastPhoneContact) }
                        ?? block.translation.trimmingCharacters(in: .whitespacesAndNewlines)
                    return CoverPlates.Input(source: block.source, text: text, bounds: block.bounds)
                }
                let laid = CoverPlates.layout(inputs, occupied: existing.map(\.rect) + self.instructionBounds)
                for plate in laid.plates { self.platedKeys.insert(ReadingTranslationCache.key(plate.source)) }
                for skipped in laid.skipped { self.platedKeys.insert(ReadingTranslationCache.key(skipped.source)) }
                // menuShownBounds tracks the same plates platedKeys does,
                // but only when this is the menu path (phoneRect nil) —
                // the phone has its own drift tracker (phoneShownBounds),
                // keyed off phoneMemory rather than platedKeys.
                if phoneRect == nil {
                    for plate in laid.plates {
                        guard let bounds = inputs.first(where: { $0.source == plate.source })?.bounds else { continue }
                        self.menuShownBounds[ReadingTranslationCache.key(plate.source)] = bounds
                    }
                }
                guard !laid.plates.isEmpty else { return }
                let all = existing + laid.plates
                self.readingOverlay?.showPlates(all, videoSize: CGSize(width: frame.width, height: frame.height))
                // Addendum 10: added plates are not pixel-tracked
                // either (see presentReading's phone branch).
                self.stopPlateTracking()
                self.logger.record("reading_plates_added", fields: ["added": laid.plates.count,
                                                                    "tried": blocks.count, "total": all.count])
            }
        }
    }

    /// Brings a menu/settings/map cover-plate display up to date with
    /// where its blocks sit now — the menu-side equivalent of
    /// reconcilePhone's drift correction, left out of addendum 64 as its
    /// own addendum. A block already plated (platedKeys, fuzzy match)
    /// has its translation reused straight from the cache — it was
    /// already translated once to be plated — so only a genuinely new
    /// block pays for an actual translation. The whole screen is then
    /// relaid at the blocks' CURRENT bounds in one go, same as
    /// reconcilePhone's showPhone call, so a block that drifted is not
    /// left sitting under a stale plate until the fingerprint finally
    /// misses.
    private func reconcileMenu(_ blocks: [ScreenOCR.Block], frame: CGImage) {
        let generation = inputGeneration
        let autoGeneration = autoReadGeneration
        autoReadBusySince = Date()
        autoReadTask = Task { [weak self] in
            guard let self else { return }
            var fresh: [String: String] = [:]
            for block in blocks {
                if Task.isCancelled { return }
                guard Self.readingCache.value(for: block.text) == nil else { continue }
                var value = await self.translateReadingBlock(block.text, priority: .autoReading)
                if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    value = await self.translateReadingBlock(block.text, priority: .autoReading, retryFailed: true)
                }
                fresh[ReadingTranslationCache.key(block.text)] = value
            }
            DispatchQueue.main.async {
                guard self.inputGeneration == generation, self.autoReadGeneration == autoGeneration else { return }
                self.autoReadBusy = false
                self.autoReadBusySince = nil
                let results: [(source: String, translation: String, bounds: CGRect)] = blocks.compactMap { block in
                    let translation = Self.readingCache.value(for: block.text)
                        ?? fresh[ReadingTranslationCache.key(block.text)]
                    guard let translation, !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else { return nil }
                    return (source: block.text, translation: translation, bounds: block.bounds)
                }
                guard !results.isEmpty else { return }
                self.presentReading(results, videoSize: CGSize(width: frame.width, height: frame.height))
                self.readingShownFingerprint = blocks
                    .flatMap { Self.fingerprintUnits(text: $0.text, bounds: $0.bounds) }
                    .joined(separator: "\n")
                self.autoReadShownTexts = Self.readingTextSet(blocks)
                self.lastReadingValidationAt = Date()
                self.logger.record("reading_plates_redrifted", fields: ["blocks": results.count])
            }
        }
    }

    /// Brings the phone display up to date with what is on the phone now
    /// (addendum 6): remembered translations are reused unchanged, only new
    /// messages are translated, and then all plates are laid out on the
    /// current positions and replace the display in one go (no clearing,
    /// no plate trickling in later). Every message ends as a plate or in
    /// the panel; one that cannot is logged with the reason.
    private func reconcilePhone(_ messages: [ScreenOCR.Block], phone: CGRect, frame: CGImage) {
        // The phone is revalidated by this very call: stamp it, so the
        // health tick's 15-second TTL measures silence of the checks,
        // not the age of some earlier display (addendum 10: a fresh
        // phone display was TTL-cleared in its first second on
        // 2026-12-02 (Wed) because nothing on the phone path stamped
        // this clock).
        lastReadingValidationAt = Date()
        let keys = messages.map { phoneMemoryKey(for: $0.text) ?? ReadingTranslationCache.key($0.text) }
        if Set(keys) == Set(phoneShownKeys), readingOverlayShown {
            // Same messages: the display stands — unless the phone
            // drifted in the hand and the plates no longer sit on
            // their bubbles, in which case the same translations are
            // laid out again at the new bounds (addendum 10; this is
            // what the pixel tracker used to attempt, without its
            // false "content gone" verdicts).
            let drifted = messages.contains { block in
                guard let shown = phoneShownBounds[phoneMemoryKey(for: block.text)
                        ?? ReadingTranslationCache.key(block.text)] else { return false }
                return abs(shown.midX - block.bounds.midX) > 0.012
                    || abs(shown.midY - block.bounds.midY) > 0.012
                    || abs(shown.width - block.bounds.width) > 0.02
            }
            logger.record("display_core_slice7_compare", fields: [
                "slot": "phone_bounds", "existing": !drifted,
                "coordinator": displayCoordinator.isStillValid(by: .boundsDrift, echoing: !drifted),
            ])
            if !drifted {
                phoneDriftStreak = 0
                autoReadBusy = false; autoReadBusySince = nil
                return
            }
        }
        // A piece lying over a message already known (the OCR cut the bubble
        // elsewhere this time) belongs to it: not translated on its own.
        let known = messages.filter { phoneMemoryKey(for: $0.text) != nil }
        let missing = messages.filter { block in
            phoneMemoryKey(for: block.text) == nil && !known.contains { Self.overlapsVertically($0.bounds, block.bounds) }
        }
        // Addendum 50: nothing new to translate and the known
        // blocks overlap what is shown — the display stands.
        // OCR variance changed the block set every scan and the
        // plates flickered (live 2026-12-26 (Sat)).
        if missing.isEmpty, readingOverlayShown, !known.isEmpty {
            let drifted = known.contains { block in
                guard let shown = phoneShownBounds[phoneMemoryKey(for: block.text)
                        ?? ReadingTranslationCache.key(block.text)] else { return false }
                return abs(shown.midX - block.bounds.midX) > 0.03
                    || abs(shown.midY - block.bounds.midY) > 0.03
            }
            logger.record("display_core_slice7_compare", fields: [
                "slot": "phone_bounds_known_overlap", "existing": !drifted,
                "coordinator": displayCoordinator.isStillValid(by: .boundsDrift, echoing: !drifted),
            ])
            if !drifted {
                phoneDriftStreak = 0
                autoReadBusy = false; autoReadBusySince = nil
                return
            }
            // Speed pass (2027-01-02): both drift checks above can
            // disagree with "unchanged" on a single noisy OCR bounding
            // box even though the phone never actually moved -- live
            // evidence (session-3762CCB0, 2027-01-02): identical
            // phone_plates content (same blocks/plates/overflow counts)
            // relaid out and redrawn roughly every 2s for 30+s straight,
            // these two checks alternating existing=true/false on
            // successive scans the whole time. Require the drift to
            // repeat on the next scan too (same 2-confirm bar
            // ScreenKindTracker and the message-card candidate counter
            // already use elsewhere in this file, not a new threshold)
            // before actually paying for a relayout+redraw of content
            // whose translation hasn't changed; a single noisy frame now
            // just holds the current display instead of forcing it to
            // flash through a redraw. See shouldRedrawForPhoneDrift.
            let decision = Self.shouldRedrawForPhoneDrift(drifted: true, streak: phoneDriftStreak)
            phoneDriftStreak = decision.newStreak
            if !decision.redraw {
                autoReadBusy = false; autoReadBusySince = nil
                return
            }
        } else {
            phoneDriftStreak = 0
        }
        let generation = inputGeneration
        let autoGeneration = autoReadGeneration
        autoReadBusySince = Date()
        autoReadTask = Task { [weak self] in
            guard let self else { return }
            // Speed pass (2027-01-02): these used to be awaited one block
            // at a time even though Gemma's own server batches real
            // concurrent requests at no extra wall-clock cost up to
            // gemmaBookGate's ceiling (addendum 54/40's own measured
            // ~13 tok/s single vs ~53-57 tok/s aggregate at four
            // concurrent) -- a benefit book pages already got from their
            // own 4-in-flight dispatch loop (startNext() above), never
            // extended to the phone/menu per-block path. Unlike a book
            // page's progressive reveal, these results have no display-
            // order requirement (showPhone takes the whole set at once),
            // so a plain unordered TaskGroup is enough. Plamo-routed
            // blocks still serialize on translationScheduler's single
            // real slot exactly as before; only Gemma-routed blocks (now
            // on gemmaBookGate, see acquireTranslationSlot) actually run
            // in parallel.
            var fresh: [String: String] = [:]
            await withTaskGroup(of: (String, String).self) { group in
                for block in missing {
                    group.addTask {
                        guard !Task.isCancelled else { return (ReadingTranslationCache.key(block.text), "") }
                        var value = await self.translateReadingBlock(block.text, priority: .autoReading)
                        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            value = await self.translateReadingBlock(block.text, priority: .autoReading, retryFailed: true)
                        }
                        return (ReadingTranslationCache.key(block.text), value)
                    }
                }
                for await (key, value) in group {
                    fresh[key] = value
                }
            }
            DispatchQueue.main.async {
                guard self.inputGeneration == generation, self.autoReadGeneration == autoGeneration else { return }
                self.autoReadBusy = false
                self.autoReadBusySince = nil
                for (key, value) in fresh where !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.phoneMemory[key] = value
                }
                if self.phoneMemory.count > 400 { self.phoneMemory = [:] }
                self.showPhone(messages, phone: phone, frame: frame)
            }
        }
    }

    /// The remembered message this text is (addendum 6): the same text, or
    /// one the OCR read a little differently or only in part ("cy is andy
    /// just ask for…", "y jast ask for") — word overlap 0.6, or most of its
    /// words inside the remembered one.
    private func phoneMemoryKey(for text: String) -> String? {
        Self.matchMemoryKey(text, in: phoneMemory.keys)
    }

    /// Two blocks share at least half of the smaller one's height.
    static func overlapsVertically(_ a: CGRect, _ b: CGRect) -> Bool {
        let shared = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        let horizontal = min(a.maxX, b.maxX) - max(a.minX, b.minX)
        return horizontal > 0 && shared >= 0.5 * min(a.height, b.height)
    }

    /// True when `text` reads as a fragment of the already-known message
    /// `knownKey` rather than a distinct message of its own: not more words
    /// than `knownKey` holds (addendum 26), and most of `text`'s own words
    /// (0.6, the same bar `matchMemoryKey`'s fuzzy score already uses) are
    /// actually found somewhere in `knownKey` — word count alone can't
    /// distinguish "a piece of this message" from "an unrelated short
    /// message that happens to sit nearby."
    static func isPhoneFragment(_ text: String, ofKnown knownKey: String) -> Bool {
        let words = Set(ReadingTranslationCache.key(text).split(separator: " ").map(String.init))
        guard !words.isEmpty else { return false }
        let knownWords = Set(knownKey.split(separator: " ").map { $0.lowercased() })
        guard words.count <= knownWords.count else { return false }
        let contained = Double(words.intersection(knownWords).count) / Double(words.count)
        return contained >= 0.6
    }

    static func matchMemoryKey<S: Sequence>(_ text: String, in keys: S) -> String? where S.Element == String {
        let key = ReadingTranslationCache.key(text)
        var best: (key: String, score: Double)?
        let words = Set(key.split(separator: " ").map(String.init))
        for candidate in keys {
            if candidate == key { return key }
            guard words.count >= 2 else { continue }
            let other = Set(candidate.split(separator: " ").map(String.init))
            let common = Double(words.intersection(other).count)
            let jaccard = common / Double(words.union(other).count)
            let inside = common / Double(words.count)
            let score = max(jaccard, inside >= 0.75 ? inside * 0.9 : 0)
            if score >= 0.6, score > (best?.score ?? 0) { best = (candidate, score) }
        }
        return best?.key
    }

    /// Addendum 19: shows a floating message card's translation as
    /// cover plates over the card itself (the reference software does
    /// the same). The card appears mid-cutscene, so this path is not
    /// suppressed by dialogue; the display's lifetime is owned by the
    /// same fingerprint revalidation and TTL as a menu cover (the
    /// card's blocks ride every instruction scan), and dialogue does
    /// not clear it (autoReadOverlayShown stays false). Two
    /// consecutive sightings are required before anything is shown.
    private func handleMessageCard(blocks: [ScreenOCR.Block], videoSize: CGSize) {
        guard blocks.count == 2 else {
            messageCardCandidateKey = ""
            messageCardCandidateCount = 0
            return
        }
        let key = ReadingTranslationCache.key(blocks[1].text)
        if key == messageCardShownKey {
            // Addendum 76 (display-lane audit): same bug class as addendum
            // 68's instruction-chip fix — this early return compared the
            // body key only and discarded the candidate's current bounds,
            // so a message card whose text stayed stable while its
            // position moved (the card rides a cutscene camera) never
            // redrew, unlike phone plates (addendum 10), menu cover
            // plates (addendum 65), and instruction chips (addendum 68),
            // which all already got this drift correction.
            let refreshed = Self.refreshedInstructionBlocks(
                shown: messageCardShownResults,
                candidates: blocks.map { (text: $0.text, bounds: $0.bounds) })
            if refreshed.drifted {
                presentReading(refreshed.blocks, videoSize: videoSize)
                messageCardShownResults = refreshed.blocks
                logger.record("message_card_redrifted", fields: ["blocks": refreshed.blocks.count])
            }
            return
        }
        guard !menuScreenActive, phoneShownKeys.isEmpty, !messageCardBusy else { return }
        // Do not stomp another reading display (a menu, the phone, a
        // book); a card yields to whatever is already up, and a new
        // card may replace a card already shown.
        guard !readingOverlayShown || !messageCardShownKey.isEmpty else { return }
        if key == messageCardCandidateKey {
            messageCardCandidateCount += 1
        } else {
            messageCardCandidateKey = key
            messageCardCandidateCount = 1
            logger.record("message_card_detected", fields: ["text": blocks[1].text])
        }
        guard messageCardCandidateCount >= 2 else { return }
        messageCardBusy = true
        let header = blocks[0]
        let body = blocks[1]
        let generation = inputGeneration
        Task { [weak self] in
            guard let self else { return }
            let nameJP = (ReadingPrompt.maleCharacters + ReadingPrompt.femaleCharacters)
                .first { $0.0 == header.text }?.1
            var bodyTranslation = await self.translateReadingBlock(body.text, priority: .instruction)
            // acc26: same retry-on-empty idiom as the other reading call
            // sites -- a message card revisited inside the cache's failure
            // TTL otherwise stayed blank with no retry at all.
            if bodyTranslation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                bodyTranslation = await self.translateReadingBlock(body.text, priority: .instruction, retryFailed: true)
            }
            DispatchQueue.main.async {
                self.messageCardBusy = false
                guard self.inputGeneration == generation,
                      !bodyTranslation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { return }
                let results: [(source: String, translation: String, bounds: CGRect)] = [
                    (source: header.text, translation: nameJP ?? header.text, bounds: header.bounds),
                    (source: body.text, translation: bodyTranslation, bounds: body.bounds),
                ]
                self.presentReading(results, videoSize: videoSize)
                self.readingShownFingerprint = blocks
                    .flatMap { Self.fingerprintUnits(text: $0.text, bounds: $0.bounds) }
                    .joined(separator: "\n")
                self.readingOverlayShown = true
                self.autoReadShownTexts = Set(blocks.map { $0.text.lowercased() })
                self.lastReadingValidationAt = Date()
                self.messageCardShownKey = key
                self.messageCardShownResults = results
                self.messageCardCandidateKey = ""
                self.messageCardCandidateCount = 0
                self.logger.record("message_card_displayed",
                                   fields: ["text": body.text, "translation": bodyTranslation])
            }
        }
    }

    private func showPhone(_ messages: [ScreenOCR.Block], phone: CGRect, frame: CGImage) {
        // Pieces of one remembered message become one plate over all of them.
        var grouped: [(key: String, source: String, bounds: CGRect)] = []
        let resolved = messages.map { (block: $0, key: phoneMemoryKey(for: $0.text)) }
        for (block, ownKey) in resolved {
            // Addendum 26: adoption is for a PIECE of a known message
            // (the OCR cut one bubble in two). A block holding MORE
            // words than the remembered message is not a piece: on
            // 2026-12-07 the two reply choices were read as one block,
            // adopted one choice's key, and a single plate covered
            // both choices with that choice's translation alone, so
            // the player could not tell the options apart.
            //
            // Display-lane addendum (2027-01-02): word count alone can't
            // tell "a piece of this message" from "a distinct short
            // message that happens to vertically overlap it" — a brand
            // new, not-yet-memorized bubble with no words in common with
            // the known one could still pass the word-count bound and get
            // folded into the known message's plate, showing only the
            // known message's translation and silently dropping the new
            // bubble's own content (two bubbles rendered as one). Now
            // also requires most of this block's own words to actually
            // appear in the known message's text (isPhoneFragment).
            let key = ownKey ?? resolved.first { candidate in
                guard let candidateKey = candidate.key,
                      Self.overlapsVertically(candidate.block.bounds, block.bounds) else { return false }
                return Self.isPhoneFragment(block.text, ofKnown: candidateKey)
            }?.key
            guard let key else {
                logger.record("phone_message_dropped", fields: ["reason": "no_translation", "source": block.text])
                continue
            }
            if let index = grouped.firstIndex(where: { $0.key == key }) {
                let longer = block.text.count > grouped[index].source.count ? block.text : grouped[index].source
                grouped[index] = (key, longer, grouped[index].bounds.union(block.bounds))
            } else {
                grouped.append((key, block.text, block.bounds))
            }
        }
        let results = grouped.compactMap { item -> (source: String, translation: String, bounds: CGRect)? in
            guard let value = phoneMemory[item.key] else { return nil }
            return (source: item.source, translation: value, bounds: item.bounds)
        }
        presentReading(results, phoneRect: phone, ocrFrame: frame,
                       videoSize: CGSize(width: frame.width, height: frame.height))
        phoneShownKeys = grouped.map(\.key)
        phoneShownBounds = Dictionary(uniqueKeysWithValues: grouped.map { ($0.key, $0.bounds) })
        // Revalidation compares the live screen against what is
        // shown; on the phone path nothing set this fingerprint, so
        // a phone display could only ever die by the TTL (addendum 10).
        readingShownFingerprint = messages
            .flatMap { Self.fingerprintUnits(text: $0.text, bounds: $0.bounds) }
            .joined(separator: "\n")
        readingOverlayShown = true
        autoReadOverlayShown = true
        readingPanelAutoShown = readingPanel?.isVisible ?? false
        autoReadShownTexts = Set(messages.map { $0.text.lowercased() })
        logger.record("reading_overlay_displayed", fields: ["blocks": results.count, "manual": false, "phone": true,
                                                              "window": "phone",
                                                              "generation": inputGeneration])
    }

    private func clearPlates(reason: String, mad: Double) {
        stopPlateTracking()
        phoneShownKeys = []
        phoneShownBounds = [:]
        phoneDriftStreak = 0
        menuShownBounds = [:]
        readingOverlay?.orderOut(nil)
        if readingPanelAutoShown { readingPanel?.orderOut(nil); readingPanelAutoShown = false }
        readingOverlayShown = false
        autoReadOverlayShown = false
        autoReadShownTexts = []
        lastAutoReadFingerprint = ""
        // Same stamps clearReadingDisplay resets, for the same reason
        // (display-lane audit, 2026-12-27): leaving these set after a
        // clear would block a later re-read of the unchanged screen
        // forever, same failure shape as the bug clearReadingDisplay
        // itself was fixed for. This path is unreachable today (nothing
        // calls startPlateTracking), but a future reactivation of pixel
        // tracking must not resurrect this fixed-elsewhere bug.
        readingShownFingerprint = ""
        autoReadShownFingerprint = ""
        messageCardShownKey = ""
        messageCardShownResults = []
        logger.record("reading_plates_cleared", fields: ["reason": reason, "mad": Int(mad)])
        // Display-core Phase 2 slice 5 (docs/display-core-inventory.md §8):
        // same coordinator mirroring as slice 4's clearReadingDisplay, but
        // unlike that function this one also clears menuShownBounds above,
        // so menuCover is included here (not excluded, as it is in
        // clearReadingDisplay). This path is unreachable today (nothing
        // calls startPlateTracking), so the addition has no behavioral
        // effect — it only keeps the coordinator's bookkeeping consistent
        // with this function's own stamp resets in case pixel tracking is
        // ever reactivated.
        displayCoordinator.clear(.readingContent(.gameplayChips), reason: reason)
        displayCoordinator.clear(.readingContent(.phonePlates), reason: reason)
        displayCoordinator.clear(.readingContent(.menuCover), reason: reason)
        displayCoordinator.clear(.readingContent(.messageCard), reason: reason)
        displayCoordinator.clear(.readingContent(.book), reason: reason)
    }

    /// Addendum 25: fragmentary machine output (\u300c\u8abf\u6574 DE\u300d on the
    /// ATM screen, session 78248716) is worse than no plate at all: a
    /// couple of Japanese characters trailed by a stray uppercase
    /// Latin fragment is a failed translation, not a label.
    private static func isGarbageTranslation(_ translation: String) -> Bool {
        let trimmed = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        // Addendum 29: script contamination (replacement characters,
        // Vietnamese tone letters) is garbage at any length, not just
        // in short fragments (session CA23E683: \u300c\u1EA0\u8cfc\u5165\u6e08\u307f\u300d on a plate).
        if PlamoTranslator.containsForeignScript(trimmed) { return true }
        // Addendum 38: an English prose echo (the model returned the
        // source unchanged) is not a translation. Short names without
        // Japanese ("Rockstar Games") stay; four or more Latin words
        // with no Japanese at all do not.
        let hasJapanese = trimmed.unicodeScalars.contains {
            (0x3040...0x30FF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value)
        }
        if !hasJapanese {
            let latinWords = trimmed.split(separator: " ")
                .filter { $0.contains(where: \.isLetter) }.count
            if latinWords >= 4 { return true }
        }
        guard trimmed.count <= 8 else { return false }
        var japanese = 0
        var latinRun = 0
        var hasLatinRun = false
        for scalar in trimmed.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF, 0x4E00...0x9FFF:
                japanese += 1; latinRun = 0
            case 0x41...0x5A:
                latinRun += 1
                if latinRun >= 2 { hasLatinRun = true }
            default:
                latinRun = 0
            }
        }
        return hasLatinRun && japanese <= 4
    }

    private func presentReading(_ results: [(source: String, translation: String, bounds: CGRect)],
                                phoneRect: CGRect? = nil, ocrFrame: CGImage? = nil, gameplay: Bool = false,
                                videoSize: CGSize) {
        // Addendum 25: never plate a fragmentary translation.
        let results = results.filter { item in
            if Self.isGarbageTranslation(item.translation) {
                logger.record("reading_plate_dropped",
                              fields: ["reason": "garbage_translation",
                                       "source": item.source,
                                       "translation": item.translation])
                return false
            }
            return true
        }
        // Addendum 9: put the overlay windows on the preview's current
        // frame BEFORE anything is shown in them (see alignOverlay).
        alignOverlay()
        // The phone (addendum 2026-12-01): plates on the phone's screen, the
        // rest in the side panel, never chips and never both.
        if let phone = phoneRect {
            let useful = ReadingPanel.panelBlocks(results)
            let heading = useful.filter { block in
                !block.source.contains("\n") && ReadingLayout.looksLikeName(block.source)
                    && !Self.isPhoneSeparator(block.source)
            }.max { $0.bounds.maxY < $1.bounds.maxY }
            // Addendum 23: on the message LIST every row is a name
            // plus a preview; there is no single contact. The pick
            // above chose one row's name at random (the selected
            // row, Donnie) and plateText stamped it onto another
            // row's plate — Andy's line went out as ドニー：…
            // (session C6C784D5, 2026-12-03 (Thu)). Three or more
            // name-headed blocks means a list: no contact prefix.
            let nameHeaded = useful.filter { block in
                let first = block.source.components(separatedBy: "\n").first ?? ""
                return ReadingLayout.looksLikeName(first) && !Self.isPhoneSeparator(first)
            }
            let contact = nameHeaded.count >= 3 ? nil
                : heading.flatMap { $0.bounds.maxY >= phone.maxY - phone.height * 0.35 ? $0.translation : nil }
            let messages = useful.filter { block in
                !(block.source == heading?.source && block.bounds == heading?.bounds)
                    && !(!block.source.contains("\n") && ReadingLayout.looksLikeName(block.source))
                    && !Self.isPhoneSeparator(block.source)
            }
            let inputs = messages.map { block in
                PhonePlates.Input(source: block.source,
                                  text: PhonePlates.plateText(source: block.source, translation: block.translation,
                                                              bounds: block.bounds, phone: phone, contact: contact),
                                  bounds: block.bounds)
            }
            // Note 0022: each plate is anchored on its own bubble (it covers
            // the bubble's rectangle, same left edge and width). Stacking a
            // plate "below" put it over the next card; a message that cannot
            // be anchored goes to the panel rather than to a wrong place.
            // Addendum 6: nothing goes silently — what the filters took out is logged.
            for block in results where !useful.contains(where: { $0.source == block.source && $0.bounds == block.bounds }) {
                logger.record("phone_message_dropped", fields: ["reason": "filtered", "source": block.source])
            }
            let laid = CoverPlates.layout(inputs.map {
                CoverPlates.Input(source: $0.source, text: $0.text, bounds: $0.bounds)
            }, occupied: instructionBounds)
            readingOverlay?.showPlates(laid.plates, videoSize: videoSize)
            // Addendum 10: no pixel tracking for the phone either.
            // The hand-held phone scene is a live 3D picture (water,
            // idle animation), so the tracked region's mean difference
            // sat over the gone threshold (mad 46-142 against 30) and
            // the plates were cleared seconds after they appeared, all
            // evening on 2026-12-02 (Wed). The menu got this fix in
            // addendum 9; the phone's lifetime is owned the same way:
            // reconcilePhone revalidates the screen on every check
            // and the 15-second TTL is the backstop.
            stopPlateTracking()
            platedKeys = Set(laid.plates.map { ReadingTranslationCache.key($0.source) }
                             + laid.skipped.map { ReadingTranslationCache.key($0.source) }
                             + useful.filter { block in !messages.contains { $0.source == block.source } }
                                .map { ReadingTranslationCache.key($0.source) })
            retryCounts = [:]
            lastPhoneContact = contact
            let overflowSources = Set(laid.skipped.map(\.source))
            let overflow = messages.filter { overflowSources.contains($0.source) }
            if overflow.isEmpty {
                readingPanel?.orderOut(nil)
            } else {
                if readingPanel == nil { readingPanel = ReadingPanel() }
                if let preview { readingPanel?.align(to: preview.contentRect(forFrameRect: preview.frame)) }
                readingPanel?.show(blocks: overflow)
            }
            logger.record("reading_layout", fields: ["kind": "phone_plates", "plates": laid.plates.count,
                                                     "overflow": overflow.count, "blocks": results.count,
                                                     "contact": contact ?? ""])
            return
        }
        // Gameplay (addendum 5): never cover — a cover hid the buttons to
        // press. Prompt and counter lines are the prompt chips' job; any
        // other text gets a chip beside it (which never covers text).
        if gameplay {
            readingPanel?.orderOut(nil)
            stopPlateTracking()
            let rest = results.filter { result in
                !result.source.components(separatedBy: "\n").allSatisfy {
                    Self.buttonPromptAction($0, standalone: false) != nil || Self.isCounterLine($0)
                        || Self.promptCore($0).isEmpty
                }
            }
            // Addendum 58 (item 1 of the 2026-12-26 (Sat) brief, "protected
            // zones" from the independent design proposals the user
            // gathered that night): this window and instructionOverlay
            // are separate ReadingOverlayWindow instances, each only
            // avoiding ITS OWN blocks (addendum 56 stopped the common
            // case — the SAME text shown by both — but a reading chip
            // for unrelated nearby text could still land on top of a
            // live button prompt, since this window never saw its
            // bounds). instructionBounds already exists for exactly
            // this (addendum 45 used it to lift the subtitle plate
            // above button prompts); reading chips now avoid it too.
            readingOverlay?.show(blocks: Self.chipBlocks(rest, logger: logger), videoSize: videoSize,
                                 obstacles: instructionBounds)
            logger.record("reading_layout", fields: ["kind": "gameplay_chips", "blocks": results.count,
                                                     "chips": rest.count])
            return
        }
        // Menus, settings, maps and every other UI screen (addendum 2,
        // 2026-12-01 00:19): the translation replaces the English in place.
        // No side chips, no panel listing the same lines again.
        readingPanel?.orderOut(nil)
        let inputs = ReadingPanel.panelBlocks(results).map { block in
            CoverPlates.Input(source: block.source,
                              text: block.translation.trimmingCharacters(in: .whitespacesAndNewlines),
                              bounds: block.bounds)
        }
        let laid = CoverPlates.layout(inputs, occupied: instructionBounds)
        readingOverlay?.showPlates(laid.plates, videoSize: videoSize)
        // Addendum 9: menu plates are NOT pixel-tracked. The tracker
        // exists for the phone, which moves inside an otherwise
        // static frame; a menu sits over an animated blurred
        // backdrop, so the region's mean difference crossed the
        // gone threshold while the menu was still up and the plates
        // were cleared after four seconds (live 2026-12-02 (Wed),
        // mad 41). The scans read the capture frame — never the
        // plates themselves — so the fingerprint revalidation and
        // the 15-second TTL own a menu display's lifetime, as they
        // did before the tracker existed.
        stopPlateTracking()
        // Blocks that got no plate because they did not fit or overlap are
        // not retried; empty translations are (addendum 3).
        platedKeys = Set(laid.plates.map { ReadingTranslationCache.key($0.source) }
                         + laid.skipped.map { ReadingTranslationCache.key($0.source) })
        // This is a full relayout (unlike addPlates' incremental one), so
        // menuShownBounds is replaced wholesale, not merged — a block
        // that is gone this round has no bounds worth remembering either.
        var shownBounds: [String: CGRect] = [:]
        for plate in laid.plates {
            guard let bounds = inputs.first(where: { $0.source == plate.source })?.bounds else { continue }
            shownBounds[ReadingTranslationCache.key(plate.source)] = bounds
        }
        menuShownBounds = shownBounds
        retryCounts = [:]
        lastPhoneContact = nil
        var layoutFields = ReadingLayout.layoutFeatures(results.map(\.source))
        layoutFields["kind"] = "menu_cover"
        layoutFields["blocks"] = results.count
        layoutFields["covered"] = laid.plates.count
        layoutFields["skipped"] = laid.skipped.count
        logger.record("reading_layout", fields: layoutFields)
    }

    static func chipBlocks(_ results: [(source: String, translation: String, bounds: CGRect)],
                           logger: DiagnosticLogger?) -> [(source: String, translation: String, bounds: CGRect)] {
        if results.count >= 15 {
            logger?.record("reading_chips_skipped_dense", fields: ["blocks": results.count])
            return []
        }
        return results.filter { result in
            let tokens = result.source.split(whereSeparator: { $0 == " " || $0 == "\n" })
            let letters = result.source.filter { $0.isLetter }.count
            let isScrap = tokens.count <= 2 && letters <= 6
                && lookupReadingTerm(result.source) == nil
                && result.source == result.source.uppercased()
            return !isScrap
        }
    }

    private func translateReadingBlockUncached(_ text: String,
                                               priority: TranslationScheduler.Priority,
                                               retry: Bool = false) async -> String {
        // Button glyphs at either end and icon garbage in front are
        // removed before anything reaches the translator (C1/C2 of
        // the 21:2x candidate list): the model read a trailing "O"
        // (circle button) as 「お前」 and a garbled icon as a verb
        // ("Wi Settings" -> 「設定をいじれ。」).
        // A name that wraps over lines ("DIRTY SOUTH" / "CLASSICS",
        // note 0009) is looked up as a whole first.
        let wholeBlock = text.components(separatedBy: .newlines)
            .map { Self.cleanReadingLine($0) }.filter { !$0.isEmpty }.joined(separator: " ")
        if text.contains("\n"), let term = Self.lookupReadingTerm(wholeBlock) {
            logger.record("reading_block_translated",
                          fields: ["source": String(text.prefix(300)), "translation": term,
                                   "fixed_lines": 1, "lines": 1])
            return term
        }
        let rawLines = text.components(separatedBy: .newlines)
        let lines = rawLines.map(Self.cleanReadingLine)
        var fixed: [Int: String] = [:]
        // `rest` holds translation UNITS, not lines: consecutive prose
        // lines are joined with spaces into one string and translated
        // as one sentence (supervisor note 19:49). A phone bubble came
        // in as seven OCR lines; sent with its line breaks, the model
        // mirrored them and every phrase that crossed a line broke
        // ("in / the back" -> 「後ろの方。」, "a change / of clothes" ->
        // 「気分転換に何か」). The chip wraps the translation itself.
        // Only the unit's first line maps to an output slot.
        var rest: [String] = []
        var restIndexOfLine: [Int: Int] = [:]
        var handlePrefixes: [Int: String] = [:]
        var openUnit: Int? = nil
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            // The raw line is looked up first: an entry may include
            // what cleaning removes ("2d view r3").
            let rawTrimmed = rawLines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            // A handle followed by real message text on the same OCR
            // line ("@senorita_calientee girl I" / "dont remember much
            // but I" / "deffff know u weren't there" / "lol", session
            // FF0C168A 2027-01-02) used to be swallowed whole by the
            // handle pass-through below, dropping "girl I" from the
            // translation entirely. Split the handle off and feed the
            // remainder into the ordinary sentence/continuation unit
            // when more lines follow, so a standalone single-line
            // byline (note 0039's OCR-split "@have a.vice day") still
            // passes through whole via the priceOnly branch below.
            if let split = Self.splitHandlePrefix(trimmed, hasMoreLines: index + 1 < lines.count) {
                handlePrefixes[index] = split.prefix
                if let unit = openUnit, let last = rest[unit].last, ".!?…".contains(last) {
                    openUnit = nil
                }
                restIndexOfLine[index] = rest.count
                rest.append(split.remainder)
                openUnit = rest.count - 1
                continue
            }
            // Amounts need no translation (and the model turned
            // "$1,153 / $3,024" into one 「3,024ドル」, note 2241).
            // Garbled amounts ("$Ч,660") and bare one- or two-letter
            // lines ("SO" -> 「というわけで」) are shown as they are
            // (note 0009).
            let priceOnly = trimmed.split(separator: " ").allSatisfy {
                Self.isPriceToken(String($0)) || Self.isGarbledPrice(String($0))
            } || (trimmed.count <= 2 && !trimmed.contains(" "))
                // Social-media handles, intact or OCR-split
                // ("@have a.vice day", note 0039).
                || trimmed.hasPrefix("@")
                // Distances ("1.40 km" lost its unit, note 0154).
                || trimmed.range(of: #"^\d+([.,]\d+)?\s?(km|m|mi|ft|kg|lb|%)$"#,
                                 options: [.regularExpression, .caseInsensitive]) != nil
            if let term = Self.lookupReadingTerm(rawTrimmed) ?? Self.lookupReadingTerm(trimmed)
                ?? Self.translateButtonRow(trimmed) ?? (priceOnly ? trimmed : nil) {
                openUnit = nil
                fixed[index] = term
            } else if Self.isTokenLine(trimmed) {
                // A row of short all-caps labels (the wardrobe tab
                // row: OUTFITS TOPS BOTTOMS ...) reaches OCR as one
                // merged line; translated as a unit the model dropped
                // the first label outright (live 2026-11-28 (Sat)).
                // Resolve word by word so every label gets a slot.
                //
                // Addendum (2027-01-02): word-by-word loses the "this
                // is one name" context a business-name row needs
                // ("DOWN TOWN PAWN" -> 下 街 奴隷, pawn read as slave;
                // the same mechanism already blamed for "Transmission"
                // -> 放送 and "Interior" -> 屋内 in earlier addenda).
                // Try the row whole first and only fall back to the
                // per-word loop when wholeRowTranslationUsable finds it
                // dropped a label -- see that function's doc comment
                // for the live measurement behind the word-count check.
                let wordCount = trimmed.components(separatedBy: .whitespaces).filter { !$0.isEmpty }.count
                if let whole = await resolveLabelTranslation(trimmed, priority: priority) {
                    let tidy = Self.tidyLabelTranslation(
                        source: trimmed,
                        translation: Self.scrubEmbeddedProfanity(source: trimmed, translation: whole))
                    if Self.wholeRowTranslationUsable(wordCount: wordCount, source: trimmed, translation: tidy),
                       let shown = Self.readingLineOutput(source: trimmed, translation: tidy) {
                        openUnit = nil
                        fixed[index] = shown
                        continue
                    }
                }
                var words: [String] = []
                for word in trimmed.components(separatedBy: .whitespaces) where !word.isEmpty {
                    if let term = Self.readingTerms[word.lowercased()] {
                        words.append(term)
                    } else if let value = await resolveLabelTranslation(word, priority: priority) {
                        // A word that came back as nothing but a curse
                        // ("SURDAS" -> 「クソッ」, note 2317) is dropped
                        // from the row rather than shown as the English
                        // source word (same readingLineOutput rule as the
                        // line-level path below this token-row branch).
                        let tidy = Self.tidyLabelTranslation(
                            source: word,
                            translation: Self.scrubEmbeddedProfanity(source: word, translation: value))
                        if let shown = Self.readingLineOutput(source: word, translation: tidy) {
                            words.append(shown)
                        }
                    }
                }
                openUnit = nil
                fixed[index] = words.joined(separator: " ")
            } else {
                let label = Self.isStandaloneLabel(trimmed)
                // A line that ends a sentence closes its unit: in a
                // chat list the next line is another sender or
                // message ("Cool, see you then." / "Lucia (Yolanda..."),
                // and a sentence split at a line end loses nothing.
                if let unit = openUnit,
                   let last = rest[unit].last, ".!?…".contains(last) {
                    openUnit = nil
                }
                if let unit = openUnit, !label {
                    rest[unit] = Self.joinWrappedLine(rest[unit], trimmed)
                } else {
                    restIndexOfLine[index] = rest.count
                    rest.append(trimmed)
                    openUnit = label ? nil : rest.count - 1
                }
            }
        }
        var translatedRest: [String] = []
        if !rest.isEmpty {
            // The unit translation keeps the old gate's
            // contract (fourth review 4R.1): if the slot is not
            // granted within thirty seconds the read fails
            // whole, rather than dribbling into the per-line
            // fallback against a busy server. Speed pass
            // (2027-01-02): that 30s give-up only applies when this
            // resolves to the real Plamo slot -- a Gemma-engine call
            // (text.count >= 80 / book / poster, see
            // translateReadingBlock's `prompt` just above this
            // function's caller) now takes gemmaBookGate instead, same
            // as acquireTranslationSlot's doc comment explains, which
            // has no timeout of its own (same as the existing `whole:
            // true` path) but also never blocks the unrelated,
            // higher-priority Plamo slot subtitles/instructions need.
            guard await acquireTranslationSlot(priority: priority, timeout: 30) else {
                return ""
            }
            let value = try? await translator.translate(rest.joined(separator: "\n"),
                                                        maxTokens: Self.readingTokenLimit(for: rest.joined(separator: "\n")),
                                                        retry: retry)
            releaseTranslationSlot()
            if let value {
                translatedRest = value.components(separatedBy: .newlines)
            }
        }
        // A cancelled read stops here instead of burning the
        // per-line fallback on requests that can only fail
        // (third review, cancellation propagation). The caller
        // discards a cancelled read's results wholesale.
        if Task.isCancelled { return "" }
        if !rest.isEmpty, translatedRest.count != rest.count {
            // The unit translation dropped or merged lines (the
            // subtitle path guards this with coversAllLines; the
            // reading path did not). Retranslate line by line so
            // every source line gets its own translation.
            // Addendum 31: a failed line no longer aborts the pass.
            // Holes are filled from the unit translation where it has
            // a line at that index, and the assembly shows the source
            // for any hole left over -- a line is never silently
            // dropped (session EEF80AF6 lost two magazine blocks'
            // back halves to the old break).
            let unitLines = translatedRest
            var perLine: [String] = []
            var complete = true
            for line in rest {
                if Task.isCancelled { complete = false; break }
                if let value = await gatedTranslate(line, maxTokens: Self.readingTokenLimit(for: line),
                                                    priority: priority, retry: retry) {
                    perLine.append(value)
                } else {
                    perLine.append("")
                    complete = false
                }
            }
            if complete {
                translatedRest = perLine
            } else if perLine.count == rest.count {
                translatedRest = perLine.enumerated().map { index, value in
                    value.isEmpty && index < unitLines.count ? unitLines[index] : value
                }
            }
        }
        var out: [String] = []
        for index in lines.indices {
            if let term = fixed[index] {
                out.append(term)
            } else if let restIndex = restIndexOfLine[index],
                      restIndex < translatedRest.count {
                let source = rest[restIndex]
                var translation = Self.tidyLabelTranslation(
                    source: source,
                    translation: Self.scrubEmbeddedProfanity(source: source,
                                                             translation: translatedRest[restIndex]))
                // Addendum 55: a standalone label (ZOOM, ROTATE, FLIP,
                // PUT BACK, ...) sent through the ordinary unit/per-line
                // path above comes back echoed in English — Plamo's
                // coversAllLines check only counts lines, so an
                // untouched echo passes it and was returned as if it
                // were a real translation, never falling back to
                // anything (live report, 2026-12-26 (Sat) 21:4x: bottom-
                // right labels still untranslated after the row-level
                // fix). Retried here, once, against Gemma's
                // label-shaped prompt (benchmarked 6/6 correct on this
                // exact shape, main.swift's translateUILabel).
                //
                // Addendum (2027-01-02): a row that comes back mostly
                // in English rather than wholly untouched ("VARIANTS A
                // REMOVE FROM TRUNK O EQUIP X EXIT" -> itself, minus
                // one transliterated word) passed the containsJapanese
                // check above and was shown with the leftover English
                // intact. leftoverEnglishFragments catches this shape
                // too (measured false-positive rate: 1/111 reading-block
                // pairs in session FF0C168A, see that function's doc
                // comment) without requiring isStandaloneLabel's
                // <=3-word, no-punctuation shape.
                if !translation.isEmpty,
                   (Self.isStandaloneLabel(source) && !PlamoTranslator.containsJapanese(translation))
                   || Self.hasLeftoverEnglish(source: source, translation: translation),
                   let retried = await translateUILabel(source) {
                    translation = retried
                }
                if let shown = Self.readingLineOutput(source: source, translation: translation) {
                    if let prefix = handlePrefixes[index] {
                        out.append("\(prefix) \(shown)")
                    } else {
                        out.append(shown)
                    }
                } else {
                    logger.record("reading_profanity_suppressed",
                                  fields: ["source": source, "translation": translation])
                }
            }
        }
        if out.isEmpty { out = translatedRest }
        let joined = out.joined(separator: "\n")
        // Reading-mode sources were never logged, so a wrong chip
        // could not be traced back to what OCR actually read (the
        // 19:08 map photo: "SET DESTINATION" is in the dictionary
        // yet came out as a free translation).
        logger.record("reading_block_translated",
                      fields: ["source": String(text.prefix(300)),
                               "translation": String(joined.prefix(300)),
                               "fixed_lines": fixed.count,
                               "lines": lines.count])
        return joined
    }

    private static let iconPrefixKeep: Set<String> = [
        "a", "i", "an", "to", "go", "do", "my", "no", "ok", "hi", "oh", "so", "we", "he",
        "me", "be", "up", "in", "on", "of", "or", "is", "it", "at", "by", "us", "if", "as",
        "mr", "ms", "dr", "st", "jr", "sr", "mx", "la", "el", "de", "lo", "los", "las"]

    /// One reading line, cleaned: button hints trimmed from both ends,
    /// and a one- or two-character token in front of a short label
    /// dropped when it is not a word ("1 Help", "Wi Settings",
    /// "m Game", "• Store", "[6] Photo Studio"). An all-hint line
    /// becomes empty and is skipped.
    /// Drops trailing lines of a reading translation that are pure
    /// source-language residue — a lone English word or two the model
    /// echoed instead of translating — when the rest is Japanese
    /// (addendum 10).
    static func cleanReadingTranslation(_ translation: String) -> String {
        func isJapanese(_ s: String) -> Bool {
            s.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value) }
        }
        var lines = translation.components(separatedBy: "\n")
        while lines.count >= 2, let last = lines.last {
            let t = last.trimmingCharacters(in: .whitespaces)
            let words = t.split(whereSeparator: { $0 == " " || $0 == "\u{3000}" }).count
            guard !t.isEmpty, !isJapanese(t), t.count <= 14, words <= 4,
                  lines.dropLast().contains(where: isJapanese) else { break }
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    static func cleanReadingLine(_ line: String) -> String {
        // Known OCR misreads first (note 1035 A3).
        var tokens = OCRFixes.apply(line).trimmingCharacters(in: .whitespaces)
            .split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        let isHint: (String) -> Bool = { token in
            if buttonHintTokens.contains(token.lowercased()) { return true }
            if !token.contains(where: { $0.isLetter || $0.isNumber }) { return true }
            // A bullet or bracket glued to a button letter ("•O", "(L3").
            let core = String(token.filter { $0.isLetter || $0.isNumber }).lowercased()
            return core.count < token.count && buttonHintTokens.contains(core)
        }
        while let first = tokens.first, isHint(first) { tokens.removeFirst() }
        while let last = tokens.last, isHint(last) { tokens.removeLast() }
        // A whole line that is a dictionary entry is kept as it is: the
        // rules below cut "NO PARKING" to "PARKING" and split "South
        // Vice-Dale County" at "Vice-Dale" (note 1035 A1).
        if tokens.count >= 2, readingTerms[tokens.joined(separator: " ").lowercased()] != nil {
            return tokens.joined(separator: " ")
        }
        // A stroke-shaped icon read as "I", "II", "l" or "|" in front
        // of a known menu label ("I Settings" -> 「秘密の隠し場所！」,
        // "II Map"; notes 2215, 2223). "I" is otherwise kept as a word.
        // Generalised (note 0009): any one- or two-character token in
        // front of a single known menu label ("Hi Settings" ->
        // 「おい、設定」) — two-token lines like that are not sentences.
        if tokens.count == 2, let first = tokens.first, first.count <= 2,
           lookupReadingTerm(tokens[1]) != nil {
            tokens.removeFirst()
        } else if tokens.count >= 2, let first = tokens.first,
           first.count <= 2, first.allSatisfy({ "Il|1".contains($0) }),
           lookupReadingTerm(tokens.dropFirst().joined(separator: " ")) != nil {
            tokens.removeFirst()
        }
        // Fragments of a cut line: two words ending on a preposition or
        // article ("ED AT", "IPPED AT" from "DROPPED AT", note 0009).
        if tokens.count == 2,
           ["at", "the", "of", "to", "in", "on", "for", "with", "and"].contains(tokens[1].lowercased()) {
            return ""
        }
        // ...and two words starting on one ("TO GET", note 0154).
        if tokens.count == 2, tokens[0] == tokens[0].uppercased(),
           ["to", "of", "the", "and", "for", "with"].contains(tokens[0].lowercased()) {
            return ""
        }
        // Non-ASCII letters stuck to the end of a number are OCR
        // residue ("305-555-0156îŚ", note 2317).
        tokens = tokens.map { token in
            guard token.contains(where: { $0.isNumber }) else { return token }
            var t = token
            while let last = t.last, last.isLetter, !last.isASCII { t.removeLast() }
            return t
        }
        // Several icon-labelled menu entries read as one line
        // ("#I Map m Game" -> 「俺はゲームのマップを……」, note 2317):
        // garbled icon tokens between short Title-Case names split the
        // line into separate labels.
        // One garbled token BETWEEN names is enough once the leading
        // icon has already been trimmed ("Photo Studio di Settings").
        if tokens.count >= 3, tokens.count <= 8,
           tokens.dropFirst().dropLast().contains(where: { isIconGarbage($0) && !iconPrefixKeep.contains($0.lowercased()) }) {
            var labels: [String] = []
            var current: [String] = []
            for token in tokens {
                if isIconGarbage(token), !iconPrefixKeep.contains(token.lowercased()) {
                    if !current.isEmpty { labels.append(current.joined(separator: " ")); current = [] }
                } else {
                    current.append(token)
                }
            }
            if !current.isEmpty { labels.append(current.joined(separator: " ")) }
            if labels.count >= 2, labels.allSatisfy({ isStandaloneLabel($0) && $0.contains(where: { $0.isLowercase }) }) {
                return labels.joined(separator: " / ")
            }
        }
        // A lone letter after a sentence of four or more words is an
        // OCR scrap ("…can be sold at pawn shops g", note 2259).
        if tokens.count >= 5, let last = tokens.last, last.count == 1,
           last.allSatisfy({ $0.isLetter }), !["a", "i", "A", "I"].contains(last) {
            tokens.removeLast()
        }
        // A price with a scrap after it ("$1,153 b") keeps the price. A unit
        // is not a scrap ("1.41 km" lost its km, addendum 5).
        if tokens.count >= 2, let last = tokens.last, (1...2).contains(last.count),
           last.allSatisfy({ $0.isLetter }),
           !["km", "mi", "m", "ft", "kg", "lb", "kb", "mb", "gb"].contains(last.lowercased()),
           tokens.dropLast().allSatisfy(isPriceToken) {
            tokens.removeLast()
        }
        if isReadingNoise(tokens) { return "" }
        // Note 0746: a line that is only symbols, or one lone letter
        // (an icon read as text) that is not a key or a word, is not sent.
        if tokens.count == 1, let only = tokens.first, !isKeyNotation(only) {
            let core = only.filter { $0.isLetter || $0.isNumber }
            if core.isEmpty { return "" }
            if core.count == 1, core.allSatisfy(\.isLetter), readingTerms[core.lowercased()] == nil,
               !["a", "i"].contains(core.lowercased()) { return "" }
        }
        // Only in front of a one- or two-word Title-Case name, which
        // is where the garbled icons appear (PS5 and phone menus:
        // Help, Settings, Map, Photo Studio). ALL-CAPS game UI keeps
        // its leading token: "3 AXLES", "5 O'CLOCK SHADOW".
        let rest = tokens.dropFirst().joined(separator: " ")
        if tokens.count >= 2, tokens.count <= 3,
           let first = tokens.first,
           first.count <= 3,
           !iconPrefixKeep.contains(first.lowercased()),
           isIconGarbage(first),
           isStandaloneLabel(rest),
           rest.contains(where: { $0.isLowercase }) {
            tokens.removeFirst()
        }
        return tokens.joined(separator: " ")
    }

    /// "[E]", "[F1]", "[Space]": a key in brackets (note 0746).
    static func isKeyNotation(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespaces)
            .range(of: "^\\[[A-Za-z0-9]{1,6}\\]$", options: .regularExpression) != nil
    }

    /// An amount with one misread character ("$Ч,660").
    static func isGarbledPrice(_ token: String) -> Bool {
        guard let first = token.first, "$€£".contains(first) else { return false }
        let odd = token.dropFirst().filter { !($0.isNumber || ",.".contains($0)) }
        return odd.count <= 1 && token.contains(where: { $0.isNumber })
    }

    /// A number or an amount ("$1,153", "3,024", "€", "12%").
    static func isPriceToken(_ token: String) -> Bool {
        !token.isEmpty && token.allSatisfy { $0.isNumber || "$,.€£%".contains($0) }
    }

    /// OCR scraps in reading mode (notes 2215, 2223), dropped before
    /// translation: a short line holding a number and ending on a
    /// one- or two-letter scrap ("12 scored P", "$1,153 sag SO"), or a
    /// single run-together capitals token of ten or more letters that
    /// is neither a dictionary term nor an English word
    /// ("VONEENGINEERE").
    static func isReadingNoise(_ tokens: [String]) -> Bool {
        // Logo / glitch scraps with impossible capitals ("GIeft",
        // "gRand SETTINGS Chert aUGOV", note 0109) — the subtitle rule.
        if !tokens.isEmpty, SubtitleNoiseFilter.isIrregularCase(tokens.joined(separator: " ")) {
            return true
        }
        if (2...4).contains(tokens.count), let last = tokens.last,
           (1...2).contains(last.count), last.allSatisfy({ $0.isLetter }),
           // A unit is not a scrap ("1.41 km", addendum 5).
           !["km", "mi", "m", "ft", "kg", "lb"].contains(last.lowercased()),
           tokens.contains(where: { token in
               token.contains(where: { $0.isNumber })
                   && token.allSatisfy { $0.isNumber || "$,.€£%".contains($0) }
           }) {
            return true
        }
        if tokens.count == 1, let word = tokens.first, word.count >= 10,
           word.allSatisfy({ $0.isUppercase }), readingTerms[word.lowercased()] == nil {
            let checker = { NSSpellChecker.shared.checkSpelling(of: word.lowercased(), startingAt: 0).location }
            let miss = Thread.isMainThread ? checker() : DispatchQueue.main.sync(execute: checker)
            return miss != NSNotFound
        }
        return false
    }

    /// A row of button prompts: capitals phrases separated by button
    /// letters and bullets ("PHOTO STUDIO • SELECT X BACK", from
    /// "...BACK O" after the trailing hint is trimmed). Each phrase is
    /// resolved from the dictionary and the separators kept, so the
    /// row is never translated as one sentence (note 2215:
    /// 「Xを回収せよ！」). Nil unless every phrase is in the dictionary.
    static func translateButtonRow(_ line: String) -> String? {
        let tokens = line.split(separator: " ").map(String.init)
        // In an all-capitals row a lone capital ("A SAVE CURRENT OUTFIT A
        // BACK", a misread button glyph) and a count ("(1/5)") separate
        // phrases too (note 0139).
        let allCaps = line == line.uppercased()
        let isSeparator: (String) -> Bool = { token in
            buttonHintTokens.contains(token.lowercased())
                || !token.contains(where: { $0.isLetter || $0.isNumber })
                || (allCaps && token.count == 1 && token.first!.isLetter)
                || token.range(of: #"^\(\d+/\d+\)$"#, options: .regularExpression) != nil
        }
        guard tokens.count >= 3, tokens.contains(where: isSeparator) else { return nil }
        var out: [String] = []
        var phrase: [String] = []
        func flush() -> Bool {
            guard !phrase.isEmpty else { return true }
            guard let term = lookupReadingTerm(phrase.joined(separator: " ")) else { return false }
            out.append(term)
            phrase = []
            return true
        }
        for token in tokens {
            if isSeparator(token) {
                guard flush() else { return nil }
                out.append(token)
            } else {
                phrase.append(token)
            }
        }
        guard flush() else { return nil }
        return out.joined(separator: " ")
    }

    /// What a garbled menu icon reads as: one character ("m", "1",
    /// "•"), a token with a symbol in it ("#I", "[6]", "®"), two letters
    /// in lower or mixed case ("Wi", "Ni", "di"), or a digit with a
    /// lowercase letter ("1i"). Not abbreviations ("DJ", "TV"), not
    /// "2D"/"3D", not a model year ("'84").
    static func isIconGarbage(_ token: String) -> Bool {
        if token.count == 1 { return true }
        if token.hasPrefix("'") { return false }
        if token.contains(where: { !$0.isLetter && !$0.isNumber }) { return true }
        let letters = token.filter { $0.isLetter }
        let digits = token.filter { $0.isNumber }
        if digits.isEmpty {
            return letters.count == 2 && !letters.allSatisfy { $0.isUppercase }
        }
        return !letters.isEmpty && letters.allSatisfy { $0.isLowercase }
    }

    private static let profanityWords = ["クソくらえ", "クソったれ", "クソが", "クソッ", "クソ",
                                         "くそっ", "くそ", "ちくしょう", "畜生", "ファック"]

    /// Note 2259: a curse inside the translation of a short source that
    /// has none ("SOULEY KANTÉ" -> 「ソウルイー クソッ！」) is removed
    /// with the punctuation attached to it; the whole-curse case is left
    /// to isSpuriousProfanity.
    static func scrubEmbeddedProfanity(source: String, translation: String) -> String {
        guard source.split(separator: " ").count <= 4 else { return translation }
        let lower = source.lowercased()
        if ["fuck", "shit", "damn", "crap", "hell", "bitch", "ass"].contains(where: { lower.contains($0) }) {
            return translation
        }
        var out = translation
        for word in profanityWords {
            out = out.replacingOccurrences(of: word + "！", with: "")
                .replacingOccurrences(of: word + "!", with: "")
                .replacingOccurrences(of: word + "。", with: "")
                .replacingOccurrences(of: word, with: "")
        }
        let cleaned = out.trimmingCharacters(in: CharacterSet(charactersIn: " 　、"))
        return cleaned.isEmpty ? translation : cleaned
    }

    /// Note 2259: a label ("VEHICLE", "MILITARY PISTOL") came back with
    /// an exclamation mark the source never had (「車！」). For sources of
    /// up to four words without "!" the trailing marks are dropped.
    static func tidyLabelTranslation(source: String, translation: String) -> String {
        guard !source.contains("!"), source.split(separator: " ").count <= 4 else { return translation }
        var out = translation
        while let last = out.last, "！!".contains(last) { out.removeLast() }
        return out
    }

    /// A short source with no profanity in it whose translation is
    /// nothing but a curse: OCR scraps ("THIEVES", "CHUCKO", "gurt",
    /// "StOLLO") came back as 「クソッ！」 (supervision 2026-11-28 (Sat)
    /// 20:39, 20:54, 21:09). The line is dropped rather than shown
    /// (see readingLineOutput below -- user rule: never show English).
    static func isSpuriousProfanity(source: String, translation: String) -> Bool {
        let words = source.split(separator: " ")
        guard words.count <= 3 else { return false }
        let lower = source.lowercased()
        if ["fuck", "shit", "damn", "crap", "hell", "bitch", "ass"].contains(where: { lower.contains($0) }) {
            return false
        }
        let core = translation.trimmingCharacters(
            in: CharacterSet(charactersIn: "！!？?。、…・ 　ッっー"))
        return ["クソ", "くそ", "クソくらえ", "ちくしょう", "畜生", "クソが", "クソったれ"].contains(core)
    }

    /// What a reading-mode line/word shows once its translation is known:
    /// nil when the translation is empty or spurious profanity (never the
    /// English source -- live report, acc14: a Lucia/Moses Watkins block
    /// went out in English this way), the translation otherwise.
    static func readingLineOutput(source: String, translation: String) -> String? {
        guard !isSpuriousProfanity(source: source, translation: translation),
              !translation.trimmingCharacters(in: .whitespaces).isEmpty
        else { return nil }
        return restoreDroppedLeadingCount(source: source, translation: translation)
    }

    /// A leading count badge's digit ("8 Notifications", "3 Members") is
    /// dropped outright rather than carried through (live measurement,
    /// session FF0C168A, 2027-01-02: every occurrence of this exact shape
    /// in one session lost the number -- "8 Notifications" -> "通知",
    /// "3 Members" -> "メンバー" three separate times). Restored by
    /// prefixing the source's own digits back on when neither the
    /// half- nor full-width form of them survived in the translation.
    static func restoreDroppedLeadingCount(source: String, translation: String) -> String {
        guard let match = source.range(of: #"^\d+(?=\s)"#, options: .regularExpression) else {
            return translation
        }
        let digits = String(source[match])
        let fullWidth = String(digits.unicodeScalars.map { scalar -> Character in
            Unicode.Scalar(scalar.value + 0xFEE0).map(Character.init) ?? Character(scalar)
        })
        guard !translation.contains(digits), !translation.contains(fullWidth) else { return translation }
        return "\(digits) \(translation)"
    }

    /// Source words (handles and quoted literal strings excluded --
    /// both are meant to survive untranslated by design) that reappear
    /// verbatim in the translation: a real leftover-English fragment,
    /// not a transliterated loanword (those are Japanese katakana, not
    /// Latin). Short ALL-CAPS acronyms (<=4 letters: DNA, ATM, FBI) and
    /// Title-Case words (one capital, the rest lowercase: "Flash" in
    /// "Flash FM", "Flushers" in the faction name "No Flushers") are
    /// excluded too -- both shapes are routinely kept on purpose as
    /// proper nouns, while a real echoed-English miss in this game's
    /// UI is either ALL-CAPS (matching an ALL-CAPS source row) or plain
    /// lowercase (ordinary dropped prose). Measuring this rule against
    /// every reading-block pair in session FF0C168A (2027-01-02) found
    /// these two exclusions cut false positives from 6/111 lines to
    /// 0/111 while still catching the two real misses in that same set
    /// (an untranslated button row, and a handle-adjacent message line
    /// that dropped "girl I" -- see [[translation_pipeline_notes]]
    /// addendum for the handle-splitting fix for the latter).
    static func leftoverEnglishFragments(source: String, translation: String) -> Set<String> {
        func words(_ text: String) -> [String] {
            var cleaned = text.replacingOccurrences(of: #"@\w+"#, with: " ", options: .regularExpression)
            cleaned = cleaned.replacingOccurrences(of: #""[^"]*""#, with: " ", options: .regularExpression)
            let range = NSRange(cleaned.startIndex..., in: cleaned)
            let matches = (try? NSRegularExpression(pattern: "[A-Za-z]{3,}"))?.matches(in: cleaned, range: range) ?? []
            return matches.compactMap { Range($0.range, in: cleaned).map { String(cleaned[$0]) } }
                .filter { word in
                    if word == word.uppercased(), word.count <= 4 { return false }
                    let isTitleCase = word.first?.isUppercase == true
                        && word.dropFirst().allSatisfy { $0.isLowercase }
                    return !isTitleCase
                }
        }
        let sourceWords = Set(words(source).map { $0.lowercased() })
        guard !sourceWords.isEmpty else { return [] }
        return Set(words(translation).map { $0.lowercased() }.filter { sourceWords.contains($0) })
    }

    static func hasLeftoverEnglish(source: String, translation: String) -> Bool {
        !leftoverEnglishFragments(source: source, translation: translation).isEmpty
    }

    /// Whether a whole-row translation of an `isTokenLine` business-name
    /// or sign row ("DOWN TOWN PAWN") is safe to show as-is instead of
    /// falling back to the per-word loop. The per-word loop exists
    /// because a merged row translated whole once dropped its first
    /// label outright (the wardrobe tab row, note 0054); that exact
    /// failure shape was reproduced live on 2027-01-02 ("OUTFITS TOPS
    /// BOTTOMS SHOES" -> "トップス・ボトムス・シューズ", OUTFITS gone),
    /// so a whole translation is only trusted when it still renders at
    /// least one segment per source word -- a dropped label collapses
    /// the segment count, which is exactly what the per-word loop is
    /// there to avoid. This does not catch every wrong *sense* (business
    /// names remain genuinely ambiguous to the model -- "PAWN" in
    /// "DOWN TOWN PAWN" still came back as "パウンド"/pound rather than
    /// "ポーン"/pawn in a live check of this exact row), only dropped
    /// content, which is the failure mode this path was built to avoid
    /// reintroducing.
    static func wholeRowTranslationUsable(wordCount: Int, source: String, translation: String) -> Bool {
        guard PlamoTranslator.containsJapanese(translation),
              !hasLeftoverEnglish(source: source, translation: translation) else { return false }
        let segments = translation.split(whereSeparator: { "・/／＆& 　\n".contains($0) }).filter { !$0.isEmpty }
        return segments.count >= wordCount
    }

    /// A short Title-Case label without punctuation ("Photo Studio",
    /// "Little Cuba") stays its own unit instead of being joined into
    /// the neighbouring prose.
    static func isStandaloneLabel(_ line: String) -> Bool {
        if line.contains(where: { ".,!?;:…\"".contains($0) }) { return false }
        let words = line.split(separator: " ")
        guard words.count <= 3 else { return false }
        return words.allSatisfy { word in
            guard let first = word.first(where: { $0.isLetter }) else { return true }
            return first.isUppercase
        }
    }

    /// Joins an OCR-wrapped line onto its unit: a hyphen split
    /// ("some-" / "thing") closes up, anything else gets one space.
    static func joinWrappedLine(_ unit: String, _ next: String) -> String {
        if unit.hasSuffix("-"), let before = unit.dropLast().last, before.isLetter,
           let first = next.first, first.isLowercase {
            return String(unit.dropLast()) + next
        }
        return unit + " " + next
    }

    /// Test access to the dictionary lookup.
    static func lookupTermForTest(_ line: String) -> String? { lookupReadingTerm(line) }

    /// Button glyphs OCR reads beside a label ("X SET DESTINATION",
    /// "2D VIEW R3", "⊗ EXIT"). They are not part of the term.
    private static let buttonHintTokens: Set<String> = [
        "x", "o", "×", "✕", "⊗", "○", "□", "△", "◯",
        "l1", "l2", "l3", "r1", "r2", "r3", "options", "touchpad"]

    /// Dictionary lookup for one reading line: the exact line first,
    /// then the line with button hints and stray symbols trimmed
    /// from both ends.
    private static func lookupReadingTerm(_ line: String) -> String? {
        let key = line.lowercased()
        if let term = readingTerms[key] { return term }
        // Key notation stays as written ([E], [F1]; note 0746).
        if isKeyNotation(line) { return line.trimmingCharacters(in: .whitespaces) }
        var tokens = key.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        let isHint: (String) -> Bool = { token in
            buttonHintTokens.contains(token)
                || !token.contains(where: { $0.isLetter || $0.isNumber })
        }
        while let first = tokens.first, isHint(first) { tokens.removeFirst() }
        while let last = tokens.last, isHint(last) { tokens.removeLast() }
        guard !tokens.isEmpty else { return nil }
        let trimmedKey = tokens.joined(separator: " ")
            .trimmingCharacters(in: CharacterSet.punctuationCharacters)
        // (This used to return nil when trimming changed nothing, which
        // skipped the one-letter fallbacks below: "ADD MARKER C",
        // "PUT DOWN C", "HIDE TEXT A" never reached them.)
        if trimmedKey != key, let term = readingTerms[trimmedKey] { return term }
        // A trailing one- or two-character scrap is a misread button/stick
        // glyph: a single letter ("ADD MARKER C" came back empty once,
        // note 2259) or a letter-digit pair ("RECENTER C3" never matched
        // "recenter" because the stripped stick glyph came back as "C3",
        // not the "L3"/"13" spellings already in the dictionary — adding
        // one more literal "recenter c3" entry would only fix that one
        // misreading; any digit-bearing two-character edge token is this
        // same glyph noise, not a real word).
        let isEdgeScrap: (Substring) -> Bool = { token in
            token.count == 1 || (token.count == 2 && token.contains(where: \.isNumber))
        }
        let parts = trimmedKey.split(separator: " ")
        if parts.count >= 2, let last = parts.last, isEdgeScrap(last),
           let term = readingTerms[parts.dropLast().joined(separator: " ")] {
            return term
        }
        // A leading scrap too ("A CLOSE" -> 「閉まった」,
        // "E REMOVE", notes 2339 / 0009).
        if parts.count >= 2, let first = parts.first, isEdgeScrap(first),
           let term = readingTerms[parts.dropFirst().joined(separator: " ")] {
            return term
        }
        // A price with a label (note 2352 P1-9): "STOW STASH BAG ($1,280)"
        // became 「ストウ・スタッシュ・バッグ」, "$1,280 VERY LOW" 「激安」.
        // The label is looked up alone and the price is kept as it is.
        if let priced = splitPrice(line), let term = lookupReadingTerm(priced.label) {
            return priced.leading ? "\(priced.price) \(term)" : "\(term) (\(priced.price))"
        }
        return nil
    }

    /// "LABEL ($1,280)" / "LABEL $1,280" / "$1,280 LABEL" -> label and price.
    static func splitPrice(_ line: String) -> (label: String, price: String, leading: Bool)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let pricePattern = #"\$[0-9][0-9,]*(\.[0-9]+)?"#
        if let r = trimmed.range(of: #"\s*\(?"# + pricePattern + #"\)?$"#, options: .regularExpression) {
            let label = String(trimmed[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
            let price = String(trimmed[r]).trimmingCharacters(in: CharacterSet(charactersIn: " ()"))
            if !label.isEmpty, label.contains(where: \.isLetter) { return (label, price, false) }
        }
        if let r = trimmed.range(of: "^" + pricePattern + #"\s+"#, options: .regularExpression) {
            let label = String(trimmed[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            let price = String(trimmed[r]).trimmingCharacters(in: .whitespaces)
            if !label.isEmpty, label.contains(where: \.isLetter) { return (label, price, true) }
        }
        return nil
    }

    /// Splits a leading social-media handle from real message text on the
    /// same OCR line ("@senorita_calientee girl I", session FF0C168A
    /// 2027-01-02) so the trailing words join the block's ordinary
    /// sentence/continuation unit instead of being discarded along with
    /// the untranslated handle. Only fires when another line follows in
    /// the block (a real message bubble keeps wrapping), so a standalone
    /// single-line byline that is itself OCR-split across spaces (note
    /// 0039's "@have a.vice day") is left alone to pass through whole via
    /// the caller's existing handle-only path.
    static func splitHandlePrefix(_ trimmed: String, hasMoreLines: Bool) -> (prefix: String, remainder: String)? {
        guard trimmed.hasPrefix("@"), hasMoreLines,
              let spaceIndex = trimmed.firstIndex(of: " ") else { return nil }
        let remainder = trimmed[trimmed.index(after: spaceIndex)...]
            .trimmingCharacters(in: .whitespaces)
        guard !remainder.isEmpty else { return nil }
        return (String(trimmed[..<spaceIndex]), remainder)
    }

    /// True for a line made of two or more short all-caps words:
    /// a tab row or category strip, not a sentence.
    private static func isTokenLine(_ line: String) -> Bool {
        let words = line.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        // Five or more capitals words are a sign or a sentence, which
        // word-by-word translation turned into 「お知らせ いやだ 酒 TO BE
        // 接客済み…」; translated whole it reads 「21歳未満のお客様に
        // アルコール類は提供いたしません。」 (note 0054).
        guard words.count >= 2, words.count <= 4 else { return false }
        let punctuation = CharacterSet(charactersIn: "-&'")
        return words.allSatisfy { word in
            word.count >= 2 && word == word.uppercased()
                && word.unicodeScalars.allSatisfy {
                    CharacterSet.uppercaseLetters.contains($0) || punctuation.contains($0)
                }
        }
    }

    // MARK: - Subtitle text tracking (for recording burn-in)

    /// The text the overlay is showing right now, mirrored under
    /// a lock because the recording path reads it from the
    /// capture frame queue. The recorder burns exactly this text
    /// into the frames it saves, so the file shows what the user
    /// saw (user request, 2026-11-28 (Sat)).
    private let subtitleTextLock = NSLock()
    private var displayedSubtitleText = ""

    private func noteSubtitleShown(_ text: String) {
        subtitleTextLock.lock()
        displayedSubtitleText = text
        subtitleTextLock.unlock()
    }

    private var displayedSubtitleTop: CGFloat = 0.16
    private func noteSubtitleTop(_ top: CGFloat) {
        overlay?.setSubtitleTop(top)
        subtitleTextLock.lock(); displayedSubtitleTop = top; subtitleTextLock.unlock()
    }
    private func subtitleTopForRecording() -> CGFloat {
        subtitleTextLock.lock(); defer { subtitleTextLock.unlock() }
        return displayedSubtitleTop
    }

    private func noteSubtitleCleared() {
        subtitleTextLock.lock()
        displayedSubtitleText = ""
        subtitleTextLock.unlock()
    }

    /// recordingMute mirrored for the capture frame queue.
    private let recordingMuteLock = NSLock()
    private var recordingMuteMirror = false
    private func recordingMuteForRecording() -> Bool {
        recordingMuteLock.lock(); defer { recordingMuteLock.unlock() }
        return recordingMuteMirror
    }

    private func subtitleTextForRecording() -> String {
        guard overlaysActive else { return "" }
        subtitleTextLock.lock()
        defer { subtitleTextLock.unlock() }
        return displayedSubtitleText
    }

    // MARK: - Recording

    /// The recording controls, hosted in the control window. They stay
    /// disabled unless the live input is the capture device.
    private func buildRecordControls() -> [NSView] {
        let button = NSButton(title: "● 録画開始", target: self, action: #selector(toggleRecording))
        button.bezelStyle = .rounded
        recordButton = button

        let popup = NSPopUpButton()
        popup.addItems(withTitles: ["タイマーなし", "期間で停止", "時刻で停止"])
        timerPopUp = popup

        let duration = NSTextField(string: "30")
        duration.placeholderString = "分"
        duration.alignment = .right
        duration.widthAnchor.constraint(equalToConstant: 52).isActive = true
        durationField = duration

        let end = NSTextField(string: Self.nextHourString())
        end.placeholderString = "HH:mm"
        end.widthAnchor.constraint(equalToConstant: 64).isActive = true
        endTimeField = end

        // Addendum 33: the duration takes a unit (minutes or hours),
        // so a two-hour recording is "2 時間", not 120 typed into a
        // minutes-only field (user request 2026-12-08 (Tue)).
        let unit = NSPopUpButton()
        unit.addItems(withTitles: ["分", "時間"])
        durationUnitPopUp = unit

        let timerRow = NSStackView(views: [NSTextField(labelWithString: "終了:"), popup,
                                           NSTextField(labelWithString: "期間"), duration, unit,
                                           NSTextField(labelWithString: "時刻"), end])
        timerRow.orientation = .horizontal
        timerRow.spacing = 6

        let mute = NSButton(checkboxWithTitle: "録画中は字幕・翻訳を止める", target: self,
                            action: #selector(toggleMuteWhileRecording))
        mute.state = UserDefaults.standard.bool(forKey: "muteSubtitlesWhileRecording") ? .on : .off
        muteRecordToggle = mute

        let dest = NSTextField(labelWithString: "")
        dest.textColor = .secondaryLabelColor
        dest.font = .systemFont(ofSize: 11)
        dest.lineBreakMode = .byTruncatingMiddle
        dest.widthAnchor.constraint(lessThanOrEqualToConstant: 300).isActive = true
        recordDestLabel = dest
        let destButton = NSButton(title: "保存先を変更…", target: self,
                                  action: #selector(chooseRecordDirectory))
        destButton.bezelStyle = .rounded
        // Note 0143: open the folder the recordings are saved in.
        let openButton = NSButton(title: "保存先を開く", target: self,
                                  action: #selector(openRecordDirectory))
        openButton.bezelStyle = .rounded
        let destRow = NSStackView(views: [NSTextField(labelWithString: "保存先:"), dest,
                                          openButton, destButton])
        destRow.orientation = .horizontal
        destRow.spacing = 6

        let status = NSTextField(labelWithString: "未録画")
        status.textColor = .secondaryLabelColor
        recordStatus = status

        updateRecordDestLabel()
        return [button, timerRow, mute, destRow, status]
    }

    private func updateRecordDestLabel() {
        recordDestLabel?.stringValue = CaptureSource.recordingDirectory.path
            .replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

    @objc private func toggleMuteWhileRecording() {
        UserDefaults.standard.set(muteRecordToggle?.state == .on,
                                  forKey: "muteSubtitlesWhileRecording")
    }

    @objc private func openRecordDirectory() {
        let folder = CaptureSource.recordingDirectory
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
        logger.record("record_folder_opened", fields: [:])
    }

    @objc private func chooseRecordDirectory() {
        let panel = NSOpenPanel()
        panel.message = "録画の保存先フォルダを選んでください"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = CaptureSource.recordingDirectory
        if panel.runModal() == .OK, let url = panel.url {
            UserDefaults.standard.set(url.path, forKey: "recordingDirectory")
            updateRecordDestLabel()
        }
    }

    /// Saves the frame currently on screen with the translation overlay
    /// composited exactly as displayed, as a PNG. The overlay is a separate
    /// window, so an ordinary window screenshot never contains it; this
    /// renders the app's own frame and overlay into one image instead.
    @objc private func saveSnapshot() {
        guard let source, let frame = source.latestFrame, let overlay else {
            snapshotStatus?.stringValue = "まだ映像が届いていません"
            return
        }
        let size = overlay.frame.size
        guard size.width > 0, size.height > 0 else { return }
        let canvas = NSImage(size: size)
        canvas.lockFocus()
        if let context = NSGraphicsContext.current?.cgContext {
            let videoRect = AVMakeRect(aspectRatio: CGSize(width: frame.width,
                                                            height: frame.height),
                                       insideRect: NSRect(origin: .zero, size: size))
            context.draw(frame, in: videoRect)
        }
        overlay.snapshotImage()?.draw(in: NSRect(origin: .zero, size: size))
        if readingOverlayShown {
            readingOverlay?.snapshotImage()?.draw(in: NSRect(origin: .zero, size: size))
        }
        if instructionOverlayShown {
            instructionOverlay?.snapshotImage()?.draw(in: NSRect(origin: .zero, size: size))
        }
        canvas.unlockFocus()
        guard let tiff = canvas.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            snapshotStatus?.stringValue = "画像を作れませんでした"
            return
        }
        let directory = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/GTAOverlay/screenshots",
                                    isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss-SSS"
        let url = directory.appendingPathComponent(
            "FreeCapture-Snapshot-\(formatter.string(from: Date())).png")
        do {
            try png.write(to: url)
            logger.record("snapshot_saved", fields: ["file": url.lastPathComponent])
            snapshotStatus?.stringValue = "保存しました: \(url.lastPathComponent)"
        } catch {
            snapshotStatus?.stringValue = "保存に失敗しました"
        }
    }

    private static func nextHourString() -> String {
        let next = Calendar.current.date(byAdding: .hour, value: 1, to: Date()) ?? Date()
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: next)
    }

    /// The duration field read as seconds: the value times its unit
    /// (minutes or hours), capped at 24 hours. An empty field is the
    /// documented 30 minutes; anything that is not a positive finite
    /// number is nil (the caller refuses to start).
    static func recordingDurationSeconds(raw: String, hours: Bool) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return 30 * 60 }
        guard let value = Double(trimmed), value.isFinite, value > 0 else { return nil }
        return min(value * (hours ? 3600 : 60), 24 * 3600)
    }

    @objc private func toggleRecording() {
        if let capture = source as? CaptureSource, capture.isRecording {
            finishRecording()
            return
        }
        var plannedEnd: Date?
        switch timerPopUp?.indexOfSelectedItem ?? 0 {
        case 1:
            // Bad input used to fall back to a 30-minute default
            // silently (review items 31/38): an empty field is the
            // documented 30 minutes, but a non-number, a non-positive
            // or a non-finite value now refuses to start and says
            // why, instead of recording on a timer nobody asked for.
            // Valid values are capped at 24 hours.
            // Addendum 33: the unit popup (minutes or hours) rides
            // along; the parsing lives in recordingDurationSeconds.
            if let seconds = Self.recordingDurationSeconds(
                raw: durationField?.stringValue ?? "",
                hours: (durationUnitPopUp?.indexOfSelectedItem ?? 0) == 1) {
                plannedEnd = Date().addingTimeInterval(seconds)
            } else {
                recordStatus?.stringValue =
                    "録画時間の入力が正しくありません（半角の数字で入力）"
                NSSound.beep()
                return
            }
        case 2:
            // An unparseable end time used to start an open-ended
            // recording with no timer at all (review item 31).
            guard let end = Self.parseEndTime(endTimeField?.stringValue ?? "") else {
                recordStatus?.stringValue =
                    "終了時刻の入力が正しくありません（HH:mm）"
                NSSound.beep()
                return
            }
            plannedEnd = end
        default: break
        }
        beginRecording(plannedEnd: plannedEnd)
    }

    private static func parseEndTime(_ text: String) -> Date? {
        let parts = text.split(separator: ":")
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        let calendar = Calendar.current
        var components = calendar.dateComponents([.year, .month, .day], from: Date())
        components.hour = hour
        components.minute = minute
        components.second = 0
        guard var date = calendar.date(from: components) else { return nil }
        if date <= Date() { date = calendar.date(byAdding: .day, value: 1, to: date) ?? date }
        return date
    }

    private func beginRecording(plannedEnd: Date?) {
        guard let capture = source as? CaptureSource else { return }
        if capture.isRecordingFinishing {
            // The recorder refuses a new start while a save is
            // in flight anyway; say so plainly instead of
            // surfacing its error as an alert (third review
            // NEW-05).
            recordStatus?.stringValue = "前の録画を保存中です。終わってから開始してください"
            NSSound.beep()
            return
        }
        do {
            let url = try capture.startRecording()
            currentRecordingID = capture.activeRecordingID
            recordingMute = UserDefaults.standard.bool(forKey: "muteSubtitlesWhileRecording")
            if recordingMute {
                overlay?.clear()
                noteSubtitleCleared()
            }
            recordingStartedAt = Date()
            recordingPlannedEnd = plannedEnd
            recordingFailureReason = nil
            logger.record("recording_started",
                          fields: ["file": url.lastPathComponent,
                                   "planned_end": plannedEnd?.ISO8601Format() ?? "",
                                   "subtitles_on": subtitlesEnabled && !recordingMute])
            startRecordTimer()
            updateRecordUI()
        } catch {
            logger.record("recording_error", fields: ["reason": error.localizedDescription])
            let alert = NSAlert()
            alert.messageText = "録画を開始できません"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    private func finishRecording() {
        guard let capture = source as? CaptureSource,
              capture.hasUnfinishedRecording else { return }
        recordTimer?.invalidate()
        recordTimer = nil
        capture.stopRecording { [weak self] outcome in
            guard let self else { return }
            // Success and failure alike arrive carrying the
            // recording's ID, and applying the outcome settles
            // it and routes detached outcomes to the log only —
            // no ID-less shim is needed here anymore (fourth
            // review P0).
            self.applyRecordingOutcome(outcome)
        }
        // Show the saving state for the finish window instead
        // of leaving the stop button up (third review NEW-05).
        updateRecordUI()
    }

    /// Applies a finished recording's outcome to the log and the
    /// UI. Reached from finishRecording (user stop, timer, quit)
    /// and from the source's internal stop funnel (device
    /// disconnect, input teardown), so every stop path lands in
    /// exactly one place (review P0-02).
    ///
    /// The outcome carries the recording's ID on the failure
    /// path too (fourth review P0): the ID prelude below —
    /// settle once, detached outcomes log only — now guards
    /// failures exactly like successes. A failure used to
    /// arrive as a nil result with no ID, and the
    /// state-resetting body below ran unconditionally, killing
    /// a newer recording's stop timer when a detached
    /// recording's save failed late.
    private func applyRecordingOutcome(_ outcome: CaptureRecorder.Outcome) {
        let result: CaptureRecorder.Result?
        let outcomeReason: String?
        switch outcome {
        case .saved(let saved):
            result = saved
            outcomeReason = nil
        case .failed(_, let reason):
            result = nil
            outcomeReason = reason
        }
        let id = outcome.id
        // One recording, one applied outcome (third review
        // P0-02): coalesced stops can deliver the same outcome
        // twice, and a detached recording's late outcome must
        // never touch the live recording's timer or state.
        if settledRecordingIDs.contains(id) { return }
        markRecordingSettled(id)
        if let result {
            verifySavedRecording(result)
        }
        if let current = currentRecordingID, current != id {
            if let result {
                logger.record("recording_stopped",
                              fields: ["file": result.url.lastPathComponent,
                                       "video_frames": result.videoFrames,
                                       "audio_samples": result.audioSamples,
                                       "duration_seconds": result.durationSeconds,
                                       "detached": true])
                recordStatus?.stringValue =
                    "前の録画を保存しました: \(result.url.lastPathComponent)"
            } else {
                logger.record("recording_failed",
                              fields: ["reason": outcomeReason ?? "writer did not complete",
                                       "detached": true])
            }
            updateRecordUI()
            return
        }
        currentRecordingID = nil
        recordTimer?.invalidate()
        recordTimer = nil
        recordingMute = false
            self.recordingStartedAt = nil
            self.recordingPlannedEnd = nil
            if let reason = self.recordingFailureReason ?? outcomeReason {
                self.recordingFailureReason = nil
                self.logger.record("recording_failed", fields: ["reason": reason])
                self.recordStatus?.stringValue = "録画エラーで停止しました: \(reason)"
            } else if let result {
                self.logger.record("recording_stopped",
                                   fields: ["file": result.url.lastPathComponent,
                                            "video_frames": result.videoFrames,
                                            "dropped_video_frames": result.droppedVideoFrames,
                                            "audio_samples": result.audioSamples,
                                            "dropped_audio_samples": result.droppedAudioSamples,
                                            "audio_duration_seconds": result.audioDurationSeconds,
                                            "audio_span_seconds": result.audioSpanSeconds,
                                            "duration_seconds": result.durationSeconds,
                                            "audio_ok": result.audioSamples > 0])
                // Audio that ends well before the picture means the
                // track has a hole in it, even when some samples
                // arrived (review item 10). A hole in the middle is
                // invisible to that totals check, so the timeline
                // span the audio covers is compared against its own
                // length too (second review P1-10): a span longer
                // than the content by over a second means samples
                // are missing somewhere inside.
                let audioGap = result.durationSeconds > 5
                    && result.audioDurationSeconds
                        < result.durationSeconds * 0.95
                let spanGap = result.durationSeconds > 5
                    && result.audioSpanSeconds - result.audioDurationSeconds > 1.0
                if audioGap || spanGap {
                    self.logger.record("recording_audio_gap",
                                       fields: ["file": result.url.lastPathComponent,
                                                "audio_duration_seconds": result.audioDurationSeconds,
                                                "audio_span_seconds": result.audioSpanSeconds,
                                                "duration_seconds": result.durationSeconds,
                                                "dropped_audio_samples": result.droppedAudioSamples])
                }
                self.recordStatus?.stringValue =
                    result.audioSamples == 0 ?
                        "警告: 音声のない録画です: \(result.url.lastPathComponent)" :
                    (audioGap || spanGap ?
                        "保存しました（音声に欠けがあります）: \(result.url.lastPathComponent)" :
                        "保存しました: \(result.url.lastPathComponent)")
            } else {
                self.logger.record("recording_failed",
                                   fields: ["reason": "writer did not complete"])
                self.recordStatus?.stringValue = "録画の保存に失敗しました"
            }
            self.updateRecordUI()
    }

    private func startRecordTimer() {
        recordTimer?.invalidate()
        recordTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.recordTick()
        }
    }

    private func recordTick() {
        if let seconds = pendingTestSeconds, let capture = source as? CaptureSource,
           !capture.isRecording, capture.audioFlowing {
            pendingTestSeconds = nil
            beginRecording(plannedEnd: Date().addingTimeInterval(seconds))
            return
        }
        guard let capture = source as? CaptureSource, capture.isRecording else { return }
        if let end = recordingPlannedEnd, Date() >= end {
            finishRecording()
            return
        }
        updateRecordUI()
    }

    /// Verifies a saved recording from the file itself, off
    /// the critical path (fourth review 4R.1): the writer's
    /// word that it saved is not proof the MP4 is whole, so
    /// the asset's track makeup and both tracks' durations
    /// are read back and recorded. A verification failure is
    /// recorded as such — it never rewrites the save's own
    /// report, which the user may already have seen.
    private func verifySavedRecording(_ result: CaptureRecorder.Result) {
        let logger = self.logger
        Task.detached {
            do {
                let asset = AVURLAsset(url: result.url)
                let tracks = try await asset.load(.tracks)
                var videoSeconds: Double? = nil
                var audioSeconds: Double? = nil
                for track in tracks {
                    let seconds = try await track.load(.timeRange).duration.seconds
                    switch track.mediaType {
                    case .video: videoSeconds = seconds
                    case .audio: audioSeconds = seconds
                    default: break
                    }
                }
                var fields: [String: Any] = ["id": result.id.uuidString,
                                             "has_video": videoSeconds != nil,
                                             "has_audio": audioSeconds != nil]
                if let videoSeconds { fields["video_seconds"] = videoSeconds }
                if let audioSeconds { fields["audio_seconds"] = audioSeconds }
                logger?.record("recording_verified", fields: fields)
            } catch {
                logger?.record("recording_verify_failed",
                               fields: ["id": result.id.uuidString,
                                        "reason": error.localizedDescription])
            }
        }
    }

    private func updateRecordUI() {
        guard let capture = source as? CaptureSource else { return }
        if capture.isRecording {
            recordButton?.title = "■ 録画を停止"
            recordButton?.isEnabled = true
            let elapsed = recordingStartedAt.map { Date().timeIntervalSince($0) } ?? 0
            var text = "録画中 \(Self.formatDuration(elapsed))"
            if let end = recordingPlannedEnd {
                let formatter = DateFormatter()
                formatter.dateFormat = "HH:mm"
                text += "（終了予定 \(formatter.string(from: end))／残り \(Self.formatDuration(max(0, end.timeIntervalSinceNow)))）"
            }
            recordStatus?.stringValue = text
        } else if capture.isRecordingFinishing {
            // Saving state (third review NEW-05): the button
            // must not offer a new recording the recorder would
            // refuse, and the status must not fall back to
            // "not recording" while the file is still at stake.
            recordButton?.title = "保存中…"
            recordButton?.isEnabled = false
            recordStatus?.stringValue = "録画を保存しています…"
        } else {
            recordButton?.title = "● 録画開始"
            recordButton?.isEnabled = true
            if recordingStartedAt == nil,
               recordStatus?.stringValue.hasPrefix("録画中") == true {
                recordStatus?.stringValue = "未録画"
            }
        }
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    private func alignOverlay() {
        guard let preview, let overlay, !preview.isMiniaturized else { return }
        // The overlays draw at the preview's geometry wherever it sits;
        // when the preview is fully covered by other apps they used to
        // keep drawing over those apps (addendum 8, the user's photo:
        // phone plates floating over the control window and the chat
        // app, while the phone in the game showed nothing). Suppress
        // and hide them while the preview is not visible at all; the
        // occlusion delegate re-aligns when it becomes visible again,
        // and the regular show cycles draw the current content then.
        let previewVisible = preview.occlusionState.contains(.visible)
        OverlaySuppression.suppressed = !previewVisible
        guard previewVisible else {
            overlay.orderOut(nil)
            readingOverlay?.orderOut(nil)
            instructionOverlay?.orderOut(nil)
            return
        }
        let contentRect = preview.contentRect(forFrameRect: preview.frame)
        if let readingPanel, readingPanel.isVisible {
            readingPanel.align(to: contentRect)
            readingPanel.orderFrontRegardless()
        }
        if let bookReader, bookReader.isVisible {
            bookReader.align(to: contentRect)
            bookReader.orderFrontRegardless()
        }
        // Addendum 9: the frames are set whether or not the window is
        // currently shown. The shown-flag version left a hidden
        // overlay at its launch frame (the preview's centred frame on
        // the main display); when the preview later moved to the
        // second display and the overlay was shown, it drew at the
        // stale frame — plates over the chat app on the main display
        // while the game ran on the other screen (user photo,
        // 2026-12-02 (Wed)). A hidden window keeps whatever frame it
        // is given, so syncing it here means a later show() lands on
        // the preview from the first frame.
        if let readingOverlay {
            readingOverlay.setFrame(contentRect, display: true)
            if readingOverlayShown { readingOverlay.orderFrontRegardless() }
        }
        if let instructionOverlay {
            instructionOverlay.setFrame(contentRect, display: true)
            if instructionOverlayShown { instructionOverlay.orderFrontRegardless() }
        }
        overlay.setFrame(contentRect, display: true)
        overlay.orderFrontRegardless()
    }
}

// Worker and bench modes (Phase 5W-1) never start AppKit.
if let index = CommandLine.arguments.firstIndex(of: "--ocr-worker"),
   index + 1 < CommandLine.arguments.count {
    runOCRWorker(kind: CommandLine.arguments[index + 1])
}
if let index = CommandLine.arguments.firstIndex(of: "--ocr-worker-bench"),
   index + 1 < CommandLine.arguments.count {
    let count = index + 2 < CommandLine.arguments.count
        ? Int(CommandLine.arguments[index + 2]) ?? 40 : 40
    runOCRWorkerBench(videoPath: CommandLine.arguments[index + 1], frameCount: count)
}

// `--data-check [text]` (note 1025): prints what the data files gave this
// launch — few-shot pairs, rulebook, slang — and, with a text, its slang
// rewrite and the context entries it triggers. Nothing else starts.
if let index = CommandLine.arguments.firstIndex(of: "--data-check") {
    let translator = PlamoTranslator(modelURL: URL(fileURLWithPath: "/nonexistent"))
    let rules = ReadingRules.current
    print("fewshot pairs: \(PlamoTranslator.fewShotExamples.count / 2)")
    print("last pair: \(PlamoTranslator.fewShotExamples.suffix(2).compactMap { $0["content"] }.joined(separator: " => "))")
    print("rules: first person \(rules.firstPerson.count) chars, mild \(rules.mildReplacements.count), mouse \(rules.mouse.count), keys \(rules.keyNames.count)")
    if index + 1 < CommandLine.arguments.count {
        let text = CommandLine.arguments[index + 1]
        print("rewritten: \(translator.normalizeSlang(text))")
        for entry in translator.conditionalSlang(in: text) { print("context: \(entry.from) = \(entry.meaning)") }
    }
    exit(0)
}
if let index = CommandLine.arguments.firstIndex(of: "--subtitle-context-bench"),
   index + 2 < CommandLine.arguments.count {
    runSubtitleContextBench(input: CommandLine.arguments[index + 1], output: CommandLine.arguments[index + 2])
}
if let index = CommandLine.arguments.firstIndex(of: "--reading-engine-bench"),
   index + 2 < CommandLine.arguments.count {
    runReadingEngineBench(input: CommandLine.arguments[index + 1], output: CommandLine.arguments[index + 2])
}
if let index = CommandLine.arguments.firstIndex(of: "--textiness-bench"),
   index + 1 < CommandLine.arguments.count {
    let count = index + 2 < CommandLine.arguments.count
        ? Int(CommandLine.arguments[index + 2]) ?? 120 : 120
    runTextinessBench(videoPath: CommandLine.arguments[index + 1], frameCount: count)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()


/// Session-wide reading-mode translations by source text (note 0119).
/// Bounded; the oldest half is dropped when full.
///
/// Note 0213: failures are remembered too (for ten minutes) — the same
/// failing heading ("BODY COPY - ISSUE 79") was retried on every pass,
/// and a failure is the expensive case (retries and repairs) — and a
/// miss falls back to a near match (four or more words, word overlap
/// 0.8 or more) so OCR jitter on long lines reuses the translation.
final class ReadingTranslationCache {
    private struct Entry { let translation: String; let tokens: Set<String>; let storedAt: Date }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private let limit = 4000
    /// Set by store(), cleared by save(): so saveIfDue's 2 s health-tick
    /// call is a lock plus two reads on every tick that translated
    /// nothing new, not a disk write.
    private var dirty = false
    private var lastSavedAt = Date.distantPast

    /// Forgets everything (the reading prompt or engine changed, note 0746).
    func clear() {
        lock.lock(); defer { lock.unlock() }
        entries = [:]
        order = []
    }
    static let failureLifetime: TimeInterval = 600

    // MARK: - Disk persistence (addendum 62, memory/speed pass)
    //
    // In-process this cache already turns a re-read menu/label/book page
    // into a dictionary lookup (note 0119). But every self-restart
    // (addendum 54's handover exit(0), roughly every 30-47 min per
    // HANDOVER.md's session lengths) and every Vision-wedge relaunch threw
    // it away, so the same shop inventory or settings menu paid Plamo/Gemma
    // again on the other side of a restart that has nothing to do with its
    // content. Persisted under Application Support (not the repo — this is
    // runtime state, not a dictionary), keyed by the exact atmosphere/tone/
    // engine signature that already invalidates the in-memory copy via
    // clear(), so a setting change behaves the same whether or not the
    // process restarted in between.
    private struct PersistedEntry: Codable { let key: String; let translation: String; let storedAt: TimeInterval }
    private struct PersistedCache: Codable { let signature: String; let entries: [PersistedEntry] }
    /// var, not let: a test redirects this to a scratch file so it never
    /// touches the real one.
    static var persistenceURL = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/GTAOverlay/reading-cache.json")

    /// Called once at launch. A missing/corrupt file or a signature
    /// mismatch (the atmosphere, tone or engine changed since this file was
    /// written) leaves the cache empty — exactly what every process start
    /// before this addendum always did, never worse.
    func load(signature: String) {
        guard let data = FileManager.default.contents(atPath: Self.persistenceURL.path),
              let persisted = try? JSONDecoder().decode(PersistedCache.self, from: data),
              persisted.signature == signature else { return }
        lock.lock(); defer { lock.unlock() }
        for item in persisted.entries.suffix(limit) {
            entries[item.key] = Entry(translation: item.translation,
                                      tokens: Set(item.key.split(separator: " ").map(String.init)),
                                      storedAt: Date(timeIntervalSince1970: item.storedAt))
            order.append(item.key)
        }
    }

    /// Writes the cache to disk; a no-op when nothing changed since the
    /// last write. Called from the self-relaunch handover (right before its
    /// exit(0), which runs no AppKit teardown and so no later save would
    /// ever fire) and, as a backstop for a crash or a kill, from the 2 s
    /// health tick via saveIfDue.
    func save(signature: String) {
        lock.lock()
        guard dirty else { lock.unlock(); return }
        let snapshot = order.compactMap { key -> PersistedEntry? in
            guard let entry = entries[key] else { return nil }
            return PersistedEntry(key: key, translation: entry.translation,
                                  storedAt: entry.storedAt.timeIntervalSince1970)
        }
        dirty = false
        lastSavedAt = Date()
        lock.unlock()
        guard let data = try? JSONEncoder().encode(PersistedCache(signature: signature, entries: snapshot))
        else { return }
        try? data.write(to: Self.persistenceURL, options: .atomic)
    }

    /// The common case on every 2 s health tick is a lock plus a bool and a
    /// date comparison; the actual encode-and-write only happens when
    /// something is new AND at least `minInterval` has passed, so a long
    /// reading session is not paying a disk write every tick.
    func saveIfDue(signature: String, minInterval: TimeInterval = 20) {
        lock.lock()
        let due = dirty && Date().timeIntervalSince(lastSavedAt) >= minInterval
        lock.unlock()
        guard due else { return }
        save(signature: signature)
    }

    /// Case, spacing and punctuation do not split entries: OCR read one
    /// magazine line slightly differently on each pass and every variant
    /// got its own, different translation (note 0139).
    static func key(_ source: String) -> String {
        source.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// The cached translation ("" for a remembered failure), or nil.
    func value(for source: String) -> String? {
        let key = Self.key(source)
        lock.lock(); defer { lock.unlock() }
        if let entry = entries[key], usable(entry) { return entry.translation }
        let tokens = Set(key.split(separator: " ").map(String.init))
        guard tokens.count >= 4 else { return nil }
        var best: (score: Double, entry: Entry)?
        for entry in entries.values where !entry.translation.isEmpty && entry.tokens.count >= 4 {
            let score = Double(tokens.intersection(entry.tokens).count)
                / Double(tokens.union(entry.tokens).count)
            if score >= 0.8, score > (best?.score ?? 0) { best = (score, entry) }
        }
        return best?.entry.translation
    }

    private func usable(_ entry: Entry) -> Bool {
        !entry.translation.isEmpty || Date().timeIntervalSince(entry.storedAt) < Self.failureLifetime
    }

    func store(_ translation: String, for source: String) {
        let key = Self.key(source)
        let entry = Entry(translation: translation,
                          tokens: Set(key.split(separator: " ").map(String.init)),
                          storedAt: Date())
        lock.lock(); defer { lock.unlock() }
        if entries[key] == nil { order.append(key) }
        entries[key] = entry
        dirty = true
        if order.count > limit {
            for old in order.prefix(limit / 2) { entries[old] = nil }
            order.removeFirst(limit / 2)
        }
    }
}


/// Subtitle translations by normalized source (note 1035 A2): case,
/// spacing and punctuation do not make a new line. Fifteen minutes, 400
/// lines.
final class SubtitleTranslationCache {
    private let lock = NSLock()
    private var entries: [String: (translation: String, at: Date)] = [:]
    static let lifetime: TimeInterval = 900

    static func key(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }).joined(separator: " ")
    }

    func value(for text: String) -> String? {
        let key = Self.key(text)
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[key], Date().timeIntervalSince(entry.at) < Self.lifetime else { return nil }
        return entry.translation
    }

    func store(_ translation: String, for text: String) {
        let key = Self.key(text)
        guard !key.isEmpty, !translation.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        if entries.count >= 400 {
            let now = Date()
            entries = entries.filter { now.timeIntervalSince($0.value.at) < Self.lifetime }
            if entries.count >= 400, let oldest = entries.min(by: { $0.value.at < $1.value.at })?.key {
                entries[oldest] = nil
            }
        }
        entries[key] = (translation, Date())
    }
}


/// A view with its origin at the top left, for scrolled content that
/// should start at the top (note 2352 P0-1).
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
