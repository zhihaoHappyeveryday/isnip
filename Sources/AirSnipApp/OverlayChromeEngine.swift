import AppKit
import CoreGraphics
import CoreText
import AirSnipCore

// Layout is independent of the responder and the drawing context. In particular,
// presenting a panel never needs to paint it before its controls can receive input.
enum ChromeAction: Equatable {
    case none, tool(AnnotationTool), pin, undo, ocr, cancel, longshot, save, copy
    case stroke(Double), blur(Double), fill, swatch(Int), openPicker(Int)
    case font, bold, italic, fontSize(Double)
    case saturationValue, hue, quickColor(RGBAColor)
}

enum ChromeCursor: Equatable {
    case pointingHand, crosshair

    @MainActor var appKitCursor: NSCursor {
        self == .pointingHand ? .pointingHand : .crosshair
    }
}

enum ToolbarGlyph {
    case rect, ellipse, line, arrow, pen, mosaic, text, number, spotlight, pin
    case undo, ocr, cancel, longshot, save, copy, highlight
}

struct ToolDescriptor {
    enum Style { case stroke, fill, blur, type, none }
    enum Snap {
        case square, direction, free

        func end(from a: ASPoint, to b: ASPoint, constrained: Bool, in bounds: ASRect) -> ASPoint {
            guard constrained else { return b.clamped(to: bounds) }
            switch self {
            case .square: return GeometrySnap.squareCorner(from: a, to: b, in: bounds)
            case .direction: return GeometrySnap.snapDirection(from: a, to: b, in: bounds)
            case .free: return b.clamped(to: bounds)
            }
        }
    }

    enum Gesture {
        case shape(Snap, (ASPoint, ASPoint, DraftStyle) -> AnnotationKind)
        case freehand, text, number
    }

    struct DraftStyle {
        let filled: Bool
        let blurRadius: Double
    }

    let glyph: ToolbarGlyph
    let style: Style
    let gesture: Gesture
    var wheel = WheelParameter.line

    // The config owns slot order/visibility. This table owns what each tool does
    // in the editor, whether reached by a button, keyboard shortcut, or selection.
    static let tools: [AnnotationTool: Self] = [
        .rect: Self(glyph: .rect, style: .fill, gesture: .shape(.square) {
            .rect(a: $0, b: $1, cornerRadius: 0, filled: $2.filled)
        }),
        .ellipse: Self(glyph: .ellipse, style: .fill, gesture: .shape(.square) {
            .ellipse(a: $0, b: $1, filled: $2.filled)
        }),
        .line: Self(glyph: .line, style: .stroke, gesture: .shape(.direction) { a, b, _ in .line(from: a, to: b) }),
        .arrow: Self(glyph: .arrow, style: .stroke, gesture: .shape(.direction) { a, b, _ in .straightArrow(from: a, to: b) }),
        .freehand: Self(glyph: .pen, style: .stroke, gesture: .freehand),
        .highlight: Self(glyph: .highlight, style: .stroke, gesture: .shape(.square) { a, b, _ in
            .highlight(a: a, b: b, cornerRadius: 4)
        }),
        .blur: Self(glyph: .mosaic, style: .blur, gesture: .shape(.square) {
            .blur(a: $0, b: $1, blurRadius: $2.blurRadius, cornerRadius: 0)
        }, wheel: .blur),
        .glow: Self(glyph: .spotlight, style: .none, gesture: .shape(.square) { a, b, _ in
            .glow(a: a, b: b, cornerRadius: 6)
        }),
        .text: Self(glyph: .text, style: .type, gesture: .text, wheel: .type),
        .number: Self(glyph: .number, style: .stroke, gesture: .number, wheel: .number),
    ]
}

extension AnnotationTool {
    var descriptor: ToolDescriptor { ToolDescriptor.tools[self]! }
}

enum WheelParameter: CaseIterable {
    case line, blur, type, number

    func step(_ value: Double, by direction: Double) -> Double {
        let limits: ClosedRange<Double>
        switch self {
        case .line: limits = 1...36
        case .blur: limits = 4...64
        case .type: limits = 10...96
        case .number: limits = 12...64
        }
        return min(limits.upperBound, max(limits.lowerBound, value + direction * (self == .line ? 1 : 2)))
    }

    var preference: WritableKeyPath<AirSnipConfig, Double> {
        switch self {
        case .line: return \.defaultLineWidth
        case .blur: return \.defaultBlurRadius
        case .type: return \.defaultFontSize
        case .number: return \.defaultNumberFontSize
        }
    }
}

struct ChromeHitItem: Equatable {
    enum Paint: Equatable {
        case none
        case glyph(ToolbarGlyph, enabled: Bool, selected: Bool)
        case preset(radius: CGFloat, halo: CGFloat, selected: Bool)
        case fill(Bool)
        case swatch(RGBAColor, selected: Bool)
        case family(String)
        case trait(String, selected: Bool)
        case stepper(Int)
    }

    let id: String
    let rect: CGRect
    var tooltip = ""
    var cursor = ChromeCursor.pointingHand
    var action: ChromeAction? = nil
    var doubleClickAction: ChromeAction? = nil
    var paint = Paint.none
    var hovered = false
    var pressed = false
}

struct ChromeColorPicker: Equatable {
    let swatchIndex: Int
    var hue: Double
    var sat: Double
    var val: Double

    var color: RGBAColor { ColorPalette.hsvToRGB(h: hue, s: sat, v: val) }
}

struct ChromeLabel: Equatable {
    let text: String
    let anchor: CGRect
}

struct ChromeMagnifier: Equatable {
    let point: ASPoint
    let pixelX: Int
    let pixelY: Int
    let label: String
    let copied: Bool

    static let cells = 11
    static let cellSize: CGFloat = 10.5
    static let gridSide = (CGFloat(cells) * cellSize).rounded()
    static let padding: CGFloat = 8.5

    static func keycap(in frame: CGRect) -> CGRect {
        CGRect(x: frame.maxX - padding - 18, y: frame.minY + padding + gridSide + 7.5, width: 18, height: 14)
    }
}

struct OverlayChromeState: Equatable {
    var bounds: CGRect
    var toolbarArea: CGRect
    var config: AirSnipConfig? = AirSnipConfig()
    var backingScale: CGFloat = 1
    var windowedToolbarScale: CGFloat? = nil
    var dark = false
    var selection: ASRect? = nil
    var dimension: ChromeLabel? = nil
    var magnifier: ChromeMagnifier? = nil
    var banner: String? = nil
    var tooltip: ChromeLabel? = nil
    var picker: ChromeColorPicker? = nil
    var activeTool: AnnotationTool? = nil
    var selectedTool: AnnotationTool? = nil
    var selectedWidth: Double = 2
    var selectedBlur: Double = 16
    var selectedFill = false
    var swatchIndex = 1
    var fontFamily = ""
    var fontSize: Double = 24
    var bold = false
    var italic = false
    var canUndo = false
    var pinEditor = false
    var selectionLocked = false
    var hoveredID: String? = nil
    var pressedID: String? = nil
}

struct ChromeCard: Equatable {
    enum Kind: CaseIterable {
        case dimension, toolbar, style, picker, tooltip, magnifier, banner

        // Radius, arrow width/height, shadow offset/blur, light and dark opacity.
        var material: (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) {
            switch self {
            case .dimension: return (5.5, 0, 0, 1.5, 6, 0.14, 0.28)
            case .toolbar:   return (8.5, 0, 0, 4, 16, 0.18, 0.36)
            case .style:     return (6.5, 10.5, 5.0, 3, 12, 0.18, 0.32)
            case .picker:    return (10.5, 12, 5.5, 5, 18, 0.24, 0.38)
            case .tooltip:   return (6, 8.5, 4, 2, 8, 0.14, 0.30)
            case .magnifier: return (11, 0, 0, 5, 18, 0.34, 0.34)
            case .banner:    return (8.5, 0, 0, 3, 12, 0.16, 0.32)
            }
        }

        var ownsPointer: Bool { self == .toolbar || self == .style || self == .picker }
    }

    let kind: Kind
    let frame: CGRect
    var scale: CGFloat = 1
    var arrowX: CGFloat? = nil
    var arrowOnTop = false
    var items: [ChromeHitItem] = []
    var dividers: [CGRect] = []
    var label: String? = nil

    func dirtyFrame(windowed: Bool) -> CGRect {
        let (_, _, arrowHeight, offset, blur, _, _) = kind.material
        let margin = windowed ? 1 : 3 * blur + offset
        return frame.insetBy(dx: -margin, dy: -margin - arrowHeight * scale)
    }
}

struct ChromePickerGeometry: Equatable {
    let svRect: CGRect
    let hueRect: CGRect
    let quickRects: [CGRect]

    init(panel: CGRect) {
        svRect = CGRect(x: panel.minX + 14, y: panel.minY + 14, width: panel.width - 28, height: 100)
        hueRect = CGRect(x: svRect.minX, y: svRect.maxY + 11, width: svRect.width, height: 10)
        let start = CGPoint(x: svRect.minX, y: hueRect.maxY + 12)
        let pitch = 18 + (svRect.width - 18 * 6) / 5
        quickRects = ColorPalette.quickColors.indices.map { index in
            CGRect(x: start.x + CGFloat(index % 6) * pitch, y: start.y + CGFloat(index / 6) * 24,
                   width: 18, height: 18)
        }
    }

    func svThumb(_ picker: ChromeColorPicker) -> CGRect {
        let x = max(svRect.minX + 5.5, min(svRect.maxX - 5.5, svRect.minX + picker.sat * svRect.width))
        let y = max(svRect.minY + 5.5, min(svRect.maxY - 5.5, svRect.minY + (1 - picker.val) * svRect.height))
        return CGRect(x: x - 5.5, y: y - 5.5, width: 11, height: 11)
    }

    func hueThumb(_ picker: ChromeColorPicker) -> CGRect {
        let x = max(hueRect.minX + 5, min(hueRect.maxX - 5, hueRect.minX + picker.hue / 360 * hueRect.width))
        return CGRect(x: x - 6.5, y: hueRect.midY - 6.5, width: 13, height: 13)
    }

    func dirtyRect(from before: ChromeColorPicker, to after: ChromeColorPicker) -> CGRect {
        guard before != after else { return .null }
        var dirty = svThumb(before).union(svThumb(after)).insetBy(dx: -11, dy: -11)
        if before.hue != after.hue {
            dirty = dirty.union(svRect.insetBy(dx: -1, dy: -1))
                         .union(hueThumb(before).union(hueThumb(after)).insetBy(dx: -9, dy: -9))
        }
        let colors = [before.color, after.color]
        if colors[0] != colors[1] {
            for (rect, color) in zip(quickRects, ColorPalette.quickColors) where colors.contains(color) {
                dirty = dirty.union(rect.insetBy(dx: -3, dy: -3))
            }
        }
        return dirty
    }
}

struct OverlayChromeLayout: Equatable {
    let bounds: CGRect
    let backingScale: CGFloat
    let dark: Bool
    let windowed: Bool
    var cards: [ChromeCard] = []
    var magnifier: ChromeMagnifier? = nil
    var picker: ChromeColorPicker? = nil

