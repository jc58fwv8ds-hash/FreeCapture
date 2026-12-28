import XCTest
@testable import GTAOverlay

final class SubtitleChangeDetectorTests: XCTestCase {
    func testNewBlockNeedsTwoObservationsAndDuplicatesDoNotRepeat() {
        var detector = SubtitleChangeDetector()
        XCTAssertNil(detector.observe("Hello\nthere", at: 0))
        XCTAssertEqual(detector.observe("Hello\nthere", at: 0.25), "Hello\nthere")
        XCTAssertNil(detector.observe("Hello\nthere", at: 0.5))
        XCTAssertNil(detector.observe("Hello\nthere", at: 0.75))
        XCTAssertNil(detector.observe("Goodbye", at: 1))
        XCTAssertEqual(detector.observe("Goodbye", at: 1.25), "Goodbye")
    }

    func testBriefBlankDoesNotClearCurrentSubtitle() {
        var detector = SubtitleChangeDetector()
        _ = detector.observe("Stay", at: 0)
        _ = detector.observe("Stay", at: 0.25)
        XCTAssertNil(detector.observe("", at: 0.5))
        XCTAssertEqual(detector.current, "Stay")
        XCTAssertNil(detector.observe("Stay", at: 0.75))
    }

    func testTrailingPunctuationFlickerDoesNotRetranslate() {
        var detector = SubtitleChangeDetector()
        XCTAssertNil(detector.observe("Stranger: Okay...", at: 0))
        XCTAssertEqual(detector.observe("Stranger: Okay...", at: 0.25), "Stranger: Okay...")
        XCTAssertNil(detector.observe("Stranger: Okay.", at: 0.5))
        XCTAssertNil(detector.observe("Stranger: Okay.", at: 0.75))
    }

    func testOneCharacterOCRJitterStillConfirmsNewSubtitle() {
        var detector = SubtitleChangeDetector()
        XCTAssertNil(detector.observe("Brian: Seriously, dude, you got some time on your hands.", at: 0))
        XCTAssertEqual(detector.observe("Brian: Seriously, dude, you got some time on your hand.", at: 0.25),
                       "Brian: Seriously, dude, you got some time on your hand.")
    }

    func testDistinctShortLinesAreNotCollapsed() {
        var detector = SubtitleChangeDetector()
        XCTAssertNil(detector.observe("Go!", at: 0))
        XCTAssertEqual(detector.observe("Go!", at: 0.25), "Go!")
        XCTAssertNil(detector.observe("No!", at: 0.5))
        XCTAssertEqual(detector.observe("No!", at: 0.75), "No!")
    }

    func testSecondLineAddedAfterFirstLineIsEmitted() {
        var detector = SubtitleChangeDetector()
        XCTAssertNil(detector.observe("A long subtitle line", at: 0))
        XCTAssertEqual(detector.observe("A long subtitle line", at: 0.25), "A long subtitle line")
        XCTAssertNil(detector.observe("A long subtitle line\na short second line", at: 0.5))
        XCTAssertEqual(detector.observe("A long subtitle line\na short second line", at: 0.75),
                       "A long subtitle line\na short second line")
        XCTAssertNil(detector.observe("A long subtitle line", at: 1))
    }

    func testNoisyLongCaptionConfirmsAfterThreeRoughSightings() {
        var detector = SubtitleChangeDetector()
        XCTAssertNil(detector.observe("swas gonna pick up a payment last nigit snamdidnt\nmake IL", at: 0, confidence: 1))
        XCTAssertNil(detector.observe("Tint orwas gonna pick lip a payment last piglin satadidn\nmake IL", at: 0.25, confidence: 1))
        let emitted = detector.observe("as gonna pick up a payment last niel bas asad\nmake it", at: 0.5, confidence: 1)
        XCTAssertNotNil(emitted)
        XCTAssertTrue(emitted?.contains("gonna pick up a payment") ?? false)
    }

