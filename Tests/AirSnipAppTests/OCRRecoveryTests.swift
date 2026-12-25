import AirSnipCore
import AppKit
import XCTest
@testable import AirSnipApp

@MainActor
final class OCRRecoveryTests: XCTestCase {
    private let normal = OCRProfile(language: "auto", detectBarcodes: true)
    private let rescue = OCRRecognitionResult(rawText: "alpha\nbeta", paragraphText: "alpha beta", barcodes: ["QR"])
    private let hot = OCRRecognitionResult(rawText: "main", paragraphText: "main")

    private func image() throws -> CGImage {
        try XCTUnwrap(PixelBufferRGBA(width: 4, height: 4, rgba: Array(repeating: 255, count: 64)).makeCGImage())
    }

    func testTwoRecoverableIncidentsReturnTheWholeResultThenRun44HotRequestsEach() async throws {
        let raster = try image()
        let pid = getpid()
        var calls = 0, probes = 0, workers = 0, reads = 0
        var fail = true
        let verification = OCRVerification(capacity: {
            reads += 1
            return OCRVolume(available: 14_000_000, important: nil)
        }, probe: { _ in probes += 1; return .missingAnchors })
        let recovery = OCRRecovery(verification: verification) { image, attempt in
            XCTAssertTrue(image === raster)
            XCTAssertEqual(attempt.profile, self.normal)
            workers += 1
            return self.rescue
        }
        func run() async throws -> OCRRecognitionResult {
            let attempt = OCRAttempt(resultID: UUID(), profile: normal, manual: false)
            return try await recovery.recognize(raster, attempt: attempt, main: { image, _, _ in
                XCTAssertEqual(getpid(), pid)
                XCTAssertTrue(image === raster)
                calls += 1
                if fail { throw NSError(domain: "TextRecognition.CRImageReaderError", code: 1) }
                return self.hot
            })
        }
        for round in 1...2 {
            fail = true
            let delivered = try await run()
            XCTAssertEqual(delivered, rescue)
            XCTAssertEqual(calls, (round - 1) * 45 + 1)
            fail = false
            for _ in 0..<44 {
                let next = try await run()
                XCTAssertEqual(next, hot)
            }
            XCTAssertEqual(calls, round * 45)
            XCTAssertEqual(probes, round)
            XCTAssertEqual(reads, round)
            XCTAssertEqual(workers, round)
        }
    }

    func testPersistentFailureNeedsTwoDifferentResultsAndIsScopedToThisProfileAndRun() async throws {
        let raster = try image()
        var probes = 0, calls = 0
        var ids = Set<UUID>()
        var volume = OCRVolume(available: 33_000_000, important: nil)
        let verification = OCRVerification(capacity: { volume }, probe: { _ in probes += 1; return .missingAnchors })
        func fresh() -> OCRRecovery {
            OCRRecovery(verification: verification) { image, attempt in
                XCTAssertTrue(ids.insert(attempt.id).inserted)
                return self.rescue
            }
        }
        var recovery = fresh()
        func run(_ id: UUID = UUID(), profile: OCRProfile? = nil, manual: Bool = false) async throws {
            let attempt = OCRAttempt(resultID: id, profile: profile ?? normal, manual: manual)
            let result = try await recovery.recognize(raster, attempt: attempt, main: { _, language, barcodes in
                XCTAssertEqual(attempt.profile.language, language)
                XCTAssertEqual(attempt.profile.detectBarcodes, barcodes)
                calls += 1
                throw NSError(domain: "TextRecognition.CRImageReaderError", code: 9)
            })
            XCTAssertEqual(result, rescue)
        }

        let first = UUID()
        try await run(first)
        volume = OCRVolume(available: 12_000_000_000, important: nil)
        try await run(first, manual: true)
        try await run()
        XCTAssertEqual(calls, 3)
        try await run()
        try await run()
        XCTAssertEqual(calls, 3)
        try await run(profile: .init(language: "ja-JP", detectBarcodes: true))
        try await run(profile: .init(language: "auto", detectBarcodes: false))
        XCTAssertEqual(calls, 5)
        recovery = fresh()
        try await run()
        XCTAssertEqual(calls, 6)
        XCTAssertEqual(probes, 6)
        XCTAssertEqual(ids.count, 8)
    }
}

