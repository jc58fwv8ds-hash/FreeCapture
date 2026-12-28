import Foundation
import CoreGraphics

/// Treats a complete visible subtitle block as one translation unit.
/// OCR often changes a few characters between frames, so a new block must
/// be confirmed before it is sent for translation: either two closely
/// matching sightings, or three rough sightings of what is evidently the
/// same caption (heavy OCR noise can keep every pair below the strict
/// threshold while the caption sits on screen for seconds).
struct SubtitleChangeDetector {
    private(set) var current = ""
    private var currentKey = ""
    private var candidate = ""
    private var strongSightings = 0
    private var totalSightings = 0
    private var candidateSeenAt: TimeInterval = 0
    private var bestCandidate = ""
    private var bestConfidence: Float = -1
    private var lastSeenAt: TimeInterval = 0

    // Timestamp of the first sighting that grew into the block most
    // recently confirmed (observe()'s caller never had this: frameAge
    // on the detected/displayed logs only covers the single confirming
    // OCR frame, not the sightings spent accumulating confidence before
    // it). Speed-budget accounting (2026-12-28) found this pre-confirm
    // window structurally unmeasured end to end, so it is surfaced here
    // for whoever next wires main.swift's `detected` log line, the same
    // way flushWithMetadata() surfaced flush()'s metadata.
    private var candidateFirstSeenAt: TimeInterval = 0

    /// Milliseconds from the first sighting of the just-confirmed block
    /// to the observe() call that confirmed it (strong2/total3 path or
    /// fast-path lookahead). nil until a block has been confirmed at
    /// least once, and unchanged by an EOF `flush()`/`flushWithMetadata()`
    /// (no "now" to measure against there).
    private(set) var lastConfirmLatencyMs: Double?

    // A one-off short speaker line (the "fast path") is no longer emitted
    // on its single sighting. It is held here for exactly one more
    // observe() call, which acts as a one-frame lookahead: if the next
    // frame shows the same caption still evolving, the held text folds
    // back into ordinary multi-sighting evidence instead of being
    // confirmed on a possibly-incomplete OCR snapshot; otherwise it is
    // finalized then, one frame later than the old immediate emit.
    private var pendingFastPath: (text: String, confidence: Float, seenAt: TimeInterval,
                                   top: CGFloat?, videoSize: CGSize?)?

    /// Metadata a flushed fast-path candidate carries alongside its text,
    /// mirroring what a TranslationJob/corpus entry needs (OCRResult.top,
    /// OCRResult.videoSize). `top`/`videoSize` are nil when the caller
    /// (e.g. existing tests, or an `observe` call that omits them) never
    /// supplied them for that sighting.
    struct FlushedCandidate: Equatable {
        let text: String
        let confidence: Float
        let top: CGFloat?
        let videoSize: CGSize?
    }

    mutating func observe(_ rawText: String, at time: TimeInterval,
                          confidence: Float = 1,
                          top: CGFloat? = nil, videoSize: CGSize? = nil) -> String? {
        let text = Self.normalize(rawText)
        let finalizedPending = resolvePendingFastPath(nextText: text, at: time)

        if text.isEmpty {
            resetCandidate()
            if time - lastSeenAt > 2.5 {
                current = ""
                currentKey = ""
            }
            return finalizedPending
        }

        let previousSeenAt = lastSeenAt
        lastSeenAt = time
        if Self.matchesCurrent(text, current) {
            resetCandidate()
            return finalizedPending
        }
        if totalSightings > 0 && time - candidateSeenAt <= 1.0 &&
            Self.roughlySame(text, candidate) {
            totalSightings += 1
            if Self.fuzzyMatch(text, candidate) { strongSightings += 1 }
            if confidence >= bestConfidence {
                bestConfidence = confidence
                bestCandidate = text
            }
            candidate = text
        } else {
            candidate = text
            strongSightings = 1
            totalSightings = 1
            bestCandidate = text
            bestConfidence = confidence
            candidateFirstSeenAt = time
        }
        candidateSeenAt = time
        if totalSightings == 1 && time - previousSeenAt > 0.5 &&
            confidence >= 0.45 && Self.isShortSpeakerLine(text) {
            pendingFastPath = (text: candidate, confidence: bestConfidence, seenAt: candidateSeenAt,
                               top: top, videoSize: videoSize)
            resetCandidate()
            return finalizedPending
        }
        if strongSightings >= 2 {
            return finalizedPending ?? emitCandidate(latest: true, confirmedAt: time)
        }
        if totalSightings >= 3 {
            return finalizedPending ?? emitCandidate(latest: false, confirmedAt: time)
        }
        return finalizedPending
    }

