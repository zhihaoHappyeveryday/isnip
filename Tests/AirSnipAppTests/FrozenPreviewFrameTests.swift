import AppKit
import AirSnipCore
import CoreMedia
import CoreVideo
import IOSurface
import ScreenCaptureKit
import XCTest
@testable import AirSnipApp

@MainActor
final class FrozenPreviewFrameTests: XCTestCase {
    func testPackedSurfaceHasExactICCNativeBytesHEXAndPNG() throws {
        for name in [CGColorSpace.sRGB, CGColorSpace.displayP3] {
            let fixture = try makeSample(colorSpace: name)
            let borrowed = try XCTUnwrap(FrozenPreviewFrame.borrow(fixture.sample, configuration: fixture.config))
            try assertSameFrame(fixture.reference, borrowed)
        }
    }

    func testRejectsWrongSizeIncompleteFramesAndUnqualifiedHDR() throws {
        let fixture = try makeSample(colorSpace: CGColorSpace.sRGB)
        fixture.config.width -= 1
        XCTAssertNil(FrozenPreviewFrame.borrow(fixture.sample, configuration: fixture.config))
        fixture.config.width += 1
        if #available(macOS 15, *) {
            fixture.config.captureDynamicRange = .hdrCanonicalDisplay
            XCTAssertNil(FrozenPreviewFrame.borrow(fixture.sample, configuration: fixture.config))
            fixture.config.captureDynamicRange = .SDR
        }
        let idle = try makeSample(colorSpace: CGColorSpace.sRGB, status: .idle)
        XCTAssertNil(FrozenPreviewFrame.borrow(idle.sample, configuration: idle.config))
    }

    func testSurfaceIsReleasedAfterTheLastPreviewOrDelayedReader() throws {
        let layer = CALayer()
        for _ in 0..<8 {
            var delayed: CGDataProvider?
            let id = try autoreleasepool {
                let fixture = try makeSample(colorSpace: CGColorSpace.sRGB)
                let borrowed = try XCTUnwrap(FrozenPreviewFrame.borrow(fixture.sample, configuration: fixture.config))
                layer.contents = borrowed
                delayed = borrowed.dataProvider
                return fixture.surfaceID
            }
            XCTAssertNotNil(IOSurfaceLookup(id), "Preview and delayed output still have a live surface")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = nil
            CATransaction.commit()
            CATransaction.flush()
            XCTAssertNotNil(IOSurfaceLookup(id), "Closing the preview cannot invalidate a delayed read")
            try autoreleasepool { XCTAssertNotNil(try XCTUnwrap(delayed).data) }
            delayed = nil
            XCTAssertNil(IOSurfaceLookup(id), "No borrower should keep this surface locked across sessions")
        }
    }

    func testFrozenFrameAndFallbackUseTheSameActiveReadAndRespectPermission() async throws {
        let pipeline = FirstCapture()
        let displays = try simulatedDisplays()
        pipeline.displays = { displays }
        let fixture = try makeSample(colorSpace: CGColorSpace.displayP3)
        var calls: [String] = []
        for mode in ["candidate", "fallback", "denied"] {
            let permission = mode != "denied"
            pipeline.enumerate = { _ in
                Dictionary(uniqueKeysWithValues: displays.map { display in
                    (display.id, { @MainActor in
                        let image = await FrozenPreviewFrame.readQualified(candidate: {
                            calls.append("sample")
                            return mode == "candidate" ? FrozenPreviewFrame.borrow(fixture.sample, configuration: fixture.config) : nil
                        }, legacy: {
                            XCTAssertEqual(FirstCapture.frameReadIsCurrent?(), true)
                            calls.append("legacy")
                            return fixture.reference
                        }, hasPermission: { permission })
                        return image.map { self.snapshot(display, image: $0) }
                    } as FirstCapture.FrameRead)
                })
            }
            let result = try await pipeline.capture(displays, pointer: displays[1].frame.origin)
            XCTAssertEqual(result.snapshots.compactMap(\.displayID), permission ? displays.map(\.id) : [])
            XCTAssertEqual(result.hasMissingDisplays, !permission)
            XCTAssertEqual(calls, mode == "candidate" ? ["sample", "sample"] : permission ? ["sample", "legacy", "sample", "legacy"] : [])
            for (snapshot, display) in zip(result.snapshots, displays) {
                XCTAssertEqual(snapshot.frameInGlobalAppKit, display.frame)
                XCTAssertEqual(snapshot.backingScale, display.scale)
                try assertSameFrame(fixture.reference, snapshot.cgImage)
            }
            calls.removeAll()
        }
    }

    func testExpiredSamplesCannotRetryAndOnlyReleaseTheirSlotsOnReturn() async throws {
        let pipeline = FirstCapture(), clock = FeedbackTestClock()
        let displays = try simulatedDisplays()
        pipeline.displays = { displays }
        pipeline.now = { clock.now }
        pipeline.schedule = clock.schedule
        let started = expectation(description: "both physical slots entered the sample reader")
        started.expectedFulfillmentCount = 2
        let drained = expectation(description: "both late replies returned without fallback")
        drained.expectedFulfillmentCount = 2
        var reads: [CheckedContinuation<CGImage?, Never>] = []
        pipeline.enumerate = { _ in
            Dictionary(uniqueKeysWithValues: displays.map { display in
                (display.id, { @MainActor in
                    let image = await FrozenPreviewFrame.readQualified(candidate: {
                        await withCheckedContinuation { reads.append($0); started.fulfill() }
                    }, legacy: {
                        XCTFail("An expired attempt cannot make a fresh framework request")
                        return nil
                    }, hasPermission: { true })
                    XCTAssertNil(image)
                    drained.fulfill()
                    return nil
                } as FirstCapture.FrameRead)
            })
        }
        let task = Task { try await pipeline.capture(displays, pointer: .zero) }
        await fulfillment(of: [started], timeout: 3)
        clock.advance(to: 5)
        do {
            _ = try await task.value
            XCTFail("Deadline must seal the attempt")
        } catch { XCTAssertEqual(error as? FirstCapture.Failure, .timeout) }
        do {
            _ = try await pipeline.capture(displays, pointer: .zero)
            XCTFail("Timed-out physical reads still own the two slots")
        } catch { XCTAssertEqual(error as? FirstCapture.Failure, .busy) }
        for read in reads { read.resume(returning: nil) }
        await fulfillment(of: [drained], timeout: 3)
        pipeline.enumerate = { _ in [:] }
        let result = try await pipeline.capture(displays, pointer: .zero)
        XCTAssertTrue(result.hasMissingDisplays)
    }

    func testS25ScreenCaptureQualificationProbe() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ISNIP_RUN_FROZEN_PREVIEW_PROBE"] == "1", "Opt-in hardware probe")
        let displays = CaptureDisplay.connected()
        let hasPermission = CGPreflightScreenCaptureAccess()
        print("[3B-03] displays=\(displays.map { ($0.frame, $0.scale, $0.screen.maximumPotentialExtendedDynamicRangeColorComponentValue) }) preflight=\(hasPermission)")
        try XCTSkipUnless(hasPermission, "Unqualified: isolated test has no existing TCC grant; use captureImage")

        // Cover the moving desktop with our own static fixture without taking focus.
        let chart = try makeSample(colorSpace: CGColorSpace.displayP3).reference
        let panels = displays.map { display in
            let panel = NSPanel(contentRect: display.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .screenSaver
            panel.ignoresMouseEvents = true
            panel.contentView?.wantsLayer = true
            panel.contentView?.layer?.contents = chart
            panel.orderFrontRegardless()
            return panel
        }
        defer { panels.forEach { $0.orderOut(nil) } }
        CATransaction.flush()
        try await Task.sleep(for: .milliseconds(150))
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        for display in displays {
            guard let scDisplay = content.displays.first(where: { $0.displayID == display.id }) else { continue }
            let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = Int((display.frame.width * display.scale).rounded())
            config.height = Int((display.frame.height * display.scale).rounded())
            config.showsCursor = false
            config.capturesAudio = false
            let pipeline = FirstCapture()
            pipeline.enumerate = { _ in
                [display.id: {
                    await FrozenPreviewFrame.read(display: display, filter: filter, configuration: config)
                        .map { self.snapshot(display, image: $0) }
                }]
            }
            let start = ProcessInfo.processInfo.systemUptime
            let outcome = try await pipeline.capture([display], pointer: display.frame.origin)
            let reference = try XCTUnwrap(outcome.snapshots.first?.cgImage, "The actual reader must fall back for an unqualified configuration")
            let legacyMs = (ProcessInfo.processInfo.systemUptime - start) * 1_000
            let sampleStart = ProcessInfo.processInfo.systemUptime
            let sample = try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config)
            let image = FrozenPreviewFrame.borrow(sample, configuration: config)
            let sampleMs = (ProcessInfo.processInfo.systemUptime - sampleStart) * 1_000
            if let image { try assertSameFrame(reference, image) }
            print("[3B-03] display=\(display.id) legacy_ms=\(legacyMs) sample_ms=\(sampleMs) view=\(image != nil); not qualified without CA staging/lifetime trace")
            if #available(macOS 15, *), display.screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1 {
                let hdr = SCStreamConfiguration(preset: .captureHDRScreenshotCanonicalDisplay)
                hdr.width = config.width
                hdr.height = config.height
                hdr.showsCursor = false
                let frame = try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: hdr)
                XCTAssertNil(FrozenPreviewFrame.borrow(frame, configuration: hdr), "Unsupported native HDR must stay legacy")
            }
        }
    }

    private func assertSameFrame(_ reference: CGImage, _ candidate: CGImage) throws {
        XCTAssertEqual(reference.width, candidate.width)
        XCTAssertEqual(reference.height, candidate.height)
        XCTAssertEqual(reference.bitsPerComponent, candidate.bitsPerComponent)
        XCTAssertEqual(reference.bitmapInfo, candidate.bitmapInfo)
        XCTAssertEqual(reference.colorSpace?.copyICCData() as Data?, candidate.colorSpace?.copyICCData() as Data?)
        let rowBytes = reference.width * reference.bitsPerPixel / 8
        let old = try XCTUnwrap(reference.dataProvider?.data) as Data
        let new = try XCTUnwrap(candidate.dataProvider?.data) as Data
        for row in 0..<reference.height {
            let a = row * reference.bytesPerRow, b = row * candidate.bytesPerRow
            XCTAssertTrue(old[a..<(a + rowBytes)] == new[b..<(b + rowBytes)], "Native row \(row)")
        }
        let region = PixelRect(x: 0, y: 0, width: 11, height: 11)
        let a = try XCTUnwrap(ImagePixelSource(reference).pixels(in: region))
        let b = try XCTUnwrap(ImagePixelSource(candidate).pixels(in: region))
        XCTAssertEqual(a.pixel(x: 0, y: 0).hexString, b.pixel(x: 0, y: 0).hexString)
        XCTAssertTrue(a == b)
        func export(_ image: CGImage) throws -> PixelBufferRGBA {
            let crop = try XCTUnwrap(image.cropping(to: CGRect(x: 2, y: 3, width: 15, height: 7)))
            let data = try XCTUnwrap(NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:]))
            return try XCTUnwrap(NSBitmapImageRep(data: data)?.cgImage.flatMap(PixelBufferRGBA.init(cgImage:)))
        }
        XCTAssertTrue(try export(reference) == export(candidate))
    }

    private func makeSample(colorSpace name: CFString, status: SCFrameStatus = .complete) throws
        -> (sample: CMSampleBuffer, config: SCStreamConfiguration, surfaceID: IOSurfaceID, reference: CGImage) {
        let config = SCStreamConfiguration()
        config.width = 43
        config.height = 19
        config.pixelFormat = kCVPixelFormatType_32BGRA
        var buffer: CVPixelBuffer?
        let properties = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, config.width, config.height, config.pixelFormat, properties, &buffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(buffer)
        let space = try XCTUnwrap(CGColorSpace(name: name))
        CVBufferSetAttachment(pixels, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        CVBufferSetAttachment(pixels, kCVImageBufferICCProfileKey, try XCTUnwrap(space.copyICCData()), .shouldPropagate)
        let id = try IOSurfaceGetID(XCTUnwrap(CVPixelBufferGetIOSurface(pixels)?.takeUnretainedValue()))
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(pixels, []), kCVReturnSuccess)
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
        for y in 0..<config.height {
            for x in 0..<config.width {
                let i = y * stride + x * 4
                bytes[i] = UInt8(truncatingIfNeeded: 7 * y + 9 * x)
                bytes[i + 1] = UInt8(truncatingIfNeeded: 17 * y - 2 * x)
                bytes[i + 2] = UInt8(truncatingIfNeeded: 51 * y + 11 * x)
                bytes[i + 3] = 255
            }
        }
        let data = Data(bytes: bytes, count: stride * config.height)
        XCTAssertEqual(CVPixelBufferUnlockBaseAddress(pixels, []), kCVReturnSuccess)
        let format = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        let reference = try XCTUnwrap(CGImage(width: config.width, height: config.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                              bytesPerRow: stride, space: space, bitmapInfo: format,
                                              provider: XCTUnwrap(CGDataProvider(data: data as CFData)), decode: nil,
                                              shouldInterpolate: true, intent: .defaultIntent))
        var description: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels,
                                                                    formatDescriptionOut: &description), noErr)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var frame: CMSampleBuffer?
        XCTAssertEqual(try CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels,
                                                                    formatDescription: XCTUnwrap(description), sampleTiming: &timing,
                                                                    sampleBufferOut: &frame), noErr)
        let sample = try XCTUnwrap(frame)
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true))
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        let key = SCStreamFrameInfo.status.rawValue as CFString, value = NSNumber(value: status.rawValue)
        CFDictionarySetValue(dictionary, Unmanaged.passUnretained(key).toOpaque(), Unmanaged.passUnretained(value).toOpaque())
        return (sample, config, id, reference)
    }

    private func simulatedDisplays() throws -> [CaptureDisplay] {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        return [CaptureDisplay(id: 80, screen: screen, frame: CGRect(x: -43, y: 0, width: 43, height: 19), scale: 1),
                CaptureDisplay(id: 81, screen: screen, frame: CGRect(x: 0, y: 0, width: 21.5, height: 9.5), scale: 2)]
    }

    private func snapshot(_ display: CaptureDisplay, image: CGImage) -> CapturedScreenSnapshot {
        let frame = display.frame
        return CapturedScreenSnapshot(screen: display.screen, frameInGlobalAppKit: frame,
                                      frameTopDown: ASRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height),
                                      cgImage: image, backingScale: display.scale, windowsLocalTopDown: [], displayID: display.id)
    }
}
