import XCTest
@testable import GTAOverlay

/// 5W-2: the kill-and-replace path, driven by the worker's debug
/// `hang` op so it is deterministic. Uses the debug build of the app
/// executable as the worker (the same binary `swift test` just built).
final class OCRWorkerClientTests: XCTestCase {
    private var workerBinary: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/GTAOverlay")
    }

    func testHungWorkerIsReplacedAndBudgetStopsRelaunching() throws {
        guard FileManager.default.isExecutableFile(atPath: workerBinary.path) else {
            throw XCTSkip("worker binary not built at \(workerBinary.path)")
        }
        let client = OCRWorkerClient(kind: "subtitle", executableURL: workerBinary)
        defer { client.terminate() }
        var reasons: [String] = []
        client.onRestart = { _, reason in reasons.append(reason) }

        let first = try client.send(op: .ping, image: nil, timeout: 10)
        XCTAssertEqual(first["status"] as? String, "ok")
        let firstPID = first["pid"] as? Int

        let started = CFAbsoluteTimeGetCurrent()
        XCTAssertThrowsError(try client.send(op: .hang, image: nil, timeout: 0.5))
        XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - started, 2.0)
        let second = try client.send(op: .ping, image: nil, timeout: 10)
        XCTAssertEqual(second["status"] as? String, "ok")
        XCTAssertNotEqual(second["pid"] as? Int, firstPID)
        XCTAssertEqual(client.restarts, 1)
        // Addendum 12: a sampled hang reports "timeout+sampled"; the
        // replacement behavior is what this test pins down.
        XCTAssertEqual(reasons.count, 1)
        XCTAssertTrue(reasons.first?.hasPrefix("timeout") == true, "reasons: \(reasons)")

        // Spend the rest of the budget; the next launch is refused.
        for _ in 1..<OCRWorkerClient.budgetCount {
            _ = try? client.send(op: .hang, image: nil, timeout: 0.3)
        }
        XCTAssertTrue(client.budgetExhausted)
        XCTAssertThrowsError(try client.send(op: .ping, image: nil, timeout: 5)) { error in
            guard case OCRWorkerClient.ClientError.budgetExhausted = error else {
                return XCTFail("expected budgetExhausted, got \(error)")
            }
        }
    }

    /// Note 2151: with the budget spent, a probe launch is still
    /// allowed once per interval and a healthy probe brings OCR back.
    func testProbeAfterBudgetExhausted() throws {
        guard FileManager.default.isExecutableFile(atPath: workerBinary.path) else {
            throw XCTSkip("worker binary not built")
        }
        let saved = OCRWorkerClient.probeInterval
        OCRWorkerClient.probeInterval = 1
        defer { OCRWorkerClient.probeInterval = saved }
        let client = OCRWorkerClient(kind: "subtitle", executableURL: workerBinary)
        defer { client.terminate() }
        for _ in 0..<OCRWorkerClient.budgetCount {
            _ = try? client.send(op: .hang, image: nil, timeout: 0.3)
        }
        XCTAssertThrowsError(try client.send(op: .ping, image: nil, timeout: 5))
        Thread.sleep(forTimeInterval: 1.1)
        let probe = try client.send(op: .ping, image: nil, timeout: 10)
        XCTAssertEqual(probe["status"] as? String, "ok")
    }

    /// A worker that stops reading (SIGSTOP) must not hang the client
    /// on the request write: the full-HD frame fills the pipe, the
    /// write deadline fires, the worker is replaced (live 21:55 case).
    func testFrozenWorkerDoesNotBlockTheWrite() throws {
        guard FileManager.default.isExecutableFile(atPath: workerBinary.path) else {
            throw XCTSkip("worker binary not built")
        }
        let client = OCRWorkerClient(kind: "subtitle", executableURL: workerBinary)
        defer { client.terminate() }
        _ = try client.send(op: .ping, image: nil, timeout: 10)
        guard let pid = client.pid else { return XCTFail("no worker pid") }
        let context = CGContext(data: nil, width: 1920, height: 1080, bitsPerComponent: 8,
                                bytesPerRow: 1920 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
        let frame = context.makeImage()!
        kill(pid, SIGSTOP)
        let started = CFAbsoluteTimeGetCurrent()
        XCTAssertThrowsError(try client.send(op: .recognize, image: frame, timeout: 1))
        XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - started, 3)
        let after = try client.send(op: .ping, image: nil, timeout: 10)
        XCTAssertEqual(after["status"] as? String, "ok")
        XCTAssertNotEqual(after["pid"] as? Int, Int(pid))
    }

    /// Note 2156: with the preferred worker frozen, the pool's hedge
    /// answers from the standby in about hedgeAfter plus one
    /// recognition; the next frame goes straight to the standby.
    func testPoolHedgesToStandbyWithinHalfASecond() throws {
        guard FileManager.default.isExecutableFile(atPath: workerBinary.path) else {
            throw XCTSkip("worker binary not built")
        }
        let pool = OCRWorkerPool(kind: "subtitle", executableURL: workerBinary)
        defer { pool.terminate() }
        let context = CGContext(data: nil, width: 1920, height: 1080, bitsPerComponent: 8,
                                bytesPerRow: 1920 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
        let frame = context.makeImage()!
        // Wait for both workers to be warm.
        var warmed = false
        for _ in 0..<600 {
            if pool.pids.allSatisfy({ $0 != nil }), (try? pool.recognize(frame)) != nil {
                warmed = true; break
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertTrue(warmed)
        Thread.sleep(forTimeInterval: 0.5)
        var started = CFAbsoluteTimeGetCurrent()
        _ = try pool.recognize(frame)
        let normal = CFAbsoluteTimeGetCurrent() - started
        // Freeze whichever worker the pool prefers now: freeze both
        // candidates' first slot by trying slot 0 then checking.
        guard let pid0 = pool.pids[0], let pid1 = pool.pids[1] else { return XCTFail("pids") }
        kill(pid0, SIGSTOP)
        started = CFAbsoluteTimeGetCurrent()
        let first = try pool.recognize(frame)
        let switched = CFAbsoluteTimeGetCurrent() - started
        started = CFAbsoluteTimeGetCurrent()
        let next = try pool.recognize(frame)
        let after = CFAbsoluteTimeGetCurrent() - started
        print(String(format: "POOL normal %.0f ms, frame during freeze %.0f ms, next frame %.0f ms",
                     normal * 1000, switched * 1000, after * 1000))
        XCTAssertEqual(first["status"] as? String, "ok")
        XCTAssertEqual(next["status"] as? String, "ok")
        XCTAssertLessThan(switched, 0.8)
        XCTAssertLessThan(after, 0.5)
        kill(pid0, SIGCONT)
        _ = pid1
    }

    /// 2156 follow-up: replacing one worker must never break another
    /// client's pipes. killLocked used to close() the read descriptor
    /// by number while the Pipe's FileHandle still owned it; when the
    /// old Process/Pipe was released the number was closed a second
    /// time — by then possibly reused by the other client's new pipe
    /// (live 22:02:21: both subtitle workers failed at once).
    func testReplacingOneWorkerDoesNotBreakTheOther() throws {
        guard FileManager.default.isExecutableFile(atPath: workerBinary.path) else {
            throw XCTSkip("worker binary not built")
        }
        let saved = OCRWorkerClient.budgetCount
        let victim = OCRWorkerClient(kind: "subtitle", executableURL: workerBinary)
        let bystander = OCRWorkerClient(kind: "subtitle", executableURL: workerBinary)
        defer { victim.terminate(); bystander.terminate() }
        _ = saved
        _ = try bystander.send(op: .ping, image: nil, timeout: 10)
        var failures = 0, pings = 0
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            for _ in 0..<4 {
                _ = try? victim.send(op: .hang, image: nil, timeout: 0.2)   // kill + replace
                _ = try? victim.send(op: .ping, image: nil, timeout: 10)    // relaunch
            }
            done.signal()
        }
        while done.wait(timeout: .now()) == .timedOut {
            pings += 1
            if (try? bystander.send(op: .ping, image: nil, timeout: 5)) == nil { failures += 1 }
        }
        print("FD_RACE pings \(pings) bystander failures \(failures) bystander restarts \(bystander.restarts)")
        XCTAssertEqual(failures, 0)
        XCTAssertEqual(bystander.restarts, 0)
    }

    /// Same race on one client: kill, relaunch, then use the new worker
    /// after a pause (the old Process/Pipe is released in between).
    func testRelaunchedWorkerSurvivesTheOldOnesRelease() throws {
        guard FileManager.default.isExecutableFile(atPath: workerBinary.path) else {
            throw XCTSkip("worker binary not built")
        }
        var failures = 0
        for _ in 0..<6 {
            let client = OCRWorkerClient(kind: "subtitle", executableURL: workerBinary)
            _ = try? client.send(op: .ping, image: nil, timeout: 10)
            _ = try? client.send(op: .hang, image: nil, timeout: 0.2)     // kill
            _ = try? client.send(op: .ping, image: nil, timeout: 10)      // relaunch
            Thread.sleep(forTimeInterval: 0.5)
            if (try? client.send(op: .ping, image: nil, timeout: 5)) == nil { failures += 1 }
            client.terminate()
        }
        print("FD_SELF failures \(failures) of 6")
        XCTAssertEqual(failures, 0)
    }

    /// The live order: A starts, B starts afterwards (its pipes can take
    /// descriptor numbers A's launch already released), then A is
    /// killed and its old Pipe objects are freed. B must keep working.
    func testKillingAnOlderWorkerKeepsANewerOnesPipes() throws {
        guard FileManager.default.isExecutableFile(atPath: workerBinary.path) else {
            throw XCTSkip("worker binary not built")
        }
        var failures = 0
        for _ in 0..<6 {
            let a = OCRWorkerClient(kind: "subtitle", executableURL: workerBinary)
            let b = OCRWorkerClient(kind: "subtitle", executableURL: workerBinary)
            _ = try? a.send(op: .ping, image: nil, timeout: 10)
            _ = try? b.send(op: .ping, image: nil, timeout: 10)
            _ = try? a.send(op: .hang, image: nil, timeout: 0.2)      // kill A
            Thread.sleep(forTimeInterval: 0.3)
            if (try? b.send(op: .ping, image: nil, timeout: 5)) == nil || b.restarts > 0 { failures += 1 }
            a.terminate(); b.terminate()
        }
        print("FD_CROSS failures \(failures) of 6")
        XCTAssertEqual(failures, 0)
    }

    /// Replays the live 22:02 sequence on the pool: freeze the active
    /// worker (hedge, then it is killed and rewarmed), then SIGKILL the
    /// other one; the next frames must be answered.
    func testPoolSurvivesFreezeThenKillOfTheOther() throws {
        guard FileManager.default.isExecutableFile(atPath: workerBinary.path) else {
            throw XCTSkip("worker binary not built")
        }
        let pool = OCRWorkerPool(kind: "subtitle", executableURL: workerBinary)
        var events: [String] = []
        let eventLock = NSLock()
        pool.onEvent = { name, fields in
            eventLock.lock(); events.append("\(name) \(fields["slot"] ?? fields["to_slot"] ?? "") \(fields["reason"] ?? fields["ok"] ?? "")"); eventLock.unlock()
        }
        defer { pool.terminate() }
        let context = CGContext(data: nil, width: 1920, height: 1080, bitsPerComponent: 8,
                                bytesPerRow: 1920 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
        let frame = context.makeImage()!
        for _ in 0..<600 {
            if pool.pids.allSatisfy({ $0 != nil }), (try? pool.recognize(frame)) != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        Thread.sleep(forTimeInterval: 0.5)
        guard let frozen = pool.pids[0], let other = pool.pids[1] else { return XCTFail("pids") }
        kill(frozen, SIGSTOP)
        for _ in 0..<12 { _ = try? pool.recognize(frame); Thread.sleep(forTimeInterval: 0.25) }
        kill(other, SIGKILL)
        var worst = 0.0, failed = 0
        for _ in 0..<8 {
            let t = CFAbsoluteTimeGetCurrent()
            if (try? pool.recognize(frame)) == nil { failed += 1 }
            worst = max(worst, CFAbsoluteTimeGetCurrent() - t)
            Thread.sleep(forTimeInterval: 0.25)
        }
        eventLock.lock(); let log = events; eventLock.unlock()
        print("POOL_SEQ failed \(failed) worst \(Int(worst * 1000)) ms events: \(log.joined(separator: " | "))")
        XCTAssertEqual(failed, 0)
    }

    // MARK: - Footprint sample thinning (resident vs phys_footprint investigation)

    /// A steady worker (no elapsed time, no movement) must not resample
    /// every single recognize — that would mean one diagnostic record
    /// per OCR frame on the display path.
    func testFootprintSampleSkippedWhenUnchangedAndRecent() {
        XCTAssertFalse(OCRWorkerClient.shouldSampleFootprint(
            now: 100, lastLogAt: 99,
            resident: 200_000_000, lastLoggedResident: 200_000_000,
            footprint: 80_000_000, lastLoggedFootprint: 80_000_000))
    }

    /// Once the interval has elapsed, a sample is taken even with no
    /// movement at all, so a flatlined worker still gets a baseline
    /// data point to compare resident against footprint.
    func testFootprintSampleFiresAfterInterval() {
        XCTAssertTrue(OCRWorkerClient.shouldSampleFootprint(
            now: 100, lastLogAt: 100 - OCRWorkerClient.footprintSampleInterval,
            resident: 200_000_000, lastLoggedResident: 200_000_000,
            footprint: 80_000_000, lastLoggedFootprint: 80_000_000))
    }

    /// A resident jump past the change threshold samples immediately,
    /// even mid-interval — this is the case that would catch a
    /// resident/footprint divergence (the 2.5 GB resident / 80 MB
    /// footprint gap) between two timed samples.
    func testFootprintSampleFiresOnResidentJumpEvenMidInterval() {
        XCTAssertTrue(OCRWorkerClient.shouldSampleFootprint(
            now: 100, lastLogAt: 95,
            resident: 200_000_000 + OCRWorkerClient.footprintSampleChangeBytes, lastLoggedResident: 200_000_000,
            footprint: 80_000_000, lastLoggedFootprint: 80_000_000))
    }

    /// Same, for footprint alone moving past the threshold.
    func testFootprintSampleFiresOnFootprintJumpEvenMidInterval() {
        XCTAssertTrue(OCRWorkerClient.shouldSampleFootprint(
            now: 100, lastLogAt: 95,
            resident: 200_000_000, lastLoggedResident: 200_000_000,
            footprint: 80_000_000 + OCRWorkerClient.footprintSampleChangeBytes, lastLoggedFootprint: 80_000_000))
    }

    /// `proc_pid_rusage` failing (nil reading) must itself be treated as
    /// a move worth recording, not silently skipped, so a string of
    /// read failures still shows up in the diagnostic log.
    func testFootprintSampleFiresWhenReadingBecomesNilOrRecovers() {
        XCTAssertTrue(OCRWorkerClient.shouldSampleFootprint(
            now: 100, lastLogAt: 95,
            resident: nil, lastLoggedResident: 200_000_000,
            footprint: 80_000_000, lastLoggedFootprint: 80_000_000))
        XCTAssertTrue(OCRWorkerClient.shouldSampleFootprint(
            now: 100, lastLogAt: 95,
            resident: 200_000_000, lastLoggedResident: 200_000_000,
            footprint: nil, lastLoggedFootprint: 80_000_000))
    }

    /// End-to-end through a real worker: `onFootprintSample` fires with
    /// both keys present (as Int64 or explicit NSNull, never simply
    /// missing) so the display path never has to special-case a
    /// dropped field.
    func testRealWorkerEmitsFootprintSampleWithBothFields() throws {
        let client = OCRWorkerClient(kind: "subtitle", executableURL: workerBinary)
        defer { client.terminate() }
        var samples: [[String: Any]] = []
        let sampleLock = NSLock()
        client.onFootprintSample = { _, fields in
            sampleLock.lock(); samples.append(fields); sampleLock.unlock()
        }
        let context = CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8,
                                bytesPerRow: 640 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
        let frame = context.makeImage()!
        _ = try? client.send(op: .recognize, image: frame, timeout: 20)
        sampleLock.lock(); let first = samples; sampleLock.unlock()
        guard let sample = first.first else { return XCTFail("expected a first-ever footprint sample") }
        XCTAssertNotNil(sample["resident_bytes"])
        XCTAssertNotNil(sample["footprint_bytes"])
    }

    // MARK: - addendum 24 recycle backstop (pure decision + firing path)

    /// A footprint past the ceiling must recycle...
    func testShouldRecycleForFootprintFiresPastCeiling() {
        XCTAssertTrue(OCRWorkerClient.shouldRecycleForFootprint(
            (resident: 2_000_000_000, footprint: OCRWorkerClient.recycleFootprintBytes + 1)))
    }

    /// ...must not fire at or under it...
    func testShouldRecycleForFootprintDoesNotFireAtOrUnderCeiling() {
        XCTAssertFalse(OCRWorkerClient.shouldRecycleForFootprint(
            (resident: 2_000_000_000, footprint: OCRWorkerClient.recycleFootprintBytes)))
    }

    /// ...and a nil reading (the rusage call itself failed) must never be
    /// mistaken for a runaway and recycle a perfectly healthy worker.
    func testShouldRecycleForFootprintDoesNotFireOnNilReading() {
        XCTAssertFalse(OCRWorkerClient.shouldRecycleForFootprint(nil))
    }

    /// End-to-end through a real worker and the actual `send()` firing
    /// path, with only the rusage reading substituted (growing a real
    /// worker past 1.5 GB would be slow and flaky): a forced-high
    /// reading must recycle without spending the replacement budget
    /// (design 3.3's "planned maintenance, not a failure"), and the
    /// very next request must still launch a fresh worker rather than
    /// being refused.
    func testFootprintRecycleFiresWithoutSpendingBudgetAndNextRequestLaunchesFresh() throws {
        guard FileManager.default.isExecutableFile(atPath: workerBinary.path) else {
            throw XCTSkip("worker binary not built")
        }
        let client = OCRWorkerClient(kind: "subtitle", executableURL: workerBinary)
        defer { OCRWorkerClient.usageOverride = nil; client.terminate() }
        var reasons: [String] = []
        client.onRestart = { _, reason in reasons.append(reason) }

        let first = try client.send(op: .ping, image: nil, timeout: 10)
        let firstPID = first["pid"] as? Int

        let context = CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8,
                                bytesPerRow: 640 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
        let frame = context.makeImage()!
        OCRWorkerClient.usageOverride = { _ in
            (resident: OCRWorkerClient.recycleFootprintBytes * 2,
             footprint: OCRWorkerClient.recycleFootprintBytes * 2)
        }
        _ = try client.send(op: .recognize, image: frame, timeout: 20)
        XCTAssertTrue(reasons.contains { $0.hasPrefix("rss_recycle") }, "reasons: \(reasons)")
        XCTAssertEqual(client.restarts, 0, "a planned recycle must not spend the replacement budget")
        XCTAssertFalse(client.budgetExhausted)

        OCRWorkerClient.usageOverride = nil
        let after = try client.send(op: .ping, image: nil, timeout: 10)
        XCTAssertEqual(after["status"] as? String, "ok")
        XCTAssertNotEqual(after["pid"] as? Int, firstPID, "expected a fresh worker after the recycle")
    }

    /// A failed rusage reading (nil) during a live recognize must not be
    /// mistaken for a runaway and recycle a perfectly healthy worker.
    func testNilUsageReadingDuringRecognizeDoesNotMisfireRecycle() throws {
        guard FileManager.default.isExecutableFile(atPath: workerBinary.path) else {
            throw XCTSkip("worker binary not built")
        }
        let client = OCRWorkerClient(kind: "subtitle", executableURL: workerBinary)
        defer { OCRWorkerClient.usageOverride = nil; client.terminate() }
        var reasons: [String] = []
        client.onRestart = { _, reason in reasons.append(reason) }

        let first = try client.send(op: .ping, image: nil, timeout: 10)
        let firstPID = first["pid"] as? Int

        let context = CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8,
                                bytesPerRow: 640 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
        let frame = context.makeImage()!
        OCRWorkerClient.usageOverride = { _ in nil }
        let second = try client.send(op: .recognize, image: frame, timeout: 20)

        XCTAssertFalse(reasons.contains { $0.hasPrefix("rss_recycle") }, "reasons: \(reasons)")
        XCTAssertEqual(second["pid"] as? Int, firstPID, "a nil reading must not recycle a live worker")
    }

    // MARK: - ocr_worker_footprint through the pool and the service (field merge)

    private func makeFullHDFrame() -> CGImage {
        let context = CGContext(data: nil, width: 1920, height: 1080, bitsPerComponent: 8,
                                bytesPerRow: 1920 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
        return context.makeImage()!
    }

    /// OCRWorkerPool relays each client's onFootprintSample into its own
    /// onEvent as `["kind": kind, "slot": index].merging(fields)`. Drives
    /// two real workers through their warm-up recognize (which always
    /// samples: lastFootprintLogAt starts at 0) and checks the merged
    /// event actually reaches the pool's caller with both the slot index
    /// and the two byte fields present — not just that the client-level
    /// callback fired, which testRealWorkerEmitsFootprintSampleWithBothFields
    /// already covers one level down.
    func testPoolFootprintSampleCarriesKindAndSlotThroughMerge() throws {
        guard FileManager.default.isExecutableFile(atPath: workerBinary.path) else {
            throw XCTSkip("worker binary not built")
        }
        let pool = OCRWorkerPool(kind: "subtitle", executableURL: workerBinary)
        defer { pool.terminate() }
        var events: [(String, [String: Any])] = []
        let eventLock = NSLock()
        pool.onEvent = { name, fields in
            eventLock.lock(); events.append((name, fields)); eventLock.unlock()
        }
        let frame = makeFullHDFrame()
        for _ in 0..<600 {
            if pool.pids.allSatisfy({ $0 != nil }), (try? pool.recognize(frame)) != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        eventLock.lock(); let log = events; eventLock.unlock()
        let samples = log.filter { $0.0 == "ocr_worker_footprint" }
        XCTAssertFalse(samples.isEmpty, "expected at least one footprint sample from warm-up")
        for (_, fields) in samples {
            XCTAssertEqual(fields["kind"] as? String, "subtitle")
            XCTAssertNotNil(fields["slot"])
            XCTAssertNotNil(fields["resident_bytes"])
            XCTAssertNotNil(fields["footprint_bytes"])
        }
        let slots = Set(samples.compactMap { $0.1["slot"] as? Int })
        XCTAssertEqual(slots, Set([0, 1]), "expected a warm-up sample from each slot, got \(slots)")
    }

    /// Worker-exchange coverage: after slot 0 is killed and replaced,
    /// sampling must resume on the new process rather than staying
    /// silent for that slot forever. The throttle (30 s or a 100 MB
    /// move) lives in the same OCRWorkerClient instance across a
    /// replacement, by design, so without shrinking the interval the
    /// post-replacement recognize calls would be legitimately
    /// throttled rather than missing — lowering it here isolates the
    /// "does it resume at all" question from the unrelated throttle,
    /// which testFootprintSampleFiresAfterInterval already covers.
    func testPoolFootprintSampleResumesAfterWorkerIsReplaced() throws {
        guard FileManager.default.isExecutableFile(atPath: workerBinary.path) else {
            throw XCTSkip("worker binary not built")
        }
        let savedInterval = OCRWorkerClient.footprintSampleInterval
        OCRWorkerClient.footprintSampleInterval = 0.01
        defer { OCRWorkerClient.footprintSampleInterval = savedInterval }
        let pool = OCRWorkerPool(kind: "subtitle", executableURL: workerBinary)
        defer { pool.terminate() }
        var events: [(String, [String: Any])] = []
        let eventLock = NSLock()
        pool.onEvent = { name, fields in
            eventLock.lock(); events.append((name, fields)); eventLock.unlock()
        }
        let frame = makeFullHDFrame()
        for _ in 0..<600 {
            if pool.pids.allSatisfy({ $0 != nil }), (try? pool.recognize(frame)) != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard let pid0 = pool.pids[0] else { return XCTFail("no pid for slot 0") }
        kill(pid0, SIGKILL)
        var recovered = false
        for _ in 0..<40 {
            if (try? pool.recognize(frame)) != nil, let current = pool.pids[0], current != pid0 {
                recovered = true; break
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        XCTAssertTrue(recovered, "slot 0 never came back after SIGKILL")
        eventLock.lock(); let log = events; eventLock.unlock()
        let slot0Samples = log.filter { $0.0 == "ocr_worker_footprint" && ($0.1["slot"] as? Int) == 0 }
        XCTAssertGreaterThanOrEqual(slot0Samples.count, 2,
            "expected a footprint sample before and after the replacement, got \(slot0Samples.count)")
    }

    /// ScreenOCRService relays the same callback into onDiagnostic as
    /// `["kind": kind].merging(fields)`. `executableURLOverrideForTesting`
    /// is the one code change this adds: Bundle.main.executableURL inside
    /// `swift test` is the xctest runner, not the app binary, so the
    /// service could never launch a real worker without it. Behavior is
    /// unchanged when the override is nil (production never sets it).
    func testScreenOCRServiceEmitsFootprintSampleWithKindAndFields() throws {
        guard FileManager.default.isExecutableFile(atPath: workerBinary.path) else {
            throw XCTSkip("worker binary not built")
        }
        let service = ScreenOCRService()
        service.executableURLOverrideForTesting = workerBinary
        defer { service.terminate() }
        var diagnostics: [(String, [String: Any])] = []
        let diagLock = NSLock()
        service.onDiagnostic = { name, fields in
            diagLock.lock(); diagnostics.append((name, fields)); diagLock.unlock()
        }
        let context = CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8,
                                bytesPerRow: 640 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
        let frame = context.makeImage()!
        _ = try? service.recognizeBlocks(frame)
        diagLock.lock(); let log = diagnostics; diagLock.unlock()
        guard let sample = log.first(where: { $0.0 == "ocr_worker_footprint" }) else {
            return XCTFail("expected a footprint sample through the service, got \(log.map(\.0))")
        }
        XCTAssertEqual(sample.1["kind"] as? String, "screen")
        XCTAssertNotNil(sample.1["resident_bytes"])
        XCTAssertNotNil(sample.1["footprint_bytes"])
    }
}
