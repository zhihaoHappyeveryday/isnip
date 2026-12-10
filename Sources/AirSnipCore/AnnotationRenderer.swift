import Foundation
import CoreGraphics
import CoreText
import AppKit

private struct BlurRegion {
    static let tileSize = 256

    let pixels: PixelRect
    let radius: Int
    let origin: ASPoint
    let scale: CGSize

    private init(pixels: PixelRect, radius: Int, origin: ASPoint, scale: CGSize) {
        self.pixels = pixels
        self.radius = radius
        self.origin = origin
        self.scale = scale
    }

    static func sourceGrid(for source: ImagePixelSource, radius: Int, origin: ASPoint, scale: CGSize) -> BlurRegion {
        BlurRegion(pixels: PixelRect(x: 0, y: 0, width: source.width, height: source.height),
                   radius: radius, origin: origin, scale: scale)
    }

    init?(bounds: ASRect, radiusInPoints: Double, source: ImagePixelSource, origin: ASPoint, scale: CGSize) {
        // Map both endpoints so a partly visible source pixel isn't lost to rounding.
        func pixelRange(_ start: Double, _ end: Double, origin: Double, scale: Double, limit: Int) -> Range<Int> {
            let low = ((start - origin) * scale).rounded(.down)
            let high = ((end - origin) * scale).rounded(.up)
            return Int(max(0, min(Double(limit), low)))..<Int(max(0, min(Double(limit), high)))
        }
        let x = pixelRange(bounds.minX, bounds.maxX, origin: origin.x, scale: scale.width, limit: source.width)
        let y = pixelRange(bounds.minY, bounds.maxY, origin: origin.y, scale: scale.height, limit: source.height)
        guard !x.isEmpty, !y.isEmpty else { return nil }
        self.pixels = PixelRect(x: x.lowerBound, y: y.lowerBound, width: x.count, height: y.count)
        self.radius = Int(max(2, min(96, (radiusInPoints * max(1, scale.width * 0.65)).rounded())))
        self.origin = origin
        self.scale = scale
    }

    func destination(for rect: PixelRect) -> CGRect {
        CGRect(x: origin.x + Double(rect.x) / scale.width, y: origin.y + Double(rect.y) / scale.height,
               width: Double(rect.width) / scale.width, height: Double(rect.height) / scale.height)
    }

    func forEachPreviewTile(transform: CGAffineTransform, sourceID: UUID, visible: CGRect, visit: (PreviewTile, CGRect) -> Void) {
        let device = CGRect(x: origin.x, y: origin.y, width: 1 / scale.width, height: 1 / scale.height).applying(transform)
        let grid = BlurGrid(source: sourceID, region: pixels, radius: radius, scaleX: device.width, scaleY: device.height,
                            phaseX: device.minX, phaseY: device.minY, originX: origin.x, originY: origin.y)
        let dx = Double(pixels.width) / Double(grid.width) / scale.width
        let dy = Double(pixels.height) / Double(grid.height) / scale.height
        let projected = destination(for: pixels)
        let clip = visible.intersection(projected)
        guard !clip.isEmpty else { return }
        let startX = max(0, Int(floor((clip.minX - projected.minX) / dx)) / Self.tileSize * Self.tileSize)
        let startY = max(0, Int(floor((clip.minY - projected.minY) / dy)) / Self.tileSize * Self.tileSize)
        let endX = min(grid.width, Int(ceil((clip.maxX - projected.minX) / dx)))
        let endY = min(grid.height, Int(ceil((clip.maxY - projected.minY) / dy)))
        for ty in stride(from: startY, to: endY, by: Self.tileSize) {
            for tx in stride(from: startX, to: endX, by: Self.tileSize) {
                let core = PixelRect(x: tx, y: ty, width: min(grid.width - tx, Self.tileSize), height: min(grid.height - ty, Self.tileSize))
                let dest = CGRect(x: projected.minX + Double(tx) * dx, y: projected.minY + Double(ty) * dy,
                                  width: Double(core.width) * dx, height: Double(core.height) * dy)
                if visible.intersects(dest) { visit(PreviewTile(grid: grid, core: core), dest) }
            }
        }
    }
}

