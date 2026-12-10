import AppKit
import Carbon
import SwiftUI
import XCTest
@testable import AirSnipApp
@testable import AirSnipCore

@MainActor
final class ClipboardHandoffTests: XCTestCase {
    func testColdF3WaitsForAdmissionAndRetriesAnUnreadableDraftWithoutTakingHistory() async throws {
        let fixture = try PinAnnotationFixture { $0.pinHistoryLimit = 4; $0.pinMaxCount = 1 }
        defer { fixture.cleanUp() }
        let app = fixture.app
        let pins = app.pinManager
        let source = try fixture.makeMarkedPin()
        await fixture.drainPinWriter()
        source.closeSelf()
        await fixture.finishHistoryWrites()
        let manifestURL = ClosedPinHistory.manifestURL(for: app.configURL)
        let manifest = try Data(contentsOf: manifestURL)
        // Use the real copy path from another annotated pin, with an already-compressed base.
        let visible = try fixture.makeMarkedPin()
        await fixture.drainPinWriter()
        let state = try XCTUnwrap(visible.pinAnnotationState)
        let expected = state.assetID
        guard case .compressedPNG(let originalPNG) = state.baseImage else { return XCTFail("Expected a hot PNG backing") }
        pins.encodeAnnotationBase = { _ in XCTFail("Do not re-encode a copied PNG"); return nil }
        let revision = fixture.board.changeCount
        visible.copyToClipboard()
        XCTAssertEqual(fixture.board.changeCount, revision + 1)
        await fixture.drainPinWriter()
        let coldFile = try XCTUnwrap(fixture.coldPinFiles().first)
        XCTAssertEqual(try Data(contentsOf: coldFile), originalPNG)

        let readGate = DispatchSemaphore(value: 0)
        pins.coldStore.readQueue.async { readGate.wait() }
        let rejected = expectation(description: "Capacity rejection does not queue a cold read")
        app.triggerPinOrRestore { rejected.fulfill() }
        await fulfillment(of: [rejected], timeout: 3)
        readGate.signal()
        XCTAssertEqual(pins.windows.count, 1)
        XCTAssertTrue(pins.windows.first === visible)

        app.updateConfig { $0.pinMaxCount = 2 }
        let held = fixture.directory.appendingPathComponent("withheld.png")
        try FileManager.default.moveItem(at: coldFile, to: held)
        await fixture.pressF3()
        XCTAssertEqual(pins.windows.count, 1, "A missing base never silently opens a flat copy")
        XCTAssertEqual(try Data(contentsOf: manifestURL), manifest)
        try FileManager.default.moveItem(at: held, to: coldFile)
        await fixture.pressF3()
        let clone = try XCTUnwrap(pins.windows.last)
        XCTAssertFalse(clone === visible)
        XCTAssertEqual(clone.pinAnnotationState?.assetID, expected)
        XCTAssertEqual(PixelBufferRGBA(cgImage: clone.cgImage), PixelBufferRGBA(cgImage: visible.cgImage))
        XCTAssertEqual(clone.backingScale, visible.backingScale)
        XCTAssertEqual(try Data(contentsOf: manifestURL), manifest)
        let editor = try await fixture.reopenAfterDecoding(clone)
        try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
        try editor.key(kVK_ANSI_Z, "z", modifiers: [.command, .shift])
        try editor.key(kVK_Return, "\r")
        XCTAssertEqual(clone.pinAnnotationState?.document, visible.pinAnnotationState?.document)
        XCTAssertEqual(fixture.board.changeCount, revision + 1)
    }

