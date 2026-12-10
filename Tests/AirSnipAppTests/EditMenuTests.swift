import AppKit
import Carbon
import AirSnipCore
import XCTest
@testable import AirSnipApp

final class EditMenuTests: XCTestCase {
    @MainActor
    func testStandardEditingInTheThreeResultSourcesAndSettingsSearch() async throws {
        let restoreMenu = useStandardEditMenu()
        defer { restoreMenu() }
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let original = "Hello world"
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in
            .init(rawText: original, paragraphText: original)
        }, writeText: { _ in XCTFail("An edit key must not copy the whole result"); return false })
        defer { manager.dismiss() }
        var config = fixture.config
        config.ocr.autoCopy = false
        config.translation.targetLanguage = "en"
        let image = try fixture.whiteImage(width: 16, height: 16)

        for entry in ["OCR", "Screenshot Translation", "Selection Translation", "Settings Search"] {
            let windows = Set(NSApp.windows.map(ObjectIdentifier.init))
            switch entry {
            case "OCR", "Screenshot Translation":
                manager.recognizeAndPresent(rawSelectionImage: image, anchorScreenPoint: nil, config: config,
                                            translateOnCompletion: entry == "Screenshot Translation")
            case "Selection Translation":
                manager.presentSelectedText(original, anchorScreenPoint: nil, config: config)
            default:
                fixture.app.openSettings()
            }
            let window = try XCTUnwrap(NSApp.windows.first { $0.isVisible && !windows.contains(ObjectIdentifier($0)) })
            defer { if entry == "Settings Search" { window.close() } else { manager.dismiss() } }
            try await waitForEditWindow(window)
            try await waitForEditRecognition(manager)
            window.contentView?.layoutSubtreeIfNeeded()
            if entry == "Settings Search" {
                let search = try XCTUnwrap(editMenuViews(in: window.contentView, of: NSTextField.self).first { $0.isEditable })
                XCTAssertTrue(window.makeFirstResponder(search))
            } else {
                let source = try XCTUnwrap(editMenuViews(in: window.contentView, of: NSTextView.self).first { $0.isEditable })
                XCTAssertTrue(window.makeFirstResponder(source))
            }
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            try withIsolatedTextPasteboard { board in
                if entry == "Settings Search" { editor.insertText(original, replacementRange: editor.selectedRange()) }
                editor.setSelectedRange(NSRange(location: 0, length: 0))
                try sendEditKey(kVK_ANSI_A, "a", to: window)
                XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: original.utf16.count), entry)
                try sendEditKey(kVK_ANSI_C, "c", to: window)
                XCTAssertEqual(board.string(forType: .string), original, entry)
                board.clearContents()
                XCTAssertTrue(board.setString("Paste", forType: .string))
                try sendEditKey(kVK_ANSI_V, "v", to: window)
                XCTAssertEqual(editor.string, "Paste", entry)
                try sendEditKey(kVK_ANSI_A, "a", to: window)
                try sendEditKey(kVK_ANSI_X, "x", to: window)
                XCTAssertEqual(board.string(forType: .string), "Paste", entry)
                XCTAssertEqual(editor.string, "", entry)
                try sendEditKey(kVK_ANSI_Z, "z", to: window)
                XCTAssertEqual(editor.string, "Paste", entry)
                try sendEditKey(kVK_ANSI_Z, "Z", to: window, modifiers: [.command, .shift])
                XCTAssertEqual(editor.string, "", entry)
                XCTAssertTrue(window.firstResponder === editor, entry)
            }
        }
    }

    @MainActor
    func testKeyPinDoesNotSendEditActionsToTheMainWindow() async throws {
        let restoreMenu = useStandardEditMenu()
        defer { restoreMenu() }
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let original = "  Original text 👋\n"
        let manager = fixture.app.ocrBubbleManager
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        var config = fixture.config
        config.translation.targetLanguage = "en"
        manager.presentSelectedText("Selected in background", anchorScreenPoint: nil, config: config)
        defer { manager.dismiss() }
        let result = try XCTUnwrap(NSApp.windows.first { $0.isVisible && !existing.contains(ObjectIdentifier($0)) })
        try await waitForEditWindow(result)
        result.contentView?.layoutSubtreeIfNeeded()
        let source = try XCTUnwrap(editMenuViews(in: result.contentView, of: NSTextView.self).first { $0.isEditable })
        XCTAssertTrue(result.makeFirstResponder(source))
        source.selectAll(nil)
        for originalText in [nil, original] {
            result.makeKeyAndOrderFront(nil)
            try await waitForEditWindow(result)
            let pin = try XCTUnwrap(fixture.app.pinManager.reservePin(
                cgImage: try fixture.whiteImage(width: 40, height: 30), backingScale: 1,
                preferredScreenOriginAppKit: nil, config: fixture.config, originalText: originalText
            ))
            defer { pin.closeSelf() }
            pin.show()
            fixture.board.clearContents()
            try await waitForEditWindow(pin.window)
            XCTAssertTrue(result.isMainWindow)
            XCTAssertFalse(pin.window.isMainWindow)
            try withIsolatedTextPasteboard { board in
                try sendEditKey(kVK_ANSI_C, "c", to: pin.window)
                XCTAssertNil(board.string(forType: .string), "The background selection must not be copied")
                XCTAssertNotNil(fixture.board.data(forType: .png), "The foreground pin should copy its image")
                try sendEditKey(kVK_ANSI_X, "x", to: pin.window)
                XCTAssertEqual(source.string, "Selected in background")
                if originalText != nil {
                    try sendEditKey(kVK_ANSI_C, "C", to: pin.window, modifiers: [.command, .shift])
                    XCTAssertEqual(fixture.board.string(forType: .string), original)
                }
            }
        }
    }

    @MainActor
    func testResultSelectionCopiesExactlyAndLeavesTheWindowOpen() async throws {
        let restoreMenu = useStandardEditMenu()
        defer { restoreMenu() }
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let selection = "  中文 👋\n indented  "
        let whole = "Before" + selection + "After"
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in .init(rawText: whole, paragraphText: whole) },
                                      writeText: { OutputService.copyStringToClipboard($0) })
        defer { manager.dismiss() }
        var config = fixture.config
        config.ocr.autoCopy = false
        let image = try fixture.whiteImage(width: 16, height: 16)
        let resolveDisplay = ToastHUD.resolveDisplay
        var toastDisplays: [CGDirectDisplayID] = []
        ToastHUD.resolveDisplay = { id in
            toastDisplays.append(id)
            return resolveDisplay(id)
        }
        defer { ToastHUD.resolveDisplay = resolveDisplay }

        for (show, closeAfterCopy) in [(true, true), (false, true), (true, false)] {
            config.showCompletionToast = show
            config.ocr.closeAfterCopy = closeAfterCopy
            let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
            manager.recognizeAndPresent(rawSelectionImage: image, anchorScreenPoint: nil, config: config, sourceDisplayID: .max)
            defer { manager.dismiss() }
            let result = try XCTUnwrap(NSApp.windows.first { $0.isVisible && !existing.contains(ObjectIdentifier($0)) })
            try await waitForEditWindow(result)
            try await waitForEditRecognition(manager)
            result.contentView?.layoutSubtreeIfNeeded()
            let editor = try XCTUnwrap(editMenuViews(in: result.contentView, of: NSTextView.self).first { $0.isEditable })
            XCTAssertTrue(result.makeFirstResponder(editor))
            let display = try XCTUnwrap(result.screen?.captureID)
            let range = (whole as NSString).range(of: selection)
            toastDisplays = []
            try withIsolatedTextPasteboard { board in
                editor.setSelectedRange(range)
                try sendEditKey(kVK_ANSI_C, "c", to: result)
                XCTAssertEqual(board.string(forType: .string), selection)
                XCTAssertEqual(toastDisplays, show ? [display] : [])
                XCTAssertTrue(result.firstResponder === editor)
                XCTAssertTrue(result.isVisible)
                let version = board.changeCount
                editor.setSelectedRange(NSRange(location: range.location, length: 0))
                try sendEditKey(kVK_ANSI_C, "c", to: result)
                XCTAssertEqual(board.changeCount, version)
                XCTAssertEqual(toastDisplays, show ? [display] : [])
                XCTAssertTrue(result.isVisible)
                try sendEditKey(kVK_ANSI_C, "C", to: result, modifiers: [.command, .shift])
                XCTAssertEqual(board.string(forType: .string), whole)
                XCTAssertEqual(result.isVisible, !closeAfterCopy)
            }
        }
    }

    @MainActor
    func testReadOnlyResultDoesNotUndoOrRedoSourceEdits() async throws {
        let restoreMenu = useStandardEditMenu()
        defer { restoreMenu() }
        let window = KeyableBubblePanel(contentRect: NSRect(x: 0, y: 0, width: 120, height: 80),
                                       styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let source = NSTextView(frame: NSRect(x: 0, y: 40, width: 100, height: 30))
        source.allowsUndo = true
        source.string = "Original"
        let readOnly = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        readOnly.isEditable = false
        readOnly.string = "Translation"
        window.contentView?.addSubview(source)
        window.contentView?.addSubview(readOnly)
        window.makeKeyAndOrderFront(nil)
        try await waitForEditWindow(window)

        try withIsolatedTextPasteboard { board in
            XCTAssertTrue(window.makeFirstResponder(source))
            source.selectAll(nil)
            XCTAssertTrue(board.setString("Edited", forType: .string))
            try sendEditKey(kVK_ANSI_V, "v", to: window)
            XCTAssertEqual(source.string, "Edited")
            XCTAssertTrue(window.makeFirstResponder(readOnly))
            try sendEditKey(kVK_ANSI_Z, "z", to: window)
            XCTAssertEqual(source.string, "Edited")

            XCTAssertTrue(window.makeFirstResponder(source))
            try sendEditKey(kVK_ANSI_Z, "z", to: window)
            XCTAssertEqual(source.string, "Original")
            XCTAssertTrue(window.makeFirstResponder(readOnly))
            try sendEditKey(kVK_ANSI_Z, "Z", to: window, modifiers: [.command, .shift])
            XCTAssertEqual(source.string, "Original")
            XCTAssertTrue(window.makeFirstResponder(source))
            try sendEditKey(kVK_ANSI_Z, "Z", to: window, modifiers: [.command, .shift])
            XCTAssertEqual(source.string, "Edited")
        }
    }

    @MainActor
    func testLeavingAResultRetiresItsDeferredSelectionToast() async throws {
        enum ResultChange: CaseIterable { case switchWindow, retranslate, replace }
        let restoreMenu = useStandardEditMenu()
        defer { restoreMenu() }
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        var config = fixture.config
        config.showCompletionToast = true
        config.translation.targetLanguage = "en"
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in throw CancellationError() },
                                      writeText: { _ in XCTFail("Selection copy must not republish"); return false })
        defer { manager.dismiss() }
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        manager.presentSelectedText("Hello world", anchorScreenPoint: nil, config: config)
        let window = try XCTUnwrap(NSApp.windows.first { $0.isVisible && !existing.contains(ObjectIdentifier($0)) })
        try await waitForEditWindow(window)
        window.contentView?.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(editMenuViews(in: window.contentView, of: NSTextView.self).first { $0.isEditable })
        XCTAssertTrue(window.makeFirstResponder(editor))
        for change in ResultChange.allCases {
            let confirmation = ToastHUD.show("Confirm", kind: .warning, duration: .infinity, isConfirmation: true)
            defer { ToastHUD.dismiss(confirmation) }
            try withIsolatedTextPasteboard { board in
                editor.setSelectedRange(NSRange(location: 0, length: 5))
                XCTAssertTrue(OutputService.copyStringToClipboard("Before", to: board))
                try sendEditKey(kVK_ANSI_C, "c", to: window)
                XCTAssertEqual(board.string(forType: .string), "Hello")
            }
            var settings: NSWindow?
            switch change {
            case .switchWindow:
                fixture.app.openSettings()
                let key = try XCTUnwrap(NSApp.windows.first { $0 is SettingsWindow && $0.isVisible })
                settings = key
                try await waitForEditWindow(key)
                XCTAssertTrue(window.isVisible)
            case .retranslate:
                manager.requestTranslation()
            case .replace:
                manager.presentSelectedText("Replacement", anchorScreenPoint: nil, config: config)
            }
            ToastHUD.dismiss(confirmation)
            XCTAssertFalse(ToastHUD.isShowing, "The displaced result must not show its pending success after \(change)")
            if let settings {
                settings.close()
                window.makeKeyAndOrderFront(nil)
                try await waitForEditWindow(window)
            }
        }
    }
}

