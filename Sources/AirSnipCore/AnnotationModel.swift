import Foundation
import CoreGraphics

public struct ASPoint: Equatable, Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double

    public init(_ x: Double, _ y: Double) {
        self.x = x
        self.y = y
    }

    public init(_ cg: CGPoint) {
        self.x = Double(cg.x)
        self.y = Double(cg.y)
    }

    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }

    public func distance(to other: ASPoint) -> Double {
        hypot(other.x - x, other.y - y)
    }

    public func offset(dx: Double, dy: Double) -> ASPoint {
        ASPoint(x + dx, y + dy)
    }

    public func clamped(to rect: ASRect) -> ASPoint {
        ASPoint(max(rect.minX, min(rect.maxX, x)), max(rect.minY, min(rect.maxY, y)))
    }

    public static func lerp(_ a: ASPoint, _ b: ASPoint, t: Double) -> ASPoint {
        ASPoint(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t)
    }
}

public struct ASRect: Equatable, Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = max(0, width)
        self.height = max(0, height)
    }

    public static func between(_ a: ASPoint, _ b: ASPoint) -> ASRect {
        let x0 = min(a.x, b.x)
        let y0 = min(a.y, b.y)
        return ASRect(x: x0, y: y0, width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width * 0.5 }
    public var midY: Double { y + height * 0.5 }
    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    public func insetBy(dx: Double, dy: Double) -> ASRect {
        ASRect(x: x + dx, y: y + dy, width: max(0, width - dx * 2), height: max(0, height - dy * 2))
    }

    public func contains(_ p: ASPoint) -> Bool {
        p.x >= minX && p.x <= maxX && p.y >= minY && p.y <= maxY
    }

    /// Clamps a translation delta for `box` so in-bounds boxes stay inside `self` and
    /// already-protruding boxes cannot move further outward while pulling inward smoothly without teleporting.
    public func clampedTranslation(for box: ASRect, dx: Double, dy: Double) -> (dx: Double, dy: Double) {
        let minDx = min(0, minX - box.minX)
        let maxDx = max(0, maxX - box.maxX)
        let minDy = min(0, minY - box.minY)
        let maxDy = max(0, maxY - box.maxY)
        return (max(minDx, min(maxDx, dx)), max(minDy, min(maxDy, dy)))
    }
}

public struct WindowSnapCandidate: Equatable, Sendable {
    public let windowID: UInt32
    public let rect: ASRect
    public let unclippedRect: ASRect
    public let ownerName: String
    public let title: String
    public let isMaximizedLike: Bool

    public init(
        windowID: UInt32 = 0,
        rect: ASRect,
        unclippedRect: ASRect? = nil,
        ownerName: String = "",
        title: String = "",
        isMaximizedLike: Bool
    ) {
        self.windowID = windowID
        self.rect = rect
        self.unclippedRect = unclippedRect ?? rect
        self.ownerName = ownerName
        self.title = title
        self.isMaximizedLike = isMaximizedLike
    }

    public static func make(
        windowID: UInt32 = 0,
        localRect: ASRect,
        unclippedLocalRect: ASRect? = nil,
        ownerName: String = "",
        title: String = "",
        screenSize: ASRect
    ) -> WindowSnapCandidate? {
        guard localRect.width >= 16 && localRect.height >= 16 else { return nil }
        let fullArea = max(1.0, screenSize.width * screenSize.height)
        let isMax = localRect.width >= screenSize.width * 0.92
            && localRect.height >= screenSize.height * 0.82
            && (localRect.width * localRect.height) / fullArea >= 0.78
        return WindowSnapCandidate(
            windowID: windowID,
            rect: localRect,
            unclippedRect: unclippedLocalRect ?? localRect,
            ownerName: ownerName,
            title: title,
            isMaximizedLike: isMax
        )
    }
}

public enum WindowSnapResolver {
    /// Returns all visible windows containing `point` in strict front-to-back Z-order.
    public static func candidatesContaining(
        at point: ASPoint,
        candidatesFrontToBack: [WindowSnapCandidate],
        allowMaximizedSnap: Bool
    ) -> [WindowSnapCandidate] {
        let hits = candidatesFrontToBack.filter { $0.rect.contains(point) }
        guard let frontmost = hits.first else { return [] }
        if !allowMaximizedSnap {
            if frontmost.isMaximizedLike { return [] }
            return [frontmost]
        }
        return hits
    }

    /// Resolves the topmost visible window candidate containing `point` in strict front-to-back Z-order
    /// (or a specific depth index when cycling overlapping windows in Window Capture mode).
    /// Crucially stops at the first hit when `!allowMaximizedSnap` so maximized foreground windows (e.g. Chrome)
    /// occlude tiled/split background windows underneath rather than piercing through them.
    public static func resolveCandidate(
        at point: ASPoint,
        candidatesFrontToBack: [WindowSnapCandidate],
        allowMaximizedSnap: Bool,
        depthIndex: Int = 0
    ) -> WindowSnapCandidate? {
        if depthIndex == 0 || !allowMaximizedSnap {
            guard let front = candidatesFrontToBack.first(where: { $0.rect.contains(point) }),
                  allowMaximizedSnap || !front.isMaximizedLike else { return nil }
            return front
        }
        let hits = candidatesContaining(
            at: point,
            candidatesFrontToBack: candidatesFrontToBack,
            allowMaximizedSnap: allowMaximizedSnap
        )
        guard !hits.isEmpty else { return nil }
        let idx = ((depthIndex % hits.count) + hits.count) % hits.count
        return hits[idx]
    }

