import AppKit
import CoreMedia
import CoreVideo
import IOSurface
import ScreenCaptureKit

@MainActor
enum FrozenPreviewFrame {
    // No combination is qualified in the first wave. A matching byte layout is
    // necessary, but doesn't prove that CA avoids staging or releases on exit.
    private static var qualifications: [Qualification] = []

    /// Full-display reader for `displayReaders`. Pass the existing filter (including
    /// its exclusions) and configuration unchanged. The returned image is the only
    /// frame for preview, sampling and output; nil means no frame in this slot.
    static func read(display: CaptureDisplay, filter: SCContentFilter,
                     configuration: SCStreamConfiguration) async -> CGImage? {
        func legacy() async -> CGImage? {
            try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        }

        guard !qualifications.isEmpty, let key = Key(display: display, configuration: configuration),
              let qualification = qualifications.first(where: { $0.key == key }) else { return await legacy() }

        return await readQualified(candidate: {
            let start = ProcessInfo.processInfo.systemUptime
            let sample = try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: configuration)
            guard FirstCapture.frameReadIsCurrent?() == true,
                  let image = borrow(sample, configuration: configuration),
                  image.colorSpace?.copyICCData() as Data? == qualification.frameICC,
                  Key(display: display, configuration: configuration) == key,
                  ProcessInfo.processInfo.systemUptime - start <= qualification.maxLatency else { return nil }
            return image
        }, legacy: legacy, rejected: { qualifications.removeAll { $0.key == key } })
    }

    // The probe can substitute a one-shot reader without changing FirstCapture's
    // slots, timers or cancellation. Neither branch starts a long-lived stream.
    static func readQualified(candidate: () async throws -> CGImage?, legacy: () async -> CGImage?,
                              hasPermission: () -> Bool = CGPreflightScreenCaptureAccess,
                              rejected: () -> Void = {}) async -> CGImage? {
        guard let current = FirstCapture.frameReadIsCurrent else { return await legacy() }
        guard current(), hasPermission() else { return nil }
        do {
            if let image = try await candidate(), current() { return image }
        } catch let error as SCStreamError where error.code == .userDeclined || error.code == .missingEntitlements {
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            // A failed sample can fall back, but only before this slot expires.
        }
        rejected()
        guard current(), hasPermission() else { return nil }
        let image = await legacy()
        return current() ? image : nil
    }

    private struct Qualification {
        let key: Key
        let frameICC: Data
        let maxLatency: TimeInterval
    }

    private struct Key: Equatable {
        let build = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let displayID: CGDirectDisplayID
        let frame: CGRect
        let scale: Double
        let displayICC: Data
        let rotation: Double
        let potentialEDR: CGFloat
        let dimensions: CGSize
        let pixelFormat: OSType
        let colorSpace: String?
        let captureResolution: Int

        @MainActor init?(display: CaptureDisplay, configuration: SCStreamConfiguration) {
            guard isSupported(configuration), configuration.sourceRect.isEmpty, configuration.destinationRect.isEmpty,
                  !configuration.capturesAudio, !configuration.showsCursor,
                  let screen = CaptureDisplay.connected().first(where: { $0.id == display.id }), screen == display,
                  let icc = screen.screen.colorSpace?.cgColorSpace?.copyICCData() else { return nil }
            displayID = display.id
            frame = display.frame
            scale = display.scale
            displayICC = icc as Data
            rotation = CGDisplayRotation(display.id)
            potentialEDR = screen.screen.maximumPotentialExtendedDynamicRangeColorComponentValue
            dimensions = CGSize(width: configuration.width, height: configuration.height)
            pixelFormat = configuration.pixelFormat
            let name: CFString? = configuration.colorSpaceName
            colorSpace = name as String?
            captureResolution = configuration.captureResolution.rawValue
        }
    }

    private static func isSupported(_ configuration: SCStreamConfiguration) -> Bool {
        if #available(macOS 15, *), configuration.captureDynamicRange != .SDR { return false }
        return configuration.pixelFormat == kCVPixelFormatType_32BGRA
    }

    /// Only the packed SDR layout has a candidate view. Do not normalize unsupported
    /// HDR/planar formats to 8-bit or infer an ICC profile from the display name.
    static func borrow(_ sample: CMSampleBuffer, configuration: SCStreamConfiguration) -> CGImage? {
        guard isSupported(configuration), CMSampleBufferDataIsReady(sample),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let pixels = CMSampleBufferGetImageBuffer(sample), !CVPixelBufferIsPlanar(pixels),
              CVPixelBufferGetPixelFormatType(pixels) == configuration.pixelFormat,
              let surface = CVPixelBufferGetIOSurface(pixels)?.takeUnretainedValue(),
              let space = CVImageBufferGetColorSpace(pixels)?.takeUnretainedValue(),
              space.model == .rgb, !CGColorSpaceUsesExtendedRange(space), !CGColorSpaceUsesITUR_2100TF(space),
              space.copyICCData() != nil else { return nil }

        if let transfer = CVBufferCopyAttachment(pixels, kCVImageBufferTransferFunctionKey, nil),
           (transfer as? String) != (kCVImageBufferTransferFunction_sRGB as String) { return nil }

        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        guard width == configuration.width, height == configuration.height,
              stride >= width * 4, stride == IOSurfaceGetBytesPerRow(surface),
              IOSurfaceGetWidth(surface) == width, IOSurfaceGetHeight(surface) == height,
              IOSurfaceGetPlaneCount(surface) == 0, IOSurfaceGetPixelFormat(surface) == configuration.pixelFormat,
              IOSurfaceGetAllocSize(surface) >= stride * height,
              let borrow = LockedPixels(sample, pixels: pixels),
              let address = CVPixelBufferGetBaseAddress(pixels), address == IOSurfaceGetBaseAddress(surface) else { return nil }

        let owner = Unmanaged.passRetained(borrow)
        guard let provider = CGDataProvider(dataInfo: owner.toOpaque(), data: address, size: stride * height,
                                            releaseData: { info, _, _ in Unmanaged<LockedPixels>.fromOpaque(info!).release() }) else {
            owner.release()
            return nil
        }
        let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: format), provider: provider, decode: nil,
                       shouldInterpolate: true, intent: .defaultIntent)
    }

    private final class LockedPixels {
        let sample: CMSampleBuffer
        let pixels: CVPixelBuffer

        init?(_ sample: CMSampleBuffer, pixels: CVPixelBuffer) {
            guard CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return nil }
            self.sample = sample
            self.pixels = pixels
        }

        deinit { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
    }
}