    /// Resolves a held fast-path candidate against the next incoming
    /// frame. A frame that is empty, arrives more than 1.0s later (the
    /// same staleness window used for ordinary candidate accumulation),
    /// or simply isn't a rough match for the held text means the held
    /// line never extended, so it is finalized (returned) now. A frame
    /// that roughly matches within that window is folded back into the
    /// ordinary candidate/sighting state so the existing multi-sighting
    /// logic decides when it is actually confirmed.
    private mutating func resolvePendingFastPath(nextText: String, at time: TimeInterval) -> String? {
        guard let pending = pendingFastPath else { return nil }
        pendingFastPath = nil
        if !nextText.isEmpty && time - pending.seenAt <= 1.0 &&
            Self.roughlySame(nextText, pending.text) {
            candidate = pending.text
            strongSightings = 1
            totalSightings = 1
            bestCandidate = pending.text
            bestConfidence = pending.confidence
            candidateSeenAt = pending.seenAt
            candidateFirstSeenAt = pending.seenAt
            return nil
        }
        lastConfirmLatencyMs = (time - pending.seenAt) * 1_000
        return finalizePendingFastPath(pending)
    }

    /// Finalizes a held fast-path candidate as the current on-screen block
    /// and returns its text for emission. Shared by resolvePendingFastPath
    /// (confirmation via the next frame) and flush (confirmation via
    /// end-of-input), so both go through the same current/currentKey update.
    private mutating func finalizePendingFastPath(
        _ pending: (text: String, confidence: Float, seenAt: TimeInterval,
                    top: CGFloat?, videoSize: CGSize?)
    ) -> String {
        current = pending.text
        currentKey = Self.comparisonKey(current)
        return pending.text
    }

    /// Finalizes a still-held fast-path candidate at end of input (EOF or
    /// stop), so a one-off short speaker line captured on the final frame
    /// is not silently discarded. Returns nil if nothing is pending.
    /// Text-only for callers that don't need metadata; see
    /// `flushWithMetadata()` for the version that also returns the
    /// confidence/top/videoSize needed to build a TranslationJob.
    @discardableResult
    mutating func flush() -> String? {
        guard let pending = pendingFastPath else { return nil }
        pendingFastPath = nil
        return finalizePendingFastPath(pending)
    }

    /// Same finalization as `flush()`, but returns the fast-path
    /// candidate's confidence/top/videoSize alongside its text, so a
    /// caller (main.swift, not wired yet) can build a TranslationJob
    /// from an EOF/stop flush instead of only logging the text.
    mutating func flushWithMetadata() -> FlushedCandidate? {
        guard let pending = pendingFastPath else { return nil }
        pendingFastPath = nil
        let text = finalizePendingFastPath(pending)
        return FlushedCandidate(text: text, confidence: pending.confidence,
                                top: pending.top, videoSize: pending.videoSize)
    }

    private mutating func resetCandidate() {
        candidate = ""
        strongSightings = 0
        totalSightings = 0
        bestCandidate = ""
        bestConfidence = -1
    }

    private mutating func emitCandidate(latest: Bool, confirmedAt: TimeInterval) -> String {
        current = latest ? candidate : bestCandidate
        currentKey = Self.comparisonKey(current)
        lastConfirmLatencyMs = (confirmedAt - candidateFirstSeenAt) * 1_000
        resetCandidate()
        return current
    }