    public static func resolve(
        at point: ASPoint,
        candidatesFrontToBack: [WindowSnapCandidate],
        allowMaximizedSnap: Bool
    ) -> ASRect? {
        resolveCandidate(
            at: point,
            candidatesFrontToBack: candidatesFrontToBack,
            allowMaximizedSnap: allowMaximizedSnap
        )?.rect
    }
}

public enum ResizeHandle: Int, CaseIterable, Sendable {
    case topLeft = 0
    case top = 1
    case topRight = 2
    case right = 3
    case bottomRight = 4
    case bottom = 5
    case bottomLeft = 6
    case left = 7

    public func position(in rect: ASRect) -> ASPoint {
        switch self {
        case .topLeft:     return ASPoint(rect.minX, rect.minY)
        case .top:         return ASPoint(rect.midX, rect.minY)
        case .topRight:    return ASPoint(rect.maxX, rect.minY)
        case .right:       return ASPoint(rect.maxX, rect.midY)
        case .bottomRight: return ASPoint(rect.maxX, rect.maxY)
        case .bottom:      return ASPoint(rect.midX, rect.maxY)
        case .bottomLeft:  return ASPoint(rect.minX, rect.maxY)
        case .left:        return ASPoint(rect.minX, rect.midY)
        }
    }
}

public enum GeometrySnap {
    /// Constrains `to` relative to `from` to form an exact square while preserving quadrant sign.
    public static func squareCorner(from: ASPoint, to: ASPoint) -> ASPoint {
        let dx = to.x - from.x
        let dy = to.y - from.y
        let side = max(abs(dx), abs(dy))
        let sx: Double = dx >= 0 ? 1.0 : -1.0
        let sy: Double = dy >= 0 ? 1.0 : -1.0
        return ASPoint(from.x + sx * side, from.y + sy * side)
    }

    /// Snaps direction to nearest 45-degree multiple (horizontal, vertical, or diagonal).
    public static func snapDirection(from: ASPoint, to: ASPoint) -> ASPoint {
        let dx = to.x - from.x
        let dy = to.y - from.y
        let len = hypot(dx, dy)
        guard len > 1e-5 else { return to }
        let angle = atan2(dy, dx)
        let step = Double.pi / 4.0
        let snapped = (angle / step).rounded() * step
        return ASPoint(from.x + cos(snapped) * len, from.y + sin(snapped) * len)
    }

    /// Constrains `to` relative to `from` to form an exact square that stays inside `bounds`.
    public static func squareCorner(from: ASPoint, to: ASPoint, in bounds: ASRect) -> ASPoint {
        let origin = from.clamped(to: bounds)
        let target = to.clamped(to: bounds)
        let dx = target.x - origin.x
        let dy = target.y - origin.y
        let sx: Double = (dx == 0 && bounds.maxX - origin.x <= 0) ? -1.0 : (dx >= 0 ? 1.0 : -1.0)
        let sy: Double = (dy == 0 && bounds.maxY - origin.y <= 0) ? -1.0 : (dy >= 0 ? 1.0 : -1.0)
        let availX = sx > 0 ? bounds.maxX - origin.x : origin.x - bounds.minX
        let availY = sy > 0 ? bounds.maxY - origin.y : origin.y - bounds.minY
        let side = min(max(abs(dx), abs(dy)), max(0, min(availX, availY)))
        return ASPoint(origin.x + sx * side, origin.y + sy * side).clamped(to: bounds)
    }

    /// Snaps direction to nearest 45-degree multiple and truncates the ray at `bounds`.
    public static func snapDirection(from: ASPoint, to: ASPoint, in bounds: ASRect) -> ASPoint {
        let origin = from.clamped(to: bounds)
        let raw = snapDirection(from: origin, to: to)
        if bounds.contains(raw) { return raw }
        let dx = to.x - origin.x
        let dy = to.y - origin.y
        let len = hypot(dx, dy)
        guard len > 1e-5 else { return to.clamped(to: bounds) }
        let step = Double.pi / 4.0
        let octant = ((Int((atan2(dy, dx) / step).rounded()) % 8) + 8) % 8
        let d = 0.5.squareRoot()
        let (ux, uy): (Double, Double) = switch octant {
        case 0: (1, 0)
        case 1: (d, d)
        case 2: (0, 1)
        case 3: (-d, d)
        case 4: (-1, 0)
        case 5: (-d, -d)
        case 6: (0, -1)
        default: (d, -d)
        }
        var maxLen = len
        if ux > 0 { maxLen = min(maxLen, (bounds.maxX - origin.x) / ux) }
        else if ux < 0 { maxLen = min(maxLen, (bounds.minX - origin.x) / ux) }
        if uy > 0 { maxLen = min(maxLen, (bounds.maxY - origin.y) / uy) }
        else if uy < 0 { maxLen = min(maxLen, (bounds.minY - origin.y) / uy) }
        let t = max(0, maxLen)
        return ASPoint(origin.x + ux * t, origin.y + uy * t).clamped(to: bounds)
    }
}

