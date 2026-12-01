import CoreGraphics
import Foundation

/// The committed midpoint curves never change when a sample arrives. Only the final
/// straight segment is provisional; the renderer adds it to the current CGContext path.
public struct FreehandStroke: Codable, Equatable, @unchecked Sendable {
    private final class Geometry {
        var points: [ASPoint] = []
        var path = CGMutablePath()
        var bounds = CGRect.null

        init() {}
        init(copying other: Geometry) {
            points = other.points
            path = other.path.mutableCopy()!
            bounds = other.bounds
        }
        func append(_ point: ASPoint) {
            if points.isEmpty { path.move(to: point.cgPoint) }
            else if points.count >= 2, let previous = points.last {
                path.addQuadCurve(to: ASPoint.lerp(previous, point, t: 0.5).cgPoint, control: previous.cgPoint)
            }
            points.append(point)
            bounds = bounds.union(CGRect(origin: point.cgPoint, size: .zero))
        }
    }

    private var geometry = Geometry()
    public private(set) var offset = ASPoint(0, 0)
    var storageID: ObjectIdentifier { ObjectIdentifier(geometry) }
    var points: [ASPoint] { geometry.points }
    var path: CGPath { geometry.path }
    var bounds: ASRect {
        let b = geometry.bounds
        guard !b.isNull else { return ASRect(x: offset.x, y: offset.y, width: 1, height: 1) }
        return ASRect(x: b.minX + offset.x, y: b.minY + offset.y, width: max(1,b.width), height: max(1,b.height))
    }

    init(_ points: [ASPoint]) {
        for point in points { geometry.append(point) }
    }

    mutating func append(_ point: ASPoint) {
        let local = point.offset(dx: -offset.x, dy: -offset.y)
        guard geometry.points.last.map({ $0.distance(to: local) >= 2 }) ?? true else { return }
        if !isKnownUniquelyReferenced(&geometry) { geometry = Geometry(copying: geometry) }
        geometry.append(local)
    }

    mutating func move(dx: Double, dy: Double) { offset = offset.offset(dx: dx, dy: dy) }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        if lhs.offset == rhs.offset { return lhs.geometry === rhs.geometry || lhs.points == rhs.points }
        guard lhs.points.count == rhs.points.count else { return false }
        return zip(lhs.points, rhs.points).allSatisfy { left, right in
            left.offset(dx: lhs.offset.x, dy: lhs.offset.y) == right.offset(dx: rhs.offset.x, dy: rhs.offset.y)
        }
    }

    // Preserve the existing encoded point-array format, including old documents.
    public init(from decoder: Decoder) throws { self.init(try [ASPoint](from: decoder)) }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        for point in geometry.points { try container.encode(point.offset(dx: offset.x, dy: offset.y)) }
    }
}