@MainActor
func useStandardEditMenu() -> () -> Void {
    let app = NSApplication.shared
    let previous = app.mainMenu
    let policy = app.activationPolicy()
    app.setActivationPolicy(.accessory)
    installStandardEditMenu()
    return {
        app.mainMenu = previous
        app.setActivationPolicy(policy)
    }
}

@MainActor
func sendEditKey(_ code: Int, _ characters: String, to window: NSWindow,
                 modifiers: NSEvent.ModifierFlags = .command) throws {
    NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
        isARepeat: false, keyCode: UInt16(code)
    )))
    _ = RunLoop.current.run(mode: .default, before: .now)
}

@MainActor
func waitForEditWindow(_ window: NSWindow) async throws {
    if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while NSApp.keyWindow !== window && ContinuousClock.now < deadline {
        while let event = NSApp.nextEvent(matching: .appKitDefined, until: .distantPast,
                                          inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(15))
    }
    XCTAssertTrue(NSApp.keyWindow === window, "Expected \(type(of: window)) to receive edit keys")
}

@MainActor
func waitForEditRecognition(_ manager: OCRBubbleManager) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while manager.isRecognizing && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(15))
    }
    _ = try XCTUnwrap(manager.isRecognizing ? nil : manager.text, "OCR must complete before sending edit keys")
}

@MainActor
private func editMenuViews<T: NSView>(in view: NSView?, of type: T.Type) -> [T] {
    guard let view else { return [] }
    return (view as? T).map { [$0] } ?? view.subviews.flatMap { editMenuViews(in: $0, of: type) }
}

@MainActor
func withIsolatedTextPasteboard(_ body: (NSPasteboard) throws -> Void) throws {
    // Redirect the native NSTextView clipboard actions without changing the user's pasteboard.
    let general = try XCTUnwrap(class_getClassMethod(NSPasteboard.self, #selector(getter: NSPasteboard.general)))
    let board = NSPasteboard.withUniqueName()
    let isolatedBoard: @convention(block) (AnyObject) -> NSPasteboard = { _ in board }
    let replacement = imp_implementationWithBlock(isolatedBoard)
    let original = method_setImplementation(general, replacement)
    defer {
        method_setImplementation(general, original)
        imp_removeBlock(replacement)
        board.releaseGlobally()
    }
    try body(board)
}