public enum CubicCurve {
    public static let segments = 48

    public static func point(p0: ASPoint, p1: ASPoint, p2: ASPoint, p3: ASPoint, t: Double) -> ASPoint {
        let u = 1.0 - t
        let tt = t * t
        let uu = u * u
        let uuu = uu * u
        let ttt = tt * t
        let x = uuu * p0.x + 3 * uu * t * p1.x + 3 * u * tt * p2.x + ttt * p3.x
        let y = uuu * p0.y + 3 * uu * t * p1.y + 3 * u * tt * p2.y + ttt * p3.y
        return ASPoint(x, y)
    }

    public static func flatten(p0: ASPoint, p1: ASPoint, p2: ASPoint, p3: ASPoint, count: Int = segments) -> [ASPoint] {
        (0...count).map { i in
            point(p0: p0, p1: p1, p2: p2, p3: p3, t: Double(i) / Double(count))
        }
    }

    public static func endTangent(p0: ASPoint, p1: ASPoint, p2: ASPoint, p3: ASPoint) -> ASPoint {
        let dx1 = p3.x - p2.x
        let dy1 = p3.y - p2.y
        if hypot(dx1, dy1) > 0.5 {
            let l = hypot(dx1, dy1)
            return ASPoint(dx1 / l, dy1 / l)
        }
        let dx2 = p3.x - p1.x
        let dy2 = p3.y - p1.y
        if hypot(dx2, dy2) > 0.5 {
            let l = hypot(dx2, dy2)
            return ASPoint(dx2 / l, dy2 / l)
        }
        let dx3 = p3.x - p0.x
        let dy3 = p3.y - p0.y
        let l = max(1e-5, hypot(dx3, dy3))
        return ASPoint(dx3 / l, dy3 / l)
    }

    /// Splits cubic curve `[0, t]` via de Casteljau so arrow shaft terminates cleanly at arrowhead base.
    public static func splitLeft(
        p0: ASPoint,
        p1: ASPoint,
        p2: ASPoint,
        p3: ASPoint,
        t: Double
    ) -> (ASPoint, ASPoint, ASPoint, ASPoint) {
        let q0 = ASPoint.lerp(p0, p1, t: t)
        let q1 = ASPoint.lerp(p1, p2, t: t)
        let q2 = ASPoint.lerp(p2, p3, t: t)
        let r0 = ASPoint.lerp(q0, q1, t: t)
        let r1 = ASPoint.lerp(q1, q2, t: t)
        let s0 = ASPoint.lerp(r0, r1, t: t)
        return (p0, q0, r0, s0)
    }

    public static func tAtArcFromEnd(pts: [ASPoint], arcFromEnd: Double) -> Double {
        guard pts.count >= 2 else { return 1.0 }
        var accum = 0.0
        for i in stride(from: pts.count - 1, through: 1, by: -1) {
            let segLen = pts[i].distance(to: pts[i - 1])
            if accum + segLen >= arcFromEnd && segLen > 1e-6 {
                let rem = arcFromEnd - accum
                let frac = 1.0 - (rem / segLen)
                return (Double(i - 1) + frac) / Double(pts.count - 1)
            }
            accum += segLen
        }
        return 0.0
    }

    public static func distanceToSegment(p: ASPoint, a: ASPoint, b: ASPoint) -> Double {
        let vx = b.x - a.x
        let vy = b.y - a.y
        let len2 = vx * vx + vy * vy
        if len2 < 1e-8 { return p.distance(to: a) }
        let t = max(0.0, min(1.0, ((p.x - a.x) * vx + (p.y - a.y) * vy) / len2))
        let proj = ASPoint(a.x + t * vx, a.y + t * vy)
        return p.distance(to: proj)
    }

    public static func distanceToPolyline(p: ASPoint, pts: [ASPoint]) -> Double {
        guard !pts.isEmpty else { return .infinity }
        if pts.count == 1 { return p.distance(to: pts[0]) }
        var best = Double.infinity
        for i in 0..<(pts.count - 1) {
            best = min(best, distanceToSegment(p: p, a: pts[i], b: pts[i + 1]))
        }
        return best
    }
}

public struct AnnotationStyle: Equatable, Codable, Sendable {
    public var color: RGBAColor
    public var lineWidth: Double

    public init(color: RGBAColor, lineWidth: Double = 4.0) {
        self.color = color
        self.lineWidth = max(1.0, min(48.0, lineWidth))
    }
}

