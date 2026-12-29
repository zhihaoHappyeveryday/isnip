import AppKit
import CoreGraphics
import QuartzCore
import AirSnipCore

enum CanvasPlane: String {
    case backing, mask, committed, active, chrome
}

struct CanvasDamage {
    var reproject = false
    var backing = false
    var mask = false
    var committed = CGRect.null
    var active = CGRect.null
    var chrome = CGRect.null
}

// Manual sublayers under an NSView have no AppKit CALayerDelegate, so deferred
// display() during AppKit's outer implicit CATransaction would otherwise attach
// 0.25s CoreAnimation actions (stretching resized backing stores on `contents`).
private class OverlayLayer: CALayer {
    override func action(forKey event: String) -> (any CAAction)? { nil }
}

private final class OverlayShapeLayer: CAShapeLayer {
    override func action(forKey event: String) -> (any CAAction)? { nil }
}

private final class OverlayPaintLayer: OverlayLayer {
    var paint: ((CGContext, CGRect) -> Void)?

    override func draw(in ctx: CGContext) {
        let dirty = ctx.boundingBoxOfClipPath.intersection(bounds)
        guard !dirty.isEmpty else { return }
        ctx.clear(dirty)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        defer { NSGraphicsContext.restoreGraphicsState() }
        paint?(ctx, dirty)
    }
}

struct OverlayMask: Equatable {
    enum Mode { case selection, snap, picker }
    let rect: CGRect
    let mode: Mode

    private var isPicker: Bool { mode == .picker }
    private var isSelection: Bool { mode == .selection }

    func shapes(in bounds: CGRect, grid: OverlayPixelGrid) -> (dim: CGPath, rim: CGPath?, tint: CGColor, highlight: CGColor) {
        let radius: CGFloat = isPicker ? 10 : 0
        func path(_ rect: CGRect) -> CGPath {
            CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        let dim = CGMutablePath()
        dim.addRect(bounds)
        dim.addPath(path(rect))
        let rim = isSelection ? nil : path(grid.snap(rect, lineWidth: isPicker ? 2 : 1.5))
        let tint = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: isSelection ? 0.45 : isPicker ? 0.36 : 0.26)
        let highlight = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: isPicker ? 0.04 : 0.02)
        return (dim, rim, tint, highlight)
    }

    private static let outerColor = CGColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 0.55)
    private static let innerColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96)
    private var outerWidth: CGFloat { isPicker ? 3 : 2.5 }
    private var innerWidth: CGFloat { isPicker ? 1.6 : 1.2 }

    func update(dim: CAShapeLayer, outer: CAShapeLayer, inner: CAShapeLayer, grid: OverlayPixelGrid) {
        let shape = shapes(in: dim.bounds, grid: grid)
        dim.path = shape.dim
        dim.fillColor = shape.tint
        outer.path = shape.rim
        outer.fillColor = shape.highlight
        outer.strokeColor = Self.outerColor
        outer.lineWidth = outerWidth
        inner.path = shape.rim
        inner.fillColor = nil
        inner.strokeColor = Self.innerColor
        inner.lineWidth = innerWidth
    }

    func draw(in ctx: CGContext, bounds: CGRect, grid: OverlayPixelGrid) {
        let shape = shapes(in: bounds, grid: grid)
        ctx.saveGState()
        ctx.addPath(shape.dim)
        ctx.clip(using: .evenOdd)
        ctx.fill(bounds, color: shape.tint)
        ctx.restoreGState()
        guard let rim = shape.rim else { return }
        ctx.saveGState()
        ctx.fill(rim, color: shape.highlight)
        for (color, width) in [(Self.outerColor, outerWidth), (Self.innerColor, innerWidth)] {
            ctx.stroke(rim, color: color, width: width)
        }
        ctx.restoreGState()
    }
}

@MainActor
final class LayeredOverlaySurface {
    private let root = OverlayLayer()
    private let underpaint = OverlayLayer()
    private let backing = OverlayLayer()
    private let foreground = OverlayPaintLayer()
    private let dim = OverlayShapeLayer()
    private let outerRim = OverlayShapeLayer()
    private let innerRim = OverlayShapeLayer()
    private let committed = OverlayPaintLayer()
    private let active = OverlayPaintLayer()
    private let chrome = OverlayPaintLayer()
    private let windowedFootprint = OverlayShapeLayer()
    private let underpaintMask = OverlayShapeLayer()
    private let committedMask = OverlayShapeLayer()
    private var footprintRects: [CGRect] = []

