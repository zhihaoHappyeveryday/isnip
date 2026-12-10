import AppKit
import Carbon
import Combine
import SwiftUI
import XCTest
import AirSnipCore
@testable import AirSnipApp

@MainActor
final class LongshotLifecycleTests: XCTestCase {
    private enum EndAction {
        case save, cancel
    }

    @MainActor
    private final class SuspendedFrameReader {
        let requested = XCTestExpectation(description: "The frame reader is suspended")
        private(set) var requestCount = 0
        private(set) var continuation: CheckedContinuation<LongshotCaptureSource.Frame, Error>?

        func read(measuringOffset: Bool) async throws -> LongshotCaptureSource.Frame {
            XCTAssertFalse(measuringOffset)
            requestCount += 1
            guard requestCount == 1 else {
                XCTFail("An ended session requested another frame")
                throw LongshotCaptureSource.Failure.targetChanged
            }
            // Deliberately ignore cancellation until the test returns a frame or throws.
            return try await withCheckedThrowingContinuation {
                continuation = $0
                requested.fulfill()
            }
        }

        func resolve(_ result: Result<LongshotCaptureSource.Frame, Error>) {
            let waiting = continuation
            continuation = nil
            waiting?.resume(with: result)
        }
    }

    private let viewport = ASRect(x: 24, y: 40, width: 120, height: 96)

    private func screen() throws -> NSScreen {
        _ = NSApplication.shared
        return try XCTUnwrap(NSScreen.main)
    }

    private func pixels(_ value: UInt8) -> PixelBufferRGBA {
        PixelBufferRGBA(width: 120, height: 96, rgba: Array(repeating: [value, value, value, 255], count: 120 * 96)
            .flatMap { $0 })
    }

    private func frame(_ image: PixelBufferRGBA) -> LongshotCaptureSource.Frame {
        let selection = PixelRect(x: 0, y: 0, width: image.width, height: image.height)
        return LongshotCaptureSource.Frame(context: LongshotContext(image: image, selection: selection),
                                           position: nil, measurement: nil)
    }

    private func makeSession(
        initial: PixelBufferRGBA, reader: SuspendedFrameReader, target: WindowSnapCandidate? = nil
    ) throws -> LongshotSessionController {
        var config = AirSnipConfig()
        config.language = .en
        let session = LongshotSessionController(screen: try screen(), viewportTopDown: viewport, initialCrop: initial,
                                         targetWindow: target, config: config, autoStartScroll: false,
                                         frameReader: reader.read(measuringOffset:))
        session.hasRecordingPermission = { true }
        return session
    }

    private func visiblePanels(excluding existingWindows: Set<ObjectIdentifier>) -> [NSPanel] {
        NSApp.windows.compactMap { window in
            guard window.isVisible, !existingWindows.contains(ObjectIdentifier(window)) else { return nil }
            return window as? NSPanel
        }
    }

    private func assertClosed(_ panels: [NSPanel], file: StaticString = #filePath, line: UInt = #line) {
        for panel in panels {
            XCTAssertFalse(panel.isVisible, file: file, line: line)
            XCTAssertTrue(panel.ignoresMouseEvents, file: file, line: line)
            XCTAssertNil(panel.contentView, file: file, line: line)
        }
    }

    private func waitForExit(_ loop: Task<Void, Never>) async {
        let exited = expectation(description: "The original capture loop exited")
        let waiter = Task {
            await loop.value
            exited.fulfill()
        }
        defer { waiter.cancel() }
        await fulfillment(of: [exited], timeout: 5)
    }

    @MainActor
    private final class ScriptedSource: LongshotFrameSource {
        var frames: [LongshotCaptureSource.Frame]
        var waiting = XCTestExpectation(description: "Source waiting for a controlled reply")
        var reply: CheckedContinuation<LongshotCaptureSource.Frame, Error>?
        var wheels: [Int] = []
        var reads: [Bool] = []
        var restores = 0
        var unavailableAfterSeed = 0
        var changes: ScriptedChanges?
        var onWheel: ((Int) -> Void)?
        let selectedBodyHeight = 96
        let hasInnerViewportAnchor = false
        let positionTracksViewport = true

        init(_ frames: [LongshotCaptureSource.Frame]) { self.frames = frames }

        func capture(measuringOffset: Bool) async throws -> LongshotCaptureSource.Frame {
            reads.append(measuringOffset)
            if !frames.isEmpty { return frames.removeFirst() }
            if unavailableAfterSeed > 0 {
                unavailableAfterSeed -= 1
                throw LongshotCaptureSource.Failure.frameUnavailable
            }
            return try await withCheckedThrowingContinuation {
                reply = $0
                waiting.fulfill()
            }
        }
        func deliver(_ result: Result<LongshotCaptureSource.Frame, Error>) {
            reply?.resume(with: result)
            reply = nil
        }
        func postScroll(_ points: Int) -> Bool {
            wheels.append(points)
            onWheel?(points)
            return true
        }
        func observeScrollChanges() -> LongshotScrollChanges? { changes }
        func restorePosition(_ position: Double) async -> Bool { restores += 1; return false }
        func positionCursor() {}
        func rememberScrollAnchor(includeViewport: Bool) async throws {}
        func isAtEnd(_ position: Double?) -> Bool { false }
        func tryAnotherScrollPoint() -> Bool { false }
        func confirmViewport(from frame: LongshotCaptureSource.Frame, previousPosition: Double?) {}
        func resetScrollAnchor() {}
    }

    @MainActor
    private final class ScriptedChanges: LongshotScrollChanges {
        private(set) var isObserving = true
        private(set) var arms = 0
        private var first = true

        func arm() {
            XCTAssertTrue(isObserving)
            arms += 1
        }

        func wait(until deadline: ContinuousClock.Instant) async -> Bool {
            guard first else { return false }
            first = false
            return true
        }

        func stop() { isObserving = false }
    }