    func testColdF3RejectsAReplacedPublicationOrAnEarlierQuit() async throws {
        for quit in [false, true] {
            let fixture = try PinAnnotationFixture()
            defer { fixture.cleanUp() }
            let app = fixture.app
            let manager = app.pinManager
            let a = try publishDraft(fixture)
            await fixture.drainPinWriter()
            XCTAssertNil(a.base)
            let heldFile = try XCTUnwrap(fixture.coldPinFiles().first)
            let gate = DispatchSemaphore(value: 0)
            manager.coldStore.readQueue.async { gate.wait() }
            defer { gate.signal() }
            let prepared = expectation(description: "F3 reached the real cold offer at the head of the queue")
            let readOffer = app.readClipboardOffer
            app.readClipboardOffer = { board, version, previous in
                guard let offer = readOffer(board, version, previous) else { return nil }
                return OutputService.ClipboardOffer(copyID: offer.copyID, version: version, estimatedBytes: offer.estimatedBytes) {
                    prepared.fulfill()
                    return offer.prepare()
                }
            }
            let done = expectation(description: "Stale F3 completed once")
            app.triggerPinOrRestore { done.fulfill() }
            await fulfillment(of: [prepared], timeout: 3)
            XCTAssertEqual(manager.count, 0)
            app.readClipboardOffer = readOffer
            let newAsset: UUID?
            if quit {
                app.beginQuit()
                manager.finishQuit(false)
                newAsset = nil
            } else {
                newAsset = try publishDraft(fixture).assetID
                await fixture.drainPinWriter()
            }
            gate.signal()
            await fulfillment(of: [done], timeout: 3)
            XCTAssertEqual(manager.count, 0, "Neither a stale cold read nor a vetoed quit can publish a pin")
            let deadline = ContinuousClock.now + .seconds(3)
            while FileManager.default.fileExists(atPath: heldFile.path), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: heldFile.path))
            await fixture.pressF3()
            XCTAssertEqual(manager.count, 1)
            XCTAssertEqual(manager.windows.first?.pinAnnotationState?.assetID, newAsset)
        }
    }

    func testUnwritableColdDirectoryStillLetsF3PickUpTheOriginalDraft() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let obstruction = Data("not a directory".utf8)
        try obstruction.write(to: fixture.coldRoot)
        let revision = fixture.board.changeCount
        let probe = try publishDraft(fixture)
        await fixture.drainPinWriter()
        XCTAssertNotNil(probe.base)
        XCTAssertEqual(try Data(contentsOf: fixture.coldRoot), obstruction)
        await fixture.pressF3()
        let pin = try XCTUnwrap(fixture.app.pinManager.windows.first)
        XCTAssertEqual(pin.pinAnnotationState?.assetID, probe.assetID)
        let editor = try await fixture.reopenAfterDecoding(pin)
        try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
        try editor.key(kVK_ANSI_Z, "z", modifiers: [.command, .shift])
        try editor.key(kVK_Escape, "\u{1b}")
        XCTAssertEqual(fixture.board.changeCount, revision + 1)
    }

    func testCopyAndF3ReopenTwoIndependentStrokes() async throws {
        enum Action: CaseIterable { case done, enter, keypad, commandC, controlC, doubleClick }
        for action in Action.allCases {
            let fixture = try PinAnnotationFixture()
            defer { fixture.cleanUp() }
            let capture = try fixture.capture()
            try capture.button(.tool(.rect))
            try capture.drag(from: CGPoint(x: 145, y: 150), to: CGPoint(x: 225, y: 195))
            try capture.drag(from: CGPoint(x: 240, y: 180), to: CGPoint(x: 295, y: 220))
            let initialRevision = fixture.board.changeCount
            var sequence: [String] = []
            let publish = try XCTUnwrap(capture.session.copyOutput)
            capture.session.copyOutput = { output, scale in
                XCTAssertFalse(capture.window.isVisible)
                sequence.append("publish")
                publish(output, scale)
            }
            capture.session.onSessionEnded = { sequence.append("end") }
            switch action {
            case .done: try capture.button(.copy)
            case .enter: try capture.key(kVK_Return, "\r")
            case .keypad: try capture.key(kVK_ANSI_KeypadEnter, "\u{3}")
            case .commandC: try capture.key(kVK_ANSI_C, "c", modifiers: .command)
            case .controlC: try capture.key(kVK_ANSI_C, "c", modifiers: .control)
            case .doubleClick: try capture.click(at: CGPoint(x: 110, y: 110), count: 2)
            }
            XCTAssertEqual(sequence, ["publish", "end"])
            XCTAssertEqual(fixture.board.changeCount, initialRevision + 1)
            let revision = fixture.board.changeCount
            if action == .done {
                let menu = NSMenu()
                fixture.app.menuNeedsUpdate(menu)
                let item = try XCTUnwrap(menu.items.first { $0.action.map(NSStringFromSelector) == "menuPinOrRestore" })
                XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
            } else {
                fixture.app.hotkeyManager.onTrigger?(.pin)
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while fixture.app.pinManager.count == 0, ContinuousClock.now < deadline { await Task.yield() }
            let pin = try XCTUnwrap(fixture.app.pinManager.windows.first)
            XCTAssertLessThan(try XCTUnwrap(PixelBufferRGBA(cgImage: pin.cgImage)).pixel(x: 130, y: 85).g, 50)
            let editor = try await fixture.reopenAfterDecoding(pin)
            try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
            XCTAssertGreaterThan(try editor.previewPixel(at: CGPoint(x: 225, y: 135)).g, 240)
            XCTAssertLessThan(try editor.previewPixel(at: CGPoint(x: 130, y: 85)).g, 50)
            try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
            XCTAssertGreaterThan(try editor.previewPixel(at: CGPoint(x: 130, y: 85)).g, 240)
            try editor.key(kVK_ANSI_Z, "z", modifiers: [.command, .shift])
            try editor.key(kVK_Return, "\r")
            XCTAssertEqual(pin.pinAnnotationState?.document.objects.count, 1)
            XCTAssertEqual(fixture.board.changeCount, revision)
        }
    }

    func testPinCopySurvivesCapacityRejectionAndSourceEdits() async throws {
        let fixture = try PinAnnotationFixture { $0.pinMaxCount = 1 }
        defer { fixture.cleanUp() }
        let manager = fixture.app.pinManager
        let source = try fixture.makeMarkedPin()
        await drainCompression(fixture)
        let saved = try XCTUnwrap(source.pinAnnotationState)
        source.copyToClipboard()
        await fixture.pressF3()
        XCTAssertEqual(manager.count, 1)
        let edit = try await fixture.reopenAfterDecoding(source)
        try edit.key(kVK_ANSI_Z, "z", modifiers: .command)
        try edit.key(kVK_Return, "\r")
        XCTAssertNil(source.pinAnnotationState)
        fixture.app.updateConfig { $0.pinMaxCount = 2 }
        await fixture.pressF3()
        let clone = try XCTUnwrap(manager.windows.last)
        XCTAssertFalse(clone === source)
        XCTAssertEqual(clone.pinAnnotationState?.document, saved.document)
        guard case .compressedPNG? = clone.pinAnnotationState?.baseImage else { return XCTFail("Expected shared PNG") }
        await fixture.pressF3()
        XCTAssertEqual(manager.count, 2)
    }

    func testSlotSpillReleasesTheRawCropAndF3ReusesTheBytes() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        var encodes = 0
        fixture.app.pinManager.encodeAnnotationBase = { image in
            encodes += 1
            return PinBaseImagePNG.encode(image)
        }
        let probe = try publishDraft(fixture)
        await drainCompression(fixture)
        XCTAssertNil(probe.base)
        XCTAssertEqual(fixture.coldPinFiles().count, 1)
        XCTAssertEqual(encodes, 1)
        await fixture.pressF3()
        let pin = try XCTUnwrap(fixture.app.pinManager.windows.last)
        XCTAssertEqual(pin.pinAnnotationState?.assetID, probe.assetID)
        guard case .compressedPNG? = pin.pinAnnotationState?.baseImage else { return XCTFail("Expected compressed draft") }
        await drainCompression(fixture)
        XCTAssertEqual(encodes, 1)
    }

    func testOddNSImageFallbackKeepsPointSizeAndOnlyHandsOffMatchingDecodedPixels() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        fixture.app.writeClipboardImage = { image, scale, config, board, published in
            OutputService.copyImageToClipboard(image, backingScale: scale, config: config, to: board,
                encodePNG: { _, _ in throw CocoaError(.coderInvalidValue) },
                write: { $0.writeObjects([$1]) }, onPublished: published)
        }
        for scale in [1.0, 1.5, 2.0] {
            let before = fixture.board.changeCount
            let probe = try publishDraft(fixture, scale: scale)
            XCTAssertEqual(fixture.board.changeCount, before + 1)
            let size = try XCTUnwrap(NSImage(pasteboard: fixture.board)).size
            XCTAssertEqual(size.width, 31 / scale, accuracy: 0.5)
            XCTAssertEqual(size.height, 23 / scale, accuracy: 0.5)
            let clip = try XCTUnwrap(OutputService.readPinFromClipboard(from: fixture.board, excluding: nil))
            await fixture.pressF3()
            let pin = try XCTUnwrap(fixture.app.pinManager.windows.last)
            XCTAssertEqual(pin.cgImage.width, clip.cgImage.width)
            XCTAssertEqual(pin.cgImage.height, clip.cgImage.height)
            XCTAssertEqual(pin.pinAnnotationState?.assetID, clip.cgImage.width == 31 && clip.cgImage.height == 23 ? probe.assetID : nil)
            XCTAssertEqual(fixture.board.changeCount, before + 1)
            pin.closeSelf()
        }
    }

    func testMismatchedDecodedRasterDiscardsDraftEvenWhenThePhysicalReceiptMatches() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let manager = fixture.app.pinManager
        manager.annotationCompressionQueue.suspend()
        defer { manager.annotationCompressionQueue.resume() }
        let probe = try publishDraft(fixture)
        let wrong = try fixture.whiteImage(width: 32, height: 23)
        let read = fixture.app.readClipboardOffer
        fixture.app.readClipboardOffer = { board, version, previous in
            guard let offer = read(board, version, previous) else { return nil }
            return OutputService.ClipboardOffer(copyID: offer.copyID, version: offer.version, estimatedBytes: nil) {
                (cgImage: wrong, pointSize: CGSize(width: 32, height: 23), copyID: offer.copyID, originalText: nil, isTextPreviewClipped: false)
            }
        }
        await fixture.pressF3()
        let pin = try XCTUnwrap(manager.windows.first)
        XCTAssertTrue(pin.cgImage === wrong)
        XCTAssertNil(pin.pinAnnotationState)
        XCTAssertNil(probe.base)
    }

    func testLegacyReplacementAndIndependentCropFailureOnlyDeliverFlatPixels() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        for legacy in [false, true] {
            let capture = try fixture.capture()
            try capture.button(.tool(.rect))
            try capture.drag(from: CGPoint(x: 145, y: 150), to: CGPoint(x: 225, y: 195))
            if legacy {
                let forward = try XCTUnwrap(capture.session.onCompleteCopy)
                let different = try fixture.whiteImage(width: 300, height: 225)
                capture.session.onCompleteCopy = { _, scale in forward(different, scale) }
            } else {
                capture.session.copyCropPixels = { _ in nil }
            }
            let bake = capture.session.bakeAnnotations
            var renders = 0
            capture.session.bakeAnnotations = { raw, objects, origin, scale in
                renders += 1
                return bake(raw, objects, origin, scale)
            }
            try capture.button(.copy)
            await fixture.pressF3()
            let pin = try XCTUnwrap(fixture.app.pinManager.windows.last)
            XCTAssertEqual(renders, 1)
            XCTAssertNil(pin.pinAnnotationState)
            let green = try XCTUnwrap(PixelBufferRGBA(cgImage: pin.cgImage)).pixel(x: 130, y: 85).g
            XCTAssertEqual(green, legacy ? 255 : 0, accuracy: 3)
            pin.closeSelf()
        }
    }

    func testF3InvalidatesTheBoundBoardBeforeLookingAtHistoryOrCapacity() async throws {
        let fixture = try PinAnnotationFixture { $0.pinMaxCount = 1 }
        defer { fixture.cleanUp() }
        let manager = fixture.app.pinManager
        let board = fixture.board
        manager.annotationCompressionQueue.suspend()
        defer { manager.annotationCompressionQueue.resume() }
        let existing = try fixture.whiteImage(width: 12, height: 8)
        XCTAssertTrue(manager.createPin(cgImage: existing, backingScale: 1, preferredScreenOriginAppKit: nil, config: fixture.config))
        for kind in ["empty", "unsupported", "text", "identical PNG"] {
            let probe = try publishDraft(fixture)
            let png = try XCTUnwrap(board.data(forType: .png))
            board.clearContents()
            switch kind {
            case "unsupported": board.setData(Data([42]), forType: .init("test.other"))
            case "text": board.setString("native copy", forType: .string)
            case "identical PNG": board.setData(png, forType: .png)
            default: break
            }
            XCTAssertNotNil(probe.base, "External writes are not polled")
            let finished = expectation(description: kind)
            fixture.app.triggerPinOrRestore { finished.fulfill() }
            XCTAssertNil(probe.base, "Must release before queued admission: \(kind)")
            await fulfillment(of: [finished], timeout: 5)
            XCTAssertEqual(manager.count, 1)
        }
    }

    func testQueuedAAndOtherBoardWithTheSameRevisionCannotBorrowOrClearB() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let other = NSPasteboard.withUniqueName()
        defer { other.releaseGlobally() }
        let manager = fixture.app.pinManager
        manager.annotationCompressionQueue.suspend()
        defer { manager.annotationCompressionQueue.resume() }
        let a = try publishDraft(fixture)
        let frozen = expectation(description: "A accepted as a flat pin")
        fixture.app.triggerPinOrRestore { frozen.fulfill() }
        let b = try publishDraft(fixture, publicImage: fixture.whiteImage(width: 31, height: 23))
        XCTAssertNil(a.base)
        let png = try XCTUnwrap(fixture.board.data(forType: .png))
        for _ in 0..<max(0, fixture.board.changeCount - other.changeCount) { other.clearContents() }
        other.setData(png, forType: .png)
        XCTAssertEqual(other.changeCount, fixture.board.changeCount)
        await fulfillment(of: [frozen], timeout: 5)
        XCTAssertEqual(manager.count, 1)
        let frozenPin = try XCTUnwrap(manager.windows.last)
        XCTAssertNil(frozenPin.pinAnnotationState)
        XCTAssertEqual(try XCTUnwrap(PixelBufferRGBA(cgImage: frozenPin.cgImage)).pixel(x: 0, y: 0).a, 0)
        await withCheckedContinuation { done in fixture.app.triggerPinOrRestore(from: other) { done.resume() } }
        XCTAssertEqual(manager.count, 2)
        XCTAssertNil(manager.windows.last?.pinAnnotationState)
        XCTAssertNotNil(b.base)
        await fixture.pressF3()
        let latest = try XCTUnwrap(manager.windows.last)
        XCTAssertEqual(latest.pinAnnotationState?.assetID, b.assetID)
        XCTAssertEqual(try XCTUnwrap(PixelBufferRGBA(cgImage: latest.cgImage)).pixel(x: 0, y: 0).r, 255)
    }

    func testCompressorAloneObservesExternalCopyEvenIfEncodingFailed() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let manager = fixture.app.pinManager
        for fails in [true, false] {
            manager.annotationCompressionQueue.suspend()
            manager.encodeAnnotationBase = { fails ? nil : PinBaseImagePNG.encode($0) }
            let probe = try publishDraft(fixture)
            fixture.board.clearContents()
            fixture.board.setString("new text", forType: .string)
            manager.annotationCompressionQueue.resume()
            await drainCompression(fixture)
            XCTAssertNil(probe.base)
            await fixture.pressF3()
            let pin = try XCTUnwrap(manager.windows.last)
            XCTAssertEqual(pin.originalText, "new text")
            XCTAssertNil(pin.pinAnnotationState)
            pin.closeSelf()
        }
    }

    func testPublicationFailuresAndReentryDoNotReclaimAnOldDraft() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let board = fixture.board
        let manager = fixture.app.pinManager
        manager.annotationCompressionQueue.suspend()
        defer { manager.annotationCompressionQueue.resume() }
        let write = fixture.app.writeClipboardImage
        for clearsBoard in [false, true] {
            let old = try publishDraft(fixture)
            let revision = board.changeCount
            fixture.app.writeClipboardImage = { image, scale, config, board, published in
                OutputService.copyImageToClipboard(image, backingScale: scale, config: config, to: board,
                    encodePNG: { image, scale in
                        XCTAssertNil(old.base, "Must invalidate before encoding")
                        return try ImageEncoder.encode(image, format: .png, scale: scale)
                    }, prepareItem: { item, png in clearsBoard && item.setData(png, forType: .png) },
                    write: { _, _ in false }, onPublished: { XCTFail("Failed write reported success") })
            }
            let failed = try publishDraft(fixture)
            XCTAssertNil(failed.base)
            XCTAssertEqual(board.changeCount, revision + (clearsBoard ? 1 : 0))
            if !clearsBoard {
                await fixture.pressF3()
                XCTAssertEqual(manager.count, 1)
                XCTAssertNil(manager.windows.first?.pinAnnotationState)
                manager.windows.first?.closeSelf()
            }
            fixture.app.writeClipboardImage = write
        }

        // Nested preparation fails before clearing: the outer physical revision still matches.
        fixture.app.writeClipboardImage = { image, scale, config, board, published in
            write(image, scale, config, board) {
                _ = OutputService.copyImageToClipboard(image, backingScale: scale, config: config, to: board,
                    encodePNG: { try ImageEncoder.encode($0, format: .png, scale: $1) }, prepareItem: { _, _ in false },
                    write: { _, _ in XCTFail(); return false }, onPublished: nil)
                published?()
            }
        }
        let stale = try publishDraft(fixture)
        XCTAssertNil(stale.base)
        await fixture.pressF3()
        XCTAssertNil(manager.windows.last?.pinAnnotationState)
    }

    func testFailedEncodeKeepsRawUntilAcceptanceAndQuitVetoCannotReviveIt() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let manager = fixture.app.pinManager
        manager.encodeAnnotationBase = { _ in nil }
        let first = try publishDraft(fixture)
        await drainCompression(fixture)
        XCTAssertNotNil(first.base)
        await fixture.pressF3()
        let pin = try XCTUnwrap(manager.windows.last)
        guard case .raw? = pin.pinAnnotationState?.baseImage else { return XCTFail("Failed encode lost the raw crop") }
        manager.annotationCompressionQueue.suspend()
        let pending = try publishDraft(fixture)
        fixture.app.beginQuit()
        XCTAssertNil(pending.base)
        manager.finishQuit(false)
        manager.annotationCompressionQueue.resume()
        await drainCompression(fixture)
        await fixture.pressF3()
        XCTAssertNil(manager.windows.last?.pinAnnotationState)
        XCTAssertEqual(pin.pinAnnotationState?.assetID, first.assetID)
    }

    func testInlineCommitAndFractionalRetinaCropNormalizeUndoAndRedoFrames() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let capture = try fixture.capture(backingScale: 2, selection: CGRect(x: 40.75, y: 65.25, width: 300, height: 225))
        try capture.button(.tool(.number))
        try capture.click(at: CGPoint(x: 180, y: 170))
        try capture.click(at: CGPoint(x: 180, y: 170), count: 2)
        let number = try XCTUnwrap(capture.window.firstResponder as? NSTextView)
        number.insertText("42", replacementRange: NSRange(location: 0, length: number.string.utf16.count))
        try capture.button(.copy)
        await fixture.pressF3()
        let pin = try XCTUnwrap(fixture.app.pinManager.windows.last)
        let state = try XCTUnwrap(pin.pinAnnotationState)
        XCTAssertEqual(state.pixelWidth, 600)
        XCTAssertEqual(state.pixelsPerPoint, CGSize(width: 2, height: 2))
        let marker = try XCTUnwrap(state.document.objects.first)
        guard case let .number(center, _, value, _) = marker.kind else { return XCTFail("Expected edited number") }
        XCTAssertEqual(center, ASPoint(139.5, 105))
        XCTAssertEqual(value, 42)
        XCTAssertEqual(state.document.undoStack.last?.first?.id, marker.id)
        pin.closeSelf()

        let image = try fixture.whiteImage(width: 2000, height: 800)
        let session = fixture.app.makeSessionCoordinator(mode: .standaloneImageEdit(image, 1, fixture.screen))
        session.startStandaloneImageEdit(cgImage: image, backingScale: 1, screen: fixture.screen,
                                         frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let edit = try PinAnnotationEditor(session)
        let rect = try XCTUnwrap(edit.canvas.selection)
        try edit.button(.tool(.text))
        try edit.click(at: CGPoint(x: rect.minX + 40, y: rect.minY + 55))
        let field = try XCTUnwrap(edit.window.firstResponder as? NSTextView)
        field.insertText("copied inline", replacementRange: field.selectedRange())
        try edit.button(.copy)
        await fixture.pressF3()
        let standalone = try XCTUnwrap(fixture.app.pinManager.windows.last)
        let draft = try XCTUnwrap(standalone.pinAnnotationState)
        XCTAssertEqual(draft.pixelWidth, 2000)
        XCTAssertEqual(draft.pixelsPerPoint.width, 2000 / 704.0, accuracy: 0.0001)
        guard case let .text(origin, text, _, _, _, _, _, _, _) = try XCTUnwrap(draft.document.objects.first).kind else {
            return XCTFail("Expected committed text")
        }
        XCTAssertEqual(text, "copied inline")
        XCTAssertEqual(origin.x, 40, accuracy: 0.1)
    }

    func testOCRAndSettingsCopyActionsInvalidateBeforeReturningToTheirUI() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let board = fixture.board
        let queue = fixture.app.pinManager.annotationCompressionQueue
        queue.suspend()
        defer { queue.resume() }
        let write: (String) -> Bool = { OutputService.copyStringToClipboard($0, to: board) }
        let ocr = OCRBubbleManager(recognizeImage: { _, _, _ in .init(rawText: "OCR text", paragraphText: "OCR text") },
                                   writeText: write)
        defer { ocr.dismiss() }
        for automatic in [true, false] {
            let probe = try publishDraft(fixture)
            var config = fixture.config
            config.ocr.autoCopy = automatic
            ocr.recognizeAndPresent(rawSelectionImage: try fixture.whiteImage(width: 12, height: 8), anchorScreenPoint: nil, config: config)
            let deadline = ContinuousClock.now + .seconds(5)
            while ocr.isRecognizing, ContinuousClock.now < deadline { await Task.yield() }
            if !automatic {
                XCTAssertNotNil(probe.base)
                ocr.copyCurrentText()
            }
            XCTAssertEqual(board.string(forType: .string), "OCR text")
            XCTAssertNil(probe.base)
        }
        let probe = try publishDraft(fixture)
        let restoreAX = LocalAccessibility.enable()
        defer { restoreAX() }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 120, height: 80),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MagpieCopyButton(value: "settings path", write: write)
            .accessibilityIdentifier("settings-copy"))
        window.orderFrontRegardless()
        defer { window.close() }
        var button: NSObject?
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            await Task.yield()
            button = LocalAccessibility.matches(in: window) { LocalAccessibility.value("accessibilityIdentifier", on: $0) as? String == "settings-copy" }.first
        } while button == nil && ContinuousClock.now < deadline
        XCTAssertTrue((try XCTUnwrap(button) as AnyObject).accessibilityPerformPress?() ?? false)
        XCTAssertEqual(board.string(forType: .string), "settings path")
        XCTAssertNil(probe.base)
    }

    func testColorOriginalTextAndBothLongshotPublicationsClearTheSlotOnce() throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let manager = fixture.app.pinManager
        manager.annotationCompressionQueue.suspend()
        defer { manager.annotationCompressionQueue.resume() }
        let base = try fixture.whiteImage(width: 64, height: 80)
        let pixels = try XCTUnwrap(PixelBufferRGBA(cgImage: base))
        var starts: [UUID] = []
        let observation = NotificationCenter.default.addObserver(forName: OutputService.publicationBegan, object: nil, queue: nil) {
            if let token = $0.object as? UUID { starts.append(token) }
        }
        defer { NotificationCenter.default.removeObserver(observation) }
        let publish = fixture.app.writeClipboardImage
        fixture.app.writeClipboardImage = { image, scale, config, board, published in
            let before = starts.count
            let receipt = publish(image, scale, config, board, published)
            XCTAssertEqual(starts.count, before + 1)
            XCTAssertEqual(receipt?.token, starts.last)
            return receipt
        }
        for action in ["original", "color", "longshot copy", "longshot save"] {
            let probe = try publishDraft(fixture)
            let before = starts.count
            switch action {
            case "original":
                XCTAssertTrue(manager.createPin(cgImage: base, backingScale: 1, preferredScreenOriginAppKit: nil,
                                                config: fixture.config, originalText: "original"))
                manager.windows.last?.copyOriginalText()
            case "color":
                let session = fixture.app.makeSessionCoordinator(mode: .normalCapture)
                XCTAssertTrue(session.writeColorToClipboard("#123456"))
            default:
                let app = fixture.app
                let session = app.makeLongshotSession(screen: fixture.screen, viewportTopDown: .init(x: 0, y: 0, width: 64, height: 80),
                    initialCrop: pixels, targetWindow: nil, forceAutoScroll: false, chooseSaveDestination: { _ in nil })
                app.registerLongshotSession(session)
                if action == "longshot save" {
                    session.finishAndSave(forceDialog: true)
                    waitForSave(app)
                } else {
                    session.finishAndCopy()
                }
            }
            XCTAssertEqual(starts.count, before + 1, action)
            XCTAssertNil(probe.base, action)
        }
    }

    func testRewriteThatDeduplicatesStillInvalidatesThePhysicalSlot() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let board = fixture.board
        let manager = fixture.app.pinManager
        manager.annotationCompressionQueue.suspend()
        defer { manager.annotationCompressionQueue.resume() }
        _ = try publishDraft(fixture)
        let original = board.changeCount
        let id = try XCTUnwrap(OutputService.readPinFromClipboard(from: board, excluding: nil)).copyID
        await fixture.pressF3()
        let pending = try publishDraft(fixture)
        let png = try XCTUnwrap(board.data(forType: .png))
        let revision = board.clearContents()
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setData(png, forType: .png))
        XCTAssertTrue(item.setPropertyList(["bootSessionID": id.bootSessionID.uuidString, "pasteboardName": board.name.rawValue,
                                            "changeCount": revision, "originalChangeCount": original],
                                           forType: .init("io.zzusec.airsnip.clipboard-rewrite")))
        XCTAssertTrue(board.writeObjects([item]))
        XCTAssertEqual(OutputService.clipboardCopyID(for: board, currentRevision: revision), id)
        let done = expectation(description: "Deduplicated F3 returned to history")
        fixture.app.triggerPinOrRestore { done.fulfill() }
        XCTAssertNil(pending.base)
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(manager.count, 1)
    }

    func testOversizedPreflightAndFinalReservationLeaveTheDraftAndHistoryRetryable() async throws {
        let fixture = try PinAnnotationFixture { $0.pinHistoryLimit = 4 }
        defer { fixture.cleanUp() }
        let app = fixture.app
        let manager = app.pinManager
        let small = try fixture.whiteImage(width: 19, height: 9)
        XCTAssertTrue(manager.createPin(cgImage: small, backingScale: 1, preferredScreenOriginAppKit: nil, config: app.config))
        manager.windows.last?.closeSelf()
        await fixture.finishHistoryWrites()
        // Same small raster geometry; the decoded stride alone exceeds the admission budget.
        let padded = try XCTUnwrap(CGContext(data: nil, width: 31, height: 23, bitsPerComponent: 8, bytesPerRow: 12 * 1024 * 1024,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        XCTAssertGreaterThan(padded.bytesPerRow * padded.height, PixelCost.budget)
        XCTAssertTrue(manager.createPin(cgImage: padded, backingScale: 1, preferredScreenOriginAppKit: nil, config: app.config))
        let blocker = try XCTUnwrap(manager.windows.last)
        let read = app.readClipboardOffer
        let probe = try publishDraft(fixture)
        for preflight in [true, false] {
            var prepares = 0
            app.readClipboardOffer = { board, version, previous in
                guard let offer = read(board, version, previous) else { return nil }
                return OutputService.ClipboardOffer(copyID: offer.copyID, version: version, estimatedBytes: preflight ? Int.max : 0) {
                    prepares += 1
                    return (cgImage: padded, pointSize: CGSize(width: 31, height: 23), copyID: offer.copyID, originalText: nil, isTextPreviewClipped: false)
                }
            }
            await fixture.pressF3()
            XCTAssertEqual(prepares, preflight ? 0 : 1)
            XCTAssertEqual(manager.count, 1)
            XCTAssertTrue(manager.windows.first === blocker)
        }
        app.readClipboardOffer = read
        // Retire the oversized backing without introducing another history record.
        blocker.updateImage(small)
        await fixture.pressF3()
        XCTAssertEqual(manager.count, 2)
        XCTAssertEqual(manager.windows.last?.pinAnnotationState?.assetID, probe.assetID)
        await fixture.pressF3()
        XCTAssertEqual(manager.count, 3)
        XCTAssertEqual(manager.windows.last?.cgImage.width, 19)
        XCTAssertNil(manager.windows.last?.pinAnnotationState)
        manager.closeAll()
        await fixture.finishHistoryWrites()
    }

    func testInFlightEncodeCannotOverwriteASecondCopyOfTheSameAsset() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let manager = fixture.app.pinManager
        manager.encodeAnnotationBase = { _ in nil }
        let source = try fixture.makeMarkedPin()
        await drainCompression(fixture)
        let asset = try XCTUnwrap(source.pinAnnotationState?.assetID)
        let started = expectation(description: "First clipboard encode inside ImageIO boundary")
        let gate = DispatchSemaphore(value: 0)
        var encodes = 0
        manager.encodeAnnotationBase = { image in
            encodes += 1
            if encodes == 1 {
                started.fulfill()
                guard gate.wait(timeout: .now() + 5) == .success else { return nil }
                return PinBaseImagePNG.encode(image)
            }
            return nil
        }
        source.copyToClipboard()
        await fulfillment(of: [started], timeout: 5)
        let shortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: source.window.windowNumber, context: nil, characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: UInt16(kVK_ANSI_C)))
        source.window.contentView?.keyDown(with: shortcut)
        source.closeSelf()
        gate.signal()
        await drainCompression(fixture)
        await fixture.pressF3()
        let clone = try XCTUnwrap(manager.windows.last)
        XCTAssertEqual(clone.pinAnnotationState?.assetID, asset)
        guard case .raw? = clone.pinAnnotationState?.baseImage else { return XCTFail("Late successful encode replaced the new raw draft") }
        await drainCompression(fixture)
        XCTAssertEqual(encodes, 3, "Two publications and the accepting window have separate jobs")
    }

    func testFailureToOwnTheWrittenRevisionNeverReturnsAReceipt() throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let board = fixture.board
        let image = try fixture.whiteImage(width: 31, height: 23)
        var successes = 0
        let receipt = OutputService.copyImageToClipboard(image, backingScale: 1, config: fixture.config, to: board,
            encodePNG: { try ImageEncoder.encode($0, format: .png, scale: $1) }, write: { board, object in
                XCTAssertTrue(board.writeObjects([object]))
                board.clearContents()
                board.setString("new owner", forType: .string)
                return true
            }, onPublished: { successes += 1 })
        XCTAssertNil(receipt)
        XCTAssertEqual(successes, 1)
        XCTAssertEqual(board.string(forType: .string), "new owner")
    }

    func testEmptyAndUndoneCapturesKeepOnlyTheirPublicImage() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        var encodes = 0
        fixture.app.pinManager.encodeAnnotationBase = { _ in encodes += 1; return nil }
        for undone in [false, true] {
            let capture = try fixture.capture()
            if undone {
                try capture.button(.tool(.rect))
                try capture.drag(from: CGPoint(x: 145, y: 150), to: CGPoint(x: 225, y: 195))
                try capture.key(kVK_ANSI_Z, "z", modifiers: .command)
            }
            try capture.button(.copy)
            await fixture.pressF3()
            let pin = try XCTUnwrap(fixture.app.pinManager.windows.last)
            XCTAssertNil(pin.pinAnnotationState)
            XCTAssertEqual(try XCTUnwrap(PixelBufferRGBA(cgImage: pin.cgImage)).pixel(x: 130, y: 85).g, 255)
            pin.closeSelf()
        }
        await drainCompression(fixture)
        XCTAssertEqual(encodes, 0)
    }

    func testFloatingPointDraftStaysEditableAfterTheCompressionAttempt() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let flags = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let image = try XCTUnwrap(CGContext(data: nil, width: 31, height: 23, bitsPerComponent: 32,
                                            bytesPerRow: 0, space: space, bitmapInfo: flags)?.makeImage())
        let probe = try publishDraft(fixture, base: image)
        await drainCompression(fixture)
        await fixture.pressF3()
        let state = try XCTUnwrap(fixture.app.pinManager.windows.last?.pinAnnotationState)
        XCTAssertEqual(state.assetID, probe.assetID)
        guard case .raw(let raw) = state.baseImage else { return XCTFail("Floating-point crop was re-encoded") }
        XCTAssertTrue(raw === image)
    }

    func testClonedPinEditsAndCancellationDoNotChangeItsSourceOrClipboard() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let source = try fixture.makeMarkedPin()
        let entry = try XCTUnwrap(source.pinAnnotationState?.document)
        let committed = source.cgImage
        source.copyToClipboard()
        let revision = fixture.board.changeCount
        await fixture.pressF3()
        let clone = try XCTUnwrap(fixture.app.pinManager.windows.last)
        let originalCopy = clone.cgImage
        let cancelled = try await fixture.reopenAfterDecoding(clone)
        try cancelled.key(kVK_ANSI_Z, "z", modifiers: .command)
        try cancelled.key(kVK_Escape, "\u{1b}")
        XCTAssertTrue(clone.cgImage === originalCopy)
        let edit = try await fixture.reopenAfterDecoding(clone)
        try edit.drag(from: edit.location(on: clone, x: 140, y: 105), to: edit.location(on: clone, x: 160, y: 116))
        try edit.key(kVK_Return, "\r")
        let moved = try XCTUnwrap(clone.pinAnnotationState?.document.objects.first)
        XCTAssertEqual(moved.boundingBox, ASRect(x: 125, y: 96, width: 80, height: 45))
        XCTAssertEqual(moved.id, entry.objects.first?.id)
        let clear = try await fixture.reopenAfterDecoding(clone)
        try clear.key(kVK_ANSI_Z, "z", modifiers: .command)
        try clear.key(kVK_ANSI_Z, "z", modifiers: .command)
        try clear.key(kVK_Return, "\r")
        XCTAssertNil(clone.pinAnnotationState)
        XCTAssertTrue(source.cgImage === committed)
        XCTAssertEqual(source.pinAnnotationState?.document, entry)
        XCTAssertEqual(fixture.board.changeCount, revision)
    }

    func testCopyTranslatesRedoFramesAndHonorsThePublicImageOnAdmission() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let capture = try fixture.capture(backingScale: 2, selection: CGRect(x: 40.75, y: 65.25, width: 300, height: 225))
        try capture.button(.tool(.rect))
        try capture.drag(from: CGPoint(x: 145, y: 150), to: CGPoint(x: 225, y: 195))
        try capture.drag(from: CGPoint(x: 240, y: 180), to: CGPoint(x: 295, y: 220))
        try capture.key(kVK_ANSI_Z, "z", modifiers: .command)
        try capture.button(.copy)
        await fixture.pressF3()
        let pin = try XCTUnwrap(fixture.app.pinManager.windows.last)
        let state = try XCTUnwrap(pin.pinAnnotationState)
        XCTAssertEqual(state.document.objects.first?.boundingBox, ASRect(x: 104.5, y: 85, width: 80, height: 45))
        let redo = try XCTUnwrap(state.document.redoStack.last?.last)
        XCTAssertEqual(redo.boundingBox, ASRect(x: 199.5, y: 115, width: 55, height: 40))
        let edit = try await fixture.reopenAfterDecoding(pin)
        try edit.key(kVK_ANSI_Z, "z", modifiers: [.command, .shift])
        try edit.key(kVK_Return, "\r")
        XCTAssertEqual(pin.pinAnnotationState?.document.objects.last, redo)
    }

    func testLateClipboardCompressionAfterAcceptanceOrQuitCannotResurrectADraft() async throws {
        for quit in [false, true] {
            let fixture = try PinAnnotationFixture()
            defer { fixture.cleanUp() }
            let manager = fixture.app.pinManager
            let started = expectation(description: "Clipboard encoder started")
            let gate = DispatchSemaphore(value: 0)
            var calls = 0
            manager.encodeAnnotationBase = { image in
                calls += 1
                guard calls == 1 else { return nil }
                started.fulfill()
                guard gate.wait(timeout: .now() + 5) == .success else { return nil }
                return PinBaseImagePNG.encode(image)
            }
            let probe = try publishDraft(fixture)
            await fulfillment(of: [started], timeout: 5)
            if quit {
                fixture.app.beginQuit()
                manager.finishQuit(false)
            } else {
                await fixture.pressF3()
                let pin = try XCTUnwrap(manager.windows.last)
                guard case .raw? = pin.pinAnnotationState?.baseImage else { return XCTFail("F3 waited for compression") }
                pin.closeSelf()
            }
            gate.signal()
            await drainCompression(fixture)
            XCTAssertNil(probe.base)
            await fixture.pressF3()
            XCTAssertEqual(manager.count, quit ? 1 : 0)
            XCTAssertNil(manager.windows.last?.pinAnnotationState)
        }
    }

    func testMismatchedBaseAtPublicationDoesNotInstallOrCompressADraft() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        fixture.app.pinManager.encodeAnnotationBase = { _ in
            XCTFail("A mismatched draft must never reach the compressor")
            return nil
        }
        let probe = try publishDraft(fixture, base: fixture.whiteImage(width: 32, height: 23))
        XCTAssertNil(probe.base)
        await fixture.pressF3()
        let pin = try XCTUnwrap(fixture.app.pinManager.windows.last)
        XCTAssertEqual(pin.cgImage.width, 31)
        XCTAssertNil(pin.pinAnnotationState)
        await drainCompression(fixture)
    }

    func testWrongCropGeometryDeliversOnlyTheBakedImageToTheCopyCallback() throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let capture = try fixture.capture()
        try capture.button(.tool(.rect))
        try capture.drag(from: CGPoint(x: 145, y: 150), to: CGPoint(x: 225, y: 195))
        let wrong = try fixture.whiteImage(width: 12, height: 8)
        capture.session.copyCropPixels = { _ in wrong }
        var delivered: PinAnnotationOutput?
        capture.session.copyOutput = { output, _ in delivered = output }
        try capture.button(.copy)
        let output = try XCTUnwrap(delivered)
        XCTAssertNil(output.state)
        XCTAssertEqual(output.image.width, 300)
        XCTAssertEqual(try XCTUnwrap(PixelBufferRGBA(cgImage: output.image)).pixel(x: 130, y: 85).g, 0, accuracy: 3)
    }

    private final class DraftProbe {
        weak var base: CGImage?
        let assetID: UUID

        init(_ base: CGImage, _ assetID: UUID) {
            self.base = base
            self.assetID = assetID
        }
    }

    private func publishDraft(
        _ fixture: PinAnnotationFixture, scale: Double = 1, base suppliedBase: CGImage? = nil,
        publicImage: CGImage? = nil
    ) throws -> DraftProbe {
        let base = try suppliedBase ?? fixture.whiteImage(width: 31, height: 23)
        let document = AnnotationDocument()
        document.add(AnnotationObject(style: AnnotationStyle(color: RGBAColor(r: 255, g: 0, b: 0), lineWidth: 2),
                                      kind: .line(from: ASPoint(1, 1), to: ASPoint(8, 8))))
        let state = PinAnnotationState(baseImage: base, pixelsPerPoint: CGSize(width: 1, height: 1), document: document.snapshot)
        let image = try publicImage ?? XCTUnwrap(PixelBufferRGBA(width: 31, height: 23, rgba: Array(repeating: 0, count: 31 * 23 * 4)).makeCGImage())
        let coordinator = fixture.app.makeSessionCoordinator(mode: .normalCapture)
        let publish = try XCTUnwrap(coordinator.copyOutput)
        publish(PinAnnotationOutput(image: image, state: state), scale)
        return DraftProbe(base, state.assetID)
    }

    private func drainCompression(_ fixture: PinAnnotationFixture) async {
        await withCheckedContinuation { done in
            fixture.app.pinManager.annotationCompressionQueue.async { DispatchQueue.main.async { done.resume() } }
        }
    }
}