    var toolbarItems: [ChromeHitItem] {
        cards.filter { $0.kind == .toolbar || $0.kind == .style }.flatMap(\.items).filter { $0.action != nil }
    }

    func frame(_ kind: ChromeCard.Kind) -> CGRect {
        cards.first { $0.kind == kind }?.frame ?? .zero
    }

    var colorPickerGeometry: ChromePickerGeometry? {
        picker.map { _ in ChromePickerGeometry(panel: frame(.picker)) }
    }

    func hitItem(at point: CGPoint) -> ChromeHitItem? {
        if frame(.picker).contains(point) {
            return cards.first { $0.kind == .picker }?.items.first { $0.rect.contains(point) }
        }
        return toolbarItems.first { $0.rect.contains(point) }
    }

    func item(id: String) -> ChromeHitItem? {
        toolbarItems.first { $0.id == id }
    }

    func itemRect(id: String) -> CGRect? { item(id: id)?.rect }

    func ownsPointer(at point: CGPoint) -> Bool {
        cards.contains { $0.kind.ownsPointer && $0.frame.contains(point) }
    }

    func cursor(at point: CGPoint) -> ChromeCursor? {
        hitItem(at: point)?.cursor ?? (frame(.picker).contains(point) ? .crosshair : nil)
    }

    func dirtyRect(diffFrom old: Self) -> CGRect {
        guard bounds == old.bounds, backingScale == old.backingScale else { return bounds }
        var dirty = CGRect.null
        for kind in ChromeCard.Kind.allCases {
            let before = old.cards.first { $0.kind == kind }
            let after = cards.first { $0.kind == kind }
            if let before, let after, kind == .toolbar || kind == .style,
               before.frame == after.frame, before.scale == after.scale,
               before.arrowX == after.arrowX, before.arrowOnTop == after.arrowOnTop,
               before.dividers == after.dividers, before.items.count == after.items.count,
               dark == old.dark, windowed == old.windowed {
                for (a, b) in zip(before.items, after.items) where a != b {
                    dirty = dirty.union(a.rect.union(b.rect).insetBy(dx: -4, dy: -4))
                }
            } else if kind == .picker, let before, before == after, dark == old.dark, windowed == old.windowed,
                      let geometry = colorPickerGeometry, let from = old.picker, let to = picker {
                dirty = dirty.union(geometry.dirtyRect(from: from, to: to))
            } else if kind == .magnifier, let before, before == after, dark == old.dark, windowed == old.windowed,
                      let from = old.magnifier, let to = magnifier, from.point == to.point, from.label == to.label,
                      from.pixelX == to.pixelX, from.pixelY == to.pixelY {
                if from.copied != to.copied {
                    dirty = dirty.union(ChromeMagnifier.keycap(in: before.frame).insetBy(dx: -1, dy: -1))
                }
            } else if before != after || dark != old.dark || windowed != old.windowed
                        || (kind == .magnifier && magnifier != old.magnifier)
                        || (kind == .picker && picker != old.picker) {
                dirty = dirty.union(before?.dirtyFrame(windowed: old.windowed) ?? .null)
                             .union(after?.dirtyFrame(windowed: windowed) ?? .null)
            }
        }
        if picker != old.picker {
            // A picker edit can touch both the panel and its style swatch. The
            // rectangle between them must not bisect an unchanged toolbar glyph.
            for card in cards where card.kind == .toolbar || card.kind == .style {
                if dirty.intersects(card.frame) { dirty = dirty.union(card.dirtyFrame(windowed: windowed)) }
            }
        }
        return dirty.intersection(bounds)
    }
}

struct OverlayPixelGrid {
    let scale: CGFloat

    func snap(_ value: CGFloat, lineWidth: CGFloat) -> CGFloat {
        let s = max(1, scale)
        let pxW = max(1, Int((lineWidth * s).rounded()))
        return pxW % 2 == 0 ? (value * s).rounded() / s : (floor(value * s) + 0.5) / s
    }

    func snap(_ rect: CGRect, lineWidth: CGFloat) -> CGRect {
        let x = snap(rect.minX, lineWidth: lineWidth)
        let y = snap(rect.minY, lineWidth: lineWidth)
        return CGRect(x: x, y: y, width: max(1, snap(rect.maxX, lineWidth: lineWidth) - x),
                      height: max(1, snap(rect.maxY, lineWidth: lineWidth) - y))
    }
}

enum OverlayShadowSpace {
    case window, detachedBitmap

    // A detached view's bitmap has the opposite base-space offset from a
    // CALayer or a view cached through its window, even with the same CTM.
    var y: CGFloat { self == .window ? 1 : -1 }

    func set(in ctx: CGContext, offset: CGFloat, blur: CGFloat, color: CGColor) {
        ctx.setShadow(offset: CGSize(width: 0, height: y * offset), blur: blur, color: color)
    }
}

// Only the loupe's fixed shadow and a small neighborhood of its glass are cached.
// The foreground pixels and labels still follow the live pointer.
@MainActor
final class LoupeMaterialCache {
    struct Grid: Equatable {
        let scale: CGFloat
        let colorSpace: CGColorSpace

        init?(_ ctx: CGContext) {
            let transform = ctx.ctm
            guard transform.a > 0, transform.a == -transform.d,
                  transform.a == transform.a.rounded(), transform.b == 0, transform.c == 0,
                  transform.tx == transform.tx.rounded(), transform.ty == transform.ty.rounded(),
                  let colorSpace = ctx.colorSpace, colorSpace.model == .rgb else { return nil }
            self.scale = transform.a
            self.colorSpace = colorSpace
        }

        func isAligned(_ rect: CGRect) -> Bool {
            let pixels = rect.applying(CGAffineTransform(scaleX: scale, y: scale))
            return pixels == pixels.integral
        }
    }

    private struct Tile {
        static let shadowFormat = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        let image: CGImage
        let rect: CGRect

        init?(_ rect: CGRect, grid: Grid, format: UInt32 = Tile.shadowFormat,
              render: (CGContext, CGRect) -> Void) {
            let factor = CGAffineTransform(scaleX: grid.scale, y: grid.scale)
            let pixels = rect.applying(factor).integral
            guard let raster = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height),
                                         bitsPerComponent: 8, bytesPerRow: 0, space: grid.colorSpace,
                                         bitmapInfo: format) else { return nil }
            raster.translateBy(x: -pixels.minX, y: pixels.maxY)
            raster.scaleBy(x: grid.scale, y: -grid.scale)
            self.rect = pixels.applying(factor.inverted())
            render(raster, self.rect)
            guard let image = raster.makeImage() else { return nil }
            self.image = image
        }

        func draw(in ctx: CGContext, offset: CGPoint = .zero, copying: Bool = false) {
            ctx.drawFlipped(image, in: rect.offsetBy(dx: offset.x, dy: offset.y),
                            interpolation: CGInterpolationQuality.none, copying: copying)
        }
    }

    private var shadow: (grid: Grid, size: CGSize, tile: Tile)?
    private var glass: (grid: Grid, format: UInt32, source: CGImage, projection: CGSize, tile: Tile)?
    fileprivate let gridRaster = LoupeGridRaster()

    func clearGlass() {
        glass = nil
        gridRaster.clear()
    }

    func drawShadow(in ctx: CGContext, grid: Grid, frame: CGRect, margin: CGFloat,
                    render: (CGContext, CGRect, CGPath) -> Void) -> Bool {
        if shadow?.grid != grid || shadow?.size != frame.size {
            let local = CGRect(origin: .zero, size: frame.size)
            let radius = ChromeCard.Kind.magnifier.material.0
            let shape = CGPath(roundedRect: local, cornerWidth: radius, cornerHeight: radius, transform: nil)
            shadow = Tile(local.insetBy(dx: -margin, dy: -margin), grid: grid) { raster, bounds in
                render(raster, bounds, shape)
            }.map { (grid, frame.size, $0) }
        }
        guard let shadow else { return false }
        shadow.tile.draw(in: ctx, offset: frame.origin, copying: grid.isAligned(frame))
        return true
    }

    func drawGlass(_ path: CGPath, in ctx: CGContext, grid: Grid, source: CGImage, projection: CGSize,
                   paint: (CGContext, CGPath, CGRect?) -> Void) -> Bool {
        let frame = path.boundingBoxOfPath
        let texelX = projection.width * grid.scale / CGFloat(source.width)
        let texelY = projection.height * grid.scale / CGFloat(source.height)
        guard grid.isAligned(frame), texelX == texelX.rounded(), texelY == texelY.rounded(),
              ctx.bitsPerComponent == 8,
              ctx.alphaInfo == .premultipliedFirst || ctx.alphaInfo == .premultipliedLast else { return false }

        let format = ctx.bitmapInfo.rawValue
        let clipRadius: CGFloat = 8
        if glass?.grid != grid || glass?.format != format || glass?.source !== source || glass?.projection != projection
            || glass?.tile.rect.insetBy(dx: clipRadius, dy: clipRadius).contains(frame) != true {
            let neighborhood = frame.insetBy(dx: -40, dy: -40)
            // Near the source edge there is no complete sampling neighborhood;
            // leave Quartz's original image-edge path in place there.
            guard CGRect(origin: .zero, size: projection).contains(neighborhood) else { return false }
            glass = Tile(neighborhood, grid: grid, format: format) { raster, rect in
                // A rectangular clip selects a different Quartz resampling/blending path
                // and can shift channels by one. Keep an AA clip beyond the usable tile.
                paint(raster, CGPath(roundedRect: rect, cornerWidth: clipRadius, cornerHeight: clipRadius, transform: nil), nil)
            }.map { (grid, format, source, projection, $0) }
        }
        guard let glass else { return false }

        // Copy only complete scanlines inside the shape. Drawing just the
        // corners in isolation can change Quartz's rounding within a scanline.
        let edgeHeight = ChromeCard.Kind.magnifier.material.0 + 1 / grid.scale
        let interior = frame.insetBy(dx: 0, dy: edgeHeight)
        ctx.saveGState()
        ctx.clip(to: interior)
        glass.tile.draw(in: ctx, copying: true)
        ctx.restoreGState()

        let dirty = ctx.boundingBoxOfClipPath
        for y in [frame.minY, interior.maxY] {
            let edge = CGRect(x: frame.minX, y: y, width: frame.width, height: edgeHeight)
            if dirty.intersects(edge) { paint(ctx, path, edge) }
        }
        return true
    }
}

