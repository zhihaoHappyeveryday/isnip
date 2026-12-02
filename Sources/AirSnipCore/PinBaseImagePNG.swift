import Foundation
import CoreGraphics
import ImageIO

package enum PinBaseImagePNG {
    package static func encode(_ image: CGImage) -> Data? {
        guard !image.bitmapInfo.contains(.floatComponents) else { return nil }
        return try? ImageEncoder.encode(image, format: .png, smartPngCompression: false)
    }

    package static func matches(_ data: Data, image: CGImage) -> Bool {
        guard let source = source(data, width: image.width, height: image.height),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return false }
        return properties[kCGImagePropertyDepth] as? Int == image.bitsPerComponent
    }

    package static func decode(_ data: Data, width: Int, height: Int) -> CGImage? {
        guard let source = source(data, width: width, height: height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
              image.width == width, image.height == height,
              let colorSpace = image.colorSpace,
              let pixels = image.dataProvider?.data,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let provider = CGDataProvider(data: pixels) else { return nil }
        // Materialize only the decoded raster. The returned image must not retain the PNG source.
        return CGImage(width: width, height: height, bitsPerComponent: image.bitsPerComponent,
                       bitsPerPixel: image.bitsPerPixel, bytesPerRow: image.bytesPerRow, space: colorSpace,
                       bitmapInfo: image.bitmapInfo, provider: provider, decode: image.decode,
                       shouldInterpolate: image.shouldInterpolate, intent: image.renderingIntent)
    }

    private static func source(_ data: Data, width: Int, height: Int) -> CGImageSource? {
        guard PNGMemoryValidation.validate(data), let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyPixelWidth] as? Int == width,
              properties[kCGImagePropertyPixelHeight] as? Int == height else { return nil }
        return source
    }
}
