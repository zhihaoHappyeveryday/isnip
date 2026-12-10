import AppKit
import Carbon
import ImageIO
import XCTest
@testable import AirSnipCore
@testable import AirSnipApp

final class ReversiblePinAnnotationTests: XCTestCase {
    @MainActor
    func testCapturePinReopensWithUndoAndCancelKeepsTheCommittedImage() throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let capture = try fixture.capture()
        try capture.button(.tool(.rect))
        try capture.drag(from: CGPoint(x: 145, y: 150), to: CGPoint(x: 225, y: 195))
        try capture.button(.pin)
        let pin = try XCTUnwrap(fixture.app.pinManager.windows.first)
        let committed = pin.cgImage
        let originalPixel = CGPoint(x: 130, y: 85)
        XCTAssertLessThan(try pixel(in: committed, at: originalPixel).g, 50)

        let editor = try fixture.reopen(pin)
        XCTAssertLessThan(try editor.previewPixel(at: originalPixel).g, 50)
        try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
        XCTAssertGreaterThan(try editor.previewPixel(at: originalPixel).g, 240)
        try editor.key(kVK_Escape, "\u{1b}")
        XCTAssertTrue(pin.cgImage === committed)
        XCTAssertTrue(pin.window.isVisible)

        let reopened = try fixture.reopen(pin)
        try reopened.key(kVK_ANSI_Z, "z", modifiers: .command)
        try reopened.key(kVK_ANSI_Z, "z", modifiers: [.command, .shift])
        try reopened.key(kVK_Return, "\r")
        XCTAssertEqual(fixture.app.pinManager.count, 1)
        XCTAssertTrue(fixture.app.pinManager.windows.first === pin)
        XCTAssertEqual(PixelBufferRGBA(cgImage: pin.cgImage), PixelBufferRGBA(cgImage: committed))
    }

    @MainActor
    func testLongPinBottomAtBothZoomsAndAcrossFullscreenDisplayChangesKeepsSourcePixels() throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let height = Int(fixture.screen.visibleFrame.height) * 4
        let base = try fixture.whiteImage(width: 550, height: height)
        let manager = fixture.app.pinManager
        XCTAssertTrue(manager.createPin(cgImage: base, backingScale: 2, preferredScreenOriginAppKit: nil, config: fixture.config))
        let pin = try XCTUnwrap(manager.windows.first)
        for _ in 0..<30 where pin.zoomScale < 1 { pin.adjustZoom(delta: 1, anchorInWindow: pinCenter(pin)) }
        XCTAssertEqual(pin.zoomScale, 1)
        try scrollPin(pin, by: -Int32(height), modifiers: .maskShift)
        let bottom = Double(height) / 2
        let first = try fixture.reopen(pin)
        try first.button(.tool(.line))
        try first.drag(from: first.location(on: pin, x: 31, y: bottom - 82),
                       to: first.location(on: pin, x: 100, y: bottom - 82))
        try first.key(kVK_Return, "\r")
        let entry = try XCTUnwrap(pin.pinAnnotationState)
        let unchanged = pin.cgImage
        XCTAssertLessThan(try pixel(in: unchanged, at: CGPoint(x: 126, y: height - 164)).g, 50)
        try scrollPin(pin, by: Int32(height), modifiers: .maskShift)
        XCTAssertLessThan(pin.projectedImageFrame.minY, pin.window.frame.minY)
        let atTop = try fixture.reopen(pin)
        try atTop.key(kVK_Escape, "\u{1b}")
        XCTAssertTrue(pin.cgImage === unchanged)

        fixture.app.updateConfig { $0.pinAnnotationCoversDesktop = true }
        for _ in 0..<9 { pin.adjustZoom(delta: 1, anchorInWindow: pinCenter(pin)) }
        try scrollPin(pin, by: -Int32(height), modifiers: .maskShift)
        let session = fixture.app.makeSessionCoordinator(mode: .pinAnnotation(pin))
        defer { session.cancelSession() }
        let screen = fixture.screen
        let id = try XCTUnwrap(screen.captureID)
        let firstDisplay = CaptureDisplay(id: id, screen: screen, frame: screen.frame, scale: 1, visibleFrame: screen.visibleFrame)
        let secondDisplay = CaptureDisplay(id: id &+ 100, screen: screen, frame: screen.frame, scale: 2, visibleFrame: screen.visibleFrame)
        var displays = [firstDisplay, secondDisplay]
        session.liveDisplays = { displays }
        session.startPinAnnotation()
        let second = try PinAnnotationEditor(session)
        XCTAssertEqual(second.window.frame, screen.frame)
        let start = second.location(on: pin, x: 40, y: bottom - 124)
        let end = second.location(on: pin, x: 88, y: bottom - 124)
        displays = [secondDisplay]
        session.reconcileDisplays()
        XCTAssertEqual(session.screenControllers.first?.hostID, secondDisplay.id)
        try second.button(.tool(.line))
        try second.drag(from: start, to: end)
        let sample = CGPoint(x: start.x + (end.x - start.x) / 4, y: start.y)
        try second.click(at: CGPoint(x: sample.x, y: sample.y + 28))
        for deviceScale in [firstDisplay.scale, secondDisplay.scale] {
            XCTAssertLessThan(try second.renderedPixel(at: sample, deviceScale: deviceScale).g, 50)
            XCTAssertEqual(try second.renderedPixel(at: CGPoint(x: sample.x, y: sample.y + 12), deviceScale: deviceScale).g, 255)
        }
        try second.key(kVK_Return, "\r")

        let output = pin.cgImage
        XCTAssertEqual(output.width, 550)
        XCTAssertEqual(output.height, height)
        XCTAssertLessThan(try pixel(in: output, at: CGPoint(x: 126, y: height - 164)).g, 50)
        XCTAssertLessThan(try pixel(in: output, at: CGPoint(x: 126, y: height - 248)).g, 50)
        XCTAssertEqual(try pixel(in: output, at: CGPoint(x: 126, y: 125)).g, 255)
        XCTAssertEqual(pin.pinAnnotationState?.assetID, entry.assetID)
        XCTAssertEqual(pin.pinAnnotationState?.document.objects.first, entry.document.objects.first)
        let noChanges = try fixture.reopen(pin)
        try noChanges.key(kVK_Return, "\r")
        XCTAssertTrue(pin.cgImage === output)
    }

    @MainActor
    func testHorizontallyBrowsedPinEditsTheFullImageRatherThanTheLeftEdge() throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let width = Int(fixture.screen.visibleFrame.width) * 2 + 480
        let image = try fixture.whiteImage(width: width, height: 280)
        let manager = fixture.app.pinManager
        XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 2, preferredScreenOriginAppKit: nil, config: fixture.config))
        let pin = try XCTUnwrap(manager.windows.first)
        for _ in 0..<30 where pin.zoomScale < 1 { pin.adjustZoom(delta: 1, anchorInWindow: .zero) }
        XCTAssertEqual(pin.zoomScale, 1)
        let before = pin.projectedImageFrame
        let windowFrame = pin.window.frame
        let view = try XCTUnwrap(pin.window.contentView)
        let start = CGPoint(x: windowFrame.width * 0.75, y: 55)
        let end = CGPoint(x: windowFrame.width * 0.2, y: 55)
        func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                            windowNumber: pin.window.windowNumber, context: nil, eventNumber: 0,
                                            clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try mouse(.leftMouseDown, at: start))
        view.mouseDragged(with: try mouse(.leftMouseDragged, at: end))
        view.mouseUp(with: try mouse(.leftMouseUp, at: end))
        XCTAssertEqual(pin.window.frame, windowFrame)
        XCTAssertLessThan(pin.projectedImageFrame.minX, before.minX)
        XCTAssertEqual(pin.projectedImageFrame.maxX, windowFrame.maxX, accuracy: 0.01)
        let editor = try fixture.reopen(pin)
        try editor.button(.tool(.line))
        try editor.drag(from: editor.location(on: pin, x: Double(width) / 2 - 87, y: 43),
                        to: editor.location(on: pin, x: Double(width) / 2 - 28, y: 43))
        try editor.key(kVK_Return, "\r")
        let output = pin.cgImage
        XCTAssertEqual(output.width, width)
        XCTAssertEqual(output.height, 280)
        XCTAssertLessThan(try pixel(in: output, at: CGPoint(x: width - 100, y: 86)).g, 50)
        XCTAssertEqual(try pixel(in: output, at: CGPoint(x: 80, y: 86)).g, 255)
    }

    @MainActor
    private func pinCenter(_ pin: PinWindowController) -> CGPoint {
        CGPoint(x: pin.window.frame.width / 2, y: pin.window.frame.height / 2)
    }

    @MainActor
    func testColdAnnotationReopensAtNativePrecisionWithTheSameUndoAndRedo() async throws {
        let variants: [(depth: Int, space: CFString, scale: Double, height: Int, alreadyPNG: Bool, visible: Bool)] = [
            (8, CGColorSpace.sRGB, 2, 288, true, false),
            (16, CGColorSpace.displayP3, 1.5, 288, false, false),
            (8, CGColorSpace.displayP3, 1.5, 2400, true, false),
            (8, CGColorSpace.displayP3, 1.5, 288, true, true)
        ]
        for variant in variants {
            let fixture = try PinAnnotationFixture()
            defer { fixture.cleanUp() }
            let manager = fixture.app.pinManager
            let idle = PinIdleClock()
            let pinScale = variant.visible ? fixture.screen.backingScaleFactor * 2 : variant.scale
            if variant.visible { fixture.enableShrunkenSpill(schedulingWith: idle.schedule) }
            let document = AnnotationDocument()
            let style = AnnotationStyle(color: RGBAColor(r: 20, g: 80, b: 255), lineWidth: 4)
            document.add(AnnotationObject(style: style, kind: .line(from: ASPoint(12, 16), to: ASPoint(96, 16))))
            document.add(AnnotationObject(style: style, kind: .line(from: ASPoint(12, 40), to: ASPoint(96, 40))))
            document.undo()
            let snapshot = document.snapshot
            weak var raw: CGImage?
            weak var committedImage: CGImage?
            weak var pngOwner: NSObject?
            let space = try XCTUnwrap(CGColorSpace(name: variant.space))
            let finalPixels = try autoreleasepool {
                try nativePixels(colorFixture(space: space, depth: variant.depth, height: variant.height, red: 0.48))
            }
            let (pin, basePixels, assetID) = try autoreleasepool {
                let base = try colorFixture(space: space, depth: variant.depth, height: variant.height, red: 0.3)
                let final = try colorFixture(space: space, depth: variant.depth, height: variant.height, red: 0.48)
                var state = PinAnnotationState(baseImage: base,
                                               pixelsPerPoint: CGSize(width: variant.scale, height: variant.scale),
                                               document: snapshot)
                raw = base
                committedImage = final
                if variant.alreadyPNG {
                    let bytes = try XCTUnwrap(PinBaseImagePNG.encode(base))
                    let owner = NSObject()
                    pngOwner = owner
                    let memory = UnsafeMutableRawPointer.allocate(byteCount: bytes.count, alignment: 1)
                    bytes.copyBytes(to: memory.assumingMemoryBound(to: UInt8.self), count: bytes.count)
                    state.baseImage = .compressedPNG(Data(bytesNoCopy: memory, count: bytes.count, deallocator: .custom { address, _ in
                        withExtendedLifetime(owner) { address.deallocate() }
                    }))
                    manager.encodeAnnotationBase = { _ in XCTFail("Do not re-encode an existing PNG"); return nil }
                }
                let pin = try XCTUnwrap(manager.reservePin(
                    cgImage: final, backingScale: pinScale, preferredScreenOriginAppKit: nil,
                    config: fixture.config, annotationState: state
                ))
                pin.show()
                return (pin, try nativePixels(base), state.assetID)
            }

            let window = pin.window
            let frame = window.frame
            let projected = pin.projectedImageFrame
            if variant.visible {
                idle.advance(by: 2_500)
            } else {
                manager.changeVisibility(.hideAll)
            }
            await fixture.drainPinWriter()
            XCTAssertEqual(fixture.coldPinFiles().count, 2)
            XCTAssertNil(raw)
            // AppKit can keep the just-drawn frame until the current display transaction drains.
            let deadline = ContinuousClock.now + .seconds(1)
            while committedImage != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
            XCTAssertNil(committedImage)
            if variant.alreadyPNG { XCTAssertNil(pngOwner, "The old PNG Data was not retained") }
            XCTAssertEqual(window.isVisible, variant.visible)

            if variant.visible {
                let draftFile = try XCTUnwrap(pin.originalLease?.draft?.file)
                let moved = fixture.directory.appendingPathComponent("draft-to-retry.png")
                try FileManager.default.moveItem(at: draftFile.url, to: moved)
                try pressPinKey(pin, kVK_Space, " ")
                await fixture.drainPinReader()
                XCTAssertNil(fixture.app.activeCaptureSession, "A readable flat image is not enough when its draft failed")
                XCTAssertTrue(pin.originalLease?.draft?.file === draftFile)
                XCTAssertTrue(window.isVisible)
                XCTAssertNil(pin.pinAnnotationState)
                try FileManager.default.moveItem(at: moved, to: draftFile.url)

                manager.coldStore.readQueue.suspend()
                do {
                    defer { manager.coldStore.readQueue.resume() }
                    try pressPinKey(pin, kVK_Space, " ")
                    try pressPinKey(pin, kVK_Escape, "\u{1b}")
                    XCTAssertNil(fixture.app.activeCaptureSession)
                    XCTAssertTrue(window.isVisible, "Escape cancels opening, not the pin")
                }
                await fixture.drainPinReader()
                XCTAssertNil(fixture.app.activeCaptureSession, "Cancellation must also survive the late read")
            } else {
                pin.requestAnnotation()
                XCTAssertNil(fixture.app.activeCaptureSession)
                try await fixture.showHiddenPin(pin)
            }
            XCTAssertTrue(pin.window === window)
            XCTAssertEqual(window.frame, frame)
            XCTAssertEqual(pin.projectedImageFrame, projected)
            XCTAssertEqual(pin.cgImage.colorSpace?.name, variant.space)
            XCTAssertEqual(pin.cgImage.bitsPerComponent, variant.depth)
            XCTAssertEqual(try nativePixels(pin.cgImage), finalPixels)
            let state = try XCTUnwrap(pin.pinAnnotationState)
            XCTAssertEqual(state.assetID, assetID)
            XCTAssertEqual(state.document, snapshot)
            XCTAssertEqual(pin.backingScale, pinScale)
            XCTAssertEqual(state.pixelsPerPoint, CGSize(width: variant.scale, height: variant.scale))
            guard case .compressedPNG(let png) = state.baseImage else { return XCTFail("Expected the verified cold PNG") }
            let restoredBase = try XCTUnwrap(PinBaseImagePNG.decode(png, width: state.pixelWidth, height: state.pixelHeight))
            XCTAssertEqual(restoredBase.bitsPerComponent, variant.depth)
            XCTAssertEqual(restoredBase.colorSpace?.name, variant.space)
            XCTAssertEqual(try nativePixels(restoredBase), basePixels)

            let editor: PinAnnotationEditor
            if variant.visible {
                idle.advance(by: 2_500)
                await fixture.drainPinWriter()
                XCTAssertNotNil(pin.originalLease)
                try pressPinKey(pin, kVK_Space, " ")
                await fixture.drainPinReader()
                editor = try PinAnnotationEditor(XCTUnwrap(fixture.app.activeCaptureSession))
            } else {
                editor = try await fixture.reopenAfterDecoding(pin)
            }
            try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
            try editor.key(kVK_ANSI_Z, "z", modifiers: [.command, .shift])
            try editor.key(kVK_Return, "\r")
            XCTAssertEqual(pin.pinAnnotationState?.document, snapshot)
            XCTAssertEqual(try nativePixels(pin.cgImage), finalPixels)
        }
    }

    @MainActor
    func testFloatingPointBasePreventsBothFilesFromReplacingTheHotPin() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let manager = fixture.app.pinManager
        let idle = PinIdleClock()
        fixture.enableShrunkenSpill(schedulingWith: idle.schedule)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let bitmap = CGBitmapInfo.floatComponents.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let base = try XCTUnwrap(CGContext(data: nil, width: 100, height: 80, bitsPerComponent: 32,
                                          bytesPerRow: 0, space: space, bitmapInfo: bitmap)?.makeImage())
        let final = try fixture.whiteImage(width: 100, height: 80)
        let document = AnnotationDocument()
        document.add(AnnotationObject(style: AnnotationStyle(color: RGBAColor(r: 0, g: 0, b: 0), lineWidth: 2),
                                      kind: .line(from: ASPoint(5, 5), to: ASPoint(70, 40))))
        let state = PinAnnotationState(baseImage: base, pixelsPerPoint: CGSize(width: 1, height: 1), document: document.snapshot)
        let pin = try XCTUnwrap(manager.reservePin(cgImage: final, backingScale: fixture.screen.backingScaleFactor * 2,
                                                   preferredScreenOriginAppKit: nil,
                                                   config: fixture.config, annotationState: state))
        pin.show()
        idle.advance(by: 2_500)
        await fixture.drainPinWriter()
        XCTAssertTrue(pin.cgImage === final)
        XCTAssertTrue(fixture.coldPinFiles().isEmpty, "The visible commit also needs a verified draft")
        manager.changeVisibility(.hideAll)
        await fixture.drainPinWriter()
        manager.changeVisibility(.showAll)
        XCTAssertTrue(pin.window.isVisible)
        XCTAssertTrue(pin.cgImage === final)
        guard case .raw(let image)? = pin.pinAnnotationState?.baseImage else { return XCTFail("Floating point must stay raw") }
        XCTAssertTrue(image === base)
        XCTAssertEqual(pin.pinAnnotationState?.document, document.snapshot)
    }

    private func colorFixture(space: CGColorSpace, depth: Int, height: Int, red: CGFloat) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 288, height: height, bitsPerComponent: depth,
                                             bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setBlendMode(.copy)
        context.setFillColor(red: red, green: 0.72, blue: 0.17, alpha: 0.625)
        context.fill(CGRect(x: 0, y: 0, width: 288, height: height))
        context.setFillColor(red: 0.18, green: 0.28, blue: 0.89, alpha: 1)
        context.fill(CGRect(x: 32, y: 41, width: 168, height: height / 2))
        return try XCTUnwrap(context.makeImage())
    }

    private func nativePixels(_ image: CGImage) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: image.bitsPerComponent, bytesPerRow: 0, space: XCTUnwrap(image.colorSpace),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: try XCTUnwrap(context.data), count: context.bytesPerRow * context.height)
    }

    @MainActor
    func testHidingTextPinPreservesItsHistoryAndPNGAndTXTStayFlatOnClose() async throws {
        let fixture = try PinAnnotationFixture { $0.pinHistoryLimit = 4 }
        defer { fixture.cleanUp() }
        let text = "  原文 remains\n\twith whitespace  "
        fixture.board.setString(text, forType: .string)
        await fixture.pressF3()
        let manager = fixture.app.pinManager
        let pin = try XCTUnwrap(manager.windows.first)
        let base = pin.cgImage
        let editor = try fixture.reopen(pin)
        XCTAssertEqual(manager.hiddenCount, 0, "Temporarily yielding to the overlay is not user hiding")
        try editor.button(.tool(.line))
        let area = try XCTUnwrap(editor.canvas.selection)
        try editor.drag(from: CGPoint(x: area.minX + 22, y: area.minY + 21),
                        to: CGPoint(x: area.minX + 65, y: area.minY + 21))
        try editor.key(kVK_Return, "\r")

        let marked = PixelBufferRGBA(cgImage: pin.cgImage)
        let document = pin.pinAnnotationState?.document
        manager.changeVisibility(.hideAll)
        XCTAssertEqual(manager.hiddenCount, 1)
        XCTAssertEqual(manager.count, 1)
        pin.requestAnnotation()
        XCTAssertNil(fixture.app.activeCaptureSession)
        XCTAssertFalse(pin.window.isVisible)
        await fixture.drainPinWriter()
        XCTAssertEqual(fixture.coldPinFiles().count, 2)
        await fixture.finishHistoryWrites()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.historyRoot.path))
        try await fixture.showHiddenPin(pin)
        XCTAssertTrue(manager.windows.first === pin)
        XCTAssertEqual(PixelBufferRGBA(cgImage: pin.cgImage), marked)
        XCTAssertEqual(pin.pinAnnotationState?.document, document)

        pin.requestAnnotation()
        let cleaningSession = try XCTUnwrap(fixture.app.activeCaptureSession)
        let deadline = Date().addingTimeInterval(5)
        while cleaningSession.phase == .openingPin, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotEqual(cleaningSession.phase, .openingPin)
        let cleaner = try PinAnnotationEditor(cleaningSession)
        try cleaner.key(kVK_ANSI_Z, "z", modifiers: .command)
        try cleaner.key(kVK_Return, "\r")
        XCTAssertEqual(PixelBufferRGBA(cgImage: pin.cgImage), PixelBufferRGBA(cgImage: base))
        XCTAssertNil(pin.pinAnnotationState)
        pin.copyOriginalText()
        XCTAssertEqual(fixture.board.string(forType: .string), text)
        fixture.board.clearContents()

        let remark = try fixture.reopen(pin)
        try remark.button(.tool(.line))
        try remark.drag(from: CGPoint(x: area.minX + 22, y: area.minY + 21),
                        to: CGPoint(x: area.minX + 65, y: area.minY + 21))
        try remark.key(kVK_Return, "\r")
        let final = PixelBufferRGBA(cgImage: pin.cgImage)
        manager.changeVisibility(.hideAll)
        await fixture.drainPinWriter()
        XCTAssertEqual(fixture.coldPinFiles().count, 2)
        manager.history.willEncode = { XCTFail("History should reuse the flat cold PNG only") }
        pin.closeSelf()
        await fixture.finishHistoryWrites()
        manager.history.willEncode = nil
        let files = try fixture.historyFiles()
        XCTAssertEqual(files.map(\.pathExtension).sorted(), ["png", "txt"])
        let originalText = try XCTUnwrap(files.first { $0.pathExtension == "txt" })
        XCTAssertEqual(try String(contentsOf: originalText, encoding: .utf8), text)
        await fixture.pressF3()
        let recovered = try XCTUnwrap(manager.windows.first)
        XCTAssertNil(recovered.pinAnnotationState)
        XCTAssertEqual(recovered.originalText, text)
        XCTAssertEqual(PixelBufferRGBA(cgImage: recovered.cgImage), final)
        manager.closeAll()
        await fixture.finishHistoryWrites()
    }

    @MainActor
    func testPendingAndPersistedHistoryAndClipboardOnlyCarryTheLastCommittedRaster() async throws {
        let fixture = try PinAnnotationFixture { $0.pinHistoryLimit = 4 }
        defer { fixture.cleanUp() }
        let pin = try fixture.makeMarkedPin()
        let committed = try XCTUnwrap(PixelBufferRGBA(cgImage: pin.cgImage))
        pin.copyToClipboard()
        let published = try XCTUnwrap(OutputService.readImageFromClipboard(from: fixture.board))
        XCTAssertEqual(PixelBufferRGBA(cgImage: published.cgImage), committed)
        XCTAssertEqual(fixture.board.pasteboardItems?.first?.types, [.png])
        fixture.board.clearContents()

        let history = fixture.app.pinManager.history
        let entered = expectation(description: "History file writer blocked")
        let releaseWriter = DispatchSemaphore(value: 0)
        defer { releaseWriter.signal() }
        history.beforeWrite = {
            entered.fulfill()
            _ = releaseWriter.wait(timeout: .now() + 5)
        }
        pin.closeSelf()
        XCTAssertEqual(fixture.app.pinManager.count, 0)
        XCTAssertNil(pin.pinAnnotationState)
        await fulfillment(of: [entered], timeout: 3)
        await fixture.pressF3()
        let pending = try XCTUnwrap(fixture.app.pinManager.windows.first)
        XCTAssertNil(pending.pinAnnotationState)
        XCTAssertEqual(PixelBufferRGBA(cgImage: pending.cgImage), committed)
        releaseWriter.signal()
        await fixture.finishHistoryWrites()
        history.beforeWrite = nil
        pending.closeSelf()
        await fixture.finishHistoryWrites()

        let files = try fixture.historyFiles()
        XCTAssertEqual(files.map(\.pathExtension), ["png"])
        let file = try XCTUnwrap(files.first)
        let image = try XCTUnwrap(ClosedPinHistory.readImageFile(file))
        XCTAssertEqual(PixelBufferRGBA(cgImage: image), committed)
        let manifest = try String(contentsOf: ClosedPinHistory.manifestURL(for: fixture.app.configURL), encoding: .utf8)
        for key in ["assetID", "baseImage", "undoStack", "redoStack", "objects"] { XCTAssertFalse(manifest.contains("\"\(key)\"")) }

        await fixture.pressF3()
        let disk = try XCTUnwrap(fixture.app.pinManager.windows.first)
        XCTAssertNil(disk.pinAnnotationState)
        XCTAssertEqual(PixelBufferRGBA(cgImage: disk.cgImage), committed)
        let editor = try fixture.reopen(disk)
        try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
        try editor.key(kVK_Return, "\r")
        XCTAssertEqual(PixelBufferRGBA(cgImage: disk.cgImage), committed)
        fixture.app.pinManager.closeAll()
        await fixture.finishHistoryWrites()
    }

    @MainActor
    func testColdAnnotatedQuitVetoKeepsThePairButSuccessSavesOnlyTheFlatImage() async throws {
        let fixture = try PinAnnotationFixture { $0.pinHistoryLimit = 4 }
        defer { fixture.cleanUp() }
        let app = fixture.app
        let pins = app.pinManager
        let pin = try fixture.makeMarkedPin()
        let expected = PixelBufferRGBA(cgImage: pin.cgImage)
        let expectedDocument = pin.pinAnnotationState?.document
        pins.changeVisibility(.hideAll)
        await fixture.drainPinWriter()
        let files = Set(fixture.coldPinFiles())
        XCTAssertEqual(files.count, 2)

        let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
        pins.history.canWrite = { _ in false }
        let veto = expectation(description: "Quit vetoed without a writable history destination")
        delegate.quitReply = { _, saved in XCTAssertFalse(saved); veto.fulfill() }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        await fulfillment(of: [veto], timeout: 5)
        XCTAssertTrue(pins.windows.first === pin)
        XCTAssertFalse(pin.window.isVisible)
        XCTAssertEqual(Set(fixture.coldPinFiles()), files)
        try await fixture.showHiddenPin(pin)
        XCTAssertEqual(pin.pinAnnotationState?.document, expectedDocument)
        XCTAssertEqual(PixelBufferRGBA(cgImage: pin.cgImage), expected)

        pins.changeVisibility(.hideAll)
        await fixture.drainPinWriter()
        pins.history.canWrite = { _ in true }
        pins.history.willEncode = { XCTFail("Quit should copy a verified PNG without decoding it") }
        let accepted = expectation(description: "Quit persists the flat PNG and retires both leases")
        delegate.quitReply = { _, saved in XCTAssertTrue(saved); accepted.fulfill() }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        await fulfillment(of: [accepted], timeout: 5)
        XCTAssertEqual(pins.count, 0)
        let persisted = try fixture.historyFiles()
        XCTAssertEqual(persisted.map(\.pathExtension), ["png"])
        let restored = try XCTUnwrap(ClosedPinHistory.readImageFile(XCTUnwrap(persisted.first)))
        XCTAssertEqual(PixelBufferRGBA(cgImage: restored), expected)
    }

    @MainActor
    func testQuitFailureKeepsTheAnnotatedPinAndSuccessfulQuitRestoresOnlyItsFlatImage() throws {
        let fixture = try PinAnnotationFixture { $0.pinHistoryLimit = 4 }
        defer { fixture.cleanUp() }
        let manager = fixture.app.pinManager
        let pin = try fixture.makeMarkedPin()
        let committed = pin.cgImage
        let annotation = try XCTUnwrap(pin.pinAnnotationState)
        let delegate = AirSnipAppDelegate(controller: fixture.app, supervisor: HelperSupervisor())
        let failed = expectation(description: "The real quit pipeline finishes with a veto")
        let accept = expectation(description: "The retry finishes with approval")
        var responses: [Bool] = []
        delegate.quitReply = { _, saved in
            responses.append(saved)
            if saved { accept.fulfill() } else { failed.fulfill() }
        }
        manager.history.canWrite = { _ in false }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        wait(for: [failed], timeout: 5)
        XCTAssertEqual(responses, [false])
        XCTAssertTrue(pin.window.isVisible)
        XCTAssertTrue(pin.cgImage === committed)
        XCTAssertEqual(pin.pinAnnotationState?.assetID, annotation.assetID)
        XCTAssertEqual(pin.pinAnnotationState?.document, annotation.document)

        manager.history.canWrite = { _ in true }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        wait(for: [accept], timeout: 5)
        XCTAssertEqual(responses, [false, true])
        XCTAssertNil(pin.pinAnnotationState)
        XCTAssertFalse(pin.window.isVisible)
        XCTAssertEqual(manager.count, 0)
        let relaunched = AirSnipAppController(configURL: fixture.app.configURL, pinPasteboard: fixture.board)
        let restored = expectation(description: "Relaunched app consumes the quit snapshot")
        relaunched.triggerPinOrRestore { restored.fulfill() }
        wait(for: [restored], timeout: 5)
        let recovered = try XCTUnwrap(relaunched.pinManager.windows.first)
        XCTAssertNil(recovered.pinAnnotationState)
        XCTAssertEqual(PixelBufferRGBA(cgImage: recovered.cgImage), PixelBufferRGBA(cgImage: committed))
        relaunched.pinManager.closeAll()
        let written = expectation(description: "Reopened pin is closed again")
        relaunched.pinManager.finishHistoryWrites { written.fulfill() }
        wait(for: [written], timeout: 5)
    }

    @MainActor
    func testCloseAllReleasesVisibleAndHiddenStatesWithHistoryDisabled() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let hidden = try fixture.makeMarkedPin()
        let manager = fixture.app.pinManager
        manager.changeVisibility(.hideAll)
        await fixture.drainPinWriter()
        XCTAssertEqual(fixture.coldPinFiles().count, 2)
        let visible = try fixture.makeMarkedPin()
        XCTAssertTrue(visible.window.isVisible)
        XCTAssertEqual(manager.hiddenCount, 1)
        manager.closeAll()
        XCTAssertEqual(manager.count, 0)
        for pin in [hidden, visible] {
            XCTAssertFalse(pin.window.isVisible)
            XCTAssertNil(pin.pinAnnotationState)
        }
        await fixture.pressF3()
        XCTAssertEqual(manager.count, 0)
        await fixture.finishHistoryWrites()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.historyRoot.path))
    }

    @MainActor
    func testPinAdmissionKeepsAnEditableDraftAtTheCountAndOversizedLimits() throws {
        let fixture = try PinAnnotationFixture { $0.pinMaxCount = 1 }
        defer { fixture.cleanUp() }
        let existing = try fixture.makeMarkedPin()
        let blocked = try fixture.capture()
        try blocked.button(.tool(.rect))
        try blocked.drag(from: CGPoint(x: 145, y: 150), to: CGPoint(x: 225, y: 195))
        try blocked.button(.pin)
        XCTAssertEqual(blocked.session.phase, .editing)
        XCTAssertTrue(fixture.app.pinManager.windows.first === existing)
        var copied: CGImage?
        blocked.session.onCompleteCopy = { image, _ in copied = image }
        try blocked.button(.copy)
        XCTAssertLessThan(try pixel(in: XCTUnwrap(copied), at: CGPoint(x: 130, y: 85)).g, 50)
        existing.closeSelf()

        fixture.app.updateConfig { $0.pinMaxCount = 4 }
        let large = try XCTUnwrap(CGContext(data: nil, width: 4096, height: 16_385, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        let manager = fixture.app.pinManager
        XCTAssertTrue(manager.createPin(cgImage: large, backingScale: 1, preferredScreenOriginAppKit: nil, config: fixture.app.config))
        let second = fixture.app.makeSessionCoordinator(mode: .standaloneImageEdit(large, 1, fixture.screen))
        defer { second.cancelSession() }
        second.startStandaloneImageEdit(cgImage: large, backingScale: 1, screen: fixture.screen)
        let editor = try PinAnnotationEditor(second)
        try editor.button(.tool(.line))
        let selection = try XCTUnwrap(editor.canvas.selection)
        try editor.drag(from: CGPoint(x: selection.midX, y: selection.midY),
                        to: CGPoint(x: selection.midX + 20, y: selection.midY + 40))
        try editor.button(.pin)
        XCTAssertEqual(second.phase, .editing)
        XCTAssertNotNil(editor.canvas.selection)
        XCTAssertEqual(manager.count, 1)
        try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
        var saved: CGImage?
        second.onSaveImage = { image, _, _, _ in
            saved = image
            return .cancelled
        }
        try editor.key(kVK_ANSI_S, "s", modifiers: .command)
        XCTAssertTrue(saved === large)
        XCTAssertEqual(second.phase, .editing)
        try editor.key(kVK_ANSI_Z, "z", modifiers: [.command, .shift])
        XCTAssertTrue(second.hasProtectedSource)
    }

    @MainActor
    func testEncodingFailureDoesNotBlockSaveAndBadDecodesLeaveTheCommittedPinUnchanged() throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let manager = fixture.app.pinManager
        manager.encodeAnnotationBase = { _ in nil }
        let pin = try fixture.makeMarkedPin()
        fixture.waitForCompression()
        guard case .raw? = pin.pinAnnotationState?.baseImage else { return XCTFail("A failed encode must retain the raw base") }

        manager.encodeAnnotationBase = { _ in Data([0x89, 0x50, 0x4e, 0x47]) }
        fixture.app.saves.writeOriginal = isolatedPNGWriter(registry: fixture.directory.appendingPathComponent("owners"))
        let editor = try fixture.reopen(pin)
        try editor.button(.tool(.line))
        try editor.drag(from: editor.location(on: pin, x: 30, y: 27), to: editor.location(on: pin, x: 52, y: 40))
        try editor.key(kVK_ANSI_S, "s", modifiers: .command)
        waitForSave(fixture.app)
        fixture.waitForCompression()
        XCTAssertEqual(editor.session.phase, .terminated)
        XCTAssertTrue(pin.window.isVisible)
        XCTAssertEqual(pin.pinAnnotationState?.document.objects.count, 2)
        guard case .raw? = pin.pinAnnotationState?.baseImage else { return XCTFail("Reject malformed PNG bytes") }
        let files = try FileManager.default.contentsOfDirectory(at: fixture.directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "png" }.count, 1)

        manager.encodeAnnotationBase = PinBaseImagePNG.encode
        let next = try fixture.reopen(pin)
        try next.key(kVK_ANSI_Z, "z", modifiers: .command)
        try next.key(kVK_Return, "\r")
        fixture.waitForCompression()
        let state = try XCTUnwrap(pin.pinAnnotationState)
        guard case .compressedPNG = state.baseImage else { return XCTFail("A later changed commit can compress the same raw base") }
        let committed = pin.cgImage
        let wrongSize = try fixture.whiteImage(width: 19, height: 31)
        for failure in [nil, wrongSize] as [CGImage?] {
            manager.decodeAnnotationBase = { _, _, _ in failure }
            pin.requestAnnotation()
            if let session = fixture.app.activeCaptureSession { waitForPinOpening(session) }
            XCTAssertNil(fixture.app.activeCaptureSession)
            XCTAssertTrue(pin.window.isVisible)
            XCTAssertTrue(pin.cgImage === committed)
            XCTAssertEqual(pin.pinAnnotationState?.document, state.document)
            XCTAssertEqual(pin.pinAnnotationState?.assetID, state.assetID)
            XCTAssertTrue(ToastHUD.isShowing)
        }
        manager.decodeAnnotationBase = PinBaseImagePNG.decode
        let restored = try fixture.reopen(pin)
        try restored.key(kVK_ANSI_Z, "z", modifiers: [.command, .shift])
        try restored.key(kVK_Return, "\r")
        XCTAssertEqual(pin.pinAnnotationState?.document.objects.count, 2)
    }

    @MainActor
    func testSlowCompressedReopenLeavesThePinVisibleAndEscapeCancelsOnlyTheEditor() throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let pin = try fixture.makeMarkedPin()
        fixture.waitForCompression()
        let entry = try XCTUnwrap(pin.pinAnnotationState)
        let committed = pin.cgImage
        let started = expectation(description: "The decoder is running off the main thread")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        fixture.app.pinManager.decodeAnnotationBase = { data, width, height in
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            if !Thread.isMainThread { _ = release.wait(timeout: .now() + 4) }
            return PinBaseImagePNG.decode(data, width: width, height: height)
        }
        pin.requestAnnotation()
        let pending = try XCTUnwrap(fixture.app.activeCaptureSession)
        wait(for: [started], timeout: 3)
        XCTAssertFalse(pending.hasVisibleWindows)
        XCTAssertTrue(pin.window.isVisible)
        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: pin.window.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: UInt16(kVK_Escape)
        ))
        pin.window.contentView?.keyDown(with: escape)
        release.signal()
        XCTAssertEqual(pending.phase, .terminated)
        XCTAssertNil(fixture.app.activeCaptureSession)
        XCTAssertTrue(pin.window.isVisible)
        XCTAssertTrue(pin.cgImage === committed)
        XCTAssertEqual(pin.pinAnnotationState?.document, entry.document)

        fixture.app.pinManager.decodeAnnotationBase = PinBaseImagePNG.decode
        let retry = try fixture.reopen(pin)
        XCTAssertFalse(pending.hasVisibleWindows)
        XCTAssertTrue(retry.session.hasVisibleWindows)
    }

    @MainActor
    func testLateEncodingCannotRestoreStateAfterClosingReplacingClearingOrQuitting() throws {
        enum Invalidation: CaseIterable { case close, replace, clear, quit }
        for invalidation in Invalidation.allCases {
            let fixture = try PinAnnotationFixture()
            defer { fixture.cleanUp() }
            let started = expectation(description: "The native encoder is in flight: \(invalidation)")
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            let manager = fixture.app.pinManager
            manager.encodeAnnotationBase = { image in
                started.fulfill()
                guard gate.wait(timeout: .now() + 5) == .success else { return nil }
                return PinBaseImagePNG.encode(image)
            }
            let pin = try fixture.makeMarkedPin()
            wait(for: [started], timeout: 3)
            switch invalidation {
            case .close:
                let editor = try fixture.reopen(pin)
                pin.closeSelf()
                XCTAssertEqual(editor.session.phase, .terminated)
            case .replace:
                let editor = try fixture.reopen(pin)
                pin.updateImage(try fixture.whiteImage(width: 91, height: 73))
                XCTAssertEqual(editor.session.phase, .terminated)
                XCTAssertEqual(pin.cgImage.width, 91)
            case .clear:
                let editor = try fixture.reopen(pin)
                try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
                editor.canvas.triggerPinOutput()
                XCTAssertEqual(try pixel(in: pin.cgImage, at: CGPoint(x: 130, y: 85)).g, 255)
            case .quit:
                let quit = expectation(description: "Quit does not wait for base PNG encoding")
                manager.saveOpenPinsOnQuit { quit.fulfill() }
                wait(for: [quit], timeout: 3)
            }
            XCTAssertNil(pin.pinAnnotationState)
            let committed = pin.cgImage
            gate.signal()
            fixture.waitForCompression()
            XCTAssertNil(pin.pinAnnotationState)
            XCTAssertTrue(pin.cgImage === committed)
            XCTAssertEqual(pin.window.isVisible, invalidation == .replace || invalidation == .clear)
        }
    }

    @MainActor
    func testDiscardConfirmationExpiresAndNewInputRestartsIt() throws {
        let fixture = try PinAnnotationFixture { $0.confirmCancel = true }
        defer { fixture.cleanUp() }
        let pin = try fixture.makeMarkedPin()
        let entry = try XCTUnwrap(pin.pinAnnotationState?.document)
        let editor = try fixture.reopen(pin)
        var now: TimeInterval = 100
        editor.session.discardClock = { now }
        try editor.drag(from: editor.location(on: pin, x: 135, y: 105), to: editor.location(on: pin, x: 150, y: 110))
        try editor.key(kVK_Escape, "\u{1b}")
        XCTAssertEqual(editor.session.phase, .editing)
        now += 2
        try editor.key(kVK_Escape, "\u{1b}")
        XCTAssertEqual(editor.session.phase, .editing)
        try editor.button(.tool(.ellipse))
        try editor.key(kVK_Escape, "\u{1b}")
        XCTAssertEqual(editor.session.phase, .editing)
        try editor.key(kVK_Escape, "\u{1b}")
        XCTAssertEqual(editor.session.phase, .terminated)

        let reopened = try fixture.reopen(pin)
        try reopened.click(at: reopened.location(on: pin, x: 135, y: 105))
        try reopened.key(kVK_Delete, "\u{7f}")
        try reopened.key(kVK_Escape, "\u{1b}")
        XCTAssertEqual(reopened.session.phase, .editing)
        try reopened.key(kVK_Escape, "\u{1b}")
        XCTAssertEqual(reopened.session.phase, .terminated)
        XCTAssertEqual(pin.pinAnnotationState?.document, entry)
    }

    @MainActor
    func testInlineIMEKeepsEscapeAndUncommittedTextAndNumberCanBeDiscarded() throws {
        let fixture = try PinAnnotationFixture { $0.confirmCancel = true }
        defer { fixture.cleanUp() }
        let capture = try fixture.capture()
        try capture.button(.tool(.number))
        try capture.click(at: CGPoint(x: 180, y: 170))
        try capture.button(.pin)
        let pin = try XCTUnwrap(fixture.app.pinManager.windows.first)
        let entry = try XCTUnwrap(pin.pinAnnotationState?.document)

        var editor = try fixture.reopen(pin)
        try editor.button(.tool(.text))
        try editor.click(at: editor.location(on: pin, x: 55, y: 80))
        let text = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        text.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: text.selectedRange())
        editor.window.sendEvent(try editor.keyEvent(kVK_Escape, "\u{1b}"))
        XCTAssertTrue(editor.window.firstResponder === text)
        text.unmarkText()
        editor.window.sendEvent(try editor.keyEvent(kVK_Escape, "\u{1b}"))
        XCTAssertFalse(editor.window.firstResponder === text)
        XCTAssertEqual(editor.session.phase, .editing)
        try editor.key(kVK_Escape, "\u{1b}")
        XCTAssertEqual(editor.session.phase, .terminated)

        editor = try fixture.reopen(pin)
        try editor.button(.tool(.text))
        try editor.click(at: editor.location(on: pin, x: 55, y: 80))
        let draft = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        draft.insertText("temporary", replacementRange: draft.selectedRange())
        try editor.button(.cancel)
        XCTAssertEqual(editor.session.phase, .editing)
        try editor.button(.cancel)
        XCTAssertEqual(editor.session.phase, .terminated)
        XCTAssertEqual(pin.pinAnnotationState?.document, entry)

        editor = try fixture.reopen(pin)
        try editor.click(at: editor.location(on: pin, x: 140, y: 105), count: 2)
        let number = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        XCTAssertTrue(number.isFieldEditor)
        number.insertText("42", replacementRange: NSRange(location: 0, length: number.string.utf16.count))
        try editor.button(.cancel)
        XCTAssertEqual(editor.session.phase, .editing)
        try editor.button(.cancel)
        XCTAssertEqual(editor.session.phase, .terminated)
        XCTAssertEqual(pin.pinAnnotationState?.document, entry)
    }

    @MainActor
    func testOldShapeCanBeMovedResizedRecoloredAndDeletedAcrossRounds() throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let pin = try fixture.makeMarkedPin()
        let original = try XCTUnwrap(pin.pinAnnotationState?.document.objects.first)
        let frame = pin.window.frame
        let editor = try fixture.reopen(pin)
        try editor.drag(from: editor.location(on: pin, x: 140, y: 105), to: editor.location(on: pin, x: 160, y: 116))
        try editor.drag(from: editor.location(on: pin, x: 205, y: 141), to: editor.location(on: pin, x: 220, y: 149))
        try editor.button(id: "swatch.2")
        try editor.key(kVK_Return, "\r")

        let edited = try XCTUnwrap(pin.pinAnnotationState?.document.objects.first)
        XCTAssertEqual(edited.id, original.id)
        XCTAssertEqual(edited.boundingBox, ASRect(x: 125, y: 96, width: 95, height: 53))
        XCTAssertNotEqual(edited.style.color, original.style.color)
        XCTAssertEqual(pin.window.frame, frame)
        XCTAssertEqual(fixture.app.pinManager.count, 1)

        let reopened = try fixture.reopen(pin)
        try reopened.click(at: reopened.location(on: pin, x: 175, y: 120))
        try reopened.key(kVK_Delete, "\u{7f}")
        XCTAssertEqual(try reopened.previewPixel(at: CGPoint(x: 170, y: 96)).g, 255)
        try reopened.key(kVK_ANSI_Z, "z", modifiers: .command)
        try reopened.key(kVK_Return, "\r")
        XCTAssertEqual(pin.pinAnnotationState?.document.objects, [edited])
        XCTAssertEqual(pin.pinAnnotationState?.document.redoStack.last, [])
    }

    @MainActor
    func testPinCreatedAfter105CaptureEditsReopensToTheEmptyFloorAndRedoJumpsBack() throws {
        try checkDeepUndoAndRedo(via: .pin)
        try checkDeepUndoAndRedo(via: .copy)
    }

    @MainActor
    private func checkDeepUndoAndRedo(via action: ToolbarSlot) throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let capture = try fixture.capture()
        try capture.button(.tool(.number))
        for _ in 0..<105 { try capture.click(at: CGPoint(x: 150, y: 145)) }
        try capture.button(action)
        if action == .copy {
            let accepted = expectation(description: "F3 accepted the copied image")
            fixture.app.triggerPinOrRestore { accepted.fulfill() }
            wait(for: [accepted], timeout: 5)
        }
        let pin = try XCTUnwrap(fixture.app.pinManager.windows.first)
        XCTAssertEqual(pin.pinAnnotationState?.document.objects.count, 105)
        let editor = try fixture.reopen(pin)
        for _ in 0..<101 { try editor.key(kVK_ANSI_Z, "z", modifiers: .command) }
        XCTAssertEqual(try editor.previewPixel(at: CGPoint(x: 110, y: 73)).g, 255)
        try editor.key(kVK_ANSI_Z, "z", modifiers: [.command, .shift])
        try editor.key(kVK_Return, "\r")
        let committed = try XCTUnwrap(pin.pinAnnotationState?.document)
        XCTAssertEqual(committed.objects.count, 5)
        XCTAssertEqual(committed.undoStack, [[]])
        XCTAssertEqual(committed.redoStack.count, 100)
    }

    @MainActor
    func testEmptyCommitByDoneOrPinClearsHistoryOnlyAfterSuccess() throws {
        enum CommitAction: CaseIterable { case done, pin }
        for action in CommitAction.allCases {
            let fixture = try PinAnnotationFixture()
            defer { fixture.cleanUp() }
            let pin = try fixture.makeMarkedPin()
            fixture.waitForCompression()
            guard case .compressedPNG? = pin.pinAnnotationState?.baseImage else { return XCTFail("Expected a compressed base") }
            let editor = try fixture.reopen(pin)
            try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
            try editor.key(kVK_ANSI_Z, "z", modifiers: [.command, .shift])
            XCTAssertLessThan(try editor.previewPixel(at: CGPoint(x: 130, y: 85)).g, 50)
            try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
            switch action {
            case .done: try editor.button(.copy)
            case .pin: editor.canvas.triggerPinOutput()
            }
            XCTAssertEqual(editor.session.phase, .terminated)
            XCTAssertTrue(pin.window.isVisible)
            XCTAssertNil(pin.pinAnnotationState)
            XCTAssertEqual(try pixel(in: pin.cgImage, at: CGPoint(x: 130, y: 85)).g, 255)
            let clean = try fixture.reopen(pin)
            try clean.key(kVK_ANSI_Z, "z", modifiers: [.command, .shift])
            try clean.key(kVK_ANSI_Z, "z", modifiers: .command)
            XCTAssertEqual(try clean.previewPixel(at: CGPoint(x: 130, y: 85)).g, 255)
            try clean.key(kVK_Return, "\r")
            XCTAssertNil(pin.pinAnnotationState)
        }
    }

    @MainActor
    func testPendingBlurUsesTheCommittedFrameAndStrictOCRFailureKeepsTheDraft() throws {
        try checkBlurPreviewAndStrictOCR(via: .pin)
        try checkBlurPreviewAndStrictOCR(via: .copy)
    }

    @MainActor
    private func checkBlurPreviewAndStrictOCR(via action: ToolbarSlot) throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        var pixels = [UInt8](repeating: 255, count: 650 * 430 * 4)
        for y in 115..<230 {
            for x in stride(from: 96, to: 292, by: 2) {
                let index = (y * 650 + x) * 4
                pixels[index] = 0
                pixels[index + 1] = 0
                pixels[index + 2] = 0
            }
        }
        let base = try XCTUnwrap(PixelBufferRGBA(width: 650, height: 430, rgba: pixels).makeCGImage())
        let capture = try fixture.capture(image: base)
        try capture.button(.tool(.blur))
        try capture.drag(from: CGPoint(x: 110, y: 135), to: CGPoint(x: 255, y: 215))
        try capture.button(action)
        if action == .copy {
            let accepted = expectation(description: "F3 accepted the copied image")
            fixture.app.triggerPinOrRestore { accepted.fulfill() }
            wait(for: [accepted], timeout: 5)
        }
        let pin = try XCTUnwrap(fixture.app.pinManager.windows.first)
        let committed = pin.cgImage
        let sample = CGPoint(x: 130, y: 105)
        let obscured = try pixel(in: committed, at: sample).r
        XCTAssertGreaterThan(obscured, 90)
        XCTAssertLessThan(obscured, 170)

        let editorSession = fixture.app.makeSessionCoordinator(mode: .pinAnnotation(pin))
        let worker = DispatchQueue(label: "test.reversible-pin.blur")
        let allowPreview = DispatchSemaphore(value: 0)
        worker.async { _ = allowPreview.wait(timeout: .now() + 5) }
        defer { allowPreview.signal(); editorSession.cancelSession() }
        editorSession.blurPreviewQueue = worker
        editorSession.startPinAnnotation()
        let editor = try PinAnnotationEditor(editorSession)
        XCTAssertEqual(Int(try editor.previewPixel(at: sample).r), Int(obscured), accuracy: 4)

        try editor.button(.tool(.line))
        try editor.drag(from: editor.location(on: pin, x: 40, y: 35), to: editor.location(on: pin, x: 75, y: 35))
        let waitingPixel = try editor.previewPixel(at: sample)
        let adjacentPixel = try editor.previewPixel(at: CGPoint(x: sample.x + 1, y: sample.y))
        XCTAssertEqual(waitingPixel, adjacentPixel, "Pending tiles must hide the high-contrast source")
        XCTAssertEqual(waitingPixel.a, 255)

        var sampledRadius: Int?
        editorSession.bakeAnnotations = { image, objects, origin, scale in
            AnnotationRenderer.bakeOutput(rawSelection: image, objects: objects, selectionOrigin: origin,
                                          pixelsPerPoint: scale, blurImage: { _, radius in sampledRadius = radius; return nil })
        }
        editorSession.onStartOCR = { _, _ in XCTFail("An incomplete blur must not reach OCR") }
        try editor.button(.ocr)
        XCTAssertEqual(sampledRadius, Int(fixture.config.defaultBlurRadius.rounded()))
        XCTAssertEqual(editorSession.phase, .editing)
        XCTAssertTrue(pin.cgImage === committed)
        XCTAssertFalse(pin.window.isVisible)

        editorSession.bakeAnnotations = AnnotationRenderer.bakeOutput(rawSelection:objects:selectionOrigin:pixelsPerPoint:)
        var ocrImage: CGImage?
        editorSession.onStartOCR = { image, _ in ocrImage = image }
        try editor.button(.ocr)
        let final = try XCTUnwrap(ocrImage)
        XCTAssertEqual(try pixel(in: final, at: sample).r, obscured)
        XCTAssertLessThan(try pixel(in: final, at: CGPoint(x: 52, y: 35)).g, 50)
        XCTAssertTrue(pin.cgImage === committed)
        XCTAssertTrue(pin.window.isVisible)

        for zoomStep in [-1.0, 2.0] {
            let direction: CGFloat = zoomStep < 0 ? -1 : 1
            for _ in 0..<Int(abs(zoomStep) * 9) {
                pin.adjustZoom(delta: direction, anchorInWindow: pinCenter(pin))
            }
            let scaled = try fixture.reopen(pin)
            let inside = scaled.location(on: pin, x: sample.x, y: sample.y)
            let outside = scaled.location(on: pin, x: 39, y: sample.y)
            let deviceScale = zoomStep < 0 ? 2.0 : 1.0
            XCTAssertEqual(Int(try scaled.renderedPixel(at: inside, deviceScale: deviceScale).r), Int(obscured), accuracy: 6)
            XCTAssertEqual(try scaled.renderedPixel(at: outside, deviceScale: deviceScale).r, 255)
            try scaled.key(kVK_Escape, "\u{1b}")
            XCTAssertTrue(pin.cgImage === committed)
        }
    }

    @MainActor
    func testFirstCaptureOCRGetsRawPixelsButPinOCRGetsTheFullDraftWithoutCommittingIt() throws {
        let fixture = try PinAnnotationFixture { $0.defaultLineWidth = 30 }
        defer { fixture.cleanUp() }
        let labels = AnnotationObject(style: .init(color: .init(r: 0, g: 0, b: 0)), kind: .text(
            pos: ASPoint(100, 149), text: "PRIVATE 431", fontSize: 18, fontFamily: "Helvetica",
            bold: true, italic: false, wrappingWidth: nil))
        let source = try XCTUnwrap(AnnotationRenderer.bakeOutput(rawSelection: fixture.whiteImage(width: 650, height: 430),
                                                                 objects: [labels], selectionOrigin: ASPoint(0, 0), pixelScale: 1))
        func coverText(_ editor: PinAnnotationEditor) throws {
            try editor.button(.tool(.line))
            try editor.drag(from: CGPoint(x: 92, y: 160), to: CGPoint(x: 225, y: 160))
        }
        let capture = try fixture.capture(image: source)
        try coverText(capture)
        var captured: CGImage?
        capture.session.onStartOCR = { image, _ in captured = image }
        try capture.button(.ocr)
        XCTAssertEqual(PixelBufferRGBA(cgImage: try XCTUnwrap(captured)),
                       source.cropping(to: fixture.crop).flatMap(PixelBufferRGBA.init(cgImage:)))

        let pinCapture = try fixture.capture(image: source)
        try coverText(pinCapture)
        try pinCapture.button(.pin)
        let pin = try XCTUnwrap(fixture.app.pinManager.windows.first)
        let committed = pin.cgImage
        let entry = try XCTUnwrap(pin.pinAnnotationState).document
        let editor = try fixture.reopen(pin)
        try editor.button(.tool(.line))
        try editor.drag(from: editor.location(on: pin, x: 35, y: 43), to: editor.location(on: pin, x: 75, y: 43))
        var draft: CGImage?
        editor.session.onStartOCR = { image, _ in draft = image }
        try editor.button(.ocr)
        let result = try XCTUnwrap(draft)
        XCTAssertEqual(try pixel(in: result, at: CGPoint(x: 130, y: 95)), RGBAColor(r: 255, g: 0, b: 0))
        XCTAssertLessThan(try pixel(in: result, at: CGPoint(x: 60, y: 43)).g, 50)
        XCTAssertEqual(try pixel(in: committed, at: CGPoint(x: 60, y: 43)).g, 255)
        XCTAssertTrue(pin.cgImage === committed)
        XCTAssertTrue(pin.window.isVisible)
        XCTAssertEqual(pin.pinAnnotationState?.document, entry)
    }

    @MainActor
    func testOCRAfterUndoingAllMarksGetsIndependentPixelsAndLeavesThePinUntouched() throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let pin = try fixture.makeMarkedPin()
        fixture.waitForCompression()
        let state = try XCTUnwrap(pin.pinAnnotationState)
        guard case .compressedPNG = state.baseImage else { return XCTFail("Expected a compressed entry asset") }
        let committed = pin.cgImage
        var decoded: CGImage?
        fixture.app.pinManager.decodeAnnotationBase = { data, width, height in
            let image = PinBaseImagePNG.decode(data, width: width, height: height)
            decoded = image
            return image
        }
        let editor = try fixture.reopen(pin)
        try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
        var received: CGImage?
        editor.session.onStartOCR = { image, _ in received = image }
        try editor.button(.ocr)

        let ocr = try XCTUnwrap(received)
        let base = try XCTUnwrap(decoded)
        XCTAssertFalse(ocr === base)
        XCTAssertEqual(PixelBufferRGBA(cgImage: ocr), PixelBufferRGBA(cgImage: base))
        XCTAssertTrue(pin.cgImage === committed)
        XCTAssertEqual(pin.pinAnnotationState?.document, state.document)
    }

    @MainActor
    func testScaledPinTextEditsInPlaceWithoutWritingDisplayMetricsIntoTheDocument() throws {
        for zoomDirection: CGFloat in [-1, 1] {
            let fixture = try PinAnnotationFixture()
            defer { fixture.cleanUp() }
            let capture = try fixture.capture()
            try capture.button(.tool(.text))
            try capture.click(at: CGPoint(x: 110, y: 145))
            let originalText = try XCTUnwrap(capture.window.firstResponder as? NSTextView)
            originalText.insertText("第一行\nSecond line", replacementRange: originalText.selectedRange())
            try capture.button(.pin)
            let pin = try XCTUnwrap(fixture.app.pinManager.windows.first)
            let entry = try XCTUnwrap(pin.pinAnnotationState)
            let text = try XCTUnwrap(entry.document.objects.first)
            guard case let .text(origin, _, size, _, _, _, _, _, wrap) = text.kind else {
                return XCTFail("Expected text")
            }
            for _ in 0..<9 {
                pin.adjustZoom(delta: zoomDirection, anchorInWindow: CGPoint(x: pin.window.frame.width / 2,
                                                                               y: pin.window.frame.height / 2))
            }
            XCTAssertEqual(pin.zoomScale, zoomDirection < 0 ? 0.5 : 2, accuracy: 0.02)

            let editor = try fixture.reopen(pin)
            let location = editor.location(on: pin, x: origin.x + 3, y: origin.y + 4)
            try editor.click(at: location, count: 2)
            let field = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
            XCTAssertEqual(field.string, "第一行\nSecond line")
            XCTAssertEqual(field.convert(CGRect(x: 0, y: 0, width: 10, height: 10), to: editor.canvas).width,
                           10 * pin.zoomScale, accuracy: 0.001)
            field.insertText("改字\nChanged", replacementRange: NSRange(location: 0, length: field.string.utf16.count))
            try editor.button(.copy)
            let updated = try XCTUnwrap(pin.pinAnnotationState?.document.objects.first)
            guard case let .text(newOrigin, content, newSize, _, _, _, _, _, newWrap) = updated.kind else {
                return XCTFail("Expected updated text")
            }
            XCTAssertEqual(updated.id, text.id)
            XCTAssertEqual(newOrigin, origin)
            XCTAssertEqual(content, "改字\nChanged")
            XCTAssertEqual(newSize, size)
            XCTAssertEqual(newWrap, wrap)
            XCTAssertEqual(pin.pinAnnotationState?.assetID, entry.assetID)

            let shapes = try fixture.reopen(pin)
            try shapes.button(.tool(.number))
            let badge = shapes.location(on: pin, x: 200, y: 113)
            try shapes.click(at: badge)
            try shapes.click(at: badge, count: 2)
            let numberField = try XCTUnwrap(shapes.canvas.subviews.compactMap { $0 as? NSTextField }.first)
            XCTAssertEqual(numberField.frame.midX, badge.x, accuracy: 0.001)
            XCTAssertEqual(numberField.frame.midY, badge.y, accuracy: 0.001)
            XCTAssertEqual(numberField.frame.width, 56 * pin.zoomScale, accuracy: 0.001)
            let editingNumber = try XCTUnwrap(shapes.window.firstResponder as? NSTextView)
            editingNumber.insertText("31", replacementRange: NSRange(location: 0, length: editingNumber.string.utf16.count))
            try shapes.button(.tool(.rect))
            try shapes.drag(from: shapes.location(on: pin, x: 136, y: 141), to: shapes.location(on: pin, x: 205, y: 189))
            try shapes.drag(from: shapes.location(on: pin, x: 205, y: 189), to: shapes.location(on: pin, x: 233, y: 203))
            if zoomDirection < 0 {
                // The side midpoint is too close to the corners to draw a handle at 50%.
                // Dragging that part of the visible border must move rather than resize the shape.
                try shapes.drag(from: shapes.location(on: pin, x: 136, y: 172), to: shapes.location(on: pin, x: 140, y: 182))
            }
            try shapes.button(.copy)
            let objects = try XCTUnwrap(pin.pinAnnotationState?.document.objects)
            XCTAssertEqual(objects.count, 3)
            guard case let .number(center, tip, n, _) = objects[1].kind else { return XCTFail("Expected the badge") }
            XCTAssertEqual(n, 31)
            XCTAssertEqual(center, tip)
            XCTAssertEqual(center.x, 200, accuracy: 0.001)
            XCTAssertEqual(center.y, 113, accuracy: 0.001)
            XCTAssertEqual(objects[2].boundingBox.minX, zoomDirection < 0 ? 140 : 136, accuracy: 0.001)
            XCTAssertEqual(objects[2].boundingBox.maxX, zoomDirection < 0 ? 237 : 233, accuracy: 0.001)
            XCTAssertEqual(objects[2].boundingBox.maxY, zoomDirection < 0 ? 213 : 203, accuracy: 0.001)
        }
    }

    @MainActor
    func testCompressionDoesNotDelayPinningOrFinishingAndBothBackingsReopen() throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let manager = fixture.app.pinManager
        let compressed = expectation(description: "The background PNG handoff has run")
        let encoding = expectation(description: "One PNG encode for the original asset")
        let allowEncoding = DispatchSemaphore(value: 0)
        defer { allowEncoding.signal() }
        manager.encodeAnnotationBase = { image in
            XCTAssertFalse(Thread.isMainThread)
            if !Thread.isMainThread {
                encoding.fulfill()
                guard allowEncoding.wait(timeout: .now() + 5) == .success else { return nil }
            }
            return PinBaseImagePNG.encode(image)
        }
        var decodes = 0
        manager.decodeAnnotationBase = { data, width, height in
            decodes += 1
            return PinBaseImagePNG.decode(data, width: width, height: height)
        }
        let pin = try fixture.makeMarkedPin()
        let original = try XCTUnwrap(pin.pinAnnotationState)
        guard case .raw = original.baseImage else { return XCTFail("Pin must start with raw backing") }
        XCTAssertTrue(pin.window.isVisible)
        wait(for: [encoding], timeout: 3)
        let rawEditor = try fixture.reopen(pin)
        XCTAssertEqual(decodes, 0)
        let selection = try XCTUnwrap(rawEditor.canvas.selection)
        try rawEditor.button(.tool(.line))
        try rawEditor.drag(from: CGPoint(x: selection.minX + 30, y: selection.minY + 30),
                           to: CGPoint(x: selection.minX + 80, y: selection.minY + 35))
        try rawEditor.key(kVK_Return, "\r")
        XCTAssertTrue(pin.window.isVisible)
        XCTAssertEqual(pin.pinAnnotationState?.document.objects.count, 2)
        XCTAssertEqual(pin.pinAnnotationState?.assetID, original.assetID)
        manager.annotationCompressionQueue.async { DispatchQueue.main.async { compressed.fulfill() } }
        allowEncoding.signal()
        wait(for: [compressed], timeout: 5)
        guard case .compressedPNG? = pin.pinAnnotationState?.baseImage else { return XCTFail("Missing compressed backing") }

        let committed = pin.cgImage
        let compressedEditor = try fixture.reopen(pin)
        XCTAssertEqual(decodes, 1)
        try compressedEditor.key(kVK_Return, "\r")
        XCTAssertTrue(pin.cgImage === committed)
        XCTAssertEqual(pin.pinAnnotationState?.assetID, original.assetID)
        XCTAssertEqual(decodes, 1)
    }

    @MainActor
    func testPinSaveCancelAndFailureKeepRedoWhileSuccessCommitsTheMatchingImageAndHistory() throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let pin = try fixture.makeMarkedPin()
        let committed = pin.cgImage
        let entry = try XCTUnwrap(pin.pinAnnotationState).document
        let destination = fixture.directory.appendingPathComponent("pin.png")
        var cancelPanel = true
        let session = fixture.app.makeSessionCoordinator(mode: .pinAnnotation(pin)) { _ in
            guard !cancelPanel else { return nil }
            return .init(url: destination, format: .png, smartPngCompression: false, quality: .balanced)
        }
        defer { session.cancelSession() }
        session.startPinAnnotation()
        let editor = try PinAnnotationEditor(session)

        try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
        try editor.key(kVK_ANSI_S, "s", modifiers: [.command, .shift])
        waitForSave(fixture.app)
        XCTAssertEqual(session.phase, .editing)
        XCTAssertTrue(pin.cgImage === committed)
        XCTAssertEqual(pin.pinAnnotationState?.document, entry)
        try editor.key(kVK_ANSI_Z, "z", modifiers: [.command, .shift])
        XCTAssertLessThan(try editor.previewPixel(at: CGPoint(x: 130, y: 85)).g, 50)

        cancelPanel = false
        fixture.app.saves.writeOriginal = { _, _, complete in complete(.failure(CocoaError(.fileWriteUnknown))) }
        fixture.app.saves.reportFailure = { _, _ in }
        try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
        try editor.key(kVK_ANSI_S, "s", modifiers: [.command, .shift])
        waitForSave(fixture.app)
        XCTAssertEqual(session.phase, .editing)
        XCTAssertTrue(pin.cgImage === committed)
        XCTAssertEqual(pin.pinAnnotationState?.document, entry)
        try editor.key(kVK_ANSI_Z, "z", modifiers: [.command, .shift])
        XCTAssertLessThan(try editor.previewPixel(at: CGPoint(x: 130, y: 85)).g, 50)

        fixture.app.saves.writeOriginal = isolatedPNGWriter(registry: fixture.directory.appendingPathComponent("owners"))
        let selection = try XCTUnwrap(editor.canvas.selection)
        try editor.button(.tool(.ellipse))
        try editor.drag(from: CGPoint(x: selection.minX + 30, y: selection.minY + 45),
                        to: CGPoint(x: selection.minX + 80, y: selection.minY + 70))
        try editor.key(kVK_ANSI_S, "s", modifiers: [.command, .shift])
        waitForSave(fixture.app)
        XCTAssertEqual(session.phase, .terminated)
        XCTAssertEqual(pin.pinAnnotationState?.document.objects.count, 2)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(destination as CFURL, nil))
        let exported = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(PixelBufferRGBA(cgImage: exported), PixelBufferRGBA(cgImage: pin.cgImage))

        let cleanDestination = fixture.directory.appendingPathComponent("clean.png")
        fixture.app.saves.chooseDestination = { _ in
            .init(url: cleanDestination, format: .png, smartPngCompression: false, quality: .balanced)
        }
        let reopened = try fixture.reopen(pin)
        try reopened.key(kVK_ANSI_Z, "z", modifiers: .command)
        try reopened.key(kVK_ANSI_Z, "z", modifiers: .command)
        try reopened.key(kVK_ANSI_S, "s", modifiers: [.command, .shift])
        waitForSave(fixture.app)
        XCTAssertEqual(reopened.session.phase, .terminated)
        XCTAssertNil(pin.pinAnnotationState)
        XCTAssertEqual(try pixel(in: pin.cgImage, at: CGPoint(x: 130, y: 85)).g, 255)
    }

    @MainActor
    func testEscapeUsesNetChangesAndCancellationKeepsTheEntryRedoBranch() throws {
        let fixture = try PinAnnotationFixture { $0.confirmCancel = true }
        defer { fixture.cleanUp() }
        let capture = try fixture.capture()
        try capture.button(.tool(.rect))
        try capture.drag(from: CGPoint(x: 145, y: 150), to: CGPoint(x: 225, y: 195))
        try capture.drag(from: CGPoint(x: 240, y: 180), to: CGPoint(x: 295, y: 220))
        try capture.key(kVK_ANSI_Z, "z", modifiers: .command)
        try capture.button(.pin)
        let pin = try XCTUnwrap(fixture.app.pinManager.windows.first)
        let entry = try XCTUnwrap(pin.pinAnnotationState).document
        XCTAssertEqual(entry.redoStack.count, 1)

        var editor = try fixture.reopen(pin)
        try editor.key(kVK_Escape, "\u{1b}")
        XCTAssertEqual(editor.session.phase, .terminated)
        guard editor.session.phase == .terminated else { return }

        editor = try fixture.reopen(pin)
        let selection = try XCTUnwrap(editor.canvas.selection)
        try editor.click(at: CGPoint(x: selection.minX + 130, y: selection.minY + 85))
        try editor.key(kVK_Escape, "\u{1b}")
        XCTAssertEqual(editor.session.phase, .terminated)

        editor = try fixture.reopen(pin)
        try editor.button(.tool(.ellipse))
        try editor.drag(from: CGPoint(x: selection.minX + 40, y: selection.minY + 35),
                        to: CGPoint(x: selection.minX + 85, y: selection.minY + 65))
        try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
        try editor.key(kVK_Escape, "\u{1b}")
        XCTAssertEqual(editor.session.phase, .terminated)

        editor = try fixture.reopen(pin)
        try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
        try editor.key(kVK_Escape, "\u{1b}")
        XCTAssertEqual(editor.session.phase, .editing)
        try editor.key(kVK_Escape, "\u{1b}")
        XCTAssertEqual(editor.session.phase, .terminated)
        XCTAssertEqual(pin.pinAnnotationState?.document, entry)

        editor = try fixture.reopen(pin)
        try editor.key(kVK_ANSI_Z, "z", modifiers: [.command, .shift])
        try editor.key(kVK_Return, "\r")
        XCTAssertEqual(pin.pinAnnotationState?.document.objects.count, 2)
    }

    private func pixel(in image: CGImage, at point: CGPoint) throws -> RGBAColor {
        try XCTUnwrap(PixelBufferRGBA(cgImage: image)).pixel(x: Int(point.x), y: Int(point.y))
    }
}