extension ClipboardHandoffTests {
    func testDeferredF3NeverReadsPublicBytesAndRetriesTheColdOriginal() async throws {
        let fixture = try PinAnnotationFixture { $0.pinMaxCount = 1 }
        defer { fixture.cleanUp() }
        let app = fixture.app
        let source = try fixture.makeMarkedPin()
        let state = try XCTUnwrap(source.pinAnnotationState)
        let image = source.cgImage
        let scale = source.backingScale
        app.readClipboardOffer = { _, _, _ in XCTFail("F3 requested public PNG"); return nil }
        let assets: PinColdStore.Assets? = await withCheckedContinuation { done in
            app.pinManager.coldStore.write(.init(raster: image), encodeBase: { _ in nil }) {
                done.resume(returning: $0)
            }
        }
        let original = try XCTUnwrap(assets?.raster)
        let url = original.url
        let cold = try XCTUnwrap(DeferredClipboard.Source(borrowing: original, scale: scale))
        let start = fixture.board.changeCount
        XCTAssertNotNil(app.deferredClipboard.publish(cold, annotation: .hot(state), to: fixture.board, config: app.config, mode: .promised))
        await fixture.pressF3()
        XCTAssertEqual(app.pinManager.count, 1, "Capacity refusal must not consume the source")
        source.closeSelf()
        await fixture.finishHistoryWrites()
        let saved = url.deletingLastPathComponent().appendingPathComponent("temporarily-unavailable.png")
        try FileManager.default.moveItem(at: url, to: saved)
        await fixture.pressF3()
        XCTAssertEqual(app.pinManager.count, 0, "Unreadable copies must not fall through to history")
        try FileManager.default.moveItem(at: saved, to: url)
        await fixture.pressF3()
        let pin = try XCTUnwrap(app.pinManager.windows.first)
        XCTAssertEqual(pin.pinAnnotationState?.assetID, state.assetID)
        XCTAssertEqual(pin.backingScale, scale)
        XCTAssertTrue(PixelBufferRGBA(cgImage: pin.cgImage) == PixelBufferRGBA(cgImage: image))
        let editor = try await fixture.reopenAfterDecoding(pin)
        try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
        try editor.key(kVK_ANSI_Z, "z", modifiers: [.command, .shift])
        try editor.key(kVK_Return, "\r")
        XCTAssertEqual(pin.pinAnnotationState?.document, state.document)
        XCTAssertEqual(fixture.board.changeCount, start + 1)
        XCTAssertNotNil(fixture.board.data(forType: .png), "Eating F3's recipe must not retire public delivery")
    }
}

