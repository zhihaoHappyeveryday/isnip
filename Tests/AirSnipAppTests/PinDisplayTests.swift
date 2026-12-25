import AppKit
import Carbon
import ImageIO
import XCTest
@testable import AirSnipCore
@testable import AirSnipApp

final class PinDisplayTests: XCTestCase {
    @MainActor
    func testReplacingAPinDuringSaveAsCancelsTheOldPanel() throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let app = fixture.app
        let image = try makeImage(width: 256, height: 192)
        let pin = try XCTUnwrap(app.pinManager.reservePin(cgImage: image, backingScale: 1,
                                                          preferredScreenOriginAppKit: nil, config: fixture.config))
        pin.show()
        let replacement = try makeImage(width: 288, height: 224)
        app.saves.writeOriginal = { _, _, _ in XCTFail("The old panel may not authorize a write") }
        let panel = expectation(description: "Save As offered the original, then the pin changed")
        app.saves.chooseDestination = { _ in
            XCTAssertTrue(pin.cgImage === image)
            pin.updateImage(replacement)
            panel.fulfill()
            return .init(url: fixture.directory.appendingPathComponent("stale.png"), format: .png,
                         smartPngCompression: false, quality: .balanced)
        }
        pin.savePin(forceDialog: true)
        wait(for: [panel], timeout: 3)
        XCTAssertFalse(app.saves.busy)
        XCTAssertTrue(pin.cgImage === replacement)
        XCTAssertTrue(pin.window.isVisible)
    }

    @MainActor
    func testEmptyDesktopBorderToggleUsesDefaultButHistoryKeepsItsBorder() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = PinManager(pasteboard: .withUniqueName(), historyConfigURL: root.appendingPathComponent("config.json")) { _ in root }
        defer { manager.pasteboard.releaseGlobally() }
        var config = AirSnipConfig()
        manager.getConfig = { config }
        manager.updateConfig = { update in update(&config) }
        for initial in [true, false] {
            config.pinBorder = initial
            for expected in [!initial, initial] {
                manager.toggleAllBorders()
                XCTAssertEqual(config.pinBorder, expected)
                let labels = toastTextFields(in: visibleToastWindow?.contentView).map(\.stringValue)
                XCTAssertTrue(labels.contains(expected ? L10n.tr("新贴图将显示边框", "New pins will show borders")
                                                      : L10n.tr("新贴图将隐藏边框", "New pins will hide borders")))
            }
            XCTAssertTrue(manager.createPin(cgImage: try makeImage(width: 80, height: 60), backingScale: 1,
                                            preferredScreenOriginAppKit: nil, config: config))
            XCTAssertEqual(manager.windows.first?.showBorder, initial)
            manager.toggleAllBorders()
            XCTAssertEqual(manager.windows.first?.showBorder, !initial)
            manager.closeAll()
            manager.toggleAllBorders()
            await withCheckedContinuation { done in manager.restoreLastClosedPin(config: config, completion: { done.resume() }) }
            XCTAssertEqual(manager.windows.first?.showBorder, !initial)
            manager.closeAll()
            await withCheckedContinuation { done in manager.finishHistoryWrites { done.resume() } }
        }
    }

    @MainActor
    func testNewPinUsesLatestBorderWhileConfigurationWritesAreQueued() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let manager = PinManager(pasteboard: board)
        var saved = AirSnipConfig()
        saved.pinBorder = true
        saved.pinHistoryLimit = 0
        manager.getConfig = { saved }
        var writes: [(inout AirSnipConfig) -> Void] = []
        manager.updateConfig = { writes.append($0) }
        let image = try makeImage(width: 48, height: 48)
        manager.toggleAllBorders()
        XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: saved))
        XCTAssertEqual(manager.windows.first?.showBorder, false)
        manager.closeAll()
        manager.toggleAllBorders()
        XCTAssertEqual(writes.count, 2)
        writes.removeFirst()(&saved)
        XCTAssertFalse(saved.pinBorder)
        XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: saved))
        XCTAssertEqual(manager.windows.first?.showBorder, true)
        writes.removeFirst()(&saved)
        XCTAssertTrue(saved.pinBorder)
        manager.closeAll()
    }

    @MainActor
    func testThinPinOnlyBrowsesOverItsImageWhenActuallyClipped() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let manager = PinManager(pasteboard: board)
        var config = AirSnipConfig()
        config.pinHistoryLimit = 0
        manager.getConfig = { config }
        let height = Int(try XCTUnwrap(NSScreen.main).visibleFrame.height) * 16
        let image = try makeImage(width: 1, height: height)
        XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 2, preferredScreenOriginAppKit: nil, config: config))
        defer { manager.closeAll() }
        let pin = try XCTUnwrap(manager.windows.first)
        let center = NSPoint(x: pin.window.frame.width / 2, y: pin.window.frame.height / 2)
        pin.adjustZoom(delta: 1, anchorInWindow: center)
        let before = pin.projectedImageFrame
        XCTAssertGreaterThan(before.height, pin.window.frame.height)
        try scrollPin(pin, by: -24, modifiers: .maskShift, inPadding: true)
        XCTAssertEqual(pin.projectedImageFrame, before)
        try scrollPin(pin, by: -24, modifiers: .maskShift)
        XCTAssertNotEqual(pin.projectedImageFrame, before)
    }

    func testFitDoesNotTreatOneUlpOfRoundoffAsScrollableContent() {
        let limit = NSSize(width: 1440, height: 1440)
        for base in [NSSize(width: 2062, height: 1), NSSize(width: 1, height: 2062)] {
            let viewport = PinViewport(baseSize: base, zoom: 1440.0 / 2062, limit: limit)
            XCTAssertFalse(viewport.isClipped)
            XCTAssertFalse(viewport.isClippedVertically)
        }
    }

    @MainActor
    func testThinPinsKeepUniformProjectionThroughLegacyRestoreZoomUpdateAndExport() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let manager = PinManager(pasteboard: board, historyConfigURL: root.appendingPathComponent("config.json")) { _ in root }
        var config = AirSnipConfig()
        config.lastSaveDirectory = root.path
        config.askBeforeSave = false
        // Exercise the actual lossless file export without starting a PNG helper
        // or registering any workspace in the user's cache.
        config.lastSaveFormat = .webp
        config.compressClipboardPng = false
        config.showCompletionToast = false
        manager.getConfig = { config }
        for (w, h) in [(1, 800), (800, 1)] {
            let image = try makeImage(width: w, height: h) { context in
                context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            let old = NSSize(width: max(32, CGFloat(w) / 2), height: max(32, CGFloat(h) / 2))
            let state = PinDisplayState(frame: NSRect(origin: .zero, size: old), baseSize: old, backingScale: 2,
                zoomScale: 0.2, preferredOpacity: 1, effectiveWindowOpacity: 1, showBorder: false, isClickThrough: false)
            manager.history.remember([PinSnapshot(image: image, originalText: nil, displayState: state)], historyRoot: root)
            await withCheckedContinuation { done in manager.restoreLastClosedPin(config: config, completion: { done.resume() }) }
            let pin = try XCTUnwrap(manager.windows.last)
            func checkGeometry() {
                let projected = pin.projectedImageFrame
                XCTAssertEqual(projected.width, CGFloat(w) / 2 * pin.zoomScale, accuracy: 1e-9)
                XCTAssertEqual(projected.height, CGFloat(h) / 2 * pin.zoomScale, accuracy: 1e-9)
                XCTAssertGreaterThanOrEqual(min(pin.window.frame.width, pin.window.frame.height), 32)
                XCTAssertTrue(projected.origin.x.isFinite && projected.origin.y.isFinite)
            }
            XCTAssertEqual(pin.zoomScale, 0.2)
            checkGeometry()
            for _ in 0..<2 { pin.adjustZoom(delta: 1, anchorInWindow: .zero); checkGeometry() }
            let before = pin.projectedImageFrame
            try scrollPin(pin, by: -24, modifiers: .maskShift, inPadding: true)
            XCTAssertEqual(pin.projectedImageFrame, before)
            pin.updateImage(image)
            checkGeometry()
            pin.copyToClipboard()
            let copied = try XCTUnwrap(OutputService.readImageFromClipboard(from: board)).cgImage
            manager.saves.writeOriginal = isolatedPNGWriter(registry: root.appendingPathComponent("owners"))
            pin.savePin()
            waitForSave(manager.saves)
            let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .first { $0.pathExtension == "webp" })
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
            for actual in [copied, try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))] {
                XCTAssertEqual(actual.width, w)
                XCTAssertEqual(actual.height, h)
                XCTAssertEqual(PixelBufferRGBA(cgImage: actual), PixelBufferRGBA(cgImage: image))
            }
            try FileManager.default.removeItem(at: file)
            manager.closeAll()
            await withCheckedContinuation { done in manager.finishHistoryWrites { done.resume() } }
        }
    }

    @MainActor
    func testRestoringAnOversizedHistoryPinStartsWithTheWholeImageOnScreen() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let visible = screen.visibleFrame
        let image = try makeImage(width: 1_622, height: 30_000)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("isnip-display-test-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pasteboard = NSPasteboard.withUniqueName()
        defer {
            pasteboard.releaseGlobally()
            try? FileManager.default.removeItem(at: directory)
        }

        let configURL = directory.appendingPathComponent("config.json")
        var config = AirSnipConfig()
        config.lastSaveDirectory = directory.path
        try config.save(to: configURL)
        let baseSize = NSSize(width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2)
        let oldSize = NSSize(width: baseSize.width * 0.85, height: baseSize.height * 0.85)
        let state = PinDisplayState(
            frame: NSRect(x: visible.midX - oldSize.width / 2, y: visible.midY - oldSize.height / 2,
                          width: oldSize.width, height: oldSize.height),
            baseSize: baseSize, backingScale: 2, zoomScale: 0.85,
            preferredOpacity: 0.8, effectiveWindowOpacity: 0.8, showBorder: true, isClickThrough: false
        )
        let history = ClosedPinHistory(configURL: configURL)
        history.remember([PinSnapshot(image: image, originalText: nil, displayState: state)],
                         historyRoot: OutputService.pinHistoryRootURL(for: config))
        await withCheckedContinuation { done in
            history.finishPendingWrites { done.resume() }
        }

        let app = AirSnipAppController(configURL: configURL, pinPasteboard: pasteboard)
        defer {
            app.pinManager.windows.forEach { $0.window.orderOut(nil) }
            app.settingsController = nil
        }
        for _ in 0..<2 {
            await withCheckedContinuation { done in
                app.triggerPinOrRestore(completion: { done.resume() })
            }
            weak var closedImage: CGImage?
            weak var closedWindow: NSWindow?
            try autoreleasepool {
                let pin = try XCTUnwrap(app.pinManager.windows.last)
                let frame = pin.window.frame
                XCTAssertTrue(visible.contains(frame))
                XCTAssertEqual(frame.height, visible.height, accuracy: 1)
                XCTAssertEqual(frame.width / frame.height, baseSize.width / baseSize.height, accuracy: 0.002)
                XCTAssertEqual(pin.cgImage.height, image.height)
                XCTAssertEqual(pin.opacity, 0.8, accuracy: 0.001)

                // The next restore must fit again even if the pin is closed while zoomed.
                pin.adjustZoom(delta: 1, anchorInWindow: NSPoint(x: frame.width / 2, y: frame.height / 2))
                closedImage = pin.cgImage
                closedWindow = pin.window
                app.pinManager.closeAll()
            }
            await withCheckedContinuation { done in
                app.pinManager.finishHistoryWrites { done.resume() }
            }
            XCTAssertNil(closedImage)
            XCTAssertNil(closedWindow)
        }
    }

    @MainActor
    func testZoomingATallPinKeepsTheWindowOnScreenAndReturnsToTheWholeImage() throws {
        _ = NSApplication.shared
        let visible = try XCTUnwrap(NSScreen.main?.visibleFrame)
        var config = AirSnipConfig()
        config.pinHistoryLimit = 0
        let manager = PinManager(pasteboard: .withUniqueName(), historyConfigURL: nil, historyLimit: 0) { _ in
            FileManager.default.temporaryDirectory
        }
        manager.getConfig = { config }
        defer {
            manager.closeAll()
            manager.pasteboard.releaseGlobally()
        }

        let image = try makeImage(width: 640, height: Int(visible.height * 2 / 0.195))
        XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 2, preferredScreenOriginAppKit: nil, config: config))
        let pin = try XCTUnwrap(manager.windows.last)
        let fitScale = pin.zoomScale
        XCTAssertLessThan(fitScale, 0.2)
        XCTAssertGreaterThan(fitScale, 0.19)

        func scroll(_ delta: CGFloat) -> Bool {
            let frame = pin.window.frame
            pin.adjustZoom(delta: delta, anchorInWindow: NSPoint(x: frame.width / 2, y: frame.height / 2))
            let bounded = visible.contains(pin.window.frame)
            XCTAssertTrue(bounded, "A zoomed pin must stay within the display's available area")
            return bounded
        }

        guard scroll(1) else { return }
        XCTAssertEqual(pin.zoomScale, 0.2)
        var reachedOriginalSize = false
        for _ in 0..<50 {
            guard scroll(1) else { return }
            reachedOriginalSize = reachedOriginalSize || pin.zoomScale == 1
        }
        XCTAssertTrue(reachedOriginalSize)
        XCTAssertEqual(pin.zoomScale, 4)
        for _ in 0..<50 where pin.zoomScale > 0.2 {
            guard scroll(-1) else { return }
        }
        XCTAssertEqual(pin.zoomScale, 0.2)
        guard scroll(-1) else { return }
        XCTAssertEqual(pin.zoomScale, fitScale, accuracy: 0.0001)
        XCTAssertEqual(pin.cgImage.height, image.height)
    }

    @MainActor
    func testBrowsingHintWaitsForTheCurrentToastAndDismissesAfterTheImageMoves() throws {
        _ = NSApplication.shared
        let clock = FeedbackTestClock()
        clock.installForToastDismissal(in: self)
        let screen = try XCTUnwrap(NSScreen.main)
        var config = AirSnipConfig()
        config.pinHistoryLimit = 0
        let manager = PinManager(pasteboard: .withUniqueName(), historyConfigURL: nil, historyLimit: 0) { _ in
            FileManager.default.temporaryDirectory
        }
        defer {
            manager.closeAll()
            manager.pasteboard.releaseGlobally()
        }
        let image = try makeImage(width: 320, height: Int(screen.visibleFrame.height * 2))
        XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: config))
        let pin = try XCTUnwrap(manager.windows.last)
        func zoomInAtTop() {
            let size = pin.window.frame.size
            pin.adjustZoom(delta: 1, anchorInWindow: NSPoint(x: size.width / 2, y: size.height))
        }
        let status = ToastHUD.show("Recognizing Text", kind: .information, duration: .infinity)
        defer { ToastHUD.dismiss(status) }
        let statusWindow = try XCTUnwrap(visibleToastWindow)
        zoomInAtTop()
        XCTAssertTrue(visibleToastWindow === statusWindow)

        ToastHUD.dismiss(status)
        zoomInAtTop()
        let hint = try XCTUnwrap(visibleToastWindow)
        XCTAssertEqual(hint.frame.maxY, screen.visibleFrame.maxY - 22, accuracy: 1)
        let labels = toastTextFields(in: hint.contentView).map(\.stringValue)
        XCTAssertTrue(labels.contains(L10n.tr("按住 ⇧ Shift 并滚动滚轮", "Hold ⇧ Shift and scroll")))
        XCTAssertEqual(clock.pendingDeadlines, [15])

        try scrollPin(pin, by: 24, modifiers: .maskShift)
        XCTAssertTrue(visibleToastWindow === hint)
        let origin = pin.projectedImageFrame.origin
        try scrollPin(pin, by: -24, modifiers: [.maskShift, .maskCommand])
        XCTAssertLessThan(pin.opacity, 1)
        XCTAssertEqual(pin.projectedImageFrame.origin, origin)
        XCTAssertTrue(visibleToastWindow === hint)

        try scrollPin(pin, by: -24, modifiers: .maskShift)
        XCTAssertGreaterThan(pin.projectedImageFrame.minY, origin.y)
        XCTAssertNil(visibleToastWindow)
        XCTAssertTrue(clock.pendingDeadlines.isEmpty)
        zoomInAtTop()
        XCTAssertNil(visibleToastWindow)
    }

    @MainActor
    func testAnnotatingTheBottomOfAZoomedPinEditsThatPartOfTheFullImage() throws {
        _ = NSApplication.shared
        let visible = try XCTUnwrap(NSScreen.main?.visibleFrame)
        let image = try makeImage(width: 640, height: Int(visible.height) * 6)
        var config = AirSnipConfig()
        config.pinHistoryLimit = 0
        let manager = PinManager(pasteboard: .withUniqueName(), historyConfigURL: nil, historyLimit: 0) { _ in
            FileManager.default.temporaryDirectory
        }
        manager.getConfig = { config }
        defer {
            manager.closeAll()
            manager.pasteboard.releaseGlobally()
        }
        XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 2, preferredScreenOriginAppKit: nil, config: config))
        let pin = try XCTUnwrap(manager.windows.last)
        for _ in 0..<30 where pin.zoomScale < 1 {
            let frame = pin.window.frame
            pin.adjustZoom(delta: 1, anchorInWindow: NSPoint(x: frame.width / 2, y: frame.height / 2))
        }
        XCTAssertEqual(pin.zoomScale, 1)
        let frame = pin.window.frame
        try scrollPin(pin, by: -Int32(image.height), modifiers: .maskShift)
        XCTAssertEqual(pin.window.frame, frame)
        XCTAssertEqual(pin.zoomScale, 1)
        XCTAssertEqual(pin.projectedImageFrame.minY, frame.minY)

        for coversDesktop in [true, false] {
            config.pinAnnotationCoversDesktop = coversDesktop
            let editor = CaptureSessionCoordinator(config: config, mode: .pinAnnotation(pin))
            editor.startPinAnnotation()
            defer { editor.cancelSession() }
            let output = try XCTUnwrap(editor.renderStandaloneAnnotatedOutputSample())
            guard output.width == image.width, output.height == image.height else {
                XCTFail("Annotation must retain all \(image.width) × \(image.height) pixels")
                continue
            }
            let pixels = try XCTUnwrap(PixelBufferRGBA(cgImage: output))
            let mark = pixels.pixel(x: 48, y: image.height - Int(pin.window.frame.height * 2) + 16)
            XCTAssertGreaterThan(mark.r, 240)
            XCTAssertLessThan(mark.g, 15)
        }
    }

    @MainActor
    func testTallSourceEditsNeverRequestAFullSourceRasterAndRetainOriginalResolution() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let manager = PinManager(pasteboard: board, historyConfigURL: nil, historyLimit: 0) { _ in FileManager.default.temporaryDirectory }
        var config = AirSnipConfig()
        config.pinHistoryLimit = 0
        manager.getConfig = { config }
        for width in [1200, 2880] {
            try autoreleasepool {
                let image = try makeImage(width: width, height: 30000)
                XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 2, preferredScreenOriginAppKit: nil, config: config))
                let pin = try XCTUnwrap(manager.windows.last)
                XCTAssertEqual(manager.history.ledger.bytes, 0)
                if width == 2880 {
                    XCTAssertFalse(manager.createPin(cgImage: image, backingScale: 2, preferredScreenOriginAppKit: nil, config: config))
                }
                for kind in ["windowed", "full", "standalone"] {
                    try autoreleasepool {
                        config.pinAnnotationCoversDesktop = kind == "full"
                        let mode: CaptureSessionCoordinator.SessionMode = kind == "standalone" ? .standaloneImageEdit(image, 2, screen) : .pinAnnotation(pin)
                        let editor = CaptureSessionCoordinator(config: config, mode: mode)
                        editor.readPixels = { _, request in
                            XCTFail("Unexpected source pixel read while rendering vector annotations: "+String(describing: request))
                            return nil
                        }
                        defer { editor.cancelSession() }
                        if kind == "standalone" { editor.startStandaloneImageEdit(cgImage: image, backingScale: 2, screen: screen) }
                        else { editor.startPinAnnotation() }
                        let output = try XCTUnwrap(editor.renderStandaloneAnnotatedOutputSample())
                        XCTAssertEqual(output.width, width)
                        XCTAssertEqual(output.height, 30000)
                    }
                }
                manager.closeAll()
                let processed = expectation(description: "Authority queue processed close at limit zero")
                manager.finishHistoryWrites { processed.fulfill() }
                wait(for: [processed], timeout: 3)
                XCTAssertEqual(manager.history.ledger.bytes, 0)
            }
        }
    }

    @MainActor
    func testOrdinaryVisiblePinsMayExceedTheHistoryWatermarkTogether() async throws {
        let board = NSPasteboard.withUniqueName()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: root) }
        let manager = PinManager(pasteboard: board, historyConfigURL: root.appendingPathComponent("config.json")) { _ in root }
        let config = AirSnipConfig()
        let entered = expectation(description: "writer owns the first asset")
        let release = DispatchSemaphore(value: 0)
        var first = true
        manager.history.beforeWrite = {
            if first { first = false; entered.fulfill(); _ = release.wait(timeout: .now() + 4) }
        }
        manager.history.canWrite = { _ in false }
        for width in [1200, 1201] {
            XCTAssertTrue(manager.createPin(cgImage: try makeImage(width: width, height: 30000), backingScale: 2,
                                            preferredScreenOriginAppKit: nil, config: config))
        }
        XCTAssertEqual(manager.count, 2)
        XCTAssertEqual(manager.history.ledger.bytes, 0)
        manager.closeAll()
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertGreaterThan(manager.history.ledger.bytes, PixelCost.budget)
        XCTAssertEqual(manager.count, 0)
        release.signal()
        await withCheckedContinuation { done in manager.finishHistoryWrites { done.resume() } }
        await withCheckedContinuation { done in manager.updateHistoryLimit(to: 0) { _ in done.resume() } }
        XCTAssertEqual(manager.history.ledger.bytes, 0)
    }

    @MainActor
    func testATallOriginalUsesWindowDraggingEvenWhenOnlyItsWidthIsClipped() throws {
        _ = NSApplication.shared
        let visible = try XCTUnwrap(NSScreen.main?.visibleFrame)
        var config = AirSnipConfig()
        config.pinHistoryLimit = 0
        let manager = PinManager(pasteboard: .withUniqueName(), historyConfigURL: nil, historyLimit: 0) { _ in
            FileManager.default.temporaryDirectory
        }
        defer {
            manager.closeAll()
            manager.pasteboard.releaseGlobally()
        }

        let image = try makeImage(width: Int(visible.width * 2), height: Int(visible.height * 1.2))
        XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: config))
        let pin = try XCTUnwrap(manager.windows.last)
        pin.adjustZoom(delta: 1, anchorInWindow: .zero)
        XCTAssertGreaterThan(pin.projectedImageFrame.width, pin.window.frame.width)
        XCTAssertEqual(pin.projectedImageFrame.height, pin.window.frame.height)
        let imageOffsetX = pin.projectedImageFrame.minX - pin.window.frame.minX
        try dragPinImage(pin, dx: -CGFloat(image.width), dy: 0)
        XCTAssertEqual(pin.projectedImageFrame.minX - pin.window.frame.minX, imageOffsetX)
    }

    @MainActor
    func testPanningAWidePinChangesWhatIsDrawnAndExportsTheWholeImage() throws {
        _ = NSApplication.shared
        let visible = try XCTUnwrap(NSScreen.main?.visibleFrame)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("isnip-display-test-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var config = AirSnipConfig()
        config.lastSaveDirectory = directory.path
        config.askBeforeSave = false
        config.lastSaveFormat = .png
        config.smartPngCompression = false
        config.showCompletionToast = false
        let manager = PinManager(pasteboard: .withUniqueName(), historyConfigURL: nil, historyLimit: 0) { _ in directory }
        manager.getConfig = { config }
        defer {
            manager.closeAll()
            manager.pasteboard.releaseGlobally()
            try? FileManager.default.removeItem(at: directory)
        }
        let width = Int(visible.width) * 2
        let image = try makeImage(width: width, height: 160) { context in
            context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
            context.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: 160))
        }
        OutputService.copyImageToClipboard(image, backingScale: 1, config: config, to: manager.pasteboard)
        let clipboard = try XCTUnwrap(OutputService.readImageFromClipboard(from: manager.pasteboard))
        XCTAssertTrue(manager.createPin(cgImage: clipboard.cgImage, backingScale: 1,
                                        preferredScreenOriginAppKit: nil, config: config))
        let pin = try XCTUnwrap(manager.windows.last)
        XCTAssertEqual(pin.window.frame.width, visible.width)
        XCTAssertEqual(pin.window.frame.height / pin.window.frame.width, 160.0 / CGFloat(width), accuracy: 0.002)
        for _ in 0..<30 where pin.zoomScale < 1 {
            let frame = pin.window.frame
            pin.adjustZoom(delta: 1, anchorInWindow: NSPoint(x: frame.width / 2, y: frame.height / 2))
        }
        let zoomedFrame = pin.window.frame
        try dragPinImage(pin, dx: CGFloat(width), dy: 0)
        let left = try centerColor(of: pin)
        try dragPinImage(pin, dx: -CGFloat(width), dy: 0)
        let right = try centerColor(of: pin)
        XCTAssertEqual(pin.window.frame, zoomedFrame)
        XCTAssertEqual(left.redComponent, left.blueComponent, accuracy: 0.02)
        XCTAssertGreaterThan(right.blueComponent - right.redComponent, 0.65)

        pin.copyToClipboard()
        let copied = try XCTUnwrap(OutputService.readImageFromClipboard(from: manager.pasteboard)).cgImage
        manager.saves.writeOriginal = isolatedPNGWriter(registry: directory.appendingPathComponent("owners"))
        pin.savePin()
        waitForSave(manager.saves)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let savedURL = try XCTUnwrap(files.first { $0.pathExtension == "png" })
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(savedURL as CFURL, nil))
        let saved = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        for exported in [copied, saved] {
            XCTAssertEqual(exported.width, image.width)
            XCTAssertEqual(exported.height, image.height)
            let pixels = try XCTUnwrap(PixelBufferRGBA(cgImage: exported))
            XCTAssertLessThan(pixels.pixel(x: width / 4, y: 80).b, 160)
            XCTAssertGreaterThan(pixels.pixel(x: width * 3 / 4, y: 80).b, 240)
        }

        for _ in 0..<50 {
            pin.adjustZoom(delta: -1, anchorInWindow: .zero)
        }
        XCTAssertEqual(pin.zoomScale, 0.2)
    }

    @MainActor
    func testActivePinUsesLayerBackedGPUCompositingAndIsolatedBadgeSublayer() throws {
        _ = NSApplication.shared
        var config = AirSnipConfig()
        config.pinHistoryLimit = 0
        config.pinBorder = true
        let manager = PinManager(pasteboard: .withUniqueName(), historyConfigURL: nil, historyLimit: 0) { _ in
            FileManager.default.temporaryDirectory
        }
        manager.getConfig = { config }
        defer {
            manager.closeAll()
            manager.pasteboard.releaseGlobally()
        }

        let image = try makeImage(width: 400, height: 300) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.7, blue: 0.2, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        }
        XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 2, preferredScreenOriginAppKit: nil, config: config))
        let pin = try XCTUnwrap(manager.windows.last)
        let view = try XCTUnwrap(pin.window.contentView)
        pin.window.display()

        XCTAssertTrue(view.wantsUpdateLayer)
        XCTAssertTrue(view.wantsLayer)
        let rootLayer = try XCTUnwrap(view.layer)
        XCTAssertNil(rootLayer.contents, "Root layer must not allocate a full-window CPU backing store")

        let layers = allLayers(under: rootLayer)
        let imageLayer = try XCTUnwrap(layers.first { ($0.contents as AnyObject?) === image })
        XCTAssertEqual(imageLayer.minificationFilter, .trilinear)

        pin.setShowBorder(false)
        pin.window.display()
        XCTAssertTrue((imageLayer.contents as AnyObject?) === image)

        let center = NSPoint(x: view.bounds.midX, y: view.bounds.midY)
        pin.adjustZoom(delta: 1, anchorInWindow: center)
        pin.window.display()
        let badgeLayers = allLayers(under: rootLayer).filter {
            $0 !== imageLayer && !$0.isHidden && $0.contents != nil
        }
        XCTAssertEqual(badgeLayers.count, 1, "Zoom badge should render in its own tiny sublayer")
        let badge = try XCTUnwrap(badgeLayers.first)
        XCTAssertLessThan(badge.bounds.width, view.bounds.width)
        XCTAssertLessThan(badge.bounds.height, view.bounds.height)
    }

    @MainActor
    func testNormalSizedTallPinScrollsTopToBottomViaContentsRectAndOversizedExtendedRGBRendersVisible() throws {
        _ = NSApplication.shared
        var config = AirSnipConfig()
        config.pinHistoryLimit = 0
        let manager = PinManager(pasteboard: .withUniqueName(), historyConfigURL: nil, historyLimit: 0) { _ in
            FileManager.default.temporaryDirectory
        }
        manager.getConfig = { config }
        defer {
            manager.closeAll()
            manager.pasteboard.releaseGlobally()
        }

        // 1. Normal-sized tall image (<= 16,384 px): vertical browsing uses bottom-left CALayer.contentsRect directly.
        let normalHeight = 4_000
        let tallNormal = try makeImage(width: 200, height: normalHeight) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 1_200)) // Bottom = BLUE
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: normalHeight - 1_200, width: 200, height: 1_200)) // Top = RED
        }
        XCTAssertTrue(manager.createPin(cgImage: tallNormal, backingScale: 1, preferredScreenOriginAppKit: nil, config: config))
        let normalPin = try XCTUnwrap(manager.windows.last)
        for _ in 0..<30 where normalPin.zoomScale < 1 {
            let f = normalPin.window.frame
            normalPin.adjustZoom(delta: 1, anchorInWindow: NSPoint(x: f.width / 2, y: f.height))
        }
        XCTAssertEqual(normalPin.zoomScale, 1)
        try scrollPin(normalPin, by: 10_000, modifiers: .maskShift)
        let topColor = try centerColor(of: normalPin)
        XCTAssertGreaterThan(topColor.redComponent - topColor.blueComponent, 0.5)
        try scrollPin(normalPin, by: -10_000, modifiers: .maskShift)
        let bottomColor = try centerColor(of: normalPin)
        XCTAssertGreaterThan(bottomColor.blueComponent - bottomColor.redComponent, 0.5)
        normalPin.closeSelf()

        // 2. Oversized (> 16,384 px) extendedLinearSRGB pin must not render blank in fit-to-window fallback.
        let extSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let flags = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let extCtx = try XCTUnwrap(CGContext(
            data: nil, width: 64, height: 20_000, bitsPerComponent: 32, bytesPerRow: 0,
            space: extSpace, bitmapInfo: flags
        ))
        extCtx.setFillColor(try XCTUnwrap(CGColor(colorSpace: extSpace, components: [0.0, 0.9, 0.1, 1.0])))
        extCtx.fill(CGRect(x: 0, y: 0, width: 64, height: 20_000))
        let extImage = try XCTUnwrap(extCtx.makeImage())
        XCTAssertTrue(manager.createPin(cgImage: extImage, backingScale: 2, preferredScreenOriginAppKit: nil, config: config))
        let extPin = try XCTUnwrap(manager.windows.last)
        let extColor = try centerColor(of: extPin)
        XCTAssertGreaterThan(extColor.alphaComponent, 0.9, "Extended-range oversized pin must not render blank")
        XCTAssertGreaterThan(extColor.greenComponent - extColor.redComponent, 0.4)
    }

    @MainActor
    func testOversizedPinBeyondGPUTextureLimitDisplaysAndBrowsesTopToBottomWithoutInversion() throws {
        _ = NSApplication.shared
        var config = AirSnipConfig()
        config.pinHistoryLimit = 0
        let manager = PinManager(pasteboard: .withUniqueName(), historyConfigURL: nil, historyLimit: 0) { _ in
            FileManager.default.temporaryDirectory
        }
        manager.getConfig = { config }
        defer {
            manager.closeAll()
            manager.pasteboard.releaseGlobally()
        }

        let height = 20_000
        let image = try makeImage(width: 120, height: height) { ctx in
            // Bottom band (y=0..<3000 in CGContext) = BLUE
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 3_000))
            // Top band (y=17000..<20000 in CGContext) = RED
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: height - 3_000, width: 120, height: 3_000))
        }
        XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 2, preferredScreenOriginAppKit: nil, config: config))
        let pin = try XCTUnwrap(manager.windows.last)
        let view = try XCTUnwrap(pin.window.contentView)
        pin.window.display()

        func assertBoundTexturesWithinLimit() throws {
            let root = try XCTUnwrap(view.layer)
            let imageContents = allLayers(under: root).compactMap { layer -> CGImage? in
                guard let contents = layer.contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return nil }
                return (contents as! CGImage)
            }
            XCTAssertFalse(imageContents.isEmpty)
            for tex in imageContents {
                XCTAssertLessThanOrEqual(tex.width, 16_384)
                XCTAssertLessThanOrEqual(tex.height, 16_384)
            }
        }

        // 1. Fit-to-window (all 20,000 px visible): must stay within GPU texture limit and keep top=red, bottom=blue
        try assertBoundTexturesWithinLimit()
        let fittedBitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: fittedBitmap)
        let topFitted = try XCTUnwrap(fittedBitmap.colorAt(x: fittedBitmap.pixelsWide / 2, y: max(1, fittedBitmap.pixelsHigh / 20))?.usingColorSpace(.deviceRGB))
        let bottomFitted = try XCTUnwrap(fittedBitmap.colorAt(x: fittedBitmap.pixelsWide / 2, y: fittedBitmap.pixelsHigh - max(2, fittedBitmap.pixelsHigh / 20))?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(topFitted.redComponent - topFitted.blueComponent, 0.5)
        XCTAssertGreaterThan(bottomFitted.blueComponent - bottomFitted.redComponent, 0.5)

        // 2. Zoom to 100% and scroll to top: top band must be RED and texture within limit
        for _ in 0..<30 where pin.zoomScale < 1 {
            let frame = pin.window.frame
            pin.adjustZoom(delta: 1, anchorInWindow: NSPoint(x: frame.width / 2, y: frame.height))
        }
        XCTAssertEqual(pin.zoomScale, 1)
        try scrollPin(pin, by: 30_000, modifiers: .maskShift)
        pin.window.display()
        try assertBoundTexturesWithinLimit()
        let topZoomed = try centerColor(of: pin)
        XCTAssertGreaterThan(topZoomed.redComponent - topZoomed.blueComponent, 0.5)

        // 3. Scroll down to bottom: bottom band must be BLUE and texture within limit
        try scrollPin(pin, by: -30_000, modifiers: .maskShift)
        pin.window.display()
        try assertBoundTexturesWithinLimit()
        let bottomZoomed = try centerColor(of: pin)
        XCTAssertGreaterThan(bottomZoomed.blueComponent - bottomZoomed.redComponent, 0.5)
    }

    @MainActor
    func testHiddenColdPinSpillClearsSublayerContentsAndRestoresVisually() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isnip-cold-layer-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var config = AirSnipConfig()
        config.pinHistoryLimit = 0
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let manager = PinManager(pasteboard: board, historyConfigURL: root.appendingPathComponent("config.json"), historyLimit: 0) { _ in root }
        manager.getConfig = { config }
        defer { manager.closeAll() }

        let image = try makeImage(width: 240, height: 180) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.0, green: 0.5, blue: 1.0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 240, height: 180))
        }
        XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: config))
        let pin = try XCTUnwrap(manager.windows.last)
        let oldView = try XCTUnwrap(pin.window.contentView)
        pin.adjustZoom(delta: 1, anchorInWindow: NSPoint(x: oldView.bounds.midX, y: oldView.bounds.midY))
        pin.window.display()
        let oldRoot = try XCTUnwrap(oldView.layer)
        XCTAssertTrue(allLayers(under: oldRoot).contains { $0.contents != nil })

        manager.changeVisibility(.hideAll)
        await withCheckedContinuation { done in
            manager.annotationCompressionQueue.async { DispatchQueue.main.async { done.resume() } }
        }
        // Drain main queue callback from coldStore.write
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(pin.window.contentView)
        XCTAssertTrue(allLayers(under: oldRoot).allSatisfy { $0.contents == nil },
                      "Detached pin sublayers must not retain image or badge contents during cold spill")

        manager.changeVisibility(.showAll)
        for _ in 0..<40 where !pin.window.isVisible {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(pin.window.isVisible)
        let restoredColor = try centerColor(of: pin)
        XCTAssertGreaterThan(restoredColor.blueComponent - restoredColor.redComponent, 0.5)
    }

    private func allLayers(under layer: CALayer) -> [CALayer] {
        [layer] + (layer.sublayers ?? []).flatMap(allLayers(under:))
    }

    @MainActor
    func testBenchmarkSixActive4KPinsMemoryFootprint() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ISNIP_RUN_MEMORY_BENCH"] == "1",
                          "Opt-in Release 6x4K active pin memory benchmark")
        _ = NSApplication.shared
        func footprintMB() -> (fp: Double, peak: Double) {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            guard kr == KERN_SUCCESS else { return (-1, -1) }
            return (Double(info.phys_footprint) / 1_048_576.0, Double(info.ledger_phys_footprint_peak) / 1_048_576.0)
        }
        func makeNoisy4K(seed: UInt64) throws -> CGImage {
            let w = 3840, h = 2160
            var bytes = [UInt8](repeating: 255, count: w * h * 4)
            var s = seed &+ 0x9e3779b97f4a7c15
            bytes.withUnsafeMutableBufferPointer { buf in
                let p = buf.baseAddress!
                for i in stride(from: 0, to: w * h * 4, by: 4) {
                    s ^= s &<< 13; s ^= s &>> 7; s ^= s &<< 17
                    p[i] = UInt8(truncatingIfNeeded: s)
                    p[i + 1] = UInt8(truncatingIfNeeded: s >> 8)
                    p[i + 2] = UInt8(truncatingIfNeeded: s >> 16)
                    p[i + 3] = 255
                }
            }
            let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
            return try XCTUnwrap(CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
            ))
        }
        var config = AirSnipConfig()
        config.pinHistoryLimit = 0
        config.pinMaxCount = 12
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let manager = PinManager(pasteboard: board, historyConfigURL: nil, historyLimit: 0) { _ in
            FileManager.default.temporaryDirectory
        }
        manager.getConfig = { config }
        defer { manager.closeAll() }

        let before = footprintMB()
        for i in 0..<6 {
            try autoreleasepool {
                let img = try makeNoisy4K(seed: UInt64(900 + i))
                XCTAssertTrue(manager.createPin(cgImage: img, backingScale: 2, preferredScreenOriginAppKit: nil, config: config))
                let pin = try XCTUnwrap(manager.windows.last)
                pin.window.display()
                CATransaction.flush()
                _ = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(pin.window.windowNumber))
            }
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        let during = footprintMB()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/footprint")
        proc.arguments = ["\(getpid())"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        try? proc.run(); proc.waitUntilExit()
        let report = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        print(String(format: "[BENCH-PIN-6x4K] before=%.1f MB during=%.1f MB peak=%.1f MB delta=+%.1f MB",
                     before.fp, during.fp, during.peak, during.fp - before.fp))
        for line in report.split(separator: "\n") where line.contains("Malloc Large") || line.contains("CoreAnimation") || line.contains("IOSurface") || line.contains("CG Image") || line.contains("Owned physical") {
            print("[BENCH-PIN-6x4K] " + line)
        }
        XCTAssertLessThan(during.fp, 240.0, "6x4K active pins should avoid duplicate CPU window backing buffers")
    }

    @MainActor
    private func dragPinImage(_ pin: PinWindowController, dx: CGFloat, dy: CGFloat) throws {
        let view = try XCTUnwrap(pin.window.contentView)
        let start = NSPoint(x: view.bounds.midX, y: view.bounds.midY)
        let end = NSPoint(x: start.x + dx, y: start.y + dy)
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: pin.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        view.mouseDown(with: try event(.leftMouseDown, at: start))
        view.mouseDragged(with: try event(.leftMouseDragged, at: end))
        view.mouseUp(with: try event(.leftMouseUp, at: end))
    }

    @MainActor
    private func centerColor(of pin: PinWindowController) throws -> NSColor {
        let view = try XCTUnwrap(pin.window.contentView)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)
        return try XCTUnwrap(color?.usingColorSpace(.deviceRGB))
    }

    private func makeImage(width: Int, height: Int, draw: (CGContext) -> Void = { _ in }) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 0.45, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        draw(context)
        return try XCTUnwrap(context.makeImage())
    }
}