public enum AnnotationRenderer {
    public static func measureText(
        _ text: String,
        fontFamily: String,
        fontSize: Double,
        bold: Bool,
        italic: Bool,
        wrappingWidth: Double? = nil
    ) -> (width: Double, height: Double) {
        let font = resolveNSFont(family: fontFamily, size: CGFloat(fontSize), bold: bold, italic: italic)
        let layout = AnnotationTextLayout(wrappingWidth: wrappingWidth)
        layout.setText(text.isEmpty ? " " : text, font: font, color: .black)
        let size = layout.size
        return (size.width, size.height)
    }

    public static func resolveNSFont(family: String, size: CGFloat, bold: Bool, italic: Bool) -> NSFont {
        var traits: NSFontTraitMask = []
        if bold { traits.insert(.boldFontMask) }
        if italic { traits.insert(.italicFontMask) }

        if let base = NSFont(name: family, size: size) {
            if traits.isEmpty { return base }
            return NSFontManager.shared.convert(base, toHaveTrait: traits)
        }
        let sys = bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)
        if italic {
            return NSFontManager.shared.convert(sys, toHaveTrait: .italicFontMask)
        }
        return sys
    }

    /// Bakes `rawSelection` + `objects` (whose coordinates are in overlay point space) into a pixel-accurate output `CGImage`.
    /// `selectionOrigin` is the top-left of the selection in the same point coordinate space as `objects`,
    /// and `pixelScale` converts points to physical pixels (e.g., 2.0 on Retina).
    public static func bakeOutput(
        rawSelection: CGImage,
        objects: [AnnotationObject],
        selectionOrigin: ASPoint,
        pixelScale: Double
    ) -> CGImage? {
        bakeOutput(
            rawSelection: rawSelection,
            objects: objects,
            selectionOrigin: selectionOrigin,
            pixelsPerPoint: CGSize(width: pixelScale, height: pixelScale)
        )
    }

    public static func bakeOutput(
        rawSelection: CGImage,
        objects: [AnnotationObject],
        selectionOrigin: ASPoint,
        pixelsPerPoint: CGSize
    ) -> CGImage? {
        bakeOutput(rawSelection: rawSelection, objects: objects, selectionOrigin: selectionOrigin,
                   pixelsPerPoint: pixelsPerPoint, blurTile: makeBlurTile)
    }

    private typealias BlurTileRenderer = (PixelBufferRGBA, Int, PixelRect) -> CGImage?

    private static func makeBlurTile(_ pixels: PixelBufferRGBA, radius: Int, core: PixelRect) -> CGImage? {
        BoxBlurEngine.annotationTile(pixels, radius: radius, core: core)?.makeCGImage()
    }

    package static func bakeOutput(
        rawSelection: CGImage, objects: [AnnotationObject], selectionOrigin: ASPoint, pixelsPerPoint: CGSize,
        blurImage: (PixelBufferRGBA, Int) -> CGImage?
    ) -> CGImage? {
        bakeOutput(rawSelection: rawSelection, objects: objects, selectionOrigin: selectionOrigin,
                   pixelsPerPoint: pixelsPerPoint, blurTile: { pixels, radius, core in
            blurImage(pixels, radius)?.cropping(to: CGRect(x: core.x, y: core.y, width: core.width, height: core.height))
        })
    }

    private static func bakeOutput(
        rawSelection: CGImage, objects: [AnnotationObject], selectionOrigin: ASPoint, pixelsPerPoint: CGSize,
        blurTile: BlurTileRenderer
    ) -> CGImage? {
        let outW = rawSelection.width
        let outH = rawSelection.height
        guard outW > 0, outH > 0 else { return nil }
        let source = ImagePixelSource(rawSelection)

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        // Draw base raw image (CGContext default is bottom-left origin, which matches CGImage upright)
        ctx.draw(rawSelection, in: CGRect(x: 0, y: 0, width: outW, height: outH))

        // Map top-down overlay coordinates back to the original image pixels.
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(outH))
        ctx.scaleBy(x: pixelsPerPoint.width, y: -pixelsPerPoint.height)
        ctx.translateBy(x: -CGFloat(selectionOrigin.x), y: -CGFloat(selectionOrigin.y))

        let logicalRect = ASRect(
            x: selectionOrigin.x,
            y: selectionOrigin.y,
            width: Double(outW) / Double(pixelsPerPoint.width),
            height: Double(outH) / Double(pixelsPerPoint.height)
        )

        let complete = renderAnnotations(
            in: ctx,
            objects: objects,
            source: source,
            rawOrigin: selectionOrigin,
            pixelsPerPoint: pixelsPerPoint,
            clipBounds: logicalRect, blurTile: blurTile
        )

        ctx.restoreGState()
        return complete ? ctx.makeImage() : nil
    }

    /// Wraps a 1:1 Retina window image (with transparent rounded corners) in a native macOS-style
    /// soft ambient drop shadow while preserving full RGBA transparency and exact unscaled window pixels.
    public static func applyWindowDropShadow(
        to windowImage: CGImage,
        scale: Double
    ) -> CGImage? {
        let w = windowImage.width
        let h = windowImage.height
        guard w > 0, h > 0 else { return nil }
        let s = max(1.0, scale)
        let padX = Int((34.0 * s).rounded())
        let padTop = Int((22.0 * s).rounded())
        let padBottom = Int((46.0 * s).rounded())
        let outW = w + padX * 2
        let outH = h + padTop + padBottom

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        // CGContext uses bottom-left origin: window sits `padBottom` from bottom and `padTop` from top.
        let drawRect = CGRect(x: padX, y: padBottom, width: w, height: h)
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -CGFloat(10.0 * s)),
            blur: CGFloat(26.0 * s),
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.30)
        )
        ctx.draw(windowImage, in: drawRect)
        ctx.restoreGState()
        return ctx.makeImage()
    }

    /// Draws all annotation objects in top-down point space into `ctx`.
    public static func drawAnnotations(
        in ctx: CGContext,
        objects: [AnnotationObject],
        source: ImagePixelSource?,
        rawOrigin: ASPoint,
        pixelScale: Double,
        clipBounds: ASRect, preview: BlurPreview? = nil
    ) {
        drawAnnotations(
            in: ctx,
            objects: objects,
            source: source,
            rawOrigin: rawOrigin,
            pixelsPerPoint: CGSize(width: pixelScale, height: pixelScale),
            clipBounds: clipBounds, preview: preview
        )
    }

    public static func drawAnnotations(
        in ctx: CGContext,
        objects: [AnnotationObject],
        source: ImagePixelSource?,
        rawOrigin: ASPoint,
        pixelsPerPoint: CGSize,
        clipBounds: ASRect, preview: BlurPreview? = nil
    ) {
        _ = renderAnnotations(in: ctx, objects: objects, source: source, rawOrigin: rawOrigin,
                              pixelsPerPoint: pixelsPerPoint, clipBounds: clipBounds, blurTile: makeBlurTile, preview: preview)
    }

    // A layer's storage may cover only a fragment of the viewport. Derive
    // tile keys from the viewport transform, not from the fragment's origin.
    package static func drawAnnotations(
        in ctx: CGContext, objects: [AnnotationObject], source: ImagePixelSource?, rawOrigin: ASPoint,
        pixelsPerPoint: CGSize, clipBounds: ASRect, preview: BlurPreview?, viewportTransform: CGAffineTransform,
        interactiveBlur: Bool = false
    ) {
        _ = renderAnnotations(in: ctx, objects: objects, source: source, rawOrigin: rawOrigin,
                              pixelsPerPoint: pixelsPerPoint, clipBounds: clipBounds, blurTile: makeBlurTile,
                              preview: preview, viewportTransform: viewportTransform, interactiveBlur: interactiveBlur)
    }

    package static func prepareBlurPreview(
        in ctx: CGContext, objects: [AnnotationObject], source: ImagePixelSource, rawOrigin: ASPoint,
        pixelsPerPoint: CGSize, clipBounds: ASRect, preview: BlurPreview
    ) -> Bool {
        var visibleTiles: [PreviewTile: CGRect] = [:]
        for object in objects {
            guard case let .blur(a, b, radius, _) = object.kind else { continue }
            let bounds = ASRect.between(a, b)
            guard bounds.width >= 2, bounds.height >= 2,
                  let region = BlurRegion(bounds: bounds, radiusInPoints: radius, source: source,
                                          origin: rawOrigin, scale: pixelsPerPoint) else { continue }
            let visible = clipBounds.cgRect.intersection(bounds.cgRect)
            region.forEachPreviewTile(transform: ctx.ctm, sourceID: preview.sourceID, visible: visible) { visibleTiles[$0] = $1 }
        }
        // Keep the committed preview when this viewport cannot warm up without evicting its own tiles.
        let bytes = visibleTiles.keys.reduce(0) { $0 + $1.core.width * $1.core.height * 4 }
        guard bytes <= BlurPreview.byteBudget else { return false }
        var ready = true
        for (tile, dest) in visibleTiles {
            if preview.request(tile, source: source, dest: dest) == nil { ready = false }
        }
        return ready
    }

    private static func renderAnnotations(
        in ctx: CGContext, objects: [AnnotationObject], source: ImagePixelSource?, rawOrigin: ASPoint,
        pixelsPerPoint: CGSize, clipBounds: ASRect, blurTile: BlurTileRenderer,
        preview: BlurPreview? = nil, viewportTransform: CGAffineTransform? = nil, interactiveBlur: Bool = false
    ) -> Bool {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: clipBounds.cgRect)
        let visible = ctx.boundingBoxOfClipPath
        guard !visible.isEmpty else { return true }

        // An offscreen spotlight still dims this tile. Only its hole can be culled.
        let holes = objects.compactMap(spotlightHole)
        if !holes.isEmpty {
            ctx.saveGState()
            ctx.setBlendMode(.normal)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.52))
            ctx.fill(clipBounds.cgRect)
            ctx.setBlendMode(.clear)
            for (box, radius) in holes where box.cgRect.insetBy(dx: -1, dy: -1).intersects(visible) {
                ctx.addPath(roundedPath(box, radius: radius))
                ctx.fillPath()
            }
            ctx.setBlendMode(.normal)
            ctx.endTransparencyLayer()
            ctx.restoreGState()
        }

        var complete = true
        for object in objects where visualBounds(for: object).intersects(visible) {
            if !drawSingleObject(in: ctx, object: object, source: source, rawOrigin: rawOrigin,
                                 pixelsPerPoint: pixelsPerPoint, blurTile: blurTile, preview: preview,
                                 viewportTransform: viewportTransform, interactiveBlur: interactiveBlur) {
                complete = false
            }
        }
        return complete
    }

    /// The object's painted extent, including antialiasing. A spotlight's bound
    /// is its hole; adding or removing the last spotlight affects the whole clip.
    package static func visualBounds(for object: AnnotationObject, projection: AnnotationProjection = .identity,
                                     includeGizmos: Bool = false) -> CGRect {
        let width = object.style.lineWidth
        let box: CGRect
        let pad: CGFloat
        switch object.kind {
        case .arrow(let from, let c1, let c2, let to):
            let shaft = CGMutablePath()
            shaft.move(to: from.cgPoint)
            shaft.addCurve(to: to.cgPoint, control1: c1.cgPoint, control2: c2.cgPoint)
            let head = arrowHead(from: from, c1: c1, c2: c2, to: to, length: AnnotationKind.arrowHeadLength(lineWidth: width))
            box = shaft.boundingBoxOfPath.insetBy(dx: -width * 0.5, dy: -width * 0.5).union(head.boundingBoxOfPath)
            pad = 0
        case .number(_, _, _, let size):
            box = object.boundingBox.cgRect
            pad = AnnotationKind.arrowHeadLength(lineWidth: max(2.5, size * 0.16)) * 1.1
        case .text(_, _, let size, _, _, _, _, _, _):
            // Italics, combining marks and fallback glyphs can overhang the layout box.
            box = object.boundingBox.cgRect
            pad = size
        case .rect, .ellipse, .line, .freehand:
            box = object.boundingBox.cgRect
            pad = width * 0.5
        case .highlight, .blur, .glow:
            box = object.boundingBox.cgRect
            pad = 0
        }
        let ink = box.insetBy(dx: -pad, dy: -pad).applying(projection.transform).insetBy(dx: -1, dy: -1)
        return includeGizmos ? ink.union(gizmoBounds(for: object, projection: projection)) : ink
    }

    package static func gizmoBounds(for object: AnnotationObject, projection: AnnotationProjection) -> CGRect {
        var box = projection.canvasRect(object.boundingBox).cgRect
        let points = [object.cornerHandlePoint, object.curveControlPoints?.c1, object.curveControlPoints?.c2]
        for point in points.compactMap({ $0 }) {
            box = box.union(CGRect(origin: projection.canvasPoint(point).cgPoint, size: .zero))
        }
        return box.insetBy(dx: -12, dy: -12)
    }

    package static func spotlightHole(_ object: AnnotationObject) -> (ASRect, Double)? {
        guard case .glow(let a, let b, let radius) = object.kind else { return nil }
        let box = ASRect.between(a, b)
        return box.width > 0.5 && box.height > 0.5 ? (box, radius) : nil
    }

    private static func roundedPath(_ box: ASRect, radius: Double) -> CGPath {
        let r = min(radius, min(box.width, box.height) * 0.5)
        return CGPath(roundedRect: box.cgRect, cornerWidth: r, cornerHeight: r, transform: nil)
    }

    private static func fillColor(_ color: RGBAColor, alpha: CGFloat) -> CGColor {
        CGColor(srgbRed: CGFloat(color.r) / 255, green: CGFloat(color.g) / 255, blue: CGFloat(color.b) / 255, alpha: alpha)
    }

    private static func drawShape(_ path: CGPath, in ctx: CGContext, color: RGBAColor, width: CGFloat, filled: Bool) {
        ctx.saveGState()
        if filled {
            ctx.addPath(path)
            ctx.setFillColor(fillColor(color, alpha: 0.24))
            ctx.fillPath()
        }
        ctx.addPath(path)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(width)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.restoreGState()
    }

    public static func drawSingleObject(
        in ctx: CGContext,
        object: AnnotationObject,
        source: ImagePixelSource?,
        rawOrigin: ASPoint,
        pixelScale: Double
    ) {
        _ = drawSingleObject(
            in: ctx,
            object: object,
            source: source,
            rawOrigin: rawOrigin,
            pixelsPerPoint: CGSize(width: pixelScale, height: pixelScale), blurTile: makeBlurTile
        )
    }

    private static func drawBlurTile(_ image: CGImage, at rect: CGRect, in ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: rect.size))
        ctx.restoreGState()
    }

    private static func drawSingleObject(
        in ctx: CGContext,
        object: AnnotationObject,
        source: ImagePixelSource?,
        rawOrigin: ASPoint,
        pixelsPerPoint: CGSize, blurTile: BlurTileRenderer,
        preview: BlurPreview? = nil, viewportTransform: CGAffineTransform? = nil, interactiveBlur: Bool = false
    ) -> Bool {
        let color = object.style.color
        let lineW = CGFloat(object.style.lineWidth)

        switch object.kind {
        case .glow:
            // Already composited in the spotlight layer
            break

        case .blur(let a, let b, let blurRadius, let cornerRadius):
            let box = ASRect.between(a, b)
            guard box.width >= 2, box.height >= 2 else { break }
            guard let raw = source, pixelsPerPoint.width.isFinite, pixelsPerPoint.height.isFinite,
                  pixelsPerPoint.width > 0, pixelsPerPoint.height > 0 else { return false }
            guard let region = BlurRegion(bounds: box, radiusInPoints: blurRadius, source: raw,
                                          origin: rawOrigin, scale: pixelsPerPoint) else { break }

            ctx.saveGState()
            ctx.addPath(roundedPath(box, radius: cornerRadius))
            ctx.clip()
            defer { ctx.restoreGState() }
            let visible = ctx.boundingBoxOfClipPath
            if let preview {
                let transform = viewportTransform ?? ctx.ctm
                if interactiveBlur {
                    // Use a stable full-source tile grid during live drags so growing/moving
                    // the box reuses cached tiles instead of cancelling an async worker each frame.
                    let liveGrid = BlurRegion.sourceGrid(for: raw, radius: region.radius, origin: rawOrigin, scale: pixelsPerPoint)
                    liveGrid.forEachPreviewTile(transform: transform, sourceID: preview.sourceID, visible: visible) { key, dest in
                        if let tile = preview.renderImmediately(key, source: raw) {
                            drawBlurTile(tile, at: dest, in: ctx)
                        }
                    }
                    break
                }
                var missing: [CGRect] = []
                region.forEachPreviewTile(transform: transform, sourceID: preview.sourceID, visible: visible) { key, dest in
                    if let tile = preview.request(key, source: raw, dest: dest) {
                        drawBlurTile(tile, at: dest, in: ctx)
                    } else {
                        missing.append(dest)
                    }
                }
                if !missing.isEmpty {
                    let liveGrid = BlurRegion.sourceGrid(for: raw, radius: region.radius, origin: rawOrigin, scale: pixelsPerPoint)
                    for dest in missing {
                        var hasTile = false
                        var allCovered = true
                        liveGrid.forEachPreviewTile(transform: transform, sourceID: preview.sourceID, visible: dest) { key, tileDest in
                            hasTile = true
                            if let tile = preview.cached(key) {
                                ctx.saveGState()
                                ctx.clip(to: dest)
                                drawBlurTile(tile, at: tileDest, in: ctx)
                                ctx.restoreGState()
                            } else {
                                allCovered = false
                            }
                        }
                        if (!hasTile || !allCovered), preview.missingTile == .coverSource {
                            ctx.setFillColor(CGColor(gray: 0.16, alpha: 1))
                            ctx.fill(dest)
                        }
                    }
                }
                break
            }

            let pixels = region.pixels
            let tileSize = BlurRegion.tileSize
            let halo = region.radius * 3
            for ty in stride(from: pixels.y, to: pixels.maxY, by: tileSize) {
                for tx in stride(from: pixels.x, to: pixels.maxX, by: tileSize) {
                    let right = min(tx + tileSize, pixels.maxX)
                    let bottom = min(ty + tileSize, pixels.maxY)
                    let dest = region.destination(for: PixelRect(x: tx, y: ty, width: right - tx, height: bottom - ty))
                    guard visible.intersects(dest) else { continue }
                    let left = max(pixels.x, tx - halo)
                    let top = max(pixels.y, ty - halo)
                    let sample = PixelRect(x: left, y: top, width: min(right + halo, pixels.maxX) - left,
                                           height: min(bottom + halo, pixels.maxY) - top)
                    let core = PixelRect(x: tx - left, y: ty - top, width: right - tx, height: bottom - ty)
                    guard BoxBlurEngine.fitsTile(sample), let samplePixels = raw.pixels(in: sample),
                          let blurred = blurTile(samplePixels, region.radius, core)
                    else { return false }
                    drawBlurTile(blurred, at: dest, in: ctx)
                }
            }

        case .highlight(let a, let b, let cornerRadius):
            let box = ASRect.between(a, b)
            guard box.width >= 1 && box.height >= 1 else { break }
            ctx.saveGState()
            ctx.setBlendMode(.multiply)
            ctx.addPath(roundedPath(box, radius: cornerRadius))
            ctx.setFillColor(fillColor(color, alpha: 0.42))
            ctx.fillPath()
            ctx.restoreGState()

        case .rect(let a, let b, let cornerRadius, let filled):
            let box = ASRect.between(a, b)
            guard box.width >= 1 || box.height >= 1 else { break }
            drawShape(roundedPath(box, radius: cornerRadius), in: ctx, color: color, width: lineW, filled: filled)

        case .ellipse(let a, let b, let filled):
            let box = ASRect.between(a, b)
            guard box.width >= 1 && box.height >= 1 else { break }
            drawShape(CGPath(ellipseIn: box.cgRect, transform: nil), in: ctx, color: color, width: lineW, filled: filled)

        case .line(let from, let to):
            ctx.saveGState()
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineW)
            ctx.setLineCap(.round)
            ctx.move(to: from.cgPoint)
            ctx.addLine(to: to.cgPoint)
            ctx.strokePath()
            ctx.restoreGState()

        case .arrow(let from, let c1, let c2, let to):
            drawCubicArrow(in: ctx, from: from, c1: c1, c2: c2, to: to, color: color.cgColor, lineWidth: Double(lineW))

        case .freehand(let stroke):
            let pts = stroke.points
            guard !pts.isEmpty else { break }
            ctx.saveGState()
            ctx.translateBy(x: stroke.offset.x, y: stroke.offset.y)
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineW)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            if pts.count == 1 {
                let p = pts[0]
                ctx.setFillColor(color.cgColor)
                ctx.fillEllipse(in: CGRect(x: p.x - Double(lineW) * 0.5, y: p.y - Double(lineW) * 0.5, width: Double(lineW), height: Double(lineW)))
            } else {
                ctx.addPath(stroke.path)
                ctx.addLine(to: pts[pts.count - 1].cgPoint)
                ctx.strokePath()
            }
            ctx.restoreGState()

        case .number(let center, let tip, let n, let fontSize):
            let badgeR = AnnotationKind.badgeRadius(fontSize: fontSize, number: n)
            ctx.saveGState()
            // Leader arrow if dragged outside badge
            let dist = center.distance(to: tip)
            if dist > badgeR + 6.0 {
                let dx = (tip.x - center.x) / dist
                let dy = (tip.y - center.y) / dist
                let start = ASPoint(center.x + dx * (badgeR - 1.0), center.y + dy * (badgeR - 1.0))
                let c1 = ASPoint.lerp(start, tip, t: 1.0 / 3.0)
                let c2 = ASPoint.lerp(start, tip, t: 2.0 / 3.0)
                drawCubicArrow(
                    in: ctx,
                    from: start,
                    c1: c1,
                    c2: c2,
                    to: tip,
                    color: color.cgColor,
                    lineWidth: max(2.5, fontSize * 0.16)
                )
            }
            // Filled badge circle + subtle white outline for contrast on any background
            let circleRect = CGRect(x: center.x - badgeR, y: center.y - badgeR, width: badgeR * 2, height: badgeR * 2)
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: circleRect)
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.88))
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: circleRect)

            // Contrast-aware label color (black on very bright swatches like white, white otherwise)
            let lum = 0.299 * Double(color.r) + 0.587 * Double(color.g) + 0.114 * Double(color.b)
            let textCol = lum > 205 ? NSColor.black : NSColor.white
            let numStr = "\(n)"
            let font = NSFont.monospacedDigitSystemFont(ofSize: CGFloat(fontSize * 0.85), weight: .bold)
            drawUprightString(
                in: ctx,
                text: numStr,
                font: font,
                color: textCol,
                centeredAt: center
            )
            ctx.restoreGState()

        case .text(let pos, let text, let fontSize, let fontFamily, let bold, let italic, _, _, let wrap):
            guard !text.isEmpty else { break }
            func makeLayout() -> AnnotationTextLayout {
                let font = resolveNSFont(family: fontFamily, size: CGFloat(fontSize), bold: bold, italic: italic)
                let layout = AnnotationTextLayout(wrappingWidth: wrap)
                layout.setText(text, font: font, color: color.nsColor)
                return layout
            }
            let key = AnnotationTextLayoutCache.Key(text: text, family: fontFamily, size: fontSize, bold: bold, italic: italic,
                                          width: wrap, color: color)
            let layout = preview?.textLayouts.layout(id: object.id, key: key, make: makeLayout) ?? makeLayout()
            layout.draw(in: ctx, at: pos)
        }
        return true
    }

    private static func drawCubicArrow(
        in ctx: CGContext,
        from: ASPoint,
        c1: ASPoint,
        c2: ASPoint,
        to: ASPoint,
        color: CGColor,
        lineWidth: Double
    ) {
        let pts = CubicCurve.flatten(p0: from, p1: c1, p2: c2, p3: to)
        let headLen = AnnotationKind.arrowHeadLength(lineWidth: lineWidth)
        ctx.saveGState()
        // Truncate shaft at base of arrowhead (EDT-3a) so thick strokes don't poke past tip
        let totalArc = zip(pts, pts.dropFirst()).reduce(0.0) { $0 + $1.0.distance(to: $1.1) }
        if totalArc > headLen * 0.72 {
            let cutT = CubicCurve.tAtArcFromEnd(pts: pts, arcFromEnd: headLen * 0.72)
            let (s0, s1, s2, s3) = CubicCurve.splitLeft(p0: from, p1: c1, p2: c2, p3: to, t: cutT)
            ctx.move(to: s0.cgPoint)
            ctx.addCurve(to: s3.cgPoint, control1: s1.cgPoint, control2: s2.cgPoint)
            ctx.setStrokeColor(color)
            ctx.setLineWidth(CGFloat(lineWidth))
            ctx.setLineCap(.round)
            ctx.strokePath()
        }

        ctx.addPath(arrowHead(from: from, c1: c1, c2: c2, to: to, length: headLen))
        ctx.setFillColor(color)
        ctx.fillPath()
        ctx.restoreGState()
    }

    private static func arrowHead(from: ASPoint, c1: ASPoint, c2: ASPoint, to: ASPoint, length: Double) -> CGPath {
        let tangent = CubicCurve.endTangent(p0: from, p1: c1, p2: c2, p3: to)
        let halfWidth = length * 0.44
        let base = ASPoint(to.x - tangent.x * length, to.y - tangent.y * length)
        let notch = ASPoint(to.x - tangent.x * (length * 0.82), to.y - tangent.y * (length * 0.82))
        let path = CGMutablePath()
        path.move(to: to.cgPoint)
        path.addLine(to: CGPoint(x: base.x - tangent.y * halfWidth, y: base.y + tangent.x * halfWidth))
        path.addLine(to: notch.cgPoint)
        path.addLine(to: CGPoint(x: base.x + tangent.y * halfWidth, y: base.y - tangent.x * halfWidth))
        path.closeSubpath()
        return path
    }

    private static func drawUprightString(
        in ctx: CGContext,
        text: String,
        font: NSFont,
        color: NSColor,
        centeredAt center: ASPoint
    ) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))

        ctx.saveGState()
        ctx.translateBy(x: CGFloat(center.x) - width * 0.5, y: CGFloat(center.y) + (ascent - descent) * 0.5)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    /// Screen-only selection adornments (bounding frame, 8 resize handles, corner-radius handle, Bezier curve handles).
    public static func drawSelectionGizmos(in ctx: CGContext, for object: AnnotationObject) {
        drawSelectionGizmos(in: ctx, for: object, projection: .identity)
    }

    package static func drawSelectionGizmos(in ctx: CGContext, for object: AnnotationObject, projection: AnnotationProjection,
                                            shadowOffset: CGFloat = 1) {
        let accent = CGColor(srgbRed: 0.09, green: 0.56, blue: 1.0, alpha: 1.0)
        let box = projection.canvasRect(object.boundingBox)

        func drawHandle(at point: CGPoint, diameter: CGFloat, fill: CGColor, rim: CGColor, width: CGFloat,
                        shadowAlpha: CGFloat = 0.25) {
            let rect = CGRect(x: point.x - diameter * 0.5, y: point.y - diameter * 0.5, width: diameter, height: diameter)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: shadowOffset), blur: 2,
                          color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: shadowAlpha))
            ctx.setFillColor(fill)
            ctx.fillEllipse(in: rect)
            ctx.restoreGState()
            ctx.setStrokeColor(rim)
            ctx.setLineWidth(width)
            ctx.strokeEllipse(in: rect)
        }

        ctx.saveGState()
        let isText = if case .text = object.kind { true } else { false }
        ctx.setStrokeColor(CGColor(srgbRed: 0.09, green: 0.56, blue: 1.0, alpha: 0.85))
        ctx.setLineWidth(1.0)
        if !isText { ctx.setLineDash(phase: 0, lengths: [4, 3]) }
        ctx.stroke(box.cgRect)
        ctx.setLineDash(phase: 0, lengths: [])

        // Keep small corner handles on the text frame for resizing.
        let handleDiameter: CGFloat = isText ? 5 : 6.8
        for handle in object.visibleResizeHandles(in: box) {
            drawHandle(at: handle.position(in: box).cgPoint, diameter: handleDiameter,
                       fill: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), rim: accent, width: 1.3)
        }

        // Amber core distinguishes the radius control from the resize handles.
        if let corner = object.cornerHandlePoint {
            drawHandle(at: projection.canvasPoint(corner).cgPoint, diameter: 8.4,
                       fill: CGColor(srgbRed: 1, green: 0.96, blue: 0.84, alpha: 1),
                       rim: CGColor(srgbRed: 0.96, green: 0.62, blue: 0.04, alpha: 1), width: 1.4)
        }

        // Cubic arrow control handles + dashed guide lines (EDT-3)
        if let curve = object.curveControlPoints {
            let control1 = projection.canvasPoint(curve.c1).cgPoint
            let control2 = projection.canvasPoint(curve.c2).cgPoint
            ctx.setStrokeColor(CGColor(srgbRed: 0.09, green: 0.56, blue: 1.0, alpha: 0.65))
            ctx.setLineWidth(1.0)
            ctx.setLineDash(phase: 0, lengths: [3, 3])
            ctx.move(to: projection.canvasPoint(curve.from).cgPoint)
            ctx.addLine(to: control1)
            ctx.move(to: projection.canvasPoint(curve.to).cgPoint)
            ctx.addLine(to: control2)
            ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])

            for pt in [control1, control2] {
                drawHandle(at: pt, diameter: 9.2, fill: accent,
                           rim: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), width: 1.4, shadowAlpha: 0.28)
            }
        }
        ctx.restoreGState()
    }
}