extension ClipboardHandoffTests {
    func testDeferredHotF3BorrowsTheOriginalAndKeepsFittedRecipeGeometry() async throws {
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let original = try fixture.makeMarkedPin()
        let image = original.cgImage
        let document = try XCTUnwrap(original.pinAnnotationState?.document)
        let base = try fixture.whiteImage(width: image.width, height: image.height)
        let state = PinAnnotationState(baseImage: base, pixelsPerPoint: CGSize(width: 2.5, height: 2.501), document: document)
        let app = fixture.app
        app.clipboardDeliveryMode = .promised
        app.readClipboardOffer = { _, _, _ in XCTFail("F3 read public bytes for a hot copy"); return nil }
        app.writeClipboardImage = { _, _, _, _, _ in XCTFail("The real copy must use deferred publication"); return nil }
        let before = fixture.board.changeCount
        let session = app.makeSessionCoordinator(mode: .normalCapture)
        try XCTUnwrap(session.copyOutput)(PinAnnotationOutput(image: image, state: state), 2)
        XCTAssertEqual(fixture.board.changeCount, before + 1)
        let start = DispatchTime.now().uptimeNanoseconds
        await fixture.pressF3()
        print("[3C-02] hot F3 to shown pin ms=\(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)")
        let pinned = try XCTUnwrap(app.pinManager.windows.last)
        XCTAssertFalse(pinned === original)
        XCTAssertTrue(pinned.cgImage === image)
        XCTAssertEqual(pinned.pinAnnotationState?.pixelsPerPoint, state.pixelsPerPoint)
        XCTAssertEqual(pinned.pinAnnotationState?.assetID, state.assetID)
        XCTAssertEqual(pinned.backingScale, 2)
    }
}
