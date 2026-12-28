// Run with: swift tools/simulate_confirm_thresholds.swift ~/Library/"Application Support"/GTAOverlay/diagnostics/session-*.jsonl
// Session logs are game-derived diagnostics and must remain outside the
// repository (see DiagnosticLogger.swift's header); this tool only reads
// them from their existing location, never copies them in.
// See docs/confirm-threshold-sim-2026-12-28.md for methodology and results.
import Foundation

// Faithful standalone copy of Sources/GTAOverlay/SubtitleChangeDetector.swift's
// decision logic (text/time/confidence path only; top/videoSize/fast-path
// metadata dropped since this harness never needs them), parameterized so
// threshold variants can be simulated offline against real diagnostic logs
// without touching the production file until numbers justify a change.
struct Thresholds {
    var totalSightingsToConfirm: Int
    var strictShortSim: Double
    var strictLongSim: Double
    var roughLineSim: Double
    var roughWordOverlap: Double
    static let baseline = Thresholds(totalSightingsToConfirm: 3, strictShortSim: 0.85,
                                      strictLongSim: 0.78, roughLineSim: 0.60, roughWordOverlap: 0.35)
}

struct Detector {
    let t: Thresholds
    private(set) var current = ""
    private var candidate = ""
    private var strongSightings = 0
    private var totalSightings = 0
    private var candidateSeenAt: TimeInterval = 0
    private var bestCandidate = ""
    private var bestConfidence: Float = -1
    private var lastSeenAt: TimeInterval = 0
    private var candidateFirstSeenAt: TimeInterval = 0
    private(set) var lastConfirmLatencyMs: Double?
    private var pendingFastPath: (text: String, confidence: Float, seenAt: TimeInterval)?

    init(_ t: Thresholds) { self.t = t }