/// Interior cells of a 2x, opaque sRGB grid cover whole device pixels. Their
/// final color depends only on their own fill and the strokes drawn after it.
@MainActor
private final class LoupeGridRaster {
    static let stroke = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.05)
    static let radius: CGFloat = 6.5
    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let format = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    private static let cell = Int(ChromeMagnifier.cellSize * 2)
    private var last: (colors: [RGBAColor], image: CGImage)?

    func clear() { last = nil }

    // Three columns (left, interior, right) and two rows (with/without a
    // following row) capture the ordered strokes, including their joins. Use
    // Quartz itself to tabulate byte rounding, not a second blend equation.
    private static let ramp: [UInt8]? = {
        let width = cell * 3, height = cell * 2
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space, bitmapInfo: format.rawValue),
              let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 2, y: -2)
        ctx.setStrokeColor(stroke)
        ctx.setLineWidth(0.5)
        let size = ChromeMagnifier.cellSize
        let positions = [0, 1, cell - 1]
        var table = [UInt8](repeating: 0, count: 6 * 9 * 256)
        for code in 0..<256 {
            let value = CGFloat(code) / 255
            ctx.setFillColor(CGColor(srgbRed: value, green: value, blue: value, alpha: 1))
            for y in 0..<2 {
                for x in 0..<3 {
                    let rect = CGRect(x: CGFloat(x) * size, y: CGFloat(y) * size, width: size, height: size)
                    ctx.fill(rect)
                    ctx.stroke(rect)
                }
            }
            for y in 0..<2 {
                for x in 0..<3 {
                    for (row, dy) in positions.enumerated() {
                        for (column, dx) in positions.enumerated() {
                            let offset = (y * cell + dy) * ctx.bytesPerRow + (x * cell + dx) * 4
                            table[((y * 3 + x) * 9 + row * 3 + column) * 256 + code] = data[offset]
                        }
                    }
                }
            }
        }
        return table
    }()

    func draw(in ctx: CGContext, rect: CGRect, x: Int, y: Int,
              sample: (Int, Int) -> RGBAColor?) -> [CGRect]? {
        guard let grid = LoupeMaterialCache.Grid(ctx), grid.scale == 2, grid.isAligned(rect),
              grid.colorSpace == Self.space, ctx.bitmapInfo == Self.format, ctx.bitsPerComponent == 8 else { return nil }
        let cells = ChromeMagnifier.cells
        let half = cells / 2
        var colors: [RGBAColor] = []
        colors.reserveCapacity(cells * cells)
        for row in -half...half {
            for column in -half...half {
                // Partial fills depend on both the glass and earlier cells.
                guard let color = sample(x + column, y + row), color.a == 255 else { return nil }
                colors.append(color)
            }
        }
        if last?.colors != colors { last = Self.image(colors: colors).map { (colors, $0) } }
        guard let image = last?.image else { return nil }

        // The rounded clip applies to every original fill/stroke. Keep those
        // four corners and the trailing half-point overhang on the old path.
        let corner = Self.radius + 0.5
        let span = CGFloat(cells) * ChromeMagnifier.cellSize
        let filled = CGRect(origin: rect.origin, size: CGSize(width: span, height: span))
        ctx.saveGState()
        ctx.clip(to: [filled.insetBy(dx: corner, dy: 0), filled.insetBy(dx: 0, dy: corner)])
        ctx.drawFlipped(image, in: filled, interpolation: CGInterpolationQuality.none, copying: true)
        ctx.restoreGState()

        let corners = [filled.minY, filled.maxY - corner].flatMap { y in
            [filled.minX, filled.maxX - corner].map { x in CGRect(x: x, y: y, width: corner, height: corner) }
        }
        return corners + [CGRect(x: filled.maxX, y: rect.minY, width: rect.maxX - filled.maxX, height: rect.height),
                          CGRect(x: rect.minX, y: filled.maxY, width: filled.width, height: rect.maxY - filled.maxY)]
    }

    private static func image(colors: [RGBAColor]) -> CGImage? {
        guard let ramp else { return nil }
        let cells = ChromeMagnifier.cells
        let side = cells * cell
        let bytesPerRow = side * MemoryLayout<UInt32>.stride
        let positions = [0, 1, cell - 1]
        var data = Data(count: side * bytesPerRow)
        data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            let pixels = bytes.bindMemory(to: UInt32.self).baseAddress!
            for row in 0..<cells {
                let bottom = row == cells - 1 ? 3 : 0
                let band = pixels + row * cell * side
                for column in 0..<cells {
                    let color = colors[row * cells + column]
                    let edge = column == 0 ? 0 : column == cells - 1 ? 2 : 1
                    let stamp = (bottom + edge) * 9 * 256
                    func pixel(_ i: Int) -> UInt32 {
                        let at = stamp + i * 256
                        return 0xff_00_00_00 | UInt32(ramp[at + Int(color.r)]) << 16
                            | UInt32(ramp[at + Int(color.g)]) << 8 | UInt32(ramp[at + Int(color.b)])
                    }
                    for (i, dy) in positions.enumerated() {
                        let start = band + dy * side + column * cell
                        start[0] = pixel(i * 3)
                        (start + 1).update(repeating: pixel(i * 3 + 1), count: cell - 2)
                        start[cell - 1] = pixel(i * 3 + 2)
                    }
                }
                for line in 2..<(cell - 1) {
                    (band + line * side).update(from: band + side, count: side)
                }
            }
        }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                       space: space, bitmapInfo: format, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

@MainActor
struct OverlayChromeEngine {
    static func layout(_ state: OverlayChromeState) -> OverlayChromeLayout {
        var layout = OverlayChromeLayout(bounds: state.bounds, backingScale: state.backingScale,
                                         dark: state.dark, windowed: state.windowedToolbarScale != nil)
        if let label = state.dimension {
            layout.cards.append(labelCard(.dimension, label, state: state))
        }
        if let config = state.config, let selection = state.selection, !config.toolbar.isEntireToolbarHidden {
            layout.cards += toolbar(state, config, selection)
        }
        // A picker can outlive the style row (e.g. while the selected object changes).
        if let picker = state.picker {
            let card = pickerCard(picker, layout: layout, area: state.toolbarArea)
            layout.picker = picker
            layout.cards.append(card)
        }
        if let tooltip = state.tooltip {
            layout.cards.append(labelCard(.tooltip, tooltip, state: state))
        }
        if let mag = state.magnifier {
            let pad = ChromeMagnifier.padding
            let w = ChromeMagnifier.gridSide + pad * 2
            let h = ChromeMagnifier.gridSide + pad + 54
            let pt = mag.point
            let x = pt.x + 22 + w > state.bounds.width - 8 ? pt.x - w - 22 : pt.x + 22
            let y = pt.y + 22 + h > state.bounds.height - 8 ? pt.y - h - 22 : pt.y + 22
            layout.cards.append(ChromeCard(kind: .magnifier, frame: CGRect(x: x.rounded(), y: y.rounded(), width: w, height: h)))
            layout.magnifier = mag
        }
        if let banner = state.banner {
            layout.cards.append(labelCard(.banner, ChromeLabel(text: banner, anchor: .zero), state: state))
        }
        return layout
    }

    private static func labelFont(_ kind: ChromeCard.Kind, scale: CGFloat) -> NSFont {
        if kind == .dimension { return .monospacedDigitSystemFont(ofSize: 11 * scale, weight: .medium) }
        return .systemFont(ofSize: kind == .banner ? 12.5 : 11, weight: .medium)
    }

    private static func labelCard(_ kind: ChromeCard.Kind, _ label: ChromeLabel, state: OverlayChromeState) -> ChromeCard {
        let scale = kind == .dimension ? CGFloat(state.config?.uiScale.factor ?? 1) : 1
        var attrs: [NSAttributedString.Key: Any] = [.font: labelFont(kind, scale: scale)]
        if kind == .dimension { attrs[.kern] = 0.2 }
        let size = (label.text as NSString).size(withAttributes: attrs)
        let w = (size.width + (kind == .banner ? 28 : 14 * scale)).rounded()
        let h = (size.height + (kind == .banner ? 14 : kind == .tooltip ? 8 : 6 * scale)).rounded()
        let area = state.toolbarArea
        let anchor = label.anchor
        let origin: CGPoint
        var arrowOnTop = false
        switch kind {
        case .dimension:
            let x = max(6, min(state.bounds.width - w - 6, anchor.minX))
            let y = anchor.minY >= h + 10 ? anchor.minY - h - 6 : anchor.minY + 7
            origin = CGPoint(x: x, y: y)
        case .tooltip:
            let x = max(area.minX + 6, min(area.maxX - w - 6, (anchor.midX - w * 0.5).rounded()))
            let below = (anchor.maxY + 7).rounded()
            arrowOnTop = below + h <= area.maxY - 6
            origin = CGPoint(x: x, y: arrowOnTop ? below : (anchor.minY - h - 7).rounded())
        default:
            origin = CGPoint(x: (area.midX - w * 0.5).rounded(), y: area.minY + 32)
        }
        return ChromeCard(kind: kind, frame: CGRect(origin: origin, size: CGSize(width: w, height: h)),
                          scale: scale, arrowX: kind == .tooltip ? anchor.midX : nil,
                          arrowOnTop: arrowOnTop, label: label.text)
    }

    private struct MainButton {
        let slot: ToolbarSlot
        let zone: Int
        let glyph: ToolbarGlyph
        let tooltip: String
        let action: ChromeAction
        var enabled = true
        var selected = false
    }

    private static func mainButtons(_ state: OverlayChromeState, _ cfg: AirSnipConfig) -> [MainButton] {
        let lang = cfg.language
        func keyText(_ key: HotkeyBinding) -> String { key.isUnbound ? "" : " · \(key.displayString(in: lang))" }
        return cfg.toolbar.mainOrder.compactMap { slot in
            guard cfg.toolbar.isVisible(slot) else { return nil }
            switch slot {
            case .tool(let tool):
                return MainButton(slot: slot, zone: 0, glyph: tool.descriptor.glyph,
                                  tooltip: tool.displayName(in: lang) + keyText(cfg.toolKeys.binding(for: tool)),
                                  action: .tool(tool), selected: state.activeTool == tool)
            case .pin where !state.pinEditor:
                let key = keyText(cfg.hotkeys.pin)
                return MainButton(slot: slot, zone: 1, glyph: .pin, tooltip: L10n.tr("贴图\(key)", "Pin\(key)", in: lang), action: .pin)
            case .undo:
                return MainButton(slot: slot, zone: 1, glyph: .undo, tooltip: L10n.tr("撤销 · ⌘Z", "Undo · ⌘Z", in: lang),
                                  action: .undo, enabled: state.canUndo)
            case .ocr:
                let key = keyText(cfg.hotkeys.ocr)
                return MainButton(slot: slot, zone: 1, glyph: .ocr, tooltip: L10n.tr("识字\(key)", "OCR\(key)", in: lang), action: .ocr)
            case .cancel:
                return MainButton(slot: slot, zone: 2, glyph: .cancel, tooltip: L10n.tr("取消 · Esc", "Cancel · Esc", in: lang), action: .cancel)
            case .longshot where !state.selectionLocked:
                let key = keyText(cfg.hotkeys.longshot)
                return MainButton(slot: slot, zone: 2, glyph: .longshot, tooltip: L10n.tr("长截图\(key)", "Longshot\(key)", in: lang), action: .longshot)
            case .save:
                return MainButton(slot: slot, zone: 2, glyph: .save, tooltip: L10n.tr("保存 · ⌘S", "Save · ⌘S", in: lang), action: .save)
            case .copy:
                return MainButton(slot: slot, zone: 2, glyph: .copy, tooltip: L10n.tr("完成 · Enter", "Done · Enter", in: lang), action: .copy)
            default: return nil
            }
        }
    }