@MainActor
func pressPinKey(_ pin: PinWindowController, _ code: Int, _ characters: String,
                 modifiers: NSEvent.ModifierFlags = []) throws {
    let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: pin.window.windowNumber, context: nil,
                                              characters: characters, charactersIgnoringModifiers: characters,
                                              isARepeat: false, keyCode: UInt16(code)))
    try XCTUnwrap(pin.window.contentView).keyDown(with: event)
}

@MainActor
func scrollPin(_ pin: PinWindowController, by points: Int32, modifiers: CGEventFlags,
               inPadding: Bool = false) throws {
    let view = try XCTUnwrap(pin.window.contentView)
    let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                     wheel1: points, wheel2: 0, wheel3: 0))
    event.flags = modifiers
    let point = inPadding ? NSPoint(x: 1, y: 1) : NSPoint(x: view.bounds.midX, y: view.bounds.midY)
    // CGEvent locations are global and top-down. Make this a real in-window scroll.
    let screenPoint = pin.window.convertPoint(toScreen: point)
    event.location = CGPoint(x: screenPoint.x, y: try XCTUnwrap(NSScreen.screens.first).frame.maxY - screenPoint.y)
    let wheel = try XCTUnwrap(NSEvent(cgEvent: event))
    view.scrollWheel(with: wheel)
}
