import AppKit
import Carbon
import ImageIO
import XCTest
@testable import AirSnipApp
@testable import AirSnipCore

@MainActor
final class PinVisibilityTests: XCTestCase {
    func testQuitVetoKeepsTheVisibleColdPinAndCancelsItsPendingOriginalActions() async throws {
        let fixture = try PinAnnotationFixture { $0.pinHistoryLimit = 2 }
        defer { fixture.cleanUp() }
        let app = fixture.app
        let manager = app.pinManager
        let idle = PinIdleClock()
        fixture.enableShrunkenSpill(schedulingWith: idle.schedule)
        let image = try fixture.whiteImage(width: 256, height: 192)
        let text = " retained\noriginal text  "
        let pin = try XCTUnwrap(manager.reservePin(cgImage: image, backingScale: fixture.screen.backingScaleFactor * 2,
                                                  preferredScreenOriginAppKit: nil, config: fixture.config, originalText: text))
        pin.show()
        idle.advance(by: 2_500)
        await fixture.drainPinWriter()
        let file = try XCTUnwrap(pin.originalLease?.raster)
        let frame = pin.window.frame
        let number = pin.window.windowNumber
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.historyRoot.path))
        try pressPinKey(pin, kVK_ANSI_C, "c", modifiers: .command)
        let version = fixture.board.changeCount

        let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
        let vetoed = expectation(description: "Unwritable history vetoes quit")
        delegate.quitReply = { _, saved in
            XCTAssertFalse(saved)
            vetoed.fulfill()
        }
        manager.history.canWrite = { _ in false }
        manager.onRequestOCRPin = { _ in XCTFail("Do not replay an action after quit was vetoed") }
        manager.coldStore.readQueue.suspend()
        do {
            defer { manager.coldStore.readQueue.resume() }
            pin.requestAnnotation()
            pin.requestOCR()
            pin.savePin(forceDialog: true)
            XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
            await fulfillment(of: [vetoed], timeout: 5)
        }
        await fixture.drainPinReader()
        XCTAssertTrue(manager.quitFailed)
        XCTAssertFalse(manager.isQuitting)
        XCTAssertNil(app.activeCaptureSession)
        XCTAssertTrue(pin.originalLease?.raster === file)
        XCTAssertTrue(pin.window.isVisible)
        XCTAssertEqual(pin.window.frame, frame)
        XCTAssertEqual(pin.window.windowNumber, number)
        XCTAssertEqual(fixture.board.changeCount, version)
        XCTAssertNotNil(fixture.board.data(forType: .png), "The promised item was fulfilled before the history veto")

        manager.history.canWrite = { _ in true }
        manager.history.willEncode = { XCTFail("Closing a cold pin should transfer its validated PNG") }
        pin.closeSelf()
        await fixture.finishHistoryWrites()
        manager.history.willEncode = nil
        fixture.board.clearContents()
        await fixture.pressF3()
        let restored = try XCTUnwrap(manager.windows.first)
        XCTAssertEqual(restored.originalText, text)
        XCTAssertEqual(PixelBufferRGBA(cgImage: restored.cgImage), PixelBufferRGBA(cgImage: image))
    }

    func testBudgetedRevealDrainsOutOfOrderWithoutQueueingBehindStalledMain() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.activeProcessorCount >= 8, "Requires the four-read lane")
        let fixture = try makeFixture(configure: { $0.pinHistoryLimit = 0 })
        let pins = fixture.app.pinManager
        let origin = CGPoint(x: fixture.screen.visibleFrame.midX - 80, y: fixture.screen.visibleFrame.midY - 60)
        let batch = try (100..<106).map { width in
            let image = try XCTUnwrap(PixelBufferRGBA(width: width, height: 64, rgba: Array(repeating: 255, count: width * 256)).makeCGImage())
            return try fixture.openPin(image: image, at: origin)
        }
        let windowNumbers = batch.map(\.window.windowNumber)
        pins.changeVisibility(.hideAll)
        await fixture.drainPinQueue(pins.annotationCompressionQueue)
        XCTAssertEqual(fixture.coldFiles().count, 6)

        let bad = try XCTUnwrap(batch[4].originalLease?.raster.url)
        let held = fixture.root.appendingPathComponent("held.png")
        try FileManager.default.moveItem(at: bad, to: held)
        batch[0].updateImage(fixture.image)
        let existing = try fixture.openPin(at: origin)
        let gate = RevealGate(widths: 101..<106)
        defer { gate.releaseAll() }
        pins.coldRevealParallelism = 4
        pins.readColdPinForReveal = gate.read
        pins.changeVisibility(.showAll)
        XCTAssertTrue(batch[0].window.isVisible, "Hot members do not wait behind the slow first read")
        for _ in 0..<4 { XCTAssertTrue(gate.waitForStart()) }
        XCTAssertEqual(gate.widths, Set(102..<106))

        // Deliberately occupy the main thread as three of the four reads finish.
        for width in 102...104 {
            gate.release(width)
            XCTAssertTrue(gate.waitForFinish())
        }
        XCTAssertEqual(pins.pendingRevealReads, 4)
        XCTAssertEqual(gate.widths, Set(102..<106), "Decoded outputs still occupy their reservations")
        let top = try fixture.openPin(at: origin)
        let key = NSApp.keyWindow
        let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier
        try await assertWindowServerOrder([top, existing, batch[3], batch[2], batch[0]], comparedWith: pins.windows)
        XCTAssertTrue(pins.hiddenWindowNumbers.contains(windowNumbers[5]))
        XCTAssertTrue(pins.hiddenWindowNumbers.contains(windowNumbers[4]))
        batch[1].closeSelf() // An in-flight result must not resurrect it.
        gate.releaseAll()
        _ = try await fixture.waitFor("All reservations returned") { pins.pendingRevealReads == 0 ? true : nil }
        try await assertWindowServerOrder([top, existing, batch[5], batch[3], batch[2], batch[0]], comparedWith: pins.windows)
        XCTAssertEqual(pins.hiddenWindowNumbers, [windowNumbers[4]])
        XCTAssertEqual(batch[5].window.windowNumber, windowNumbers[5])
        XCTAssertFalse(batch[1].window.isVisible)
        XCTAssertTrue(NSApp.keyWindow === key)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, foreground)

        try FileManager.default.moveItem(at: held, to: bad)
        pins.readColdPinForReveal = { $0.loadPin() }
        pins.changeVisibility(.showAll)
        try await assertWindowServerOrder([top, existing, batch[5], batch[3], batch[2], batch[0], batch[4]], comparedWith: pins.windows)
        XCTAssertTrue(pins.hiddenWindowNumbers.isEmpty)
    }

    func testCapturingCancelsBudgetedRevealWithoutResurrectingTheWindow() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.activeProcessorCount >= 4, "Requires parallel readers")
        let fixture = try makeFixture(configure: { $0.pinHistoryLimit = 0 })
        let app = fixture.app
        let pins = app.pinManager
        let pin = try fixture.openPin()
        pins.changeVisibility(.hideAll)
        await fixture.drainPinQueue(pins.annotationCompressionQueue)
        let gate = RevealGate(widths: 160..<161)
        defer { gate.releaseAll() }
        pins.coldRevealParallelism = 4
        pins.readColdPinForReveal = gate.read
        pins.changeVisibility(.showAll)
        XCTAssertTrue(gate.waitForStart())
        app.hasRecordingPermission = { false }
        app.showRecordingGuidance = {}
        app.triggerCapture()
        app.cancelSnapshotAttempt()
        gate.releaseAll()
        _ = try await fixture.waitFor("Cancelled read discarded") { pins.pendingRevealReads == 0 ? true : nil }
        XCTAssertFalse(pin.window.isVisible)
        XCTAssertEqual(pins.hiddenWindowNumbers, [pin.window.windowNumber])
        pins.readColdPinForReveal = { $0.loadPin() }
        pins.changeVisibility(.showAll)
        _ = try await fixture.waitFor("Retry used the same window") { pin.window.isVisible ? true : nil }
        XCTAssertEqual(pins.hiddenCount, 0)
    }

    func testOversizedColdPinTakesTheBudgetAloneAndDoesNotStarveBehindSmallerImages() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.activeProcessorCount >= 4, "Requires parallel readers")
        let fixture = try makeFixture(configure: { $0.pinHistoryLimit = 0 })
        let pins = fixture.app.pinManager
        let first = try fixture.openPin()
        let wide = try fixture.openPin(image: makeOversizedImage())
        let last = try fixture.openPin()
        pins.changeVisibility(.hideAll)
        await fixture.drainPinQueue(pins.annotationCompressionQueue)
        XCTAssertEqual(fixture.coldFiles().count, 3)
        let oversized = try XCTUnwrap(wide.originalLease)
        XCTAssertGreaterThan(oversized.revealCost, PixelCost.budget)

        let gate = RevealGate(widths: 160..<161)
        defer { gate.releaseAll(); gate.release(160) }
        let largeStarted = DispatchSemaphore(value: 0)
        let releaseLarge = DispatchSemaphore(value: 0)
        defer { releaseLarge.signal() }
        pins.coldRevealParallelism = 4
        pins.readColdPinForReveal = { original in
            if original.raster === oversized.raster {
                largeStarted.signal()
                _ = releaseLarge.wait(timeout: .now() + 8)
                return original.loadPin()
            }
            return gate.read(original)
        }
        pins.changeVisibility(.showAll)
        XCTAssertTrue(gate.waitForStart())
        XCTAssertEqual(pins.pendingRevealReads, 1, "The oversized head blocks later admissions")
        gate.release(160)
        _ = try await fixture.waitFor("Exclusive read starts after the front pin") {
            largeStarted.wait(timeout: .now()) == .success ? true : nil
        }
        XCTAssertEqual(pins.pendingRevealReads, 1)
        XCTAssertTrue(last.window.isVisible)
        XCTAssertFalse(first.window.isVisible)
        releaseLarge.signal()
        gate.release(160)
        try await assertWindowServerOrder([last, wide, first], comparedWith: pins.windows)
    }

    func testColdAndHotWindowsReturnInOrderAndReuseTheirFrames() async throws {
        let fixture = try makeFixture()
        let pins = fixture.app.pinManager
        let origin = CGPoint(x: fixture.screen.visibleFrame.midX - 80, y: fixture.screen.visibleFrame.midY - 60)
        let hot = try fixture.openPin(at: origin, text: "Hot")
        let cold = try fixture.openPin(at: origin, text: "  Cold\n\t原文  ")
        cold.adjustZoom(delta: 1, anchorInWindow: .zero)
        cold.adjustOpacity(delta: -1)
        cold.setShowBorder(false)
        cold.setClickThrough(true)
        let frame = cold.window.frame
        let viewport = cold.projectedImageFrame
        let alpha = cold.window.alphaValue
        let number = cold.window.windowNumber
        try await assertWindowServerOrder([cold, hot], comparedWith: pins.windows)

        // Closing/reopening is not allowed to stand in for cold storage.
        pins.changeVisibility(.hideAll)
        XCTAssertFalse(cold.window.isVisible)
        XCTAssertEqual(pins.hiddenWindowNumbers, [cold.window.windowNumber, hot.window.windowNumber])
        await fixture.drainPinQueue(pins.annotationCompressionQueue)
        XCTAssertEqual(fixture.coldFiles().count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ClosedPinHistory.manifestURL(for: fixture.app.configURL).path))

        pins.changeVisibility(.showAll)
        try await assertWindowServerOrder([cold, hot], comparedWith: pins.windows)
        // Now leave the back window hot during a mixed reveal.
        pins.changeVisibility(.hideAll)
        await fixture.drainPinQueue(pins.annotationCompressionQueue)
        hot.updateImage(fixture.image)
        let top = try fixture.openPin(at: origin, text: "New visible")
        let key = NSApp.keyWindow
        pins.changeVisibility(.showAll)
        XCTAssertTrue(hot.window.isVisible, "A queued replacement can show immediately")
        XCTAssertTrue(hot.cgImage === fixture.image)
        try await assertWindowServerOrder([top, cold, hot], comparedWith: pins.windows)
        XCTAssertTrue(NSApp.keyWindow === key)
        XCTAssertEqual(cold.window.windowNumber, number)
        XCTAssertEqual(cold.window.frame, frame)
        XCTAssertEqual(cold.projectedImageFrame, viewport)
        XCTAssertEqual(cold.window.alphaValue, alpha)
        XCTAssertFalse(cold.showBorder)
        XCTAssertTrue(cold.isClickThrough)
        XCTAssertEqual(cold.originalText, "  Cold\n\t原文  ")
        XCTAssertEqual(PixelBufferRGBA(cgImage: cold.cgImage), PixelBufferRGBA(cgImage: fixture.image))
        _ = try await fixture.waitFor("Revealed pins released their files") { fixture.coldFiles().isEmpty ? true : nil }
    }

    func testUnwritableSpillAndCancellationKeepTheRealImageImmediatelyAvailable() async throws {
        let fixture = try makeFixture(configure: { $0.pinHistoryLimit = 0 })
        let pins = fixture.app.pinManager
        let pin = try fixture.openPin()
        let blocked = DispatchSemaphore(value: 0)
        pins.annotationCompressionQueue.async { blocked.wait() }
        pins.changeVisibility(.hideAll)
        XCTAssertFalse(pin.window.isVisible)
        pins.changeVisibility(.showAll)
        XCTAssertTrue(pin.window.isVisible)
        XCTAssertTrue(pin.cgImage === fixture.image)
        blocked.signal()
        await fixture.drainPinQueue(pins.annotationCompressionQueue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.coldRoot.path))

        let obstruction = Data("not a cold directory".utf8)
        try obstruction.write(to: fixture.coldRoot)
        pins.changeVisibility(.hideAll)
        await fixture.drainPinQueue(pins.annotationCompressionQueue)
        XCTAssertEqual(try Data(contentsOf: fixture.coldRoot), obstruction)
        pins.changeVisibility(.showAll)
        XCTAssertTrue(pin.window.isVisible)
        XCTAssertTrue(pin.cgImage === fixture.image)
        try FileManager.default.removeItem(at: fixture.coldRoot)
        pins.changeVisibility(.hideAll)
        await fixture.drainPinQueue(pins.annotationCompressionQueue)
        XCTAssertEqual(fixture.coldFiles().count, 1)
        pins.closeAll()
        await fixture.finishHistoryWrites()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.historyRoot.path))
        _ = try await fixture.waitFor("Disabled history did not retain the cold file") { fixture.coldFiles().isEmpty ? true : nil }
    }

    func testMissingColdFileStaysHiddenAndCaptureCancelsAnEarlierReveal() async throws {
        let fixture = try makeFixture()
        let pins = fixture.app.pinManager
        let pin = try fixture.openPin()
        pins.changeVisibility(.hideAll)
        await fixture.drainPinQueue(pins.annotationCompressionQueue)
        let file = try XCTUnwrap(fixture.coldFiles().first)
        let moved = fixture.root.appendingPathComponent("held.png")
        try FileManager.default.moveItem(at: file, to: moved)
        pins.changeVisibility(.showAll)
        await fixture.drainPinQueue(pins.coldStore.readQueue)
        XCTAssertFalse(pin.window.isVisible)
        XCTAssertEqual(pins.hiddenCount, 1)
        try FileManager.default.moveItem(at: moved, to: file)

        let blocked = DispatchSemaphore(value: 0)
        pins.coldStore.readQueue.async { blocked.wait() }
        pins.changeVisibility(.showAll)
        fixture.app.hasRecordingPermission = { false }
        fixture.app.showRecordingGuidance = {}
        fixture.app.triggerCapture()
        fixture.app.cancelSnapshotAttempt()
        blocked.signal()
        await fixture.drainPinQueue(pins.coldStore.readQueue)
        XCTAssertFalse(pin.window.isVisible, "The old read cannot appear even after capture ended")
        pins.changeVisibility(.showAll)
        pins.changeVisibility(.showAll)
        _ = try await fixture.waitFor("Retry opened the original window") { pin.window.isVisible ? true : nil }
        XCTAssertEqual(pins.hiddenCount, 0)
        XCTAssertEqual(PixelBufferRGBA(cgImage: pin.cgImage), PixelBufferRGBA(cgImage: fixture.image))
    }

    func testCloseDoesNotWaitForAQueuedSpill() async throws {
        let fixture = try makeFixture()
        let pins = fixture.app.pinManager
        let pin = try fixture.openPin(text: "Closed while still hot")
        let blocked = DispatchSemaphore(value: 0)
        pins.annotationCompressionQueue.async { blocked.wait() }
        defer { blocked.signal() }
        pins.changeVisibility(.hideAll)
        pin.closeSelf()
        await fixture.finishHistoryWrites()
        await fixture.triggerF3()
        let restored = try XCTUnwrap(pins.windows.first)
        XCTAssertTrue(restored.window.isVisible)
        XCTAssertEqual(restored.originalText, "Closed while still hot")
        XCTAssertEqual(PixelBufferRGBA(cgImage: restored.cgImage), PixelBufferRGBA(cgImage: fixture.image))
        blocked.signal()
        await fixture.drainPinQueue(pins.annotationCompressionQueue)
        XCTAssertTrue(fixture.coldFiles().isEmpty)
    }

    func testPendingCloseBorrowsOnlyColdPNGAndExactOriginalText() async throws {
        let fixture = try makeFixture()
        let pins = fixture.app.pinManager
        let original = " \tfirst line\nsecond line  "
        let pin = try fixture.openPin(text: original)
        pins.changeVisibility(.hideAll)
        await fixture.drainPinQueue(pins.annotationCompressionQueue)
        XCTAssertEqual(fixture.coldFiles().count, 1)
        let blocked = DispatchSemaphore(value: 0)
        pins.history.beforeWrite = { blocked.wait() }
        defer { pins.history.beforeWrite = nil; blocked.signal() }
        pins.history.willEncode = { XCTFail("Closing a cold pin must reuse the PNG") }
        pin.closeSelf()
        XCTAssertNil(pin.window.contentView)
        XCTAssertEqual(pins.history.ledger.bytes, 0)
        await fixture.triggerF3()
        let restored = try XCTUnwrap(pins.windows.first)
        XCTAssertEqual(restored.originalText, original)
        XCTAssertEqual(PixelBufferRGBA(cgImage: restored.cgImage), PixelBufferRGBA(cgImage: fixture.image))
        pins.history.beforeWrite = nil
        blocked.signal()
        await fixture.finishHistoryWrites()
        _ = try await fixture.waitFor("Pending read and write released the cold PNG") { fixture.coldFiles().isEmpty ? true : nil }
    }

    func testToggleAndLiteralStatusMenuActionsKeepTheSameLiveWindows() async throws {
        let fixture = try makeFixture()
        let app = fixture.app
        let pins = app.pinManager
        app.hotkeyManager.onTrigger?(.togglePinsVisibility)
        XCTAssertEqual(pins.hiddenCount, 0)
        XCTAssertFalse(fixture.statusMenu().items.contains { $0.title.contains("All Pins") })

        let old = try fixture.openPin()
        old.adjustZoom(delta: 1, anchorInWindow: NSPoint(x: 30, y: 25))
        old.adjustOpacity(delta: -1)
        old.setShowBorder(false)
        old.setClickThrough(true)
        let frame = old.window.frame
        let zoom = old.zoomScale
        let opacity = old.opacity
        let alpha = old.window.alphaValue
        let level = old.window.level
        let originalWindow = old.window

        app.hotkeyManager.onTrigger?(.togglePinsVisibility)
        XCTAssertEqual(pins.count, 1)
        XCTAssertEqual(pins.hiddenCount, 1)
        XCTAssertFalse(originalWindow.isVisible)
        await fixture.finishHistoryWrites()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.historyRoot.path))

        app.hotkeyManager.onTrigger?(.togglePinsVisibility)
        XCTAssertEqual(pins.hiddenCount, 0)
        XCTAssertTrue(originalWindow.isVisible)
        XCTAssertTrue(pins.windows.first?.window === originalWindow)
        XCTAssertEqual(originalWindow.frame, frame)
        XCTAssertEqual(old.zoomScale, zoom)
        XCTAssertEqual(old.opacity, opacity)
        XCTAssertEqual(originalWindow.alphaValue, alpha)
        XCTAssertEqual(originalWindow.level, level)
        XCTAssertFalse(old.showBorder)
        XCTAssertTrue(originalWindow.ignoresMouseEvents)

        try fixture.selectStatusItem("Hide All Pins")
        let new = try fixture.openPin()
        XCTAssertEqual(pins.hiddenCount, 1)
        XCTAssertFalse(originalWindow.isVisible)
        XCTAssertTrue(new.window.isVisible)
        app.hotkeyManager.onTrigger?(.togglePinsVisibility)
        XCTAssertEqual(pins.hiddenCount, 2, "Toggle must clear the visible group, not show the old group")
        XCTAssertFalse(new.window.isVisible)

        try fixture.selectStatusItem("Show All Pins (2)")
        XCTAssertEqual(pins.hiddenCount, 0)
        try fixture.selectStatusItem("Hide All Pins")
        _ = try fixture.openPin()
        try fixture.selectStatusItem("Show All Pins (2)")
        XCTAssertTrue(pins.windows.allSatisfy { $0.window.isVisible })
        XCTAssertEqual(pins.hiddenCount, 0)

        try fixture.selectStatusItem("Hide All Pins")
        _ = try fixture.openPin()
        try fixture.selectStatusItem("Hide All Pins")
        XCTAssertEqual(pins.hiddenCount, 4)
        XCTAssertTrue(pins.windows.allSatisfy { !$0.window.isVisible })
    }

    func testClearanceRejectsEarlierHistoryReadsAndQueuedRequestsWithoutConsumingHistory() async throws {
        for path in [HistoryClearancePath.hotkey, .statusMenu, .directManagerRestore] {
            let reading = expectation(description: "F3 is decoding the stored image")
            let release = DispatchSemaphore(value: 0)
            var firstRead = true
            let fixture = try makeFixture(readHistoryImage: { url in
                if firstRead {
                    firstRead = false
                    reading.fulfill()
                    XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                }
                return ClosedPinHistory.readImageFile(url)
            })
            let app = fixture.app
            let pins = app.pinManager
            try fixture.openPin(text: "Closed before F3").closeSelf()
            await fixture.finishHistoryWrites()
            let live = try fixture.openPin()
            let manifest = ClosedPinHistory.manifestURL(for: app.configURL)
            let historyBefore = try Data(contentsOf: manifest)

            let first = expectation(description: "Earlier read completed")
            let queued = expectation(description: "Earlier queued request completed")
            func requestRestore(completion: @escaping () -> Void) {
                if path == .directManagerRestore {
                    pins.restoreLastClosedPin(config: app.config, completion: completion)
                } else {
                    app.triggerPinOrRestore(completion: completion)
                }
            }
            requestRestore { first.fulfill() }
            await fulfillment(of: [reading], timeout: 3)
            requestRestore { queued.fulfill() }
            if path == .statusMenu {
                try fixture.selectStatusItem("Hide All Pins")
            } else {
                app.hotkeyManager.onTrigger?(.togglePinsVisibility)
            }
            release.signal()
            await fulfillment(of: [first, queued], timeout: 5)
            XCTAssertEqual(pins.count, 1)
            XCTAssertEqual(pins.hiddenCount, 1)
            XCTAssertFalse(live.window.isVisible)
            XCTAssertEqual(try Data(contentsOf: manifest), historyBefore)

            await fixture.triggerF3()
            XCTAssertEqual(pins.count, 2)
            XCTAssertEqual(pins.hiddenCount, 1)
            XCTAssertEqual(pins.windows.last?.originalText, "Closed before F3")
            XCTAssertEqual(pins.windows.filter { $0.window.isVisible }.count, 1)
        }
    }

    private enum HistoryClearancePath {
        case hotkey
        case statusMenu
        case directManagerRestore
    }

    func testEmptyOrBlockedToggleDoesNotExpireInFlightHistory() async throws {
        for withActiveCapture in [false, true] {
            let reading = expectation(description: "Earlier F3 is waiting on history")
            let release = DispatchSemaphore(value: 0)
            let fixture = try makeFixture(readHistoryImage: { url in
                reading.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                return ClosedPinHistory.readImageFile(url)
            })
            try fixture.openPin(text: "Restore after a no-op").closeSelf()
            await fixture.finishHistoryWrites()
            let app = fixture.app
            if withActiveCapture { _ = try fixture.openPin() }

            let handled = expectation(description: "Earlier F3 completed")
            app.triggerPinOrRestore { handled.fulfill() }
            await fulfillment(of: [reading], timeout: 3)
            if withActiveCapture {
                app.hasRecordingPermission = { true }
                app.captureDisplays = { [] }
                app.triggerCapture()
                XCTAssertTrue(app.isCapturingSnapshots)
            }
            app.hotkeyManager.onTrigger?(.togglePinsVisibility)
            if withActiveCapture { app.cancelSnapshotAttempt() }
            release.signal()
            await fulfillment(of: [handled], timeout: 3)
            XCTAssertEqual(app.pinManager.count, withActiveCapture ? 2 : 1)
            XCTAssertEqual(app.pinManager.hiddenCount, 0)
            XCTAssertEqual(app.pinManager.windows.last?.originalText, "Restore after a no-op")
        }
    }

    func testScreenshotClipboardAndHistoryEachAddOnlyOneVisiblePinAfterClearance() async throws {
        let fixture = try makeFixture()
        let pins = fixture.app.pinManager
        try fixture.openPin(text: "Closed history").closeSelf()
        await fixture.finishHistoryWrites()
        let old = try fixture.openPin(text: "Keep hidden")
        try fixture.selectStatusItem("Hide All Pins")

        let capture = try await fixture.startCapture()
        let canvas = try XCTUnwrap(capture.screenControllers.first?.canvasView)
        let selection = try fixture.selectCaptureRegion(in: canvas)
        try fixture.clickToolbar(.pin, in: canvas)
        let screenshot = try XCTUnwrap(pins.windows.last)
        XCTAssertEqual(screenshot.cgImage.width, Int(selection.width))
        XCTAssertEqual(pins.windows.filter { $0.window.isVisible }.map(\.window), [screenshot.window])
        XCTAssertNil(fixture.app.activeCaptureSession)

        try fixture.selectStatusItem("Hide All Pins")
        fixture.pasteboard.setString("New clipboard text", forType: .string)
        await fixture.triggerF3()
        let clipboard = try XCTUnwrap(pins.windows.last)
        XCTAssertEqual(clipboard.originalText, "New clipboard text")
        XCTAssertEqual(pins.windows.filter { $0.window.isVisible }.map(\.window), [clipboard.window])

        try fixture.selectStatusItem("Hide All Pins")
        await fixture.triggerF3()
        let restored = try XCTUnwrap(pins.windows.last)
        XCTAssertEqual(restored.originalText, "Closed history")
        XCTAssertEqual(pins.windows.filter { $0.window.isVisible }.map(\.window), [restored.window])
        XCTAssertEqual(pins.hiddenCount, 3)
        XCTAssertFalse(old.window.isVisible)

        await fixture.triggerF3()
        XCTAssertEqual(pins.count, 4, "The same clipboard revision and the consumed history do not make another pin")
    }

    func testRestoreKeepsActualWindowServerOrderAndDoesNotMakeAPinKey() async throws {
        let fixture = try makeFixture(configure: { $0.pinAnnotationCoversDesktop = false })
        let app = fixture.app
        let origin = CGPoint(x: fixture.screen.visibleFrame.midX - 80, y: fixture.screen.visibleFrame.midY - 60)
        let a = try fixture.openPin(at: origin)
        let b = try fixture.openPin(at: origin)
        try await assertWindowServerOrder([b, a], comparedWith: app.pinManager.windows)

        a.requestAnnotation()
        let editor = try XCTUnwrap(app.activeCaptureSession)
        XCTAssertFalse(a.window.isVisible)
        XCTAssertEqual(app.pinManager.hiddenCount, 0, "Ordering out for editing is not user hiding")
        editor.finishPrimaryAction(image: fixture.image, scale: 1)
        try await assertWindowServerOrder([a, b], comparedWith: app.pinManager.windows)

        try fixture.selectStatusItem("Hide All Pins")
        let c = try fixture.openPin(at: origin)
        let focusedWindow = NSApp.keyWindow
        let foregroundPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        try fixture.selectStatusItem("Show All Pins (2)")
        try await assertWindowServerOrder([c, a, b], comparedWith: app.pinManager.windows)
        XCTAssertTrue(NSApp.keyWindow === focusedWindow)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, foregroundPID)

        app.hotkeyManager.onTrigger?(.togglePinsVisibility)
        let d = try fixture.openPin(at: origin)
        try fixture.selectStatusItem("Hide All Pins")
        app.hotkeyManager.onTrigger?(.togglePinsVisibility)
        try await assertWindowServerOrder([d, c, a, b], comparedWith: app.pinManager.windows)
        XCTAssertTrue(app.pinManager.windows.allSatisfy { !$0.window.isKeyWindow })
    }

    func testRestoreAfterDisplayRemovalKeepsTheSameSizeAndZoom() async throws {
        let fixture = try makeFixture()
        let pins = fixture.app.pinManager
        let origin = fixture.screen.visibleFrame.origin
        let survivingFrame = CGRect(x: origin.x, y: origin.y, width: 320, height: 280)
        let available = survivingFrame.insetBy(dx: 10, dy: 10)
        let surviving = PinManager.PinDisplay(id: 101, frame: survivingFrame, visibleFrame: available)
        let detachedFrame = CGRect(x: survivingFrame.maxX, y: origin.y, width: 400, height: 400)
        let detached = PinManager.PinDisplay(id: 102, frame: detachedFrame, visibleFrame: detachedFrame)
        pins.visibilityDisplays = { [surviving, detached] }
        let pin = try fixture.openPin(at: CGPoint(x: detachedFrame.minX + 15, y: detachedFrame.minY + 35))
        pin.adjustZoom(delta: 1, anchorInWindow: .zero)
        let original = pin.window.frame
        let zoom = pin.zoomScale
        let window = pin.window
        XCTAssertFalse(available.intersects(original))

        try fixture.selectStatusItem("Hide All Pins")
        await fixture.drainPinQueue(pins.annotationCompressionQueue)
        XCTAssertEqual(fixture.coldFiles().count, 1)
        pins.visibilityDisplays = { [surviving] }
        try fixture.selectStatusItem("Show All Pins (1)")
        _ = try await fixture.waitFor("Cold pin on the surviving screen") { window.isVisible ? true : nil }
        XCTAssertTrue(pins.windows.first?.window === window)
        XCTAssertTrue(available.contains(window.frame))
        XCTAssertEqual(window.frame.size, original.size)
        XCTAssertEqual(pin.zoomScale, zoom)

        let small = PinManager.PinDisplay(id: 103, frame: survivingFrame,
                                          visibleFrame: CGRect(origin: available.origin, size: CGSize(width: 105, height: 90)))
        try fixture.selectStatusItem("Hide All Pins")
        pins.visibilityDisplays = { [small] }
        try fixture.selectStatusItem("Show All Pins (1)")
        XCTAssertFalse(small.visibleFrame.intersection(window.frame).isEmpty)
        XCTAssertEqual(window.frame.maxY, small.visibleFrame.maxY, accuracy: 1)
        XCTAssertEqual(window.frame.size, original.size)
        XCTAssertEqual(pin.zoomScale, zoom)
    }

    func testDisplayRemovalDoesNotMoveAPinWhoseOriginalPositionIsStillReachable() throws {
        let fixture = try makeFixture()
        let pins = fixture.app.pinManager
        let origin = fixture.screen.visibleFrame.origin
        let available = CGRect(origin: origin, size: CGSize(width: 360, height: 320))
        let otherFrame = CGRect(x: available.maxX, y: origin.y, width: 360, height: 320)
        let primary = PinManager.PinDisplay(id: 101, frame: available, visibleFrame: available)
        let removed = PinManager.PinDisplay(id: 102, frame: otherFrame, visibleFrame: otherFrame)
        pins.visibilityDisplays = { [primary, removed] }
        let pin = try fixture.openPin(at: CGPoint(x: available.maxX - 110, y: available.minY + 80))
        let original = pin.window.frame
        XCTAssertGreaterThan(original.maxX, available.maxX)
        XCTAssertLessThan(original.midX, available.maxX)

        try fixture.selectStatusItem("Hide All Pins")
        pins.visibilityDisplays = { [primary] }
        try fixture.selectStatusItem("Show All Pins (1)")
        XCTAssertTrue(pin.window.isVisible)
        XCTAssertEqual(pin.window.frame, original)
    }

    func testDisplayRemovalPrefersAScreenThatCanFitTheWholeWindow() throws {
        let fixture = try makeFixture()
        let pins = fixture.app.pinManager
        let origin = fixture.screen.visibleFrame.origin
        let smallFrame = CGRect(origin: origin, size: CGSize(width: 120, height: 110))
        let removedFrame = CGRect(x: smallFrame.maxX, y: origin.y, width: 380, height: 340)
        let largeFrame = CGRect(x: removedFrame.maxX, y: origin.y, width: 390, height: 320)
        let small = PinManager.PinDisplay(id: 101, frame: smallFrame, visibleFrame: smallFrame)
        let removed = PinManager.PinDisplay(id: 102, frame: removedFrame, visibleFrame: removedFrame)
        let spacious = PinManager.PinDisplay(id: 103, frame: largeFrame, visibleFrame: largeFrame)
        pins.visibilityDisplays = { [small, removed, spacious] }
        let pin = try fixture.openPin(at: CGPoint(x: smallFrame.maxX - 30, y: origin.y + 30))
        let original = pin.window.frame
        XCTAssertTrue(original.intersects(smallFrame))
        XCTAssertFalse(original.intersects(largeFrame))

        try fixture.selectStatusItem("Hide All Pins")
        pins.visibilityDisplays = { [small, spacious] }
        try fixture.selectStatusItem("Show All Pins (1)")
        XCTAssertTrue(largeFrame.contains(pin.window.frame))
        XCTAssertEqual(pin.window.frame.size, original.size)
    }

    func testStatusIconUpdatesWithoutOpeningMenuAndRendersAtBothScales() throws {
        let fixture = try makeFixture()
        let app = fixture.app
        let status = fixture.installStatusItem()
        let button = try XCTUnwrap(status.button)
        let original = try XCTUnwrap(button.image)
        XCTAssertTrue(original.isTemplate)
        XCTAssertEqual(original.size, CGSize(width: 18, height: 18))
        XCTAssertEqual(status.length, NSStatusItem.squareLength)
        let originalPixels = try iconBitmap(original, scale: 2)
        var oneDigit: [Int: [UInt8]] = [:]

        for count in [1, 8, 18] {
            while app.pinManager.count < count { _ = try fixture.openPin() }
            app.hotkeyManager.onTrigger?(.togglePinsVisibility)
            let icon = try XCTUnwrap(button.image)
            XCTAssertTrue(icon.isTemplate)
            XCTAssertEqual(icon.accessibilityDescription, "iSnip, \(count) hidden pins")
            XCTAssertEqual(icon.size, CGSize(width: count == 18 ? 35 : 29, height: 18))
            XCTAssertEqual(status.length, NSStatusItem.variableLength)

            for scale in [1, 2] {
                let bitmap = try iconBitmap(icon, scale: scale)
                let card = (6 * scale..<16 * scale).flatMap { x in
                    (0..<4 * scale).map { y in bitmap.pixel(x: x, y: y).a }
                }
                XCTAssertGreaterThan(card.max() ?? 0, 75)
                XCTAssertLessThanOrEqual(card.max() ?? 255, 123, "Only the rear layer is translucent")

                let digits = (20 * scale..<bitmap.width).flatMap { x in
                    (0..<bitmap.height).map { y in bitmap.pixel(x: x, y: y).a }
                }
                XCTAssertGreaterThan(digits.max() ?? 0, 200)
                XCTAssertEqual(digits.suffix(scale * bitmap.height).max(), 0, "The number must not clip at the right edge")
                if count == 1 { oneDigit[scale] = digits }
                if count == 8 { XCTAssertNotEqual(digits, oneDigit[scale]) }
            }

            app.hotkeyManager.onTrigger?(.togglePinsVisibility)
            let restored = try XCTUnwrap(button.image)
            XCTAssertTrue(restored.isTemplate)
            XCTAssertEqual(restored.size, original.size)
            XCTAssertEqual(status.length, NSStatusItem.squareLength)
            XCTAssertEqual(try iconBitmap(restored, scale: 2).rgba, originalPixels.rgba)
        }
    }

    func testFirstStatusMenuAndTextPinKeepTheirActionOrderAndModifiers() throws {
        let fixture = try makeFixture()
        let status = try XCTUnwrap(fixture.installStatusItem().menu)
        XCTAssertEqual(status.items.map { $0.isSeparatorItem ? "—" : $0.title }, [
            "Capture Area", "Capture Window", "Scrolling Capture", "Capture & OCR", "Translate Selection",
            "Capture & Translate", "Pin or Restore", "—", "OCR from Clipboard", "OCR from Image File…",
            "—", "Settings…", "Quit iSnip"
        ])
        XCTAssertEqual(status.item(withTitle: "Pin or Restore")?.keyEquivalent, String(UnicodeScalar(NSF3FunctionKey)!))
        XCTAssertEqual(status.item(withTitle: "Settings…")?.keyEquivalentModifierMask, .command)
        XCTAssertTrue(status.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.target === fixture.app })

        let pin = try fixture.openPin(text: "Original text")
        let menu = try fixture.pinMenu(for: pin)
        XCTAssertEqual(menu.items.map { $0.isSeparatorItem ? "—" : $0.title }, [
            "Annotate", "Extract Text (OCR)", "Copy", "Copy Original Text", "Save", "Save As…", "—",
            "Hide Border", "Click-Through", "Reset Size & Opacity", "—", "Close", "Hide All Pins", "Close All"
        ])
        XCTAssertEqual(menu.item(withTitle: "Annotate")?.keyEquivalentModifierMask, [])
        XCTAssertEqual(menu.item(withTitle: "Copy")?.keyEquivalentModifierMask, .command)
        XCTAssertEqual(menu.item(withTitle: "Copy Original Text")?.keyEquivalentModifierMask, [.command, .shift])
        XCTAssertEqual(menu.item(withTitle: "Save As…")?.keyEquivalentModifierMask, [.command, .shift])
        XCTAssertEqual(menu.item(withTitle: "Close")?.keyEquivalent, "\u{1b}")
        XCTAssertTrue(menu.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.target === pin.window.contentView })
    }

    func testBilingualStatusAndContextMenusUseLiteralActionsAndOnlyOneHotkeyHint() throws {
        for language in [AppLanguage.en, .zhHans] {
            let fixture = try makeFixture(configure: { config in
                config.language = language
                config.hotkeys.togglePinsVisibility = HotkeyBinding(keyCode: kVK_F9, modifiers: [.control, .option])
            })
            let english = language == .en
            let pinOrRestore = english ? "Pin or Restore" : "贴图或恢复"
            let hideTitle = english ? "Hide All Pins" : "隐藏全部贴图"
            let showTitle = english ? "Show All Pins (1)" : "显示全部贴图（1 张）"
            let contextShowTitle = english ? "Show All Pins (1 Hidden)" : "显示全部贴图（恢复 1 张）"
            let statusClose = english ? "Close All Pins" : "关闭全部贴图"
            let contextClose = english ? "Close All" : "关闭全部"
            let statusCloseWithHidden = english ? "Close All Pins (including 1 Hidden)" : "关闭全部贴图（含 1 张已隐藏）"
            let contextCloseWithHidden = english ? "Close All (including 1 Hidden)" : "关闭全部（含 1 张已隐藏）"
            let key = String(try XCTUnwrap(UnicodeScalar(NSF9FunctionKey)))
            let old = try fixture.openPin()

            let visibleStatus = fixture.statusMenu()
            let pinIndex = visibleStatus.indexOfItem(withTitle: pinOrRestore)
            XCTAssertEqual(visibleStatus.item(at: pinIndex + 1)?.title, hideTitle)
            XCTAssertEqual(visibleStatus.item(withTitle: hideTitle)?.keyEquivalent, key)
            XCTAssertNotNil(visibleStatus.item(withTitle: statusClose))
            XCTAssertNil(visibleStatus.item(withTitle: showTitle))
            let visibleContext = try fixture.pinMenu(for: old)
            XCTAssertNotNil(visibleContext.item(withTitle: hideTitle))
            XCTAssertNotNil(visibleContext.item(withTitle: contextClose))
            XCTAssertNil(visibleContext.item(withTitle: contextShowTitle))
            try fixture.select(hideTitle, from: visibleContext)

            let hiddenStatus = fixture.statusMenu()
            XCTAssertNil(hiddenStatus.item(withTitle: hideTitle))
            XCTAssertEqual(hiddenStatus.item(withTitle: showTitle)?.keyEquivalent, key)
            XCTAssertNotNil(hiddenStatus.item(withTitle: statusCloseWithHidden))
            let new = try fixture.openPin()
            let mixedStatus = fixture.statusMenu()
            XCTAssertEqual(mixedStatus.item(at: pinIndex + 1)?.title, hideTitle)
            XCTAssertEqual(mixedStatus.item(at: pinIndex + 2)?.title, showTitle)
            XCTAssertEqual(mixedStatus.items.filter { $0.keyEquivalent == key }.map(\.title), [hideTitle])
            XCTAssertEqual(mixedStatus.item(withTitle: hideTitle)?.keyEquivalentModifierMask, [.control, .option])
            XCTAssertNotNil(mixedStatus.item(withTitle: statusCloseWithHidden))

            let mixedContext = try fixture.pinMenu(for: new)
            let closeIndex = mixedContext.indexOfItem(withTitle: contextCloseWithHidden)
            let showIndex = mixedContext.indexOfItem(withTitle: contextShowTitle)
            let hideIndex = mixedContext.indexOfItem(withTitle: hideTitle)
            XCTAssertGreaterThanOrEqual(showIndex, 0)
            XCTAssertGreaterThan(hideIndex, showIndex)
            XCTAssertGreaterThan(closeIndex, hideIndex)
            XCTAssertEqual(mixedContext.item(withTitle: contextShowTitle)?.keyEquivalent, "")
            XCTAssertEqual(mixedContext.item(withTitle: hideTitle)?.keyEquivalent, "")
            try fixture.select(contextShowTitle, from: mixedContext)
            XCTAssertTrue(old.window.isVisible)
            XCTAssertTrue(new.window.isVisible)

            fixture.app.updateConfig { $0.hotkeys.togglePinsVisibility = .unbound }
            XCTAssertEqual(fixture.statusMenu().item(withTitle: hideTitle)?.keyEquivalent, "")
        }
    }

    func testHiddenPinsStillCountTowardBothLimitsAndARejectedPinKeepsTheCaptureDraft() async throws {
        for limit in [AdmissionLimit.count, .oversizedImage] {
            let fixture = try makeFixture()
            let app = fixture.app
            let pins = app.pinManager
            let oversized = limit == .oversizedImage ? try makeOversizedImage() : nil
            let count = limit == .count ? 20 : 1
            for _ in 0..<count { _ = try fixture.openPin(image: oversized) }
            try fixture.selectStatusItem("Hide All Pins")
            if let oversized {
                let png = try ImageEncoder.encode(oversized, format: .png)
                fixture.pasteboard.setData(png, forType: .png)
            } else {
                fixture.pasteboard.setString("A new clipboard copy", forType: .string)
            }

            await fixture.triggerF3()
            assertLimitWarning(limit, count: count)
            XCTAssertEqual(pins.count, count)
            XCTAssertEqual(pins.hiddenCount, count)

            let session = try await fixture.startCapture()
            let canvas = try XCTUnwrap(session.screenControllers.first?.canvasView)
            let selection = try fixture.selectCaptureRegion(in: canvas)
            let rectTool = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: try XCTUnwrap(canvas.window).windowNumber, context: nil,
                characters: "1", charactersIgnoringModifiers: "1", isARepeat: false, keyCode: UInt16(kVK_ANSI_1)
            ))
            canvas.keyDown(with: rectTool)
            try fixture.drag(in: canvas, from: CGPoint(x: 120, y: 130), to: CGPoint(x: 190, y: 185))
            XCTAssertTrue(session.hasProtectedSource)

            if let oversized {
                session.finishWithPin(image: oversized, scale: 1, appKitOrigin: nil)
            } else {
                try fixture.clickToolbar(.pin, in: canvas)
            }
            assertLimitWarning(limit, count: count)
            XCTAssertTrue(app.activeCaptureSession === session)
            XCTAssertEqual(session.phase, .editing)
            XCTAssertEqual(canvas.selection, selection)
            XCTAssertTrue(session.hasProtectedSource)
            XCTAssertEqual(pins.count, count)
            XCTAssertTrue(pins.windows.allSatisfy { !$0.window.isVisible })

            var output: CGImage?
            if limit == .count {
                try fixture.clickToolbar(.copy, in: canvas)
                output = try await fixture.waitFor("Copied selection") {
                    fixture.pasteboard.data(forType: .png)
                        .flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
                        .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
                }
            } else {
                try fixture.clickToolbar(.save, in: canvas)
                output = try await fixture.waitFor("Saved selection") {
                    guard app.activeCaptureSession == nil else { return nil }
                    let files = try? FileManager.default.contentsOfDirectory(at: fixture.root, includingPropertiesForKeys: nil)
                    guard let png = files?.first(where: { $0.pathExtension == "png" }) else { return nil }
                    return ClosedPinHistory.readImageFile(png)
                }
            }
            let image = try XCTUnwrap(output)
            XCTAssertEqual(image.width, Int(selection.width))
            XCTAssertEqual(image.height, Int(selection.height))
            let pixels = try XCTUnwrap(PixelBufferRGBA(cgImage: image))
            XCTAssertTrue(pixels.rgba.contains { $0 < 250 }, "The exported selection still includes its rectangle")
            XCTAssertNil(app.activeCaptureSession)
            XCTAssertEqual(pins.hiddenCount, count)
        }
    }

    private enum AdmissionLimit {
        case count
        case oversizedImage
    }

    func testVisibilityIsBlockedAcrossFirstFrameEditingSavingOCRAndLiveLongshot() async throws {
        let recognized = expectation(description: "OCR received its original selection")
        let ocr = OCRBubbleManager(recognizeImage: { image, _, _ in
            let pixels = try XCTUnwrap(PixelBufferRGBA(cgImage: image))
            XCTAssertTrue(pixels.rgba.allSatisfy { $0 == 255 })
            recognized.fulfill()
            return .init(rawText: "Test OCR", paragraphText: "Test OCR")
        }, writeText: { _ in XCTFail("This test must not use the general pasteboard"); return false })
        let fixture = try makeFixture(ocr: ocr, configure: { config in
            config.longshotAutoScroll = false
            config.ocr.autoCopy = false
        })
        let app = fixture.app
        let old = try fixture.openPin()
        try fixture.selectStatusItem("Hide All Pins")
        let visible = try fixture.openPin()
        let snapshot = try fixture.captureSnapshot()
        app.hasRecordingPermission = { true }
        let firstFrame = AsyncStream<CapturedScreenSnapshot>.makeStream()
        let awaitingFirstFrame = expectation(description: "Capture is waiting for its first frame")
        app.captureDisplays = {
            awaitingFirstFrame.fulfill()
            var frames = firstFrame.stream.makeAsyncIterator()
            return await frames.next().map { [$0] } ?? []
        }
        defer { firstFrame.continuation.finish() }
        app.triggerCapture()
        await fulfillment(of: [awaitingFirstFrame], timeout: 2)
        XCTAssertTrue(app.isCapturingSnapshots)
        try assertVisibilityBlocked(fixture, hidden: old, visible: visible)

        let captureTask = app.snapshotTask
        firstFrame.continuation.yield(snapshot)
        firstFrame.continuation.finish()
        await captureTask?.value
        let capture = try XCTUnwrap(app.activeCaptureSession)
        let overlay = try XCTUnwrap(capture.screenControllers.first)
        _ = try fixture.selectCaptureRegion(in: overlay.canvasView)
        try assertVisibilityBlocked(fixture, hidden: old, visible: visible)

        var completeSave: OutputService.OriginalReply?
        app.saves.writeOriginal = { _, _, complete in completeSave = complete }
        try fixture.clickToolbar(.save, in: overlay.canvasView)
        XCTAssertFalse(overlay.panel.isVisible)
        let finishSave = try await fixture.waitFor("Screenshot write request") { completeSave }
        try assertVisibilityBlocked(fixture, hidden: old, visible: visible)
        finishSave(.success(fixture.root.appendingPathComponent("isolated-save.png")))
        XCTAssertNil(app.activeCaptureSession)

        let ocrCapture = try await fixture.startCapture()
        let canvas = try XCTUnwrap(ocrCapture.screenControllers.first?.canvasView)
        _ = try fixture.selectCaptureRegion(in: canvas)
        try fixture.clickToolbar(.ocr, in: canvas)
        await fulfillment(of: [recognized], timeout: 3)
        XCTAssertNil(app.activeCaptureSession)
        XCTAssertFalse(old.window.isVisible)
        XCTAssertTrue(visible.window.isVisible)

        let seed = PixelBufferRGBA(width: 160, height: 120, rgba: Array(repeating: 255, count: 160 * 120 * 4))
        let longshot = app.makeLongshotSession(
            screen: fixture.screen, viewportTopDown: ASRect(x: 160, y: 160, width: 160, height: 120),
            initialCrop: seed, targetWindow: nil, forceAutoScroll: false
        )
        let buildingSource = expectation(description: "Whole-display longshot is waiting for live frames")
        let sourceGate = AsyncStream<Void>.makeStream()
        defer { sourceGate.continuation.finish() }
        longshot.hasRecordingPermission = { true }
        longshot.makeSource = { _, _, _, target, excluded in
            XCTAssertNil(target)
            XCTAssertTrue(excluded.contains(old.window.windowNumber))
            XCTAssertFalse(excluded.contains(visible.window.windowNumber))
            buildingSource.fulfill()
            var stream = sourceGate.stream.makeAsyncIterator()
            _ = await stream.next()
            throw CancellationError()
        }
        app.registerLongshotSession(longshot)
        longshot.start(globalInput: false)
        await fulfillment(of: [buildingSource], timeout: 3)
        try assertVisibilityBlocked(fixture, hidden: old, visible: visible)
        longshot.finishAndCopy()
        sourceGate.continuation.finish()
        _ = try await fixture.waitFor("Exported longshot seed") { fixture.pasteboard.data(forType: .png) }
        XCTAssertEqual(app.pinManager.hiddenCount, 1, "Blocked commands did not replay when capture sessions ended")
        XCTAssertFalse(old.window.isVisible)
        XCTAssertTrue(visible.window.isVisible)
        try fixture.selectStatusItem("Show All Pins (1)")
        _ = try await fixture.waitFor("Reveal after longshot ended") { old.window.isVisible ? true : nil }
    }

    private func assertVisibilityBlocked(
        _ fixture: PinVisibilityFixture, hidden: PinWindowController, visible: PinWindowController,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let app = fixture.app
        app.hotkeyManager.onTrigger?(.togglePinsVisibility)
        let status = fixture.statusMenu()
        let context = try fixture.pinMenu(for: visible)
        for item in [status.item(withTitle: "Hide All Pins"), status.item(withTitle: "Show All Pins (1)"),
                     context.item(withTitle: "Hide All Pins"), context.item(withTitle: "Show All Pins (1 Hidden)")] {
            let item = try XCTUnwrap(item, file: file, line: line)
            XCTAssertFalse(item.isEnabled, file: file, line: line)
            let action = try XCTUnwrap(item.action)
            // Dispatch the selector as if a previously opened menu still had it enabled.
            XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item), file: file, line: line)
        }
        XCTAssertEqual(app.pinManager.hiddenCount, 1, file: file, line: line)
        XCTAssertFalse(hidden.window.isVisible, file: file, line: line)
        XCTAssertTrue(visible.window.isVisible, file: file, line: line)
    }

    func testHiddenPinCannotStartAnnotationAndDoesNotReappearAfterFinishesOrPropertyChanges() throws {
        let fixture = try makeFixture()
        let app = fixture.app
        let hidden = try fixture.openPin()
        hidden.setClickThrough(true)
        try fixture.selectStatusItem("Hide All Pins")
        hidden.requestAnnotation()
        XCTAssertNil(app.activeCaptureSession, "Only a visible pin can start annotation")
        app.activeCaptureSession?.cancelSession()

        hidden.finishAnnotation(image: fixture.image, preserveGeometry: true)
        XCTAssertFalse(hidden.window.isVisible)
        hidden.finishAnnotation()
        XCTAssertFalse(hidden.window.isVisible)

        let visible = try fixture.openPin()
        visible.requestAnnotation()
        let editor = try XCTUnwrap(app.activeCaptureSession)
        editor.cancelSession()
        XCTAssertTrue(visible.window.isVisible)
        XCTAssertFalse(hidden.window.isVisible)

        app.hotkeyManager.onTrigger?(.pinBorderToggle)
        try fixture.selectStatusItem("Disable Click-Through")
        XCTAssertFalse(hidden.showBorder)
        XCTAssertFalse(hidden.isClickThrough)
        XCTAssertFalse(hidden.window.isVisible)
        try fixture.selectStatusItem("Show All Pins (1)")
        XCTAssertTrue(hidden.window.isVisible)
        XCTAssertFalse(hidden.showBorder)
        XCTAssertFalse(hidden.window.ignoresMouseEvents)
    }

    func testCloseSingleAndBatchRetireHiddenWindowsAndLateAnnotationReplies() async throws {
        let fixture = try makeFixture(configure: { $0.pinHistoryLimit = 2 })
        let app = fixture.app
        let pins = app.pinManager
        let status = fixture.installStatusItem()
        let first = try fixture.openPin(text: "First hidden")
        let second = try fixture.openPin(text: "Second hidden")
        try fixture.selectStatusItem("Hide All Pins")
        let temporary = try fixture.openPin()
        temporary.closeSelf()
        XCTAssertEqual(pins.hiddenCount, 2)
        XCTAssertNil(fixture.statusMenu().item(withTitle: "Hide All Pins"))
        XCTAssertNotNil(fixture.statusMenu().item(withTitle: "Show All Pins (2)"))

        first.closeSelf()
        XCTAssertEqual(pins.hiddenCount, 1)
        XCTAssertEqual(status.button?.image?.accessibilityDescription, "iSnip, 1 hidden pins")
        XCTAssertNil(first.window.contentView)
        let visible = try fixture.openPin(text: "Last visible")
        visible.requestAnnotation()
        let editor = try XCTUnwrap(app.activeCaptureSession)
        try fixture.selectStatusItem("Close All Pins (including 1 Hidden)")
        editor.finishPrimaryAction(image: fixture.image, scale: 1)
        visible.finishAnnotation(image: fixture.image)
        second.finishAnnotation()
        XCTAssertFalse(visible.window.isVisible)
        XCTAssertFalse(second.window.isVisible)
        XCTAssertNil(app.activeCaptureSession)
        XCTAssertEqual(pins.count, 0)
        XCTAssertEqual(pins.hiddenCount, 0)
        XCTAssertEqual(status.button?.image?.size, CGSize(width: 18, height: 18))
        XCTAssertFalse(fixture.statusMenu().items.contains { $0.title.contains("All Pins") })

        await fixture.finishHistoryWrites()
        for _ in 0..<3 { await fixture.triggerF3() }
        XCTAssertEqual(pins.windows.compactMap(\.originalText), ["Last visible", "Second hidden"])
    }

    func testQuitKeepsHiddenStateOnFailureAndRelaunchOnlyRestoresHistoryOneAtATime() async throws {
        for layout in [QuitPinLayout.mixed, .allHidden] {
            for limit in [2, 0] {
                let fixture = try makeFixture(configure: { $0.pinHistoryLimit = limit })
                let app = fixture.app
                let pins = app.pinManager
                let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
                let first = try fixture.openPin(text: "First")
                let second = try fixture.openPin(text: "Second")
                if layout == .mixed { try fixture.selectStatusItem("Hide All Pins") }
                let third = try fixture.openPin(text: "Third")
                if layout == .allHidden { try fixture.selectStatusItem("Hide All Pins") }
                let hiddenBeforeQuit = layout == .mixed ? 2 : 3
                XCTAssertEqual(pins.hiddenCount, hiddenBeforeQuit)
                await fixture.drainPinQueue(pins.annotationCompressionQueue)
                XCTAssertEqual(fixture.coldFiles().count, hiddenBeforeQuit)

                if limit > 0 {
                    pins.history.canWrite = { _ in false }
                    let cancelled = expectation(description: "The app cancelled quit after a history write failure")
                    delegate.quitReply = { _, allowed in
                        XCTAssertFalse(allowed)
                        cancelled.fulfill()
                    }
                    XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
                    await fulfillment(of: [cancelled], timeout: 5)
                    XCTAssertTrue(pins.quitFailed)
                    XCTAssertFalse(pins.isQuitting)
                    XCTAssertEqual(pins.windows.map(\.window), [first.window, second.window, third.window])
                    XCTAssertEqual(pins.hiddenCount, hiddenBeforeQuit)
                    XCTAssertFalse(first.window.isVisible)
                    XCTAssertFalse(second.window.isVisible)
                    XCTAssertEqual(third.window.isVisible, layout == .mixed)
                    pins.history.canWrite = { _ in true }
                }

                let retired = expectation(description: "The app confirms safe quit without actually terminating")
                delegate.quitReply = { _, allowed in
                    XCTAssertTrue(allowed)
                    retired.fulfill()
                }
                XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
                await fulfillment(of: [retired], timeout: 5)
                XCTAssertEqual(pins.count, 0)
                XCTAssertEqual(pins.hiddenCount, 0)

                let reopened = AirSnipAppController(configURL: app.configURL, pinPasteboard: fixture.pasteboard)
                let status = reopened.setupStatusBarItem()
                defer {
                    NSStatusBar.system.removeStatusItem(status)
                    reopened.pinManager.finishQuit(true)
                    reopened.settingsController = nil
                }
                XCTAssertEqual(reopened.pinManager.count, 0)
                XCTAssertEqual(reopened.pinManager.hiddenCount, 0)
                XCTAssertEqual(status.length, NSStatusItem.squareLength)
                XCTAssertEqual(status.button?.image?.size, CGSize(width: 18, height: 18))

                for expected in 1...3 {
                    await withCheckedContinuation { done in reopened.triggerPinOrRestore { done.resume() } }
                    XCTAssertEqual(reopened.pinManager.count, min(expected, limit))
                }
                XCTAssertEqual(reopened.pinManager.windows.compactMap(\.originalText), limit == 0 ? [] : ["Third", "Second"])
                XCTAssertEqual(reopened.pinManager.hiddenCount, 0)
            }
        }
    }

    private enum QuitPinLayout {
        case mixed
        case allHidden
    }

    private func assertLimitWarning(_ limit: AdmissionLimit, count: Int, file: StaticString = #filePath, line: UInt = #line) {
        let labels = toastTextFields(in: visibleToastWindow?.contentView).map(\.stringValue)
        let reason = limit == .count ? "Pin limit reached" : "Close the existing oversized pin first"
        XCTAssertTrue(labels.contains(reason), "\(labels)", file: file, line: line)
        let guidance = labels.joined(separator: " ")
        XCTAssertTrue(guidance.contains("There are \(count) pins (\(count) hidden)"), guidance, file: file, line: line)
        XCTAssertTrue(guidance.contains("Show All Pins") && guidance.contains("Close All Pins"), guidance, file: file, line: line)
    }

    private func makeOversizedImage() throws -> CGImage {
        // Grayscale keeps the fixture compact; admission budgets four bytes per decoded pixel.
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 8192, height: 8193, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }

    private func iconBitmap(_ image: NSImage, scale: Int) throws -> PixelBufferRGBA {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(image.size.width) * scale, height: Int(image.size.height) * scale,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        image.draw(in: CGRect(origin: .zero, size: image.size))
        return try XCTUnwrap(PixelBufferRGBA(cgImage: XCTUnwrap(context.makeImage())))
    }

    private func assertWindowServerOrder(_ expected: [PinWindowController], comparedWith all: [PinWindowController],
                                         file: StaticString = #filePath, line: UInt = #line) async throws {
        let numbers = Set(all.map { $0.window.windowNumber })
        let expectedNumbers = expected.map { $0.window.windowNumber }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        var observed: [Int] = []
        repeat {
            let entries = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
            observed = entries.compactMap { $0[kCGWindowNumber as String] as? Int }.filter { numbers.contains($0) }
            if observed == expectedNumbers { return }
            try await Task.sleep(for: .milliseconds(15))
        } while ContinuousClock.now < deadline
        XCTAssertEqual(observed, expectedNumbers, file: file, line: line)
    }

    private func makeFixture(
        readHistoryImage: @escaping (URL) -> CGImage? = ClosedPinHistory.readImageFile,
        ocr: OCRBubbleManager? = nil,
        configure: (inout AirSnipConfig) -> Void = { _ in }
    ) throws -> PinVisibilityFixture {
        let fixture = try PinVisibilityFixture(readHistoryImage: readHistoryImage, ocr: ocr, configure: configure)
        addTeardownBlock { await fixture.cleanup() }
        return fixture
    }
}

