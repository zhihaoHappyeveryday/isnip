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

    func testSixRoundedPassesMatchScalarForEveryRadiusAndClampedEdges() throws {
        for size in [(width: 43, height: 31), (width: 1, height: 17), (width: 9, height: 1)] {
            var state: UInt32 = 98_043
            let bytes = (0..<(size.width * size.height * 4)).map { _ -> UInt8 in
                state = state &* 1_664_525 &+ 1_013_904_223
                return UInt8(state >> 24)
            }
            let input = PixelBufferRGBA(width: size.width, height: size.height, rgba: bytes)
            for radius in 1...96 {
                let scalar = BoxBlurEngine.blur(input, radius: radius)
                #if arch(arm64)
                let actual = try XCTUnwrap(BoxBlurEngine.accelerated(input, radius: radius))
                #else
                let core = PixelRect(x: 0, y: 0, width: size.width, height: size.height)
                let actual = try XCTUnwrap(BoxBlurEngine.annotationTile(input, radius: radius, core: core))
                #endif
                XCTAssertTrue(actual == scalar, "\(size), \(radius): all four straight channels must match")
            }
        }
        XCTAssertTrue(BoxBlurEngine.fitsTile(PixelRect(x: 0, y: 0, width: 832, height: 832)))
        XCTAssertFalse(BoxBlurEngine.fitsTile(PixelRect(x: 0, y: 0, width: 4096, height: 2048)))
    }

    func testBlurAcceleratedMatchesScalarZeroDiffAtBackdropScale() {
        let input = transparentPattern(width: 1280, height: 720)
        let scalar = BoxBlurEngine.blur(input, radius: 10)
        let accelerated = BoxBlurEngine.blurAccelerated(input, radius: 10)
        XCTAssertEqual(accelerated, scalar, "Backdrop vImage blur must match scalar BoxBlurEngine.blur with 0/255 diff")
    }

    func testStrictOutputMatchesScalarWithTransparentEdgesAndOverlappingObjects() throws {
        let input = try XCTUnwrap(transparentPattern(width: 547, height: 1029).makeCGImage())
        let black = AnnotationStyle(color: RGBAColor(hex: 0x060514))
        let objects = [
            AnnotationObject(style: black, kind: .rect(a: ASPoint(39, 448), b: ASPoint(250, 498), cornerRadius: 5, filled: true)),
            AnnotationObject(style: black, kind: .blur(a: ASPoint(1.5, 310.25), b: ASPoint(300, 535), blurRadius: 96, cornerRadius: 13)),
            AnnotationObject(style: black, kind: .line(from: ASPoint(3, 400), to: ASPoint(240, 500)))
        ]
        let scale = CGSize(width: 2, height: 2)
        let origin = ASPoint(0, 0)
        let legacy = try XCTUnwrap(AnnotationRenderer.bakeOutput(rawSelection: input, objects: objects, selectionOrigin: origin,
                                                                  pixelsPerPoint: scale, blurImage: { pixels, radius in
            BoxBlurEngine.blur(pixels, radius: radius).makeCGImage()
        }))
        let accelerated = try XCTUnwrap(AnnotationRenderer.bakeOutput(rawSelection: input, objects: objects, selectionOrigin: origin,
                                                                       pixelsPerPoint: scale))
        XCTAssertTrue(try XCTUnwrap(legacy.dataProvider?.data) as Data == XCTUnwrap(accelerated.dataProvider?.data) as Data,
                      "All pixels, including alpha, corners, seams, overlap and outside the blur, must match")
    }

    func testS25BlurTiming() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ISNIP_RUN_BASELINE_BENCH"] == "1", "Opt-in Release timings")
        func time<T>(_ operation: () -> T) -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            return withExtendedLifetime(operation()) { Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }
        }
        func report(_ label: String, baseline: () -> Double, candidate: () -> Double) {
            var old: [Double] = [], new: [Double] = []
            for i in 0..<23 {
                let a = baseline(), b = candidate()
                if i >= 3 { old.append(a); new.append(b) }
            }
            let before = old.sorted(), after = new.sorted()
            print(String(format: "[3B-02] %@ old/new P50=%.3f/%.3f ms P95=%.3f/%.3f ms speedup=%.2fx",
                         label, before[10], after[10], before[18], after[18], before[10] / after[10]))
        }
        for (core, radius) in [(32, 1), (256, 8), (256, 32), (256, 96)] {
            let edge = core + 6 * radius
            let tile = transparentPattern(width: edge, height: edge)
            let region = PixelRect(x: radius * 3, y: radius * 3, width: core, height: core)
            let old = BoxBlurEngine.blur(tile, radius: radius).cropped(to: region)
            XCTAssertTrue(old == BoxBlurEngine.annotationTile(tile, radius: radius, core: region))
            report("core=\(core) radius=\(radius) halo=\(radius * 3)", baseline: {
                time { BoxBlurEngine.blur(tile, radius: radius).cropped(to: region) }
            }, candidate: {
                time { BoxBlurEngine.annotationTile(tile, radius: radius, core: region) }
            })
        }
        let input = try XCTUnwrap(transparentPattern(width: 1010, height: 650).makeCGImage())
        let objects = [AnnotationObject(style: .init(color: RGBAColor(hex: 0)), kind: .blur(
            a: ASPoint(21, 16), b: ASPoint(971, 617), blurRadius: 32, cornerRadius: 10))]
        report("strict 1010x650", baseline: {
            time {
                AnnotationRenderer.bakeOutput(rawSelection: input, objects: objects, selectionOrigin: ASPoint(0, 0),
                                              pixelsPerPoint: CGSize(width: 1, height: 1), blurImage: { pixels, radius in
                    BoxBlurEngine.blur(pixels, radius: radius).makeCGImage()
                })
            }
        }, candidate: {
            time { AnnotationRenderer.bakeOutput(rawSelection: input, objects: objects, selectionOrigin: ASPoint(0, 0), pixelScale: 1) }
        })
    }

    private func transparentPattern(width: Int, height: Int) -> PixelBufferRGBA {
        var buffer = pattern(width: width, height: height)
        for i in stride(from: 0, to: buffer.rgba.count, by: 4) {
            buffer.rgba[i + 2] = UInt8(truncatingIfNeeded: (i / 4) * 131)
            buffer.rgba[i + 3] = UInt8(truncatingIfNeeded: (i / 4) / width * 13)
        }
        return buffer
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

    func testLongImageBottomUsesThePhysicalRadiusAcrossTilesAndFailsClosed() throws {
        let pixels = pattern(width: 530, height: 1_200)
        let image = try XCTUnwrap(pixels.makeCGImage())
        let blur = AnnotationObject(style: .init(color: .init(r: 0, g: 0, b: 0)), kind: .blur(
            a: ASPoint(3.25, 490), b: ASPoint(270, 606), blurRadius: 6, cornerRadius: 13))
        let source = try XCTUnwrap(pixels.cropped(to: PixelRect(x: 6, y: 980, width: 524, height: 220)))
        let expected = BoxBlurEngine.blur(source, radius: 8)
        var radii: [Int] = []
        let output = try XCTUnwrap(AnnotationRenderer.bakeOutput(rawSelection: image, objects: [blur],
                                                                 selectionOrigin: ASPoint(0, 0), pixelsPerPoint: CGSize(width: 2, height: 2),
                                                                 blurImage: { tile, radius in
            radii.append(radius)
            return BoxBlurEngine.blur(tile, radius: radius).makeCGImage()
        }))
        let baked = try XCTUnwrap(PixelBufferRGBA(cgImage: output))
        XCTAssertEqual(radii, [8, 8, 8])
        for x in [260, 261, 262, 263, 500] {
            XCTAssertEqual(baked.pixel(x: x, y: 1_101), expected.pixel(x: x - 6, y: 121))
        }
        XCTAssertEqual(baked.pixel(x: 7, y: 981), pixels.pixel(x: 7, y: 981), "A rounded corner must not paint outside its mask")
        XCTAssertEqual(baked.pixel(x: 522, y: 1_199), expected.pixel(x: 516, y: 219))
        XCTAssertEqual(baked.pixel(x: 100, y: 979), pixels.pixel(x: 100, y: 979))

        var tiles = 0
        let incomplete = AnnotationRenderer.bakeOutput(rawSelection: image, objects: [blur], selectionOrigin: ASPoint(0, 0),
                                                       pixelsPerPoint: CGSize(width: 2, height: 2), blurImage: { tile, radius in
            tiles += 1
            return tiles == 2 ? nil : BoxBlurEngine.blur(tile, radius: radius).makeCGImage()
        })
        XCTAssertEqual(tiles, 2)
        XCTAssertNil(incomplete)
    }

    func testProjectedBlurTilesMatchSourceSamplesAtOneAndTwoDevicePixelsPerPoint() throws {
        let width = 530
        let height = 1_200
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 980..<height {
            for x in 0..<262 {
                let offset = (y * width + x) * 4
                rgba[offset] = 0
                rgba[offset + 1] = 0
                rgba[offset + 2] = 0
            }
        }
        let input = PixelBufferRGBA(width: width, height: height, rgba: rgba)
        let source = ImagePixelSource(try XCTUnwrap(input.makeCGImage()))
        let clip = ASRect(x: 112, y: 540, width: 40, height: 40)
        let selection = ASRect(x: 3, y: 490, width: 262, height: 110)
        let blur = AnnotationObject(style: .init(color: .init(r: 0, g: 0, b: 0)), kind: .blur(
            a: ASPoint(selection.minX, selection.minY), b: ASPoint(selection.maxX, selection.maxY), blurRadius: 6, cornerRadius: 13))
        let samples = try XCTUnwrap(input.cropped(to: PixelRect(x: 6, y: 980, width: 524, height: 220)))
        let physicalReference = BoxBlurEngine.blur(samples, radius: 8)

        for deviceScale in [1.0, 2.0] {
            for zoom in [0.5, 1, 2] {
                let worker = DispatchQueue(label: "test.blur-device-grid")
                let preview = BlurPreview(workerQueue: worker, missingTile: .coverSource) { _ in }
                defer { preview.stop() }
                let rasterScale = deviceScale * zoom
                let dimension = Int(40 * rasterScale)
                let ctx = try XCTUnwrap(CGContext(data: nil, width: dimension, height: dimension, bitsPerComponent: 8,
                                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                let projection = AnnotationProjection(origin: ASPoint(-112 * zoom, -540 * zoom),
                                                      scale: CGSize(width: zoom, height: zoom))
                ctx.translateBy(x: 0, y: CGFloat(dimension))
                ctx.scaleBy(x: deviceScale, y: -deviceScale)
                ctx.concatenate(projection.transform)
                let sourceScale = CGSize(width: 2, height: 2)
                var ready = false
                for _ in 0..<4 {
                    preview.beginFrame(selection: clip, objects: [blur], transform: ctx.ctm)
                    ready = AnnotationRenderer.prepareBlurPreview(in: ctx, objects: [blur], source: source,
                                                                  rawOrigin: ASPoint(0, 0), pixelsPerPoint: sourceScale,
                                                                  clipBounds: clip, preview: preview)
                    preview.endFrame()
                    if ready { break }
                    let drained = expectation(description: "Preview worker delivered one tile")
                    worker.async { DispatchQueue.main.async { drained.fulfill() } }
                    wait(for: [drained], timeout: 3)
                }
                XCTAssertTrue(ready, "1x and 2x device grids must both fill the visible mask")
                preview.beginFrame(selection: clip, objects: [blur], transform: ctx.ctm)
                AnnotationRenderer.drawAnnotations(in: ctx, objects: [blur], source: source, rawOrigin: ASPoint(0, 0),
                                                   pixelsPerPoint: sourceScale, clipBounds: clip, preview: preview)
                preview.endFrame()
                let rendered = try XCTUnwrap(ctx.makeImage().flatMap(PixelBufferRGBA.init(cgImage:)))
                for canvasX in [11, 16, 19, 21, 24, 29] {
                    let x = Int(Double(canvasX) * rasterScale)
                    let sourceX = Int(224 + (Double(x) + 0.5) * 2 / rasterScale)
                    let expected = physicalReference.pixel(x: sourceX - 6, y: 140)
                    let pixel = rendered.pixel(x: x, y: Int(20 * rasterScale))
                    XCTAssertEqual(Int(pixel.r), Int(expected.r), accuracy: 20, "Device \(deviceScale), zoom \(zoom), x \(sourceX)")
                    XCTAssertEqual(pixel.a, 255)
                }
            }
        }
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