    var isAttached: Bool { root.superlayer != nil }

    func needsProjection(bounds: CGRect, scale: CGFloat) -> Bool {
        root.bounds != bounds || chrome.contentsScale != scale
    }

    func attach(
        to host: CALayer?,
        foreground: @escaping (CGContext, CGRect) -> Void,
        committed: @escaping (CGContext, CGRect) -> Void,
        active: @escaping (CGContext, CGRect) -> Void,
        chrome: @escaping (CGContext, CGRect) -> Void
    ) {
        host?.addSublayer(root)
        self.foreground.paint = foreground
        self.committed.paint = committed
        self.active.paint = active
        self.chrome.paint = chrome
    }

    func detach() {
        root.removeFromSuperlayer()
        backing.contents = nil
    }

    func setDesktop(_ image: CGImage?) {
        backing.contents = image
    }

    func setForegroundVisible(_ visible: Bool, bounds: CGRect) {
        foreground.isHidden = !visible
        if visible { foreground.setNeedsDisplay(bounds) }
    }

    init() {
        // OverlayCanvasView isFlipped == true, so AppKit's host layer already sets
        // isGeometryFlipped = true; keeping sublayers unflipped lets every layer
        // inherit one consistent top-down coordinate space without XOR-inverting.
        root.masksToBounds = true
        backing.addSublayer(foreground)
        dim.fillRule = .evenOdd
        dim.addSublayer(outerRim)
        dim.addSublayer(innerRim)
        underpaint.addSublayer(backing)
        underpaint.addSublayer(dim)
        for layer in [underpaint, committed, active, chrome] { root.addSublayer(layer) }
    }

    func project(to bounds: CGRect, scale: CGFloat) {
        root.frame = bounds
        root.bounds = bounds
        for layer in [underpaint, backing, foreground, dim, outerRim, innerRim,
                      active, chrome, underpaintMask, windowedFootprint] {
            layer.frame = bounds
            layer.bounds = bounds
            layer.contentsScale = scale
        }
        committed.contentsScale = scale
        committedMask.contentsScale = scale
    }

    func setCommittedFootprint(_ footprint: CGRect) -> Bool {
        let frame = footprint.isEmpty ? CGRect.zero : footprint
        guard committed.bounds != frame else { return false }
        committed.frame = frame
        committed.bounds = frame
        committed.isHidden = frame.isEmpty
        committed.contents = nil
        committedMask.frame = frame
        committedMask.bounds = frame
        return true
    }

    func setMask(_ mask: OverlayMask?, grid: OverlayPixelGrid) {
        dim.isHidden = mask == nil
        mask?.update(dim: dim, outer: outerRim, inner: innerRim, grid: grid)
    }

    func restrictWindowedFootprint(to rects: [CGRect]) {
        guard rects != footprintRects else { return }
        footprintRects = rects
        // Native layer backing stores cover their entire bounds. Give the
        // WindowServer the actual visible footprint of the transparent panel.
        let path = CGMutablePath()
        path.addRects(rects)
        windowedFootprint.path = path
        root.mask = windowedFootprint
    }

    func replacePatches(committed committedPatch: CGRect, active activePatch: CGRect) {
        func mask(_ layer: CALayer, with shape: CAShapeLayer, removing holes: [CGRect]) {
            let cuts = holes.filter { !$0.isEmpty }
            guard !cuts.isEmpty else { layer.mask = nil; return }
            shape.path = cuts.reduce(CGPath(rect: layer.bounds, transform: nil)) { path, cut in
                path.subtracting(CGPath(rect: cut, transform: nil), using: .winding)
            }
            layer.mask = shape
        }
        mask(underpaint, with: underpaintMask, removing: [committedPatch, activePatch])
        mask(committed, with: committedMask, removing: [activePatch])
    }

    func invalidate(_ damage: CanvasDamage) {
        for (layer, rect) in [(committed, damage.committed), (active, damage.active), (chrome, damage.chrome)] {
            let visible = rect.intersection(layer.bounds)
            if !visible.isEmpty { layer.setNeedsDisplay(visible) }
        }
    }

    func displayPendingLayers() {
        for layer in [foreground, committed, active, chrome] { layer.displayIfNeeded() }
    }
}

// AppKit's bitmap cache does not replay a CAShapeLayer reliably. Replay the
// same scene into its requested bitmap without forcing this window to redraw.
@MainActor
final class OverlaySnapshotView: NSView {
    var paint: ((CGContext, CGRect) -> Void)?
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        paint?(ctx, dirtyRect)
    }
}
