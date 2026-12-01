import AppKit
import CoreImage
import ImageIO

enum OCRFileImage {
    static func load(_ url: URL, beforeRasterizing: @escaping @Sendable () -> Void = {}) async throws -> CGImage {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let source = CGImageSourceCreateWithURL(url as CFURL, nil)
            let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
            let orientation = properties?[kCGImagePropertyOrientation] as? Int32 ?? 1
            beforeRasterizing()
            try Task.checkCancellation()
            let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            let pixels = source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, options) }
                ?? NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            guard let pixels else { throw CocoaError(.fileReadCorruptFile) }
            let upright = CIImage(cgImage: pixels).oriented(forExifOrientation: orientation)
            guard let result = CIContext().createCGImage(upright, from: upright.extent, format: .RGBA8,
                    colorSpace: CGColorSpace(name: CGColorSpace.sRGB), deferred: false) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return result
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