@MainActor
final class PinAnnotationFixture {
    let directory: URL
    let board: NSPasteboard
    let app: AirSnipAppController
    let screen: NSScreen
    let config: AirSnipConfig
    let crop = CGRect(x: 40, y: 65, width: 300, height: 225)

    init(pasteboard: NSPasteboard? = nil, configure: (inout AirSnipConfig) -> Void = { _ in }) throws {
        _ = NSApplication.shared
        board = pasteboard ?? .withUniqueName()
        screen = try XCTUnwrap(NSScreen.main)
        let temporary = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        directory = temporary.appendingPathComponent("reversible-pin-\(UUID())")
        var config = AirSnipConfig()
        config.pinAnnotationCoversDesktop = false
        config.pinHistoryLimit = 0
        config.confirmCancel = false
        config.defaultFillEnabled = true
        config.activeColorIndex = 1
        config.compressClipboardPng = false
        config.smartPngCompression = false
        config.showCompletionToast = false
        config.lastSaveDirectory = directory.path
        configure(&config)
        self.config = config
        let configURL = directory.appendingPathComponent("config.json")
        try config.save(to: configURL)
        app = AirSnipAppController(configURL: configURL, pinPasteboard: board)
        app.saves.chooseDestination = { _ in
            XCTFail("Tests must supply a temporary destination rather than opening a native save panel")
            return nil
        }
    }