public enum AnnotationKind: Equatable, Codable, Sendable {
    case rect(a: ASPoint, b: ASPoint, cornerRadius: Double, filled: Bool)
    case arrow(from: ASPoint, c1: ASPoint, c2: ASPoint, to: ASPoint)
    case text(pos: ASPoint, text: String, fontSize: Double, fontFamily: String, bold: Bool, italic: Bool,
              measuredWidth: Double, measuredHeight: Double, wrappingWidth: Double? = nil)
    case highlight(a: ASPoint, b: ASPoint, cornerRadius: Double)
    case blur(a: ASPoint, b: ASPoint, blurRadius: Double, cornerRadius: Double)
    case glow(a: ASPoint, b: ASPoint, cornerRadius: Double)
    case number(center: ASPoint, tip: ASPoint, number: Int, fontSize: Double)
    case line(from: ASPoint, to: ASPoint)
    case ellipse(a: ASPoint, b: ASPoint, filled: Bool)
    case freehand(points: FreehandStroke)

    public static func freehand(points: [ASPoint]) -> Self { .freehand(points: FreehandStroke(points)) }

    public static func text(
        pos: ASPoint, text: String, fontSize: Double, fontFamily: String, bold: Bool, italic: Bool,
        wrappingWidth: Double?
    ) -> AnnotationKind {
        let size = AnnotationRenderer.measureText(
            text, fontFamily: fontFamily, fontSize: fontSize, bold: bold, italic: italic, wrappingWidth: wrappingWidth
        )
        return .text(pos: pos, text: text, fontSize: fontSize, fontFamily: fontFamily, bold: bold, italic: italic,
                     measuredWidth: size.width, measuredHeight: size.height, wrappingWidth: wrappingWidth)
    }

    public static func straightArrow(from: ASPoint, to: ASPoint) -> AnnotationKind {
        .arrow(
            from: from,
            c1: ASPoint.lerp(from, to, t: 1.0 / 3.0),
            c2: ASPoint.lerp(from, to, t: 2.0 / 3.0),
            to: to
        )
    }

    public static func badgeRadius(fontSize: Double, number: Int) -> Double {
        let digits = String(number.magnitude).count
        let base = fontSize * 0.78
        return digits <= 2 ? base : base + Double(digits - 2) * fontSize * 0.22
    }

    package var numberLeaderTip: ASPoint? {
        guard case .number(let center, let tip, let n, let size) = self,
              center.distance(to: tip) > Self.badgeRadius(fontSize: size, number: n) + 6 else { return nil }
        return tip
    }

    public static func arrowHeadLength(lineWidth: Double) -> Double {
        max(12.0, lineWidth * 3.6 + 4.0)
    }
}

package struct EndpointHandle {
    package enum End { case start, end }
    package let end: End
    package let position: ASPoint
    package let anchor: ASPoint
}

public struct AnnotationObject: Equatable, Identifiable, Codable, Sendable {
    public var id: UUID
    public var style: AnnotationStyle
    public var kind: AnnotationKind

    public init(id: UUID = UUID(), style: AnnotationStyle, kind: AnnotationKind) {
        self.id = id
        self.style = style
        self.kind = kind
    }

    public var boundingBox: ASRect {
        switch kind {
        case .rect(let a, let b, _, _),
             .highlight(let a, let b, _),
             .blur(let a, let b, _, _),
             .glow(let a, let b, _),
             .ellipse(let a, let b, _):
            return ASRect.between(a, b)
        case .line(let from, let to):
            return ASRect.between(from, to)
        case .arrow(let from, let c1, let c2, let to):
            let pts = CubicCurve.flatten(p0: from, p1: c1, p2: c2, p3: to, count: 24)
            let xs = pts.map(\.x)
            let ys = pts.map(\.y)
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else {
                return ASRect.between(from, to)
            }
            return ASRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        case .text(let pos, _, _, _, _, _, let width, let height, _):
            return ASRect(x: pos.x, y: pos.y, width: width, height: height)
        case .number(let center, let tip, let n, let fontSize):
            let r = AnnotationKind.badgeRadius(fontSize: fontSize, number: n)
            let x0 = min(center.x - r, tip.x)
            let y0 = min(center.y - r, tip.y)
            let x1 = max(center.x + r, tip.x)
            let y1 = max(center.y + r, tip.y)
            return ASRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        case .freehand(let stroke): return stroke.bounds
        }
    }

    /// Control-point envelope enclosing interactive handles (all 4 Bezier control points for arrows; `boundingBox` otherwise).
    public var controlBounds: ASRect {
        if case .arrow(let from, let c1, let c2, let to) = kind {
            let minX = min(min(from.x, to.x), min(c1.x, c2.x))
            let maxX = max(max(from.x, to.x), max(c1.x, c2.x))
            let minY = min(min(from.y, to.y), min(c1.y, c2.y))
            let maxY = max(max(from.y, to.y), max(c1.y, c2.y))
            return ASRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }
        return boundingBox
    }