private final class RevealGate {
    private let lock = NSLock()
    private var received = Set<Int>()
    private let gates: [Int: DispatchSemaphore]
    private let started = DispatchSemaphore(value: 0)
    private let finished = DispatchSemaphore(value: 0)

    init(widths: Range<Int>) {
        gates = Dictionary(uniqueKeysWithValues: widths.map { ($0, DispatchSemaphore(value: 0)) })
    }

    var widths: Set<Int> { lock.withLock { received } }

    func read(_ original: PinColdStore.Original) -> PinAnnotationOutput? {
        let width = original.raster.pixelWidth
        _ = lock.withLock { received.insert(width) }
        started.signal()
        _ = gates[width]?.wait(timeout: .now() + 8)
        defer { finished.signal() }
        return original.loadPin()
    }

    func release(_ width: Int) { gates[width]?.signal() }
    func releaseAll() { for gate in gates.values { gate.signal() } }
    func waitForStart() -> Bool { started.wait(timeout: .now() + 2) == .success }
    func waitForFinish() -> Bool { finished.wait(timeout: .now() + 2) == .success }
}

@MainActor
private final class PinVisibilityFixture {
    let app: AirSnipAppController
    let root: URL
    let historyRoot: URL
    let pasteboard: NSPasteboard
    let screen: NSScreen
    let image: CGImage
    private var statusItem: NSStatusItem?
    private let previousLanguage = L10n.current
    private let previousTheme = ToastHUD.getTheme
    private let wasActive: Bool
    private let originalCursor: NSCursor