extension OCRRecoveryTests {
    func testCooldownStartsAtSettlementAndOnlyManualRetryCanBypassIt() async throws {
        let raster = try image()
        let clock = FeedbackTestClock()
        let origin = ContinuousClock.now
        var calls = 0, probes = 0, reads = 0, workers = 0
        var error = NSError(domain: "TextRecognition.CRImageReaderError", code: 9)
        let verification = OCRVerification(capacity: {
            reads += 1
            return OCRVolume(available: nil, important: nil)
        }, probe: { _ in probes += 1; return .missingAnchors })
        let recovery = OCRRecovery(verification: verification) { _, _ in
            workers += 1
            clock.advance(to: clock.now + 5)
            throw OCRWorkerError.invalidFrame
        }
        recovery.now = { origin + .seconds(clock.now) }
        func unavailable(_ count: Int, manual: Bool = false) async throws {
            let attempt = OCRAttempt(resultID: UUID(), profile: normal, manual: manual)
            do {
                _ = try await recovery.recognize(raster, attempt: attempt, main: { _, _, _ in calls += 1; throw error })
                XCTFail()
            } catch let failure as OCRRecovery.Failure {
                XCTAssertEqual(failure.count, count)
                XCTAssertEqual(failure.reason, count == 3 ? .outOfSpace : .invalidFrame)
            }
        }
        try await unavailable(1)
        clock.advance(to: 64.9)
        for _ in 0..<43 { try await unavailable(1) }
        XCTAssertEqual([calls, probes, reads, workers], [1, 1, 1, 1])
        clock.advance(to: 65)
        try await unavailable(2)
        XCTAssertEqual([calls, probes, reads, workers], [2, 2, 2, 2])
        error = POSIXError(.ENOSPC) as NSError
        try await unavailable(3, manual: true)
        XCTAssertEqual([calls, probes, reads, workers], [3, 2, 3, 2])
        let retry = OCRAttempt(resultID: UUID(), profile: normal, manual: true)
        let ok = try await recovery.recognize(raster, attempt: retry, main: { _, _, _ in self.hot })
        XCTAssertEqual(ok, hot)
        error = NSError(domain: "TextRecognition.CRImageReaderError", code: 1)
        try await unavailable(1)
        XCTAssertEqual(workers, 3)
    }

    func testBlankAndCodesOnlyInterruptTheTwoDeliveryStreakEvenWhenStorageIsLow() async throws {
        let raster = try image()
        for codes in [[], ["QR"]] {
            var calls = 0, workers = 0, reads = 0
            var volumes = [50, 200, 500, 999].makeIterator()
            let verification = OCRVerification(capacity: {
                let available = volumes.next().map { Int64($0) * 1_048_576 }
                reads += 1
                return OCRVolume(available: available, important: nil)
            }, probe: { _ in .missingAnchors })
            let partial = OCRRecognitionResult(rawText: "", paragraphText: "", barcodes: codes)
            let recovery = OCRRecovery(verification: verification) { _, _ in
                workers += 1
                return workers == 2 ? partial : self.rescue
            }
            for step in 1...5 {
                let attempt = OCRAttempt(resultID: UUID(), profile: normal, manual: false)
                let result = try await recovery.recognize(raster, attempt: attempt, main: { _, _, _ in
                    calls += 1
                    throw NSError(domain: "TextRecognition.CRImageReaderError", code: 9)
                })
                XCTAssertEqual(result, step == 2 ? partial : rescue)
            }
            XCTAssertEqual([calls, workers, reads], [4, 5, 4])
        }
    }