    func testDifferentCaptionsDoNotMergeIntoOne() {
        var detector = SubtitleChangeDetector()
        XCTAssertNil(detector.observe("Alpha bravo charlie delta echo", at: 0))
        XCTAssertNil(detector.observe("Foxtrot golf hotel india juliet", at: 0.25))
        XCTAssertNil(detector.observe("Kilo lima mike november oscar", at: 0.5))
    }

    func testBriefSpeakerLineEmitsOneFrameLaterOnceLookaheadConfirms() {
        var detector = SubtitleChangeDetector()
        // The fast path no longer emits on the first sighting: it is
        // held until the next frame confirms it (one-frame lookahead).
        XCTAssertNil(detector.observe("Jason: Donnie!", at: 1, confidence: 0.5))
        XCTAssertEqual(detector.observe("Jason: Donnie!", at: 1.25, confidence: 0.5),
                       "Jason: Donnie!")
    }

    func testFastPathLookaheadHoldsWhenNextFrameIsStillExtending() {
        var detector = SubtitleChangeDetector()
        // "Jason: Don!" triggers the fast path at t=1 (gap > 0.5s).
        XCTAssertNil(detector.observe("Jason: Don!", at: 1, confidence: 0.5))
        // The next frame is a rough (not strict) match -- OCR still
        // settling on the same line -- so it must NOT be confirmed as
        // a false-positive emission of the incomplete first snapshot.
        XCTAssertNil(detector.observe("Jason: Donnie", at: 1.25, confidence: 0.5))
        // A third rough sighting resolves it through the ordinary
        // multi-sighting path, not the (already-discarded) fast path.
        let emitted = detector.observe("Jason: Donnie!", at: 1.5, confidence: 0.5)
        XCTAssertNotNil(emitted)
    }

    func testFastPathLookaheadConfirmsImmediatelyWhenNextFrameIsUnrelated() {
        var detector = SubtitleChangeDetector()
        XCTAssertNil(detector.observe("Jason: Donnie!", at: 1, confidence: 0.5))
        // A completely unrelated next caption means the held line was
        // genuinely final, so it is confirmed (one frame later) instead
        // of being held waiting for a match that will never come.
        XCTAssertEqual(detector.observe("A long unrelated caption with no relation at all", at: 1.1),
                       "Jason: Donnie!")
    }

    func testFastPathLookaheadDoesNotLeakAcrossBlankOrEndOfStream() {
        var detector = SubtitleChangeDetector()
        XCTAssertNil(detector.observe("Jason: Donnie!", at: 1, confidence: 0.5))
        // The subtitle disappearing also confirms the held line was
        // final; it must be emitted exactly once, not repeated on
        // later blank frames, and no pending state must linger after
        // a long silence (the existing 2.5s current-subtitle clear).
        XCTAssertEqual(detector.observe("", at: 1.1), "Jason: Donnie!")
        XCTAssertNil(detector.observe("", at: 1.2))
        XCTAssertNil(detector.observe("", at: 5.0))
        XCTAssertEqual(detector.current, "")
    }

    func testFlushEmitsPendingFastPathAndSuppressesReemitOnNextObserve() {
        var detector = SubtitleChangeDetector()
        XCTAssertNil(detector.observe("Jason: Donnie!", at: 1, confidence: 0.5))
        XCTAssertEqual(detector.flush(), "Jason: Donnie!")
        // Having been finalized by flush, the same line observed again
        // immediately after must not be re-emitted.
        XCTAssertNil(detector.observe("Jason: Donnie!", at: 1.1, confidence: 0.5))
    }

    func testFlushWithNoPendingFastPathReturnsNil() {
        var detector = SubtitleChangeDetector()
        XCTAssertNil(detector.flush())
    }

    func testFlushCalledTwiceReturnsNilOnSecondCall() {
        var detector = SubtitleChangeDetector()
        XCTAssertNil(detector.observe("Jason: Donnie!", at: 1, confidence: 0.5))
        XCTAssertEqual(detector.flush(), "Jason: Donnie!")
        XCTAssertNil(detector.flush())
    }

