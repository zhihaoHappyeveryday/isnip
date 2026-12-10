import CoreGraphics
import XCTest
@testable import AirSnipCore

final class AnnotationDirtyRectTests: XCTestCase {
    func testTiledRenderingMatchesWholeImageAtBothScales() throws {
        // Core Graphics can round antialiased path edges differently when the
        // device clip crosses a stroke. Cross an actual blur region as well as
        // empty/spotlight-dimmed pixels, with the vector edges inside the tiles.
        let batch = allTools()
        let right = batch.map { object in
            var copy = AnnotationObject(style: object.style, kind: object.kind)
            copy.translate(dx: 350, dy: 215)
            return copy
        }
        let acrossSeam = AnnotationObject(style: batch[0].style,
            kind: .blur(a: ASPoint(270, 177), b: ASPoint(443, 270), blurRadius: 8, cornerRadius: 0))
        let objects = batch + right + [acrossSeam]
        let selection = ASRect(x: 0, y: 0, width: 700, height: 430)
        let tiles = [CGRect(x: 0, y: 0, width: 350, height: 215),
                     CGRect(x: 350, y: 0, width: 350, height: 215),
                     CGRect(x: 0, y: 215, width: 350, height: 215),
                     CGRect(x: 350, y: 215, width: 350, height: 215)]
        for scale in [1, 2] {
            let w = Int(selection.width) * scale, h = Int(selection.height) * scale
            let background = try bitmap(w, h)
            for i in 0..<12 {
                background.setFillColor(red: CGFloat(i) / 12, green: 0.6, blue: 0.7, alpha: 1)
                background.fill(CGRect(x: 0, y: i * h / 12, width: w, height: h / 12 + 1))
            }
            let base = try XCTUnwrap(background.makeImage())
            let reference = try XCTUnwrap(AnnotationRenderer.bakeOutput(rawSelection: base, objects: objects,
                                                                        selectionOrigin: ASPoint(0, 0), pixelScale: Double(scale)))
            let tiled = try bitmap(w, h)
            tiled.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))
            tiled.translateBy(x: 0, y: CGFloat(h))
            tiled.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
            for tile in tiles {
                tiled.saveGState()
                tiled.clip(to: tile)
                AnnotationRenderer.drawAnnotations(in: tiled, objects: objects, source: ImagePixelSource(base),
                                                   rawOrigin: ASPoint(0, 0), pixelScale: Double(scale), clipBounds: selection)
                tiled.restoreGState()
            }
            let actualPixels = try XCTUnwrap(tiled.makeImage().flatMap(PixelBufferRGBA.init(cgImage:)))
            let expectedPixels = try XCTUnwrap(PixelBufferRGBA(cgImage: reference))
            XCTAssertTrue(actualPixels == expectedPixels, "Tiles change pixels at \(scale)×")
        }
    }

    func testClipSkipsOffscreenTextLayoutButKeepsSpotlightDimming() throws {
        let ctx = try bitmap(330, 210)
        let preview = BlurPreview { _ in }
        let objects = allTools()
        let selection = ASRect(x: 0, y: 0, width: 330, height: 210)
        ctx.clip(to: CGRect(x: 0, y: 0, width: 12, height: 12))
        preview.beginFrame(selection: selection, objects: objects)
        AnnotationRenderer.drawAnnotations(in: ctx, objects: objects, source: nil, rawOrigin: ASPoint(0, 0),
                                           pixelScale: 1, clipBounds: selection, preview: preview)
        preview.endFrame()

        XCTAssertEqual(preview.textLayouts.builds, 0)
        let pixels = try XCTUnwrap(ctx.makeImage().flatMap(PixelBufferRGBA.init(cgImage:)))
        XCTAssertEqual(pixels.rgba[(209 * 330 + 4) * 4 + 3], 133, accuracy: 1)
    }

    private func allTools() -> [AnnotationObject] {
        let style = AnnotationStyle(color: .init(r: 235, g: 79, b: 96, a: 220), lineWidth: 7.5)
        let kinds: [AnnotationKind] = [
            .glow(a: ASPoint(32, 41), b: ASPoint(194, 122), cornerRadius: 21),
            .glow(a: ASPoint(156, 83), b: ASPoint(312, 179), cornerRadius: 12),
            .rect(a: ASPoint(30, 13), b: ASPoint(160, 107), cornerRadius: 8, filled: true),
            .ellipse(a: ASPoint(144, 90), b: ASPoint(188, 177), filled: false),
            .line(from: ASPoint(8, 20), to: ASPoint(320, 145)),
            .arrow(from: ASPoint(59, 193), c1: ASPoint(42, 121), c2: ASPoint(280, 17), to: ASPoint(235, 107)),
            .freehand(points: [ASPoint(140, 99), ASPoint(152, 110), ASPoint(201, 92), ASPoint(204, 181)]),
            .highlight(a: ASPoint(124, 12), b: ASPoint(177, 193), cornerRadius: 5),
            .blur(a: ASPoint(65, 61), b: ASPoint(304, 151), blurRadius: 8, cornerRadius: 13),
            .text(pos: ASPoint(123, 90), text: "Italic 宽字\nTwo lines", fontSize: 19,
                  fontFamily: "Helvetica", bold: true, italic: true, wrappingWidth: 99),
            .number(center: ASPoint(156, 157), tip: ASPoint(210, 105), number: 17, fontSize: 21),
        ]
        return kinds.map { AnnotationObject(style: style, kind: $0) }
    }

    private func bitmap(_ width: Int, _ height: Int) throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }
}
