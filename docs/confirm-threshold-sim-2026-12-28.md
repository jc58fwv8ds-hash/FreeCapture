# Confirm-threshold simulation (2026-12-28)

## Purpose

Speed audit (standing 5x/10x directive) identified the dominant subtitle-latency
interval as candidate-first-sighting → confirm ("accumulation wait"), median
+266.3ms. This records whether loosening the confirm thresholds in
`Sources/GTAOverlay/SubtitleChangeDetector.swift` can cut that wait, measured
against real diagnostic logs rather than synthetic traces, before touching
any production code.

## Current thresholds (file:line, unchanged)

- Confirm fires on either: `strongSightings >= 2` (fuzzy match) or
  `totalSightings >= 3` (rough match) — `SubtitleChangeDetector.swift:106-111`.
- Fuzzy/strict similarity: `sameCaption` — whole- or longest-line similarity
  ≥ 0.85 (short, <12 chars) / 0.78 (long), or ≥55% word-overlap —
  `SubtitleChangeDetector.swift:221-223, 235-241`.
- Rough similarity (evidence accumulation only): longest-line similarity
  ≥ 0.60, or ≥35% word-overlap — `SubtitleChangeDetector.swift:246-252`.
- Candidate staleness window for both: 1.0s gap cutoff —
  `SubtitleChangeDetector.swift:81, 126`.

## Replay data

No session-*.jsonl in `~/Library/Application Support/GTAOverlay/diagnostics/`
reaches the previously-cited 67,978-frame replay; `DiagnosticLogger.swift:72-93`
prunes to the newest 20 sessions / 7 days at every launch, so that earlier
session was almost certainly rotated out since. Current directory holds three
large real sessions (`ocr_frame` counts: 24,327 / 17,436 / 14,752 — 56,515
combined, 64,372 across every session file present), used below instead of a
synthetic trace, per `Tests/GTAOverlayTests/DetectionReplayTests.swift`'s own
replay mechanism (`GTA_REPLAY_LOG`).

## Method

`tools/simulate_confirm_thresholds.swift` is a faithful standalone copy of the
detector's decision logic (text/time/confidence only), parameterized on the
five threshold values above. It replays each real session once per variant,
using the detector's own `lastConfirmLatencyMs` for timing, then aligns each
variant's confirm sequence against the baseline (threshold=current) sequence
by nearest-time fuzzy-text match (±6s window):

- **matched**: variant confirm has a baseline counterpart with the same text
  → latency delta (baseline − variant) is a genuine speedup/slowdown.
- **false**: variant confirm has no baseline counterpart, but a *different*
  baseline confirm exists nearby → the lowered threshold locked in wrong/
  incomplete text that the baseline's extra sighting(s) would have corrected.
- **extra**: variant confirm with nothing nearby in baseline at all → a catch
  baseline missed, not evidence of wrongness.
- **lost**: baseline confirm with no variant counterpart anywhere → the
  variant dropped a caption baseline would have shown.

Run: `swift tools/simulate_confirm_thresholds.swift <session1.jsonl> <session2.jsonl> <session3.jsonl>`

## Results (3 real sessions, 492/409/686 baseline confirms respectively)

Baseline confirm-path breakdown (session 1 shown; other two sessions match
within noise): `strong2`=461 (94%, median 266.9ms), `total3`=23 (4.7%, median
533.9ms — ~2x strong2, as expected for one extra required sighting),
`fastpath`=8 (1.6%, median 265.8ms).

| Variant | Overall median speedup | false | extra | lost | total3-subset median speedup |
|---|---|---|---|---|---|
| totalSightings 3→2 | 0.0ms | 17–48 | 8–10 | 1–13 | 266.5–266.8ms (n=1–12) |
| roughLineSim 0.60→0.50 | 0.0ms | 0–4 | 0–3 | 0–1 | 0.0ms |
| roughWordOverlap 0.35→0.25 | 0.0ms | 0 | 0 | 0 | 0.0ms |
| roughLineSim 0.60→0.70 (stricter) | 0.0ms | 0–1 | 0 | 2–9 | 0.0ms |

(Full per-session numbers reproducible via the command above; not reprinted
here since they're deterministic given the real logs on this machine.)

## Interpretation

`strongSightings >= 2` already fires before `totalSightings` reaches 3 for
94%+ of confirms (it needs only 2 sightings, same as the lowered total
threshold, but requires them to *fuzzy*-match rather than merely
*roughly*-match). Lowering `totalSightings` 3→2 only changes the 0.4–4.7% of
confirms that reach the total3 path at all, so it has **zero effect on the
overall median** despite cutting ~266ms (one frame interval) for that small
subset — and for every session tested, the false-confirm count it introduces
(17–48) outnumbers the confirms it actually sped up (1–12) by 2–17x. That is
exactly the risk the existing code comment at `SubtitleChangeDetector.swift:7-9`
warns about: a rough-only 2nd sighting can be wrong, which is why total3
requires a third sighting as corroboration.

The two similarity-threshold variants move the overall median by 0.0ms in
every session (the total3 path's deciding factor in this data is practically
never the line-similarity/word-overlap threshold itself), so they're inert on
this data — `roughWordOverlap 0.35→0.25` happens to be side-effect-free but
also benefit-free; `roughLineSim 0.60→0.50` adds a handful of false confirms
for the same zero benefit.

## Decision

No variant clears the bar (false confirms = 0 **and** median speedup ≥50ms).
**No change made to `SubtitleChangeDetector.swift`.** The accumulation-wait
latency is structurally the OCR frame interval needed for a 2nd corroborating
sighting (strong2 path, 94% of confirms) or fast-path lookahead (1 frame
hold), not the sighting-count/similarity thresholds audited here; cutting it
further would require reducing that frame interval (sampling rate) or
changing the strong2 2-sighting requirement itself, both out of scope for
this pass (no confirmed-clean variant found) and not touched.

## Not verified

No live on-screen check was performed — this is an offline numeric
simulation against recorded OCR text only. No app restart, model-server
start, or UI check was done per the standing restriction on this pass.