    private func page(_ offset: Int) -> LongshotCaptureSource.Frame {
        var rgba = [UInt8](repeating: 255, count: 120 * 96 * 4)
        for y in 0..<96 {
            for x in 0..<120 {
                let i = (y * 120 + x) * 4
                rgba[i] = UInt8(truncatingIfNeeded: (offset + y) * 13 + x)
                rgba[i + 1] = UInt8(truncatingIfNeeded: (offset + y) + x * 3)
                rgba[i + 2] = UInt8(truncatingIfNeeded: (offset + y) * 7)
            }
        }
        let base = frame(PixelBufferRGBA(width: 120, height: 96, rgba: rgba))
        return .init(context: base.context, position: Double(offset) / 1000,
                     measurement: offset == 0 ? nil : .init(offset: 16))
    }

    private func automaticSession(_ source: ScriptedSource) throws -> LongshotSessionController {
        var config = AirSnipConfig()
        config.language = .en
        let session = LongshotSessionController(screen: try screen(), viewportTopDown: viewport, initialCrop: pixels(41),
                                              config: config, autoStartScroll: true)
        session.makeSource = { _, _, _, _, _ in source }
        session.hasRecordingPermission = { true }
        session.hasAccessibilityPermission = { true }
        session.requestAccessibility = { XCTFail("Unexpected system authorization request"); return false }
        session.openAccessibilitySettings = { XCTFail("Unexpected authorization action") }
        session.pointerLocation = { NSPoint(x: -100000, y: -100000) }
        return session
    }

    func testBlockedFrameAndSourceCreationDoNotOwnTheSession() async throws {
        for blockSource in [false, true] {
            let reader = SuspendedFrameReader()
            var session: LongshotSessionController? = try blockSource ? automaticSession(ScriptedSource([])) : makeSession(initial: pixels(2), reader: reader)
            let requested = blockSource ? expectation(description: "source request") : reader.requested
            var waiting: CheckedContinuation<LongshotFrameSource, Error>?
            session?.makeSource = { _, _, _, _, _ in
                try await withCheckedThrowingContinuation { waiting = $0; requested.fulfill() }
            }
            weak let old = session
            session?.start(globalInput: false)
            await fulfillment(of: [requested], timeout: 3)
            session?.stopAndCleanup()
            session = nil
            // AppKit may retire the detached hosting graph on its next run-loop turn.
            for _ in 0..<50 where old != nil { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(old, "an uncancellable native request must not own the ended session")
            waiting?.resume(throwing: CancellationError())
            reader.resolve(.success(page(0)))
        }
    }

    func testAutomaticRollbackAndRestartWaitsCannotKeepTheOldSessionOrDeliverTwice() async throws {
        for failedReads in [0, 4, 7] {
            for lateError in [false, true] {
                let source = ScriptedSource([page(0)])
                source.unavailableAfterSeed = failedReads
                var session: LongshotSessionController? = try automaticSession(source)
                weak let old = session
                var deliveries = 0
                session?.onFinishCopy = { _, _ in deliveries += 1 }
                session?.start(globalInput: false)
                let loop = try XCTUnwrap(session?.captureLoopTask)
                await fulfillment(of: [source.waiting], timeout: 6)
                XCTAssertEqual(source.restores, failedReads == 0 ? 0 : 1)
                XCTAssertEqual(source.reads.last, failedReads != 7)
                session?.finishAndCopy()
                session = nil
                for _ in 0..<50 where old != nil { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertNil(old)
                source.deliver(lateError ? .failure(LongshotCaptureSource.Failure.targetChanged) : .success(page(16)))
                await waitForExit(loop)
                XCTAssertEqual(deliveries, 1)
            }
        }
    }

    func testNewWheelAcrossManualMatchDeadlineIsConsumedOnceWithoutCatchUp() async throws {
        let first = page(0), second = page(16), third = page(32)
        var frames = [first, second, third], reads = 0
        let session = LongshotSessionController(screen: try screen(), viewportTopDown: viewport, initialCrop: first.image,
                targetWindow: nil, config: AirSnipConfig(), autoStartScroll: false, frameReader: { _ in
                    reads += 1
                    guard !frames.isEmpty else { throw CancellationError() }
                    return frames.removeFirst()
                })
        let entered = expectation(description: "Frame has arrived and its match is suspended")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); session.stopAndCleanup() }
        session.hasRecordingPermission = { true }
        var now = 10.0, delays = 0
        session.uptime = { now }
        session.manualDelay = { delays += 1; now += delays == 3 ? 1 : 0.1 }
        session.start(globalInput: false)
        await session.captureLoopTask?.value
        session.matches.beforeCompute = { entered.fulfill(); release.wait() }
        session.receivedManualScroll()
        await fulfillment(of: [entered], timeout: 3)
        now = 11.2
        session.receivedManualScroll()
        session.receivedManualScroll()
        session.matches.beforeCompute = {}
        XCTAssertEqual(reads, 2)
        release.signal()
        await session.captureLoopTask?.value
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(session.segmentCount, 2)
        XCTAssertEqual(session.matchApplications, 2)
        XCTAssertNil(session.captureLoopTask)
    }

    func testManualSamplingSleepsUntilAnEventAndStopsAtTheVirtualDeadline() async throws {
        var now = 10.0, reads: [Double] = [], waits = 0
        let seed = page(0)
        let session = LongshotSessionController(screen: try screen(), viewportTopDown: viewport, initialCrop: seed.image,
                                               targetWindow: nil, config: AirSnipConfig(), autoStartScroll: false,
                                               frameReader: { _ in reads.append(now); return seed })
        defer { session.stopAndCleanup() }
        session.hasRecordingPermission = { true }
        session.uptime = { now }
        session.manualDelay = { waits += 1; now += 0.1 }
        session.start(globalInput: false)
        await session.captureLoopTask?.value
        XCTAssertEqual(reads.count, 1)
        now += 30
        XCTAssertEqual(waits, 0)
        XCTAssertNil(session.captureLoopTask)
        session.receiveWheel(delta: 7, phase: [], momentum: [], tag: AccessibilityService.syntheticScrollEventTag)
        session.receiveWheel(delta: 0.4, phase: [], momentum: [], tag: nil)
        XCTAssertNil(session.captureLoopTask)
        session.receiveWheel(delta: 0.1, phase: .changed, momentum: [], tag: nil)
        session.receiveWheel(delta: 0.1, phase: [], momentum: .changed, tag: nil)
        session.receiveWheel(delta: 4, phase: [], momentum: [], tag: nil)
        await session.captureLoopTask?.value
        XCTAssertEqual(reads.count, 9)
        XCTAssertEqual(waits, 9)
        XCTAssertNil(session.captureLoopTask)
        for (a, b) in zip(reads, reads.dropFirst()) { XCTAssertGreaterThanOrEqual(b - a, 0.09999) }
    }