    private enum StyleMode: Equatable {
        case stroke(showFill: Bool), blur, text

        init?(_ state: OverlayChromeState, _ vis: ToolbarConfig) {
            guard let tool = state.selectedTool ?? state.activeTool else { return nil }
            switch tool.descriptor.style {
            case .none: return nil
            case .type where vis.isVisible(.textRow): self = .text
            case .type where state.selectedTool != nil: return nil
            case .blur: self = .blur
            case .fill: self = .stroke(showFill: vis.isVisible(.fill))
            case .type, .stroke: self = .stroke(showFill: false)
            }
        }
    }

    private static func toolbar(_ state: OverlayChromeState, _ cfg: AirSnipConfig, _ selection: ASRect) -> [ChromeCard] {
        let buttons = mainButtons(state, cfg)
        guard !buttons.isEmpty else { return [] }
        let uis = state.windowedToolbarScale ?? CGFloat(cfg.uiScale.factor)
        let side = 28 * uis, padX = 9.5 * uis, padY = 4.5 * uis, gap = 3.5 * uis, extra = 8 * uis
        let dividerIndices = cfg.toolbar.hasCustomMainOrder ? [] : buttons.indices.dropFirst().filter { i in
            buttons[i].zone != buttons[i - 1].zone
        }
        let w = (padX * 2 + CGFloat(buttons.count) * side + CGFloat(buttons.count - 1) * gap
            + CGFloat(dividerIndices.count) * extra).rounded()
        let h = (side + padY * 2).rounded()
        let area = state.toolbarArea
        let x = max(area.minX + 8, min(area.maxX - w - 8, (selection.maxX - w).rounded()))
        let mode = StyleMode(state, cfg.toolbar)
        let rowH = (33 * uis).rounded()
        let stackH = h + (mode == nil ? 0 : rowH + 7.5 * uis)
        var y = (selection.maxY + 8.5).rounded()
        if y + stackH > area.maxY - 8 {
            let above = (selection.minY - stackH - 8.5).rounded()
            y = above >= area.minY + 8 ? above : (selection.maxY - stackH - 8.5).rounded()
        }
        y = max(area.minY + 8, min(area.maxY - h - 8, y))

        let frame = CGRect(x: x, y: y, width: w, height: h)
        var card = ChromeCard(kind: .toolbar, frame: frame, scale: uis)
        let grid = OverlayPixelGrid(scale: state.backingScale)
        var curX = frame.minX + padX
        var anchorX: CGFloat?
        for (index, button) in buttons.enumerated() {
            if dividerIndices.contains(index) {
                let divX = grid.snap(curX - gap * 0.5 + extra * 0.5, lineWidth: 1)
                let height = 14 * uis
                card.dividers.append(CGRect(x: divX, y: (frame.midY - height * 0.5).rounded(), width: 0, height: height))
                curX += extra
            }
            let rect = CGRect(x: curX, y: y + padY, width: side, height: side)
            let id = button.slot.key
            card.items.append(ChromeHitItem(id: id, rect: rect, tooltip: button.tooltip,
                                            action: button.enabled ? button.action : ChromeAction.none,
                                            paint: .glyph(button.glyph, enabled: button.enabled, selected: button.selected),
                                            hovered: button.enabled && state.hoveredID == id,
                                            pressed: button.enabled && state.pressedID == id))
            if button.selected || (anchorX == nil && state.selectedTool.map(ToolbarSlot.tool) == button.slot) {
                anchorX = rect.midX
            }
            curX += side + gap
        }
        guard let mode else { return [card] }
        return [card, styleCard(mode, state, cfg, main: card, anchorX: anchorX, height: rowH)]
    }

    private static func styleCard(_ mode: StyleMode, _ state: OverlayChromeState, _ cfg: AirSnipConfig,
                                  main: ChromeCard, anchorX: CGFloat?, height: CGFloat) -> ChromeCard {
        let uis = main.scale
        let bar = main.frame
        let indices = (0..<ColorPalette.swatchCount).filter { cfg.toolbar.isVisible(.color($0)) }
        let slot = 23 * uis, gap = 2.5 * uis
        let swatchesW = indices.isEmpty ? 0 : CGFloat(indices.count) * slot + CGFloat(indices.count - 1) * gap
        let w: CGFloat
        switch mode {
        case .blur: w = (104 * uis).rounded()
        case .stroke(let fill):
            let leftW = (3 * 24 + 2 * 3 + (fill ? 29.0 : 0)) * uis
            w = (14 * uis + leftW + (swatchesW > 0 ? 13 * uis + swatchesW : 0)).rounded()
        case .text: w = (swatchesW > 0 ? 273 * uis + swatchesW : 261 * uis).rounded()
        }
        let target = anchorX ?? (bar.minX + min(bar.width * 0.5, w * 0.5))
        let area = state.toolbarArea
        let minConnected = max(area.minX + 8, bar.minX - 24 * uis)
        let maxConnected = min(area.maxX - w - 8, max(minConnected, bar.maxX - w + 24 * uis))
        let connected = max(minConnected, min(maxConnected, (target - w * 0.5).rounded()))
        let x = max(area.minX + 8, min(area.maxX - w - 8, connected))
        let below = bar.maxY + height + 7 * uis <= area.maxY - 6
        let y = (below ? bar.maxY + 7 * uis : bar.minY - height - 7 * uis).rounded()
        let row = CGRect(x: x, y: y, width: w, height: height)
        var card = ChromeCard(kind: .style, frame: row, scale: uis, arrowX: anchorX, arrowOnTop: below)
        let lang = cfg.language
        var curX = x + 7 * uis
        func lane(_ x: CGFloat, _ width: CGFloat) -> CGRect {
            CGRect(x: x, y: y + 4 * uis, width: width * uis, height: height - 8 * uis)
        }
        func add(_ id: String, _ rect: CGRect, _ tip: String, _ action: ChromeAction, _ paint: ChromeHitItem.Paint) {
            card.items.append(ChromeHitItem(id: id, rect: rect, tooltip: tip, action: action,
                                            paint: paint, hovered: state.hoveredID == id))
        }

        if mode == .text {
            let family = lane(curX, 112)
            add("text.family", family, L10n.tr("字体", "Font", in: lang), .font, .family(state.fontFamily))
            let bold = lane(family.maxX + 4 * uis, 24)
            add("text.bold", bold, L10n.tr("粗体", "Bold", in: lang), .bold, .trait("bold", selected: state.bold))
            let italic = lane(bold.maxX + 2 * uis, 24)
            add("text.italic", italic, L10n.tr("斜体", "Italic", in: lang), .italic, .trait("italic", selected: state.italic))
            let stepper = lane(italic.maxX + 5 * uis, 76)
            card.items.append(ChromeHitItem(id: "text.size", rect: stepper, paint: .stepper(Int(state.fontSize.rounded()))))
            add("text.size.down", lane(stepper.minX, 22), L10n.tr("减小字号", "Smaller Font", in: lang), .fontSize(-2), .none)
            add("text.size.up", lane(stepper.maxX - 22 * uis, 22), L10n.tr("增大字号", "Larger Font", in: lang), .fontSize(2), .none)
            curX = stepper.maxX + 6 * uis
        } else {
            let blur = mode == .blur
            let values: [Double] = blur ? [8, 16, 28] : [2, 4, 8]
            let radii: [CGFloat] = blur ? [2.6, 4.1, 5.7] : [2, 3.4, 5]
            let tips = blur ? [L10n.tr("轻", "Light", in: lang), L10n.tr("中", "Medium", in: lang), L10n.tr("强", "Strong", in: lang)]
                            : [L10n.tr("细", "Thin", in: lang), L10n.tr("中", "Medium", in: lang), L10n.tr("粗", "Thick", in: lang)]
            let value = blur ? state.selectedBlur : state.selectedWidth
            for i in values.indices {
                let id = "\(blur ? "blur" : "stroke").preset.\(i)"
                add(id, lane(curX, blur ? 28 : 24), tips[i], blur ? .blur(values[i]) : .stroke(values[i]),
                    .preset(radius: radii[i], halo: blur ? 10 : 9.5, selected: abs(value - values[i]) < (blur ? 3.5 : 1.2)))
                curX += (blur ? 31 : 27) * uis
            }
            if blur { return card }
            if mode == .stroke(showFill: true) {
                let rect = lane(curX + 2 * uis, 24)
                add("edit.fill", rect, L10n.tr("填充", "Fill", in: lang), .fill, .fill(state.selectedFill))
                curX = rect.maxX + 3 * uis
            }
            curX += 4 * uis
        }

        if !indices.isEmpty {
            let sepX = OverlayPixelGrid(scale: state.backingScale).snap(curX, lineWidth: 1)
            card.dividers.append(CGRect(x: sepX, y: row.minY + 7 * uis, width: 0, height: row.height - 14 * uis))
            var sx = sepX + 6 * uis
            let sy = row.midY - slot * 0.5
            for i in indices {
                let id = "swatch.\(i)"
                card.items.append(ChromeHitItem(id: id, rect: CGRect(x: sx, y: sy, width: slot, height: slot),
                                                tooltip: L10n.tr("双击自定义颜色", "Double-click to customize color", in: lang),
                                                action: .swatch(i), doubleClickAction: .openPicker(i),
                                                paint: .swatch(cfg.swatchColors[i], selected: state.swatchIndex == i),
                                                hovered: state.hoveredID == id))
                sx += slot + gap
            }
        }
        return card
    }

    private static func pickerCard(_ picker: ChromeColorPicker, layout: OverlayChromeLayout, area: CGRect) -> ChromeCard {
        let main = layout.frame(.toolbar), style = layout.frame(.style)
        let anchor = layout.itemRect(id: "swatch.\(picker.swatchIndex)") ?? (style != .zero ? style : main)
        let w: CGFloat = 220, h: CGFloat = 202
        let x = max(area.minX + 8, min(area.maxX - w - 8, (anchor.midX - w * 0.5).rounded()))
        let top = style != .zero ? min(main.minY, style.minY) : main.minY
        let below = (max(main.maxY, style.maxY) + 8).rounded()
        let arrowOnTop = below + h <= area.maxY - 8
        let y = arrowOnTop ? below : max(area.minY + 8, (top - h - 8).rounded())
        let frame = CGRect(x: x, y: y, width: w, height: h)
        let geometry = ChromePickerGeometry(panel: frame)
        var items = [
            ChromeHitItem(id: "picker.sv", rect: geometry.svRect, cursor: .crosshair, action: .saturationValue),
            ChromeHitItem(id: "picker.hue", rect: geometry.hueRect, cursor: .crosshair, action: .hue),
        ]
        for (i, rect) in geometry.quickRects.enumerated() {
            items.append(ChromeHitItem(id: "picker.quick.\(i)", rect: rect, action: .quickColor(ColorPalette.quickColors[i])))
        }
        return ChromeCard(kind: .picker, frame: frame, arrowX: anchor.midX, arrowOnTop: arrowOnTop, items: items)
    }