    mutating func observe(_ rawText: String, at time: TimeInterval, confidence: Float = 1) -> String? {
        let text = Self.normalize(rawText)
        let finalizedPending = resolvePendingFastPath(nextText: text, at: time)

        if text.isEmpty {
            resetCandidate()
            if time - lastSeenAt > 2.5 { current = "" }
            return finalizedPending
        }
        let previousSeenAt = lastSeenAt
        lastSeenAt = time
        if matchesCurrent(text, current) {
            resetCandidate()
            return finalizedPending
        }
        if totalSightings > 0 && time - candidateSeenAt <= 1.0 && roughlySame(text, candidate) {
            totalSightings += 1
            if fuzzyMatch(text, candidate) { strongSightings += 1 }
            if confidence >= bestConfidence { bestConfidence = confidence; bestCandidate = text }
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
        if totalSightings == 1 && time - previousSeenAt > 0.5 && confidence >= 0.45 && isShortSpeakerLine(text) {
            pendingFastPath = (text: candidate, confidence: bestConfidence, seenAt: candidateSeenAt)
            resetCandidate()
            return finalizedPending
        }
        if strongSightings >= 2 {
            lastConfirmPath = "strong2"
            return finalizedPending ?? emitCandidate(latest: true, confirmedAt: time)
        }
        if totalSightings >= t.totalSightingsToConfirm {
            lastConfirmPath = "total\(t.totalSightingsToConfirm)"
            return finalizedPending ?? emitCandidate(latest: false, confirmedAt: time)
        }
        return finalizedPending
    }
    private(set) var lastConfirmPath: String = ""

    private mutating func resolvePendingFastPath(nextText: String, at time: TimeInterval) -> String? {
        guard let pending = pendingFastPath else { return nil }
        pendingFastPath = nil
        if !nextText.isEmpty && time - pending.seenAt <= 1.0 && roughlySame(nextText, pending.text) {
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
        lastConfirmPath = "fastpath"
        current = pending.text
        return pending.text
    }

    mutating func flush() -> String? {
        guard let pending = pendingFastPath else { return nil }
        pendingFastPath = nil
        current = pending.text
        return pending.text
    }

    private mutating func resetCandidate() {
        candidate = ""; strongSightings = 0; totalSightings = 0; bestCandidate = ""; bestConfidence = -1
    }

    private mutating func emitCandidate(latest: Bool, confirmedAt: TimeInterval) -> String {
        current = latest ? candidate : bestCandidate
        lastConfirmLatencyMs = (confirmedAt - candidateFirstSeenAt) * 1_000
        resetCandidate()
        return current
    }

    static func normalize(_ rawText: String) -> String {
        rawText.components(separatedBy: .newlines)
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private func comparisonKey(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter {
            CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789").contains($0)
                || (0x3040...0x30FF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value)
        })
    }

    private func similarity(_ a: String, _ b: String) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        if a == b { return 1 }
        return 1 - Double(Self.editDistance(Array(a), Array(b))) / Double(max(a.count, b.count))
    }

    private func sameCaption(_ a: String, _ b: String) -> Bool {
        similarity(a, b) >= (min(a.count, b.count) < 12 ? t.strictShortSim : t.strictLongSim)
    }

    private func wordSet(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    private func longestLine(_ text: String) -> String {
        text.components(separatedBy: "\n").max(by: { $0.count < $1.count }) ?? text
    }

    private func fuzzyMatch(_ a: String, _ b: String) -> Bool {
        if sameCaption(comparisonKey(a), comparisonKey(b)) { return true }
        if sameCaption(comparisonKey(longestLine(a)), comparisonKey(longestLine(b))) { return true }
        let wa = wordSet(a), wb = wordSet(b)
        guard min(wa.count, wb.count) >= 4 else { return false }
        return Double(wa.intersection(wb).count) / Double(wa.union(wb).count) >= 0.55
    }

    private func roughlySame(_ a: String, _ b: String) -> Bool {
        if fuzzyMatch(a, b) { return true }
        if similarity(comparisonKey(longestLine(a)), comparisonKey(longestLine(b))) >= t.roughLineSim { return true }
        let wa = wordSet(a), wb = wordSet(b)
        guard min(wa.count, wb.count) >= 4 else { return false }
        return Double(wa.intersection(wb).count) / Double(wa.union(wb).count) >= t.roughWordOverlap
    }

    private func matchesCurrent(_ incoming: String, _ existing: String) -> Bool {
        guard !existing.isEmpty else { return false }
        let incomingLines = incoming.components(separatedBy: "\n")
        let existingLines = existing.components(separatedBy: "\n")
        if incomingLines.count >= 2 {
            for line in incomingLines {
                if !existingLines.contains(where: { fuzzyMatch(line, $0) }) { return false }
            }
        }
        if incomingLines.count > existingLines.count { return false }
        if incomingLines.count < existingLines.count {
            return fuzzyMatch(incomingLines.joined(separator: "\n"),
                               existingLines.prefix(incomingLines.count).joined(separator: "\n"))
        }
        return fuzzyMatch(incoming, existing)
    }

    private func isShortSpeakerLine(_ text: String) -> Bool {
        guard !text.contains("\n"), text.count <= 30 else { return false }
        return text.range(of: "^[A-Za-z][A-Za-z0-9 '-]{1,25}: +[A-Za-z][A-Za-z0-9 ',.!?-]{1,20}$",
                           options: .regularExpression) != nil
    }

    static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        var row = Array(0...b.count)
        for (i, left) in a.enumerated() {
            var next = [i + 1] + Array(repeating: 0, count: b.count)
            for (j, right) in b.enumerated() {
                next[j + 1] = min(row[j + 1] + 1, next[j] + 1, row[j] + (left == right ? 0 : 1))
            }
            row = next
        }
        return row[b.count]
    }

    // public access for harness fuzzy comparisons across runs
    func isFuzzyMatch(_ a: String, _ b: String) -> Bool { fuzzyMatch(a, b) }
}

struct Frame { let text: String; let seconds: Double; let confidence: Float }

func loadFrames(_ path: String) -> [Frame] {
    guard let content = try? String(contentsOfFile: path, encoding: .utf8) else {
        print("ERROR: cannot read \(path)"); return []
    }
    var frames: [Frame] = []
    for line in content.split(separator: "\n") {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["phase"] as? String == "ocr_frame",
              let text = obj["text"] as? String,
              let seconds = obj["video_seconds"] as? Double else { continue }
        let confidence = (obj["confidence"] as? Double).map(Float.init) ?? 1
        frames.append(Frame(text: text, seconds: seconds, confidence: confidence))
    }
    return frames
}

struct Confirm { let t: Double; let text: String; let latencyMs: Double; let path: String }

func run(_ frames: [Frame], thresholds: Thresholds) -> [Confirm] {
    var d = Detector(thresholds)
    var out: [Confirm] = []
    for f in frames {
        if let changed = d.observe(f.text, at: f.seconds, confidence: f.confidence) {
            out.append(Confirm(t: f.seconds, text: changed, latencyMs: d.lastConfirmLatencyMs ?? 0, path: d.lastConfirmPath))
        }
    }
    if let flushed = d.flush() {
        out.append(Confirm(t: frames.last?.seconds ?? 0, text: flushed, latencyMs: d.lastConfirmLatencyMs ?? 0, path: "flush"))
    }
    return out
}

func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return .nan }
    let sorted = values.sorted()
    let idx = min(sorted.count - 1, Int(Double(sorted.count - 1) * p))
    return sorted[idx]
}

