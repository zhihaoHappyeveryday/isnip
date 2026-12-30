import AppKit
import Carbon
import AirSnipCore
import XCTest
@testable import AirSnipApp

final class OCRCopyCloseTests: XCTestCase {
    @MainActor
    func testVisiblePinCanRunOCRWhileAnotherPinHasItsWindowedEditorOpen() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let configURL = root.appendingPathComponent("config.json")
        var config = AirSnipConfig(language: .en)
        config.pinHistoryLimit = 0
        config.pinAnnotationCoversDesktop = false
        config.uiScale = .p100
        config.ocr.autoCopy = false
        let previousLanguage = L10n.current
        let previousTheme = ToastHUD.getTheme
        defer {
            L10n.current = previousLanguage
            ToastHUD.getTheme = previousTheme
            try? FileManager.default.removeItem(at: root)
        }
        try config.save(to: configURL)

        var recognized: CGImage?
        let manager = OCRBubbleManager(recognizeImage: { raster, _, _ in
            recognized = raster
            return .init(rawText: "Other pin", paragraphText: "Other pin")
        }, writeText: { _ in XCTFail("Manual OCR must not copy automatically"); return false })
        let board = NSPasteboard.withUniqueName()
        let app = AirSnipAppController(configURL: configURL, pinPasteboard: board,
                                       pinHistoryCloseTime: Date.init, ocrManager: manager)
        defer {
            manager.dismiss()
            app.activeCaptureSession?.cancelSession()
            app.pinManager.closeAll()
            board.releaseGlobally()
        }

        let firstImage = try XCTUnwrap(PixelBufferRGBA(width: 80, height: 64,
            rgba: Array(repeating: 255, count: 80 * 64 * 4)).makeCGImage())
        let otherImage = try XCTUnwrap(PixelBufferRGBA(width: 64, height: 48,
            rgba: Array(repeating: 255, count: 64 * 48 * 4)).makeCGImage())
        let visible = screen.visibleFrame
        XCTAssertTrue(app.pinManager.createPin(cgImage: firstImage, backingScale: 1,
            preferredScreenOriginAppKit: CGPoint(x: visible.minX + 24, y: visible.maxY - 88), config: app.config))
        let firstPin = try XCTUnwrap(app.pinManager.windows.first)
        XCTAssertTrue(app.pinManager.createPin(cgImage: otherImage, backingScale: 1,
            preferredScreenOriginAppKit: CGPoint(x: visible.maxX - 88, y: visible.minY + 24), config: app.config))
        let otherPin = try XCTUnwrap(app.pinManager.windows.last)

        app.startPinAnnotation(pin: firstPin)
        let editor = try XCTUnwrap(app.activeCaptureSession)
        let overlay = try XCTUnwrap(NSApp.windows.first { editor.activeWindowNumbers.contains($0.windowNumber) })
        XCTAssertTrue(overlay.isVisible)
        XCTAssertFalse(overlay.frame.intersects(otherPin.window.frame))
        XCTAssertTrue(otherPin.window.isVisible)