    public mutating func appendFreehandSample(_ point: ASPoint) {
        guard case .freehand(var stroke) = kind else { return }
        // Move the value out before writing: the enum must not keep an artificial
        // second owner. A real undo snapshot still triggers copy-on-write.
        kind = .line(from: point, to: point)
        stroke.append(point)
        kind = .freehand(points: stroke)
    }

    public var supportsCornerRadius: Bool {
        switch kind {
        case .rect, .highlight, .blur, .glow:
            return true
        default:
            return false
        }
    }

    public var resizeHandles: [ResizeHandle] {
        switch kind {
        case .line, .arrow, .freehand, .number: return []
        case .text: return [.topLeft, .topRight, .bottomLeft, .bottomRight]
        default: return ResizeHandle.allCases
        }
    }

    package var showsSelectionFrame: Bool {
        switch kind {
        case .line, .arrow: return false
        default: return true
        }
    }

    package var endpointHandles: [EndpointHandle] {
        switch kind {
        case .line(let from, let to), .arrow(let from, _, _, let to):
            return [EndpointHandle(end: .start, position: from, anchor: to),
                    EndpointHandle(end: .end, position: to, anchor: from)]
        case .number(let center, _, _, _):
            return kind.numberLeaderTip.map { [EndpointHandle(end: .end, position: $0, anchor: center)] } ?? []
        default: return []
        }
    }

    // Derive every drag sample from the geometry at mouse-down, not the previous sample.
    package func movingEndpoint(_ handle: EndpointHandle, to point: ASPoint, within bounds: ASRect? = nil) -> AnnotationKind {
        func clamp(_ p: ASPoint) -> ASPoint { bounds.map { p.clamped(to: $0) } ?? p }
        let target = clamp(point)
        let start = handle.end == .start ? target : handle.anchor
        let end = handle.end == .end ? target : handle.anchor
        switch kind {
        case .line: return .line(from: start, to: end)
        case .number(let center, _, let n, let size):
            return .number(center: center, tip: target, number: n, fontSize: size)
        case .arrow(let from, let c1, let c2, let to):
            // Translating a straight arrow can round its thirds differently from re-interpolating.
            if c1.distance(to: .lerp(from, to, t: 1.0 / 3)) < 1e-8,
               c2.distance(to: .lerp(from, to, t: 2.0 / 3)) < 1e-8 {
                return .straightArrow(from: start, to: end)
            }
            let dx = target.x - handle.position.x, dy = target.y - handle.position.y
            return .arrow(
                from: start,
                c1: handle.end == .start ? clamp(c1.offset(dx: dx, dy: dy)) : c1,
                c2: handle.end == .end ? clamp(c2.offset(dx: dx, dy: dy)) : c2,
                to: end
            )
        default: return kind
        }
    }

    package func visibleResizeHandles(in projectedBounds: ASRect) -> [ResizeHandle] {
        resizeHandles.filter { handle in
            switch handle {
            case .top, .bottom: return projectedBounds.width >= 36
            case .left, .right: return projectedBounds.height >= 36
            default: return true
            }
        }
    }

    public var cornerRadius: Double {
        switch kind {
        case .rect(_, _, let r, _),
             .highlight(_, _, let r),
             .blur(_, _, _, let r),
             .glow(_, _, let r):
            return r
        default:
            return 0
        }
    }

    public var maxCornerRadius: Double {
        let box = boundingBox
        return max(0, min(box.width, box.height) * 0.5)
    }

    /// Position of the interactive corner-radius handle (inset from top-right corner like AirSnip ADR 0010/0011).
    public var cornerHandlePoint: ASPoint? {
        guard supportsCornerRadius else { return nil }
        let box = boundingBox
        guard box.width >= 20 && box.height >= 20 else { return nil }
        let clampedR = max(0, min(maxCornerRadius, cornerRadius))
        let inset = max(10.0, clampedR * 0.7071 + 8.0)
        let hx = max(box.midX, box.maxX - inset)
        let hy = min(box.midY, box.minY + inset)
        return ASPoint(hx, hy)
    }

    public mutating func setCornerRadius(_ radius: Double) {
        let r = max(0, min(maxCornerRadius, radius))
        switch kind {
        case .rect(let a, let b, _, let filled):
            kind = .rect(a: a, b: b, cornerRadius: r, filled: filled)
        case .highlight(let a, let b, _):
            kind = .highlight(a: a, b: b, cornerRadius: r)
        case .blur(let a, let b, let br, _):
            kind = .blur(a: a, b: b, blurRadius: br, cornerRadius: r)
        case .glow(let a, let b, _):
            kind = .glow(a: a, b: b, cornerRadius: r)
        default:
            break
        }
    }

    public var curveControlPoints: (c1: ASPoint, c2: ASPoint, from: ASPoint, to: ASPoint)? {
        if case .arrow(let from, let c1, let c2, let to) = kind {
            return (c1, c2, from, to)
        }
        return nil
    }

    public mutating func setCurveControlPoint(index: Int, to pt: ASPoint) {
        if case .arrow(let from, var c1, var c2, let to) = kind {
            if index == 0 { c1 = pt } else { c2 = pt }
            kind = .arrow(from: from, c1: c1, c2: c2, to: to)
        }
    }