    func cleanUp() {
        app.activeCaptureSession?.cancelSession()
        app.pinManager.closeAll()
        board.releaseGlobally()
        try? FileManager.default.removeItem(at: directory)
    }

    func capture(image: CGImage? = nil, backingScale: Double = 1, selection: CGRect? = nil) throws -> PinAnnotationEditor {
        let size = CGSize(width: 650, height: 430)
        let base = try image ?? whiteImage(width: Int(size.width * backingScale), height: Int(size.height * backingScale))
        let frame = CGRect(origin: screen.visibleFrame.origin, size: size)
        let snapshot = CapturedScreenSnapshot(
            screen: screen, frameInGlobalAppKit: frame,
            frameTopDown: ASRect(x: 0, y: 0, width: size.width, height: size.height),
            cgImage: base, backingScale: backingScale, windowsLocalTopDown: []
        )
        let session = app.makeSessionCoordinator(mode: .normalCapture)
        session.startWithSnapshots([snapshot])
        let editor = try PinAnnotationEditor(session)
        let crop = selection ?? crop
        try editor.drag(from: crop.origin, to: CGPoint(x: crop.maxX, y: crop.maxY))
        return editor
    }

    func whiteImage(width: Int, height: Int) throws -> CGImage {
        try XCTUnwrap(PixelBufferRGBA(width: width, height: height,
                                     rgba: [UInt8](repeating: 255, count: width * height * 4)).makeCGImage())
    }