    init(readHistoryImage: @escaping (URL) -> CGImage?, ocr: OCRBubbleManager?, configure: (inout AirSnipConfig) -> Void) throws {
        let application = NSApplication.shared
        screen = try XCTUnwrap(NSScreen.main)
        wasActive = application.isActive
        originalCursor = NSCursor.current
        image = try XCTUnwrap(PixelBufferRGBA(width: 160, height: 120, rgba: Array(repeating: 255, count: 160 * 120 * 4)).makeCGImage())
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        historyRoot = root.appendingPathComponent("history", isDirectory: true)
        let configURL = root.appendingPathComponent("config.json")
        var config = AirSnipConfig()
        config.language = .en
        config.pinPosition = .original
        config.pinBorder = true
        config.lastSaveDirectory = root.path
        config.pinHistoryDirectory = historyRoot.path
        config.showCompletionToast = false
        config.smartPngCompression = false
        config.compressClipboardPng = false
        configure(&config)
        try config.save(to: configURL)
        pasteboard = .withUniqueName()
        app = AirSnipAppController(
            configURL: configURL, pinPasteboard: pasteboard, pinHistoryCloseTime: Date.init,
            ocrManager: ocr, readHistoryImage: readHistoryImage
        )
        app.hotkeyManager.keyboardRegistrationOverride = { _, _ in true }
    }