    func testLossDuringAXRebuildKeepsConfirmedSingleFrame() async throws {
        let first = ScriptedSource([page(0)])
        let replacement = ScriptedSource([])
        let session = try automaticSession(first)
        defer { session.stopAndCleanup(); replacement.deliver(.failure(CancellationError())) }
        var sources = [first, replacement]
        session.makeSource = { _, _, _, _, _ in sources.removeFirst() }
        var ax = false, checks = 0
        session.hasAccessibilityPermission = { checks += 1; return ax }
        session.requestAccessibility = { false }
        let notifications = NotificationCenter()
        session.activationNotifications = notifications
        session.activatedBundleID = { $0.object as? String }
        func activate(_ bundle: String) {
            notifications.post(name: NSWorkspace.didActivateApplicationNotification, object: bundle)
        }
        let accepted = expectation(description: "Confirmed single frame while awaiting AX")
        let preview = session.$thumbnailImage.dropFirst().prefix(1).sink { _ in accepted.fulfill() }
        session.start(globalInput: false)
        await fulfillment(of: [accepted], timeout: 3)
        preview.cancel()
        XCTAssertTrue(session.needsAccessibilityAuth)
        session.openAccessibilitySettings = {}
        let initial = checks
        activate("third.party")
        XCTAssertEqual(checks, initial)
        session.openAccessibilityAuthorization()
        activate("com.apple.systempreferences")
        XCTAssertEqual(checks, initial)
        activate("third.party")
        XCTAssertEqual(checks, initial + 1)
        activate("third.party")
        XCTAssertEqual(checks, initial + 1)
        session.openAccessibilityAuthorization()
        ax = true
        activate("third.party")
        await fulfillment(of: [replacement.waiting], timeout: 3)
        let loop = try XCTUnwrap(session.captureLoopTask)
        session.hasRecordingPermission = { false }
        replacement.deliver(.failure(LongshotCaptureSource.Failure.targetChanged))
        await waitForExit(loop)
        XCTAssertTrue(session.exportOnly)
        XCTAssertFalse(session.needsAccessibilityAuth)
        var output: PixelBufferRGBA?
        session.onFinishCopy = { image, _ in output = PixelBufferRGBA(cgImage: image) }
        session.finishAndCopy()
        XCTAssertTrue(output == page(0).image)
    }

    func testConfirmedExportFailuresKeepPreviewAndPanelsForRetryEvenAfterPermissionLoss() async throws {
        for loss in [false, true] {
            let source = ScriptedSource([page(0), page(16), page(32)])
            let session = try automaticSession(source)
            let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
            defer { session.stopAndCleanup(); source.deliver(.failure(CancellationError())) }
            session.start(globalInput: false)
            let loop = try XCTUnwrap(session.captureLoopTask)
            await fulfillment(of: [source.waiting], timeout: 4)
            let panels = visiblePanels(excluding: existing)
            let height = session.pixelHeight
            XCTAssertEqual(height, 128)
            XCTAssertEqual(session.segmentCount, 2)
            let thumbnail = session.thumbnailImage
            let wheelCount = source.wheels.count
            if loss {
                session.hasRecordingPermission = { false }
                source.deliver(.failure(LongshotCaptureSource.Failure.frameUnavailable))
                await waitForExit(loop)
                XCTAssertTrue(session.exportOnly)
                session.hasRecordingPermission = { true }
                session.toggleAutoScroll()
                session.beginAutoScrolling()
                session.openAccessibilityAuthorization()
                session.receivedManualScroll()
                XCTAssertNil(session.captureLoopTask)
                XCTAssertEqual(source.wheels.count, wheelCount)
            }
            let export = session.exportBuffer
            let image = session.makeExportImage
            var saved: [CGImage] = []
            session.onFinishSave = { output, _, _ in
                self.assertClosed(panels)
                saved.append(output)
            }
            session.onCancel = { XCTFail("Export failure cancelled the session") }
            for failBuffer in [true, false] {
                session.exportBuffer = failBuffer ? { _ in nil } : export
                session.makeExportImage = failBuffer ? image : { _ in nil }
                session.finishAndSave()
                XCTAssertTrue(saved.isEmpty)
                XCTAssertTrue(panels.allSatisfy(\.isVisible))
                XCTAssertTrue(session.thumbnailImage === thumbnail)
                XCTAssertEqual(session.statusHint, loss ? "Export only" : "Retry")
                session.receivedManualScroll()
                XCTAssertNil(session.captureLoopTask)
            }
            if !loss {
                source.deliver(.success(page(48)))
                await waitForExit(loop)
                XCTAssertEqual(session.pixelHeight, height)
            }
            session.exportBuffer = export
            session.makeExportImage = image
            session.finishAndSave()
            session.finishAndSave()
            XCTAssertEqual(saved.count, 1)
            XCTAssertEqual(saved.first?.height, 128)
        }
    }