    func testFlushWithMetadataReturnsHeldConfidenceTopAndVideoSize() {
        var detector = SubtitleChangeDetector()
        let videoSize = CGSize(width: 1920, height: 1080)
        XCTAssertNil(detector.observe("Jason: Donnie!", at: 1, confidence: 0.73,
                                      top: 0.42, videoSize: videoSize))
        let flushed = detector.flushWithMetadata()
        XCTAssertEqual(flushed, SubtitleChangeDetector.FlushedCandidate(
            text: "Jason: Donnie!", confidence: 0.73, top: 0.42, videoSize: videoSize))
    }

    func testFlushWithMetadataReturnsNilWhenNothingPending() {
        var detector = SubtitleChangeDetector()
        XCTAssertNil(detector.flushWithMetadata())
    }

    func testFlushWithMetadataIsNilWhenObserveOmitsTopAndVideoSize() {
        var detector = SubtitleChangeDetector()
        // observe() without top/videoSize (as every existing call site
        // used before this metadata was added) must still compile and
        // must not fabricate values for the fields it was never given.
        XCTAssertNil(detector.observe("Jason: Donnie!", at: 1, confidence: 0.5))
        let flushed = detector.flushWithMetadata()
        XCTAssertEqual(flushed?.text, "Jason: Donnie!")
        XCTAssertNil(flushed?.top)
        XCTAssertNil(flushed?.videoSize)
    }

    func testFlushWithMetadataIsIdempotentAfterFirstCall() {
        var detector = SubtitleChangeDetector()
        XCTAssertNil(detector.observe("Jason: Donnie!", at: 1, confidence: 0.5,
                                      top: 0.2, videoSize: CGSize(width: 100, height: 50)))
        XCTAssertNotNil(detector.flushWithMetadata())
        XCTAssertNil(detector.flushWithMetadata())
        // flush() (the text-only API main.swift already wires) must
        // likewise see nothing left pending.
        XCTAssertNil(detector.flush())
    }

    func testLastConfirmLatencyMsIsNilBeforeAnyConfirmation() {
        let detector = SubtitleChangeDetector()
        XCTAssertNil(detector.lastConfirmLatencyMs)
    }

    func testLastConfirmLatencyMsMeasuresFirstSightingToStrongSightingConfirm() {
        var detector = SubtitleChangeDetector()
        _ = detector.observe("Hello\nthere", at: 0)
        _ = detector.observe("Hello\nthere", at: 0.25)
        XCTAssertEqual(detector.lastConfirmLatencyMs ?? -1, 250, accuracy: 0.001)
    }

    func testLastConfirmLatencyMsMeasuresFirstSightingToThirdRoughSightingConfirm() {
        var detector = SubtitleChangeDetector()
        _ = detector.observe("swas gonna pick up a payment last nigit snamdidnt\nmake IL", at: 0, confidence: 1)
        _ = detector.observe("Tint orwas gonna pick lip a payment last piglin satadidn\nmake IL", at: 0.25, confidence: 1)
        _ = detector.observe("as gonna pick up a payment last niel bas asad\nmake it", at: 0.6, confidence: 1)
        XCTAssertEqual(detector.lastConfirmLatencyMs ?? -1, 600, accuracy: 0.001)
    }

    func testLastConfirmLatencyMsMeasuresFastPathLookaheadHold() {
        var detector = SubtitleChangeDetector()
        _ = detector.observe("Jason: Donnie!", at: 1, confidence: 0.5)
        _ = detector.observe("Jason: Donnie!", at: 1.25, confidence: 0.5)
        XCTAssertEqual(detector.lastConfirmLatencyMs ?? -1, 250, accuracy: 0.001)
    }