    func testDirectFailureNeverFallsBackOrLosesTheRoute() async throws {
        let raster = try image()
        var calls = 0, workers = 0, reads = 0
        let verification = OCRVerification(capacity: {
            reads += 1
            return OCRVolume(available: 80_000, important: nil)
        }, probe: { _ in .missingAnchors })
        let recovery = OCRRecovery(verification: verification) { _, _ in
            workers += 1
            if workers == 3 {
                XCTAssertEqual(reads, 2)
                throw OCRWorkerError.outOfSpace
            }
            return self.rescue
        }
        for step in 1...5 {
            let attempt = OCRAttempt(resultID: UUID(), profile: normal, manual: step == 5)
            do {
                _ = try await recovery.recognize(raster, attempt: attempt, main: { _, _, _ in
                    calls += 1
                    throw NSError(domain: "TextRecognition.CRImageReaderError", code: 9)
                })
                XCTAssertFalse([3, 4].contains(step))
            } catch let failure as OCRRecovery.Failure {
                XCTAssertTrue([3, 4].contains(step))
                XCTAssertEqual(failure.reason, .outOfSpace)
            }
        }
        XCTAssertEqual([calls, workers, reads], [2, 4, 3])
    }
}

extension OCRRecoveryTests {
    func testSlowNoticeAndWatchdogUseOneNonRenewableDeadline() async throws {
        let raster = try image()
        for delay in [9.9, 10.1, 154.42, 161.27, 180, 181] {
            let clock = FeedbackTestClock()
            let origin = ContinuousClock.now
            var phases: [OCRRecovery.Phase] = []
            let verification = OCRVerification(capacity: { .init(available: nil, important: nil) }, probe: { _ in .missingAnchors })
            let recovery = OCRRecovery(verification: verification) { _, _ in
                clock.advance(to: delay)
                XCTAssertEqual(Task.isCancelled, delay >= 180)
                return self.rescue // Deliberately ignore cancellation.
            }
            recovery.now = { origin + .seconds(clock.now) }
            recovery.schedule = clock.schedule
            do {
                let result = try await recovery.recognize(raster, attempt: .init(resultID: UUID(), profile: normal, manual: false),
                    main: { _, _, _ in throw NSError(domain: "TextRecognition.CRImageReaderError", code: 1) },
                    progress: { phases.append($0) })
                XCTAssertLessThan(delay, 180)
                XCTAssertEqual(result, rescue)
            } catch let failure as OCRRecovery.Failure {
                XCTAssertGreaterThanOrEqual(delay, 180)
                XCTAssertEqual(failure.reason, .timeout)
            }
            XCTAssertTrue(phases.contains(.suspected))
            XCTAssertTrue(phases.contains(.rescuing(slow: false)))
            XCTAssertEqual(phases.contains(.rescuing(slow: true)), delay > 10)
            XCTAssertEqual(phases.last, delay >= 180 ? .unavailable : .healthy)
            XCTAssertTrue(clock.pendingDeadlines.isEmpty)
            let finished = phases
            clock.advance(to: 200, deliveringCancelled: true)
            XCTAssertEqual(phases, finished)
        }
    }

    func testRevocationDuringFeedbackCannotCommitRoutingOrCooldown() async throws {
        let raster = try image()
        for phase in [OCRRecovery.Phase.healthy, .unavailable] {
            var calls = 0, workers = 0
            let verification = OCRVerification(capacity: { .init(available: nil, important: nil) }, probe: { _ in .missingAnchors })
            let recovery = OCRRecovery(verification: verification) { _, _ in
                workers += 1
                if workers == 1, phase == .unavailable { throw OCRWorkerError.exit }
                return self.rescue
            }
            for index in 0..<3 {
                var current = true
                let attempt = OCRAttempt(resultID: UUID(), profile: normal, manual: false)
                do {
                    _ = try await recovery.recognize(raster, attempt: attempt, main: { _, _, _ in
                        calls += 1
                        throw NSError(domain: "TextRecognition.CRImageReaderError", code: 9)
                    }, current: { current }, progress: { if index == 0, $0 == phase { current = false } })
                    XCTAssertGreaterThan(index, 0)
                } catch is CancellationError { XCTAssertEqual(index, 0) }
            }
            XCTAssertEqual([calls, workers], [3, 3])
        }
    }