    static func draw(_ layout: OverlayChromeLayout, in ctx: CGContext, dirtyRect: CGRect,
                     shadows: OverlayShadowSpace, loupeCache: LoupeMaterialCache?, useRasterGrid: Bool = true,
                     backdrop: () -> CGImage?, sample: (Int, Int) -> RGBAColor?) {
        let engine = Self(layout: layout, shadows: shadows)
        var painted = CGRect.null
        for card in layout.cards {
            let frame = card.dirtyFrame(windowed: layout.windowed)
            guard frame.intersects(dirtyRect) else { continue }
            let (radius, arrowW, arrowH, offset, blur, lightAlpha, darkAlpha) = card.kind.material
            let dark = card.kind == .magnifier || layout.dark
            let path = engine.makeCalloutBubblePath(rect: card.frame, cornerRadius: radius * card.scale,
                                                   arrowX: card.arrowX, arrowOnTop: card.arrowOnTop,
                                                   arrowWidth: arrowW * card.scale, arrowHeight: arrowH * card.scale)
            let cache = card.kind == .magnifier && !painted.intersects(frame) ? loupeCache : nil
            engine.drawFrostedMaterial(in: ctx, path: path, dark: dark, backdrop: backdrop,
                                       shadowOffsetY: offset, shadowBlur: blur, shadowAlpha: dark ? darkAlpha : lightAlpha,
                                       loupeCache: cache)
            painted = painted.union(frame)
            switch card.kind {
            case .toolbar, .style:
                engine.drawControls(card, in: ctx, dirtyRect: dirtyRect)
            case .picker:
                if let picker = layout.picker, let geometry = layout.colorPickerGeometry {
                    engine.drawColorPicker(in: ctx, picker: picker, geometry: geometry)
                }
            case .magnifier:
                if let magnifier = layout.magnifier {
                    engine.drawMagnifierHUD(in: ctx, magnifier: magnifier, cardRect: card.frame,
                                            raster: useRasterGrid ? loupeCache?.gridRaster : nil, sample: sample)
                }
            case .dimension, .tooltip, .banner:
                if let label = card.label { engine.drawLabel(label, card: card) }
            }
        }
    }

    private let layout: OverlayChromeLayout
    private let shadows: OverlayShadowSpace
    private var bounds: CGRect { layout.bounds }
    private var isWindowedPinAnnotation: Bool { layout.windowed }
    private var grid: OverlayPixelGrid { OverlayPixelGrid(scale: layout.backingScale) }


