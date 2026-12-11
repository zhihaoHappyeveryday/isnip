import CoreGraphics
import XCTest
@testable import AirSnipCore

final class AnnotationProjectionTests: XCTestCase {
    func testProjectedGizmoBoundsLeaveRoomForEndpointsAndTheirShadows() {
        let start = ASPoint(15, 20), end = ASPoint(115, 20)
        let style = AnnotationStyle(color: .init(r: 255, g: 0, b: 0))
        let projection = AnnotationProjection(origin: ASPoint(31, -42), scale: CGSize(width: 0.4, height: 0.55))
        let kinds: [AnnotationKind] = [.line(from: start, to: end), .straightArrow(from: start, to: end),
                                       .number(center: start, tip: end, number: 100, fontSize: 18)]
        for kind in kinds {
            let object = AnnotationObject(style: style, kind: kind)
            let bounds = AnnotationRenderer.gizmoBounds(for: object, projection: projection)
            for handle in object.endpointHandles {
                let p = projection.canvasPoint(handle.position)
                XCTAssertTrue(bounds.contains(CGRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16)))
            }
        }
    }

    func testBadgeLeaderHandleAppearsOnlyPastTheRenderedThreshold() {
        let center = ASPoint(0, 0), size = 20.0, n = 123
        let threshold = AnnotationKind.badgeRadius(fontSize: size, number: n) + 6
        for distance in [threshold - 1, threshold, threshold + 1] {
            let tip = ASPoint(distance, 0)
            let object = AnnotationObject(style: AnnotationStyle(color: .init(r: 255, g: 0, b: 0)),
                                          kind: .number(center: center, tip: tip, number: n, fontSize: size))
            XCTAssertEqual(object.endpointHandles.map(\.position), distance > threshold ? [tip] : [])
        }
    }

    func testFractionalCropNormalizesEveryObjectAndHistoryFrameWithoutChangingPixels() throws {
        let selection = ASRect(x: 10.25, y: 8.75, width: 300.5, height: 192)
        let crop = try XCTUnwrap(AnnotationCrop(selection: selection, scale: 2, imageWidth: 620, imageHeight: 400))
        XCTAssertEqual(crop.pixelRect, CGRect(x: 20, y: 17, width: 600, height: 383))
        XCTAssertEqual(crop.origin, ASPoint(10, 8.5))

        let ids = (0..<10).map { _ in UUID() }
        let reference = objects(startingAt: ASPoint(0, 0), ids: ids)
        let original = objects(startingAt: ASPoint(10, 8.5), ids: ids)
        let snapshot = AnnotationDocument.Snapshot(objects: original, undoStack: [[], Array(original.dropLast())],
                                                   redoStack: [Array(original.dropFirst())])
        var normalized = snapshot.translated(by: ASPoint(-crop.origin.x, -crop.origin.y))
        let expected = AnnotationDocument.Snapshot(objects: reference, undoStack: [[], Array(reference.dropLast())],
                                                   redoStack: [Array(reference.dropFirst())])
        XCTAssertEqual(normalized, expected)

        let point = ASPoint(40, 180)
        let origin = ASPoint(-8.5, -160.25)
        for (scale, expectedPoint) in [(0.5, ASPoint(11.5, -70.25)), (1, ASPoint(31.5, 19.75)), (2, ASPoint(71.5, 199.75))] {
            let projection = AnnotationProjection(origin: origin, scale: CGSize(width: scale, height: scale))
            XCTAssertEqual(projection.canvasPoint(point), expectedPoint)
            XCTAssertEqual(projection.documentPoint(expectedPoint), point)
            XCTAssertEqual(point.cgPoint.applying(projection.transform), expectedPoint.cgPoint)
            normalized = AnnotationDocument(snapshot: normalized).snapshot
            XCTAssertEqual(normalized, expected)
        }

        var raster = [UInt8](repeating: 255, count: 600 * 383 * 4)
        for y in 36..<110 {
            for x in 196..<242 {
                let offset = (y * 600 + x) * 4
                raster[offset..<offset + 3] = [0, 0, 0]
            }
        }
        let raw = try XCTUnwrap(PixelBufferRGBA(width: 600, height: 383, rgba: raster).makeCGImage())
        let baked = try XCTUnwrap(AnnotationRenderer.bakeOutput(rawSelection: raw, objects: normalized.objects,
                                                               selectionOrigin: ASPoint(0, 0), pixelScale: 2))
        let onePass = try XCTUnwrap(AnnotationRenderer.bakeOutput(rawSelection: raw, objects: original,
                                                                 selectionOrigin: ASPoint(10, 8.5), pixelScale: 2))
        let pixels = try XCTUnwrap(PixelBufferRGBA(cgImage: baked))
        XCTAssertEqual(pixels, PixelBufferRGBA(cgImage: onePass))
        let ink = RGBAColor(r: 210, g: 20, b: 16)
        XCTAssertEqual(pixels.pixel(x: 589, y: 379), ink, "Clipped rectangle at the bottom edge")
        XCTAssertEqual(Int(pixels.pixel(x: 32, y: 190).g), 98, accuracy: 2, "Translucent ellipse over the dimmed region")
        XCTAssertEqual(pixels.pixel(x: 39, y: 115), ink, "Line midpoint")
        XCTAssertEqual(pixels.pixel(x: 181, y: 113), ink, "Cubic arrow at t = 0.5")
        XCTAssertEqual(pixels.pixel(x: 95, y: 307), ink, "Freehand start, including its separate translation")
        XCTAssertEqual(pixels.pixel(x: 506, y: 228), ink, "Badge beneath its white label")
        XCTAssertEqual(Int(pixels.pixel(x: 80, y: 48).g), 156, accuracy: 2, "Multiply highlight inside the spotlight")
        XCTAssertEqual(pixels.pixel(x: 500, y: 70).g, 255, "Unpainted spotlight interior")
        XCTAssertEqual(Int(pixels.pixel(x: 20, y: 70).g), 122, accuracy: 2, "Outside the spotlight")
        XCTAssertEqual(pixels.pixel(x: 197, y: 47).g, 0, "Rounded blur corner leaves the black source")
        XCTAssertEqual(Int(pixels.pixel(x: 241, y: 70).g), 122, accuracy: 3, "Blur averages the interior black/white edge")

        func hasTextInk(in rows: Range<Int>) -> Bool {
            rows.contains { y in
                (272..<392).contains { x in
                    let sample = pixels.pixel(x: x, y: y)
                    return Int(sample.r) - Int(sample.g) > 80
                }
            }
        }
        XCTAssertFalse(hasTextInk(in: 150..<159), "The text must not start above its measured origin")
        XCTAssertTrue(hasTextInk(in: 162..<190), "First line contains Chinese glyphs")
        XCTAssertTrue(hasTextInk(in: 195..<219), "Second line starts below the explicit line break")
        XCTAssertTrue(hasTextInk(in: 229..<257), "The canonical width wraps the English line")
    }

    func testOverlappingSpotlightsPreserveTheUnionAndRoundTheirCornersAtBothScales() throws {
        let style = AnnotationStyle(color: RGBAColor(r: 0, g: 0, b: 0))
        let objects = [
            AnnotationObject(style: style, kind: .glow(a: ASPoint(10, 10), b: ASPoint(52, 46), cornerRadius: 8)),
            AnnotationObject(style: style, kind: .glow(a: ASPoint(34, 28), b: ASPoint(84, 69), cornerRadius: 7))
        ]
        for scale in [1, 2] {
            let side = 100 * scale
            let raw = try XCTUnwrap(PixelBufferRGBA(width: side, height: side, rgba: [UInt8](repeating: 255, count: side * side * 4)).makeCGImage())
            let image = try XCTUnwrap(AnnotationRenderer.bakeOutput(rawSelection: raw, objects: objects,
                                                                    selectionOrigin: ASPoint(0, 0), pixelScale: Double(scale)))
            let pixels = try XCTUnwrap(PixelBufferRGBA(cgImage: image))
            XCTAssertEqual(pixels.pixel(x: 20 * scale, y: 20 * scale).g, 255)
            XCTAssertEqual(pixels.pixel(x: 42 * scale, y: 36 * scale).g, 255, "The overlapping part isn't dimmed twice")
            XCTAssertEqual(pixels.pixel(x: 72 * scale, y: 60 * scale).g, 255)
            XCTAssertEqual(Int(pixels.pixel(x: 10 * scale, y: 10 * scale).g), 122, accuracy: 2)
            XCTAssertEqual(Int(pixels.pixel(x: 88 * scale, y: 45 * scale).g), 122, accuracy: 2)
        }
    }

    private func objects(startingAt origin: ASPoint, ids: [UUID]) -> [AnnotationObject] {
        func p(_ x: Double, _ y: Double) -> ASPoint { ASPoint(origin.x + x, origin.y + y) }
        var stroke = FreehandStroke([p(45, 155), p(55, 135), p(65, 161)])
        stroke.move(dx: 2.5, dy: -1.5)
        let kinds: [AnnotationKind] = [
            .rect(a: p(282, 180), b: p(294.5, 189.5), cornerRadius: 0, filled: false),
            .ellipse(a: p(8, 85), b: p(24, 106), filled: true),
            .line(from: p(10, 47), to: p(29, 68)),
            .arrow(from: p(51, 66), c1: p(75, 23), c2: p(109, 85), to: p(121, 62)),
            .freehand(points: stroke),
            .text(pos: p(136, 79.5), text: "中文\nHello wrapping", fontSize: 14, fontFamily: "Helvetica",
                  bold: true, italic: false, wrappingWidth: 60),
            .number(center: p(253, 102), tip: p(210, 112), number: 103, fontSize: 15),
            .highlight(a: p(9, 10), b: p(72, 29), cornerRadius: 5),
            .glow(a: p(23, 16), b: p(280, 151), cornerRadius: 8),
            .blur(a: p(98, 23), b: p(143, 50), blurRadius: 9, cornerRadius: 7),
        ]
        let style = AnnotationStyle(color: RGBAColor(r: 210, g: 20, b: 16), lineWidth: 3)
        return zip(ids, kinds).map { AnnotationObject(id: $0, style: style, kind: $1) }
    }
}