    public mutating func resetCurveToStraight() -> Bool {
        guard case .arrow(let from, _, _, let to) = kind else { return false }
        let straight = AnnotationKind.straightArrow(from: from, to: to)
        if straight == kind { return false }
        kind = straight
        return true
    }

    public mutating func translate(dx: Double, dy: Double) {
        switch kind {
        case .rect(let a, let b, let r, let filled):
            kind = .rect(a: a.offset(dx: dx, dy: dy), b: b.offset(dx: dx, dy: dy), cornerRadius: r, filled: filled)
        case .arrow(let from, let c1, let c2, let to):
            kind = .arrow(
                from: from.offset(dx: dx, dy: dy),
                c1: c1.offset(dx: dx, dy: dy),
                c2: c2.offset(dx: dx, dy: dy),
                to: to.offset(dx: dx, dy: dy)
            )
        case .text(let pos, let text, let fs, let ff, let bold, let italic, let mw, let mh, let wrap):
            kind = .text(pos: pos.offset(dx: dx, dy: dy), text: text, fontSize: fs, fontFamily: ff, bold: bold, italic: italic,
                         measuredWidth: mw, measuredHeight: mh, wrappingWidth: wrap)
        case .highlight(let a, let b, let r):
            kind = .highlight(a: a.offset(dx: dx, dy: dy), b: b.offset(dx: dx, dy: dy), cornerRadius: r)
        case .blur(let a, let b, let br, let cr):
            kind = .blur(a: a.offset(dx: dx, dy: dy), b: b.offset(dx: dx, dy: dy), blurRadius: br, cornerRadius: cr)
        case .glow(let a, let b, let r):
            kind = .glow(a: a.offset(dx: dx, dy: dy), b: b.offset(dx: dx, dy: dy), cornerRadius: r)
        case .number(let center, let tip, let n, let fs):
            kind = .number(center: center.offset(dx: dx, dy: dy), tip: tip.offset(dx: dx, dy: dy), number: n, fontSize: fs)
        case .line(let from, let to):
            kind = .line(from: from.offset(dx: dx, dy: dy), to: to.offset(dx: dx, dy: dy))
        case .ellipse(let a, let b, let filled):
            kind = .ellipse(a: a.offset(dx: dx, dy: dy), b: b.offset(dx: dx, dy: dy), filled: filled)
        case .freehand(var stroke):
            stroke.move(dx: dx, dy: dy)
            kind = .freehand(points: stroke)
        }
    }

    public mutating func applyResize(from oldBox: ASRect, to newBox: ASRect) {
        let ow = max(1.0, oldBox.width)
        let oh = max(1.0, oldBox.height)
        func mapPt(_ p: ASPoint) -> ASPoint {
            let nx = newBox.minX + ((p.x - oldBox.minX) / ow) * newBox.width
            let ny = newBox.minY + ((p.y - oldBox.minY) / oh) * newBox.height
            return ASPoint(nx, ny)
        }
        switch kind {
        case .rect(let a, let b, let r, let filled):
            kind = .rect(a: mapPt(a), b: mapPt(b), cornerRadius: r, filled: filled)
        case .arrow(let from, let c1, let c2, let to):
            kind = .arrow(from: mapPt(from), c1: mapPt(c1), c2: mapPt(c2), to: mapPt(to))
        case .text(_, let text, let fs, let ff, let bold, let italic, _, _, let wrap):
            let ratio = max(0.3, newBox.height / oh)
            let newFS = max(10.0, min(96.0, fs * ratio))
            kind = .text(pos: ASPoint(newBox.minX, newBox.minY), text: text, fontSize: newFS, fontFamily: ff, bold: bold, italic: italic,
                         wrappingWidth: wrap.map { $0 * (newFS / fs) })
        case .highlight(let a, let b, let r):
            kind = .highlight(a: mapPt(a), b: mapPt(b), cornerRadius: r)
        case .blur(let a, let b, let br, let cr):
            kind = .blur(a: mapPt(a), b: mapPt(b), blurRadius: br, cornerRadius: cr)
        case .glow(let a, let b, let r):
            kind = .glow(a: mapPt(a), b: mapPt(b), cornerRadius: r)
        case .number(let center, let tip, let n, let fs):
            kind = .number(center: mapPt(center), tip: mapPt(tip), number: n, fontSize: fs)
        case .line(let from, let to):
            kind = .line(from: mapPt(from), to: mapPt(to))
        case .ellipse(let a, let b, let filled):
            kind = .ellipse(a: mapPt(a), b: mapPt(b), filled: filled)
        case .freehand(let pts):
            kind = .freehand(points: pts.points.map { mapPt($0.offset(dx: pts.offset.x, dy: pts.offset.y)) })
        }
    }

    public func hitTestBody(_ point: ASPoint, tolerance: Double = 6.0) -> Bool {
        hitTestBody(point, tolerance: tolerance, displayScale: 1)
    }

