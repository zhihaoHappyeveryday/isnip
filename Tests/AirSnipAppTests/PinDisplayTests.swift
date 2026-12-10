import AppKit
import Carbon
import ImageIO
import XCTest
@testable import AirSnipCore
@testable import AirSnipApp

final class PinDisplayTests: XCTestCase {
    @MainActor
    func testShrunkenPinSpillsAtTheBackingPixelLimitWithoutChangingItsPaintOrWindow() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let manager = fixture.app.pinManager
        let idle = PinIdleClock()
        fixture.enableShrunkenSpill(schedulingWith: idle.schedule)
        let image = try makeImage(width: 256, height: 192) { context in
            context.clear(CGRect(x: 0, y: 0, width: 256, height: 192))
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.5)
            context.fill(CGRect(x: 13, y: 5, width: 135, height: 118))
            context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
            context.fill(CGRect(x: 87, y: 69, width: 155, height: 104))
        }
        let pin = try openShrunkenPin(image, in: fixture)
        let view = try XCTUnwrap(pin.window.contentView)
        XCTAssertEqual(view.convertToBacking(view.bounds).size, CGSize(width: 128, height: 96))
        pin.adjustOpacity(delta: -1)
        pin.setClickThrough(true)
        let frame = pin.window.frame
        let number = pin.window.windowNumber
        let key = NSApp.keyWindow
        let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let alpha = pin.window.alphaValue
        let hot = try paint(of: pin)

        idle.advance(by: 2_499)
        await fixture.drainPinWriter()
        XCTAssertTrue(pin.cgImage === image)
        XCTAssertTrue(fixture.coldPinFiles().isEmpty)
        idle.advance(by: 1)
        await fixture.drainPinWriter()

        let spillURL = try XCTUnwrap(pin.originalLease?.raster.url)
        XCTAssertTrue(pin.window.isVisible)
        XCTAssertEqual(pin.window.frame, frame)
        XCTAssertEqual(pin.window.windowNumber, number)
        XCTAssertTrue(pin.window.contentView === view)
        XCTAssertTrue(NSApp.keyWindow === key)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, foreground)
        XCTAssertTrue(pin.window.ignoresMouseEvents)
        XCTAssertEqual(pin.window.alphaValue, alpha)
        XCTAssertTrue(try paint(of: pin) == hot, "Changing the drawable must not change a single pixel")
        let borrowedImage = pin.cgImage
        XCTAssertFalse(borrowedImage === image)
        XCTAssertEqual(borrowedImage.width, image.width)
        XCTAssertEqual(borrowedImage.height, image.height)
        XCTAssertEqual(borrowedImage.colorSpace, image.colorSpace)

        manager.changeVisibility(.hideAll)
        await fixture.drainPinWriter()
        XCTAssertEqual(fixture.coldPinFiles().map(\.lastPathComponent), [spillURL.lastPathComponent],
                       "Hide reuses the already verified file")
        try await fixture.showHiddenPin(pin)
        XCTAssertEqual(pin.window.windowNumber, number)
        XCTAssertEqual(pin.window.frame, frame)
        pin.closeSelf()
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillURL.path), "The escaped image still owns the lease")
        XCTAssertEqual(PixelBufferRGBA(cgImage: borrowedImage), PixelBufferRGBA(cgImage: image))
    }

    @MainActor
    func testShrunkenPinWaitsForReleaseLastWheelAndNewBackingProperties() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let idle = PinIdleClock()
        fixture.enableShrunkenSpill(schedulingWith: idle.schedule)
        let image = try makeImage(width: 256, height: 192)
        let pin = try openShrunkenPin(image, in: fixture)
        let view = try XCTUnwrap(pin.window.contentView)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: 8, y: 8), modifierFlags: [],
                                             timestamp: 0, windowNumber: pin.window.windowNumber, context: nil,
                                             eventNumber: 0, clickCount: 1, pressure: 1))
        }

        view.mouseDown(with: try mouse(.leftMouseDown))
        idle.advance(by: 7_500)
        await fixture.drainPinWriter()
        XCTAssertTrue(fixture.coldPinFiles().isEmpty)
        view.mouseUp(with: try mouse(.leftMouseUp))
        idle.advance(by: 2_499)
        // Modifier-wheel changes opacity, not eligibility.
        try scrollPin(pin, by: -1, modifiers: .maskControl)
        idle.advance(by: 2_499)
        try scrollPin(pin, by: -1, modifiers: .maskControl, phase: 1)
        idle.advance(by: 3_000)
        try scrollPin(pin, by: 0, modifiers: .maskControl, phase: 4)
        try scrollPin(pin, by: -1, modifiers: .maskControl, momentum: 1)
        idle.advance(by: 3_000)
        await fixture.drainPinWriter()
        XCTAssertTrue(fixture.coldPinFiles().isEmpty)
        try scrollPin(pin, by: 0, modifiers: .maskControl, momentum: 3)
        idle.advance(by: 2_499)
        pin.windowDidChangeBackingProperties(Notification(name: NSWindow.didChangeBackingPropertiesNotification))
        idle.advance(by: 2_499)
        await fixture.drainPinWriter()
        XCTAssertTrue(pin.cgImage === image)
        idle.advance(by: 1)
        await fixture.drainPinWriter()
        XCTAssertNotNil(pin.originalLease)
    }

    @MainActor
    func testColdShortcutPublishesOneVersionDuringWarmupAndNeverReplacesNewerClipboardContent() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let app = fixture.app
        let board = fixture.board
        let idle = PinIdleClock()
        fixture.enableShrunkenSpill(schedulingWith: idle.schedule)
        let firstImage = try makeImage(width: 256, height: 192)
        let secondImage = try makeImage(width: 288, height: 224) {
            $0.setFillColor(CGColor(red: 0.2, green: 0.8, blue: 0.4, alpha: 1))
            $0.fill(CGRect(x: 12, y: 24, width: 150, height: 120))
        }
        let first = try openShrunkenPin(firstImage, in: fixture)
        let text = "  first row\nsecond row   \n"
        let second = try openShrunkenPin(secondImage, in: fixture, originalText: text)
        idle.advance(by: 2_500)
        await fixture.drainPinWriter()
        let firstFile = try XCTUnwrap(first.originalLease?.raster)
        let secondFile = try XCTUnwrap(second.originalLease?.raster)

        let version = board.changeCount
        app.pinManager.coldStore.readQueue.suspend()
        do {
            defer { app.pinManager.coldStore.readQueue.resume() }
            try scrollPin(first, by: 1, modifiers: [])
            try pressPinKey(first, kVK_ANSI_C, "c", modifiers: .command)
            XCTAssertEqual(board.changeCount, version + 1)
            XCTAssertEqual(app.deferredClipboard.borrow(from: board)?.source.width, firstImage.width)
            XCTAssertTrue(first.originalLease?.raster === firstFile, "Copy must not await the blocked warmup")
            try pressPinKey(second, kVK_ANSI_C, "c", modifiers: .command)
            XCTAssertEqual(board.changeCount, version + 2)
            let source = try XCTUnwrap(app.deferredClipboard.borrow(from: board)?.source)
            XCTAssertTrue(source.isCold)
            XCTAssertEqual(source.width, secondImage.width)
            XCTAssertEqual(source.height, secondImage.height)
            XCTAssertEqual(source.scale, second.backingScale)
            XCTAssertTrue(second.originalLease?.raster === secondFile, "Copy does not warm a cold window")
        }
        let copied = try XCTUnwrap(OutputService.readImageFromClipboard(from: board)).cgImage
        XCTAssertEqual(PixelBufferRGBA(cgImage: copied), PixelBufferRGBA(cgImage: secondImage))

        let external = NSPasteboard(name: board.name)
        external.clearContents()
        external.setString("external", forType: .string)
        let externalVersion = board.changeCount
        await fixture.drainPinReader()
        XCTAssertNil(app.deferredClipboard.borrow(from: board))
        XCTAssertEqual(board.changeCount, externalVersion)
        XCTAssertEqual(board.string(forType: .string), "external")

        let moved = fixture.directory.appendingPathComponent("copy-retry.png")
        try FileManager.default.moveItem(at: secondFile.url, to: moved)
        try pressPinKey(second, kVK_ANSI_C, "c", modifiers: .command)
        XCTAssertEqual(board.changeCount, externalVersion, "Failed admission must not replace the external copy")
        XCTAssertTrue(second.originalLease?.raster === secondFile)
        try FileManager.default.moveItem(at: moved, to: secondFile.url)
        try pressPinKey(second, kVK_ANSI_C, "C", modifiers: [.command, .shift])
        XCTAssertEqual(board.string(forType: .string), text)
        XCTAssertTrue(second.originalLease?.raster === secondFile)
    }

    @MainActor
    func testColdSaveAndOCRShareTheOriginalAndFileSaveUsesTheExistingWriter() async throws {
        let fixture = try PinAnnotationFixture { $0.smartPngCompression = true }
        let app = fixture.app
        defer {
            app.ocrBubbleManager.dismiss()
            fixture.cleanUp()
        }
        let manager = app.pinManager
        let idle = PinIdleClock()
        fixture.enableShrunkenSpill(schedulingWith: idle.schedule)
        let image = try makeImage(width: 256, height: 192) {
            $0.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 0.5))
            $0.fill(CGRect(x: 12, y: 14, width: 120, height: 48))
        }
        let pin = try openShrunkenPin(image, in: fixture)
        idle.advance(by: 2_500)
        await fixture.drainPinWriter()
        XCTAssertNotNil(pin.originalLease)
        let number = pin.window.windowNumber
        let output = fixture.directory.appendingPathComponent("original.png")
        let write = isolatedPNGWriter(registry: fixture.directory.appendingPathComponent("owners"))
        var writes = 0, panels = 0
        app.saves.chooseDestination = { _ in
            panels += 1
            return .init(url: output, format: .png, smartPngCompression: true, quality: .balanced)
        }
        app.saves.writeOriginal = { request, optimized, reply in
            writes += 1
            XCTAssertTrue(request.image === pin.cgImage)
            XCTAssertEqual(request.scale, pin.backingScale)
            XCTAssertTrue(request.smartPngCompression)
            write(request, optimized, reply)
        }

        manager.coldStore.readQueue.suspend()
        do {
            defer { manager.coldStore.readQueue.resume() }
            try scrollPin(pin, by: 1, modifiers: [])
            try pressPinKey(pin, kVK_ANSI_T, "t")
            try pressPinKey(pin, kVK_ANSI_S, "S", modifiers: [.command, .shift])
            try pressPinKey(pin, kVK_ANSI_S, "s", modifiers: .command)
            pin.windowDidChangeBackingProperties(Notification(name: NSWindow.didChangeBackingPropertiesNotification))
            XCTAssertNil(app.ocrBubbleManager.sourceImage)
            XCTAssertEqual(panels, 0, "No panel or file I/O while the original read is blocked")
        }
        let frame = pin.window.frame
        await fixture.drainPinReader()
        waitForSave(app.saves)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(panels, 1)
        XCTAssertTrue(app.ocrBubbleManager.sourceImage === pin.cgImage)
        XCTAssertNil(pin.originalLease)
        XCTAssertEqual(pin.window.frame, frame)
        XCTAssertEqual(pin.window.windowNumber, number)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        let saved = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(PixelBufferRGBA(cgImage: saved), PixelBufferRGBA(cgImage: image))
        XCTAssertEqual(try XCTUnwrap(PNGGeometry(source: source)).dpiX,
                       ImageEncoder.dpiForBackingScale(pin.backingScale), accuracy: 0.02)
    }

    @MainActor
    func testReplacingAPinDuringItsColdSavePanelCancelsTheOldPanelAndQueuedOCR() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let app = fixture.app
        let idle = PinIdleClock()
        fixture.enableShrunkenSpill(schedulingWith: idle.schedule)
        let pin = try openShrunkenPin(makeImage(width: 256, height: 192), in: fixture)
        let replacement = try makeImage(width: 288, height: 224)
        idle.advance(by: 2_500)
        await fixture.drainPinWriter()
        XCTAssertNotNil(pin.originalLease)
        app.pinManager.onRequestOCRPin = { _ in XCTFail("A queued OCR must not read the replacement") }
        app.saves.writeOriginal = { _, _, _ in XCTFail("The old panel may not authorize a write") }
        let panel = expectation(description: "Save As offered the original, then the pin changed")
        app.saves.chooseDestination = { _ in
            XCTAssertEqual(pin.cgImage.width, 256)
            pin.updateImage(replacement)
            panel.fulfill()
            return .init(url: fixture.directory.appendingPathComponent("stale.png"), format: .png,
                         smartPngCompression: false, quality: .balanced)
        }
        pin.savePin(forceDialog: true)
        pin.requestOCR()
        await fixture.drainPinReader()
        await fulfillment(of: [panel], timeout: 3)
        XCTAssertFalse(app.saves.busy)
        XCTAssertTrue(pin.cgImage === replacement)
        XCTAssertTrue(pin.window.isVisible)
    }

    @MainActor
    func testShrunkenPinRejectsLateWritesAndBridgesFailedWarmupUntilRetry() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let manager = fixture.app.pinManager
        let idle = PinIdleClock()
        fixture.enableShrunkenSpill(schedulingWith: idle.schedule)
        let image = try makeImage(width: 256, height: 192)
        let pin = try openShrunkenPin(image, in: fixture)
        let writer = DispatchSemaphore(value: 0)
        manager.annotationCompressionQueue.async { writer.wait() }
        idle.advance(by: 2_500)
        let originalFrame = pin.window.frame
        pin.adjustZoom(delta: 1, anchorInWindow: .zero)
        XCTAssertGreaterThan(pin.window.frame.width, originalFrame.width)
        writer.signal()
        await fixture.drainPinWriter()
        XCTAssertTrue(pin.cgImage === image, "A write queued before the zoom cannot install")
        XCTAssertTrue(fixture.coldPinFiles().isEmpty)

        pin.resetTransform()
        let obstruction = Data("not a directory".utf8)
        try obstruction.write(to: fixture.coldRoot)
        idle.advance(by: 2_500)
        await fixture.drainPinWriter()
        XCTAssertTrue(pin.cgImage === image, "Spill failure leaves the complete hot image")
        try FileManager.default.removeItem(at: fixture.coldRoot)
        if geteuid() != 0 {
            try FileManager.default.createDirectory(at: fixture.coldRoot, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o500])
            pin.resetTransform()
            idle.advance(by: 2_500)
            await fixture.drainPinWriter()
            XCTAssertTrue(pin.cgImage === image)
            XCTAssertTrue(fixture.coldPinFiles().isEmpty)
            try FileManager.default.removeItem(at: fixture.coldRoot)
        }
        pin.resetTransform()
        idle.advance(by: 2_500)
        await fixture.drainPinWriter()

        let lease = try XCTUnwrap(pin.originalLease)
        let originalURL = lease.raster.url
        let renamed = fixture.directory.appendingPathComponent("held.png")
        try FileManager.default.moveItem(at: originalURL, to: renamed)
        try FileManager.default.createSymbolicLink(at: originalURL, withDestinationURL: renamed)
        let reader = DispatchSemaphore(value: 0)
        manager.coldStore.readQueue.async { reader.wait() }
        let number = pin.window.windowNumber
        pin.adjustZoom(delta: 1, anchorInWindow: .zero)
        let zoomed = pin.window.frame
        XCTAssertGreaterThan(zoomed.width, originalFrame.width)
        XCTAssertEqual(zoomed.origin, originalFrame.origin)
        let bridge = try paint(of: pin)
        XCTAssertGreaterThan(bridge.pixel(x: bridge.width / 2, y: bridge.height / 2).a, 0)
        XCTAssertTrue(pin.originalLease?.raster === lease.raster)
        var completions: [Bool] = []
        pin.restoreOriginal { completions.append($0 != nil) }
        pin.restoreOriginal { completions.append($0 != nil) }
        XCTAssertTrue(completions.isEmpty)
        reader.signal()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            manager.coldStore.readQueue.async { DispatchQueue.main.async { done.resume() } }
        }
        XCTAssertEqual(completions, [false, false])
        XCTAssertTrue(pin.originalLease?.raster === lease.raster)
        try FileManager.default.removeItem(at: originalURL)
        try FileManager.default.moveItem(at: renamed, to: originalURL)

        let warmed = await withCheckedContinuation { done in pin.restoreOriginal { done.resume(returning: $0 != nil) } }
        XCTAssertTrue(warmed)
        XCTAssertNil(pin.originalLease)
        XCTAssertEqual(pin.window.windowNumber, number)
        XCTAssertEqual(pin.window.frame, zoomed)
        XCTAssertEqual(PixelBufferRGBA(cgImage: pin.cgImage), PixelBufferRGBA(cgImage: image))

        pin.resetTransform()
        idle.advance(by: 2_500)
        await fixture.drainPinWriter()
        XCTAssertNotNil(pin.originalLease)
        let staleRead = DispatchSemaphore(value: 0)
        manager.coldStore.readQueue.async { staleRead.wait() }
        var rejected: Bool?
        pin.restoreOriginal { rejected = $0 == nil }
        let replacement = try makeImage(width: 256, height: 192) { $0.fill(CGRect(x: 0, y: 0, width: 90, height: 40)) }
        pin.updateImage(replacement)
        staleRead.signal()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            manager.coldStore.readQueue.async { DispatchQueue.main.async { done.resume() } }
        }
        XCTAssertEqual(rejected, true)
        XCTAssertTrue(pin.cgImage === replacement)
    }

    @MainActor
    func testShrunkenPreviewPreservesWideGamutAndGrayAndKeepsHighPrecisionHot() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let idle = PinIdleClock()
        fixture.enableShrunkenSpill(schedulingWith: idle.schedule)
        for (name, depth) in [(CGColorSpace.displayP3, 8), (CGColorSpace.genericGrayGamma2_2, 8), (CGColorSpace.displayP3, 16)] {
            let space = try XCTUnwrap(CGColorSpace(name: name))
            let gray = space.model == .monochrome
            let alpha: CGImageAlphaInfo = gray ? .none : .premultipliedLast
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 256, height: 192, bitsPerComponent: depth,
                                              bytesPerRow: 0, space: space, bitmapInfo: alpha.rawValue))
            let color = try XCTUnwrap(CGColor(colorSpace: space, components: gray ? [0.8, 1] : [1, 0, 0.4, 0.5]))
            ctx.setFillColor(color)
            ctx.fill(CGRect(x: 18, y: 10, width: 150, height: 128))
            let image = try XCTUnwrap(ctx.makeImage())
            let pin = try openShrunkenPin(image, in: fixture)
            let hot = try paint(of: pin)
            idle.advance(by: 2_500)
            await fixture.drainPinWriter()
            if depth == 8 {
                XCTAssertNotNil(pin.originalLease, "\(name)")
                XCTAssertTrue(try paint(of: pin) == hot, "No color or alpha drift in \(name)")
                XCTAssertEqual(pin.cgImage.colorSpace, space)
            } else {
                XCTAssertTrue(pin.cgImage === image)
                XCTAssertNil(pin.originalLease)
            }
            pin.closeSelf()
        }
    }

    @MainActor
    func testShrunkenSpillNeverTrimsScrollableLongImageOrWritesAfterClose() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let manager = fixture.app.pinManager
        let idle = PinIdleClock()
        fixture.enableShrunkenSpill(schedulingWith: idle.schedule)
        let scale = fixture.screen.backingScaleFactor
        let height = Int(fixture.screen.visibleFrame.height * scale) * 6
        let long = try makeImage(width: 100, height: height)
        let pin = try XCTUnwrap(manager.reservePin(cgImage: long, backingScale: scale,
                                                   preferredScreenOriginAppKit: nil, config: fixture.config))
        pin.show()
        pin.adjustZoom(delta: 1, anchorInWindow: .zero)
        XCTAssertGreaterThan(pin.projectedImageFrame.height, pin.window.frame.height)
        idle.advance(by: 2_500)
        await fixture.drainPinWriter()
        XCTAssertTrue(pin.cgImage === long, "A clipped image is not a complete downsample, even at a small visible area")
        XCTAssertTrue(fixture.coldPinFiles().isEmpty)

        let eligible = try openShrunkenPin(makeImage(width: 256, height: 192), in: fixture)
        eligible.closeSelf()
        idle.advance(by: 2_500)
        await fixture.drainPinWriter()
        XCTAssertTrue(fixture.coldPinFiles().isEmpty)
    }

    func testShrunkenProjectionRejectsOneDevicePixelOverTheLimitAndFractionalAlignment() throws {
        let image = try makeImage(width: 4, height: 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        XCTAssertNotNil(PinColdStore.PreviewProjection(pixels: CGRect(x: 0, y: 0, width: 2, height: 2),
                                                        colorSpace: space, image: image))
        XCTAssertNil(PinColdStore.PreviewProjection(pixels: CGRect(x: 0, y: 0, width: 1, height: 5),
                                                     colorSpace: space, image: image))
        XCTAssertNil(PinColdStore.PreviewProjection(pixels: CGRect(x: 0.25, y: 0, width: 1, height: 2),
                                                     colorSpace: space, image: image))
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

    @MainActor
    private func openShrunkenPin(_ image: CGImage, in fixture: PinAnnotationFixture,
                                 originalText: String? = nil) throws -> PinWindowController {
        let manager = fixture.app.pinManager
        let pin = try XCTUnwrap(manager.reservePin(cgImage: image, backingScale: fixture.screen.backingScaleFactor * 2,
                                                  preferredScreenOriginAppKit: nil, config: fixture.config, originalText: originalText))
        pin.show()
        return pin
    }

    @MainActor
    private func paint(of pin: PinWindowController) throws -> PixelBufferRGBA {
        let view = try XCTUnwrap(pin.window.contentView)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try XCTUnwrap(PixelBufferRGBA(cgImage: XCTUnwrap(bitmap.cgImage)))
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
final class PinIdleClock {
    private var now = 0
    private var pending: [(deadline: Int, work: DispatchWorkItem)] = []

    func schedule(_ delay: DispatchTimeInterval, _ work: DispatchWorkItem) {
        guard case .milliseconds(let duration) = delay else { XCTFail("Expected a millisecond idle deadline"); return }
        pending.append((now + duration, work))
    }

    func advance(by elapsed: Int) {
        now += elapsed
        let ready = pending.filter { $0.deadline <= now }
        pending.removeAll { $0.deadline <= now }
        for item in ready where !item.work.isCancelled { item.work.perform() }
    }
}

@MainActor
func scrollPin(_ pin: PinWindowController, by points: Int32, modifiers: CGEventFlags,
               inPadding: Bool = false, phase: Int64 = 0, momentum: Int64 = 0) throws {
    let view = try XCTUnwrap(pin.window.contentView)
    let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                     wheel1: points, wheel2: 0, wheel3: 0))
    event.flags = modifiers
    event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
    event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
    let point = inPadding ? NSPoint(x: 1, y: 1) : NSPoint(x: view.bounds.midX, y: view.bounds.midY)
    // CGEvent locations are global and top-down. Make this a real in-window scroll.
    let screenPoint = pin.window.convertPoint(toScreen: point)
    event.location = CGPoint(x: screenPoint.x, y: try XCTUnwrap(NSScreen.screens.first).frame.maxY - screenPoint.y)
    let wheel = try XCTUnwrap(NSEvent(cgEvent: event))
    view.scrollWheel(with: wheel)
}