    // When a fast-path fold lands only a rough (not strict) match, the
    // state resolvePendingFastPath() restores -- totalSightings = 1,
    // candidate = the held text -- must not be inflated by the SAME
    // frame being recounted on its way through the ordinary
    // accumulation branch right below. If it were, two real frames
    // (the held sighting plus this one) would read as three and
    // confirm a block prematurely. Three genuinely separate rough
    // sightings (t=1, 1.3, 1.6) must stay unconfirmed through the
    // first two and only confirm on the third, exactly like the
    // non-fast-path three-rough-sighting rule, with the latency
    // anchor still the original t=1 fast-path sighting.
    func testFastPathFoldDoesNotDoubleCountTowardThreeRoughSightingConfirm() {
        var detector = SubtitleChangeDetector()
        XCTAssertNil(detector.observe("Bob: pineapple", at: 1, confidence: 0.5))
        XCTAssertNil(detector.observe("Bob: pinemazle", at: 1.3, confidence: 0.5))
        let emitted = detector.observe("Bob: pinedazzl", at: 1.6, confidence: 0.5)
        XCTAssertNotNil(emitted)
        XCTAssertEqual(detector.lastConfirmLatencyMs ?? -1, 600, accuracy: 0.001)
    }

    // Guards against candidateFirstSeenAt surviving past the group it
    // anchored: a second, unrelated block confirmed long after the first
    // must report its own first-sighting gap, not one inflated by the
    // first block's (much earlier) anchor.
    func testLastConfirmLatencyMsUsesFreshAnchorAfterPriorConfirmation() {
        var detector = SubtitleChangeDetector()
        _ = detector.observe("Hello\nthere", at: 0)
        _ = detector.observe("Hello\nthere", at: 0.25)
        XCTAssertEqual(detector.lastConfirmLatencyMs ?? -1, 250, accuracy: 0.001)

        _ = detector.observe("Goodbye\nworld", at: 10)
        _ = detector.observe("Goodbye\nworld", at: 10.1)
        XCTAssertEqual(detector.lastConfirmLatencyMs ?? -1, 100, accuracy: 0.001)
    }

    // A candidate that never confirms and is instead abandoned because the
    // next frame flickers back to matching the already-confirmed `current`
    // (matchesCurrent's resetCandidate path) must not leave its
    // candidateFirstSeenAt behind for the next, genuinely new block to
    // inherit.
    func testLastConfirmLatencyMsUsesFreshAnchorAfterCandidateAbandonedByMatchingCurrent() {
        var detector = SubtitleChangeDetector()
        _ = detector.observe("Hello\nthere", at: 0)
        _ = detector.observe("Hello\nthere", at: 0.25)
        XCTAssertEqual(detector.lastConfirmLatencyMs ?? -1, 250, accuracy: 0.001)

        _ = detector.observe("Completely different line", at: 5)
        _ = detector.observe("Hello\nthere", at: 5.1)
        XCTAssertEqual(detector.lastConfirmLatencyMs ?? -1, 250, accuracy: 0.001)

        _ = detector.observe("Brand new caption text", at: 20)
        _ = detector.observe("Brand new caption text", at: 20.15)
        XCTAssertEqual(detector.lastConfirmLatencyMs ?? -1, 150, accuracy: 0.001)
    }

    // A single, never-confirmed sighting followed by an empty-text clear
    // (the >2.5s silence reset) must not leak its candidateFirstSeenAt into
    // a later, unrelated block that does confirm.
    func testLastConfirmLatencyMsUsesFreshAnchorAfterSilenceClear() {
        var detector = SubtitleChangeDetector()
        _ = detector.observe("Something short", at: 0)
        _ = detector.observe("", at: 10)

        _ = detector.observe("Fresh caption appears", at: 20)
        _ = detector.observe("Fresh caption appears", at: 20.3)
        XCTAssertEqual(detector.lastConfirmLatencyMs ?? -1, 300, accuracy: 0.001)
    }

    func testFlushTextOnlyAndFlushWithMetadataAgreeOnTextForSameCandidate() {
        var detectorA = SubtitleChangeDetector()
        var detectorB = SubtitleChangeDetector()
        _ = detectorA.observe("Jason: Donnie!", at: 1, confidence: 0.5, top: 0.3,
                              videoSize: CGSize(width: 10, height: 10))
        _ = detectorB.observe("Jason: Donnie!", at: 1, confidence: 0.5, top: 0.3,
                              videoSize: CGSize(width: 10, height: 10))
        XCTAssertEqual(detectorA.flush(), detectorB.flushWithMetadata()?.text)
    }
}