    func testReplacementWaitsForReapingAndRevokedResultsCannotPromoteRouting() async throws {
        let raster = try image()
        var entered = 0, active = 0, calls = 0
        var blocked: CheckedContinuation<Void, Never>?
        let verification = OCRVerification(capacity: { .init(available: nil, important: nil) }, probe: { _ in .missingAnchors })
        let recovery = OCRRecovery(verification: verification) { _, _ in
            entered += 1
            active += 1
            XCTAssertEqual(active, 1)
            defer { active -= 1 }
            if entered == 1 { await withCheckedContinuation { blocked = $0 } }
            return self.rescue
        }
        var current = UUID()
        func run(_ id: UUID) async throws -> OCRRecognitionResult {
            let attempt = OCRAttempt(resultID: id, profile: normal, manual: false)
            return try await recovery.recognize(raster, attempt: attempt, main: { _, _, _ in
                calls += 1
                throw NSError(domain: "TextRecognition.CRImageReaderError", code: 1)
            }, current: { current == id })
        }
        let first = Task { try await run(current) }
        while blocked == nil { await Task.yield() }
        current = UUID()
        let replacement = Task { try await run(current) }
        while calls < 2 { await Task.yield() }
        await Task.yield()
        XCTAssertEqual(entered, 1)
        blocked?.resume()
        do { _ = try await first.value; XCTFail() } catch is CancellationError {}
        _ = try await replacement.value
        current = UUID()
        _ = try await run(current)
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(entered, 3)
        XCTAssertEqual(active, 0)
    }
}

extension OCRRecoveryTests {
    func testBubbleRetriesOnlyExplicitEmptyAndPublishesWorkerTextAndCodesOnce() async throws {
        _ = NSApplication.shared
        let raster = try image()
        var probes = 0, calls = 0, writes: [String] = []
        let verification = OCRVerification(capacity: { .init(available: nil, important: nil) }, probe: { _ in
            probes += 1
            return .missingAnchors
        })
        let recovery = OCRRecovery(verification: verification) { image, attempt in
            XCTAssertTrue(attempt.manual)
            XCTAssertTrue(image === raster)
            return self.rescue
        }
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            calls += 1
            return .init(rawText: "", paragraphText: "")
        }, writeText: { writes.append($0); return true }, recovery: recovery)
        defer { manager.dismiss() }
        var config = AirSnipConfig(language: .en)
        config.ocr.autoCopy = true
        config.ocr.closeAfterCopy = false
        config.showCompletionToast = false
        manager.recognizeAndPresent(rawSelectionImage: raster, anchorScreenPoint: nil, config: config)
        try await waitForEditRecognition(manager)
        XCTAssertEqual(manager.errorMessage, "No text detected")
        manager.rerunRecognitionIfPossible()
        try await waitForEditRecognition(manager)
        XCTAssertEqual(probes, 0)
        XCTAssertTrue(writes.isEmpty)
        manager.retryRecognition()
        try await waitForEditRecognition(manager)
        XCTAssertEqual(manager.text, rescue.rawText)
        XCTAssertEqual(manager.barcodes, ["QR"])
        manager.mergeLineBreaks = true
        XCTAssertEqual(manager.text, rescue.paragraphText)
        XCTAssertEqual(writes, [rescue.rawText])
        XCTAssertEqual([calls, probes], [3, 1])
    }

    func testHiddenOCRFailureShowsStorageActionThenImmediateRetryWithoutRepeatingLaunch() async throws {
        _ = NSApplication.shared
        var calls = 0, workers = 0, writes: [String] = []
        let recovery = OCRRecovery(verification: OCRVerification(capacity: { .init(available: 100, important: nil) },
            probe: { _ in .missingAnchors })) { _, _ in
                workers += 1
                throw OCRWorkerError.exit
            }
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            calls += 1
            if calls == 1 { throw NSError(domain: "TextRecognition.CRImageReaderError", code: 9) }
            return self.hot
        }, writeText: { writes.append($0); return true }, recovery: recovery)
        defer { manager.dismiss() }
        var config = AirSnipConfig(language: .en)
        config.ocr.autoCopy = true
        config.showCompletionToast = false
        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)
        try await waitForEditRecognition(manager)
        XCTAssertEqual(manager.errorMessage, OCRStorageAdvice.low.message(in: .en))
        XCTAssertEqual(manager.storageAdvice, .low)
        XCTAssertTrue(writes.isEmpty)
        manager.retryRecognition()
        try await waitForEditRecognition(manager)
        XCTAssertEqual(writes, ["main"])
        XCTAssertNil(manager.sourceImage)
        XCTAssertNil(manager.storageAdvice)
        XCTAssertEqual([calls, workers], [2, 1])
    }
}