    func reopen(_ pin: PinWindowController) throws -> PinAnnotationEditor {
        pin.requestAnnotation()
        return try PinAnnotationEditor(XCTUnwrap(app.activeCaptureSession))
    }

    func reopenAfterDecoding(_ pin: PinWindowController) async throws -> PinAnnotationEditor {
        pin.requestAnnotation()
        let session = try XCTUnwrap(app.activeCaptureSession)
        let deadline = ContinuousClock.now + .seconds(5)
        while session.phase == .openingPin, ContinuousClock.now < deadline { await Task.yield() }
        return try PinAnnotationEditor(session)
    }

    func makeMarkedPin() throws -> PinWindowController {
        let editor = try capture()
        try editor.button(.tool(.rect))
        try editor.drag(from: CGPoint(x: 145, y: 150), to: CGPoint(x: 225, y: 195))
        try editor.button(.pin)
        return try XCTUnwrap(app.pinManager.windows.last)
    }

    var coldRoot: URL { app.configURL.deletingPathExtension().appendingPathExtension("pin-cold") }

    func coldPinFiles() -> [URL] {
        let files = FileManager.default.enumerator(at: coldRoot, includingPropertiesForKeys: nil)
        return (files?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "png" }
    }

    func drainPinWriter() async {
        await withCheckedContinuation { done in
            app.pinManager.annotationCompressionQueue.async { DispatchQueue.main.async { done.resume() } }
        }
    }