    func testExplicitResumeAfterFailedExportCanStillFollowManualScrollWithoutAX() async throws {
        let source = ScriptedSource([page(0)])
        let session = try automaticSession(source)
        defer { session.stopAndCleanup(); source.deliver(.failure(CancellationError())) }
        session.start(globalInput: false)
        let first = try XCTUnwrap(session.captureLoopTask)
        await fulfillment(of: [source.waiting], timeout: 3)
        session.exportBuffer = { _ in nil }
        session.finishAndSave()
        source.deliver(.success(page(16)))
        await waitForExit(first)

        session.hasAccessibilityPermission = { false }
        session.requestAccessibility = { false }
        source.frames = [page(0)]
        let wheels = source.wheels
        session.toggleAutoScroll()
        await waitForExit(try XCTUnwrap(session.captureLoopTask))
        XCTAssertNil(session.captureLoopTask, "Idle manual mode has no polling task")
        let append = expectation(description: "Manual wheel appended verified rows")
        let preview = session.$segmentCount.filter { $0 == 1 }.first().sink { _ in append.fulfill() }
        source.frames = [page(16)]
        session.receivedManualScroll()
        await fulfillment(of: [append], timeout: 3)
        preview.cancel()
        XCTAssertEqual(source.wheels, wheels)
    }

