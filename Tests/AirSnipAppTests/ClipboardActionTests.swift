import AppKit
import Carbon
import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import AirSnipCore
@testable import AirSnipApp

@MainActor
func isolatedPNGWriter(registry: URL) -> OutputService.ImageWriter {
    OutputService.writeEncodedImage(using: PNGFileDelivery(registry: registry))
}

@MainActor
extension OutputService.SavePanelSelection {
    // This is the fake native panel, not a post-panel existence check in the application.
    init(url: URL, format: ExportImageFormat, smartPngCompression: Bool, quality: PngCompressionQualityPreset) {
        self.init(evidence: SaveTarget.inspect(url), url: url, format: format, smartPngCompression: smartPngCompression, quality: quality)
    }
}

@MainActor
extension CaptureSessionCoordinator {
    var onSaveImage: ((CGImage, Double, Bool, AirSnipConfig) -> OutputService.SaveResult)? {
        get { nil }
        set {
            saveImage = { image, scale, dialog, config, _, complete in
                complete(newValue?(image, scale, dialog, config) ?? .cancelled)
            }
        }
    }
}

@MainActor
func waitForSave(_ app: AirSnipAppController, file: StaticString = #filePath, line: UInt = #line) {
    waitForSave(app.saves, file: file, line: line)
}

@MainActor
func waitForClipboard(_ app: AirSnipAppController, file: StaticString = #filePath, line: UInt = #line) {
    let deadline = ContinuousClock.now.advanced(by: .seconds(8))
    while app.hasPendingClipboardPublication && ContinuousClock.now < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
    }
    XCTAssertFalse(app.hasPendingClipboardPublication, file: file, line: line)
}

