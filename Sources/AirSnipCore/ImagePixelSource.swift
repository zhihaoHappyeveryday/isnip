import CoreGraphics

/// Immutable source. A crop exists only for the duration of a read, never as the backing of a cached raster.
public struct ImagePixelSource {
    public let image: CGImage
    public var width: Int { image.width }
    public var height: Int { image.height }

    public init(_ image: CGImage) { self.image = image }

    public func pixels(in rect: PixelRect) -> PixelBufferRGBA? {
        let region = rect.clamped(toWidth: width, height: height)
        guard !region.isEmpty,
              let crop = image.cropping(to: CGRect(x: region.x, y: region.y, width: region.width, height: region.height))
        else { return nil }
        return PixelBufferRGBA(cgImage: crop)
    }
}