    func testResultCopyShortcutTakesPriorityOverTheLongshotLocalMonitor() async throws {
        let restoreMenu = useStandardEditMenu()
        defer { restoreMenu() }
        let seed = page(0)
        var config = AirSnipConfig()
        config.ocr.autoCopy = false
        config.showCompletionToast = false
        let session = LongshotSessionController(
            screen: try screen(), viewportTopDown: viewport, initialCrop: seed.image, targetWindow: nil,
            config: config, autoStartScroll: false, frameReader: { _ in seed }
        )
        session.hasRecordingPermission = { true }
        var images = 0
        session.onFinishCopy = { _, _ in images += 1 }
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        session.start(globalInput: false)
        defer { session.stopAndCleanup() }
        let controls = try XCTUnwrap(visiblePanels(excluding: existing).first {
            $0.contentView is NSHostingView<LongshotControlBarView>
        })
        await session.captureLoopTask?.value

        var copies: [String] = []
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            .init(rawText: "Result text", paragraphText: "Result text")
        }, writeText: { copies.append($0); return true })
        let panels = Set(NSApp.windows.map(ObjectIdentifier.init))
        manager.recognizeAndPresent(rawSelectionImage: try XCTUnwrap(seed.image.makeCGImage()),
                                    anchorScreenPoint: nil, config: config)
        defer { manager.dismiss() }
        let result = try XCTUnwrap(visiblePanels(excluding: panels).first)
        try await waitForEditWindow(result)
        try await waitForEditRecognition(manager)
        try sendEditKey(kVK_ANSI_C, "C", to: result, modifiers: [.command, .shift])
        XCTAssertEqual(copies, ["Result text"])
        XCTAssertEqual(images, 0)
        XCTAssertTrue(controls.isVisible)

        controls.makeKeyAndOrderFront(nil)
        try await waitForEditWindow(controls)
        try sendEditKey(kVK_ANSI_C, "c", to: controls)
        XCTAssertEqual(images, 1)
        XCTAssertFalse(controls.isVisible)
    }

    private func sendKey(_ code: Int, text: String, modifiers: NSEvent.ModifierFlags = []) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: 0, windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: false, keyCode: UInt16(code)))
        NSApp.sendEvent(event)
    }

    private func clickUndoOnEnglishControlBar(in panels: [NSPanel]) throws {
        let panel = try XCTUnwrap(panels.first { $0.contentView is NSHostingView<LongshotControlBarView> })
        let restoreAX = LocalAccessibility.enable()
        defer { restoreAX() }
        panel.contentView?.layoutSubtreeIfNeeded()
        let undo = try XCTUnwrap(LocalAccessibility.matches(in: panel) {
            LocalAccessibility.value("accessibilityLabel", on: $0) as? String == "Undo last segment"
        }.first)
        let frame = try XCTUnwrap(LocalAccessibility.value("accessibilityFrame", on: undo) as? NSValue).rectValue
        let location = panel.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
            panel.sendEvent(event)
        }
    }

    func testReplacementRunWaitsForPhysicalFrameReadToRetire() async throws {
        let firstRead = expectation(description: "old frame is in flight")
        let nextRead = expectation(description: "new frame can start")
        var held: CheckedContinuation<LongshotCaptureSource.Frame, Error>?
        var reads = 0, active = 0, peak = 0
        let frame = page(0)
        let session = LongshotSessionController(screen: try screen(), viewportTopDown: viewport, initialCrop: frame.image,
            targetWindow: nil, config: AirSnipConfig(), autoStartScroll: false, frameReader: { _ in
                reads += 1
                active += 1
                peak = max(peak, active)
                defer { active -= 1 }
                if reads == 1 {
                    return try await withCheckedThrowingContinuation { held = $0; firstRead.fulfill() }
                }
                nextRead.fulfill()
                return frame
            })
        defer { session.stopAndCleanup(); held?.resume(throwing: CancellationError()) }
        session.hasRecordingPermission = { true }
        session.hasAccessibilityPermission = { true }
        session.start(globalInput: false)
        await fulfillment(of: [firstRead], timeout: 3)
        session.beginAutoScrolling(initialDelayMs: 0)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !session.matches.hasWaiter && reads == 1 && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(session.matches.hasWaiter)
        held?.resume(throwing: CancellationError())
        held = nil
        await fulfillment(of: [nextRead], timeout: 3)
        XCTAssertEqual(peak, 1)
    }

    func testPermissionRevokedDuringMatchPreservesConfirmedFrame() async throws {
        let source = ScriptedSource([page(0), page(16)])
        let session = try automaticSession(source)
        let entered = expectation(description: "matching")
        let release = DispatchSemaphore(value: 0)
        session.matches.beforeCompute = { entered.fulfill(); release.wait() }
        defer { release.signal(); session.stopAndCleanup(); source.deliver(.failure(CancellationError())) }
        session.start(globalInput: false)
        let task = try XCTUnwrap(session.captureLoopTask)
        await fulfillment(of: [entered], timeout: 5)
        session.hasRecordingPermission = { false }
        release.signal()
        await waitForExit(task)
        XCTAssertEqual(session.matchApplications, 0)
        XCTAssertEqual(session.segmentCount, 0)
        XCTAssertEqual(session.statusHint, "Export only")
    }

    func testUndoWhileBackgroundMatchIsBlockedDoesNotApplyItsLatePixels() async throws {
        let source = ScriptedSource([page(0), page(16)])
        let session = try automaticSession(source)
        let entered = expectation(description: "matching off the UI thread")
        let release = DispatchSemaphore(value: 0)
        session.matches.beforeCompute = {
            XCTAssertFalse(Thread.isMainThread)
            entered.fulfill()
            release.wait()
        }
        defer { release.signal(); session.stopAndCleanup(); source.deliver(.failure(CancellationError())) }
        session.start(globalInput: false)
        let run = try XCTUnwrap(session.captureLoopTask)
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertTrue(session.undoAvailable)
        session.undoLastSegment()
        let height = session.pixelHeight
        release.signal()
        await waitForExit(run)
        XCTAssertEqual(session.pixelHeight, height)
        XCTAssertEqual(session.matchApplications, 0)
        XCTAssertEqual(session.segmentCount, 0)
        XCTAssertFalse(session.undoAvailable)
    }

    func testPendingWheelPauseAndUndoAreDifferentAndResumeVerifiesBeforeScrolling() async throws {
        for segments in [0, 1] {
            for undo in [false, true] {
                let source = ScriptedSource(segments == 0 ? [page(0)] : [page(0), page(16)])
                let session = try automaticSession(source)
                defer { session.stopAndCleanup(); source.deliver(.failure(CancellationError())) }
                let previousWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
                session.start(globalInput: false)
                let original = try XCTUnwrap(session.captureLoopTask)
                await fulfillment(of: [source.waiting], timeout: 3)
                XCTAssertEqual(session.segmentCount, segments)
                XCTAssertTrue(session.undoAvailable)
                let sent = source.wheels.count
                try sendKey(kVK_Space, text: " ")
                XCTAssertFalse(session.isAutoScrolling)
                if !undo {
                    source.deliver(.success(page(16 * (segments + 1))))
                    await waitForExit(original)
                    XCTAssertEqual(session.segmentCount, segments + 1)
                    XCTAssertEqual(source.wheels.count, sent)
                    continue
                }
                if segments == 0 {
                    let panels = visiblePanels(excluding: previousWindows)
                    try clickUndoOnEnglishControlBar(in: panels)
                } else {
                    try sendKey(kVK_ANSI_Z, text: "z", modifiers: .command)
                }
                XCTAssertEqual(session.segmentCount, 0)
                XCTAssertFalse(session.undoAvailable)
                let preview = session.thumbnailImage
                let hint = session.statusHint
                session.receivedManualScroll()
                XCTAssertNil(session.captureLoopTask)
                source.deliver(segments == 0 ? .success(page(16)) : .failure(LongshotCaptureSource.Failure.targetChanged))
                await waitForExit(original)
                XCTAssertTrue(session.thumbnailImage === preview)
                XCTAssertEqual(session.statusHint, hint)

                source.waiting = expectation(description: "Verify page before posting any new wheel")
                try sendKey(kVK_Space, text: " ")
                let resume = try XCTUnwrap(session.captureLoopTask)
                await fulfillment(of: [source.waiting], timeout: 3)
                XCTAssertEqual(source.wheels.count, sent)
                XCTAssertEqual(source.reads.last, false)
                if segments == 0 {
                    source.waiting = expectation(description: "Verified resume posts one new step")
                    source.deliver(.success(page(0)))
                    await fulfillment(of: [source.waiting], timeout: 3)
                    XCTAssertEqual(source.wheels.count, sent + 1)
                    session.stopAndCleanup()
                    source.deliver(.failure(CancellationError()))
                } else {
                    source.deliver(.success(frame(pixels(3))))
                }
                await waitForExit(resume)
                if segments != 0 {
                    XCTAssertEqual(source.restores, 1)
                    XCTAssertEqual(source.wheels.count, sent)
                    XCTAssertTrue(session.statusHint.contains("confirm"))
                }
            }
        }
    }

    func testFrameFailuresUseCurrentPermissionRatherThanTheErrorName() async throws {
        for denied in [false, true] {
            for error in [LongshotCaptureSource.Failure.frameUnavailable, .targetChanged] {
                let started = expectation(description: "First live read")
                var firstReply: CheckedContinuation<Void, Never>?
                var reads = 0
                var config = AirSnipConfig()
                config.language = .en
                let session = LongshotSessionController(screen: try screen(), viewportTopDown: viewport, initialCrop: pixels(30),
                    targetWindow: nil, config: config, autoStartScroll: false, frameReader: { _ in
                        reads += 1
                        if reads == 1 {
                            await withCheckedContinuation { firstReply = $0; started.fulfill() }
                        }
                        throw error
                    })
                var cancelled = 0
                session.onCancel = { cancelled += 1 }
                session.hasRecordingPermission = { true }
                session.start(globalInput: false)
                let loop = try XCTUnwrap(session.captureLoopTask)
                await fulfillment(of: [started], timeout: 3)
                session.hasRecordingPermission = { !denied }
                firstReply?.resume()
                await waitForExit(loop)
                XCTAssertEqual(cancelled, denied ? 1 : 0)
                if !denied {
                    let expected = error == .targetChanged ? "Window changed" : "Could not read"
                    XCTAssertTrue(session.statusHint.contains(expected))
                }
                session.stopAndCleanup()
            }
        }
    }

    func testRestartPreflightLosesPermissionAfterOneConfirmedFrame() async throws {
        let read = SuspendedFrameReader()
        let session = try makeSession(initial: pixels(31), reader: read)
        defer { session.stopAndCleanup() }
        let accepted = expectation(description: "Live pixels accepted")
        let subscription = session.$thumbnailImage.dropFirst().prefix(1).sink { _ in accepted.fulfill() }
        session.start(globalInput: false)
        let loop = try XCTUnwrap(session.captureLoopTask)
        await fulfillment(of: [read.requested], timeout: 3)
        read.resolve(.success(page(0)))
        await fulfillment(of: [accepted], timeout: 3)
        subscription.cancel()
        session.hasRecordingPermission = { false }
        session.hasAccessibilityPermission = { XCTFail("Do not authorize AX after recording loss"); return false }
        session.toggleAutoScroll()
        await waitForExit(loop)
        XCTAssertTrue(session.exportOnly)
        XCTAssertEqual(session.segmentCount, 0)
        XCTAssertEqual(session.statusHint, "Export only")
        session.onFinishOCR = { image in XCTAssertTrue(PixelBufferRGBA(cgImage: image) == self.page(0).image) }
        session.finishAndOCR()
    }

    func testPermissionLossBeforeFirstFrameNeverDeliversPlaceholder() async throws {
        let reader = SuspendedFrameReader()
        let session = try makeSession(initial: pixels(30), reader: reader)
        var cancelled = 0
        session.onCancel = { cancelled += 1 }
        session.hasRecordingPermission = { false }
        session.start(globalInput: false)
        await session.captureLoopTask?.value
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(reader.requestCount, 0)
        session.finishAndCopy()
    }

    func testDirectCleanupIsTerminalAndDoesNotNotify() throws {
        let session = LongshotSessionController(screen: try screen(), viewportTopDown: viewport,
                                                initialCrop: pixels(40), config: AirSnipConfig())
        defer { session.stopAndCleanup() }
        var callbacks: [String] = []
        session.onFinishCopy = { _, _ in callbacks.append("copy") }
        session.onCancel = { callbacks.append("cancel") }
        session.onSpeedChanged = { _ in callbacks.append("speed") }

        session.stopAndCleanup()
        session.finishAndCopy()
        session.cancel()
        session.cycleScrollSpeed()
        session.stopAndCleanup()

        XCTAssertTrue(callbacks.isEmpty)
        XCTAssertNil(session.onFinishCopy)
        XCTAssertNil(session.onCancel)
        XCTAssertNil(session.onSpeedChanged)
    }

    func testSaveDiscardsLateFrame() async throws {
        try await assertEndsWhileFrameIsPending(.save, returning: .success(frame(pixels(180))))
    }

    func testSaveDiscardsLateErrorWithoutRetrying() async throws {
        try await assertEndsWhileFrameIsPending(.save, returning: .failure(LongshotCaptureSource.Failure.frameUnavailable))
    }

    func testCancelDiscardsLateFrame() async throws {
        try await assertEndsWhileFrameIsPending(.cancel, returning: .success(frame(pixels(180))))
    }

    func testCancelDiscardsLateErrorWithoutChangingHint() async throws {
        try await assertEndsWhileFrameIsPending(.cancel, returning: .failure(LongshotCaptureSource.Failure.targetChanged))
    }

    private func assertEndsWhileFrameIsPending(
        _ action: EndAction, returning result: Result<LongshotCaptureSource.Frame, Error>
    ) async throws {
        let initial = pixels(40)
        let reader = SuspendedFrameReader()
        let session = try makeSession(initial: initial, reader: reader)
        defer {
            session.stopAndCleanup()
            reader.resolve(.failure(CancellationError()))
        }
        let existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        session.start(globalInput: false)
        let panels = visiblePanels(excluding: existingWindows)
        XCTAssertEqual(panels.count, 3)
        XCTAssertTrue(panels.allSatisfy { !$0.isReleasedWhenClosed && $0.contentView != nil })
        let loop = try XCTUnwrap(session.captureLoopTask)
        await fulfillment(of: [reader.requested], timeout: 5)
        XCTAssertNotNil(reader.continuation)

        let hint = session.statusHint
        weak let thumbnail = session.thumbnailImage
        let speed = session.scrollSpeed
        var callbacks: [String] = []

        func tryReentry() {
            session.finishAndSave(forceDialog: true)
            session.finishAndCopy()
            session.finishAndAnnotate()
            session.finishAndOCR()
            session.cancel()
            session.start(globalInput: false)
            session.toggleAutoScroll()
            session.pauseAutoScrolling(customHint: "Late pause")
            session.cycleScrollSpeed()
            session.undoLastSegment()
        }

        func verifyTeardownInCallback() {
            XCTAssertNil(session.thumbnailImage)
            assertClosed(panels)
            XCTAssertTrue(loop.isCancelled)
            XCTAssertNil(session.captureLoopTask)
            XCTAssertNil(session.onFinishSave)
            XCTAssertNil(session.onFinishCopy)
            XCTAssertNil(session.onFinishEdit)
            XCTAssertNil(session.onFinishOCR)
            XCTAssertNil(session.onSpeedChanged)
            XCTAssertNil(session.onCancel)
            if callbacks.count == 1 { tryReentry() }
        }

        session.onFinishSave = { image, _, forceDialog in
            callbacks.append("save")
            XCTAssertTrue(forceDialog)
            XCTAssertTrue(PixelBufferRGBA(cgImage: image) == initial)
            verifyTeardownInCallback()
        }
        session.onCancel = {
            callbacks.append("cancel")
            verifyTeardownInCallback()
        }
        session.onFinishCopy = { _, _ in callbacks.append("copy") }
        session.onFinishEdit = { _, _, _ in callbacks.append("annotate") }
        session.onFinishOCR = { _ in callbacks.append("ocr") }
        session.onSpeedChanged = { _ in callbacks.append("speed") }

        switch action {
        case .save: session.finishAndSave(forceDialog: true)
        case .cancel: session.cancel()
        }
        let expectedCallbacks = [action == .save ? "save" : "cancel"]
        XCTAssertEqual(callbacks, expectedCallbacks, "The callback is synchronous, before the frame reader returns")
        XCTAssertNotNil(reader.continuation)
        tryReentry()

        reader.resolve(result)
        await waitForExit(loop)

        XCTAssertEqual(callbacks, expectedCallbacks)
        XCTAssertEqual(reader.requestCount, 1)
        XCTAssertEqual(session.statusHint, hint)
        XCTAssertNil(session.thumbnailImage)
        XCTAssertNil(thumbnail)
        XCTAssertEqual(session.pixelHeight, initial.height)
        XCTAssertEqual(session.segmentCount, 0)
        XCTAssertEqual(session.scrollSpeed, speed)
        XCTAssertFalse(session.isAutoScrolling)
        XCTAssertNil(session.captureLoopTask)
        assertClosed(panels)
        XCTAssertTrue(visiblePanels(excluding: existingWindows).isEmpty)
    }

    func testKnownTargetWaitsForLiveFrameBeforeExporting() async throws {
        let initial = pixels(40)
        let live = pixels(180)
        let reader = SuspendedFrameReader()
        let target = WindowSnapCandidate(windowID: 42, rect: viewport, isMaximizedLike: false)
        let session = try makeSession(initial: initial, reader: reader, target: target)
        defer {
            session.stopAndCleanup()
            reader.resolve(.failure(CancellationError()))
        }
        let existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        session.start(globalInput: false)
        let panels = visiblePanels(excluding: existingWindows)
        XCTAssertEqual(panels.count, 3)
        let loop = try XCTUnwrap(session.captureLoopTask)
        await fulfillment(of: [reader.requested], timeout: 5)
        var copied: [PixelBufferRGBA] = []
        session.onFinishCopy = { image, _ in
            self.assertClosed(panels)
            if let pixels = PixelBufferRGBA(cgImage: image) { copied.append(pixels) }
        }

        session.finishAndCopy()
        XCTAssertTrue(copied.isEmpty)
        XCTAssertEqual(session.statusHint, "Reading the selected area")
        XCTAssertTrue(panels.allSatisfy(\.isVisible))
        XCTAssertFalse(loop.isCancelled)

        let accepted = expectation(description: "The session accepted the first live frame")
        let preview = session.$thumbnailImage.dropFirst().prefix(1).sink { _ in accepted.fulfill() }
        defer { preview.cancel() }
        reader.resolve(.success(frame(live)))
        await fulfillment(of: [accepted], timeout: 5)
        session.finishAndCopy()
        XCTAssertTrue(copied == [live])
        XCTAssertNil(session.captureLoopTask)
        await waitForExit(loop)
    }

    func testKnownTargetCanCancelBeforeLiveFrame() async throws {
        let reader = SuspendedFrameReader()
        let target = WindowSnapCandidate(windowID: 42, rect: viewport, isMaximizedLike: false)
        let session = try makeSession(initial: pixels(40), reader: reader, target: target)
        defer {
            session.stopAndCleanup()
            reader.resolve(.failure(CancellationError()))
        }
        session.start(globalInput: false)
        let loop = try XCTUnwrap(session.captureLoopTask)
        await fulfillment(of: [reader.requested], timeout: 5)
        var cancelled = false
        session.onCancel = { cancelled = true }
        session.cancel()
        XCTAssertTrue(cancelled)
        XCTAssertTrue(loop.isCancelled)
        reader.resolve(.success(frame(pixels(180))))
        await waitForExit(loop)
    }

    func testHotkeyFallbackUsesTheSameBindingsAndYieldsEditingKeys() throws {
        let batch = LongshotSessionController.HotkeyBatch()
        let registered = Set(batch.registrations.map(\.id))
        func action(_ key: Int, _ flags: NSEvent.ModifierFlags = [], global: Bool = false, editing: Bool = false) throws
            -> LongshotSessionController.HotkeyBatch.Action? {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                                       timestamp: 0, windowNumber: 0, context: nil, characters: "",
                                                       charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(key)))
            return batch.action(for: event, fromGlobal: global, editing: editing, registered: registered)
        }

        XCTAssertEqual(try action(kVK_Return, .option), .saveWithDialog)
        XCTAssertNil(try action(kVK_ANSI_KeypadEnter, .option, global: true))
        XCTAssertEqual(try action(kVK_ANSI_S, [.control, .option, .shift], global: true), .saveWithDialog)
        XCTAssertNil(try action(kVK_ANSI_S, [.command, .option, .shift], global: true))
        XCTAssertNil(try action(kVK_ANSI_C, [.command, .shift], editing: true))
        XCTAssertEqual(try action(kVK_ANSI_Z, .control, global: true), .undo)
        XCTAssertEqual(try action(kVK_ANSI_T, .shift, global: true), .ocr)
        XCTAssertNil(try action(kVK_Space, .shift))
    }

    func testQueuedEnterIDCannotMapToNextSessionsSaveAction() throws {
        let previous = LongshotSessionController.HotkeyBatch()
        let next = LongshotSessionController.HotkeyBatch()
        let previousEnter = try XCTUnwrap(previous.registrations.first { $0.keyCode == kVK_Return && $0.modifiers.isEmpty })
        let nextEnter = try XCTUnwrap(next.registrations.first { $0.keyCode == kVK_Return && $0.modifiers.isEmpty })
        XCTAssertEqual(previous.action(for: previousEnter.id), .save)
        XCTAssertNil(next.action(for: previousEnter.id))
        XCTAssertEqual(next.action(for: nextEnter.id), .save)
    }
}