@MainActor
func waitForSave(_ saves: SaveOperations, file: StaticString = #filePath, line: UInt = #line) {
    let deadline = ContinuousClock.now.advanced(by: .seconds(8))
    while saves.busy && ContinuousClock.now < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
    }
    XCTAssertFalse(saves.busy, file: file, line: line)
}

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
        let owners = dir.appendingPathComponent("owners")
        app.saves.writeOriginal = isolatedPNGWriter(registry: owners)
        app.longshotSaveIO.delivery = PNGFileDelivery(registry: owners)
        app.longshotSaveIO.workspace = { try ResourceWorkspace(root: dir, prefix: "page-", registry: owners, ownership: .processLifetime) }
        app.longshotSaveIO.clipboardWorkspace = { try ResourceWorkspace(root: dir, prefix: "clipboard-", registry: owners) }
        app.saves.reportFailure = { _, error in XCTFail("Unexpected save error: \(error)") }
        defer {
            app.pinManager.closeAll()
            app.settingsController = nil
            clearToast()
            L10n.current = previousLanguage
            ToastHUD.getTheme = previousTheme
        }
        try body(app, board, dir)
    }

    private func finishPendingSave(_ app: AirSnipAppController) {
        let finished = expectation(description: "File save returned")
        RunLoop.main.perform(inModes: [.common]) { finished.fulfill() }
        wait(for: [finished], timeout: 10)
        waitForSave(app)
    }

    private func waitForNestedOriginal(_ app: AirSnipAppController) {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while app.saves.activeCount > 1 && ContinuousClock.now < deadline { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005)) }
        XCTAssertEqual(app.saves.activeCount, 1)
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
                                                  backingScale: 1, windowsLocalTopDown: [])
            for (index, action) in ["Done", "Enter", "Cmd-C", "Ctrl-C", "Double click"].enumerated() {
                let show = index.isMultiple(of: 2)
                app.updateConfig { $0.showCompletionToast = show }
                clearToast()
                let baseline = board.changeCount
                let session = app.makeSessionCoordinator(mode: .normalCapture)
                session.startWithSnapshots([snapshot])
                defer { if session.hasVisibleWindows { session.cancelSession() } }
                let window = try XCTUnwrap(NSApp.windows.first { session.activeWindowNumbers.contains($0.windowNumber) })
                let canvas = try XCTUnwrap(window.captureCanvas)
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
                waitForClipboard(app)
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
            let writer = app.saves.writeOriginal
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
                    try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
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
                    app.saves.writeOriginal = { request, compressed, complete in
                        modalBoundary(deliverTimer: route == "quick")
                        writes += 1
                        if (route == "fallback" && writes == 1) || outcome == "failed" { complete(.failure(CocoaError(.fileWriteUnknown))); return }
                        writer(request, compressed, complete)
                    }
                    app.saves.reportFailure = { _, _ in modalBoundary(deliverTimer: true); errors += 1 }
                    let session = app.makeSessionCoordinator(mode: .normalCapture) { _ in
                        modalBoundary(deliverTimer: outcome != "failed")
                        panels += 1
                        return outcome == "cancelled" ? nil : .init(url: dest, format: .png, smartPngCompression: false, quality: .balanced)
                    }
                    session.pointerLocation = { NSPoint(x: 100, y: 100) }
                    savingSession = session
                    let buffer = pixels(420, 240)
                    let snapshot = CapturedScreenSnapshot(screen: screen, frameInGlobalAppKit: CGRect(x: 0, y: 0, width: 420, height: 240),
                        frameTopDown: .init(x: 0, y: 0, width: 420, height: 240), cgImage: try XCTUnwrap(buffer.makeCGImage()),
                        backingScale: 1, windowsLocalTopDown: [])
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
                    waitForSave(app)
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
            waitForClipboard(app)
            XCTAssertEqual(board.changeCount, before + 1)
        }
    }

    func testLongshotCopySaveAndCancelAndOrdinarySave() throws {
        try withApp { app, board, dir in
            let screen = try XCTUnwrap(NSScreen.main)
            let registry = dir.appendingPathComponent("registry")
            let delivery = PNGFileDelivery(registry: registry)
            app.longshotSaveIO.delivery = delivery
            app.longshotSaveIO.workspace = { try ResourceWorkspace(root: dir, prefix: "page-", registry: registry) }
            app.saves.writeOriginal = isolatedPNGWriter(registry: registry)
            var lookedUp: [UInt32] = []
            let resolve = ToastHUD.resolveDisplay
            defer { ToastHUD.resolveDisplay = resolve }
            var visible = screen.visibleFrame.insetBy(dx: 30, dy: 50)
            ToastHUD.resolveDisplay = { id in lookedUp.append(id); return (screen, visible) }
            let buffer = pixels(120, 960)
            let image = try XCTUnwrap(buffer.makeCGImage())
            for show in [true, false] {
                app.updateConfig { $0.showCompletionToast = show }
                for action in ["copy", "save", "cancel", "ordinary save"] {
                    clearToast()
                    lookedUp.removeAll()
                    let baseline = board.changeCount
                    let shouldCopy = action != "ordinary save"
                    let dest = dir.appendingPathComponent(UUID().uuidString + ".png")
                    let choose: OutputService.ChooseSaveDestination = { _ in
                        XCTAssertEqual(board.changeCount, baseline + (shouldCopy ? 1 : 0))
                        visible = screen.visibleFrame.insetBy(dx: 45, dy: 72)
                        let labels = toastTextFields(in: visibleToastWindow?.contentView).map(\.stringValue)
                        XCTAssertFalse(labels.contains("Copied")) // A progress HUD is not completion.
                        return action == "cancel" ? nil : .init(url: dest, format: .png, smartPngCompression: false,
                                                               quality: .balanced)
                    }
                    if shouldCopy {
                        let session = app.makeLongshotSession(screen: screen, viewportTopDown: .init(x: 0, y: 0, width: 60, height: 90),
                            initialCrop: buffer, targetWindow: nil, forceAutoScroll: false, chooseSaveDestination: choose)
                        app.registerLongshotSession(session)
                        if action == "copy" { session.finishAndCopy(); waitForClipboard(app) } else { session.finishAndSave(forceDialog: true); finishPendingSave(app) }
                        let png = try XCTUnwrap(board.data(forType: .png))
                        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: png))
                        XCTAssertEqual(bitmap.pixelsWide, 120)
                        XCTAssertEqual(bitmap.pixelsHigh, 960)
                    } else {
                        let session = app.makeSessionCoordinator(mode: .normalCapture, chooseSaveDestination: choose)
                        session.finishWithSave(image: image, scale: 2, forceDialog: true)
                        withExtendedLifetime(session) { waitForSave(app) }
                    }
                    XCTAssertEqual(board.changeCount, baseline + (shouldCopy ? 1 : 0))
                    waitForSave(app)
                    let saved = action == "save" || action == "ordinary save"
                    XCTAssertEqual(FileManager.default.fileExists(atPath: dest.path), saved)
                    assertToast(show && action != "cancel" ? (saved ? "Saved" : "Copied") : nil)
                    let hasLongshotToast = show && shouldCopy && action != "cancel"
                    XCTAssertEqual(lookedUp, hasLongshotToast ? [try XCTUnwrap(screen.captureID)] : [])
                    if hasLongshotToast {
                        let toast = try XCTUnwrap(visibleToastWindow)
                        XCTAssertEqual(toast.frame.maxY, visible.maxY - 22, accuracy: 1)
                    }
                }
            }
        }
    }

    func testAuthorizedSaveReturnsToUIAndSecondQuitObservesSameOriginal() throws {
        try withApp { app, board, _ in
            app.updateConfig { $0.askBeforeSave = false }
            let before = board.changeCount
            var finish: ((Result<URL, Error>) -> Void)?
            var writes = 0
            app.saves.writeOriginal = { request, _, completion in
                writes += 1
                finish = completion
                XCTAssertNotNil(request.target.url)
            }
            let session = app.makeSessionCoordinator(mode: .normalCapture)
            let image = try XCTUnwrap(pixels(24, 24).makeCGImage())
            session.finishWithSave(image: image, scale: 1)
            guard case .saving = session.phase else { return XCTFail("The original has not returned") }
            var first: Bool?, second: Bool?
            app.saves.beginQuit { first = $0 }
            XCTAssertNil(first)
            app.saves.cancelQuit()
            app.saves.beginQuit { second = $0 }
            XCTAssertNil(second)
            finish?(.success(app.configURL.deletingLastPathComponent().appendingPathComponent("saved.png")))
            XCTAssertNil(first)
            XCTAssertEqual(second, true)
            XCTAssertEqual(writes, 1)
            XCTAssertEqual(board.changeCount, before)
        }
    }

    func testRealOriginalCommitKeepsDelayedF3AndRepeatedQuitOnTheSameFile() throws {
        try withApp { app, board, directory in
            let delivery = PNGFileDelivery(supervisor: HelperSupervisor(), workspace: {
                try ResourceWorkspace(root: $0, prefix: $1, registry: directory.appendingPathComponent("owners"))
            })
            let committed = expectation(description: "Kernel has published, callback still blocked")
            let release = DispatchSemaphore(value: 0)
            var commits = 0
            delivery.renameEntry = { from, file, to, destination, flags in
                let status = renameatx_np(from, file, to, destination, flags)
                if status == 0 { commits += 1; committed.fulfill(); _ = release.wait(timeout: .now() + 5) }
                return status
            }
            app.saves.writeOriginal = { request, _, reply in
                OutputService.deliverImage(
                    .image(request.image, scale: request.scale),
                    target: request.target,
                    optimizePNG: false,
                    quality: request.quality,
                    permit: request.permit,
                    delivery: delivery,
                    onFinalCompressed: nil,
                    original: reply
                )
            }
            app.updateConfig { $0.askBeforeSave = false; $0.lastSaveFormat = .png }
            OutputService.copyStringToClipboard("kept for F3", to: board)
            let revision = board.changeCount, rejected = expectation(description: "Earlier F3 rejected at acceptance")
            app.triggerPinOrRestore { rejected.fulfill() }
            let editor = app.makeSessionCoordinator(mode: .normalCapture)
            editor.finishWithSave(image: try XCTUnwrap(pixels(24, 24).makeCGImage()), scale: 1)
            wait(for: [committed, rejected], timeout: 3)
            XCTAssertEqual(app.pinManager.count, 0)
            let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
            let clock = FeedbackTestClock()
            delegate.quitClock = clock.schedule
            var answers: [Bool] = []
            let accepted = expectation(description: "Second quit accepted")
            delegate.quitReply = { _, ok in answers.append(ok); if ok { accepted.fulfill() } }
            XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
            clock.advance(to: 11)
            XCTAssertEqual(answers, [false])
            XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
            XCTAssertEqual(answers, [false])
            release.signal()
            wait(for: [accepted], timeout: 4)
            XCTAssertEqual(answers, [false, true])
            XCTAssertEqual(commits, 1)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".png") }.count, 1)
            XCTAssertEqual(board.changeCount, revision)
        }
    }

    func testPageFormatFailureCanRetrySamePNGAfterSourceWindowIsGone() throws {
        try withApp { app, board, dir in
            let image = try XCTUnwrap(pixels(64, 48).makeCGImage())
            for format in [ExportImageFormat.jpeg, .webp] {
                var choices = 0, encodes = 0, failures = 0
                var source: URL?
                app.longshotSaveIO.encode = { image, scale, url in
                    source = url; encodes += 1; try ImageEncoder.writeOriginalPNG(image, scale: scale, to: url)
                }
                let writer = app.longshotSaveIO.delivery
                writer.renameEntry = { a, b, c, name, flags in
                    if name.hasSuffix(format.fileExtension) { errno = EIO; return -1 }
                    return renameatx_np(a, b, c, name, flags)
                }
                app.saves.reportFailure = { _, _ in failures += 1 }
                let destination = dir.appendingPathComponent(UUID().uuidString + ".png")
                let baseline = board.changeCount
                try pageSave(app, image, forceDialog: true) { _ in
                    choices += 1
                    let type = choices == 1 ? format : .png
                    let url = choices == 1 ? destination.deletingPathExtension().appendingPathExtension(type.fileExtension) : destination
                    return .init(url: url, format: type, smartPngCompression: false, quality: .balanced)
                }
                finishPendingSave(app)
                XCTAssertEqual(failures, 1)
                let file = try XCTUnwrap(source)
                let original = try Data(contentsOf: file)
                let id = try XCTUnwrap(app.saves.failedIDs.first)
                app.saves.retry(id)
                waitForSave(app)
                XCTAssertEqual(try Data(contentsOf: destination), original)
                XCTAssertEqual(encodes, 1); XCTAssertEqual(board.changeCount, baseline + 1)
                XCTAssertTrue(app.saves.failedIDs.isEmpty)
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            }
        }
    }

    func testQuitBetweenPagePublicationAndDeferredPanelOrQuickWrite() throws {
        try withApp { app, board, dir in
            let image = try XCTUnwrap(pixels(48, 48).makeCGImage())
            for route in ["forced", "preference", "quick", "failed quick"] {
                app.updateConfig { $0.askBeforeSave = route == "preference"; $0.lastSaveDirectory = dir.path }
                let calls = expectation(description: "Authorized originals settled")
                let baseline = board.changeCount
                var panels = 0
                app.saves.reportFailure = { _, _ in XCTAssertEqual(route, "failed quick") }
                if route == "failed quick" { app.longshotSaveIO.delivery.renameEntry = { _, _, _, _, _ in errno = EIO; return -1 } }
                try pageSave(app, image, forceDialog: route == "forced") { _ in panels += 1; return nil }
                XCTAssertEqual(board.changeCount, baseline + 1)
                app.saves.beginQuit { ok in XCTAssertEqual(ok, route != "failed quick"); calls.fulfill() }
                wait(for: [calls], timeout: 3)
                finishPendingSave(app)
                XCTAssertEqual(panels, 0)
                app.saves.cancelQuit()
                for id in app.saves.failedIDs { app.saves.abandon(id) }
            }
        }
    }

    func testNativePanelWiringConsumesOnlyConfirmationTimeEvidenceAndFinalURL() throws {
        final class Panel: NSObject, SavePanelSurface {
            var panelTitle = ""
            var canCreateDirectories = false, isExtensionHidden = true, allowsOtherFileTypes = true
            var nameFieldStringValue = "", allowedContentTypes: [UTType] = []
            var directoryURL: URL?, url: URL?, accessoryView: NSView?
            weak var delegate: (any NSOpenSavePanelDelegate)?
            var present: () -> NSApplication.ModalResponse = { .cancel }
            func runModal() -> NSApplication.ModalResponse { present() }
            func cancel(_ sender: Any?) { }
        }
        try withApp { app, _, dir in
            let filename = "edited.jpeg", actual = dir.appendingPathComponent(filename)
            try Data([1]).write(to: actual)
            for outcome in ["replace", "cancel", "late", "changed"] {
                let panel = Panel()
                var pending: [(URL, @MainActor (SaveTarget?) -> Void)] = []
                let probe = PanelEvidence { pending.append(($0, $1)) }
                panel.present = {
                    let popup = panel.accessoryView?.subviews.compactMap { $0 as? NSPopUpButton }.first
                    let before = panel.nameFieldStringValue
                    popup?.selectItem(at: ExportImageFormat.allCases.firstIndex(of: .jpeg)!)
                    if let popup { _ = popup.sendAction(popup.action, to: popup.target) }
                    XCTAssertEqual(before, panel.nameFieldStringValue, "Only the native panel edits a visible filename")
                    XCTAssertEqual(panel.allowedContentTypes, [.jpeg])
                    XCTAssertFalse(panel.isExtensionHidden); XCTAssertFalse(panel.allowsOtherFileTypes)
                    panel.nameFieldStringValue = filename
                    panel.delegate?.panel?(panel, didChangeToDirectoryURL: dir)
                    if let (url, reply) = pending.last {
                        XCTAssertEqual(url, actual)
                        if outcome != "late" { reply(SaveTarget.inspect(url)) }
                        _ = panel.delegate?.panel?(panel, userEnteredFilename: filename, confirmed: true)
                        if outcome == "late" { reply(SaveTarget.inspect(url)) }
                    } else { XCTFail("Candidate was not probed") }
                    panel.url = outcome == "changed" ? actual.deletingPathExtension().appendingPathExtension("jpg") : actual
                    return outcome == "cancel" ? .cancel : .OK
                }
                let picked = OutputService.chooseSaveDestination(config: app.config, directory: dir, previous: nil,
                                                                  makePanel: { panel }, evidence: probe)
                if outcome == "cancel" { XCTAssertNil(picked) }
                else if outcome == "replace" {
                    guard case .replaceVerified? = picked?.evidence?.policy else { return XCTFail("Missing replacement authority") }
                    XCTAssertEqual(picked?.url, actual)
                } else { XCTAssertNil(picked?.evidence) }
            }
        }
    }

    func testPanelConfirmationRejectsStaleEvidenceAndDoesNotRenameJPEG() throws {
        try withApp { _, _, directory in
            var reads: [(@MainActor (SaveTarget?) -> Void)] = []
            let evidence = PanelEvidence { _, reply in reads.append(reply) }
            let a = directory.appendingPathComponent("a.jpg"), b = directory.appendingPathComponent("b.jpeg")
            evidence.observe(a, format: .jpeg)
            evidence.observe(b, format: .jpeg)
            reads[0](SaveTarget.inspect(a))
            evidence.confirm(b, format: .jpeg)
            XCTAssertNil(evidence.authorized(b, format: .jpeg))
            reads[1](SaveTarget.inspect(b))
            XCTAssertNil(evidence.authorized(b, format: .jpeg), "Evidence arriving after confirmation cannot authorize it")
            evidence.confirm(b, format: .jpeg)
            XCTAssertEqual(evidence.authorized(b, format: .jpeg)?.url, b)
            XCTAssertNil(evidence.authorized(a, format: .jpeg))
            XCTAssertNil(evidence.authorized(b, format: .png))
        }
    }

    func testConfirmingNewNameBeforeItsProbeSavesWithoutReplacingAnExistingFile() throws {
        for nameTaken in [false, true] {
            try withApp { app, _, directory in
                let suggested = directory.appendingPathComponent("suggested.png")
                let requested = directory.appendingPathComponent("my-capture.png")
                let existing = Data("existing file".utf8)
                if nameTaken { try existing.write(to: requested) }
                let evidence = PanelEvidence { url, receive in
                    if url == suggested { receive(SaveTarget.inspect(url)) }
                }
                var failures = 0
                app.saves.reportFailure = { _, _ in failures += 1 }
                let editor = app.makeSessionCoordinator(mode: .normalCapture) { _ in
                    evidence.observe(suggested, format: .png)
                    evidence.observe(requested, format: .png)
                    evidence.confirm(requested, format: .png)
                    let target = evidence.authorized(requested, format: .png)
                    return .init(evidence: target, url: requested, format: .png, smartPngCompression: false, quality: .balanced)
                }
                editor.finishWithSave(image: try XCTUnwrap(pixels(16, 24).makeCGImage()), scale: 1, forceDialog: true)
                waitForSave(app)
                XCTAssertEqual(failures, nameTaken ? 1 : 0)
                if nameTaken {
                    XCTAssertEqual(try Data(contentsOf: requested), existing)
                } else {
                    let png = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: requested)))
                    XCTAssertEqual(png.pixelsWide, 16)
                    XCTAssertEqual(png.pixelsHigh, 24)
                }
            }
        }
    }

    func testUnchangedDefaultPanelFolderCannotOverwriteNewerDirectoryPreference() throws {
        try withApp { app, _, directory in
            let savedURL = directory.appendingPathComponent("confirmed.jpeg")
            let elsewhere = directory.appendingPathComponent("other").path
            app.updateConfig { $0.lastSaveDirectory = nil }
            app.saves.resolveDefaultFolder = { _ in
                XCTAssertFalse(Thread.isMainThread)
                return directory
            }
            let editor = app.makeSessionCoordinator(mode: .normalCapture) { _ in
                app.updateConfig { $0.lastSaveDirectory = elsewhere }
                return .init(url: savedURL, format: .jpeg, smartPngCompression: false, quality: .balanced)
            }
            editor.finishWithSave(image: try XCTUnwrap(pixels(16, 16).makeCGImage()), scale: 1, forceDialog: true)
            waitForSave(app)
            XCTAssertTrue(FileManager.default.fileExists(atPath: savedURL.path))
            XCTAssertEqual(app.config.lastSaveDirectory, elsewhere)
            XCTAssertEqual(app.config.lastSaveFormat, .jpeg)
        }
    }

    func testPreferenceGesturePublishesImmediatelyButFlushesOnceOnEndOrQuiet() throws {
        try withApp { app, _, dir in
            let clock = FeedbackTestClock()
            app.preferences.schedule = clock.schedule
            let writes = expectation(description: "One final snapshot")
            app.preferences.write = { config, url in
                XCTAssertFalse(Thread.isMainThread)
                try config.save(to: url)
                writes.fulfill()
            }
            app.updateConfig { $0.showCompletionToast = false }
            app.updateConfig { $0.showCompletionToast = true }
            app.updateConfig { $0.showCompletionToast = false }
            app.updateConfig { $0.showCompletionToast = false }
            XCTAssertFalse(app.config.showCompletionToast)
            XCTAssertEqual(clock.pendingDeadlines, [0.25])
            clock.advance(to: 0.249)
            let done = expectation(description: "Durable")
            app.flushPreferences { done.fulfill() }
            clock.advance(to: 0.3)
            wait(for: [writes, done], timeout: 3)
            XCTAssertFalse(AirSnipConfig.load(from: dir.appendingPathComponent("config.json")).showCompletionToast)
        }
    }

    func testDesktopPinRejectsDuplicateSaveDuringOriginalAndRetriesItsOwnFailedJob() throws {
        try withApp { app, _, _ in
            let image = try XCTUnwrap(pixels(32, 32).makeCGImage())
            XCTAssertTrue(app.pinManager.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: app.config))
            let pin = try XCTUnwrap(app.pinManager.windows.first)
            var writes = 0, panels = 0
            var original: OutputService.OriginalReply?
            app.saves.chooseDestination = { _ in
                panels += 1
                return .init(url: app.configURL.deletingPathExtension().appendingPathExtension("png"),
                             format: .png, smartPngCompression: false, quality: .balanced)
            }
            app.saves.writeOriginal = { _, _, reply in writes += 1; original = reply }
            app.saves.reportFailure = { _, _ in }
            pin.savePin(forceDialog: true)
            pin.savePin(forceDialog: true)
            XCTAssertEqual(writes, 1); XCTAssertEqual(panels, 1)
            original?(.failure(CocoaError(.fileWriteUnknown)))
            pin.savePin(forceDialog: true)
            XCTAssertEqual(writes, 2)
            original?(.success(app.configURL.deletingPathExtension().appendingPathExtension("png")))
            XCTAssertTrue(app.saves.failedIDs.isEmpty)
        }
    }

    func testDesktopPinSaveAsStillWritesAfterHideAllDuringDestinationChoice() throws {
        try withApp { app, _, dir in
            let image = try XCTUnwrap(pixels(32, 32).makeCGImage())
            let manager = app.pinManager
            XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 1,
                                            preferredScreenOriginAppKit: nil, config: app.config))
            let pin = try XCTUnwrap(manager.windows.first)
            let destination = dir.appendingPathComponent("hidden-pin.png")
            var destinations: [URL] = []
            app.saves.chooseDestination = { _ in
                manager.changeVisibility(.hideAll)
                XCTAssertEqual(manager.hiddenCount, 1)
                XCTAssertFalse(pin.window.isVisible)
                return .init(url: destination, format: .png, smartPngCompression: false, quality: .balanced)
            }
            defer { app.saves.chooseDestination = nil }
            app.saves.writeOriginal = { request, _, reply in
                XCTAssertTrue(request.image === image)
                destinations.append(request.target.url)
                reply(.success(request.target.url))
            }

            pin.savePin(forceDialog: true)

            XCTAssertEqual(destinations, [destination])
            XCTAssertFalse(app.saves.busy)
            XCTAssertEqual(manager.hiddenCount, 1)
            XCTAssertFalse(pin.window.isVisible)
        }
    }

    func testAuthorizedDesktopPinSaveAsStillUpdatesPreferencesAndFeedbackAfterClose() throws {
        try withApp { app, _, dir in
            app.updateConfig { $0.showCompletionToast = true }
            clearToast()
            let image = try XCTUnwrap(pixels(32, 32).makeCGImage())
            XCTAssertTrue(app.pinManager.createPin(cgImage: image, backingScale: 1,
                                                   preferredScreenOriginAppKit: nil, config: app.config))
            let destination = dir.appendingPathComponent("closed-pin.jpg")
            var original: OutputService.OriginalReply?
            app.saves.chooseDestination = { _ in
                .init(url: destination, format: .jpeg, smartPngCompression: false, quality: .balanced)
            }
            app.saves.writeOriginal = { request, _, reply in
                XCTAssertEqual(request.target.url, destination)
                original = reply
            }

            let pin = try XCTUnwrap(app.pinManager.windows.first)
            pin.savePin(forceDialog: true)
            let finishWrite = try XCTUnwrap(original)
            XCTAssertTrue(app.saves.busy)
            XCTAssertEqual(app.config.lastSaveFormat, .png)
            pin.closeSelf()
            XCTAssertEqual(app.pinManager.count, 0)
            XCTAssertFalse(pin.window.isVisible)

            finishWrite(.success(destination))

            XCTAssertFalse(app.saves.busy)
            XCTAssertEqual(app.config.lastSaveFormat, .jpeg)
            assertToast("Saved")
        }
    }

    func testPinCopyAndSaveLookUpThePinDisplayBeforeShowingSuccess() throws {
        try withApp { app, board, dir in
            app.updateConfig { $0.showCompletionToast = true; $0.lastSaveFormat = .jpeg; $0.askBeforeSave = false }
            let image = try XCTUnwrap(pixels(80, 64).makeCGImage())
            XCTAssertTrue(app.pinManager.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: app.config))
            let pin = try XCTUnwrap(app.pinManager.windows.first)
            let screen = try XCTUnwrap(pin.window.screen)
            let source = try XCTUnwrap(screen.captureID)
            let resolve = ToastHUD.resolveDisplay
            defer { ToastHUD.resolveDisplay = resolve }
            var ids: [UInt32] = []
            ToastHUD.resolveDisplay = { id in ids.append(id); return (screen, screen.visibleFrame) }
            let previous = board.changeCount
            pin.copyToClipboard()
            waitForClipboard(app)
            XCTAssertEqual(board.changeCount, previous + 1)
            pin.savePin()
            waitForSave(app)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).contains { $0.hasSuffix(".jpg") })
            XCTAssertEqual(ids, [source, source])
        }
    }

    func testOriginalTextCopyFailureFromMenuCanRetryWithShortcut() throws {
        try withApp { app, _, _ in
            let manager = app.pinManager
            let original = "  sample\n"
            var attempts: [String] = []
            manager.writeOriginalText = { attempts.append($0); return attempts.count > 1 }
            XCTAssertTrue(manager.createPin(cgImage: try XCTUnwrap(pixels(120, 80).makeCGImage()), backingScale: 1,
                                            preferredScreenOriginAppKit: nil, config: app.config, originalText: original))
            let pin = try XCTUnwrap(manager.windows.first)
            let view = try XCTUnwrap(pin.window.contentView)
            let shortcut = try key(kVK_ANSI_C, text: "c", modifiers: [.command, .shift], window: pin.window)
            let menu = try XCTUnwrap(view.menu(for: shortcut))
            menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex { $0.title == "Copy Original Text" }))
            assertToast("Could not copy. Try again.")
            XCTAssertEqual(pin.originalText, original)
            view.keyDown(with: shortcut)
            assertToast("Original Text Copied")
            XCTAssertTrue(pin.window.isVisible)
            XCTAssertEqual(attempts, [original, original])
            clearToast()
            app.updateConfig { $0.showCompletionToast = false }
            view.keyDown(with: shortcut)
            assertToast(nil)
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
                waitForClipboard(app)
                XCTAssertEqual(board.changeCount, baseline + 1)
                let rep = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(board.data(forType: .png))))
                XCTAssertEqual(rep.pixelsWide, 120)
                XCTAssertEqual(rep.pixelsHigh, 2500)
                assertToast(menuAction ? "Copied" : nil)
            }
        }
    }
}

