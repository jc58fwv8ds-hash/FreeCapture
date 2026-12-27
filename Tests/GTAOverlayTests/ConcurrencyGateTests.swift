import XCTest
@testable import GTAOverlay

private actor ResumeFlag {
    private(set) var value = false
    func set() { value = true }
}

/// Addendum 65: gemmaBookGate's ceiling is now throttled live by free
/// memory/swap fill instead of staying fixed at addendum 54's 4. These
/// cover the two pieces that make that safe: resize() never preempts a
/// held slot, and the tier mapping actually narrows/widens as expected.
final class ConcurrencyGateTests: XCTestCase {
    func testResizeDownDoesNotPreemptHeldSlots() async {
        let gate = ConcurrencyGate(slots: 4)
        await gate.acquire()
        await gate.acquire()
        await gate.acquire()
        await gate.acquire()
        // All 4 slots held; narrowing the ceiling to 1 must not evict
        // any of them — only block new acquires until releases catch up.
        let changed = await gate.resize(to: 1)
        XCTAssertTrue(changed)

        let fifthResumed = ResumeFlag()
        let task = Task {
            await gate.acquire()
            await fifthResumed.set()
        }
        // Releasing one of the four original holders still leaves inUse
        // (3) above the new ceiling (1), so the waiter must stay queued.
        await gate.release()
        try? await Task.sleep(nanoseconds: 200_000_000)
        let resumedTooEarly = await fifthResumed.value
        XCTAssertFalse(resumedTooEarly, "waiter resumed before inUse dropped to the new ceiling")

        await gate.release()
        await gate.release()
        await gate.release()
        for _ in 0..<50 where await !fifthResumed.value {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let resumedEventually = await fifthResumed.value
        XCTAssertTrue(resumedEventually, "waiter never resumed once inUse dropped to the new ceiling")
        task.cancel()
    }

    func testResizeUpWakesQueuedWaiters() async {
        let gate = ConcurrencyGate(slots: 1)
        await gate.acquire()
        let secondStarted = expectation(description: "second acquire resumes once ceiling raised")
        Task {
            await gate.acquire()
            secondStarted.fulfill()
        }
        // Give the waiter a moment to actually enqueue before raising.
        try? await Task.sleep(nanoseconds: 50_000_000)
        let changed = await gate.resize(to: 2)
        XCTAssertTrue(changed)
        await fulfillment(of: [secondStarted], timeout: 1.0)
    }

    func testResizeToSameValueReportsNoChange() async {
        let gate = ConcurrencyGate(slots: 4)
        let changed = await gate.resize(to: 4)
        XCTAssertFalse(changed)
    }

    func testGemmaSlotsNarrowsUnderLowFreeMemory() {
        let severe = MemoryPressure.Snapshot(freeMB: 200, swapUsedFraction: 0.1)
        XCTAssertEqual(MemoryPressure.gemmaSlots(for: severe, ceiling: 4), 1)

        let moderate = MemoryPressure.Snapshot(freeMB: 700, swapUsedFraction: 0.1)
        XCTAssertEqual(MemoryPressure.gemmaSlots(for: moderate, ceiling: 4), 3)

        let healthy = MemoryPressure.Snapshot(freeMB: 4000, swapUsedFraction: 0.1)
        XCTAssertEqual(MemoryPressure.gemmaSlots(for: healthy, ceiling: 4), 4)
    }

    func testGemmaSlotsNarrowsUnderHighSwapFillEvenWithFreeRAM() {
        // Mirrors the live readings this addendum was built against:
        // free RAM alone looked fine (>1GB) while swap sat >90% full.
        let swapPressured = MemoryPressure.Snapshot(freeMB: 1200, swapUsedFraction: 0.95)
        XCTAssertEqual(MemoryPressure.gemmaSlots(for: swapPressured, ceiling: 4), 1)
    }

    /// Addendum 70: live logs on 2026-12-27 showed the raw tier flapping
    /// back and forth on consecutive 2s health ticks as freeMB wandered
    /// within ~150MB of the 256MB boundary (321 resizes in under 20
    /// minutes, most reverting within one tick). A single-tick blip must
    /// not move the applied tier.
    func testGemmaTierDebouncerIgnoresSingleTickBlip() {
        let debouncer = GemmaTierDebouncer(initial: 2, requiredStreak: 3)
        XCTAssertEqual(debouncer.update(1), 2, "one low reading shouldn't narrow the gate yet")
        XCTAssertEqual(debouncer.update(2), 2, "reverting back to the applied tier clears the streak")
        XCTAssertEqual(debouncer.update(1), 2)
        XCTAssertEqual(debouncer.update(2), 2)
    }

    /// Sustained pressure (not noise) must still take effect, just after
    /// `requiredStreak` consecutive confirming ticks rather than instantly.
    func testGemmaTierDebouncerAppliesSustainedChange() {
        let debouncer = GemmaTierDebouncer(initial: 2, requiredStreak: 3)
        XCTAssertEqual(debouncer.update(1), 2)
        XCTAssertEqual(debouncer.update(1), 2)
        XCTAssertEqual(debouncer.update(1), 1, "third consecutive matching tick should apply the new tier")
        // Once applied, further matching readings are a no-op, and the
        // streak toward some other tier starts fresh.
        XCTAssertEqual(debouncer.update(1), 1)
    }

    func testGemmaTierDebouncerStreakResetsOnDifferentCandidate() {
        let debouncer = GemmaTierDebouncer(initial: 4, requiredStreak: 3)
        XCTAssertEqual(debouncer.update(3), 4)
        XCTAssertEqual(debouncer.update(2), 4, "a different candidate restarts the streak rather than adding to it")
        XCTAssertEqual(debouncer.update(2), 4)
        XCTAssertEqual(debouncer.update(2), 2, "third consecutive tick for the new candidate applies it")
    }

    func testLiveSnapshotReturnsPlausibleValues() throws {
        guard let snapshot = MemoryPressure.snapshot() else {
            XCTFail("MemoryPressure.snapshot() failed on this machine")
            return
        }
        XCTAssertGreaterThan(snapshot.freeMB, 0)
        XCTAssertGreaterThanOrEqual(snapshot.swapUsedFraction, 0)
        XCTAssertLessThanOrEqual(snapshot.swapUsedFraction, 1)
    }
}