    func openPin(image: CGImage? = nil, at origin: CGPoint? = nil, text: String? = nil) throws -> PinWindowController {
        XCTAssertTrue(app.pinManager.createPin(
            cgImage: image ?? self.image, backingScale: 1, preferredScreenOriginAppKit: origin,
            config: app.config, originalText: text
        ))
        return try XCTUnwrap(app.pinManager.windows.last)
    }

    func statusMenu() -> NSMenu {
        let menu = NSMenu()
        app.menuNeedsUpdate(menu)
        return menu
    }

    func selectStatusItem(_ title: String) throws {
        try select(title, from: statusMenu())
    }

    func select(_ title: String, from menu: NSMenu) throws {
        let index = try XCTUnwrap(menu.items.firstIndex { $0.title == title }, "Missing \(title)")
        menu.performActionForItem(at: index)
    }

    func pinMenu(for pin: PinWindowController) throws -> NSMenu {
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: CGPoint(x: 20, y: 20), modifierFlags: [], timestamp: 0,
            windowNumber: pin.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        return try XCTUnwrap(pin.window.contentView?.menu(for: event))
    }

    func installStatusItem() -> NSStatusItem {
        let item = app.setupStatusBarItem()
        statusItem = item
        return item
    }

    var coldRoot: URL { app.configURL.deletingPathExtension().appendingPathExtension("pin-cold") }