extension ClipboardActionTests {
    func testLongshotPanelUsesThisOperationsFileNotTheClipboardOrAnotherEncoder() throws {
        try withApp { app, board, dir in
            let screen = try XCTUnwrap(NSScreen.main)
            let buffer = pixels(120, 960)
            var inputs: [URL] = []
            app.longshotSaveIO.encode = { image, scale, url in
                inputs.append(url)
                try ImageEncoder.writeOriginalPNG(image, scale: scale, to: url)
            }
            let target = dir.appendingPathComponent("kept.png")
            let before = board.changeCount
            var original: Data?
            let session = app.makeLongshotSession(screen: screen, viewportTopDown: .init(x: 0, y: 0, width: 60, height: 90),
                initialCrop: buffer, targetWindow: nil, forceAutoScroll: false) { _ in
                    XCTAssertEqual(inputs.count, 1)
                    original = inputs.first.flatMap { try? Data(contentsOf: $0) }
                    XCTAssertNotNil(original)
                    XCTAssertEqual(board.changeCount, before + 1)
                    XCTAssertEqual(board.data(forType: .png), original)
                    OutputService.copyStringToClipboard("external C", to: board)
                    return .init(url: target, format: .png, smartPngCompression: false, quality: .compact)
                }
            app.registerLongshotSession(session)
            session.finishAndSave(forceDialog: true)
            finishPendingSave(app)
            XCTAssertEqual(inputs.count, 1)
            XCTAssertEqual(try Data(contentsOf: target), original)
            XCTAssertEqual(board.string(forType: .string), "external C")
            XCTAssertFalse(inputs.contains { FileManager.default.fileExists(atPath: $0.path) })
        }
    }
}