extension OCRRecoveryTests {
    func testIndependentScanMergesOnceAndDirectFailureStillOffersCodes() async throws {
        _ = NSApplication.shared
        let raster = try image()
        var main = 0, scans = 0, workers = 0
        var writes: [String] = []
        let verification = OCRVerification(capacity: { .init(available: 100, important: nil) }, probe: { _ in .missingAnchors })
        let recovery = OCRRecovery(verification: verification, scan: { image in
            XCTAssertTrue(image === raster)
            scans += 1
            return ["QR", "other", "QR"]
        }) { image, attempt in
            XCTAssertTrue(image === raster)
            XCTAssertTrue(attempt.profile.detectBarcodes)
            workers += 1
            if workers >= 3 { throw OCRWorkerError.recognition }
            return self.rescue
        }
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            main += 1
            throw NSError(domain: "TextRecognition.CRImageReaderError", code: 9)
        }, writeText: { writes.append($0); return true }, recovery: recovery)
        defer { manager.dismiss() }
        var config = AirSnipConfig(language: .en)
        config.ocr.autoCopy = true
        config.ocr.closeAfterCopy = false
        config.showCompletionToast = false
        for _ in 0..<2 {
            manager.recognizeAndPresent(rawSelectionImage: raster, anchorScreenPoint: nil, config: config)
            try await waitForEditRecognition(manager)
            XCTAssertEqual(manager.barcodes, ["QR", "other"])
            XCTAssertEqual(manager.storageAdvice, .low)
            XCTAssertFalse(manager.canRestartOCR)
            XCTAssertNil(manager.errorMessage)
        }
        config.ocr.closeAfterCopy = true
        manager.recognizeAndPresent(rawSelectionImage: raster, anchorScreenPoint: nil, config: config)
        try await waitForEditRecognition(manager)
        XCTAssertEqual([main, workers, scans], [2, 3, 3])
        XCTAssertEqual(manager.barcodes, ["QR", "other"])
        XCTAssertTrue(manager.errorMessage?.contains("QR") == true)
        XCTAssertEqual(manager.storageAdvice, .low)
        XCTAssertEqual(writes, [rescue.rawText, rescue.rawText, "QR\nother"])
        manager.retryRecognition()
        try await waitForEditRecognition(manager)
        XCTAssertEqual([main, workers, scans], [2, 4, 4])
    }
}