    package func hitTestBody(_ point: ASPoint, tolerance: Double, displayScale: Double) -> Bool {
        let margin = 3.0 / displayScale
        let pad = max(tolerance / displayScale, style.lineWidth * 0.5 + margin)
        switch kind {
        case .rect(let a, let b, _, let filled):
            let box = ASRect.between(a, b)
            if filled { return box.insetBy(dx: -pad, dy: -pad).contains(point) }
            let outer = box.insetBy(dx: -pad, dy: -pad)
            let inner = box.insetBy(dx: pad, dy: pad)
            return outer.contains(point) && (!inner.contains(point) || box.width <= pad * 2 || box.height <= pad * 2)
        case .highlight(let a, let b, _),
             .blur(let a, let b, _, _),
             .glow(let a, let b, _):
            return ASRect.between(a, b).insetBy(dx: -margin, dy: -margin).contains(point)
        case .text:
            return boundingBox.insetBy(dx: -margin, dy: -margin).contains(point)
        case .arrow(let from, let c1, let c2, let to):
            let pts = CubicCurve.flatten(p0: from, p1: c1, p2: c2, p3: to, count: 32)
            return CubicCurve.distanceToPolyline(p: point, pts: pts) <= max(pad, 8.0 / displayScale)
        case .line(let from, let to):
            return CubicCurve.distanceToSegment(p: point, a: from, b: to) <= max(pad, 7.0 / displayScale)
        case .ellipse(let a, let b, let filled):
            let box = ASRect.between(a, b)
            let rx = max(1.0, box.width * 0.5)
            let ry = max(1.0, box.height * 0.5)
            let dx = point.x - box.midX
            let dy = point.y - box.midY
            let norm = hypot(dx / rx, dy / ry)
            if filled {
                return norm <= 1.0 + pad / min(rx, ry)
            }
            let delta = abs(norm - 1.0) * min(rx, ry)
            return delta <= pad
        case .number(let center, let tip, let n, let fs):
            let r = AnnotationKind.badgeRadius(fontSize: fs, number: n)
            if point.distance(to: center) <= r + 4.0 / displayScale { return true }
            if kind.numberLeaderTip != nil {
                return CubicCurve.distanceToSegment(p: point, a: center, b: tip) <= max(pad, 7.0 / displayScale)
            }
            return false
        case .freehand(let pts):
            return CubicCurve.distanceToPolyline(p: point.offset(dx: -pts.offset.x, dy: -pts.offset.y), pts: pts.points)
                <= max(pad, 7.0 / displayScale)
        }
    }

    /// EDT-11: Selected object's bounding frame edge (~6pt ring; or entire box if object <= 14pt).
    public func hitTestFrameBorder(_ point: ASPoint, band: Double = 6.0) -> Bool {
        let box = boundingBox
        let outer = box.insetBy(dx: -band, dy: -band)
        guard outer.contains(point) else { return false }
        if box.width <= 14.0 || box.height <= 14.0 { return true }
        let inner = box.insetBy(dx: band, dy: band)
        return !inner.contains(point)
    }
}

public final class AnnotationDocument {
    public static let maxHistory = 100

    public struct Snapshot: Equatable {
        public let objects: [AnnotationObject]
        public let undoStack: [[AnnotationObject]]
        public let redoStack: [[AnnotationObject]]

        public init(objects: [AnnotationObject] = [], undoStack: [[AnnotationObject]] = [], redoStack: [[AnnotationObject]] = []) {
            self.objects = objects
            self.undoStack = undoStack
            self.redoStack = redoStack
        }

        public func translated(by delta: ASPoint) -> Snapshot {
            func translate(_ frame: [AnnotationObject]) -> [AnnotationObject] {
                frame.map { object in
                    var translated = object
                    translated.translate(dx: delta.x, dy: delta.y)
                    return translated
                }
            }
            return Snapshot(objects: translate(objects), undoStack: undoStack.map(translate), redoStack: redoStack.map(translate))
        }
    }

    public private(set) var objects: [AnnotationObject] = [] {
        didSet {
            revision &+= 1
            onRevisionChange?()
        }
    }
    public var onRevisionChange: (() -> Void)?
    public private(set) var revision: UInt64 = 0
    public var selectedID: UUID? { didSet { if selectedID != oldValue { endNudge() } } }
    private struct Nudge {
        let previous: [AnnotationObject]
        var deadline: TimeInterval
    }
    private var nudge: Nudge?
    private var gestureStart: [AnnotationObject]?

    public func endNudge() {
        guard let nudge else { return }
        self.nudge = nil
        if nudge.previous != objects { recordEdit(from: nudge.previous) }
    }

    public func nudgeSelected(dx: Double, dy: Double, at time: TimeInterval) {
        guard let id = selectedID, let index = objects.firstIndex(where: { $0.id == id }), dx != 0 || dy != 0 else { return }
        endGesture()
        if let nudge, time >= nudge.deadline { endNudge() }
        let deadline = time + 0.35
        if nudge == nil { nudge = Nudge(previous: objects, deadline: deadline) }
        else { nudge?.deadline = deadline }
        objects[index].translate(dx: dx, dy: dy)
    }
    private var undoStack: [[AnnotationObject]] = []
    private var redoStack: [[AnnotationObject]] = []