extension ClipboardActionTests {
    /// Drive the actual, identity-guarded page-save callback with an already finalized image.
    private func pageSave(_ app: AirSnipAppController, _ image: CGImage, scale: Double = 2, forceDialog: Bool = false,
                          choose: @escaping OutputService.ChooseSaveDestination) throws {
        let session = app.makeLongshotSession(screen: try XCTUnwrap(NSScreen.main), viewportTopDown: .init(x: 0, y: 0, width: 32, height: 32),
            initialCrop: pixels(32, 32), targetWindow: nil, forceAutoScroll: false, chooseSaveDestination: choose)
        app.registerLongshotSession(session)
        try XCTUnwrap(session.onFinishSave)(image, scale, forceDialog)
    }

    func testPageSaveFailuresDoNotReencodeOrLetClipboardFailureDecideFileOutcome() throws {
        try withApp { app, board, dir in
            let image = try XCTUnwrap(pixels(100, 72).makeCGImage())
            for fault in ["create", "encode", "unreadable at copy", "removed", "truncated", "empty read", "write board", "write file"] {
                for format in [ExportImageFormat.png, .jpeg, .webp] {
                    let target = dir.appendingPathComponent(UUID().uuidString + "." + format.fileExtension)
                    let file = fault == "write file" ? target.appendingPathComponent("child." + format.fileExtension) : target
                    if fault == "write file" { try Data([0]).write(to: target) }
                    let baseline = board.changeCount
                    var encodes = 0, locations = 0, writes = 0, errors = 0
                    var staging: URL?
                    app.longshotSaveIO.workspace = {
                        locations += 1
                        if fault == "create" && locations == 1 { throw CocoaError(.fileWriteUnknown) }
                        return try ResourceWorkspace(root: dir, prefix: "isnip-longshot-png-", registry: dir.appendingPathComponent("owners"), ownership: .processLifetime)
                    }
                    app.longshotSaveIO.encode = { image, scale, url in
                        staging = url
                        encodes += 1
                        XCTAssertEqual(scale, 2)
                        if fault == "encode" { throw CocoaError(.coderInvalidValue) }
                        try ImageEncoder.writeOriginalPNG(image, scale: scale, to: url)
                    }
                    app.longshotSaveIO.read = { url in
                        if fault == "empty read" { return Data() }
                        if ["unreadable at copy", "removed", "truncated"].contains(fault) { throw CocoaError(.fileReadUnknown) }
                        return try Data(contentsOf: url)
                    }
                    app.longshotSaveIO.writeClipboard = { target, object in
                        writes += 1
                        if ["create", "encode", "unreadable at copy", "removed", "truncated", "empty read"].contains(fault) {
                            XCTAssertEqual((object as? NSImage)?.size, CGSize(width: 50, height: 36))
                        }
                        return fault != "write board" && target.writeObjects([object])
                    }
                    app.saves.reportFailure = { _, _ in
                        errors += 1
                        if let staging, fault != "encode" {
                            XCTAssertTrue(FileManager.default.fileExists(atPath: staging.deletingLastPathComponent().path),
                                          "Failure must retain the same source until retry or abandonment")
                        }
                    }
                    let previousFormat = app.config.lastSaveFormat
                    try pageSave(app, image, scale: .nan, forceDialog: true) { _ in
                        XCTAssertEqual(writes, 1)
                        if fault == "truncated", let staging { try? Data().write(to: staging) }
                        if fault == "removed", let staging { try? FileManager.default.removeItem(at: staging) }
                        return .init(url: file, format: format, smartPngCompression: false, quality: .balanced)
                    }
                    finishPendingSave(app)
                    let failed = fault == "write file" || (format == .png && ["encode", "removed", "truncated"].contains(fault))
                    XCTAssertEqual(errors, failed ? 1 : 0, fault)
                    XCTAssertEqual(FileManager.default.fileExists(atPath: file.path), !failed)
                    XCTAssertEqual(app.config.lastSaveFormat, failed ? previousFormat : format)
                    XCTAssertEqual(board.changeCount, baseline + 1)
                    XCTAssertEqual(writes, 1)
                    XCTAssertEqual(encodes, fault == "create" && format != .png ? 0 : 1)
                    if failed {
                        let id = try XCTUnwrap(app.saves.failedIDs.first)
                        if fault == "write file", let staging { XCTAssertTrue(FileManager.default.fileExists(atPath: staging.path)) }
                        app.saves.abandon(id)
                    }
                    if let staging { XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path)) }
                }
            }
        }
    }
}