extension LongshotLifecycleTests {
    func testROIWakeWithoutDisplacementRetiresObservationAndFallsBack() async throws {
        let source = ScriptedSource([page(0), page(0), page(16)])
        let changes = ScriptedChanges()
        source.changes = changes
        let session = try automaticSession(source)
        defer { session.stopAndCleanup(); source.deliver(.failure(CancellationError())) }
        session.start(globalInput: false)
        let run = try XCTUnwrap(session.captureLoopTask)
        await fulfillment(of: [source.waiting], timeout: 4)
        XCTAssertEqual(changes.arms, 1)
        XCTAssertFalse(changes.isObserving, "A contradictory wake retires the observer for this run")
        XCTAssertEqual(source.reads, [false, true, true, true])
        XCTAssertEqual(source.wheels.count, 2, "No additional wheel from a redundant ROI wake")
        XCTAssertEqual(session.segmentCount, 1)
        session.toggleAutoScroll()
        source.deliver(.success(page(32)))
        await waitForExit(run)
        XCTAssertEqual(source.wheels.count, 2)
    }

    func testPauseDetachesActiveROIBeforeProbeReturns() async throws {
        let source = ScriptedSource([page(0)])
        let changes = ScriptedChanges()
        source.changes = changes
        let session = try automaticSession(source)
        defer { session.stopAndCleanup(); source.deliver(.failure(CancellationError())) }
        session.start(globalInput: false)
        let run = try XCTUnwrap(session.captureLoopTask)
        await fulfillment(of: [source.waiting], timeout: 4)
        XCTAssertTrue(changes.isObserving)
        session.toggleAutoScroll()
        XCTAssertFalse(changes.isObserving)
        source.frames.append(page(16))
        source.deliver(.success(page(0)))
        await waitForExit(run)
        XCTAssertEqual(source.wheels.count, 1)
    }

