# OCR poll-period 100/120ms estimate vs strong2 confirm latency (2026-12-28)

## Purpose

Follow-up to `docs/confirm-threshold-sim-2026-12-28.md` and
[[performance_optimization_pass]] addendum 82. That pass measured the
baseline: 94% of confirms go through the `strongSightings >= 2` path
(median 266.9ms, n=461/492 in the session used), and chose 150ms as the OCR
poll period (`CaptureSource.swift:232`, `ocrPollInterval`). This pass asks
whether shortening that period further (150→120ms or 150→100ms) buys enough
median confirm-latency reduction to justify the added OCR-overrun cost, and
whether a minimal `CaptureSource.swift` change is warranted.

## Blocking finding: step (1)'s raw data no longer exists

The task called for extracting real first-sighting→confirm timestamp pairs
from "the 3 sessions used previously (56,515 frames total)" to measure the
confirm-interval distribution directly and check how tightly it clusters
around multiples of 150ms (mod-150 analysis).

Those three sessions do not exist on disk anymore.
`~/Library/Application Support/GTAOverlay/diagnostics/` currently holds 20
`session-*.jsonl` files, all from a run that started today around 09:0x,
each exactly 1 line, `phase":"detected"` only, no `ocr_frame` events at all
(confirmed by `grep -c` on every file → 0, and by `cat`-ing all 20 → only
`confirm_latency_ms`/`detected` stub lines). `DiagnosticLogger.swift:72-93`
prunes to the newest 20 sessions / 7 days on every launch
(documented already in `confirm-threshold-sim-2026-12-28.md`), and the app
has evidently been relaunched since that pass, rotating the three large
sessions (24,327 / 17,436 / 14,752 `ocr_frame` rows) out. No other copy of
those logs exists — checked `/tmp/*.jsonl`, `tools/`, and the repo tree.

Per this role's restrictions (no app launch/restart, no model server start),
the data can't be regenerated this pass either. **So step (1) — a real
mod-150ms clustering measurement — was not performed; no numbers below claim
to be that.** What follows is estimation from the percentile/overrun
summary statistics addendum 82 already recorded (those are real measurements
from when the logs existed, just not the raw per-frame series), explicitly
labeled as such.

## Step (2): overrun-rate and duty-cycle estimate at 100ms/120ms

Known anchors, all from addendum 82 (`ocr_ms`, n=64,372, 5 sessions,
2026-12-27):

| period P | overrun frac P(ocr_ms > P) | mean effective period `mean(max(P, ocr_ms))` |
|---|---|---|
| 250ms | 0.15% | 250.46ms |
| 150ms | 6.35% | 151.41ms |
| 125ms | 18.8% | 129.37ms |

Percentile points: p50=89.6ms, p90=140.7ms, p95=154.0ms, p99=174.0ms.

No raw `ocr_ms` sample array survives (same rotation problem as step 1 — the
5 sessions addendum 82 used are also gone), so 100ms/120ms overrun fractions
are estimated by log-linear interpolation between the two nearest real
anchors, (89.6ms, 50%) and (125ms, 18.8%):

```
slope = (ln(18.8) - ln(50)) / (125 - 89.6) = -0.02763 /ms
frac(P) = exp(ln(50) + slope * (P - 89.6))
```

- `frac(120) ≈ 21.6%`
- `frac(100) ≈ 37.5%`

Sanity check: this interpolation reproduces 18.8% exactly at P=125 by
construction, and the 150ms/125ms anchors imply the average overage-when-over
(`excess(P)/frac(P)`) is ~22.2ms at 150ms and ~23.2ms at 125ms — close enough
to treat as roughly stable in this range. Using 22.5ms as a flat estimate
for 100/120ms too (direction of the error: the true value is more likely
somewhat *lower* at smaller P, since more marginally-over frames enter the
average — so this probably slightly *overstates* mean-effective-period, i.e.
is the conservative direction for the cost side of this estimate):

| period P | est. overrun frac | est. mean effective period |
|---|---|---|
| 150ms (current) | 6.35% (measured) | 151.41ms (measured) |
| 120ms | ~21.6% | ~124.9ms |
| 100ms | ~37.5% | ~108.4ms |

Frame-discard rate: the `!processing` guard (`CaptureSource.swift:1239`)
never queues a backlog, it only stretches the one overrun gap to `ocr_ms` —
same mechanism noted safe in addendum 82 — so "overrun" here is a stretched
sampling gap, not a dropped/discarded frame. No frames are discarded under
this design at any of the three periods; what changes is how often that one
gap stretches and the duty cycle (time spent waiting for Vision OCR to
return vs. idle) rises accordingly — roughly `ocr_ms/period` in expectation,
which goes from ~60% at 150ms toward ~75-90% at 100-120ms given the same
p50=89.6ms OCR cost. This is a CPU-time-share estimate, not a measured CPU%
(addendum 83's `ProcessCPUSampler` exists but isn't wired to `ocr_frame`
yet, per [[performance_optimization_pass]]) — don't read it as a real
measurement.

## Expected confirm-latency reduction (estimated, not measured)

Assuming the strong2 path's 266.9ms median confirm latency scales
proportionally with mean effective sampling period (`k = 266.9/151.41 =
1.763`, calibrated at the one real measured point) — an assumption, not
verified, since the raw confirm-interval series needed to check it directly
no longer exists:

| period P | est. mean effective period | est. median confirm latency | est. reduction vs 266.9ms |
|---|---|---|---|
| 150ms (current) | 151.41ms | 266.9ms (measured) | — |
| 120ms | 124.9ms | ~220.1ms | ~46.8ms |
| 100ms | 108.4ms | ~191.2ms | ~75.7ms |

## Decision

Task's bar: implement only if a candidate reaches **≥50ms median reduction
AND** overrun doesn't badly worsen from the current 6.35%.

- 120ms: ~46.8ms reduction — **misses the 50ms bar** (close, but estimated,
  not measured) — and overrun ~6.35%→~21.6% (3.4x) is a large increase on
  its own.
- 100ms: ~75.7ms reduction clears the bar, but overrun ~6.35%→~37.5% (5.9x)
  clearly fails "doesn't badly worsen."

Neither candidate clears both conditions. **No `CaptureSource.swift` change
made.** This extends addendum 82's existing 125ms rejection (18.8% overrun,
rejected there for cost reasons) to 100/120ms with the same shape: shrinking
the poll period below the OCR p50 (89.6ms) buys diminishing latency return
(the mean-effective-period floor approaches p50, not 0) while overrun grows
steeply, because much of the OCR latency distribution's mass sits close to
the period being proposed.

## Not verified

- No live on-screen check performed (no app restart/model server start, per
  this pass's restrictions).
- Step (1)'s real confirm-interval/mod-150ms clustering measurement was not
  done — the source logs are gone (see blocking finding above). Everything
  in step (2)/(3) is an estimate from previously-recorded summary statistics,
  explicitly not a fresh real-log measurement.
- The proportionality assumption (`confirm latency ∝ mean effective period`)
  is calibrated on a single real point (150ms) and not independently checked
  against a second real measurement.
- `swift test` this session: 197 executed, 19 skipped, **2 failures** (both
  inside `ReadingCleanupTests.testRetryParameterReachesMultiLineFailureCache`,
  ~30s run time suggesting a network/model-server timeout) — this is higher
  than the briefed baseline of 194/19/0. `PlamoTranslator.swift` is out of
  this role's scope and wasn't touched; flagging this discrepancy rather than
  investigating or fixing it. No other test failed; `CaptureSource.swift`
  and its existing tests are unaffected (no code change made there this
  pass).
