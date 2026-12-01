import CoreGraphics
import AirSnipCore

/// One display-local, top-down pixel grid for the frozen selection and every live frame.
struct LongshotCrop {
    let sourceRect: CGRect
    let width, height: Int
    let selection, region: PixelRect

    static func accepts(_ selection: ASRect) -> Bool { selection.width >= 24 && selection.height >= 24 }

    static func pixels(_ rect: CGRect, scale: CGFloat) -> PixelRect {
        let x = Int((rect.minX * scale).rounded()), y = Int((rect.minY * scale).rounded())
        return PixelRect(x: x, y: y, width: Int((rect.maxX * scale).rounded()) - x,
                         height: Int((rect.maxY * scale).rounded()) - y)
    }

    init(viewportOnScreen: CGRect, origin: CGPoint, scale: CGFloat, contextOnDisplay: CGRect, hasScrollArea: Bool) {
        let local = viewportOnScreen.offsetBy(dx: -origin.x, dy: -origin.y)
        let output = Self.pixels(local, scale: scale)
        let context = contextOnDisplay.isEmpty ? output : Self.pixels(contextOnDisplay, scale: scale)
        let x = min(context.x, output.x), y = min(context.y, output.y)
        let union = PixelRect(x: x, y: y, width: max(context.maxX, output.maxX) - x,
                              height: max(context.maxY, output.maxY) - y)
        // ScreenCaptureKit samples whole points without fractional-rect rescaling.
        sourceRect = CGRect(x: CGFloat(x)/scale, y: CGFloat(y)/scale, width: CGFloat(union.width)/scale,
                            height: CGFloat(union.height)/scale).integral
        let capture = Self.pixels(sourceRect, scale: scale)
        width = capture.width
        height = capture.height
        func relative(_ r: PixelRect) -> PixelRect {
            PixelRect(x: r.x-capture.x, y: r.y-capture.y, width: r.width, height: r.height)
        }
        selection = relative(output)
        region = relative(hasScrollArea ? context : union)
    }

    func frame(_ pixels: PixelBufferRGBA, position: Double?,
               measurement: LongshotScrollMeasurement?) -> LongshotCaptureSource.Frame? {
        guard pixels.width == width, pixels.height == height, let image = pixels.cropped(to: selection),
              image.width == selection.width, image.height == selection.height else { return nil }
        return .init(image: image, context: .init(image: pixels, selection: selection, scrollRegion: region),
                     position: position, measurement: measurement)
    }
}