    func testBenchmarkROIHintVersusSingleFrameSettle() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ISNIP_RUN_3C_BENCH"] == "1", "Opt-in paired scroll benchmark")
        let scale = try screen().backingScaleFactor
        var times = [Bool: [Double]]()
        for round in 0..<10 {
            for useHint in (round.isMultiple(of: 2) ? [false, true] : [true, false]) {
                let source = ScriptedSource([page(0)])
                let changes = useHint ? ScriptedChanges() : nil
                source.changes = changes
                let session = try automaticSession(source)
                var posted: UInt64 = 0
                var resultTime: Double?
                let nextWheel = expectation(description: "First confirmed scroll step")
                source.onWheel = { [weak source, weak self] points in
                    guard let source, let self else { return }
                    if posted == 0 {
                        posted = DispatchTime.now().uptimeNanoseconds
                        let offset = Int((CGFloat(points) * scale).rounded())
                        let page = self.page(offset)
                        let verified = LongshotCaptureSource.Frame(context: page.context, position: page.position,
                                                                  measurement: .init(offset: offset))
                        source.frames = useHint ? [verified, verified] : [verified]
                    } else if resultTime == nil {
                        resultTime = Double(DispatchTime.now().uptimeNanoseconds - posted) / 1e6
                        nextWheel.fulfill()
                    }
                }
                session.start(globalInput: false)
                let loop = try XCTUnwrap(session.captureLoopTask)
                await fulfillment(of: [nextWheel], timeout: 4)
                let segments = session.segmentCount
                session.stopAndCleanup()
                source.deliver(.failure(CancellationError()))
                await waitForExit(loop)
                XCTAssertEqual(segments, 1)
                XCTAssertFalse(changes?.isObserving ?? false)
                times[useHint, default: []].append(try XCTUnwrap(resultTime))
            }
        }
        for (useHint, samples) in times {
            let sorted = samples.sorted()
            print("[3C-05] scripted hint=\(useHint) n=\(sorted.count) P50=\(sorted[sorted.count / 2]) P95=\(sorted.last!) max=\(sorted.last!) ms")
        }
        print("[3C-05] physical screen capture preflight=\(CGPreflightScreenCaptureAccess())")
    }
}