extension ClipboardActionTests {
    func testQuickPNGAndPanelCompressionDecisionsUseIndependentOptionsAndOneOriginal() throws {
        try withApp { app, board, dir in
            let tool = try XCTUnwrap(PngSmartCompressor.resolveHelperBinary(named: "pngquant"))
            let replay = dir.appendingPathComponent("clipboard-helper")
            try """
            #!/bin/sh
            while [ "$1" != "--output" ]; do shift; done
            exec /bin/cp "$0.png" "$2"
            """.write(to: replay, atomically: true, encoding: .utf8)
            let fileTool = dir.appendingPathComponent("file-helper")
            try "#!/bin/sh\necho \"$@\" > \"$0.args\"\nexit 99\n".write(to: fileTool, atomically: true, encoding: .utf8)
            for file in [replay, fileTool] { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path) }

            for (w, h) in [(2880, 1800), (1200, 6000)] {
                let image = try XCTUnwrap(pixels(w, h).makeCGImage())
                var candidate: Data?
                if w == 2880 {
                    let input = dir.appendingPathComponent("reference-input.png")
                    try ImageEncoder.writeOriginalPNG(image, scale: 2, to: input)
                    let process = Process()
                    process.executableURL = tool
                    process.arguments = ["--speed", "11", "--output", replay.path + ".png", "--", input.path]
                    try process.run()
                    process.waitUntilExit()
                    XCTAssertEqual(process.terminationStatus, 0)
                    candidate = try Data(contentsOf: replay.appendingPathExtension("png"))
                    XCTAssertLessThan(try XCTUnwrap(candidate).count, try Data(contentsOf: input).count)
                }
                for (smart, clip, panel) in [(false, false, false), (false, true, false), (true, false, false), (true, true, false)]
                    + (w == 2880 ? [(true, true, true), (false, false, true)] : []) {
                    let out = dir.appendingPathComponent(UUID().uuidString)
                    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
                    app.updateConfig {
                        $0.askBeforeSave = false; $0.smartPngCompression = smart; $0.compressClipboardPng = clip
                        $0.lastSaveFormat = .png; $0.lastSaveDirectory = out.path; $0.showCompletionToast = false
                    }
                    let fileSmart = panel ? !smart : smart
                    let settled = fileSmart ? expectation(description: "File optimizer reached its independent lossless stage") : nil
                    let delivery = PNGFileDelivery(registry: dir.appendingPathComponent("owners"), supervisor: HelperSupervisor())
                    delivery.helper = { name in
                        XCTAssertTrue(fileSmart)
                        if name == "pngquant" { return fileTool }
                        settled?.fulfill()
                        return nil
                    }
                    app.longshotSaveIO.delivery = delivery
                    var resolutions = 0, encodes = 0
                    var original: Data?
                    app.longshotSaveIO.resolveQuantizer = { resolutions += 1; return replay }
                    app.longshotSaveIO.encode = { image, scale, url in
                        encodes += 1
                        try ImageEncoder.writeOriginalPNG(image, scale: scale, to: url)
                        original = try Data(contentsOf: url)
                    }
                    let before = board.changeCount
                    try pageSave(app, image, forceDialog: panel) { _ in
                        XCTAssertTrue(panel)
                        return .init(url: out.appendingPathComponent("chosen.png"), format: .png,
                                     smartPngCompression: fileSmart, quality: .compact)
                    }
                    XCTAssertEqual(board.changeCount, before + 1)
                    finishPendingSave(app)
                    if let settled {
                        wait(for: [settled], timeout: 10)
                        let args = try String(contentsOf: fileTool.appendingPathExtension("args"))
                        XCTAssertTrue(args.hasPrefix("--speed 1 "))
                        if panel { XCTAssertTrue(args.contains("--quality 45-75")) }
                    }
                    let output = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)
                        .first { $0.pathExtension == "png" })
                    let quantized = w == 2880 && smart && clip
                    XCTAssertEqual(resolutions, quantized ? 1 : 0)
                    XCTAssertEqual(encodes, 1)
                    XCTAssertEqual(try Data(contentsOf: output), original)
                    XCTAssertEqual(board.data(forType: .png), quantized ? candidate : original)
                    XCTAssertEqual(board.changeCount, before + 1)
                }
            }
        }
    }

    func testActualLongshotFileFormatAndWebPLimitOnBothAxes() throws {
        try withApp { app, board, dir in
            let cases: [(width: Int, height: Int, preferred: ExportImageFormat,
                         explicit: ExportImageFormat?, output: ExportImageFormat?)] = [
                (80, 40, .jpeg, nil, .jpeg), (80, 40, .webp, nil, .webp),
                (80, 40, .png, .jpeg, .jpeg), (80, 40, .jpeg, .png, .png), (80, 40, .png, .webp, .webp),
                (16_383, 32, .webp, nil, .webp), (32, 16_383, .webp, nil, .webp),
                (16_384, 32, .webp, nil, .png), (32, 16_384, .webp, nil, .png),
                (16_384, 32, .png, .webp, nil), (32, 16_384, .png, .webp, nil)
            ]
            for (w, h, preferred, explicit, expectedFormat) in cases {
                let dimensions = "\(w)×\(h)"
                let out = dir.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
                app.updateConfig { $0.askBeforeSave = false; $0.lastSaveDirectory = out.path; $0.lastSaveFormat = preferred }
                var encodes = 0, errors = 0
                var preparedPNG: URL?
                app.longshotSaveIO.encode = { image, scale, url in
                    encodes += 1
                    preparedPNG = url
                    try ImageEncoder.writeOriginalPNG(image, scale: scale, to: url)
                }
                app.saves.reportFailure = { _, error in
                    errors += 1
                    guard case ImageEncodingError.webpDimensionsExceeded(let width, let height) = error else {
                        return XCTFail("Unexpected error: \(error)")
                    }
                    XCTAssertEqual(width, w)
                    XCTAssertEqual(height, h)
                    XCTAssertTrue(error.localizedDescription.contains("16383"), "The error must tell users the new limit")
                }
                let original = patternedPixels(w, h)
                let before = board.changeCount
                try pageSave(app, try XCTUnwrap(original.makeCGImage()), scale: 1.5, forceDialog: explicit != nil) { _ in
                    guard let explicit else { XCTFail("Quick save failed"); return nil }
                    return .init(url: out.appendingPathComponent("chosen." + explicit.fileExtension), format: explicit, smartPngCompression: false, quality: .balanced)
                }
                finishPendingSave(app)
                XCTAssertEqual(before + 1, board.changeCount)
                XCTAssertEqual(encodes, 1)
                let files = try FileManager.default.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)
                guard let format = expectedFormat else {
                    XCTAssertTrue(files.isEmpty, "Explicit WebP at \(dimensions) must leave no output or staging file")
                    XCTAssertEqual(errors, 1, dimensions)
                    app.saves.abandon(try XCTUnwrap(app.saves.failedIDs.first))
                    let workspace = try XCTUnwrap(preparedPNG).deletingLastPathComponent()
                    XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.path), "Abandonment must release the owned retry source")
                    continue
                }
                XCTAssertEqual(errors, 0, dimensions)
                // A successful delivery can reply while disposing of its private, hidden staging area.
                let outputs = files.filter { !$0.lastPathComponent.hasPrefix(".") }
                XCTAssertEqual(outputs.count, 1, dimensions)
                let file = try XCTUnwrap(outputs.first)
                XCTAssertEqual(file.pathExtension, format.fileExtension, dimensions)
                let source = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
                let type: UTType = format == .jpeg ? .jpeg : (format == .png ? .png : .webP)
                guard CGImageSourceGetType(source) as String? == type.identifier else {
                    XCTFail("Expected \(type.identifier) data at \(dimensions)")
                    continue
                }
                let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
                XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, w, dimensions)
                XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, h, dimensions)
                if format != .webp { XCTAssertEqual(properties[kCGImagePropertyDPIWidth] as? Double, 108) }
                if format != .jpeg {
                    try assertImageIOPixels(source, equalTo: original)
                }
            }
        }
    }

    func testOversizedWebPSaveAsReportsDimensionsBeforeDestinationErrors() throws {
        try withApp { app, _, dir in
            let folder = dir.appendingPathComponent("confirmed-folder", isDirectory: true)
            let parked = dir.appendingPathComponent("moved-folder", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let choice = OutputService.SavePanelSelection(url: folder.appendingPathComponent("capture.webp"),
                format: .webp, smartPngCompression: false, quality: .balanced)
            XCTAssertNotNil(choice.evidence)
            // The confirmed target is no longer accessible by the time the writer would run.
            try FileManager.default.moveItem(at: folder, to: parked)

            var reported: Error?
            app.saves.reportFailure = { _, error in reported = error }
            let image = try XCTUnwrap(pixels(16_384, 32).makeCGImage())
            var saveResult: OutputService.SaveResult?
            app.saves.save(image: image, scale: 1, config: app.config, forceDialog: true, choose: { _ in choice }) { saveResult = $0 }
            waitForSave(app)
            guard case .failed = try XCTUnwrap(saveResult) else { return XCTFail("Oversized WebP must fail") }
            guard case ImageEncodingError.webpDimensionsExceeded(let width, let height) = try XCTUnwrap(reported) else {
                return XCTFail("Expected the dimension error, not \(String(describing: reported))")
            }
            XCTAssertEqual(width, 16_384)
            XCTAssertEqual(height, 32)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: parked.path).isEmpty)
            app.saves.abandon(try XCTUnwrap(app.saves.failedIDs.first))
        }
    }

    func testWebPQuickSaveFallbackDoesNotQuantizePixelsWhenSmartPNGIsEnabled() throws {
        try withApp { app, board, dir in
            let original = patternedPixels(32, 16_384)
            let image = try XCTUnwrap(original.makeCGImage())
            let quantized = pixels(original.width, original.height)
            let optimizer = dir.appendingPathComponent("optimizer-replay")
            try ImageEncoder.writeOriginalPNG(try XCTUnwrap(quantized.makeCGImage()), scale: 2,
                                              to: optimizer.appendingPathExtension("png"))
            try """
            #!/bin/sh
            while [ "$#" -gt 1 ]; do
                case "$1" in
                    --output|--out) exec /bin/cp "$0.png" "$2" ;;
                esac
                shift
            done
            exit 1
            """.write(to: optimizer, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: optimizer.path)

            let supervisor = HelperSupervisor()
            let delivery = PNGFileDelivery(registry: dir.appendingPathComponent("owners"), supervisor: supervisor)
            delivery.helper = { _ in optimizer }
            app.saves.writeOriginal = OutputService.writeEncodedImage(using: delivery)
            var config = app.config
            config.askBeforeSave = false
            config.smartPngCompression = true
            let pasteboardVersion = board.changeCount

            // Normal PNG is the positive control: the same optimizer must change its pixels.
            for (preferred, expected) in [(ExportImageFormat.png, quantized), (.webp, original)] {
                config.lastSaveFormat = preferred
                var savedURL: URL?
                app.saves.save(image: image, scale: 2, config: config, forceDialog: false, choose: { _ in
                    XCTFail("Quick save should not show a panel")
                    return nil
                }) { result in
                    guard case .saved(let outcome) = result else { return XCTFail("Expected the file to save") }
                    savedURL = outcome.url
                }
                waitForSave(app)
                // Let XCTest own the timeout; a running optimizer must not be reported as idle.
                let settled = expectation(description: "Isolated file helpers are idle")
                supervisor.settleQuit(by: .distantFuture) { settled.fulfill() }
                wait(for: [settled], timeout: 10)
                let file = try XCTUnwrap(savedURL)
                XCTAssertEqual(file.pathExtension, "png")
                let source = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
                XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
                try assertImageIOPixels(source, equalTo: expected)
            }
            XCTAssertEqual(board.changeCount, pasteboardVersion, "Ordinary save must not write to the clipboard")
        }
    }

    private func patternedPixels(_ width: Int, _ height: Int) -> PixelBufferRGBA {
        var buffer = pixels(width, height)
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                buffer.rgba[offset] = UInt8(truncatingIfNeeded: x + 3 * y)
                buffer.rgba[offset + 1] = UInt8(truncatingIfNeeded: 7 * x + y)
                buffer.rgba[offset + 2] = UInt8(truncatingIfNeeded: x ^ y)
            }
        }
        return buffer
    }

    private func assertImageIOPixels(_ source: CGImageSource, equalTo expected: PixelBufferRGBA,
                                     file: StaticString = #filePath, line: UInt = #line) throws {
        let size = "\(expected.width)×\(expected.height)"
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil), size, file: file, line: line)
        XCTAssertTrue(PixelBufferRGBA(cgImage: decoded) == expected, "Unexpected pixels at \(size)", file: file, line: line)
    }
}