    func coldFiles() -> [URL] {
        let files = FileManager.default.enumerator(at: coldRoot, includingPropertiesForKeys: nil)
        return (files?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "png" }
    }

    func drainPinQueue(_ queue: DispatchQueue) async {
        await withCheckedContinuation { done in
            queue.async { DispatchQueue.main.async { done.resume() } }
        }
    }

    func finishHistoryWrites() async {
        await withCheckedContinuation { done in app.pinManager.finishHistoryWrites { done.resume() } }
    }

    func triggerF3() async {
        await withCheckedContinuation { done in app.triggerPinOrRestore { done.resume() } }
    }

    func captureSnapshot() throws -> CapturedScreenSnapshot {
        let frame = CGRect(origin: screen.visibleFrame.origin, size: CGSize(width: 800, height: 480))
        let image = try XCTUnwrap(PixelBufferRGBA(
            width: 800, height: 480, rgba: Array(repeating: 255, count: 800 * 480 * 4)
        ).makeCGImage())
        return CapturedScreenSnapshot(
            screen: screen, frameInGlobalAppKit: frame, frameTopDown: ASRect(x: 0, y: 0, width: 800, height: 480),
            cgImage: image, backingScale: 1, windowsLocalTopDown: []
        )
    }

    func startCapture(mode: CaptureSessionCoordinator.SessionMode = .normalCapture) async throws -> CaptureSessionCoordinator {
        let snapshot = try captureSnapshot()
        app.hasRecordingPermission = { true }
        app.captureDisplays = { [snapshot] }
        app.startScreenCaptureOverlay(mode: mode)
        await app.snapshotTask?.value
        return try XCTUnwrap(app.activeCaptureSession)
    }

