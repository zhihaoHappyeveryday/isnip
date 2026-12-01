import AppKit
import Carbon
import Combine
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
        return LongshotCaptureSource.Frame(image: image, context: LongshotContext(image: image, selection: selection),
                                           position: nil, measurement: nil)
    }

    private func makeSession(
        initial: PixelBufferRGBA, reader: SuspendedFrameReader, target: WindowSnapCandidate? = nil
    ) throws -> LongshotSessionController {
        var config = AirSnipConfig()
        config.language = .en
        return LongshotSessionController(screen: try screen(), viewportTopDown: viewport, initialCrop: initial,
                                         targetWindow: target, config: config, autoStartScroll: false,
                                         frameReader: reader.read(measuringOffset:))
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
        session.start()
        let panels = visiblePanels(excluding: existingWindows)
        XCTAssertEqual(panels.count, 3)
        XCTAssertTrue(panels.allSatisfy { !$0.isReleasedWhenClosed && $0.contentView != nil })
        let loop = try XCTUnwrap(session.captureLoopTask)
        await fulfillment(of: [reader.requested], timeout: 5)
        XCTAssertNotNil(reader.continuation)

        let hint = session.statusHint
        let thumbnail = session.thumbnailImage
        let speed = session.scrollSpeed
        var callbacks: [String] = []

        func tryReentry() {
            session.finishAndSave(forceDialog: true)
            session.finishAndCopy()
            session.finishAndAnnotate()
            session.finishAndOCR()
            session.cancel()
            session.start()
            session.toggleAutoScroll()
            session.pauseAutoScrolling(customHint: "Late pause")
            session.cycleScrollSpeed()
            session.undoLastSegment()
        }

        func verifyTeardownInCallback() {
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
        XCTAssertTrue(session.thumbnailImage === thumbnail)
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
        session.start()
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
        let preview = session.$thumbnailImage.dropFirst().sink { _ in accepted.fulfill() }
        defer { preview.cancel() }
        reader.resolve(.success(frame(live)))
        await fulfillment(of: [accepted], timeout: 5)
        session.finishAndCopy()
        XCTAssertTrue(copied == [live])
        XCTAssertTrue(loop.isCancelled)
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
        session.start()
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