extension ClipboardActionTests {
    func testPanelReleasesPublicationAndOldSessionAcrossFallbackCancelAndNestedOutput() throws {
        try withApp { app, board, dir in
            let large: CGImage = try {
                let w = 1800, h = 5000
                var bytes = [UInt8](repeating: 0, count: w * h * 4)
                bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
                return try XCTUnwrap(PixelBufferRGBA(width: w, height: h, rgba: bytes).makeCGImage())
            }()
            let small = try XCTUnwrap(pixels(480, 320).makeCGImage())
            let input = dir.appendingPathComponent("quantizer-input.png")
            let compressed = dir.appendingPathComponent("quantizer-output.png")
            let quantizer = try XCTUnwrap(PngSmartCompressor.resolveHelperBinary(named: "pngquant"))
            try ImageEncoder.writeOriginalPNG(small, scale: 2, to: input)
            let prepare = Process()
            prepare.executableURL = quantizer
            prepare.arguments = PngSmartCompressor.quantizeArguments(speed: 11, quality: .visuallyLossless, input: input, output: compressed)
            try prepare.run()
            prepare.waitUntilExit()
            XCTAssertEqual(prepare.terminationStatus, 0)
            XCTAssertLessThan(try Data(contentsOf: compressed).count, try Data(contentsOf: input).count)
            for route in ["explicit", "preference", "fallback", "cancel"] {
                let quantize = route == "preference"
                app.longshotSaveIO.resolveQuantizer = { quantizer }
                let expected = dir.appendingPathComponent(UUID().uuidString)
                let target = dir.appendingPathComponent(UUID().uuidString + ".png")
                let unavailable = dir.appendingPathComponent("not-a-folder")
                try Data().write(to: unavailable)
                app.updateConfig {
                    $0.askBeforeSave = route == "preference"
                    $0.lastSaveDirectory = route == "fallback" ? unavailable.path : dir.path
                    $0.smartPngCompression = quantize; $0.compressClipboardPng = quantize; $0.lastSaveFormat = .png
                }
                var stage: URL?, encodes = 0
                weak var publishedObject: AnyObject?
                weak var previousSession: LongshotSessionController?
                var released: [String] = []
                app.longshotSaveIO.read = { url in
                    let data = try Data(contentsOf: url)
                    let p = UnsafeMutableRawPointer.allocate(byteCount: data.count, alignment: 16)
                    data.copyBytes(to: p.assumingMemoryBound(to: UInt8.self), count: data.count)
                    return Data(bytesNoCopy: p, count: data.count, deallocator: .custom { ptr, _ in
                        ptr.deallocate()
                        released.append(url.lastPathComponent)
                    })
                }
                app.longshotSaveIO.writeClipboard = { pasteboard, object in
                    publishedObject = object
                    // AppKit may itself retain the object passed to writeObjects until a later write.
                    // Give the real named board its own equal bytes so the weak probes measure
                    // only the producer's ownership, independently of the pasteboard client cache.
                    guard let source = object as? NSPasteboardItem, let data = source.data(forType: .png) else { return false }
                    let boardItem = NSPasteboardItem()
                    let copy = data.withUnsafeBytes { Data($0) }
                    return boardItem.setData(copy, forType: .png) && pasteboard.writeObjects([boardItem])
                }
                app.longshotSaveIO.encode = { image, scale, url in
                    encodes += 1; stage = url
                    try ImageEncoder.writeOriginalPNG(image, scale: scale, to: url)
                    try FileManager.default.copyItem(at: url, to: expected)
                }
                let baseline = board.changeCount
                let source = route == "explicit" ? large : small
                let choose: OutputService.ChooseSaveDestination = { _ in
                    XCTAssertNil(previousSession, "The input action stack must have unwound")
                    XCTAssertEqual(encodes, 1)
                    XCTAssertEqual(released.sorted(), quantize ? ["original.png", "quant.png"] : ["original.png"])
                    if quantize {
                        XCTAssertEqual(board.data(forType: .png), try? Data(contentsOf: compressed))
                    }
                    XCTAssertNil(publishedObject)
                    XCTAssertEqual(board.changeCount, baseline + 1)
                    if route == "explicit" {
                        XCTAssertGreaterThan(FileFingerprint(at: expected)?.size ?? 0, 20 * 1024 * 1024)
                        // A second page save must not replace A's private original.
                        var secondIO = LongshotSavePNG.IO()
                        secondIO.clipboardWorkspace = app.longshotSaveIO.clipboardWorkspace
                        secondIO.workspace = app.longshotSaveIO.workspace
                        secondIO.delivery = app.longshotSaveIO.delivery
                        app.longshotSaveIO = secondIO
                        app.updateConfig { $0.askBeforeSave = false; $0.lastSaveDirectory = dir.path }
                        do { try self.pageSave(app, small) { _ in XCTFail("B should quick save"); return nil } }
                        catch { XCTFail("Nested page save: \(error)") }
                        self.waitForNestedOriginal(app)
                    }
                    OutputService.copyStringToClipboard("C", to: board)
                    return route == "cancel" ? nil : .init(url: target, format: .png, smartPngCompression: false, quality: .balanced)
                }
                autoreleasepool {
                    let session = app.makeLongshotSession(screen: NSScreen.main!, viewportTopDown: .init(x: 0, y: 0, width: 32, height: 40),
                        initialCrop: pixels(32, 40), targetWindow: nil, forceAutoScroll: false, chooseSaveDestination: choose)
                    previousSession = session
                    app.registerLongshotSession(session)
                    session.onFinishSave?(source, 2, ["explicit", "cancel"].contains(route))
                }
                finishPendingSave(app)
                XCTAssertEqual(encodes, 1)
                XCTAssertEqual(board.string(forType: .string), "C")
                XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(stage).deletingLastPathComponent().path))
                if route == "cancel" { XCTAssertFalse(FileManager.default.fileExists(atPath: target.path)) }
                else { XCTAssertTrue(FileManager.default.contentsEqual(atPath: target.path, andPath: expected.path)) }
            }
        }
    }
}
