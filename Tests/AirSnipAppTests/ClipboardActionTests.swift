import AppKit
import Carbon
import XCTest
import AirSnipCore
@testable import AirSnipApp

@MainActor
final class ClipboardActionTests: XCTestCase {
    private func withApp(_ body: (AirSnipAppController, NSPasteboard, URL) throws -> Void) throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: dir)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let url = dir.appendingPathComponent("config.json")
        var config = AirSnipConfig()
        config.language = .en
        config.pinHistoryLimit = 0
        config.lastSaveDirectory = dir.path
        config.smartPngCompression = false
        try config.save(to: url)
        let previousLanguage = L10n.current
        let previousTheme = ToastHUD.getTheme
        let app = AirSnipAppController(configURL: url, pinPasteboard: board)
        defer {
            app.pinManager.closeAll()
            app.settingsController = nil
            clearToast()
            L10n.current = previousLanguage
            ToastHUD.getTheme = previousTheme
        }
        try body(app, board, dir)
    }

    private func clearToast() {
        ToastHUD.dismiss(ToastHUD.show("Reset test feedback", kind: .information))
    }

    private func assertToast(_ title: String?, file: StaticString = #filePath, line: UInt = #line) {
        let panels = NSApp.windows.filter { $0.identifier?.rawValue == "iSnip.toast" && $0.isVisible }
        XCTAssertEqual(panels.count, title == nil ? 0 : 1, file: file, line: line)
        if let title {
            let labels = toastTextFields(in: panels.first?.contentView).map(\.stringValue)
            XCTAssertTrue(labels.contains(title), "Expected \(title); found \(labels)", file: file, line: line)
        }
    }

    private func pixels(_ w: Int, _ h: Int) -> PixelBufferRGBA {
        PixelBufferRGBA(width: w, height: h, rgba: Array(repeating: 255, count: w * h * 4))
    }

    private func key(_ code: Int, text: String, modifiers: NSEvent.ModifierFlags = [], window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                       windowNumber: window.windowNumber, context: nil, characters: text,
                                       charactersIgnoringModifiers: text, isARepeat: false, keyCode: UInt16(code)))
    }

    func testCaptureActionsDismissBeforePublishingAndEndAfterward() throws {
        try withApp { app, board, _ in
            let screen = try XCTUnwrap(NSScreen.main)
            let buffer = pixels(720, 520)
            let bounds = ASRect(x: 0, y: 0, width: 720, height: 520)
            let snapshot = CapturedScreenSnapshot(screen: screen, frameInGlobalAppKit: CGRect(x: 0, y: 0, width: 720, height: 520),
                                                  frameTopDown: bounds, cgImage: try XCTUnwrap(buffer.makeCGImage()),
                                                  rawBuffer: buffer, backingScale: 1, windowsLocalTopDown: [])
            for (index, action) in ["Done", "Enter", "Cmd-C", "Ctrl-C", "Double click"].enumerated() {
                let show = index.isMultiple(of: 2)
                app.updateConfig { $0.showCompletionToast = show }
                clearToast()
                let baseline = board.changeCount
                let session = app.makeSessionCoordinator(mode: .normalCapture)
                session.startWithSnapshots([snapshot])
                defer { if session.hasVisibleWindows { session.cancelSession() } }
                let window = try XCTUnwrap(NSApp.windows.first { session.activeWindowNumbers.contains($0.windowNumber) })
                let canvas = try XCTUnwrap(window.contentView as? OverlayCanvasView)
                let button = try XCTUnwrap(session.renderToolbarVerificationSample(selection: ASRect(x: 100, y: 100, width: 320, height: 180))?
                    .buttons.first { $0.id == ToolbarSlot.copy.key }?.rect)
                let publish = try XCTUnwrap(session.onCompleteCopy)
                var trace: [String] = []
                session.onCompleteCopy = { image, scale in
                    XCTAssertFalse(window.isVisible)
                    XCTAssertFalse(window.isKeyWindow)
                    XCTAssertEqual(board.changeCount, baseline)
                    trace.append("copy")
                    publish(image, scale)
                }
                session.onSessionEnded = {
                    XCTAssertEqual(board.changeCount, baseline + 1)
                    trace.append("ended")
                }
                switch action {
                case "Enter": canvas.keyDown(with: try key(kVK_Return, text: "\r", window: window))
                case "Cmd-C", "Ctrl-C":
                    let modifier: NSEvent.ModifierFlags = action == "Cmd-C" ? .command : .control
                    canvas.keyDown(with: try key(kVK_ANSI_C, text: "c", modifiers: modifier, window: window))
                default:
                    let point = action == "Done" ? NSPoint(x: button.midX, y: button.midY) : NSPoint(x: 220, y: 200)
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil),
                            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                            clickCount: action == "Done" ? 1 : 2, pressure: 1))
                        if type == .leftMouseDown { canvas.mouseDown(with: event) } else { canvas.mouseUp(with: event) }
                    }
                }
                XCTAssertEqual(trace, ["copy", "ended"], action)
                XCTAssertEqual(board.changeCount, baseline + 1, action)
                XCTAssertEqual(NSImage(pasteboard: board)?.size, NSSize(width: 320, height: 180))
                assertToast(show ? "Copied" : nil)
            }
        }
    }

    func testSaveOutcomesAndPreferencesAcrossQuickFallbackAndDialogRoutes() throws {
        try withApp { app, board, directory in
            let screen = try XCTUnwrap(NSScreen.main)
            let image = try XCTUnwrap(pixels(100, 72).makeCGImage())
            for route in ["quick", "fallback", "explicit", "preference"] {
                for outcome in (route == "quick" ? ["saved"] : ["saved", "cancelled", "failed"]) {
                    clearToast()
                    app.updateConfig {
                        $0.askBeforeSave = route == "preference"
                        $0.lastSaveDirectory = directory.path
                        $0.showCompletionToast = true
                    }
                    let configBefore = app.config.lastSaveDirectory
                    let boardBefore = board.changeCount
                    let dest = directory.appendingPathComponent(UUID().uuidString + "/selection.png")
                    var writes = 0, panels = 0, errors = 0
                    weak var savingSession: CaptureSessionCoordinator?
                    let clock = FeedbackTestClock()
                    @MainActor func modalBoundary(deliverTimer: Bool) {
                        if deliverTimer { clock.advance(to: 1, deliveringCancelled: true) }
                        XCTAssertTrue(clock.pendingDeadlines.isEmpty)
                        XCTAssertEqual(savingSession?.hasVisibleWindows, false)
                        savingSession?.refocus()
                        XCTAssertEqual(savingSession?.hasVisibleWindows, false)
                    }
                    app.writeImage = { img, url, format, scale, smart, quality, compressed in
                        modalBoundary(deliverTimer: route == "quick")
                        writes += 1
                        if (route == "fallback" && writes == 1) || outcome == "failed" { throw CocoaError(.fileWriteUnknown) }
                        try OutputService.writeEncodedImage(img, to: url, format: format, scale: scale, smartCompress: smart,
                                                            quality: quality, onFinalCompressed: compressed)
                    }
                    app.reportSaveFailure = { _, _ in modalBoundary(deliverTimer: true); errors += 1 }
                    let session = app.makeSessionCoordinator(mode: .normalCapture) { _ in
                        modalBoundary(deliverTimer: outcome != "failed")
                        panels += 1
                        return outcome == "cancelled" ? nil : .init(url: dest, format: .png, smartPngCompression: false, quality: .balanced)
                    }
                    savingSession = session
                    let buffer = pixels(420, 240)
                    let snapshot = CapturedScreenSnapshot(screen: screen, frameInGlobalAppKit: CGRect(x: 0, y: 0, width: 420, height: 240),
                        frameTopDown: .init(x: 0, y: 0, width: 420, height: 240), cgImage: try XCTUnwrap(buffer.makeCGImage()),
                        rawBuffer: buffer, backingScale: 1, windowsLocalTopDown: [])
                    session.startWithSnapshots([snapshot])
                    session.scheduleColorCopyConfirmation = clock.schedule
                    let overlay = try XCTUnwrap(session.screenControllers.first)
                    overlay.canvasView.keyDown(with: try key(kVK_ANSI_C, text: "c", window: overlay.panel))
                    XCTAssertEqual(clock.pendingDeadlines, [0.5])
                    let afterColor = board.changeCount
                    XCTAssertEqual(afterColor, boardBefore + 1)
                    var exits = 0
                    session.onSessionEnded = { exits += 1 }
                    session.finishWithSave(image: image, scale: 1, forceDialog: route == "explicit")
                    let saved = outcome == "saved"
                    XCTAssertEqual(board.changeCount, afterColor)
                    XCTAssertEqual(exits, saved ? 1 : 0)
                    XCTAssertEqual(session.hasVisibleWindows, !saved)
                    XCTAssertEqual(panels, route == "quick" ? 0 : 1)
                    XCTAssertEqual(errors, outcome == "failed" ? 1 : 0)
                    XCTAssertEqual(writes, (route == "fallback" ? 1 : 0) + (outcome == "cancelled" ? 0 : 1))
                    XCTAssertEqual(app.config.lastSaveDirectory, saved && route != "quick" ? dest.deletingLastPathComponent().path : configBefore)
                    assertToast(saved ? "Saved" : nil)
                    session.cancelSession()
                }
            }
        }
    }

    func testReplacedLongshotCallbacksCannotPublishClearNewOwnerOrUpdatePreferences() throws {
        try withApp { app, board, _ in
            let screen = try XCTUnwrap(NSScreen.main)
            let buffer = pixels(120, 96)
            @MainActor func make() -> LongshotSessionController {
                app.makeLongshotSession(screen: screen, viewportTopDown: .init(x: 0, y: 0, width: 120, height: 96),
                    initialCrop: buffer, targetWindow: nil, forceAutoScroll: false, chooseSaveDestination: { _ in XCTFail(); return nil })
            }
            let old = make()
            app.registerLongshotSession(old)
            let save = try XCTUnwrap(old.onFinishSave)
            let copy = try XCTUnwrap(old.onFinishCopy)
            let edit = try XCTUnwrap(old.onFinishEdit)
            let ocr = try XCTUnwrap(old.onFinishOCR)
            let speed = try XCTUnwrap(old.onSpeedChanged)
            let cancel = try XCTUnwrap(old.onCancel)
            let new = make()
            app.registerLongshotSession(new)
            let before = board.changeCount
            let beforeSpeed = app.config.longshotScrollSpeed
            let image = try XCTUnwrap(buffer.makeCGImage())
            save(image, 1, true)
            copy(image, 1)
            edit(image, 1, screen)
            ocr(image)
            cancel()
            speed(beforeSpeed.next)
            XCTAssertEqual(app.config.longshotScrollSpeed, beforeSpeed)
            XCTAssertEqual(board.changeCount, before)
            XCTAssertNil(app.activeCaptureSession)
            new.finishAndCopy()
            XCTAssertEqual(board.changeCount, before + 1)
        }
    }

    func testLongshotCopySaveAndCancelAndOrdinarySave() throws {
        try withApp { app, board, dir in
            let screen = try XCTUnwrap(NSScreen.main)
            let buffer = pixels(120, 960)
            let image = try XCTUnwrap(buffer.makeCGImage())
            for show in [true, false] {
                app.updateConfig { $0.showCompletionToast = show }
                for action in ["copy", "save", "cancel", "ordinary save"] {
                    clearToast()
                    let baseline = board.changeCount
                    let shouldCopy = action != "ordinary save"
                    let dest = dir.appendingPathComponent(UUID().uuidString + ".png")
                    let choose: OutputService.ChooseSaveDestination = { _ in
                        XCTAssertEqual(board.changeCount, baseline + (shouldCopy ? 1 : 0))
                        self.assertToast(nil) // No transient "Copied" before save or cancel.
                        return action == "cancel" ? nil : .init(url: dest, format: .png, smartPngCompression: false,
                                                               quality: .balanced)
                    }
                    if shouldCopy {
                        let session = app.makeLongshotSession(screen: screen, viewportTopDown: .init(x: 0, y: 0, width: 60, height: 90),
                            initialCrop: buffer, targetWindow: nil, forceAutoScroll: false, chooseSaveDestination: choose)
                        app.registerLongshotSession(session)
                        if action == "copy" { session.finishAndCopy() } else { session.finishAndSave(forceDialog: true) }
                        let png = try XCTUnwrap(board.data(forType: .png))
                        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: png))
                        XCTAssertEqual(bitmap.pixelsWide, 120)
                        XCTAssertEqual(bitmap.pixelsHigh, 960)
                    } else {
                        let session = app.makeSessionCoordinator(mode: .normalCapture, chooseSaveDestination: choose)
                        session.finishWithSave(image: image, scale: 2, forceDialog: true)
                    }
                    XCTAssertEqual(board.changeCount, baseline + (shouldCopy ? 1 : 0))
                    let saved = action == "save" || action == "ordinary save"
                    XCTAssertEqual(FileManager.default.fileExists(atPath: dest.path), saved)
                    assertToast(show && action != "cancel" ? (saved ? "Saved" : "Copied") : nil)
                }
            }
        }
    }

    func testPinCopyViaMenuAndKeyboardLeavesTheWindowOpen() throws {
        try withApp { app, board, _ in
            let image = try XCTUnwrap(pixels(120, 2500).makeCGImage())
            XCTAssertTrue(app.pinManager.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: app.config))
            let pin = try XCTUnwrap(app.pinManager.windows.first)
            let view = try XCTUnwrap(pin.window.contentView)
            for menuAction in [true, false] {
                clearToast()
                app.updateConfig { $0.showCompletionToast = menuAction }
                let baseline = board.changeCount
                let event = try key(kVK_ANSI_C, text: "c", modifiers: .command, window: pin.window)
                if menuAction {
                    let menu = try XCTUnwrap(view.menu(for: event))
                    let index = try XCTUnwrap(menu.items.firstIndex { $0.title == "Copy" })
                    menu.performActionForItem(at: index)
                } else {
                    view.keyDown(with: event)
                }
                XCTAssertTrue(pin.window.isVisible)
                XCTAssertEqual(board.changeCount, baseline + 1)
                let rep = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(board.data(forType: .png))))
                XCTAssertEqual(rep.pixelsWide, 120)
                XCTAssertEqual(rep.pixelsHigh, 2500)
                assertToast(menuAction ? "Copied" : nil)
            }
        }
    }
}
