import AppKit
import Carbon
import XCTest
import AirSnipCore
@testable import AirSnipApp

final class TextAnnotationTests: XCTestCase {
    @MainActor
    func testTextEditingShortcutsInScreenshotAndPinAnnotations() async throws {
        let restoreMenu = useStandardEditMenu()
        defer { restoreMenu() }
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let screenshot = try fixture.capture()
        defer { screenshot.session.cancelSession() }
        try await waitForEditWindow(screenshot.window)
        try withIsolatedTextPasteboard { board in
            try assertTextEditingShortcuts(in: screenshot, at: NSPoint(x: 105, y: 140), board: board)
            let draft = try XCTUnwrap(screenshot.window.firstResponder as? NSTextView)
            draft.insertText("Copy this mark", replacementRange: draft.selectedRange())
            try screenshot.button(.tool(.text)) // Commit the draft and return focus to the canvas.
            XCTAssertTrue(screenshot.window.firstResponder === screenshot.canvas)
            try sendEditKey(kVK_ANSI_C, "c", to: screenshot.window)
            waitForClipboard(fixture.app)
            XCTAssertNotNil(fixture.board.data(forType: .png))
        }

        let pin = try fixture.makeMarkedPin()
        for coversDesktop in [false, true] {
            fixture.app.updateConfig { $0.pinAnnotationCoversDesktop = coversDesktop }
            let annotation = try fixture.reopen(pin)
            defer { annotation.session.cancelSession() }
            try await waitForEditWindow(annotation.window)
            try withIsolatedTextPasteboard { board in
                try assertTextEditingShortcuts(in: annotation, at: annotation.location(on: pin, x: 60, y: 65), board: board)
            }
        }
    }

    @MainActor
    func testTextEditingShortcutsInLongshotAnnotation() async throws {
        let restoreMenu = useStandardEditMenu()
        defer { restoreMenu() }
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let image = try fixture.whiteImage(width: 300, height: 450)
        fixture.app.startStandaloneAnnotateSession(image: image, scale: 1, screen: fixture.screen)
        let annotation = try PinAnnotationEditor(XCTUnwrap(fixture.app.activeCaptureSession))
        try await waitForEditWindow(annotation.window)
        let selection = try XCTUnwrap(annotation.canvas.selection)
        try withIsolatedTextPasteboard { board in
            try assertTextEditingShortcuts(in: annotation, at: NSPoint(x: selection.midX, y: selection.midY), board: board)
        }
    }

    @MainActor
    func testNumberFieldCanPasteClipboardText() async throws {
        let restoreMenu = useStandardEditMenu()
        defer { restoreMenu() }
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let screenshot = try fixture.capture()
        defer { screenshot.session.cancelSession() }
        try await waitForEditWindow(screenshot.window)
        try screenshot.button(.tool(.number))
        let point = NSPoint(x: 155, y: 165)
        try screenshot.click(at: point)
        try screenshot.click(at: point, count: 2)
        let editor = try XCTUnwrap(screenshot.window.firstResponder as? NSTextView)
        XCTAssertTrue(editor.isFieldEditor)
        try withIsolatedTextPasteboard { board in
            XCTAssertTrue(board.setString("42", forType: .string))
            NSApp.sendEvent(try screenshot.keyEvent(kVK_ANSI_A, "a", modifiers: .command))
            NSApp.sendEvent(try screenshot.keyEvent(kVK_ANSI_V, "v", modifiers: .command))
            XCTAssertEqual(editor.string, "42")
        }
    }

