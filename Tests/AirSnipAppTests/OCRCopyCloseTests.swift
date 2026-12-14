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
    func testManualSelectionAndFileShareAdmissionOrderEvenWhenBothReturnLate() async throws {
        _ = NSApplication.shared
        var copies: [String] = []
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in .init(rawText: "file", paragraphText: "file") },
            writeText: { copies.append($0); return true })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let board = NSPasteboard.withUniqueName()
        let configURL = root.appendingPathComponent("config.json")
        var initial = AirSnipConfig()
        initial.translation.showSelectionButton = true
        try initial.save(to: configURL) // Start enabled without touching the native monitor or TCC.
        let app = AirSnipAppController(configURL: configURL, pinPasteboard: board,
                                       pinHistoryCloseTime: Date.init, ocrManager: manager)
        defer { manager.dismiss(); board.releaseGlobally(); try? FileManager.default.removeItem(at: root) }
        let clock = FeedbackTestClock()
        let lane = app.selectionTranslation.reads
        lane.schedule = clock.schedule
        lane.now = { clock.now }
        app.selectionTranslation.frontPID = { 71 }
        var ax: CheckedContinuation<String, Error>?
        lane.read = { _, _ in try await withCheckedThrowingContinuation { ax = $0 } }
        var file: CheckedContinuation<CGImage, Error>?
        var config = AirSnipConfig()
        config.ocr.autoCopy = true
        config.showCompletionToast = false
        let url = root.appendingPathComponent("fixture")
        func choose() {
            manager.recognizeFile(url, config: config) { _ in try await withCheckedThrowingContinuation { file = $0 } }
        }
        app.translateSelection(pid: 71)
        try await waitUntil { ax != nil }
        choose()
        try await waitUntil { file != nil }
        ax?.resume(returning: "old"); ax = nil
        let pixels = try image()
        file?.resume(returning: pixels); file = nil
        try await waitUntil { copies == ["file"] }
        choose()
        try await waitUntil { file != nil }
        app.translateSelection(pid: 71)
        try await waitUntil { ax != nil }
        file?.resume(returning: pixels); file = nil
        ax?.resume(returning: "manual"); ax = nil
        try await waitUntil { manager.text == "manual" }
        manager.recognizeFile(nil, config: config)
        XCTAssertEqual(manager.text, "manual", "Cancelling the chooser is not a replacement")
        XCTAssertEqual(copies, ["file"])
        if #available(macOS 15, *) {
            app.updateConfig { $0.translation.showSelectionButton = false }
            XCTAssertEqual(manager.text, "")
            await withCheckedContinuation { done in app.flushPreferences { done.resume() } }
        }
    }

    @MainActor
    func testPassiveButtonNeverClaimsIndependentOCRAndHandsOffBeforeClearing() async throws {
        guard #available(macOS 15, *) else { throw XCTSkip("Selection translation requires macOS 15") }
        let image = try image()
        for click in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let url = root.appendingPathComponent("config.json")
            var config = AirSnipConfig()
            config.translation.showSelectionButton = true
            config.ocr.autoCopy = false
            try config.save(to: url)
            let manager = OCRBubbleManager(recognizeImage: { _, _, _ in .init(rawText: "OCR", paragraphText: "OCR") },
                                           writeText: { _ in XCTFail(); return false })
            let board = NSPasteboard.withUniqueName()
            let app = AirSnipAppController(configURL: url, pinPasteboard: board, pinHistoryCloseTime: Date.init, ocrManager: manager)
            defer { manager.dismiss(); board.releaseGlobally(); try? FileManager.default.removeItem(at: root) }
            let button = app.selectionTranslation
            button.frontPID = { 17 }
            button.reads.read = { _, _ in "Selected" }
            manager.recognizeAndPresent(rawSelectionImage: image, anchorScreenPoint: nil, config: config)
            try await waitForRecognition(manager)
            let id = manager.resultID
            button.offerSelection(pid: 17, near: .zero)
            try await waitUntil { button.selectedProcessID != nil }
            XCTAssertEqual(button.selectedText, "Selected")
            XCTAssertEqual(manager.resultID, id)
            if click {
                button.translateSelection()
                XCTAssertEqual(manager.text, "Selected")
                XCTAssertNotEqual(manager.resultID, id)
            }
            app.updateConfig { $0.translation.showSelectionButton = false }
            XCTAssertEqual(manager.text, click ? "" : "OCR")
            XCTAssertNil(button.selectedProcessID)
            XCTAssertEqual(button.selectedText, "")
            await withCheckedContinuation { done in app.flushPreferences { done.resume() } }
        }
    }

    @MainActor
    func testClosingResultOrEscClearsAllCopiesBeforeLateTranslationReturns() async throws {
        guard #available(macOS 15, *) else { throw XCTSkip("Translation requires macOS 15") }
        _ = NSApplication.shared
        for escape in [false, true] {
            let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
            var writes: [String] = []
            let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
                .init(rawText: "original text", paragraphText: "merged text", barcodes: ["fixture barcode"])
            }, writeText: { writes.append($0); return true })
            var config = AirSnipConfig()
            config.ocr.autoCopy = false
            config.showCompletionToast = false
            manager.recognizeAndPresent(rawSelectionImage: try image(), anchorScreenPoint: nil, config: config,
                                        translateOnCompletion: true)
            try await waitForRecognition(manager)
            let panel = try XCTUnwrap(newPanel(since: existing))
            let request = try XCTUnwrap(manager.translationRequest)
            let pending = expectation(description: "local translator received text")
            var reply: CheckedContinuation<String, Never>?
            let translation = Task {
                await manager.translate(request, available: { _, _ in true }, perform: { _ in
                    await withCheckedContinuation { reply = $0; pending.fulfill() }
                })
            }
            await fulfillment(of: [pending], timeout: 3)
            manager.copyCurrentText()
            XCTAssertTrue(manager.copiedFeedback)
            XCTAssertEqual(manager.barcodes, ["fixture barcode"])
            if escape { panel.cancelOperation(nil) } else { panel.close() }
            reply?.resume(returning: "retired translation")
            await translation.value
            XCTAssertFalse(panel.isVisible)
            XCTAssertNil(manager.sourceImage)
            XCTAssertNil(manager.translationRequest)
            XCTAssertFalse(manager.copiedFeedback)
            XCTAssertTrue(manager.barcodes.isEmpty)
            XCTAssertTrue(manager.translatedText.isEmpty)
            manager.mergeLineBreaks.toggle()
            XCTAssertTrue(manager.text.isEmpty)
            XCTAssertEqual(writes.count, 1)
            // Even if AppKit still holds the retired panel, its editor and actions must not
            // retain the old document or dismiss the next user's result.
            XCTAssertNil(panel.contentView)
            manager.presentSelectedText("next result", anchorScreenPoint: nil, config: config)
            panel.cancelOperation(nil)
            XCTAssertEqual(manager.text, "next result")
            manager.dismiss()
        }
    }

    @MainActor
    func testTranslationSourceAndPairPreserveScriptAndFullText() async throws {
        guard #available(macOS 15, *) else { throw XCTSkip("Translation availability API needs macOS 15") }
        let source = "這是一段繁體中文。" + String(repeating: "繁體", count: 4000) + "END"
        let config = AirSnipConfig()
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in XCTFail(); throw CancellationError() },
                                       writeText: { _ in XCTFail(); return false })
        defer { manager.dismiss() }
        _ = NSApplication.shared
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        manager.presentSelectedText(source, anchorScreenPoint: nil, config: config)
        let panel = try XCTUnwrap(newPanel(since: existing))
        func menus(in view: NSView) -> [NSPopUpButton] {
            if let menu = view as? NSPopUpButton { return [menu] }
            return view.subviews.flatMap(menus)
        }
        let content = try XCTUnwrap(panel.contentView)
        try await waitUntil { menus(in: content).count >= 2 }
        let options = menus(in: content)
        let from = try XCTUnwrap(options.first { $0.itemTitles.contains("繁體中文") })
        let to = try XCTUnwrap(options.first { $0 !== from && $0.itemTitles.contains("简体中文") })
        XCTAssertFalse(to.itemTitles.contains("繁體中文"))
        func choose(_ title: String, on menu: NSPopUpButton) throws {
            XCTAssertNotNil(menu.item(withTitle: title))
            menu.selectItem(withTitle: title)
            XCTAssertTrue(menu.sendAction(try XCTUnwrap(menu.action), to: menu.target))
        }
        try choose("简体中文", on: to)
        for language in ["auto", "zh", "zh-Hant", "zh-Hans"] {
            switch language {
            case "zh-Hant": try choose("繁體中文", on: from)
            case "zh-Hans": try choose("简体中文", on: from)
            case "zh": manager.translationSourceLanguage = language // Detector can return an unspecified script.
            default: break
            }
            XCTAssertEqual(manager.translationSourceLanguage, language)
            let request = try XCTUnwrap(manager.translationRequest)
            XCTAssertEqual(request.sourceLanguage, language == "auto" ? "zh-Hant" : language)
            var queried = false
            await manager.translate(request, available: { from, to in
                queried = true
                XCTAssertEqual(from, request.sourceLanguage)
                XCTAssertEqual(to, "zh-Hans")
                return true
            }, perform: { input in XCTAssertEqual(input, source); return "converted" })
            XCTAssertEqual(queried, language != "zh-Hans")
            XCTAssertEqual(manager.translatedText, queried ? "converted" : source)
        }
        manager.translationSourceLanguage = "zh-Hant"
        let request = try XCTUnwrap(manager.translationRequest)
        await manager.translate(request, available: { _, _ in false }, perform: { _ in XCTFail(); return "" })
        XCTAssertNotNil(manager.translationError)
        XCTAssertEqual(manager.text, source)
        manager.requestTranslation()
        let failed = try XCTUnwrap(manager.translationRequest)
        await manager.translate(failed, available: { _, _ in true }, perform: { _ in throw CocoaError(.userCancelled) })
        XCTAssertNotNil(manager.translationError)
        XCTAssertTrue(manager.translatedText.isEmpty)
        XCTAssertEqual(manager.text, source)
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
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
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
            if advice == .low { manager.presentSelectedText("new", anchorScreenPoint: nil, config: config) }
        }
        manager.recognizeAndPresent(rawSelectionImage: raster, anchorScreenPoint: nil, config: config)
        try await waitForRecognition(manager)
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
        var manager: OCRBubbleManager!
        manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            .init(rawText: "old", paragraphText: "old")
        }, writeText: {
            writes.append($0)
            manager.presentSelectedText("new", anchorScreenPoint: nil, config: config)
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
        try await waitForRecognition(manager)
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
    func testScreenshotTranslationStaysOpenWhenBothSettingsAreOn() async throws {
        _ = NSApplication.shared
        var copies: [String] = []
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            OCRRecognitionResult(rawText: "Hello world", paragraphText: "Hello world")
        }, writeText: {
            copies.append($0)
            return true
        })
        defer { manager.dismiss() }
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        var config = AirSnipConfig()
        config.ocr.autoCopy = true
        config.translation.targetLanguage = "en"
        manager.recognizeAndPresent(
            rawSelectionImage: try image(), anchorScreenPoint: nil, config: config, translateOnCompletion: true
        )

        let panel = try XCTUnwrap(newPanel(since: existing))
        try await waitForRecognition(manager)
        XCTAssertEqual(copies, ["Hello world"])
        XCTAssertTrue(panel.isVisible)
        manager.copyCurrentText()
        XCTAssertEqual(copies, ["Hello world", "Hello world"])
        XCTAssertTrue(panel.isVisible)
    }

    @available(macOS 15, *)
    @MainActor
    func testTranslationCopyFailurePreservesResultForASecondAttempt() async throws {
        _ = NSApplication.shared
        var attempts: [String] = []
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in XCTFail(); throw CancellationError() },
                                      writeText: { attempts.append($0); return attempts.count == 2 })
        var config = AirSnipConfig()
        config.language = .en
        config.translation.targetLanguage = "en"
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        manager.presentSelectedText("Hello world", anchorScreenPoint: nil, config: config)
        defer { manager.dismiss() }
        try await waitUntil { manager.translatedText == "Hello world" }
        let panel = try XCTUnwrap(newPanel(since: existing))
        for success in [false, true] {
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [.command, .shift], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, characters: "C", charactersIgnoringModifiers: "C",
                isARepeat: false, keyCode: UInt16(kVK_ANSI_C)))
            XCTAssertTrue(panel.performKeyEquivalent(with: key))
            XCTAssertEqual(manager.copiedTranslationFeedback, success)
            XCTAssertEqual(manager.translatedText, "Hello world")
            XCTAssertTrue(panel.isVisible)
        }
        XCTAssertEqual(attempts, ["Hello world", "Hello world"])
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

    private func image() throws -> CGImage {
        try XCTUnwrap(PixelBufferRGBA(width: 4, height: 4, rgba: [UInt8](repeating: 255, count: 64)).makeCGImage())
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