    func drainPinReader() async {
        await withCheckedContinuation { done in
            app.pinManager.coldStore.readQueue.async { DispatchQueue.main.async { done.resume() } }
        }
    }

    func enableShrunkenSpill(schedulingWith schedule: @escaping (DispatchTimeInterval, DispatchWorkItem) -> Void) {
        app.pinManager.visibleSpill = .init(schedule: schedule, publishCopy: { [weak app] source, annotation in
            guard let app else { return nil }
            return app.deferredClipboard.publish(source, annotation: annotation, to: app.pinManager.pasteboard,
                                                 config: app.config, mode: .promised)
        })
    }

    func showHiddenPin(_ pin: PinWindowController) async throws {
        app.pinManager.changeVisibility(.showAll)
        let deadline = ContinuousClock.now + .seconds(5)
        while !pin.window.isVisible, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(pin.window.isVisible)
        if !pin.window.isVisible { throw CocoaError(.fileReadUnknown) }
    }

    func waitForCompression(file: StaticString = #filePath, line: UInt = #line) {
        let finished = XCTestExpectation(description: "PNG queue and main-thread handoff drained")
        app.pinManager.annotationCompressionQueue.async { DispatchQueue.main.async { finished.fulfill() } }
        XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 5), .completed, file: file, line: line)
    }

    var historyRoot: URL { OutputService.pinHistoryRootURL(for: config) }

    func pressF3() async {
        await withCheckedContinuation { done in app.triggerPinOrRestore { done.resume() } }
    }

    func finishHistoryWrites() async {
        await withCheckedContinuation { done in app.pinManager.finishHistoryWrites { done.resume() } }
    }

    func historyFiles() throws -> [URL] {
        let dates = try FileManager.default.contentsOfDirectory(at: historyRoot, includingPropertiesForKeys: nil)
        XCTAssertEqual(dates.count, 1)
        let day = try XCTUnwrap(dates.first)
        XCTAssertNotNil(day.lastPathComponent.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression))
        return try FileManager.default.contentsOfDirectory(at: day, includingPropertiesForKeys: nil)
    }
}