    static func normalize(_ rawText: String) -> String {
        rawText
            .components(separatedBy: .newlines)
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static func comparisonKey(_ text: String) -> String {
        // Japanese characters are kept as well: collection mode feeds
        // Japanese subtitles through this same detector, and a key that
        // dropped them would be empty, so no sighting could ever match
        // and no block would ever be confirmed.
        String(text.lowercased().unicodeScalars.filter {
            CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789").contains($0)
                || (0x3040...0x30FF).contains($0.value)
                || (0x4E00...0x9FFF).contains($0.value)
        })
    }

    private static func similarity(_ a: String, _ b: String) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        if a == b { return 1 }
        return 1 - Double(editDistance(Array(a), Array(b))) / Double(max(a.count, b.count))
    }

    private static func sameCaption(_ a: String, _ b: String) -> Bool {
        similarity(a, b) >= (min(a.count, b.count) < 12 ? 0.85 : 0.78)
    }

    private static func wordSet(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    private static func longestLine(_ text: String) -> String {
        text.components(separatedBy: "\n").max(by: { $0.count < $1.count }) ?? text
    }

    /// Strict-ish sameness: whole-block similarity, a shared longest line,
    /// or substantial word overlap.
    private static func fuzzyMatch(_ a: String, _ b: String) -> Bool {
        if sameCaption(comparisonKey(a), comparisonKey(b)) { return true }
        if sameCaption(comparisonKey(longestLine(a)), comparisonKey(longestLine(b))) { return true }
        let wa = wordSet(a), wb = wordSet(b)
        guard min(wa.count, wb.count) >= 4 else { return false }
        return Double(wa.intersection(wb).count) / Double(wa.union(wb).count) >= 0.55
    }

    /// Loose sameness for accumulating evidence across noisy frames: the
    /// longest lines are recognizably the same sentence, or a third of the
    /// words agree.
    private static func roughlySame(_ a: String, _ b: String) -> Bool {
        if fuzzyMatch(a, b) { return true }
        if similarity(comparisonKey(longestLine(a)), comparisonKey(longestLine(b))) >= 0.60 { return true }
        let wa = wordSet(a), wb = wordSet(b)
        guard min(wa.count, wb.count) >= 4 else { return false }
        return Double(wa.intersection(wb).count) / Double(wa.union(wb).count) >= 0.35
    }

    private static func matchesCurrent(_ incoming: String, _ existing: String) -> Bool {
        guard !existing.isEmpty else { return false }
        let incomingLines = incoming.components(separatedBy: "\n")
        let existingLines = existing.components(separatedBy: "\n")
        // Conservative change rule (review item 41): in a block of
        // two or more lines, a line that fuzzy-matches NONE of the
        // current block's lines is new content, even when the rest
        // of the block matches — the whole-block comparison could
        // absorb a fully changed line and the new caption was
        // never emitted.
        if incomingLines.count >= 2 {
            for line in incomingLines {
                if !existingLines.contains(where: { fuzzyMatch(line, $0) }) {
                    return false
                }
            }
        }
        if incomingLines.count > existingLines.count { return false }
        if incomingLines.count < existingLines.count {
            return fuzzyMatch(incomingLines.joined(separator: "\n"),
                              existingLines.prefix(incomingLines.count).joined(separator: "\n"))
        }
        return fuzzyMatch(incoming, existing)
    }

    private static func isShortSpeakerLine(_ text: String) -> Bool {
        guard !text.contains("\n"), text.count <= 30 else { return false }
        return text.range(of: "^[A-Za-z][A-Za-z0-9 '-]{1,25}: +[A-Za-z][A-Za-z0-9 ',.!?-]{1,20}$",
                          options: .regularExpression) != nil
    }

    private static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        var row = Array(0...b.count)
        for (i, left) in a.enumerated() {
            var next = [i + 1] + Array(repeating: 0, count: b.count)
            for (j, right) in b.enumerated() {
                next[j + 1] = min(row[j + 1] + 1, next[j] + 1,
                                  row[j] + (left == right ? 0 : 1))
            }
            row = next
        }
        return row[b.count]
    }
}