    func selectCaptureRegion(in canvas: OverlayCanvasView) throws -> ASRect {
        try drag(in: canvas, from: CGPoint(x: 80, y: 90), to: CGPoint(x: 480, y: 330))
        return try XCTUnwrap(canvas.selection)
    }

    func clickToolbar(_ slot: ToolbarSlot, in canvas: OverlayCanvasView) throws {
        canvas.display()
        let target = try XCTUnwrap(canvas.toolbarItemRect(id: slot.key), "Missing toolbar action \(slot.key)")
        let point = CGPoint(x: target.midX, y: target.midY)
        try sendMouse(.leftMouseDown, at: point, in: canvas)
        try sendMouse(.leftMouseUp, at: point, in: canvas)
    }

    func drag(in canvas: OverlayCanvasView, from start: CGPoint, to end: CGPoint) throws {
        try sendMouse(.leftMouseDown, at: start, in: canvas)
        try sendMouse(.leftMouseDragged, at: end, in: canvas)
        try sendMouse(.leftMouseUp, at: end, in: canvas)
    }

    private func sendMouse(_ type: NSEvent.EventType, at point: CGPoint, in canvas: OverlayCanvasView) throws {
        let window = try XCTUnwrap(canvas.window)
        let location = canvas.convert(point, to: nil)
        let pointer = CursorSystemProbe(location: window.convertPoint(toScreen: location))
        try pointer.installPointerLocation()
        defer { pointer.restore() }
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        switch type {
        case .leftMouseDown: canvas.mouseDown(with: event)
        case .leftMouseDragged: canvas.mouseDragged(with: event)
        case .leftMouseUp: canvas.mouseUp(with: event)
        default: XCTFail("Unexpected mouse event \(type)")
        }
    }

    func waitFor<T>(_ description: String, value: () -> T?) async throws -> T {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        repeat {
            if let result = value() { return result }
            try await Task.sleep(for: .milliseconds(15))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(value(), description)
    }

    func cleanup() async {
        app.beginQuit()
        app.pinManager.finishQuit(true)
        await finishHistoryWrites()
        await withCheckedContinuation { done in app.flushPreferences { done.resume() } }
        app.hotkeyManager.unregisterAll()
        app.settingsController = nil
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        pasteboard.releaseGlobally()
        ToastHUD.getTheme = previousTheme
        L10n.current = previousLanguage
        if !wasActive, NSApp.isActive { NSApp.deactivate() }
        originalCursor.set()
        try? FileManager.default.removeItem(at: root)
    }
}