    private func drawLabel(_ text: String, card: ChromeCard) {
        let dark = layout.dark
        let dimension = card.kind == .dimension
        let fg = dark
            ? NSColor(srgbRed: 0.957, green: 0.957, blue: 0.965, alpha: 1)
            : dimension ? NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1)
                        : NSColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 1)
        var attrs: [NSAttributedString.Key: Any] = [.font: Self.labelFont(card.kind, scale: card.scale), .foregroundColor: fg]
        if dimension { attrs[.kern] = 0.2 }
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: CGPoint(x: card.frame.midX - size.width * 0.5,
                                           y: card.frame.midY - size.height * 0.5), withAttributes: attrs)
    }

    private func drawControls(_ card: ChromeCard, in ctx: CGContext, dirtyRect: CGRect) {
        let dark = layout.dark
        let uis = card.scale
        let bar = card.kind == .toolbar
        let alpha = dark ? (bar ? 0.11 : 0.13) : (bar ? 0.085 : 0.10)
        ctx.setStrokeColor(CGColor(srgbRed: dark ? 1 : 0, green: dark ? 1 : 0, blue: dark ? 1 : 0, alpha: alpha))
        ctx.setLineWidth(1)
        for div in card.dividers {
            ctx.addLines(between: [CGPoint(x: div.minX, y: div.minY), CGPoint(x: div.minX, y: div.maxY)])
        }
        ctx.strokePath()

        let textColor = dark ? NSColor(srgbRed: 0.94, green: 0.94, blue: 0.95, alpha: 1)
                             : NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1)
        let hoverCircle = dark ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.09)
                               : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.06)
        let halo = dark ? CGColor(srgbRed: 0.212, green: 0.212, blue: 0.243, alpha: 1.0)
                        : CGColor(srgbRed: 0.918, green: 0.918, blue: 0.937, alpha: 1.0)
        let dot = dark ? CGColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1.0)
                       : CGColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 1.0)
        let capsuleFill = dark ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.07)
                                : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.045)
        let capsuleBorder = dark ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12)
                                  : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.09)
        for item in card.items where item.rect.insetBy(dx: -4, dy: -4).intersects(dirtyRect) {
            let r = item.rect
            func capsule(_ fill: CGColor, border: CGColor? = nil) {
                let p = CGPath(roundedRect: r, cornerWidth: 5 * uis, cornerHeight: 5 * uis, transform: nil)
                ctx.fill(p, color: fill)
                if let border { ctx.stroke(p, color: border, width: 0.75) }
            }
            switch item.paint {
            case .none:
                break
            case .glyph(let glyph, let enabled, let selected):
                drawMainButton(item, glyph: glyph, enabled: enabled, selected: selected, in: ctx, uis: uis, normal: textColor)
            case .preset(let radius, let haloRadius, let selected):
                if selected || item.hovered {
                    ctx.fillEllipse(in: circle(r, radius: haloRadius * uis), color: selected ? halo : hoverCircle)
                }
                ctx.fillEllipse(in: circle(r, radius: radius * uis), color: selected ? dot : textColor.cgColor)
            case .fill(let filled):
                if filled || item.hovered { capsule(filled ? halo : hoverCircle) }
                let chip = grid.snap(circle(r, radius: 5.7 * uis), lineWidth: 1)
                let path = CGPath(roundedRect: chip, cornerWidth: 2 * uis, cornerHeight: 2 * uis, transform: nil)
                ctx.addPath(path)
                if filled {
                    ctx.setFillColor(dot)
                    ctx.fillPath()
                } else {
                    ctx.saveGState()
                    ctx.setStrokeColor(textColor.cgColor)
                    ctx.setLineWidth(1)
                    ctx.setLineDash(phase: 0, lengths: [2.2 * uis, 1.8 * uis])
                    ctx.strokePath()
                    ctx.restoreGState()
                }
            case .swatch(let c, let selected):
                drawSwatch(c, selected: selected, hovered: item.hovered, in: ctx, rect: r, uis: uis, dark: dark)
            case .family(let family):
                capsule(item.hovered ? hoverCircle : capsuleFill, border: capsuleBorder)
                let short = family.count > 13 ? String(family.prefix(12)) + "…" : family
                let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11 * uis, weight: .medium),
                                                           .foregroundColor: textColor]
                let size = (short as NSString).size(withAttributes: attrs)
                (short as NSString).draw(at: CGPoint(x: r.minX + 7 * uis, y: r.midY - size.height * 0.5), withAttributes: attrs)
                let x = r.maxX - 9 * uis, y = r.midY
                ctx.setStrokeColor(textColor.withAlphaComponent(0.7).cgColor)
                ctx.setLineWidth(1.1 * uis)
                ctx.addLines(between: [CGPoint(x: x - 2.6 * uis, y: y - 1.2 * uis), CGPoint(x: x, y: y + 1.6 * uis), CGPoint(x: x + 2.6 * uis, y: y - 1.2 * uis)])
                ctx.strokePath()
            case .trait(let symbol, let selected):
                if selected || item.hovered { capsule(selected ? halo : hoverCircle) }
                let color = selected ? (dark ? NSColor.white : NSColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 1)) : textColor
                drawSymbol(symbol, in: r, pointSize: 11 * uis, color: color)
            case .stepper(let value):
                capsule(capsuleFill, border: capsuleBorder)
                let inset = 3.6 * uis
                let y = r.midY, minus = r.minX + 11 * uis, plus = r.maxX - 11 * uis
                ctx.setStrokeColor(textColor.cgColor)
                ctx.setLineWidth(1.15 * uis)
                for x in [minus, plus] {
                    ctx.addLines(between: [CGPoint(x: x - inset, y: y), CGPoint(x: x + inset, y: y)])
                }
                ctx.addLines(between: [CGPoint(x: plus, y: y - inset), CGPoint(x: plus, y: y + inset)])
                ctx.strokePath()
                let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11 * uis, weight: .medium),
                                                           .foregroundColor: textColor]
                let label = "\(value)" as NSString
                let size = label.size(withAttributes: attrs)
                label.draw(at: CGPoint(x: r.midX - size.width * 0.5, y: y - size.height * 0.5), withAttributes: attrs)
            }
        }
    }

    private func circle(_ rect: CGRect, radius: CGFloat) -> CGRect {
        CGRect(x: rect.midX - radius, y: rect.midY - radius, width: 2 * radius, height: 2 * radius)
    }

    private func drawMainButton(_ item: ChromeHitItem, glyph: ToolbarGlyph, enabled: Bool, selected: Bool,
                                in ctx: CGContext, uis: CGFloat, normal: NSColor) {
        let dark = layout.dark
        let rect = item.rect
        let highlighted = item.hovered || item.pressed
        if selected || highlighted {
            let pill = rect.insetBy(dx: 0.8 * uis, dy: 0.8 * uis)
            let path = CGPath(roundedRect: pill, cornerWidth: 6 * uis, cornerHeight: 6 * uis, transform: nil)
            let background: CGColor
            if selected {
                background = dark ? CGColor(srgbRed: 0.212, green: 0.212, blue: 0.243, alpha: 1)
                                  : CGColor(srgbRed: 0.925, green: 0.925, blue: 0.941, alpha: 1)
            } else if glyph == .cancel {
                background = dark ? CGColor(srgbRed: 0.92, green: 0.28, blue: 0.28, alpha: 0.18)
                                  : CGColor(srgbRed: 0.90, green: 0.22, blue: 0.22, alpha: 0.10)
            } else if glyph == .copy {
                background = dark ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14)
                                  : CGColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 0.10)
            } else {
                let v: CGFloat = dark ? 1 : 0
                let alpha = dark ? (item.pressed ? 0.14 : 0.08) : (item.pressed ? 0.09 : 0.05)
                background = CGColor(srgbRed: v, green: v, blue: v, alpha: alpha)
            }
            ctx.fill(path, color: background)
            if selected {
                ctx.stroke(path, color: dark ? CGColor(srgbRed: 0.295, green: 0.295, blue: 0.335, alpha: 1)
                                             : CGColor(srgbRed: 0.835, green: 0.835, blue: 0.865, alpha: 1), width: 0.75)
            }
        }

        let tint: NSColor
        if !enabled {
            tint = dark ? NSColor(srgbRed: 0.40, green: 0.40, blue: 0.44, alpha: 1)
                        : NSColor(srgbRed: 0.65, green: 0.65, blue: 0.69, alpha: 1)
        } else if selected || glyph == .copy {
            tint = dark ? NSColor(srgbRed: 0.98, green: 0.98, blue: 0.99, alpha: 1)
                        : NSColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 1)
        } else if glyph == .cancel && highlighted {
            tint = dark ? NSColor(srgbRed: 0.98, green: 0.44, blue: 0.44, alpha: 1)
                        : NSColor(srgbRed: 0.82, green: 0.20, blue: 0.22, alpha: 1)
        } else {
            tint = normal
        }
        let knockout = dark ? NSColor(srgbRed: 0.11, green: 0.11, blue: 0.125, alpha: 1)
                            : NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        ctx.saveGState()
        if item.pressed {
            ctx.translateBy(x: rect.midX, y: rect.midY)
            ctx.scaleBy(x: 0.92, y: 0.92)
            ctx.translateBy(x: -rect.midX, y: -rect.midY)
        }
        drawToolbarGlyph(glyph, in: ctx, rect: rect, uis: uis, color: tint, knockoutColor: knockout)
        ctx.restoreGState()
    }

    private func makeCalloutBubblePath(
        rect: CGRect,
        cornerRadius r0: CGFloat,
        arrowX: CGFloat?,
        arrowOnTop: Bool,
        arrowWidth: CGFloat = 11.0,
        arrowHeight: CGFloat = 5.5
    ) -> CGPath {
        let r = min(r0, min(rect.width, rect.height) * 0.5)
        guard let rawAX = arrowX else {
            return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        }
        let halfW = arrowWidth * 0.5
        let minAX = rect.minX + r + halfW + 2
        let maxAX = rect.maxX - r - halfW - 2
        guard maxAX >= minAX else {
            return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        }
        let cx = max(minAX, min(maxAX, rawAX))

        let p = CGMutablePath()
        func appendArrow(y: CGFloat, dir s: CGFloat) {
            p.addLine(to: CGPoint(x: cx - s * halfW, y: y))
            p.addLine(to: CGPoint(x: cx - s * 0.8, y: y - s * (arrowHeight - 0.8)))
            p.addQuadCurve(to: CGPoint(x: cx + s * 0.8, y: y - s * (arrowHeight - 0.8)),
                           control: CGPoint(x: cx, y: y - s * arrowHeight))
            p.addLine(to: CGPoint(x: cx + s * halfW, y: y))
        }
        p.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
        if arrowOnTop { appendArrow(y: rect.minY, dir: 1) }
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.minY + r), radius: r)
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        p.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.maxX - r, y: rect.maxY), radius: r)
        if !arrowOnTop { appendArrow(y: rect.maxY, dir: -1) }
        p.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        p.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY - r), radius: r)
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: rect.minX + r, y: rect.minY), radius: r)
        p.closeSubpath()
        return p
    }

    private func drawCardShadows(in ctx: CGContext, path: CGPath, bounds: CGRect, dark: Bool,
                                 offset: CGFloat, blur: CGFloat, alpha: CGFloat, space: OverlayShadowSpace,
                                 deviceScale: CGFloat = 1) {
        let fill = dark ? CGColor(srgbRed: 0.11, green: 0.12, blue: 0.14, alpha: 1)
            : CGColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 1)
        ctx.saveGState()
        let outside = CGMutablePath()
        outside.addRect(bounds)
        outside.addPath(path)
        ctx.addPath(outside)
        ctx.clip(using: .evenOdd)
        for (offset, blur, alpha) in [(offset, blur, alpha), (1.0, 2.5, dark ? 0.28 : 0.12)] {
            ctx.saveGState()
            space.set(in: ctx, offset: offset * deviceScale, blur: blur * deviceScale,
                      color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: alpha))
            ctx.fill(path, color: fill)
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }

    private func drawFrostedMaterial(in ctx: CGContext, path: CGPath, dark: Bool, backdrop: () -> CGImage?,
                                     shadowOffsetY: CGFloat, shadowBlur: CGFloat, shadowAlpha: CGFloat,
                                     loupeCache: LoupeMaterialCache?) {
        let bbox = path.boundingBoxOfPath
        let grid = loupeCache.flatMap { _ in LoupeMaterialCache.Grid(ctx) }
        // Shadows must not extend the hit region of a windowed pin editor.
        if !isWindowedPinAnnotation {
            // Only copy onto clear chrome. An overlapping earlier card
            // must see the original shadow passes and glass blending.
            let cached: Bool
            if let cache = loupeCache, let grid {
                cached = cache.drawShadow(in: ctx, grid: grid, frame: bbox, margin: 3 * shadowBlur + shadowOffsetY) { tile, rect, shape in
                    drawCardShadows(in: tile, path: shape, bounds: rect, dark: dark, offset: shadowOffsetY,
                                    blur: shadowBlur, alpha: shadowAlpha, space: .detachedBitmap, deviceScale: grid.scale)
                }
            } else { cached = false }
            if !cached {
                drawCardShadows(in: ctx, path: path, bounds: bounds, dark: dark, offset: shadowOffsetY,
                                blur: shadowBlur, alpha: shadowAlpha, space: shadows)
            }
        }

        let glassFill = dark
            ? CGColor(srgbRed: 0.110, green: 0.110, blue: 0.125, alpha: 0.95)
            : CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)
        let image = backdrop()
        func paintGlass(_ ctx: CGContext, _ shape: CGPath, _ rows: CGRect?) {
            ctx.saveGState()
            ctx.addPath(shape)
            ctx.clip()
            if let rows { ctx.clip(to: rows) }
            if let image {
                ctx.drawFlipped(image, in: CGRect(origin: .zero, size: bounds.size), interpolation: .high)
            }
            ctx.fill(shape.boundingBoxOfPath, color: glassFill)
            ctx.restoreGState()
        }
        let cachedGlass = if let image, let loupeCache, let grid {
            loupeCache.drawGlass(path, in: ctx, grid: grid, source: image, projection: bounds.size, paint: paintGlass)
        } else { false }
        if !cachedGlass { paintGlass(ctx, path, nil) }

        // 3. Crisp Magpie 1px outer card hairline border
        let outerRim = dark
            ? CGColor(srgbRed: 0.185, green: 0.185, blue: 0.212, alpha: 1.0)
            : CGColor(srgbRed: 0.886, green: 0.886, blue: 0.906, alpha: 1.0)
        ctx.saveGState()
        ctx.stroke(path, color: outerRim, width: 1.0)
        ctx.restoreGState()
    }

    private func drawToolbarGlyph(
        _ glyph: ToolbarGlyph,
        in ctx: CGContext,
        rect: CGRect,
        uis: CGFloat,
        color: NSColor,
        knockoutColor: NSColor
    ) {
        let cx = rect.midX
        let cy = rect.midY
        let backing = max(1.0, layout.backingScale)
        // Snap stroke weight to exact integer physical pixels (2px on 2x Retina at 1.0x scale)
        let lw = max(1.0, (1.0 * uis * backing).rounded()) / backing

        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setFillColor(color.cgColor)
        ctx.setLineWidth(lw)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        func points(_ offsets: [(CGFloat, CGFloat)]) -> [CGPoint] {
            offsets.map { CGPoint(x: cx + $0.0 * uis, y: cy + $0.1 * uis) }
        }

        func stroke(_ offsets: [(CGFloat, CGFloat)], closed: Bool = false) {
            ctx.addLines(between: points(offsets))
            if closed { ctx.closePath() }
            ctx.strokePath()
        }

        func fill(_ offsets: [(CGFloat, CGFloat)]) {
            ctx.addLines(between: points(offsets))
            ctx.closePath()
            ctx.fillPath()
        }

        switch glyph {
        case .rect:
            let s = 13.0 * uis
            let r = grid.snap(CGRect(x: cx - s * 0.5, y: cy - s * 0.5, width: s, height: s), lineWidth: lw)
            ctx.setLineJoin(.miter)
            ctx.stroke(r)

        case .ellipse:
            let s = 13.6 * uis
            ctx.strokeEllipse(in: CGRect(x: cx - s * 0.5, y: cy - s * 0.5, width: s, height: s))

        case .line:
            stroke([(-5.8, 5.8), (5.8, -5.8)])

        case .arrow:
            stroke([(-5.9, 5.9), (3.4, -3.4)])
            fill([(6, -6), (1.2, -5.6), (5.6, -1.2)])

        case .pen:
            // Slender 45° marker/pencil silhouette with crisp 1px stroke
            stroke([(-6, 6), (-5.6, 2.8), (3.1, -5.9), (5.9, -3.1), (-2.8, 5.6)], closed: true)

        case .mosaic:
            // Pixel-snapped 2×2 checkerboard inside 1px square frame
            let s = 13.0 * uis
            let outer = grid.snap(CGRect(x: cx - s * 0.5, y: cy - s * 0.5, width: s, height: s), lineWidth: lw)
            let xm = (outer.midX * backing).rounded() / backing
            let ym = (outer.midY * backing).rounded() / backing
            ctx.setLineJoin(.miter)
            ctx.stroke(outer)
            ctx.fill(CGRect(x: outer.minX, y: outer.minY, width: xm - outer.minX, height: ym - outer.minY))
            ctx.fill(CGRect(x: xm, y: ym, width: outer.maxX - xm, height: outer.maxY - ym))

        case .text:
            ctx.addLines(between: points([(-5.2, 6.2), (0, -6.4), (5.2, 6.2)]))
            let barY = grid.snap(cy + 1.9 * uis, lineWidth: lw)
            ctx.addLines(between: [CGPoint(x: cx - 3.3 * uis, y: barY), CGPoint(x: cx + 3.3 * uis, y: barY)])
            ctx.strokePath()

        case .number:
            let s = 14.6 * uis
            ctx.strokeEllipse(in: CGRect(x: cx - s * 0.5, y: cy - s * 0.5, width: s, height: s))
            let font = NSFont(name: "TimesNewRomanPS-BoldMT", size: 10.6 * uis)
                ?? NSFont.systemFont(ofSize: 10.2 * uis, weight: .semibold)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let str: NSString = "1"
            let sz = str.size(withAttributes: attrs)
            str.draw(at: NSPoint(x: cx - sz.width * 0.5, y: cy - sz.height * 0.5), withAttributes: attrs)

        case .spotlight:
            ctx.setLineJoin(.miter)
            for side in [13.2, 5.8] {
                ctx.stroke(grid.snap(circle(rect, radius: side * uis * 0.5), lineWidth: lw))
            }

        case .pin:
            // Classic curved bell-collar thumbtack rotated +45° with tapered sharp needle
            ctx.translateBy(x: cx, y: cy)
            ctx.rotate(by: .pi / 4.0)
            let head = CGMutablePath()
            // Top cap rim
            head.move(to: CGPoint(x: -3.2 * uis, y: -6.3 * uis))
            head.addLine(to: CGPoint(x: 3.2 * uis, y: -6.3 * uis))
            head.addLine(to: CGPoint(x: 3.2 * uis, y: -4.9 * uis))
            // Concave waist flaring smoothly into bell collar
            head.addLine(to: CGPoint(x: 1.85 * uis, y: -4.5 * uis))
            head.addQuadCurve(
                to: CGPoint(x: 4.35 * uis, y: 0.95 * uis),
                control: CGPoint(x: 2.15 * uis, y: -1.1 * uis)
            )
            head.addLine(to: CGPoint(x: -4.35 * uis, y: 0.95 * uis))
            head.addQuadCurve(
                to: CGPoint(x: -1.85 * uis, y: -4.5 * uis),
                control: CGPoint(x: -2.15 * uis, y: -1.1 * uis)
            )
            head.addLine(to: CGPoint(x: -3.2 * uis, y: -4.9 * uis))
            head.closeSubpath()
            ctx.addPath(head)
            ctx.fillPath()

            // Sharp tapered filled needle
            let needle = CGMutablePath()
            needle.move(to: CGPoint(x: -0.72 * uis, y: 0.9 * uis))
            needle.addLine(to: CGPoint(x: 0.72 * uis, y: 0.9 * uis))
            needle.addLine(to: CGPoint(x: 0, y: 7.1 * uis))
            needle.closeSubpath()
            ctx.addPath(needle)
            ctx.fillPath()

        case .undo:
            // Crisp circular arc starting at 9 o'clock curving over top/right/bottom + solid downward triangle at 9 o'clock
            let r = 5.5 * uis
            let arcCenterX = cx + 0.5 * uis
            ctx.addArc(
                center: CGPoint(x: arcCenterX, y: cy),
                radius: r,
                startAngle: -.pi,
                endAngle: 0.52 * .pi,
                clockwise: false
            )
            ctx.strokePath()

            let ax = arcCenterX - r
            let ay = cy
            ctx.addLines(between: [CGPoint(x: ax - 2.2 * uis, y: ay - 0.6 * uis), CGPoint(x: ax + 2.2 * uis, y: ay - 0.6 * uis), CGPoint(x: ax, y: ay + 2.5 * uis)])
            ctx.closePath()
            ctx.fillPath()

        case .ocr:
            // Compact rounded-rect badge with bold slanted knocked-out "OCR"
            let bw = 19.6 * uis
            let bh = 13.0 * uis
            let rawBadge = CGRect(x: cx - bw * 0.5, y: cy - bh * 0.5, width: bw, height: bh)
            let badgeRect = CGRect(
                x: (rawBadge.minX * backing).rounded() / backing,
                y: (rawBadge.minY * backing).rounded() / backing,
                width: (rawBadge.width * backing).rounded() / backing,
                height: (rawBadge.height * backing).rounded() / backing
            )
            let bp = CGPath(roundedRect: badgeRect, cornerWidth: 2.5 * uis, cornerHeight: 2.5 * uis, transform: nil)
            ctx.addPath(bp)
            ctx.fillPath()
            let font = NSFont.systemFont(ofSize: 7.5 * uis, weight: .black)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: knockoutColor,
                .obliqueness: 0.14,
                .kern: -0.25 * uis
            ]
            let str: NSString = "OCR"
            let sz = str.size(withAttributes: attrs)
            str.draw(
                at: NSPoint(x: badgeRect.midX - sz.width * 0.5 - 0.25 * uis, y: badgeRect.midY - sz.height * 0.5),
                withAttributes: attrs
            )

        case .cancel:
            ctx.addLines(between: points([(-5.3, -5.3), (5.3, 5.3)]))
            ctx.addLines(between: points([(5.3, -5.3), (-5.3, 5.3)]))
            ctx.strokePath()

        case .longshot:
            let bw = 6.8 * uis
            let bh = 8.2 * uis
            let box = grid.snap(CGRect(x: cx - bw * 0.5, y: cy - bh * 0.5, width: bw, height: bh), lineWidth: lw)
            ctx.addPath(CGPath(roundedRect: box, cornerWidth: 1.0 * uis, cornerHeight: 1.0 * uis, transform: nil))
            ctx.strokePath()
            // Flatter, wider top & bottom chevrons
            let sides: [CGFloat] = [-1, 1]
            for side in sides {
                ctx.addLines(between: points([(-2.7, side * 6), (0, side * 8), (2.7, side * 6)]))
            }
            ctx.strokePath()

        case .save:
            // Shallow pixel-snapped tray [ _ ]
            let xL = grid.snap(cx - 6.2 * uis, lineWidth: lw)
            let xR = grid.snap(cx + 6.2 * uis, lineWidth: lw)
            let yBot = grid.snap(cy + 6.0 * uis, lineWidth: lw)
            let yLip = grid.snap(cy + 3.4 * uis, lineWidth: lw)
            let xMid = grid.snap(cx, lineWidth: lw)
            ctx.setLineJoin(.miter)
            ctx.move(to: CGPoint(x: xL, y: yLip))
            ctx.addLine(to: CGPoint(x: xL, y: yBot))
            ctx.addLine(to: CGPoint(x: xR, y: yBot))
            ctx.addLine(to: CGPoint(x: xR, y: yLip))
            ctx.strokePath()

            // Vertical arrow stem + compact solid triangle head
            ctx.setLineJoin(.round)
            ctx.addLines(between: [CGPoint(x: xMid, y: cy - 6.2 * uis), CGPoint(x: xMid, y: cy + 1.4 * uis)])
            ctx.strokePath()

            ctx.addLines(between: [CGPoint(x: xMid - 2.9 * uis, y: cy + 0.5 * uis), CGPoint(x: xMid + 2.9 * uis, y: cy + 0.5 * uis), CGPoint(x: xMid, y: cy + 3.9 * uis)])
            ctx.closePath()
            ctx.fillPath()

        case .copy:
            ctx.setLineWidth(max(1, (1.15 * uis * backing).rounded()) / backing)
            stroke([(-6, 0.6), (-1.8, 5.2), (6.4, -5)])

        case .highlight:
            drawSymbol("highlighter", in: rect, pointSize: 13.0 * uis, color: color)
        }

        ctx.restoreGState()
    }

    private func swatchLuminance(_ color: RGBAColor) -> Double {
        (0.299 * Double(color.r) + 0.587 * Double(color.g) + 0.114 * Double(color.b)) / 255
    }

    private func swatchRim(luminance: Double, dark: Bool) -> CGColor {
        dark && luminance < 0.22 ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.28)
            : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.18)
    }

    private func drawSwatch(_ col: RGBAColor, selected isActive: Bool, hovered isHovered: Bool,
                            in ctx: CGContext, rect: CGRect, uis: CGFloat, dark: Bool) {
        let swRect = circle(rect, radius: (isHovered ? 16.6 : 15.2) * uis * 0.5)
        // Circular color dot
        ctx.saveGState()
        shadows.set(
            in: ctx, offset: 1, blur: 2.0,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.16)
        )
        ctx.fillEllipse(in: swRect, color: col.cgColor)
        ctx.restoreGState()

        // Crisp perimeter hairline so pure white / black swatches never vanish into glass
        let lum = swatchLuminance(col)
        ctx.strokeEllipse(in: swRect, color: swatchRim(luminance: lum, dark: dark), width: 0.8)

        if isActive {
            let ring = swRect.insetBy(dx: -2.4 * uis, dy: -2.4 * uis)
            ctx.strokeEllipse(in: ring, color: dark ? CGColor(srgbRed: 0.94, green: 0.94, blue: 0.96, alpha: 0.92) : CGColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 0.90), width: 1.4 * uis)

            // Contrast-aware inner checkmark ✓
            let checkColor = lum > 0.68
                ? CGColor(srgbRed: 0.10, green: 0.12, blue: 0.15, alpha: 0.92)
                : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96)
            ctx.saveGState()
            ctx.setStrokeColor(checkColor)
            ctx.setLineWidth(1.35 * uis)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            let cx = swRect.midX
            let cy = swRect.midY
            ctx.addLines(between: [CGPoint(x: cx - 3.3 * uis, y: cy + 0.2 * uis), CGPoint(x: cx - 0.8 * uis, y: cy + 2.7 * uis), CGPoint(x: cx + 3.6 * uis, y: cy - 2.4 * uis)])
            ctx.strokePath()
            ctx.restoreGState()
        }

    }

    private func drawColorPicker(in ctx: CGContext, picker: ChromeColorPicker, geometry: ChromePickerGeometry) {
        let dark = layout.dark
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let pureHue = ColorPalette.hsvToRGB(h: picker.hue, s: 1.0, v: 1.0)
        let liveColor = ColorPalette.hsvToRGB(h: picker.hue, s: picker.sat, v: picker.val)

        func gradient(_ colors: [CGColor], from start: CGPoint, to end: CGPoint) {
            let stops = colors.indices.map { CGFloat($0) / CGFloat(colors.count - 1) }
            guard let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: stops) else { return }
            ctx.drawLinearGradient(gradient, start: start, end: end,
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }

        func track(_ rect: CGRect, radius: CGFloat, rim: CGColor, width: CGFloat, paint: () -> Void) {
            let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.saveGState()
            ctx.addPath(path)
            ctx.clip()
            paint()
            ctx.restoreGState()
            ctx.stroke(path, color: rim, width: width)
        }

        // The saturation wash is horizontal; the black value wash is vertical.
        let svRect = geometry.svRect
        let svRim = dark ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.16)
            : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14)
        track(svRect, radius: 6.5, rim: svRim, width: 0.8) {
            gradient([CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), pureHue.cgColor],
                     from: CGPoint(x: svRect.minX, y: svRect.midY), to: CGPoint(x: svRect.maxX, y: svRect.midY))
            gradient([CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0), CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)],
                     from: CGPoint(x: svRect.midX, y: svRect.minY), to: CGPoint(x: svRect.midX, y: svRect.maxY))
        }

        let svKnobRect = geometry.svThumb(picker)
        ctx.saveGState()
        shadows.set(in: ctx, offset: 1, blur: 3, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.42))
        ctx.fillEllipse(in: svKnobRect, color: liveColor.cgColor)
        ctx.strokeEllipse(in: svKnobRect, color: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), width: 2.0)
        ctx.restoreGState()

        let hueRect = geometry.hueRect
        let hueRim = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14)
        track(hueRect, radius: 5, rim: hueRim, width: 0.6) {
            let colors = stride(from: 0.0, through: 360, by: 60).map { ColorPalette.hsvToRGB(h: $0, s: 1, v: 1).cgColor }
            gradient(colors, from: CGPoint(x: hueRect.minX, y: hueRect.midY), to: CGPoint(x: hueRect.maxX, y: hueRect.midY))
        }

        let hueThumb = geometry.hueThumb(picker)
        ctx.saveGState()
        shadows.set(in: ctx, offset: 1, blur: 2.5, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.36))
        ctx.fillEllipse(in: hueThumb, color: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.restoreGState()
        ctx.fillEllipse(in: hueThumb.insetBy(dx: 3.0, dy: 3.0), color: pureHue.cgColor)

        // 3. Circular quick swatches (2 rows x 6 cols)
        for (qr, qc) in zip(geometry.quickRects, ColorPalette.quickColors) {
            ctx.fillEllipse(in: qr, color: qc.cgColor)
            ctx.strokeEllipse(in: qr, color: swatchRim(luminance: swatchLuminance(qc), dark: dark), width: 0.8)
            if qc == liveColor {
                let ring = qr.insetBy(dx: -1.8, dy: -1.8)
                ctx.strokeEllipse(in: ring, color: dark ? CGColor(srgbRed: 0.94, green: 0.94, blue: 0.96, alpha: 0.90) : CGColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 0.88), width: 1.3)
            }
        }
    }

    private struct MagnifierFont {
        let font: CTFont
        let ascent: CGFloat
        let metrics: [UInt16: (glyph: CGGlyph, advance: CGFloat)]

        init(_ font: NSFont, alphabet: String) {
            self.font = font as CTFont
            ascent = CTFontGetAscent(self.font)
            let characters = Array(alphabet.utf16)
            var glyphs = [CGGlyph](repeating: 0, count: characters.count)
            CTFontGetGlyphsForCharacters(self.font, characters, &glyphs, characters.count)
            var advances = [CGSize](repeating: .zero, count: characters.count)
            CTFontGetAdvancesForGlyphs(self.font, .horizontal, glyphs, &advances, glyphs.count)
            metrics = Dictionary(uniqueKeysWithValues: characters.indices.compactMap { i in
                glyphs[i] == 0 ? nil : (characters[i], (glyphs[i], advances[i].width))
            })
        }
    }

    private static let magnifierHexFont = MagnifierFont(.monospacedSystemFont(ofSize: 10.5, weight: .semibold), alphabet: "#0123456789ABCDEF—")
    private static let magnifierPositionFont = MagnifierFont(.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium), alphabet: "0123456789(), ×px")
    private static let magnifierKeycapFont = MagnifierFont(.monospacedSystemFont(ofSize: 8.5, weight: .semibold), alphabet: "C")
    private static let colorCopyCheckmark = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [
                NSColor(cgColor: RGBAColor(hex: 0xB4F8CB).cgColor) ?? .white
            ])))

    private func drawMagnifierHUD(in ctx: CGContext, magnifier: ChromeMagnifier, cardRect: CGRect, raster: LoupeGridRaster?,
                                  sample: (Int, Int) -> RGBAColor?) {
        let pxX = magnifier.pixelX, pxY = magnifier.pixelY
        let centerColor = sample(pxX, pxY)
        let gridCells = ChromeMagnifier.cells
        let cellSize = ChromeMagnifier.cellSize
        let gridSide = ChromeMagnifier.gridSide
        let pad = ChromeMagnifier.padding
        ctx.saveGState()
        let gx0 = cardRect.minX + pad
        let gy0 = cardRect.minY + pad
        let gridRect = CGRect(x: gx0, y: gy0, width: gridSide, height: gridSide)
        let radius = LoupeGridRaster.radius
        let gridClip = CGPath(roundedRect: gridRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        let edges = raster?.draw(in: ctx, rect: gridRect, x: pxX, y: pxY, sample: sample)
        ctx.addPath(gridClip)
        ctx.clip()
        let half = gridCells / 2
        if let edges {
            ctx.saveGState()
            ctx.clip(to: edges)
        }
        let missing = CGColor(gray: 0.35, alpha: 1)
        var previousColor: RGBAColor?
        ctx.setFillColor(missing)
        ctx.setStrokeColor(LoupeGridRaster.stroke)
        ctx.setLineWidth(0.5)
        for y in -half...half {
            for x in -half...half {
                if edges != nil, y != half, x != half, (x != -half || y != -half) { continue }
                let color = sample(pxX + x, pxY + y)
                if color != previousColor {
                    ctx.setFillColor(color?.cgColor ?? missing)
                    previousColor = color
                }
                let rect = CGRect(x: gx0 + CGFloat(x + half) * cellSize, y: gy0 + CGFloat(y + half) * cellSize,
                                  width: cellSize, height: cellSize)
                ctx.fill(rect)
                ctx.stroke(rect)
            }
        }
        if edges != nil { ctx.restoreGState() }
        // Subtle optical crosshair bands + crisp center pixel reticle
        let centerRect = CGRect(
            x: gx0 + CGFloat(half) * cellSize,
            y: gy0 + CGFloat(half) * cellSize,
            width: cellSize,
            height: cellSize
        )
        ctx.fill(CGRect(x: centerRect.minX, y: gy0, width: cellSize, height: gridSide), color: CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.14))
        ctx.fill(CGRect(x: gx0, y: centerRect.minY, width: gridSide, height: cellSize))

        ctx.stroke(centerRect, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.62), width: 2.2)
        ctx.stroke(centerRect, color: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.98), width: 1.2)
        ctx.restoreGState()

        ctx.stroke(gridClip, color: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18), width: 0.8)

        // Color dot + HEX + mini [C] keycap + live size or pixel coordinate
        let infoY = gy0 + gridSide + 7
        let swatchRect = CGRect(x: gx0, y: infoY + 1.5, width: 12.5, height: 12.5)
        ctx.fillEllipse(in: swatchRect, color: centerColor?.cgColor ?? CGColor(gray: 0.35, alpha: 1))
        ctx.strokeEllipse(in: swatchRect, color: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.72), width: 1.0)

        drawMagnifierLabel(
            centerColor?.hexString ?? "—", at: CGPoint(x: gx0 + 17.5, y: infoY),
            font: Self.magnifierHexFont, color: CGColor(gray: 1, alpha: 1), in: ctx
        )

        // Mini [C] keycap pill on the right of HEX
        let capRect = ChromeMagnifier.keycap(in: cardRect)
        let capPath = CGPath(roundedRect: capRect, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
        ctx.fill(capPath, color: magnifier.copied ? RGBAColor(hex: 0x244938).cgColor : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12))
        ctx.stroke(capPath, color: magnifier.copied ? RGBAColor(hex: 0x579875).cgColor : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22), width: 0.6)
        if magnifier.copied, let mark = Self.colorCopyCheckmark {
            let markRect = CGRect(x: capRect.midX - mark.size.width / 2, y: capRect.midY - mark.size.height / 2,
                                  width: mark.size.width, height: mark.size.height)
            mark.draw(in: markRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        } else {
            drawMagnifierLabel(
                "C", at: CGPoint(x: capRect.minX + 5.5, y: capRect.minY + 1.5),
                font: Self.magnifierKeycapFont, color: CGColor(gray: 0.88, alpha: 1), in: ctx
            )
        }

        drawMagnifierLabel(
            magnifier.label, at: CGPoint(x: gx0, y: infoY + 19.5),
            font: Self.magnifierPositionFont, color: CGColor(gray: 0.74, alpha: 1), in: ctx
        )
        ctx.restoreGState()

    }

    /// The magnifier only shows fixed-format labels, so it can draw glyphs without a typesetter.
    private func drawMagnifierLabel(
        _ text: String, at point: CGPoint, font: MagnifierFont, color: CGColor, in ctx: CGContext
    ) {
        let characters = text.utf16
        guard !characters.isEmpty else { return }
        var glyphs: [CGGlyph] = []
        var positions: [CGPoint] = []
        glyphs.reserveCapacity(characters.count)
        positions.reserveCapacity(characters.count)
        var x: CGFloat = 0
        for character in characters {
            guard let metric = font.metrics[character] else { break }
            glyphs.append(metric.glyph)
            positions.append(CGPoint(x: x, y: 0))
            x += metric.advance
        }
        if glyphs.count != characters.count {
            glyphs = [CGGlyph](repeating: 0, count: characters.count)
            guard CTFontGetGlyphsForCharacters(font.font, Array(characters), &glyphs, characters.count) else { return }
            var advances = [CGSize](repeating: .zero, count: glyphs.count)
            CTFontGetAdvancesForGlyphs(font.font, .horizontal, glyphs, &advances, glyphs.count)
            x = 0
            positions = advances.map { advance in
                defer { x += advance.width }
                return CGPoint(x: x, y: 0)
            }
        }

        let previousTextMatrix = ctx.textMatrix
        let previousTextPosition = ctx.textPosition
        ctx.saveGState()
        defer {
            ctx.restoreGState()
            ctx.textMatrix = previousTextMatrix
            ctx.textPosition = previousTextPosition
        }
        ctx.translateBy(x: point.x, y: point.y + font.ascent)
        ctx.scaleBy(x: 1, y: -1) // The overlay view is flipped.
        ctx.textMatrix = .identity
        ctx.textPosition = .zero
        ctx.setTextDrawingMode(.fill)
        ctx.setFillColor(color)
        CTFontDrawGlyphs(font.font, glyphs, positions, glyphs.count, ctx)
    }

    private func drawSymbol(_ name: String, in rect: CGRect, pointSize: CGFloat, color: NSColor) {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        guard let baseImg = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else {
            return
        }
        let img = (baseImg.copy() as? NSImage) ?? baseImg
        img.isTemplate = false
        let imgSize = img.size
        let drawRect = CGRect(
            x: rect.midX - imgSize.width * 0.5,
            y: rect.midY - imgSize.height * 0.5,
            width: imgSize.width,
            height: imgSize.height
        )
        // Tint symbol cleanly
        let tinted = NSImage(size: imgSize, flipped: false) { r in
            baseImg.draw(in: r)
            color.set()
            r.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: drawRect)
    }

}

