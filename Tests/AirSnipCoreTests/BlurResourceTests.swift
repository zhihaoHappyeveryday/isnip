import CoreGraphics
import XCTest
@testable import AirSnipCore

final class BlurResourceTests: XCTestCase {
    private func pattern(width: Int, height: Int) -> PixelBufferRGBA {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                bytes[i] = (x % 7 == 0 && y % 5 < 2) || x == 256 ? 0 : 255
                bytes[i + 1] = UInt8(truncatingIfNeeded: x * 17 + y * 11)
            }
        }
        return .init(width: width, height: height, rgba: bytes)
    }
    func testExactTilesIncludeHaloAcrossBothSeamsAndUseClippedSourceOrigin() throws {
        let pixels = pattern(width: 521, height: 272)
        let cg = try XCTUnwrap(pixels.makeCGImage())
        let origin = ASPoint(13.5, 20.5)
        let object = AnnotationObject(style: .init(color: .init(r: 0, g: 0, b: 0)), kind: .blur(
            a: ASPoint(10, 18), b: ASPoint(280, 160), blurRadius: 6, cornerRadius: 0))
        let rendered = try XCTUnwrap(AnnotationRenderer.bakeOutput(rawSelection: cg, objects: [object], selectionOrigin: origin,
                                                                   pixelsPerPoint: CGSize(width: 2, height: 2)))
        let expected = BoxBlurEngine.blur(pixels, radius: 8)
        XCTAssertTrue(PixelBufferRGBA(cgImage: rendered)?.rgba == expected.rgba)
        let grid = BlurGrid(source: UUID(), region: .init(x: 0, y: 0, width: pixels.width, height: pixels.height),
                            radius: 8, scaleX: 1.03, scaleY: 0.98, phaseX: 0.25, phaseY: 0.5,
                            originX: origin.x, originY: origin.y)
        let core = PixelRect(x: 250, y: 240, width: 60, height: 32)
        let tile = try XCTUnwrap(PreviewTile(grid: grid, core: core).render(ImagePixelSource(cg)))
        XCTAssertTrue(PixelBufferRGBA(cgImage: tile)?.rgba == expected.cropped(to: core)?.rgba)
    }
    func testFittedGradientUsesFractionalRadiusAndIndependentCore() throws {
        let width = 1024, height = 256
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = UInt8(((i / 4) % width) / 4)
            bytes[i + 3] = UInt8(128 + ((i / 4) / width) / 2)
        }
        let input = try XCTUnwrap(PixelBufferRGBA(width: width, height: height, rgba: bytes).makeCGImage())
        let grid = BlurGrid(source: UUID(), region: .init(x: 0, y: 0, width: width, height: height), radius: 2,
                            scaleX: 0.125, scaleY: 0.125, phaseX: 0, phaseY: 0, originX: 0, originY: 0)
        let tile = PreviewTile(grid: grid, core: .init(x: 16, y: 6, width: 80, height: 16))
        let image = try XCTUnwrap(tile.render(ImagePixelSource(input)))
        let actual = try XCTUnwrap(PixelBufferRGBA(cgImage: image))
        XCTAssertEqual(actual.width, 80)
        for (x, y) in [(0, 0), (40, 12), (79, 15)] {
            let pixel = actual.pixel(x: x, y: y)
            XCTAssertEqual(Int(pixel.r), (x + 16) * 2 + 1, accuracy: 3)
            XCTAssertEqual(Int(pixel.a), 128 + (y + 6) * 4 + 2, accuracy: 3)
        }
        let pulse = PixelBufferRGBA(width: 5, height: 1, rgba: [0,0,0,255, 0,0,0,255, 255,0,0,255, 0,0,0,255, 0,0,0,255])
        XCTAssertGreaterThan(BoxBlurEngine.preview(pulse, radiusX: 0.01, radiusY: 0.01).pixel(x: 2, y: 0).r, 230)
    }
    func testPreviewCacheOnlyAcceptsCurrentDemandAndReusesAnEquivalentTile() throws {
        let p = pattern(width: 50, height: 40)
        let source = ImagePixelSource(try XCTUnwrap(p.makeCGImage()))
        let ready = expectation(description: "current tile only")
        let cache = BlurPreview { _ in ready.fulfill() }
        let frame = ASRect(x: 0, y: 0, width: 50, height: 40)
        func key(_ x: Int) -> PreviewTile {
            let region = PixelRect(x: x, y: 0, width: 10, height: 20)
            return PreviewTile(grid: BlurGrid(source: cache.sourceID, region: region, radius: 2, scaleX: 1, scaleY: 1,
                                              phaseX: 0, phaseY: 0, originX: 0, originY: 0),
                               core: .init(x: 0, y: 0, width: 10, height: 20))
        }
        for n in 0..<(33 * 65) {
            let x = n % 33
            cache.beginFrame(selection: .init(x: Double(x), y: 0, width: 10, height: 20), objects: [])
            XCTAssertNil(cache.request(key(x), source: source, dest: frame.cgRect))
            cache.endFrame()
        }
        wait(for: [ready], timeout: 3)
        XCTAssertEqual(cache.bytes, 10 * 20 * 4)
        cache.beginFrame(selection: frame, objects: [])
        XCTAssertNotNil(cache.request(key(32), source: source, dest: frame.cgRect))
        cache.endFrame()
        cache.stop()
        XCTAssertEqual(cache.bytes, 0)
    }
    func testActualSixteenMiBPreviewBudgetEvictsTheLeastRecentlyUsedTile() throws {
        let raster = ImagePixelSource(try XCTUnwrap(pattern(width: 256, height: 256).makeCGImage()))
        var ready: XCTestExpectation?
        let cache = BlurPreview { _ in ready?.fulfill() }
        defer { cache.stop() }
        let rect = PixelRect(x: 0, y: 0, width: 256, height: 256)
        let dest = CGRect(x: 0, y: 0, width: 256, height: 256)
        func tile(_ n: Int) -> PreviewTile {
            PreviewTile(grid: BlurGrid(source: cache.sourceID, region: rect, radius: 2, scaleX: 1, scaleY: 1,
                                       phaseX: Double(n) / 128, phaseY: 0, originX: 0, originY: 0), core: rect)
        }
        func fill(_ n: Int) {
            ready = expectation(description: "raster installed")
            XCTAssertNil(cache.request(tile(n), source: raster, dest: dest))
            cache.endFrame()
            wait(for: [ready!], timeout: 5)
            XCTAssertLessThanOrEqual(cache.bytes, 16 * 1024 * 1024)
        }
        for n in 0..<64 { fill(n) }
        XCTAssertEqual(cache.bytes, 16 * 1024 * 1024)
        XCTAssertNotNil(cache.request(tile(0), source: raster, dest: dest))
        fill(64)
        XCTAssertNotNil(cache.request(tile(0), source: raster, dest: dest))
        XCTAssertNil(cache.request(tile(1), source: raster, dest: dest))
    }

}