extension OCRRecoveryTests {
    func testDisabledBlankAndRevokedScansCannotDeliverAndScanFailureCannotLoseText() async throws {
        let raster = try image()
        let error = NSError(domain: "TextRecognition.CRImageReaderError", code: 1)
        var attempts = 0, scans = 0
        var parked: CheckedContinuation<[String], Never>?
        let recovery = OCRRecovery(verification: OCRVerification(capacity: { .init(available: nil, important: nil) },
            probe: { _ in .missingAnchors }), scan: { _ in
                scans += 1
                if scans == 1 { return await withCheckedContinuation { parked = $0 } }
                throw error
            }) { _, attempt in
                attempts += 1
                if !attempt.profile.detectBarcodes { return self.hot }
                return self.rescue
            }
        let off = OCRProfile(language: "auto", detectBarcodes: false)
        let disabled = try await recovery.recognize(raster, attempt: .init(resultID: UUID(), profile: off, manual: false),
                                                     main: { _, _, _ in throw error })
        XCTAssertEqual(disabled, hot)
        let blank = try await recovery.recognize(raster, attempt: .init(resultID: UUID(), profile: normal, manual: false),
                                                  main: { _, _, _ in .init(rawText: "", paragraphText: "") })
        XCTAssertTrue(blank.isEmpty)
        XCTAssertEqual(scans, 0)
        var writes: [String] = []
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in throw error },
                                        writeText: { writes.append($0); return true }, recovery: recovery)
        defer { manager.dismiss() }
        var config = AirSnipConfig()
        config.ocr.autoCopy = true
        config.showCompletionToast = false
        manager.recognizeAndPresent(rawSelectionImage: raster, anchorScreenPoint: nil, config: config)
        while parked == nil || attempts < 2 { await Task.yield() }
        manager.dismiss()
        parked?.resume(returning: ["obsolete"])
        manager.recognizeAndPresent(rawSelectionImage: raster, anchorScreenPoint: nil, config: config)
        try await waitForEditRecognition(manager)
        XCTAssertEqual(writes, [rescue.rawText])
        XCTAssertEqual([attempts, scans], [3, 2])
        XCTAssertTrue(manager.barcodes.isEmpty)
    }
}

