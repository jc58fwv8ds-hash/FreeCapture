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
}
