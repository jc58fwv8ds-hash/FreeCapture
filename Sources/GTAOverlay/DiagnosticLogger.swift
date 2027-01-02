import Foundation

/// Diagnostic text is game-derived and is written only outside the checkout.
///
/// Writes are serialized on a dedicated queue (review item 14): record()
/// used to write to one FileHandle directly from the main, capture,
/// audio, recorder and translation threads with no ordering guarantee,
/// and the per-record synchronize() could stall whichever thread called
/// it — including the capture pipeline. Callers now only serialize and
/// enqueue; flush() blocks until the queue has drained.
///
/// Backlog and durability (fourth review 4R.1): the queue used to be
/// unbounded and every record paid a synchronize(). The backlog is
/// now capped — past the limit, low-priority records are dropped and
/// counted (logger_dropped reports the running total) instead of
/// piling up behind a stalled disk, while critical phases (the
/// recording lifecycle, failures, the self-relaunch) are never
/// dropped. synchronize() is batched — at most once a second or
/// every 64 records — except critical records, which synchronize
/// immediately. close() ends logging in order: stop accepting,
/// drain, synchronize, close.
final class DiagnosticLogger {
    let url: URL
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "local.gtaoverlay.diagnostics")

    private let stateLock = NSLock()
    private var queuedRecords = 0
    private var droppedRecords = 0
    private var closed = false
    private var handleClosed = false
    // Sync-batching state, confined to the write queue.
    private var recordsSinceSync = 0
    private var lastSyncAt = Date.distantPast

    private static let backlogLimit = 2048

    /// Phases whose loss would blind exactly the investigations
    /// the log exists for: the recording lifecycle, every
    /// failure, the self-relaunch, and the drop reports
    /// themselves.
    private static func isCritical(_ phase: String) -> Bool {
        phase.hasPrefix("recording_") || phase.hasSuffix("_failed")
            || phase == "app_self_relaunch" || phase == "logger_dropped"
    }

    /// Dedicated to the startup sweep, separate from the per-record
    /// write `queue`: the two never need to serialize against each
    /// other, and a sweep (summarizeBeforeRemoval's full-file reads)
    /// must never queue behind, or block, this session's own writes.
    private static let sweepQueue = DispatchQueue(label: "local.gtaoverlay.diagnostics.sweep", qos: .utility)

    private static func defaultDirectory() -> URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/GTAOverlay/diagnostics", isDirectory: true)
    }

    /// `sweepCompletion` exists only for tests to wait on the
    /// background sweep deterministically; production callers never
    /// pass one.
    convenience init(sweepCompletion: (() -> Void)? = nil) throws {
        try self.init(directory: Self.defaultDirectory(), sweepCompletion: sweepCompletion)
    }

    /// Startup used to sweep old sessions (summarizeBeforeRemoval's
    /// full `Data(contentsOf:)` read of every doomed file) before
    /// this session's own file even existed, synchronously, on
    /// main.swift's applicationDidFinishLaunching main-thread call
    /// (performance_optimization_pass addendum 85 measured ~0.84s
    /// per ~24.8MB doomed file this way). Nothing downstream of
    /// `logger = try DiagnosticLogger()` in applicationDidFinishLaunching
    /// reads session-summaries.jsonl or the diagnostics directory —
    /// it only needs `logger.url`/`logger` to exist — so this
    /// session's own file is now created first (fast: directory
    /// create + empty-file create) and the sweep of OLD sessions runs
    /// after, off the main thread. The new file is always the newest
    /// by mtime, so the sweep (sorted newest-first, keeps the first
    /// 20) never considers evicting it.
    init(directory: URL, sweepCompletion: (() -> Void)? = nil) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("session-\(UUID().uuidString).jsonl")
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: url)
        Self.sweepQueue.async {
            Self.sweepOldSessions(in: directory)
            sweepCompletion?()
        }
    }

    deinit {
        stateLock.lock()
        let shouldClose = !handleClosed
        handleClosed = true
        stateLock.unlock()
        if shouldClose { try? handle.close() }
    }

    /// Session logs are diagnostics, not user data: without a
    /// sweep they accumulated forever (27 files / 16 MB after one
    /// heavy day, and every frame's OCR text is in them). At
    /// startup, before this session's own file exists, keep the
    /// newest 20 sessions and drop anything older than 7 days.
    ///
    /// Before a session is actually removed, and only if it has
    /// enough `ocr_frame` records to be real capture data rather
    /// than a short-lived stub (an instant test-run restart, a
    /// window opened and closed within the same second), its
    /// `ocr_ms`/`confirm_latency_ms` distributions are folded into
    /// a tiny rolling summary file first (`summarizeBeforeRemoval`
    /// -> `appendSummary`), so repeated restarts under the
    /// 20-session cap don't keep erasing the only numbers a speed
    /// pass can measure against (see performance_optimization_pass
    /// addendum 84). The summary file has its own bounded cap —
    /// see `summaryLimit` — so this doesn't reintroduce unbounded
    /// retention through a side door.
    static func sweepOldSessions(in directory: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return }
        let dated = entries
            .filter { $0.lastPathComponent.hasPrefix("session-")
                && $0.pathExtension == "jsonl"
                // session-summaries.jsonl also starts with "session-"
                // and ends in .jsonl, so without this exclusion it's
                // swept as if it were a dated session file: it can
                // consume one of the 20 retention slots, or be wiped
                // outright by the 7-day cutoff, erasing the whole
                // rolling summary ring buffer it's meant to survive in.
                && $0.lastPathComponent != summaryFileName }
            .map { url -> (URL, Date) in
                let date = (try? url.resourceValues(
                    forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return (url, date)
            }
            .sorted { $0.1 > $1.1 }
        let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        for (index, entry) in dated.enumerated() {
            if index >= 20 || entry.1 < cutoff {
                summarizeBeforeRemoval(entry.0, in: directory)
                try? fm.removeItem(at: entry.0)
            }
        }
    }

    /// Minimum `ocr_frame` count for a doomed session to be worth
    /// summarizing. Below this, it's a stub (no real capture ran)
    /// and is just dropped as before — summarizing it would only
    /// pad the summary file with zero-sample noise.
    static let minFramesForSummary = 50

    /// How many summaries the rolling file keeps, oldest dropped
    /// first. Each entry is a handful of numbers (no OCR text, no
    /// frame content), so even at the cap this is a few KB total —
    /// an explicit, small, constant disk ceiling, not a growing log.
    static let summaryLimit = 200

    static func summarizeBeforeRemoval(_ sessionURL: URL, in directory: URL) {
        guard let data = try? Data(contentsOf: sessionURL),
              let text = String(data: data, encoding: .utf8) else { return }
        var ocrMs: [Double] = []
        var confirmMs: [Double] = []
        for line in text.split(separator: "\n") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)),
                  let record = object as? [String: Any],
                  let phase = record["phase"] as? String else { continue }
            if phase == "ocr_frame" {
                if let ms = record["ocr_ms"] as? Double { ocrMs.append(ms) }
            } else if phase == "detected" {
                if let ms = record["confirm_latency_ms"] as? Double { confirmMs.append(ms) }
            }
        }
        guard ocrMs.count >= minFramesForSummary else { return }
        let summary: [String: Any] = [
            "session": sessionURL.deletingPathExtension().lastPathComponent,
            "summarized_at": Date().ISO8601Format(),
            "ocr_frame_count": ocrMs.count,
            "ocr_ms": percentiles(ocrMs),
            "confirm_latency_ms": confirmMs.isEmpty ? NSNull() : percentiles(confirmMs)
        ]
        appendSummary(summary, in: directory)
    }

    static func percentiles(_ samples: [Double]) -> [String: Double] {
        let sorted = samples.sorted()
        func at(_ p: Double) -> Double {
            sorted[Int((Double(sorted.count - 1) * p).rounded())]
        }
        return ["p50": at(0.5), "p90": at(0.9), "p95": at(0.95), "max": sorted[sorted.count - 1]]
    }

    static let summaryFileName = "session-summaries.jsonl"

    /// Appends one summary line, then trims to `summaryLimit`
    /// newest entries — a fixed-size ring buffer on disk, parsed
    /// and rewritten here since JSONL has no in-place truncation.
    static func appendSummary(_ summary: [String: Any], in directory: URL) {
        guard let data = try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]) else { return }
        let url = directory.appendingPathComponent(summaryFileName)
        var lines: [String] = []
        if let existing = try? String(contentsOf: url, encoding: .utf8) {
            lines = existing.split(separator: "\n").map(String.init)
        }
        lines.append(String(data: data, encoding: .utf8)!)
        if lines.count > summaryLimit {
            lines.removeFirst(lines.count - summaryLimit)
        }
        try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    func record(_ phase: String, id: Int? = nil, seconds: TimeInterval? = nil,
                fields: [String: Any] = [:]) {
        var value: [String: Any] = ["phase": phase, "at": Date().ISO8601Format()]
        if let id { value["id"] = id }
        if let seconds { value["video_seconds"] = seconds }
        for (key, field) in fields { value[key] = field }
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        } catch {
            fputs("Diagnostic log write failed: \(error.localizedDescription)\n", stderr)
            return
        }
        let critical = Self.isCritical(phase)
        stateLock.lock()
        if closed {
            stateLock.unlock()
            return
        }
        if !critical && queuedRecords >= Self.backlogLimit {
            droppedRecords += 1
            let total = droppedRecords
            stateLock.unlock()
            // Periodic, not per-drop: one report per hundred.
            if total % 100 == 1 {
                record("logger_dropped", fields: ["dropped_total": total])
            }
            return
        }
        queuedRecords += 1
        stateLock.unlock()
        queue.async { [self, handle] in
            defer {
                stateLock.lock()
                queuedRecords -= 1
                stateLock.unlock()
            }
            do {
                try handle.write(contentsOf: data + Data([0x0A]))
                recordsSinceSync += 1
                let now = Date()
                if critical || recordsSinceSync >= 64
                    || now.timeIntervalSince(lastSyncAt) >= 1 {
                    try handle.synchronize()
                    recordsSinceSync = 0
                    lastSyncAt = now
                }
            } catch {
                fputs("Diagnostic log write failed: \(error.localizedDescription)\n", stderr)
            }
        }
    }

    /// Waits until every queued record has been written and the
    /// file synchronized, without ending logging. Called on the
    /// paths that need the tail of the log durable right now
    /// (the self-relaunch records itself before handing over).
    func flush() {
        queue.sync {
            try? handle.synchronize()
            recordsSinceSync = 0
            lastSyncAt = Date()
        }
    }

    /// Ends logging in order (fourth review 4R.1): stop
    /// accepting records, drain the queue, synchronize, close
    /// the file. Idempotent — deinit still closes a logger that
    /// was never closed explicitly.
    func close() {
        stateLock.lock()
        if closed {
            stateLock.unlock()
            return
        }
        closed = true
        stateLock.unlock()
        queue.sync {
            try? handle.synchronize()
            stateLock.lock()
            if !handleClosed {
                handleClosed = true
                try? handle.close()
            }
            stateLock.unlock()
        }
    }
}