extension LongshotLifecycleTests {
    func testOptInPhysicalROIStreamRetiresBetweenTenWindowsUpdates() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ISNIP_RUN_3C_BENCH"] == "1", "Opt-in live ROI test")
        try XCTSkipUnless(CGPreflightScreenCaptureAccess(), "No Screen Recording authorization for the isolated test process")
        let screen = try screen()
        let visible = screen.visibleFrame
        let window = NSWindow(contentRect: NSRect(x: visible.midX - 120, y: visible.midY - 90, width: 240, height: 180),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .white
        window.hasShadow = false
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        let id = UInt32(window.windowNumber)
        let global = try XCTUnwrap(ScreenCaptureService.queryOnScreenWindowsGlobalTopDown().first { $0.windowID == id }?.globalRectTopDown)
        let origin = AccessibilityService.globalCGPoint(on: screen, localTopDownPoint: ASPoint(0, 0))
        let local = ASRect(x: global.x - origin.x, y: global.y - origin.y, width: global.width, height: global.height)
        let target = WindowSnapCandidate(windowID: id, rect: local, isMaximizedLike: false)
        let roi = ASRect(x: local.x + 24, y: local.y + 24, width: 144, height: 96)
        let scale = screen.backingScaleFactor
        let size = CGSize(width: roi.width * scale, height: roi.height * scale)
        let source = try await LongshotCaptureSource(screen: screen, viewport: roi, size: size,
                                                     targetWindow: target, excludingWindowNumbers: [])
        var starts: [Double] = [], changes: [Double] = []
        for round in 0..<10 {
            let start = DispatchTime.now().uptimeNanoseconds
            let limit = ContinuousClock.now + .seconds(1)
            var pending = source.observeScrollChanges()
            while pending == nil && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(5))
                pending = source.observeScrollChanges()
            }
            let stream = try XCTUnwrap(pending, "The previous native stream must have released its slot")
            defer { stream.stop() }
            while !stream.isObserving && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(stream.isObserving)
            starts.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            let old = try await source.capture(measuringOffset: false)
            stream.arm()
            let changed = DispatchTime.now().uptimeNanoseconds
            window.backgroundColor = round.isMultiple(of: 2) ? .black : .white
            window.displayIfNeeded()
            let woke = await stream.wait(until: ContinuousClock.now + .milliseconds(250))
            XCTAssertTrue(woke, "The ROI should wake for a change inside the test window")
            let new = try await source.capture(measuringOffset: false)
            changes.append(Double(DispatchTime.now().uptimeNanoseconds - changed) / 1e6)
            XCTAssertNotEqual(old.image.pixel(x: 20, y: 20), new.image.pixel(x: 20, y: 20))
            stream.stop()
            XCTAssertFalse(stream.isObserving)
        }
        print("[3C-05] live cropped stream starts ms=\(starts.sorted()) wake+read ms=\(changes.sorted())")
    }
}