    public init() {}

    public init(snapshot: Snapshot) {
        objects = snapshot.objects
        undoStack = snapshot.undoStack
        redoStack = snapshot.redoStack
    }

    public var snapshot: Snapshot {
        guard let previous = pendingEdit else { return Snapshot(objects: objects, undoStack: undoStack, redoStack: redoStack) }
        var history = undoStack
        Self.pushUndoSnapshot(previous, onto: &history)
        return Snapshot(objects: objects, undoStack: history)
    }

    private var pendingEdit: [AnnotationObject]? {
        guard let previous = gestureStart ?? nudge?.previous, previous != objects else { return nil }
        return previous
    }

    public var canUndo: Bool { !undoStack.isEmpty || pendingEdit != nil }
    public var canRedo: Bool { !redoStack.isEmpty && pendingEdit == nil }
    public var isEmpty: Bool { objects.isEmpty }

    public var selectedObject: AnnotationObject? {
        guard let id = selectedID else { return nil }
        return objects.first { $0.id == id }
    }

    public func recordSnapshotForMutation() {
        endGesture()
        endNudge()
        gestureStart = objects
    }

    public func endGesture() {
        guard let previous = gestureStart else { return }
        gestureStart = nil
        if previous != objects { recordEdit(from: previous) }
    }

    private func recordEdit(from previous: [AnnotationObject]) {
        Self.pushUndoSnapshot(previous, onto: &undoStack)
        redoStack.removeAll()
    }

    private static func pushUndoSnapshot(_ snap: [AnnotationObject], onto undoStack: inout [[AnnotationObject]]) {
        if undoStack.last == snap { return }
        undoStack.append(snap)
        if undoStack.first == [] {
            guard undoStack.count > Self.maxHistory + 1 else { return }
            undoStack.remove(at: 1)
            if undoStack[1].isEmpty { undoStack.remove(at: 1) }
        } else if undoStack.count > Self.maxHistory {
            undoStack.removeFirst(undoStack.count - Self.maxHistory)
        }
    }

    public func add(_ object: AnnotationObject, select: Bool = true) {
        endGesture()
        endNudge()
        recordEdit(from: objects)
        objects.append(object)
        if select {
            selectedID = object.id
        }
    }

    public func updateObject(id: UUID, recordUndo: Bool, mutate: (inout AnnotationObject) -> Void) {
        guard let idx = objects.firstIndex(where: { $0.id == id }) else { return }
        if recordUndo {
            var updated = objects[idx]
            mutate(&updated)
            guard updated != objects[idx] else { return }
            endGesture()
            endNudge()
            recordEdit(from: objects)
            objects[idx] = updated
        } else {
            endNudge()
            mutate(&objects[idx])
        }
    }

    @discardableResult
    public func deleteSelected() -> Bool {
        guard let id = selectedID, let idx = objects.firstIndex(where: { $0.id == id }) else {
            return false
        }
        endGesture()
        endNudge()
        recordEdit(from: objects)
        objects.remove(at: idx)
        selectedID = nil
        return true
    }

    @discardableResult
    public func undo() -> Bool {
        guard canUndo else { return false }
        endGesture()
        endNudge()
        guard let prev = undoStack.popLast() else { return false }
        redoStack.append(objects)
        objects = prev
        if let sel = selectedID, !objects.contains(where: { $0.id == sel }) {
            selectedID = nil
        }
        return true
    }

    @discardableResult
    public func redo() -> Bool {
        guard pendingEdit == nil, let next = redoStack.popLast() else { return false }
        endGesture()
        endNudge()
        undoStack.append(objects)
        objects = next
        if let sel = selectedID, !objects.contains(where: { $0.id == sel }) {
            selectedID = nil
        }
        return true
    }

    public func clearAll() {
        gestureStart = nil
        nudge = nil
        objects.removeAll()
        selectedID = nil
        undoStack.removeAll()
        redoStack.removeAll()
    }

    public func nextMarkerNumber() -> Int? {
        var maxNum = 0
        for obj in objects {
            if case .number(_, _, let n, _) = obj.kind {
                maxNum = max(maxNum, n)
            }
        }
        return maxNum == Int.max ? nil : maxNum + 1
    }

    /// Topmost object hitting `point` (back-to-front in z-order).
    public func hitTopmostObject(at point: ASPoint, excluding excludedID: UUID? = nil) -> AnnotationObject? {
        hitTopmostObject(at: point, excluding: excludedID, displayScale: 1)
    }

    package func hitTopmostObject(at point: ASPoint, excluding excludedID: UUID? = nil, displayScale: Double) -> AnnotationObject? {
        for obj in objects.reversed() {
            if obj.id != excludedID, obj.hitTestBody(point, tolerance: 6, displayScale: displayScale) {
                return obj
            }
        }
        return nil
    }
}