extension AnnotationKind {
    var toolbarTool: AnnotationTool {
        switch self {
        case .rect: return .rect
        case .ellipse: return .ellipse
        case .line: return .line
        case .arrow: return .arrow
        case .freehand: return .freehand
        case .blur: return .blur
        case .text: return .text
        case .number: return .number
        case .glow: return .glow
        case .highlight: return .highlight
        }
    }
}

extension CGContext {
    func drawFlipped(_ image: CGImage, in rect: CGRect, interpolation: CGInterpolationQuality? = nil, copying: Bool = false) {
        saveGState()
        if let interpolation { interpolationQuality = interpolation }
        if copying { setBlendMode(.copy) }
        translateBy(x: rect.minX, y: rect.maxY)
        scaleBy(x: 1, y: -1)
        draw(image, in: CGRect(origin: .zero, size: rect.size))
        restoreGState()
    }

    func stroke(_ path: CGPath, color: CGColor, width: CGFloat) {
        addPath(path)
        setStrokeColor(color)
        setLineWidth(width)
        strokePath()
    }

    func fill(_ path: CGPath, color: CGColor) {
        addPath(path)
        setFillColor(color)
        fillPath()
    }

    func fill(_ rect: CGRect, color: CGColor) {
        setFillColor(color)
        fill(rect)
    }

    func fillEllipse(in rect: CGRect, color: CGColor) {
        setFillColor(color)
        fillEllipse(in: rect)
    }

    func stroke(_ rect: CGRect, color: CGColor, width: CGFloat) {
        setStrokeColor(color)
        setLineWidth(width)
        stroke(rect)
    }

    func strokeEllipse(in rect: CGRect, color: CGColor, width: CGFloat) {
        setStrokeColor(color)
        setLineWidth(width)
        strokeEllipse(in: rect)
    }
}
