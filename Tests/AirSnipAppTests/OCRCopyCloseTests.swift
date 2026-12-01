import AppKit
import Carbon
import AirSnipCore
import XCTest
@testable import AirSnipApp

final class OCRCopyCloseTests: XCTestCase {
    @MainActor
    func testManualSelectionAndFileShareAdmissionOrderEvenWhenBothReturnLate() async throws {
        _ = NSApplication.shared
        var copies: [String] = []
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in .init(rawText: "file", paragraphText: "file") },
            writeText: { copies.append($0); return true })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let board = NSPasteboard.withUniqueName()
        let app = AirSnipAppController(configURL: root.appendingPathComponent("config.json"), pinPasteboard: board,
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
        manager.endSelectionResult()
        XCTAssertEqual(manager.text, "")
    }

    @MainActor
    func testTranslationSourceAndPairPreserveScriptAndFullText() async throws {
        guard #available(macOS 15, *) else { throw XCTSkip("Translation availability API needs macOS 15") }
        let source = "這是一段繁體中文。" + String(repeating: "繁體", count: 4000) + "END"
        let config = AirSnipConfig()
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in XCTFail(); throw CancellationError() },
                                       writeText: { _ in XCTFail(); return false })
        defer { manager.dismiss() }
        XCTAssertTrue(OCRBubbleManager.sourceLanguages.contains { $0.tag == "zh-Hant" })
        XCTAssertFalse(TranslationConfig.languageOptions.contains { $0.tag == "zh-Hant" })
        manager.presentSelectedText(source, anchorScreenPoint: nil, config: config)
        for language in ["auto", "zh", "zh-Hant", "zh-Hans"] {
            manager.translationSourceLanguage = language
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
