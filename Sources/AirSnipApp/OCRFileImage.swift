import AppKit
import CoreImage
import ImageIO

enum OCRFileImage {
    static func load(_ url: URL, beforeRasterizing: @escaping @Sendable () -> Void = {}) async throws -> CGImage {
        try await load(FileHandle(forReadingFrom: url), beforeRasterizing: beforeRasterizing)
    }

    static func load(_ file: FileHandle, beforeRasterizing: @escaping @Sendable () -> Void = {}) async throws -> CGImage {
        let worker = Task.detached(priority: .userInitiated) {
            defer { try? file.close() }
            try Task.checkCancellation()
            guard let bytes = try file.readToEnd() else { throw CocoaError(.fileReadCorruptFile) }
            let source = CGImageSourceCreateWithData(bytes as CFData, nil)
            let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
            let orientation = properties?[kCGImagePropertyOrientation] as? Int32 ?? 1
            beforeRasterizing()
            try Task.checkCancellation()
            let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            let pixels = source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, options) }
                ?? NSImage(data: bytes)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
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