        let rightClick = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown,
            location: NSPoint(x: 24, y: 24), modifierFlags: [], timestamp: 0, windowNumber: otherPin.window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(otherPin.window.contentView?.menu(for: rightClick))
        let ocr = try XCTUnwrap(menu.item(withTitle: "Extract Text (OCR)"))
        let action = try XCTUnwrap(ocr.action)
        XCTAssertTrue(NSApp.sendAction(action, to: ocr.target, from: ocr))
        let source = try XCTUnwrap(manager.sourceImage, "The windowed editor must not disable OCR on the other visible pin")
        XCTAssertTrue(source === otherImage)
        try await waitForRecognition(manager)
        XCTAssertTrue(recognized === otherImage)
        XCTAssertEqual(manager.text, "Other pin")
        XCTAssertTrue(app.activeCaptureSession === editor)
        XCTAssertEqual(editor.phase, .editing)
        XCTAssertTrue(overlay.isVisible)
    }

    @MainActor
    func testClipboardReplacementDoesNotChangeRetryPixels() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let url = root.appendingPathComponent("config.json")
        var config = AirSnipConfig()
        config.ocr.autoCopy = false
        try config.save(to: url)
        var seen: [CGImage] = []
        let manager = OCRBubbleManager(recognizeImage: { image, _, _ in
            seen.append(image)
            return .init(rawText: "authorized", paragraphText: "authorized")
        }, writeText: { _ in XCTFail(); return false })
        defer { manager.dismiss(); board.releaseGlobally(); try? FileManager.default.removeItem(at: root) }
        let app = AirSnipAppController(configURL: url, pinPasteboard: board, pinHistoryCloseTime: Date.init, ocrManager: manager)
        let source = try image()
        XCTAssertTrue(board.writeObjects([NSImage(cgImage: source, size: .zero)]))
        app.triggerOCRFromClipboard()
        board.clearContents()
        board.setString("replacement", forType: .string)
        try await waitForRecognition(manager)
        manager.retryRecognition()
        try await waitForRecognition(manager)
        XCTAssertEqual(seen.count, 2)
        XCTAssertTrue(seen.first === seen.last)
        XCTAssertEqual(seen.first?.width, source.width)
        XCTAssertEqual(board.string(forType: .string), "replacement")
    }

    @MainActor
    func testManualOCRAndFileShareAdmissionOrderEvenWhenBothReturnLate() async throws {
        _ = NSApplication.shared
        var copies: [String] = []
        var recognizeContinuations: [CheckedContinuation<OCRRecognitionResult, Error>] = []
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            try await withCheckedThrowingContinuation { recognizeContinuations.append($0) }
        }, writeText: { copies.append($0); return true })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { manager.dismiss(); try? FileManager.default.removeItem(at: root) }
        var file: CheckedContinuation<CGImage, Error>?
        var config = AirSnipConfig()
        config.ocr.autoCopy = true
        config.showCompletionToast = false
        let pixels = try image()
        let url = root.appendingPathComponent("fixture")
        func choose() {
            manager.recognizeFile(url, config: config) { _ in try await withCheckedThrowingContinuation { file = $0 } }
        }

        // Case 1: direct OCR started first, then file OCR admitted before first returns.
        manager.recognizeAndPresent(rawSelectionImage: pixels, anchorScreenPoint: nil, config: config)
        try await waitUntil { recognizeContinuations.count == 1 }
        choose()
        try await waitUntil { file != nil }
        recognizeContinuations.removeFirst().resume(returning: .init(rawText: "old", paragraphText: "old"))
        file?.resume(returning: pixels); file = nil
        try await waitUntil { recognizeContinuations.count == 1 }
        recognizeContinuations.removeFirst().resume(returning: .init(rawText: "file", paragraphText: "file"))
        try await waitUntil { copies == ["file"] }

        // Case 2: file decode started first, then a new OCR admitted before file decode finishes.
        config.ocr.autoCopy = false
        choose()
        try await waitUntil { file != nil }
        manager.recognizeAndPresent(rawSelectionImage: pixels, anchorScreenPoint: nil, config: config)
        try await waitUntil { recognizeContinuations.count == 1 }
        file?.resume(returning: pixels); file = nil
        recognizeContinuations.removeFirst().resume(returning: .init(rawText: "manual", paragraphText: "manual"))
        try await waitUntil { manager.text == "manual" }
        manager.recognizeFile(nil, config: config)
        XCTAssertEqual(manager.text, "manual", "Cancelling the chooser is not a replacement")
        XCTAssertEqual(copies, ["file"])
    }

    @MainActor
    func testPanelFrameClampsAcrossMultiDisplayNegativeCoordinatesAndAvoidsAnchor() {
        let screens = [
            NSRect(x: 0, y: 0, width: 1440, height: 900),
            NSRect(x: -1920, y: 180, width: 1920, height: 1080),
            NSRect(x: 1440, y: -900, width: 1280, height: 800),
        ]
        for screen in screens {
            for size in [NSSize(width: 480, height: 350), NSSize(width: 440, height: 560)] {
                for anchor in [
                    NSPoint(x: screen.minX, y: screen.minY),
                    NSPoint(x: screen.maxX, y: screen.maxY),
                    NSPoint(x: screen.midX, y: screen.midY),
                ] {
                    let frame = OCRBubbleManager.panelFrame(size: size, near: anchor, visibleFrame: screen)
                    XCTAssertTrue(screen.insetBy(dx: 12, dy: 12).contains(frame),
                                  "Panel escaped visible screen \(screen): \(frame)")
                    XCTAssertFalse(frame.contains(anchor),
                                   "Panel obscured anchor \(anchor): \(frame)")
                }
            }
        }
    }

    @MainActor
    func testClosingResultOrEscClearsAllCopiesAndIsolatesRetiredPanel() async throws {
        _ = NSApplication.shared
        for escape in [false, true] {
            let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
            var writes: [String] = []
            var reply = OCRRecognitionResult(rawText: "original text", paragraphText: "merged text", barcodes: ["fixture barcode"])
            let manager = OCRBubbleManager(recognizeImage: { _, _, _ in reply },
                                           writeText: { writes.append($0); return true })
            var config = AirSnipConfig()
            config.ocr.autoCopy = false
            config.ocr.closeAfterCopy = false
            config.showCompletionToast = false
            let raster = try image()
            manager.recognizeAndPresent(rawSelectionImage: raster, anchorScreenPoint: nil, config: config)
            try await waitForRecognition(manager)
            let panel = try XCTUnwrap(newPanel(since: existing))
            manager.copyCurrentText()
            XCTAssertTrue(manager.copiedFeedback)
            XCTAssertEqual(manager.barcodes, ["fixture barcode"])
            if escape { panel.cancelOperation(nil) } else { panel.close() }
            XCTAssertFalse(panel.isVisible)
            XCTAssertNil(manager.sourceImage)
            XCTAssertFalse(manager.copiedFeedback)
            XCTAssertTrue(manager.barcodes.isEmpty)
            manager.mergeLineBreaks.toggle()
            XCTAssertTrue(manager.text.isEmpty)
            XCTAssertEqual(writes.count, 1)
            // Even if AppKit still holds the retired panel, its editor and actions must not
            // retain the old document or dismiss the next user's result.
            XCTAssertNil(panel.contentView)
            reply = OCRRecognitionResult(rawText: "next result", paragraphText: "next result")
            manager.recognizeAndPresent(rawSelectionImage: raster, anchorScreenPoint: nil, config: config)
            try await waitForRecognition(manager)
            panel.cancelOperation(nil)
            XCTAssertEqual(manager.text, "next result")
            manager.dismiss()
        }
    }

    @MainActor
    func testAutomaticCopyDoesNotShowARecognitionWindowWhenBothSettingsAreOn() async throws {
        _ = NSApplication.shared
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            OCRRecognitionResult(rawText: "First line\nSecond line", paragraphText: "First line Second line")
        }, writeText: { OutputService.copyStringToClipboard($0, to: pasteboard) })
        defer { manager.dismiss() }
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))

        var config = AirSnipConfig()
        config.ocr.autoCopy = true
        config.showCompletionToast = false
        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)

        XCTAssertNil(newPanel(since: existing), "The panel must stay hidden while OCR runs")
        try await waitForRecognition(manager)
        XCTAssertEqual(pasteboard.string(forType: .string), "First line\nSecond line")
        XCTAssertNil(newPanel(since: existing))
        XCTAssertNil(manager.sourceImage, "Closed OCR must release the screenshot")
        XCTAssertEqual(manager.text, "", "An ended background OCR must also release its text")
        XCTAssertTrue(manager.barcodes.isEmpty)
    }

    @MainActor
    func testHiddenOCRUsesSourceButManualCopyUsesResultWindowDisplay() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in .init(rawText: "ok", paragraphText: "ok") },
                                       writeText: { OutputService.copyStringToClipboard($0, to: board) })
        let resolve = ToastHUD.resolveDisplay
        defer { manager.dismiss(); ToastHUD.resolveDisplay = resolve }
        var ids: [UInt32] = []
        ToastHUD.resolveDisplay = { id in ids.append(id); return nil }
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        var config = AirSnipConfig()
        config.showCompletionToast = true
        config.ocr.closeAfterCopy = true
        for auto in [true, false] {
            config.ocr.autoCopy = auto
            manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config, sourceDisplayID: 777)
            try await waitForRecognition(manager)
            if auto { XCTAssertEqual(ids, [777]) }
            else {
                let screen = try XCTUnwrap(newPanel(since: existing)?.screen)
                manager.copyCurrentText()
                XCTAssertEqual(ids, [777, try XCTUnwrap(screen.captureID)])
            }
        }
    }

    @MainActor
    func testSlowAutomaticCopyShowsProgressUntilRecognitionFinishes() async throws {
        _ = NSApplication.shared
        let clock = FeedbackTestClock()
        clock.installForToastDismissal(in: self)
        let recognition = AsyncStream<Void>.makeStream()
        var copiedText: String?
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            var waiting = recognition.stream.makeAsyncIterator()
            _ = await waiting.next()
            return OCRRecognitionResult(rawText: "Recognized text", paragraphText: "Recognized text")
        }, writeText: {
            copiedText = $0
            return true
        })
        defer {
            recognition.continuation.finish()
            manager.dismiss()
        }
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        var config = AirSnipConfig()
        config.language = .en
        config.showCompletionToast = false
        config.ocr.autoCopy = true
        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)

        XCTAssertNil(toast(titled: "Recognizing Text"))
        try await waitUntil { self.toast(titled: "Recognizing Text") != nil }
        XCTAssertNotNil(toast(titled: "Recognizing Text"))
        XCTAssertTrue(clock.pendingDeadlines.isEmpty, "Recognition progress stays up until its owner closes it")
        XCTAssertNil(newPanel(since: existing))

        manager.closeAfterCopy = false
        recognition.continuation.yield()
        try await waitForRecognition(manager)
        XCTAssertEqual(copiedText, "Recognized text")
        XCTAssertNil(toast(titled: "Recognizing Text"))
        XCTAssertNil(toast(titled: "Copied"))
        XCTAssertNil(newPanel(since: existing), "A request started in the background stays hidden after a successful copy")
    }

    @MainActor
    func testRevocationDuringPublicationCannotPromoteARouteOrPublishOldCodes() async throws {
        _ = NSApplication.shared
        var calls = 0
        let verification = OCRVerification(capacity: { .init(available: 100, important: nil) }, probe: { _ in .missingAnchors })
        let recovery = OCRRecovery(verification: verification, scan: { _ in [] }) { _, _ in
            .init(rawText: "text", paragraphText: "text", barcodes: ["old"])
        }
        let replacement = try image()
        let manager = OCRBubbleManager(recognizeImage: { img, _, _ in
            if img === replacement { return .init(rawText: "new", paragraphText: "new") }
            calls += 1
            throw NSError(domain: "TextRecognition.CRImageReaderError", code: 9)
        }, writeText: { _ in XCTFail(); return false }, recovery: recovery)
        defer { manager.dismiss() }
        var config = AirSnipConfig()
        config.ocr.autoCopy = false
        var revoked = false
        let observer = manager.$isRecognizing.dropFirst(2).sink { busy in
            if !busy, !revoked { revoked = true; manager.dismiss() }
        }
        let raster = try image()
        manager.recognizeAndPresent(rawSelectionImage: raster, anchorScreenPoint: nil, config: config)
        try await waitUntil { revoked }
        observer.cancel()
        let storage = manager.$storageAdvice.sink { advice in
            if advice == .low { manager.recognizeAndPresent(rawSelectionImage: replacement, anchorScreenPoint: nil, config: config) }
        }
        manager.recognizeAndPresent(rawSelectionImage: raster, anchorScreenPoint: nil, config: config)
        try await waitUntil { !manager.isRecognizing && manager.text == "new" }
        storage.cancel()
        XCTAssertEqual(manager.text, "new")
        XCTAssertTrue(manager.barcodes.isEmpty)
        for _ in 0..<2 {
            manager.recognizeAndPresent(rawSelectionImage: raster, anchorScreenPoint: nil, config: config)
            try await waitForRecognition(manager)
        }
        XCTAssertEqual(calls, 4)
    }

    @MainActor
    func testRevocationAtDeliveryCannotCopyOrCloseTheNextResult() async throws {
        _ = NSApplication.shared
        var writes: [String] = []
        var config = AirSnipConfig()
        config.ocr.autoCopy = true
        config.showCompletionToast = false
        let replacement = try image()
        var nextConfig = config
        nextConfig.ocr.autoCopy = false
        var manager: OCRBubbleManager!
        manager = OCRBubbleManager(recognizeImage: { img, _, _ in
            if img === replacement { return .init(rawText: "new", paragraphText: "new") }
            return .init(rawText: "old", paragraphText: "old")
        }, writeText: {
            writes.append($0)
            manager.recognizeAndPresent(rawSelectionImage: replacement, anchorScreenPoint: nil, config: nextConfig)
            return true
        })
        defer { manager.dismiss(); manager = nil }
        var revoked = false
        let observer = manager.$isRecognizing.dropFirst(2).sink { busy in
            guard !busy, !revoked else { return }
            revoked = true
            manager.dismiss()
        }
        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)
        try await waitUntil { revoked }
        observer.cancel()
        XCTAssertTrue(writes.isEmpty)
        XCTAssertNil(manager.sourceImage)
        XCTAssertTrue(manager.text.isEmpty)

        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)
        try await waitUntil { !manager.isRecognizing && manager.text == "new" }
        XCTAssertEqual(writes, ["old"])
        XCTAssertEqual(manager.text, "new")
    }

    @MainActor
    func testLowSpaceAutomaticCloseRetainsOnlyAnExplicitShortLivedDiagnosticAction() async throws {
        _ = NSApplication.shared
        var writes: [String] = [], logs: [String] = []
        let verification = OCRVerification(capacity: { .init(available: 50, important: nil) }, probe: { _ in .missingAnchors })
        let recovery = OCRRecovery(verification: verification, scan: { _ in [] }) { _, _ in
            .init(rawText: "PRIVATE", paragraphText: "PRIVATE")
        }
        recovery.log = { logs.append($0) }
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            throw NSError(domain: "TextRecognition.CRImageReaderError", code: 1)
        }, writeText: { writes.append($0); return true }, recovery: recovery)
        defer { manager.dismiss() }
        var config = AirSnipConfig(language: .en)
        config.ocr.autoCopy = true
        config.ocr.closeAfterCopy = true
        config.showCompletionToast = false
        for replace in [false, true] {
            manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)
            try await waitForRecognition(manager)
            XCTAssertNil(manager.sourceImage)
            XCTAssertTrue(manager.text.isEmpty)
            XCTAssertEqual(writes.last, "PRIVATE")
            let toast = try XCTUnwrap(visibleToastWindow)
            guard !toast.ignoresMouseEvents else { return XCTFail("Expected an actionable storage notice") }
            XCTAssertTrue(toastTextFields(in: toast.contentView).contains { $0.stringValue.contains("Copy Diagnostics") })
            if replace { manager.beginResult() }
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 40, y: 20), modifierFlags: [],
                timestamp: 0, windowNumber: toast.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            toast.sendEvent(click)
            toast.sendEvent(click)
            XCTAssertEqual(writes, replace ? ["PRIVATE", logs[0], "PRIVATE"] : ["PRIVATE", logs[0]])
            XCTAssertFalse(logs[0].contains("PRIVATE"))
        }
    }

    @MainActor
    func testClickOnSlowBackgroundProgressCancelsWithoutOpeningAResultOrCopying() async throws {
        _ = NSApplication.shared
        let recognition = AsyncStream<Void>.makeStream()
        var cancelled = false
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            var waiting = recognition.stream.makeAsyncIterator()
            _ = await waiting.next()
            cancelled = Task.isCancelled
            return OCRRecognitionResult(rawText: "Late text", paragraphText: "Late text")
        }, writeText: { _ in XCTFail("Cancelled OCR must not copy"); return false })
        defer { manager.dismiss(); recognition.continuation.finish() }
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        var config = AirSnipConfig(language: .en)
        config.ocr.autoCopy = true
        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)
        try await waitUntil { self.toast(titled: "Recognizing Text") != nil }
        let progress = try XCTUnwrap(toast(titled: "Recognizing Text"))
        XCTAssertFalse(progress.ignoresMouseEvents)
        XCTAssertTrue(toastTextFields(in: progress.contentView).contains { $0.stringValue == "Click to cancel" })
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 40, y: 20), modifierFlags: [],
            timestamp: 0, windowNumber: progress.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        progress.sendEvent(click)
        XCTAssertFalse(manager.isRecognizing)
        XCTAssertNil(manager.sourceImage)
        XCTAssertNil(toast(titled: "Recognizing Text"))
        XCTAssertNil(newPanel(since: existing))
        try await waitUntil { cancelled }
        XCTAssertTrue(cancelled)
    }

    @MainActor
    func testReplacingBackgroundOCRClearsItsProgressAndCopiesOnlyTheNewResult() async throws {
        _ = NSApplication.shared
        var firstRequest: CheckedContinuation<Void, Never>?
        var oldResultReturned = false
        var attempts = 0
        var copies: [String] = []
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            attempts += 1
            if attempts == 1 {
                await withCheckedContinuation { firstRequest = $0 }
                oldResultReturned = true
                return OCRRecognitionResult(rawText: "Old text", paragraphText: "Old text")
            }
            return OCRRecognitionResult(rawText: "New text", paragraphText: "New text")
        }, writeText: {
            copies.append($0)
            return true
        })
        defer {
            firstRequest?.resume()
            manager.dismiss()
        }
        var config = AirSnipConfig()
        config.language = .en
        config.ocr.autoCopy = true
        config.showCompletionToast = false
        let image = try image()
        manager.recognizeAndPresent(rawSelectionImage: image, anchorScreenPoint: nil, config: config)
        try await waitUntil { self.toast(titled: "Recognizing Text") != nil }
        XCTAssertNotNil(toast(titled: "Recognizing Text"))

        manager.recognizeAndPresent(rawSelectionImage: image, anchorScreenPoint: nil, config: config)
        XCTAssertNil(toast(titled: "Recognizing Text"))
        try await waitForRecognition(manager)
        let staleRequest = try XCTUnwrap(firstRequest)
        firstRequest = nil
        staleRequest.resume()
        try await waitUntil { oldResultReturned }
        XCTAssertTrue(oldResultReturned)
        XCTAssertEqual(copies, ["New text"])
    }

    @MainActor
    func testBackgroundRecognitionFailureOpensPanelAndCanBeRetried() async throws {
        _ = NSApplication.shared
        var shouldFail = true
        var copiedText: String?
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            if shouldFail { throw CocoaError(.fileReadCorruptFile) }
            return OCRRecognitionResult(rawText: "Recovered text", paragraphText: "Recovered text")
        }, writeText: {
            copiedText = $0
            return true
        })
        defer { manager.dismiss() }
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        var config = AirSnipConfig()
        config.ocr.autoCopy = true
        config.showCompletionToast = false
        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)

        try await waitForRecognition(manager)
        let panel = try XCTUnwrap(newPanel(since: existing))
        XCTAssertNotNil(manager.errorMessage)
        XCTAssertNil(copiedText)

        shouldFail = false
        manager.rerunRecognitionIfPossible()
        try await waitForRecognition(manager)
        XCTAssertEqual(copiedText, "Recovered text")
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor
    func testClipboardFailureRevealsTheTextAndAllowsManualCopy() async throws {
        _ = NSApplication.shared
        var clipboardAcceptsText = false
        var copiedText: String?
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            OCRRecognitionResult(rawText: "Recognized text", paragraphText: "Recognized text")
        }, writeText: {
            guard clipboardAcceptsText else { return false }
            copiedText = $0
            return true
        })
        defer { manager.dismiss() }
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        var config = AirSnipConfig()
        config.language = .en
        config.ocr.autoCopy = true
        config.showCompletionToast = false
        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)

        try await waitForRecognition(manager)
        let panel = try XCTUnwrap(newPanel(since: existing))
        XCTAssertEqual(manager.text, "Recognized text")
        XCTAssertNil(copiedText)
        XCTAssertNotNil(toast(titled: "Could Not Copy OCR Result"))

        manager.copyCurrentText()
        XCTAssertTrue(panel.isVisible)
        clipboardAcceptsText = true
        manager.copyCurrentText()
        XCTAssertEqual(copiedText, "Recognized text")
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor
    func testManualCopyRespectsTheCurrentSettingAndCopiesEditedTextFromAPinnedPanel() async throws {
        _ = NSApplication.shared
        var copiedText: String?
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            OCRRecognitionResult(rawText: "Recognized text", paragraphText: "Recognized text")
        }, writeText: {
            copiedText = $0
            return true
        })
        defer { manager.dismiss() }
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        var config = AirSnipConfig()
        config.language = .en
        config.ocr.closeAfterCopy = false
        manager.isPinnedOnTop = true
        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)
        try await waitForRecognition(manager)
        let panel = try XCTUnwrap(newPanel(since: existing))
        XCTAssertNil(copiedText)

        manager.text = "Edited first line\nSecond line"
        manager.copyCurrentText()
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(manager.copiedFeedback)
        XCTAssertEqual(copiedText, manager.text)

        manager.closeAfterCopy = true
        manager.copyCurrentText()
        XCTAssertFalse(panel.isVisible)
        XCTAssertNotNil(toast(titled: "Copied"))
    }

    @MainActor
    func testBarcodeButtonOnlyChecksAfterARealWrite() async throws {
        _ = NSApplication.shared
        let restoreAX = LocalAccessibility.enable()
        defer { restoreAX() }
        var writes: [String] = []
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            OCRRecognitionResult(rawText: "text", paragraphText: "text", barcodes: ["1234"])
        }, writeText: { writes.append($0); return writes.count == 2 })
        defer { manager.dismiss() }
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        var config = AirSnipConfig()
        config.language = .en
        config.ocr.autoCopy = false
        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)
        try await waitForRecognition(manager)
        let panel = try XCTUnwrap(newPanel(since: existing))
        func copyButton() -> NSObject? {
            LocalAccessibility.matches(in: panel) {
                LocalAccessibility.value("accessibilityIdentifier", on: $0) as? String == "barcode.copy.0"
            }.first
        }
        try await waitUntil { copyButton() != nil }
        for expected in ["Copy", "Copied"] {
            let button = try XCTUnwrap(copyButton())
            XCTAssertTrue((button as AnyObject).accessibilityPerformPress?() ?? false)
            try await waitUntil { copyButton()?.value(forKey: "accessibilityLabel") as? String == expected && !writes.isEmpty }
            XCTAssertEqual(copyButton()?.value(forKey: "accessibilityLabel") as? String, expected)
            XCTAssertEqual(manager.barcodes, ["1234"])
            XCTAssertTrue(panel.isVisible)
            XCTAssertNotNil(toast(titled: expected == "Copied" ? "Copied" : "Could not copy. Try again."))
        }
        XCTAssertEqual(writes, ["1234", "1234"])
    }

    @MainActor
    func testFirstRunResultPanelShowsSlowWarmupCopyAfterThresholdAndCancelResets() async throws {
        _ = NSApplication.shared
        let restoreAX = LocalAccessibility.enable()
        defer { restoreAX() }

        for (language, expectedNormal, expectedPrimary, expectedSecondary, expectedCancel) in [
            (
                AppLanguage.en,
                "Recognizing…",
                "Initializing offline OCR…",
                "First-time model setup after install or macOS updates takes ~20–30s. Future runs are instant.",
                "Cancel"
            ),
            (
                AppLanguage.zhHans,
                "识别中…",
                "首次初始化离线识字引擎…",
                "首次安装或系统更新后需初始化系统模型（约 20–30 秒），之后将秒速识别",
                "取消"
            ),
        ] {
            let clock = FeedbackTestClock()
            let recognition = AsyncStream<Void>.makeStream()
            var started = false
            var cancelled = false
            let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
                started = true
                var waiting = recognition.stream.makeAsyncIterator()
                _ = await waiting.next()
                cancelled = Task.isCancelled
                return OCRRecognitionResult(rawText: "Late", paragraphText: "Late")
            }, writeText: { _ in XCTFail("Panel mode must not auto-copy"); return false })
            manager.scheduleSlowWarmup = clock.schedule
            defer {
                recognition.continuation.finish()
                manager.dismiss()
            }

            let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
            var config = AirSnipConfig(language: language)
            config.ocr.autoCopy = false
            config.showCompletionToast = false
            manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)
            try await waitUntil { started }
            let panel = try XCTUnwrap(newPanel(since: existing))

            func panelStrings() -> [String] {
                LocalAccessibility.matches(in: panel) { _ in true }.compactMap { element in
                    if let value = LocalAccessibility.value("accessibilityValue", on: element) as? String, !value.isEmpty {
                        return value
                    }
                    if let title = LocalAccessibility.value("accessibilityTitle", on: element) as? String, !title.isEmpty {
                        return title
                    }
                    if let label = LocalAccessibility.value("accessibilityLabel", on: element) as? String, !label.isEmpty {
                        return label
                    }
                    return nil
                }
            }

            XCTAssertFalse(manager.isSlowWarmup)
            clock.advance(to: 2.49)
            XCTAssertFalse(manager.isSlowWarmup)
            try await waitUntil { panelStrings().contains(expectedNormal) }
            XCTAssertTrue(panelStrings().contains(expectedNormal))
            XCTAssertFalse(panelStrings().contains(expectedPrimary))

            // Shrink to minimum panel size (380x250) to verify wrapped slow-warmup copy and Cancel button fit cleanly.
            panel.setContentSize(NSSize(width: 380, height: 250))
            clock.advance(to: 2.5)
            XCTAssertTrue(manager.isSlowWarmup)
            XCTAssertTrue(panel.isVisible)

            try await waitUntil {
                let strings = panelStrings()
                return strings.contains(expectedPrimary)
                    && strings.contains(expectedSecondary)
                    && strings.contains(expectedCancel)
            }
            let strings = panelStrings()
            XCTAssertTrue(strings.contains(expectedPrimary), "Missing primary copy in \(strings)")
            XCTAssertTrue(strings.contains(expectedSecondary), "Missing secondary copy in \(strings)")

            let cancelButton = try XCTUnwrap(LocalAccessibility.matches(in: panel) {
                (LocalAccessibility.value("accessibilityTitle", on: $0) as? String) == expectedCancel
                    || (LocalAccessibility.value("accessibilityLabel", on: $0) as? String) == expectedCancel
            }.first)
            XCTAssertTrue((cancelButton as AnyObject).accessibilityPerformPress?() ?? false)

            XCTAssertFalse(manager.isRecognizing)
            XCTAssertFalse(manager.isSlowWarmup)
            XCTAssertFalse(panel.isVisible)
            XCTAssertTrue(clock.pendingDeadlines.isEmpty)
            try await waitUntil { cancelled }
            XCTAssertTrue(cancelled)
        }
    }

    @MainActor
    func testFirstRunSilentAutoCopyUpgradesToastDetailAndClickStillCancels() async throws {
        _ = NSApplication.shared
        let clock = FeedbackTestClock()
        let recognition = AsyncStream<Void>.makeStream()
        var cancelled = false
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            var waiting = recognition.stream.makeAsyncIterator()
            _ = await waiting.next()
            cancelled = Task.isCancelled
            return OCRRecognitionResult(rawText: "Late text", paragraphText: "Late text")
        }, writeText: { _ in XCTFail("Cancelled OCR must not copy"); return false })
        manager.scheduleSlowWarmup = clock.schedule
        defer {
            recognition.continuation.finish()
            manager.dismiss()
        }

        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        var config = AirSnipConfig(language: .en)
        config.ocr.autoCopy = true
        config.ocr.closeAfterCopy = true
        config.showCompletionToast = false
        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)

        try await waitUntil { self.toast(titled: "Recognizing Text") != nil }
        let initialToast = try XCTUnwrap(toast(titled: "Recognizing Text"))
        XCTAssertFalse(manager.isSlowWarmup)
        XCTAssertTrue(toastTextFields(in: initialToast.contentView).contains { $0.stringValue == "Click to cancel" })

        clock.advance(to: 2.5)
        XCTAssertTrue(manager.isSlowWarmup)
        let upgradedToast = try XCTUnwrap(toast(titled: "Recognizing Text"))
        XCTAssertFalse(upgradedToast.ignoresMouseEvents)
        XCTAssertTrue(toastTextFields(in: upgradedToast.contentView).contains {
            $0.stringValue == "First-time model setup (~20–30s) · Click to cancel"
        })

        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 40, y: 20), modifierFlags: [],
            timestamp: 0, windowNumber: upgradedToast.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        upgradedToast.sendEvent(click)

        XCTAssertFalse(manager.isRecognizing)
        XCTAssertFalse(manager.isSlowWarmup)
        XCTAssertNil(toast(titled: "Recognizing Text"))
        XCTAssertNil(visibleToastWindow)
        XCTAssertNil(newPanel(since: existing))
        try await waitUntil { cancelled }
        XCTAssertTrue(cancelled)

        // Verify Chinese silent-mode slow-warmup copy and clean teardown on dismiss.
        var zhContinuation: CheckedContinuation<OCRRecognitionResult, Error>?
        let zhClock = FeedbackTestClock()
        let zhManager = OCRBubbleManager(recognizeImage: { _, _, _ in
            try await withCheckedThrowingContinuation { zhContinuation = $0 }
        }, writeText: { _ in true })
        zhManager.scheduleSlowWarmup = zhClock.schedule
        defer {
            zhContinuation?.resume(throwing: CancellationError())
            zhManager.dismiss()
        }
        var zhConfig = AirSnipConfig(language: .zhHans)
        zhConfig.ocr.autoCopy = true
        zhConfig.ocr.closeAfterCopy = true
        zhConfig.showCompletionToast = false
        zhManager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: zhConfig)
        try await waitUntil { zhContinuation != nil }
        zhClock.advance(to: 2.5)
        XCTAssertTrue(zhManager.isSlowWarmup)
        let zhToast = try XCTUnwrap(toast(titled: "正在识别"))
        XCTAssertTrue(toastTextFields(in: zhToast.contentView).contains {
            $0.stringValue == "首次初始化离线识字引擎（约 20–30 秒）· 点击取消"
        })
        zhManager.dismiss()
        XCTAssertNil(toast(titled: "正在识别"))
        XCTAssertFalse(zhManager.isSlowWarmup)
    }

    @MainActor
    func testSlowWarmupWarmTrackingRespectsTextResultLanguageAndTallImages() async throws {
        _ = NSApplication.shared
        let clock = FeedbackTestClock()
        var pending: CheckedContinuation<OCRRecognitionResult, Error>?
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            try await withCheckedThrowingContinuation { pending = $0 }
        }, writeText: { _ in true })
        manager.scheduleSlowWarmup = clock.schedule
        defer {
            pending?.resume(throwing: CancellationError())
            manager.dismiss()
        }

        var config = AirSnipConfig(language: .en)
        config.ocr.autoCopy = false
        config.showCompletionToast = false
        config.ocr.language = "auto"

        func startAndAwait(_ raster: CGImage) async throws {
            pending = nil
            manager.recognizeAndPresent(rawSelectionImage: raster, anchorScreenPoint: nil, config: config)
            try await waitUntil { pending != nil }
        }

        // 1. Empty text (hasText == false) must NOT mark language warmed.
        try await startAndAwait(try image())
        pending?.resume(returning: OCRRecognitionResult(rawText: "", paragraphText: ""))
        pending = nil
        try await waitForRecognition(manager)
        XCTAssertFalse(manager.isSlowWarmup)

        try await startAndAwait(try image())
        clock.advance(to: clock.now + 2.5)
        XCTAssertTrue(manager.isSlowWarmup, "Empty result must not mark language as warmed")
        // 2. QR-only (hasText == false) must NOT mark language warmed.
        pending?.resume(returning: OCRRecognitionResult(rawText: "", paragraphText: "", barcodes: ["https://example.com"]))
        pending = nil
        try await waitForRecognition(manager)
        XCTAssertFalse(manager.isSlowWarmup)

        // 3. Failure must NOT mark language warmed.
        try await startAndAwait(try image())
        clock.advance(to: clock.now + 2.5)
        XCTAssertTrue(manager.isSlowWarmup, "Barcode-only result must not mark language as warmed")
        pending?.resume(throwing: CocoaError(.fileReadCorruptFile))
        pending = nil
        try await waitForRecognition(manager)
        XCTAssertFalse(manager.isSlowWarmup)

        // 4. Cancellation must NOT mark language warmed.
        try await startAndAwait(try image())
        clock.advance(to: clock.now + 2.5)
        XCTAssertTrue(manager.isSlowWarmup, "Failure must not mark language as warmed")
        manager.dismiss()
        pending?.resume(throwing: CancellationError())
        pending = nil
        XCTAssertFalse(manager.isSlowWarmup)

        // 5. Real text (hasText == true) marks "auto" warmed -> next slow run skips slow warmup.
        try await startAndAwait(try image())
        clock.advance(to: clock.now + 2.5)
        XCTAssertTrue(manager.isSlowWarmup, "Cancelled run must not mark language as warmed")
        pending?.resume(returning: OCRRecognitionResult(rawText: "Hello", paragraphText: "Hello"))
        pending = nil
        try await waitForRecognition(manager)
        XCTAssertFalse(manager.isSlowWarmup)

        try await startAndAwait(try image())
        XCTAssertTrue(clock.pendingDeadlines.isEmpty, "Warmed language must not schedule slow-warmup timer")
        clock.advance(to: clock.now + 10)
        XCTAssertFalse(manager.isSlowWarmup)
        pending?.resume(returning: OCRRecognitionResult(rawText: "Second", paragraphText: "Second"))
        pending = nil
        try await waitForRecognition(manager)

        // 6. Switching to an unwarmed language ("ko-KR") triggers slow warmup again.
        config.ocr.language = "ko-KR"
        try await startAndAwait(try image())
        clock.advance(to: clock.now + 2.5)
        XCTAssertTrue(manager.isSlowWarmup, "Unwarmed language must trigger slow warmup")
        pending?.resume(returning: OCRRecognitionResult(rawText: "안녕", paragraphText: "안녕"))
        pending = nil
        try await waitForRecognition(manager)
        XCTAssertFalse(manager.isSlowWarmup)

        // 7. Tall longshot (height > 4000) on unwarmed language must NOT misreport first-time setup.
        config.ocr.language = "ja-JP"
        let tallImage = try image(width: 4, height: 4001)
        try await startAndAwait(tallImage)
        XCTAssertTrue(clock.pendingDeadlines.isEmpty, "Tall image (> 4000px) must not schedule slow warmup")
        clock.advance(to: clock.now + 10)
        XCTAssertFalse(manager.isSlowWarmup)
        pending?.resume(throwing: CancellationError())
        pending = nil
        manager.dismiss()

        // 8. Boundary height == 4000 on unwarmed language still triggers slow warmup.
        config.ocr.language = "fr-FR"
        let boundaryImage = try image(width: 4, height: 4000)
        try await startAndAwait(boundaryImage)
        clock.advance(to: clock.now + 2.5)
        XCTAssertTrue(manager.isSlowWarmup, "Height == 4000 should still trigger slow warmup")
        pending?.resume(throwing: CancellationError())
        pending = nil
        manager.dismiss()
    }

    @MainActor
    func testEnteringRescuingCancelsSlowWarmupAndClearsState() async throws {
        _ = NSApplication.shared
        let verification = OCRVerification(
            capacity: { OCRVolume(available: 14_000_000, important: nil) },
            probe: { _ in .missingAnchors }
        )
        var workerContinuation: CheckedContinuation<OCRRecognitionResult, Error>?
        let recovery = OCRRecovery(verification: verification, scan: { _ in [] }) { _, _ in
            try await withCheckedThrowingContinuation { workerContinuation = $0 }
        }
        var mainContinuation: CheckedContinuation<OCRRecognitionResult, Error>?
        let clock = FeedbackTestClock()
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            try await withCheckedThrowingContinuation { mainContinuation = $0 }
        }, writeText: { _ in true }, recovery: recovery)
        manager.scheduleSlowWarmup = clock.schedule
        defer {
            mainContinuation?.resume(throwing: CancellationError())
            workerContinuation?.resume(throwing: CancellationError())
            manager.dismiss()
        }

        var config = AirSnipConfig(language: .en)
        config.ocr.autoCopy = false
        config.showCompletionToast = false

        // Case 1: slow warmup already active, then main fails and transitions into .rescuing -> clears isSlowWarmup.
        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)
        try await waitUntil { mainContinuation != nil }
        clock.advance(to: 2.5)
        XCTAssertTrue(manager.isSlowWarmup)

        mainContinuation?.resume(throwing: NSError(domain: "TextRecognition.CRImageReaderError", code: 1))
        mainContinuation = nil
        try await waitUntil { manager.recognitionPhase == .rescuing(slow: false) && workerContinuation != nil }
        XCTAssertFalse(manager.isSlowWarmup, "Entering .rescuing must immediately clear isSlowWarmup")
        XCTAssertTrue(clock.pendingDeadlines.isEmpty)

        workerContinuation?.resume(throwing: CancellationError())
        workerContinuation = nil
        manager.dismiss()

        // Case 2: main fails before 2.5s and enters .rescuing -> slow-warmup timer is cancelled and cannot fire late.
        config.ocr.language = "de-DE"
        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)
        try await waitUntil { mainContinuation != nil }
        XCTAssertFalse(clock.pendingDeadlines.isEmpty)

        mainContinuation?.resume(throwing: NSError(domain: "TextRecognition.CRImageReaderError", code: 1))
        mainContinuation = nil
        try await waitUntil { manager.recognitionPhase == .rescuing(slow: false) && workerContinuation != nil }
        XCTAssertTrue(clock.pendingDeadlines.isEmpty, "Entering .rescuing must cancel pending slow-warmup timer")
        clock.advance(to: clock.now + 5, deliveringCancelled: true)
        XCTAssertFalse(manager.isSlowWarmup, "Even a late/cancelled callback must not re-enable isSlowWarmup during .rescuing")

        workerContinuation?.resume(returning: OCRRecognitionResult(rawText: "Rescued", paragraphText: "Rescued"))
        workerContinuation = nil
        try await waitForRecognition(manager)
        XCTAssertEqual(manager.text, "Rescued")
        XCTAssertFalse(manager.isSlowWarmup)

        // Case 3: silent auto-copy mode entering .rescuing dismisses upgraded slow-warmup Toast and opens fallback panel.
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        config.ocr.language = "es-ES"
        config.ocr.autoCopy = true
        config.ocr.closeAfterCopy = true
        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)
        try await waitUntil { mainContinuation != nil }
        clock.advance(to: clock.now + 2.5)
        XCTAssertTrue(manager.isSlowWarmup)
        XCTAssertNotNil(toast(titled: "Recognizing Text"))

        mainContinuation?.resume(throwing: NSError(domain: "TextRecognition.CRImageReaderError", code: 1))
        mainContinuation = nil
        try await waitUntil { manager.recognitionPhase == .rescuing(slow: false) && workerContinuation != nil }
        XCTAssertFalse(manager.isSlowWarmup)
        XCTAssertNil(toast(titled: "Recognizing Text"))
        XCTAssertNotNil(newPanel(since: existing))

        // Case 4: replacing an active recognition with a new image resets isSlowWarmup and cancels prior timer.
        workerContinuation?.resume(throwing: CancellationError())
        workerContinuation = nil
        config.ocr.autoCopy = false
        config.ocr.language = "it-IT"
        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)
        try await waitUntil { mainContinuation != nil }
        clock.advance(to: clock.now + 2.5)
        XCTAssertTrue(manager.isSlowWarmup)

        let firstContinuation = mainContinuation
        mainContinuation = nil
        manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config)
        XCTAssertFalse(manager.isSlowWarmup, "Replacing with a new image must reset isSlowWarmup immediately")
        XCTAssertEqual(clock.pendingDeadlines.count, 1, "Only the replacement recognition timer should remain active")
        firstContinuation?.resume(throwing: CancellationError())
        try await waitUntil { mainContinuation != nil }
        mainContinuation?.resume(throwing: CancellationError())
        mainContinuation = nil
        manager.dismiss()
        XCTAssertTrue(clock.pendingDeadlines.isEmpty)
    }

    private func image(width: Int = 4, height: Int = 4) throws -> CGImage {
        try XCTUnwrap(PixelBufferRGBA(width: width, height: height, rgba: [UInt8](repeating: 255, count: width * height * 4)).makeCGImage())
    }

    @MainActor
    private func newPanel(since existing: Set<ObjectIdentifier>) -> NSWindow? {
        NSApp.windows.first {
            $0 is NSPanel && $0.isVisible && $0.identifier?.rawValue != "iSnip.toast"
                && !existing.contains(ObjectIdentifier($0))
        }
    }

    @MainActor
    private func toast(titled title: String) -> NSWindow? {
        guard let toast = visibleToastWindow,
              toastTextFields(in: toast.contentView).contains(where: { $0.stringValue == title }) else { return nil }
        return toast
    }

    @MainActor
    private func waitForRecognition(_ manager: OCRBubbleManager) async throws {
        try await waitUntil { !manager.isRecognizing }
        XCTAssertFalse(manager.isRecognizing, "OCR did not finish")
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
