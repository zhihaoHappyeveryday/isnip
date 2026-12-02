import CoreGraphics
import XCTest
@testable import AirSnipCore

final class AnnotationProjectionTests: XCTestCase {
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

        let raw = try XCTUnwrap(PixelBufferRGBA(width: 600, height: 383, rgba: [UInt8](repeating: 255, count: 600 * 383 * 4)).makeCGImage())
        let baked = try XCTUnwrap(AnnotationRenderer.bakeOutput(rawSelection: raw, objects: normalized.objects,
                                                               selectionOrigin: ASPoint(0, 0), pixelScale: 2))
        let onePass = try XCTUnwrap(AnnotationRenderer.bakeOutput(rawSelection: raw, objects: original,
                                                                 selectionOrigin: ASPoint(10, 8.5), pixelScale: 2))
        let pixels = try XCTUnwrap(PixelBufferRGBA(cgImage: baked))
        XCTAssertEqual(pixels, PixelBufferRGBA(cgImage: onePass))
        XCTAssertEqual(pixels.pixel(x: 589, y: 379), RGBAColor(r: 210, g: 20, b: 16))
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