extension OCRRecoveryTests {
    func testAStalledScanCannotOutliveTheRescueDeadlineOrBlockConfirmedRestart() async throws {
        _ = NSApplication.shared
        for restart in [false, true] {
            let clock = FeedbackTestClock()
            let start = ContinuousClock.now
            var scan: CheckedContinuation<[String], Never>?
            var diagnostics: OCRDiagnostics?
            var restarted = false
            let verification = OCRVerification(capacity: { .init(available: nil, important: nil) }, probe: { _ in .missingAnchors })
            let recovery = OCRRecovery(verification: verification, scan: { _ in
                await withCheckedContinuation { scan = $0 }
            }) { _, attempt in
                diagnostics = attempt.diagnostics
                return self.rescue
            }
            recovery.schedule = clock.schedule
            recovery.now = { start + .seconds(clock.now) }
            let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
                throw NSError(domain: "TextRecognition.CRImageReaderError", code: 9)
            }, writeText: { _ in XCTFail("Late delivery"); return false }, recovery: recovery)
            defer { manager.dismiss(); scan?.resume(returning: ["late"]) }
            manager.confirmRestart = { _ in true }
            manager.restart = { restarted = true }
            var config = AirSnipConfig()
            config.ocr.autoCopy = true
            manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)
            while scan == nil || diagnostics?.workerMS == nil { await Task.yield() }
            clock.advance(to: 10.1)
            XCTAssertTrue(manager.canRestartOCR)
            if restart {
                manager.restartOCR(for: try XCTUnwrap(manager.feedbackID))
            } else {
                clock.advance(to: 180)
            }
            let end = ContinuousClock.now + .seconds(1)
            while (restart ? !restarted : manager.isRecognizing), ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(restarted, restart)
            XCTAssertFalse(manager.isRecognizing)
            if !restart { XCTAssertEqual(manager.recognitionPhase, .unavailable) }
            XCTAssertTrue(clock.pendingDeadlines.isEmpty)
        }
    }

    func testOnlyCurrentConfirmedSlowActionCanRestartAfterReaping() async throws {
        _ = NSApplication.shared
        let clock = FeedbackTestClock()
        var held: CheckedContinuation<Void, Never>?
        var reaped = false, confirmations = 0, restarts = 0
        let recovery = OCRRecovery(verification: OCRVerification(capacity: { .init(available: nil, important: nil) },
            probe: { _ in .missingAnchors }), scan: { _ in [] }) { _, _ in
                await withCheckedContinuation { held = $0 }
                reaped = true
                try Task.checkCancellation()
                return self.rescue
            }
        recovery.schedule = clock.schedule
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            throw NSError(domain: "TextRecognition.CRImageReaderError", code: 1)
        }, writeText: { _ in XCTFail(); return false }, recovery: recovery)
        defer { manager.dismiss() }
        manager.confirmRestart = { _ in confirmations += 1; return confirmations > 1 }
        manager.restart = {
            XCTAssertTrue(reaped)
            restarts += 1
        }
        var config = AirSnipConfig()
        config.ocr.autoCopy = true
        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)
        while held == nil { await Task.yield() }
        clock.advance(to: 9.9)
        XCTAssertFalse(manager.canRestartOCR)
        clock.advance(to: 10.1)
        XCTAssertTrue(manager.canRestartOCR)
        let action = try XCTUnwrap(manager.feedbackID)
        manager.restartOCR(for: UUID())
        manager.restartOCR(for: action)
        XCTAssertEqual(confirmations, 1)
        XCTAssertTrue(manager.isRecognizing)
        manager.restartOCR(for: action)
        manager.restartOCR(for: action)
        XCTAssertNil(manager.sourceImage)
        XCTAssertEqual(confirmations, 2)
        XCTAssertEqual(restarts, 0)
        held?.resume()
        let end = ContinuousClock.now + .seconds(2)
        while restarts == 0, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(restarts, 1)
        XCTAssertTrue(clock.pendingDeadlines.isEmpty)
    }
}

extension OCRRecoveryTests {
    func testReplacingAnUnavailableResultInsideTheConfirmationRevokesRestart() async throws {
        _ = NSApplication.shared
        var returnReplacement = false
        let recovery = OCRRecovery(verification: OCRVerification(capacity: { .init(available: nil, important: nil) },
            probe: { _ in .missingAnchors })) { _, _ in
                if returnReplacement { return .init(rawText: "replacement", paragraphText: "replacement") }
                throw OCRWorkerError.exit
            }
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            if returnReplacement { return .init(rawText: "replacement", paragraphText: "replacement") }
            throw NSError(domain: "TextRecognition.CRImageReaderError", code: 9)
        }, writeText: { _ in XCTFail(); return false }, recovery: recovery)
        defer { manager.dismiss() }
        var config = AirSnipConfig(language: .en)
        config.ocr.autoCopy = true
        let raster = try image()
        manager.recognizeAndPresent(rawSelectionImage: raster, anchorScreenPoint: nil, config: config)
        try await waitForEditRecognition(manager)
        XCTAssertTrue(manager.canRestartOCR)
        let old = try XCTUnwrap(manager.feedbackID)
        manager.restart = { XCTFail("Replaced result") }
        manager.confirmRestart = { [weak manager] _ in
            returnReplacement = true
            var replacementConfig = config
            replacementConfig.ocr.autoCopy = false
            replacementConfig.ocr.language = "en-US"
            manager?.recognizeAndPresent(rawSelectionImage: raster, anchorScreenPoint: nil, config: replacementConfig)
            return true
        }
        manager.restartOCR(for: old)
        manager.restartOCR(for: old)
        try await waitForEditRecognition(manager)
        XCTAssertEqual(manager.text, "replacement")
    }
}
