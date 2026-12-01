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
