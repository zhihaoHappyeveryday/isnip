import XCTest
@testable import AirSnipCore

final class AnnotationPerformanceTests: XCTestCase {
    func testTranslatedFreehandStillRoundTripsInOriginalPointFormat() throws {
        var stroke = FreehandStroke([ASPoint(4, 6), ASPoint(17, 9)])
        stroke.move(dx: 3, dy: -2)
        let data = try JSONEncoder().encode(stroke)
        XCTAssertEqual(try JSONDecoder().decode([ASPoint].self, from: data), [ASPoint(7, 4), ASPoint(20, 7)])
        XCTAssertEqual(try JSONDecoder().decode(FreehandStroke.self, from: data), stroke)
    }

    func testUnchangedTextReusesLayoutWithoutChangingExportPixelsAtEitherScale() throws {
        let preview = BlurPreview { _ in }
        let clip = ASRect(x: 0, y: 0, width: 100, height: 80)
        let style = AnnotationStyle(color: .init(r: 180, g: 45, b: 90))
        var text = AnnotationObject(style: style, kind: .text(pos: ASPoint(8,6), text: "two words 漢字",
            fontSize: 14, fontFamily: "Helvetica", bold: true, italic: false, wrappingWidth: 72))
        let stroke = AnnotationObject(style: style, kind: .freehand(points: [ASPoint(5,3), ASPoint(17,20), ASPoint(34,12)]))
        for scale in [1,2] {
            func render(_ cache: BlurPreview?) throws -> PixelBufferRGBA {
                let ctx = try XCTUnwrap(CGContext(data: nil, width: 100*scale, height: 80*scale, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
                cache?.beginFrame(selection: clip, objects: [text,stroke], transform: ctx.ctm)
                AnnotationRenderer.drawAnnotations(in: ctx, objects: [text,stroke], source: nil, rawOrigin: ASPoint(0,0),
                    pixelScale: Double(scale), clipBounds: clip, preview: cache)
                cache?.endFrame()
                return try XCTUnwrap(ctx.makeImage().flatMap(PixelBufferRGBA.init(cgImage:)))
            }
            XCTAssertEqual(try render(preview), try render(nil))
            let count = preview.textLayouts.builds
            text.translate(dx: 2, dy: 1)
            XCTAssertEqual(try render(preview), try render(nil))
            XCTAssertEqual(preview.textLayouts.builds, count)
            text.style.color = .init(r: UInt8(scale),g: 90,b: 45)
            XCTAssertEqual(try render(preview), try render(nil))
            XCTAssertEqual(preview.textLayouts.builds, count + 1)
        }
    }

    func testIncrementalStrokeMatchesReferenceMidpointPixelsAtBothScales() throws {
        let points = [ASPoint(4.25,3.5),ASPoint(8,19),ASPoint(23,11),ASPoint(30,22),ASPoint(40,8)]
        let color = RGBAColor(r: 140,g: 74,b: 21,a: 201)
        for scale in [1,2] {
            for n in 1...points.count {
                func image(reference: Bool) throws -> PixelBufferRGBA {
                    let ctx = try XCTUnwrap(CGContext(data: nil,width: 50*scale,height: 30*scale,bitsPerComponent: 8,
                        bytesPerRow: 0,space: CGColorSpaceCreateDeviceRGB(),bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    ctx.scaleBy(x: CGFloat(scale),y: CGFloat(scale))
                    if reference {
                        ctx.translateBy(x: 1.5,y: 2.25)
                        ctx.setLineWidth(3); ctx.setLineJoin(.round); ctx.setLineCap(.round)
                        ctx.setStrokeColor(color.cgColor)
                        if n == 1 {
                            ctx.setFillColor(color.cgColor)
                            ctx.fillEllipse(in: CGRect(x: points[0].x-1.5,y: points[0].y-1.5,width: 3,height: 3))
                        } else {
                            ctx.move(to: points[0].cgPoint)
                            for i in 1..<(n-1) {
                                ctx.addQuadCurve(to: ASPoint.lerp(points[i],points[i+1],t: 0.5).cgPoint,control: points[i].cgPoint)
                            }
                            ctx.addLine(to: points[n-1].cgPoint); ctx.strokePath()
                        }
                    } else {
                        var object = AnnotationObject(style: .init(color: color, lineWidth: 3),kind: .freehand(points: [points[0]]))
                        for pt in points[1..<n] { object.appendFreehandSample(pt) }
                        object.translate(dx: 1.5,dy: 2.25)
                        AnnotationRenderer.drawSingleObject(in: ctx,object: object,source: nil,rawOrigin: ASPoint(0,0),pixelScale: Double(scale))
                    }
                    return try XCTUnwrap(ctx.makeImage().flatMap(PixelBufferRGBA.init(cgImage:)))
                }
                XCTAssertTrue(try image(reference: true) == image(reference: false), "Reference changed at sample count \(n), scale \(scale)")
            }
        }
    }

    func testGrowingStrokeRetainsPointStorageAndExtendsOnlyItsTail() throws {
        let document = AnnotationDocument()
        let object = AnnotationObject(style: .init(color: .init(r: 1,g: 2,b: 3)),
                                      kind: .freehand(points: [ASPoint(0,0),ASPoint(2,1)]))
        document.add(object)
        func state() throws -> (ObjectIdentifier, Int) {
            guard case .freehand(let stroke) = document.selectedObject?.kind else { throw CocoaError(.coderInvalidValue) }
            return (stroke.storageID, stroke.points.count)
        }
        document.updateObject(id: object.id, recordUndo: false) { $0.appendFreehandSample(ASPoint(4,0)) }
        let uniqueID = try state().0
        for i in 3..<100 {
            document.updateObject(id: object.id, recordUndo: false) { $0.appendFreehandSample(ASPoint(Double(i*2),0)) }
            XCTAssertEqual(try state().0, uniqueID, "Appending samples copied the entire stroke")
        }
        XCTAssertEqual(try state().1, 100)
        document.recordSnapshotForMutation()
        document.updateObject(id: object.id, recordUndo: false) { $0.appendFreehandSample(ASPoint(200,0)) }
        XCTAssertNotEqual(try state().0, uniqueID)
        XCTAssertTrue(document.undo())
        XCTAssertEqual(try state().1, 100)
    }

    func testMixedNudgesAreOneUndoAndShareTheOriginalStroke() throws {
        let doc = AnnotationDocument()
        let points = (0..<500).map { ASPoint(Double($0), Double($0 % 11)) }
        let object = AnnotationObject(style: .init(color: .init(r: 1,g: 2,b: 3)), kind: .freehand(points: points))
        doc.add(object)
        func identity() throws -> ObjectIdentifier {
            guard case .freehand(let stroke) = doc.selectedObject?.kind else { throw CocoaError(.coderInvalidValue) }
            return stroke.storageID
        }
        let before = try identity()
        doc.nudgeSelected(dx: 1, dy: 0, at: 0)
        XCTAssertTrue(doc.undo())
        XCTAssertEqual(doc.objects, [object])
        XCTAssertTrue(doc.redo())
        doc.nudgeSelected(dx: 0, dy: 5, at: 1)
        doc.nudgeSelected(dx: -1, dy: 0, at: 1.349)
        let end = doc.objects
        XCTAssertEqual(try identity(), before)
        XCTAssertEqual(end[0].boundingBox.minY, 5)
        XCTAssertTrue(doc.undo())
        XCTAssertEqual(doc.objects[0].boundingBox.minX, 1)
        XCTAssertTrue(doc.redo())
        XCTAssertEqual(doc.objects, end)
        doc.nudgeSelected(dx: 5, dy: 0, at: 2)
        XCTAssertTrue(doc.undo())
        XCTAssertEqual(doc.objects, end)
    }

    func testSpotlightEvenOddMatchesTransparencyLayerAndFallsBackOnOverlap() throws {
        let clip = ASRect(x: 0, y: 0, width: 320, height: 220)
        let style = AnnotationStyle(color: .init(r: 255, g: 255, b: 255))

        let singleSharp = [
            AnnotationObject(style: style, kind: .glow(a: ASPoint(40, 30), b: ASPoint(180, 140), cornerRadius: 0))
        ]
        let singleRounded = [
            AnnotationObject(style: style, kind: .glow(a: ASPoint(40, 30), b: ASPoint(180, 140), cornerRadius: 14))
        ]
        let disjointRounded = [
            AnnotationObject(style: style, kind: .glow(a: ASPoint(20, 20), b: ASPoint(120, 110), cornerRadius: 12)),
            AnnotationObject(style: style, kind: .glow(a: ASPoint(160, 80), b: ASPoint(290, 190), cornerRadius: 12))
        ]
        let adjacentWithin1Pt = [
            AnnotationObject(style: style, kind: .glow(a: ASPoint(20, 20), b: ASPoint(120, 110), cornerRadius: 8)),
            AnnotationObject(style: style, kind: .glow(a: ASPoint(121, 20), b: ASPoint(220, 110), cornerRadius: 8))
        ]
        let overlapping = [
            AnnotationObject(style: style, kind: .glow(a: ASPoint(40, 30), b: ASPoint(190, 150), cornerRadius: 12)),
            AnnotationObject(style: style, kind: .glow(a: ASPoint(120, 80), b: ASPoint(260, 190), cornerRadius: 12))
        ]
        let offscreen = [
            AnnotationObject(style: style, kind: .glow(a: ASPoint(500, 500), b: ASPoint(620, 620), cornerRadius: 10))
        ]

        XCTAssertTrue(AnnotationRenderer.spotlightUsesEvenOdd(singleSharp.compactMap(AnnotationRenderer.spotlightHole)))
        XCTAssertTrue(AnnotationRenderer.spotlightUsesEvenOdd(singleRounded.compactMap(AnnotationRenderer.spotlightHole)))
        XCTAssertTrue(AnnotationRenderer.spotlightUsesEvenOdd(disjointRounded.compactMap(AnnotationRenderer.spotlightHole)))
        XCTAssertFalse(AnnotationRenderer.spotlightUsesEvenOdd(adjacentWithin1Pt.compactMap(AnnotationRenderer.spotlightHole)))
        XCTAssertFalse(AnnotationRenderer.spotlightUsesEvenOdd(overlapping.compactMap(AnnotationRenderer.spotlightHole)))

        func renderSpotlight(_ objects: [AnnotationObject], scale: Int, reference: Bool) throws -> PixelBufferRGBA {
            let w = Int(clip.width) * scale, h = Int(clip.height) * scale
            let ctx = try XCTUnwrap(CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            ctx.setFillColor(CGColor(srgbRed: 0.9, green: 0.85, blue: 0.8, alpha: 1))
            ctx.fill(clip.cgRect)
            if reference {
                ctx.beginTransparencyLayer(auxiliaryInfo: nil)
                ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.52))
                ctx.fill(clip.cgRect)
                ctx.setBlendMode(.clear)
                for (box, radius) in objects.compactMap(AnnotationRenderer.spotlightHole) {
                    let r = min(radius, min(box.width, box.height) * 0.5)
                    ctx.addPath(CGPath(roundedRect: box.cgRect, cornerWidth: r, cornerHeight: r, transform: nil))
                    ctx.fillPath()
                }
                ctx.setBlendMode(.normal)
                ctx.endTransparencyLayer()
            } else {
                AnnotationRenderer.drawAnnotations(
                    in: ctx, objects: objects, source: nil, rawOrigin: ASPoint(0, 0),
                    pixelScale: Double(scale), clipBounds: clip
                )
            }
            return try XCTUnwrap(ctx.makeImage().flatMap(PixelBufferRGBA.init(cgImage:)))
        }

        let cases: [(String, [AnnotationObject], Int)] = [
            ("offscreen", offscreen, 0),
            ("singleSharp", singleSharp, 0),
            ("singleRounded", singleRounded, 1),
            ("disjointRounded", disjointRounded, 1),
            ("adjacentWithin1Pt", adjacentWithin1Pt, 0),
            ("overlapping", overlapping, 0)
        ]
        for scale in [1, 2] {
            for (label, objects, maxAllowedDiff) in cases {
                let expected = try renderSpotlight(objects, scale: scale, reference: true)
                let actual = try renderSpotlight(objects, scale: scale, reference: false)
                var maxDiff = 0
                for i in 0..<expected.rgba.count {
                    let d = abs(Int(expected.rgba[i]) - Int(actual.rgba[i]))
                    if d > maxDiff { maxDiff = d }
                }
                XCTAssertLessThanOrEqual(maxDiff, maxAllowedDiff, "\(label) @\(scale)x exceeded diff tolerance")
                if label == "overlapping" {
                    // Overlap intersection center (155, 115) must remain bright, not dimmed by even-odd parity.
                    let center = actual.pixel(x: 155 * scale, y: 115 * scale)
                    XCTAssertGreaterThan(center.r, 220, "Overlapping spotlight intersection must stay bright")
                }
            }
        }
    }
}