@MainActor
struct PinAnnotationEditor {
    let session: CaptureSessionCoordinator
    let window: NSWindow
    let canvas: OverlayCanvasView

    init(_ session: CaptureSessionCoordinator) throws {
        self.session = session
        waitForPinOpening(session)
        window = try XCTUnwrap(NSApp.windows.first { session.activeWindowNumbers.contains($0.windowNumber) })
        canvas = try XCTUnwrap(window.captureCanvas)
    }

    func button(_ slot: ToolbarSlot) throws {
        try button(id: slot.key)
    }

    func button(id: String) throws {
        canvas.display()
        let rect = try XCTUnwrap(canvas.toolbarItemRect(id: id), "Missing toolbar button \(id)")
        try click(at: CGPoint(x: rect.midX, y: rect.midY))
    }

    func click(at point: CGPoint, count: Int = 1) throws {
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: point, count: count))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: point, count: count))
    }

    func drag(from start: CGPoint, to end: CGPoint) throws {
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: start))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, at: end))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: end))
    }

    func key(_ code: Int, _ characters: String, modifiers: NSEvent.ModifierFlags = []) throws {
        canvas.keyDown(with: try keyEvent(code, characters, modifiers: modifiers))
    }

    func keyEvent(_ code: Int, _ characters: String, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(code)
        ))
    }

    func previewPixel(at point: CGPoint) throws -> RGBAColor {
        let rect = try XCTUnwrap(canvas.selection).cgRect
        let bitmap = try XCTUnwrap(canvas.bitmapImageRepForCachingDisplay(in: rect))
        canvas.cacheDisplay(in: rect, to: bitmap)
        let image = try XCTUnwrap(bitmap.cgImage)
        let pixels = try XCTUnwrap(PixelBufferRGBA(cgImage: image))
        return pixels.pixel(x: Int(point.x * CGFloat(image.width) / rect.width),
                            y: Int(point.y * CGFloat(image.height) / rect.height))
    }

    func renderedPixel(at point: CGPoint, deviceScale: Double) throws -> RGBAColor {
        let selection = try XCTUnwrap(canvas.selection).cgRect
        let width = Int(ceil(selection.width * deviceScale))
        let height = Int(ceil(selection.height * deviceScale))
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: Double(height))
        context.scaleBy(x: deviceScale, y: -deviceScale)
        context.translateBy(x: -selection.minX, y: -selection.minY)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        canvas.draw(selection)
        NSGraphicsContext.restoreGraphicsState()
        let pixels = try XCTUnwrap(context.makeImage().flatMap(PixelBufferRGBA.init(cgImage:)))
        return pixels.pixel(x: Int((point.x - selection.minX) * deviceScale), y: Int((point.y - selection.minY) * deviceScale))
    }

    func location(on pin: PinWindowController, x: Double, y: Double) -> CGPoint {
        let displayedImage = pin.projectedImageFrame
        let global = CGPoint(x: displayedImage.minX + x * pin.zoomScale, y: displayedImage.maxY - y * pin.zoomScale)
        return canvas.convert(window.convertPoint(fromScreen: global), from: nil)
    }

    private func mouse(_ type: NSEvent.EventType, at point: CGPoint, count: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: canvas.convert(point, to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: count, pressure: 1
        ))
    }
}

@MainActor
private func waitForPinOpening(_ session: CaptureSessionCoordinator) {
    let deadline = Date().addingTimeInterval(5)
    while session.phase == .openingPin, Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
}