// Align baseline/variant confirm sequences by nearest fuzzy-matching text
// within a 6s window, in order, to classify each variant confirmation as
// "matched" (consistent with what baseline eventually confirmed for the
// same caption -> latency comparison is meaningful), "false" (text differs
// from a nearby baseline confirmation -> premature/incorrect lock-in), or
// "extra" (no baseline confirmation nearby at all -> a catch baseline missed,
// not evidence of wrongness). Symmetric pass also finds baseline entries
// with no variant match at all ("lost").
func classify(baseline: [Confirm], variant: [Confirm], refDetector: Detector) -> (matchedDeltaMs: [Double], falseCount: Int, extraCount: Int, lostCount: Int, total3DeltaMs: [Double]) {
    var matchedDeltas: [Double] = []
    var total3Deltas: [Double] = []
    var falseCount = 0
    var extraCount = 0
    var usedBaseline = Set<Int>()
    var usedVariant = Set<Int>()

    // First pass: direct matches within window, greedy nearest-time.
    for (vi, v) in variant.enumerated() {
        var bestJ = -1
        var bestDt = Double.greatestFiniteMagnitude
        for (bi, b) in baseline.enumerated() {
            guard !usedBaseline.contains(bi) else { continue }
            let dt = abs(b.t - v.t)
            guard dt <= 6.0 else { continue }
            if refDetector.isFuzzyMatch(b.text, v.text), dt < bestDt {
                bestDt = dt; bestJ = bi
            }
        }
        if bestJ >= 0 {
            usedBaseline.insert(bestJ)
            usedVariant.insert(vi)
            let delta = baseline[bestJ].latencyMs - v.latencyMs
            matchedDeltas.append(delta)
            if baseline[bestJ].path == "total3" { total3Deltas.append(delta) }
        }
    }
    // Second pass: unmatched variant entries - false if a differing baseline
    // confirmation exists nearby, extra otherwise.
    for (vi, v) in variant.enumerated() where !usedVariant.contains(vi) {
        let nearbyDifferent = baseline.enumerated().contains { (bi, b) in
            abs(b.t - v.t) <= 6.0 && !refDetector.isFuzzyMatch(b.text, v.text)
        }
        if nearbyDifferent { falseCount += 1 } else { extraCount += 1 }
    }
    let lostCount = baseline.indices.filter { !usedBaseline.contains($0) }.count
    return (matchedDeltas, falseCount, extraCount, lostCount, total3Deltas)
}

// MARK: - main

let args = CommandLine.arguments
guard args.count >= 2 else {
    print("usage: sim <session.jsonl> [session2.jsonl ...]"); exit(1)
}

for path in args.dropFirst() {
    let frames = loadFrames(path)
    print("=== \(path) : \(frames.count) ocr_frame records ===")
    let baseline = run(frames, thresholds: .baseline)
    let baseLatencies = baseline.map { $0.latencyMs }
    print("baseline: confirms=\(baseline.count) median=\(percentile(baseLatencies, 0.5))ms p90=\(percentile(baseLatencies, 0.9))ms")
    let pathCounts = Dictionary(grouping: baseline, by: { $0.path }).mapValues { $0.count }
    print("baseline confirm paths: \(pathCounts)")
    for path in Set(baseline.map { $0.path }) {
        let lat = baseline.filter { $0.path == path }.map { $0.latencyMs }
        print("  path=\(path) median=\(percentile(lat, 0.5))ms p90=\(percentile(lat, 0.9))ms n=\(lat.count)")
    }

    let variants: [(String, Thresholds)] = [
        ("total3->2", Thresholds(totalSightingsToConfirm: 2, strictShortSim: 0.85, strictLongSim: 0.78, roughLineSim: 0.60, roughWordOverlap: 0.35)),
        ("roughLineSim 0.60->0.50", Thresholds(totalSightingsToConfirm: 3, strictShortSim: 0.85, strictLongSim: 0.78, roughLineSim: 0.50, roughWordOverlap: 0.35)),
        ("roughWordOverlap 0.35->0.25", Thresholds(totalSightingsToConfirm: 3, strictShortSim: 0.85, strictLongSim: 0.78, roughLineSim: 0.60, roughWordOverlap: 0.25)),
        ("roughLineSim 0.60->0.70 (stricter)", Thresholds(totalSightingsToConfirm: 3, strictShortSim: 0.85, strictLongSim: 0.78, roughLineSim: 0.70, roughWordOverlap: 0.35)),
    ]
    let ref = Detector(.baseline)
    for (name, th) in variants {
        let v = run(frames, thresholds: th)
        let result = classify(baseline: baseline, variant: v, refDetector: ref)
        let deltas = result.matchedDeltaMs
        let medianDelta = percentile(deltas, 0.5)
        let p90Delta = percentile(deltas, 0.9)
        let t3 = result.total3DeltaMs
        print("[\(name)] confirms=\(v.count) matched=\(deltas.count) medianSpeedupMs=\(medianDelta) p90SpeedupMs=\(p90Delta) false=\(result.falseCount) extra=\(result.extraCount) lost=\(result.lostCount) | total3-subset: n=\(t3.count) medianSpeedupMs=\(percentile(t3,0.5)) p90SpeedupMs=\(percentile(t3,0.9))")
    }
}