    @MainActor
    private func assertTextEditingShortcuts(in annotation: PinAnnotationEditor, at point: NSPoint, board: NSPasteboard) throws {
        try annotation.button(.tool(.text))
        try annotation.click(at: point)
        let editor = try XCTUnwrap(annotation.window.firstResponder as? NSTextView)

        func shortcut(_ keyCode: Int, _ characters: String, modifiers: NSEvent.ModifierFlags = .command) throws {
            NSApp.sendEvent(try annotation.keyEvent(keyCode, characters, modifiers: modifiers))
            // Close the event's native undo group before sending another synthetic key.
            _ = RunLoop.current.run(mode: .default, before: .now)
        }

        let original = "Replace me"
        let external = "外部文本 👋\nSecond line"
        try shortcut(kVK_ANSI_Z, "z")
        XCTAssertTrue(annotation.window.firstResponder === editor)
        XCTAssertEqual(editor.string, "", "An empty draft must not fall back to the canvas history")
        editor.insertText(original, replacementRange: editor.selectedRange())
        try shortcut(kVK_ANSI_A, "a")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: original.utf16.count), "Select All")
        try shortcut(kVK_ANSI_C, "c")
        XCTAssertEqual(board.string(forType: .string), original, "Copy")
        XCTAssertEqual(editor.string, original, "Copy should not change the draft")

        board.clearContents()
        XCTAssertTrue(board.setString(external, forType: .string))
        try shortcut(kVK_ANSI_V, "v")
        XCTAssertEqual(editor.string, external, "Paste should replace the selection")
        try shortcut(kVK_ANSI_A, "a")
        board.clearContents()
        try shortcut(kVK_ANSI_X, "x")
        XCTAssertEqual(board.string(forType: .string), external, "Cut should publish the selection")
        XCTAssertEqual(editor.string, "", "Cut should remove the selection")
        try shortcut(kVK_ANSI_Z, "z")
        XCTAssertEqual(editor.string, external, "Undo should restore the text")
        try shortcut(kVK_ANSI_Z, "Z", modifiers: [.command, .shift])
        XCTAssertEqual(editor.string, "", "Redo should remove the selection again")
        XCTAssertTrue(annotation.window.firstResponder === editor)
    }

    @MainActor
    func testNumberEditorPreservesLargeInputsAndExhaustionDoesNotRecordAnEdit() throws {
        let shot = try AnnotationWindow()
        defer { shot.session.cancelSession() }
        try shot.clickToolbar(.tool(.number))
        let first = NSPoint(x: 155, y: 165)
        try shot.click(at: first)
        var current = "1"
        for (input, expected) in [("0", "0"), ("10000", "10000"), ("-1", "10000"), ("-0", "10000"),
                                  (String(Int.max) + "0", "10000"), (String(Int.max - 1), String(Int.max - 1))] {
            try shot.click(at: first, count: 2)
            let field = try XCTUnwrap(shot.canvas.subviews.compactMap { $0 as? NSTextField }.first)
            XCTAssertEqual(field.stringValue, current)
            field.stringValue = input
            XCTAssertTrue(field.sendAction(field.action, to: field.target))
            current = expected
        }
        let before = try XCTUnwrap(PixelBufferRGBA(cgImage: shot.preview()))
        let last = NSPoint(x: 307, y: 253)
        try shot.click(at: last)
        try shot.click(at: NSPoint(x: 115, y: 327))
        let warning = toastTextFields(in: visibleToastWindow?.contentView).map(\.stringValue)
        XCTAssertTrue(warning.contains(L10n.tr("没有可用的下一号", "No next marker number available")), "Visible feedback: \(warning)")
        try shot.clickToolbar(.undo)
        // The successful insertion, not the rejected one, was the last undo step.
        try shot.click(at: first, count: 2)
        let field = try XCTUnwrap(shot.canvas.subviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertEqual(field.stringValue, String(Int.max - 1))
        XCTAssertTrue(field.sendAction(field.action, to: field.target))
        XCTAssertEqual(try XCTUnwrap(PixelBufferRGBA(cgImage: shot.preview())), before)
    }

    @MainActor
    func testClickCentersTheFirstCaretAtBothFontSizes() throws {
        for size in [16.0, 32.0] {
            var config = AirSnipConfig()
            config.defaultFontFamily = "PingFang SC"
            config.defaultFontSize = size
            let screenshot = try AnnotationWindow(config: config)
            defer { screenshot.session.cancelSession() }
            try screenshot.clickToolbar(.tool(.text))

            let point = NSPoint(x: 180, y: 220)
            try screenshot.click(at: point)
            let editor = try screenshot.textView()
            let caret = screenshot.caretRect(in: editor)
            XCTAssertEqual(caret.minX, point.x, accuracy: 1 / screenshot.scale)
            XCTAssertEqual(caret.midY, point.y, accuracy: 1 / screenshot.scale, "\(size) pt")

            editor.insertText("中 H", replacementRange: editor.selectedRange())
            XCTAssertEqual(screenshot.caretRect(in: editor).midY, point.y, accuracy: 1 / screenshot.scale)
        }
    }

    @MainActor
    func testClickToTypeWrapsAtTheSelectionEdgeAndCopiesTheSameLayout() throws {
        let screenshot = try AnnotationWindow()
        defer { screenshot.session.cancelSession() }
        try screenshot.clickToolbar(.tool(.text))

        let start = NSPoint(x: 280, y: 163)
        do {
            // A synthetic event does not move WindowServer's pointer. Match
            // its reported location while checking the real canvas callback.
            let previous = NSCursor.current
            let location = screenshot.window.convertPoint(toScreen: screenshot.canvas.convert(start, to: nil))
            let probe = CursorSystemProbe(location: location)
            defer {
                probe.restore()
                previous.set()
            }
            try probe.installPointerLocation()
            try screenshot.hover(at: start)
            XCTAssertEqual(NSCursor.current, .iBeam)
        }
        try screenshot.click(at: start)
        let text = try screenshot.textView()
        XCTAssertEqual(screenshot.caretRect(in: text).midY, start.y, accuracy: 1 / screenshot.scale)
        XCTAssertFalse(text.drawsBackground)
        text.insertText("测试文字测试文字", replacementRange: text.selectedRange())
        try screenshot.pressKey(kVK_Return, characters: "\r")
        text.insertText("iSnip", replacementRange: text.selectedRange())
        XCTAssertEqual(text.string, "测试文字测试文字\niSnip")

        let live = try screenshot.textRows(in: screenshot.preview())
        XCTAssertEqual(live.count, 3)
        let x = Double(start.x - screenshot.selection.minX) * screenshot.scale
        XCTAssertEqual(Double(try XCTUnwrap(live.first).minX), x, accuracy: 4 * screenshot.scale)

        var copied: CGImage?
        screenshot.session.onCompleteCopy = { image, _ in copied = image }
        try screenshot.clickToolbar(.copy)
        let exported = try screenshot.textRows(in: XCTUnwrap(copied))
        assertSameTextRows(live, exported)
    }

    @MainActor
    func testEscapeWhileComposingKeepsTheDraftOpen() throws {
        let screenshot = try AnnotationWindow()
        defer { screenshot.session.cancelSession() }
        try screenshot.clickToolbar(.tool(.text))
        try screenshot.click(at: NSPoint(x: 150, y: 170))
        let text = try screenshot.textView()
        text.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: text.selectedRange())
        XCTAssertTrue(text.hasMarkedText())

        try screenshot.pressKey(kVK_Escape, characters: "\u{1b}")
        XCTAssertTrue(screenshot.window.firstResponder === text)

        text.unmarkText()
        try screenshot.pressKey(kVK_Escape, characters: "\u{1b}")
        XCTAssertFalse(screenshot.window.firstResponder is NSTextView)
        XCTAssertTrue(screenshot.session.hasVisibleWindows)
    }

    @MainActor
    func testChangingFontSizeKeepsTheTextOriginWhenReopened() throws {
        var config = AirSnipConfig()
        config.defaultFontSize = 16
        let screenshot = try AnnotationWindow(config: config)
        defer { screenshot.session.cancelSession() }
        try screenshot.clickToolbar(.tool(.text))

        let start = NSPoint(x: 180, y: 220)
        try screenshot.click(at: start)
        let text = try screenshot.textView()
        let originalTop = screenshot.caretRect(in: text).minY
        text.insertText("H", replacementRange: text.selectedRange())
        try screenshot.click(at: NSPoint(x: 260, y: 270))
        try screenshot.pressKey(kVK_Escape, characters: "\u{1b}")

        let hit = NSPoint(x: start.x + 4, y: start.y)
        try screenshot.click(at: hit)
        for _ in 0..<8 { try screenshot.clickToolbar(id: "text.size.up") }
        try screenshot.click(at: hit, count: 2)
        let resized = try screenshot.textView()
        XCTAssertEqual(resized.font?.pointSize, 32)
        XCTAssertEqual(screenshot.caretRect(in: resized).minY, originalTop, accuracy: 1 / screenshot.scale)
    }

    @MainActor
    func testTwoClicksPlaceTwoDraftsAndDoubleClickEditsTheMovedTextInPlace() throws {
        let screenshot = try AnnotationWindow()
        defer { screenshot.session.cancelSession() }
        try screenshot.clickToolbar(.tool(.text))

        let start = NSPoint(x: 280, y: 163)
        let content = "测试文字测试文字"
        try screenshot.click(at: start)
        let first = try screenshot.textView()
        let firstLineTop = screenshot.caretRect(in: first).minY
        first.insertText(content, replacementRange: first.selectedRange())
        let nextStart = NSPoint(x: start.x - 2, y: start.y + 5)
        try screenshot.click(at: nextStart)
        let next = try screenshot.textView()
        XCTAssertFalse(first === next)
        XCTAssertEqual(screenshot.caretRect(in: next).midY, nextStart.y, accuracy: 1 / screenshot.scale)
        XCTAssertTrue(next.string.isEmpty)
        next.insertText("取消", replacementRange: next.selectedRange())
        try screenshot.pressKey(kVK_Escape, characters: "\u{1b}")
        XCTAssertTrue(screenshot.session.hasVisibleWindows)
        XCTAssertFalse(screenshot.window.firstResponder is NSTextView)
        let initial = try screenshot.textRows(in: screenshot.preview())
        XCTAssertEqual(initial.count, 2)

        try screenshot.click(at: NSPoint(x: start.x + 10, y: firstLineTop + 20))
        XCTAssertFalse(screenshot.window.firstResponder is NSTextView)
        // Move toward the left edge (clamped at selection.minX = 96), then move back (+80 -> x = 176, net dx = -104).
        // The two wrapped lines keep their spacing.
        let movedLineTop = firstLineTop + 8
        try screenshot.drag(from: NSPoint(x: start.x + 10, y: firstLineTop), to: NSPoint(x: 100, y: movedLineTop))
        try screenshot.drag(from: NSPoint(x: 110, y: movedLineTop), to: NSPoint(x: 190, y: movedLineTop))
        let moved = try screenshot.textRows(in: screenshot.preview())
        XCTAssertEqual(moved, initial.map { $0.offsetBy(dx: -104 * screenshot.scale, dy: 8 * screenshot.scale) })

        let hit = NSPoint(x: 177, y: movedLineTop + 1)
        try screenshot.click(at: hit, count: 2)
        let editing = try screenshot.textView()
        XCTAssertEqual(editing.string, content)
        XCTAssertEqual(screenshot.caretRect(in: editing).minY, movedLineTop, accuracy: 1 / screenshot.scale)
        editing.string = "改"
        XCTAssertEqual(try screenshot.textRows(in: screenshot.preview()).count, 1)
        try screenshot.pressKey(kVK_Escape, characters: "\u{1b}")
        XCTAssertEqual(try screenshot.textRows(in: screenshot.preview()), moved)

        try screenshot.click(at: hit, count: 2)
        try screenshot.textView().string = ""
        try screenshot.click(at: NSPoint(x: 135, y: 290))
        try screenshot.pressKey(kVK_Escape, characters: "\u{1b}")
        XCTAssertTrue(try screenshot.textRows(in: screenshot.preview()).isEmpty)
        try screenshot.clickToolbar(.undo)
        XCTAssertEqual(try screenshot.textRows(in: screenshot.preview()), moved)

        try screenshot.click(at: NSPoint(x: 182, y: movedLineTop + 19))
        let corner = NSPoint(x: 176 + first.bounds.width, y: movedLineTop + first.bounds.height)
        try screenshot.drag(from: corner, to: NSPoint(x: corner.x + 30, y: corner.y + 22))
        let resized = try screenshot.textRows(in: screenshot.preview())
        XCTAssertGreaterThan(try XCTUnwrap(resized.first).height, try XCTUnwrap(moved.first).height)
    }

    @MainActor
    func testTypingAtTheTopKeepsTheClickHeightAndClipsTheOutput() throws {
        let screenshot = try AnnotationWindow()
        defer { screenshot.session.cancelSession() }
        try screenshot.clickToolbar(.tool(.text))
        let halfHeight = try screenshot.unclippedCaretHeight() / 2

        let edge = NSPoint(x: 180, y: screenshot.selection.minY + 2)
        try screenshot.click(at: edge)
        let editor = try screenshot.textView()
        let caret = screenshot.caretRect(in: editor)
        XCTAssertEqual(caret.minY, screenshot.selection.minY, accuracy: 1 / screenshot.scale)
        XCTAssertEqual(caret.maxY, edge.y + halfHeight, accuracy: 1 / screenshot.scale)

        editor.insertText("H", replacementRange: editor.selectedRange())
        let visible = try screenshot.textRows(in: screenshot.preview())
        XCTAssertEqual(try XCTUnwrap(visible.first).minY, 0)
        var copied: CGImage?
        screenshot.session.onCompleteCopy = { image, _ in copied = image }
        try screenshot.clickToolbar(.copy)
        assertSameTextRows(visible, try screenshot.textRows(in: XCTUnwrap(copied)))
    }

    @MainActor
    func testTypingAtTheBottomRightKeepsTheClickHeightEvenWhenAMarkIsClipped() throws {
        let screenshot = try AnnotationWindow()
        defer { screenshot.session.cancelSession() }
        try screenshot.clickToolbar(.tool(.text))
        let halfHeight = try screenshot.unclippedCaretHeight() / 2

        let edge = NSPoint(x: screenshot.selection.maxX - 2, y: screenshot.selection.maxY - 12)
        try screenshot.click(at: edge)
        let editor = try screenshot.textView()
        let caret = screenshot.caretRect(in: editor)
        XCTAssertEqual(caret.minX, edge.x, accuracy: 1 / screenshot.scale)
        XCTAssertEqual(caret.minY, edge.y - halfHeight, accuracy: 1 / screenshot.scale)
        XCTAssertEqual(caret.maxY, screenshot.selection.maxY, accuracy: 1 / screenshot.scale)
        editor.insertText("T", replacementRange: editor.selectedRange())
        let visible = try screenshot.textRows(in: screenshot.preview())
        let first = try XCTUnwrap(visible.first)
        XCTAssertLessThanOrEqual(first.width, 2 * screenshot.scale)

        var copied: CGImage?
        screenshot.session.onCompleteCopy = { image, _ in copied = image }
        try screenshot.clickToolbar(.copy)
        assertSameTextRows(visible, try screenshot.textRows(in: XCTUnwrap(copied)))
    }

    @MainActor
    func testSubpointFixedImageFitsAndExportsEverySourcePixel() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        var source = PixelBufferRGBA(width: 48, height: 30000, rgba: .init(repeating: 255, count: 48 * 30000 * 4))
        for row in 0..<700 {
            for column in 0..<48 {
                let first = (row * 48 + column) * 4
                source.rgba[first] = 0; source.rgba[first + 1] = 0
                let last = ((29999 - row) * 48 + column) * 4
                source.rgba[last] = 0; source.rgba[last + 2] = 0
            }
        }
        let image = try XCTUnwrap(source.makeCGImage())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (scale, save) in [(1.0, false), (1, true), (2, false), (2, true)] {
            let session = CaptureSessionCoordinator(config: AirSnipConfig(), mode: .standaloneImageEdit(image, scale, screen))
            defer { session.cancelSession() }
            session.startStandaloneImageEdit(cgImage: image, backingScale: scale, screen: screen,
                frame: CGRect(x: 80, y: 80, width: 801, height: 600 / 0.82))
            let window = try AnnotationWindow(session: session)
            let rect = try XCTUnwrap(window.canvas.selection)
            XCTAssertEqual(rect.width, 0.96, accuracy: 1e-8)
            XCTAssertEqual(rect.height, 600, accuracy: 1e-8)
            let preview = try XCTUnwrap(PixelBufferRGBA(cgImage: window.preview(in: window.canvas.bounds)))
            let displayScale = Double(preview.width) / window.canvas.bounds.width
            for (y, blue) in [(rect.minY + 7, true), (rect.maxY - 7, false)] {
                let x = Int(rect.midX * displayScale)
                let sample = preview.pixel(x: x, y: Int(y * displayScale))
                XCTAssertGreaterThan(Int(blue ? sample.b : sample.g) - Int(sample.r), 45, "Chrome must not hide the source")
            }
            try window.clickToolbar(.tool(.freehand))
            try window.drag(from: CGPoint(x: rect.minX - 8, y: rect.midY - 6),
                            to: CGPoint(x: rect.minX - 8, y: rect.midY + 6))
            for y in [rect.minY + 18, rect.maxY - 32] {
                try window.drag(from: CGPoint(x: floor(rect.midX), y: y), to: CGPoint(x: floor(rect.midX), y: y + 12))
            }
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let url = directory.appendingPathComponent("thin.png")
            let output: CGImage
            if save {
                let operations = SaveOperations()
                let saved = expectation(description: "Original delivered")
                session.saveImage = { image, dpiScale, _, config, permit, complete in
                    XCTAssertEqual(dpiScale, scale)
                    operations.save(image: image, scale: dpiScale, config: config, forceDialog: true, permit: permit,
                        choose: { _ in .init(url: url, format: .png, smartPngCompression: false, quality: .balanced) },
                        write: isolatedPNGWriter(registry: directory.appendingPathComponent("registry")),
                        report: { _, error in XCTFail(String(describing: error)) }) { result in complete(result); saved.fulfill() }
                }
                try window.clickToolbar(.save)
                wait(for: [saved], timeout: 5)
                output = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url))?.cgImage)
            } else {
                session.onCompleteCopy = { output, dpiScale in
                    XCTAssertEqual(dpiScale, scale)
                    var config = AirSnipConfig()
                    config.compressClipboardPng = false
                    OutputService.copyImageToClipboard(output, backingScale: dpiScale, config: config, to: board)
                }
                try window.pressKey(kVK_Return, characters: "\r")
                output = try XCTUnwrap(OutputService.readImageFromClipboard(from: board)).cgImage
            }
            let pixels = try XCTUnwrap(PixelBufferRGBA(cgImage: output))
            XCTAssertEqual(pixels.width, 48); XCTAssertEqual(pixels.height, 30000)
            for (x, y) in [(0, 0), (47, 29999), (23, 15000)] {
                XCTAssertEqual(pixels.pixel(x: x, y: y), source.pixel(x: x, y: y))
            }
            for y in [1200, 28700] {
                XCTAssertNotEqual(pixels.pixel(x: 24, y: y), source.pixel(x: 24, y: y), "Missing stroke at \(y)")
            }
        }
    }

    @MainActor
    func testAnnotatingAFittedLongScreenshotSavesTheFullSizeImage() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let image = try Self.whiteImage(width: 500, height: Int(screen.frame.height) * 3)
        let mode = CaptureSessionCoordinator.SessionMode.standaloneImageEdit(image, 1, screen)
        let session = CaptureSessionCoordinator(config: AirSnipConfig(), mode: mode)
        defer { session.cancelSession() }
        session.startStandaloneImageEdit(cgImage: image, backingScale: 1, screen: screen)
        let window = try AnnotationWindow(session: session)
        _ = try XCTUnwrap(session.renderToolbarVerificationSample())
        try window.clickToolbar(.tool(.text))
        let center = NSPoint(x: window.canvas.bounds.midX, y: window.canvas.bounds.midY)
        try window.click(at: center)
        let text = try window.textView()
        XCTAssertEqual(window.caretRect(in: text).midY, center.y, accuracy: 1 / window.window.backingScaleFactor)
        text.insertText("长图", replacementRange: text.selectedRange())
        var saved: CGImage?
        session.onSaveImage = { image, _, _, _ in saved = image; return .saved(.init(url: URL(fileURLWithPath: "/unused"), updatePreferences: nil)) }
        try window.clickToolbar(.save)

        let output = try XCTUnwrap(saved)
        XCTAssertEqual(output.width, image.width)
        XCTAssertEqual(output.height, image.height)
        let line = try XCTUnwrap(window.textRows(in: output).first)
        XCTAssertEqual(line.minX, CGFloat(image.width) / 2, accuracy: 10)
        XCTAssertEqual(line.midY, CGFloat(image.height) / 2, accuracy: 15)
    }

    @MainActor
    func testTextOnTheVisibleBottomOfAScrolledPinIsWrittenToThatPartOfTheOriginal() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let image = try Self.whiteImage(width: 700, height: Int(screen.visibleFrame.height) * 4)
        var config = AirSnipConfig()
        config.pinHistoryLimit = 0
        config.pinAnnotationCoversDesktop = false
        let pins = PinManager(pasteboard: .withUniqueName(), historyConfigURL: nil, historyLimit: 0) { _ in
            FileManager.default.temporaryDirectory
        }
        defer {
            pins.closeAll()
            pins.pasteboard.releaseGlobally()
        }
        XCTAssertTrue(pins.createPin(cgImage: image, backingScale: 2, preferredScreenOriginAppKit: nil, config: config))
        let pin = try XCTUnwrap(pins.windows.last)
        for _ in 0..<30 where pin.zoomScale < 1 {
            let size = pin.window.frame.size
            pin.adjustZoom(delta: 1, anchorInWindow: NSPoint(x: size.width / 2, y: size.height))
        }
        XCTAssertEqual(pin.zoomScale, 1)
        let size = pin.window.frame.size
        pin.adjustZoom(delta: 1, anchorInWindow: NSPoint(x: size.width / 2, y: size.height))
        XCTAssertGreaterThan(pin.zoomScale, 1)
        try scrollPin(pin, by: -Int32(image.height), modifiers: .maskShift)
        let frame = pin.window.frame
        let imageFrame = pin.projectedImageFrame
        XCTAssertEqual(imageFrame.minY, frame.minY, accuracy: 1)

        let session = CaptureSessionCoordinator(config: config, mode: .pinAnnotation(pin))
        defer { session.cancelSession() }
        session.startPinAnnotation()
        let window = try AnnotationWindow(session: session)
        _ = try XCTUnwrap(session.renderToolbarVerificationSample())
        try window.clickToolbar(.tool(.text))

        let location = NSRect(x: frame.minX + 30, y: frame.maxY - 95, width: 1, height: 1)
        let click = window.canvas.convert(window.window.convertFromScreen(location).origin, from: nil)
        try window.click(at: click)
        let text = try window.textView()
        XCTAssertEqual(window.caretRect(in: text).midY, click.y, accuracy: 1 / window.window.backingScaleFactor)
        text.insertText("H中\nH图", replacementRange: text.selectedRange())

        let sample = NSRect(x: click.x - 4, y: click.y - 25, width: 150, height: 90)
        let preview = try window.preview(in: sample)
        let liveRows = try window.textRows(in: preview)
        XCTAssertEqual(liveRows.count, 2)

        let sampleInWindow = window.canvas.convert(sample.origin, to: nil)
        let sampleOnScreen = window.window.convertToScreen(NSRect(origin: sampleInWindow, size: .zero)).origin
        let previewScale = CGFloat(preview.width) / sample.width
        let sourceScaleX = CGFloat(image.width) / imageFrame.width
        let sourceScaleY = CGFloat(image.height) / imageFrame.height
        let projectedRows = liveRows.map { row in
            CGRect(
                x: (sampleOnScreen.x - imageFrame.minX + row.minX / previewScale) * sourceScaleX,
                y: (imageFrame.maxY - sampleOnScreen.y + row.minY / previewScale) * sourceScaleY,
                width: row.width / previewScale * sourceScaleX,
                height: row.height / previewScale * sourceScaleY
            )
        }
        try window.clickToolbar(.copy)

        XCTAssertEqual(pin.cgImage.width, image.width)
        XCTAssertEqual(pin.cgImage.height, image.height)
        let exportedRows = try window.textRows(in: pin.cgImage)
        assertSameTextRows(projectedRows, exportedRows, accuracy: max(sourceScaleX, sourceScaleY))
    }

    private static func whiteImage(width: Int, height: Int) throws -> CGImage {
        let pixels = PixelBufferRGBA(width: width, height: height, rgba: [UInt8](repeating: 255, count: width * height * 4))
        return try XCTUnwrap(pixels.makeCGImage())
    }

    private func assertSameTextRows(
        _ preview: [CGRect], _ output: [CGRect], accuracy: CGFloat = 1, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(preview.count, output.count, file: file, line: line)
        for (before, after) in zip(preview, output) {
            XCTAssertEqual(before.minX, after.minX, accuracy: accuracy, file: file, line: line)
            XCTAssertEqual(before.minY, after.minY, accuracy: accuracy, file: file, line: line)
            XCTAssertEqual(before.width, after.width, accuracy: accuracy, file: file, line: line)
            XCTAssertEqual(before.height, after.height, accuracy: accuracy, file: file, line: line)
        }
    }

    @MainActor
    private final class AnnotationWindow {
        let session: CaptureSessionCoordinator
        let canvas: OverlayCanvasView
        let window: NSWindow
        let selection: NSRect
        let scale: Double

        convenience init(config: AirSnipConfig = AirSnipConfig()) throws {
            _ = NSApplication.shared
            let screen = try XCTUnwrap(NSScreen.main)
            let scale = screen.backingScaleFactor
            let frame = NSRect(x: screen.visibleFrame.minX, y: screen.visibleFrame.minY, width: 720, height: 520)
            let width = Int(frame.width * scale)
            let height = Int(frame.height * scale)
            let pixels = PixelBufferRGBA(width: width, height: height, rgba: [UInt8](repeating: 255, count: width * height * 4))
            let snapshot = CapturedScreenSnapshot(
                screen: screen, frameInGlobalAppKit: frame,
                frameTopDown: ASRect(x: 0, y: 0, width: frame.width, height: frame.height),
                cgImage: try XCTUnwrap(pixels.makeCGImage()), backingScale: scale,
                windowsLocalTopDown: []
            )
            let session = CaptureSessionCoordinator(config: config)
            session.startWithSnapshots([snapshot])
            let selection = NSRect(x: 96, y: 130, width: 294, height: 235)
            try self.init(session: session, selection: selection, scale: scale)
            try drag(from: selection.origin, to: NSPoint(x: selection.maxX, y: selection.maxY))
            _ = try XCTUnwrap(session.renderToolbarVerificationSample())
        }

        init(session: CaptureSessionCoordinator, selection: NSRect = .zero, scale: Double = 1) throws {
            self.session = session
            self.selection = selection
            self.scale = scale
            window = try XCTUnwrap(NSApp.windows.first { session.activeWindowNumbers.contains($0.windowNumber) })
            canvas = try XCTUnwrap(window.captureCanvas)
        }

        func textView() throws -> NSTextView {
            try XCTUnwrap(window.firstResponder as? NSTextView)
        }

        func caretRect(in editor: NSTextView) -> NSRect {
            let screen = editor.firstRect(forCharacterRange: editor.selectedRange(), actualRange: nil)
            return canvas.convert(window.convertFromScreen(screen), from: nil)
        }

        func unclippedCaretHeight() throws -> CGFloat {
            try click(at: NSPoint(x: selection.midX, y: selection.midY))
            let height = caretRect(in: try textView()).height
            try pressKey(kVK_Escape, characters: "\u{1b}")
            return height
        }

        func clickToolbar(_ slot: ToolbarSlot) throws {
            try clickToolbar(id: slot.key)
        }

        func clickToolbar(id: String) throws {
            canvas.display()
            let rect = try XCTUnwrap(canvas.toolbarItemRect(id: id), "Missing toolbar button \(id)")
            try click(at: NSPoint(x: rect.midX, y: rect.midY))
        }

        func click(at point: NSPoint, count: Int = 1) throws {
            let down = try mouseEvent(.leftMouseDown, at: point, count: count)
            let hitPoint = canvas.superview?.convert(down.locationInWindow, from: nil) ?? down.locationInWindow
            let hit = try XCTUnwrap(canvas.hitTest(hitPoint) as? OverlayCanvasView, "Click at \(point) should reach the canvas")
            let up = try mouseEvent(.leftMouseUp, at: point, count: count)
            if session.isPinAnnotation {
                window.sendEvent(down)
                window.sendEvent(up)
            } else {
                // The fullscreen nonactivating panel can drop a synthetic first click in XCTest.
                hit.mouseDown(with: down)
                hit.mouseUp(with: up)
            }
        }

        func hover(at point: NSPoint) throws {
            canvas.mouseMoved(with: try mouseEvent(.mouseMoved, at: point))
        }

        func drag(from start: NSPoint, to end: NSPoint) throws {
            canvas.mouseDown(with: try mouseEvent(.leftMouseDown, at: start))
            canvas.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: end))
            canvas.mouseUp(with: try mouseEvent(.leftMouseUp, at: end))
        }

        func pressKey(_ keyCode: Int, characters: String) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: UInt16(keyCode)
            ))
            window.sendEvent(event)
        }

        func preview(in rect: NSRect? = nil) throws -> CGImage {
            let captureRect = rect ?? selection
            let bitmap = try XCTUnwrap(canvas.bitmapImageRepForCachingDisplay(in: captureRect))
            canvas.cacheDisplay(in: captureRect, to: bitmap)
            return try XCTUnwrap(bitmap.cgImage)
        }

        func textRows(in image: CGImage) throws -> [CGRect] {
            let pixels = try XCTUnwrap(PixelBufferRGBA(cgImage: image))
            var rows: [CGRect] = []
            var line = CGRect.null
            for y in 0..<pixels.height {
                var row = CGRect.null
                for x in 0..<pixels.width {
                    let color = pixels.pixel(x: x, y: y)
                    if Int(color.r) - max(Int(color.g), Int(color.b)) > 65 {
                        row = row.union(CGRect(x: x, y: y, width: 1, height: 1))
                    }
                }
                if row.isNull, !line.isNull {
                    rows.append(line)
                    line = .null
                }
                line = line.union(row)
            }
            if !line.isNull { rows.append(line) }
            return rows
        }

        private func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint, count: Int = 1) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: canvas.convert(point, to: nil),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: count, pressure: 1
            ))
        }
    }
}
