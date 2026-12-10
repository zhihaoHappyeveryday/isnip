import CoreGraphics
import ImageIO
import XCTest
@testable import AirSnipCore

final class LongshotSnapshotTests: XCTestCase {
    func testRepeatedRowsReuseVerifiedComparisonsWithoutChangingScoredMatch() {
        func signatures(_ offset: Int) -> RowSignatures {
            let rows = (0..<96).flatMap { y -> [UInt8] in
                let value = UInt8(((y+offset)/4 % 7) * 37)
                return Array(repeating: [value,255-value,value,255], count: 32).flatMap { $0 }
            }
            return RowSignatures(rgba: rows, width: 32, height: 96)
        }
        let before = signatures(0), after = signatures(7)
        let counts = LongshotStitcher.ComparisonCounts()
        func match(_ indexed: Bool) -> LongshotMatch {
            LongshotStitcher.locateWithSignaturesScored(prev: before, next: after, fixedTop: 0, fixedBottom: 0,
                activeBins: [], params: .init(), reuseComparisons: indexed, counts: counts).match
        }
        let reference = match(false), baseline = counts.full
        counts.full = 0
        XCTAssertEqual(match(true), reference)
        XCTAssertGreaterThan(counts.indexed, 0)
        XCTAssertLessThan(counts.full, baseline)
    }

    func testFrozenPagesStayReadableAcrossRefreshAppendTrimAndReuse() {
        var rows = StitchedRows(width: 3)
        func bytes(_ n: Int, _ fill: UInt8) -> [UInt8] { Array(repeating: fill, count: n * 12) }
        rows.write(bytes(32, 10), startingAt: 0)
        let snapshot = rows
        XCTAssertEqual(rows.pagesCopied, 0)
        rows.write(bytes(1, 20), startingAt: 2)
        rows.write(bytes(3, 30), startingAt: 31)
        rows.trim(first: 0, end: 12)
        rows.write(bytes(8, 40), startingAt: 12)
        XCTAssertEqual(rows.pagesCopied, 2)
        XCTAssertEqual(snapshot.first, 0)
        XCTAssertEqual(snapshot.end, 32)
        XCTAssertTrue((0..<32).allSatisfy { snapshot.row($0).allSatisfy { $0 == 10 } })
        XCTAssertEqual(Array(rows.row(2)), bytes(1,20))
        XCTAssertEqual(Array(rows.row(16)), bytes(1,40))
    }

    func testStreamedImageDrawsAndCropsFrozenRowsWhileTheCanvasChanges() throws {
        let canvas = LongshotCanvas(width: 32, frameHeight: 56)
        func frame(top: Int) -> PixelBufferRGBA {
            var bytes: [UInt8] = []
            for row in top..<(top + canvas.frameHeight) {
                for x in 0..<canvas.width {
                    bytes.append(UInt8(truncatingIfNeeded: row * 89 + x * 23))
                    bytes.append(UInt8(truncatingIfNeeded: row * 37))
                    bytes.append(UInt8(truncatingIfNeeded: x * 47))
                    bytes.append(row.isMultiple(of: 3) ? 255 : UInt8((x * 17 + row) % 255))
                }
            }
            return PixelBufferRGBA(width: canvas.width, height: canvas.frameHeight, rgba: bytes)
        }

        canvas.seed(frame(top: 0))
        XCTAssertEqual(canvas.push(frame(top: 23)), .appended(offset: 23, rows: 23))
        let raw = try XCTUnwrap(canvas.exportBuffer())
        var expected = raw
        for i in stride(from: 0, to: expected.rgba.count, by: 4) {
            let alpha = Int(raw.rgba[i + 3])
            for c in 0..<3 { expected.rgba[i + c] = UInt8((Int(raw.rgba[i + c]) * alpha + 127) / 255) }
        }

        let image = try XCTUnwrap(canvas.makeOutput()?.makeCGImage())
        let rect = PixelRect(x: 3, y: 13, width: 19, height: 49)
        let crop = try XCTUnwrap(expected.cropped(to: rect))
        let croppedImage = try XCTUnwrap(image.cropping(to: CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)))
        let premultiplied = expected.rgba
        let following = frame(top: 46)
        let replacement = frame(top: 117)
        DispatchQueue.concurrentPerform(iterations: 9) { reader in
            if reader == 0 {
                XCTAssertEqual(canvas.push(following), .appended(offset: 23, rows: 23))
                canvas.seed(replacement)
            } else if reader.isMultiple(of: 2) {
                XCTAssertEqual(Self.drawnPixels(image), premultiplied)
            } else {
                XCTAssertEqual(Self.drawnPixels(croppedImage), crop.rgba)
            }
        }
        XCTAssertEqual(canvas.exportBuffer(), replacement)
        XCTAssertEqual(Self.drawnPixels(image), premultiplied)
    }

    func testProviderByteRangesCanCrossPixelsAndRows() throws {
        // The first row is opaque. The second includes half alpha and fully transparent RGB.
        let straight: [UInt8] = [1, 35, 90, 255, 2, 36, 91, 255, 70, 100, 125, 128, 80, 90, 100, 0]
        let expected: [UInt8] = [1, 35, 90, 255, 2, 36, 91, 255, 35, 50, 63, 128, 0, 0, 0, 0]
        let canvas = LongshotCanvas(width: 2, frameHeight: 2)
        canvas.seed(PixelBufferRGBA(width: 2, height: 2, rgba: straight))
        let output = try XCTUnwrap(canvas.makeOutput())
        for start in 0..<straight.count {
            for length in 1...(straight.count - start + 1) {
                var result = [UInt8](repeating: 0xAA, count: length)
                let written = result.withUnsafeMutableBytes {
                    output.readBytes(into: $0.baseAddress!, at: start, count: length)
                }
                let end = min(start + length, expected.count)
                XCTAssertEqual(written, end - start)
                XCTAssertEqual(Array(result.prefix(written)), Array(expected[start..<end]))
                XCTAssertTrue(result.dropFirst(written).allSatisfy { $0 == 0xAA })
            }
        }
    }

    func testBandedPNGPreservesNativePixelsAndRetinaScale() throws {
        let width = 31, height = 75  // Two full bands and a short final one.
        var rgba: [UInt8] = []
        for i in 0..<(width * height) {
            rgba += [UInt8(truncatingIfNeeded: i * 3), UInt8(truncatingIfNeeded: i),
                     UInt8(truncatingIfNeeded: i * 7), i.isMultiple(of: 13) ? 255 : UInt8(truncatingIfNeeded: i * 17)]
        }
        let canvas = LongshotCanvas(width: width, frameHeight: height)
        canvas.seed(PixelBufferRGBA(width: width, height: height, rgba: rgba))
        let image = try XCTUnwrap(canvas.makeOutput()?.makeCGImage())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let native = directory.appendingPathComponent("imageio.png")
        let streamed = directory.appendingPathComponent("bands.png")
        try ImageEncoder.writeOriginalPNG(image, scale: 2, to: native)
        XCTAssertTrue(FileManager.default.createFile(atPath: streamed.path, contents: nil))
        try LongshotOutput.writePNG(image, scale: 2, to: streamed)

        func decode(_ url: URL) throws -> (CGImage, PNGGeometry) {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            return (try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil)), try XCTUnwrap(PNGGeometry(url)))
        }
        let (reference, nativeGeometry) = try decode(native)
        let (actual, geometry) = try decode(streamed)
        XCTAssertEqual(geometry.width, width)
        XCTAssertEqual(geometry.height, height)
        XCTAssertEqual(geometry.dpiX, nativeGeometry.dpiX)
        XCTAssertEqual(geometry.dpiY, nativeGeometry.dpiY)
        XCTAssertEqual(Self.drawnPixels(actual), Self.drawnPixels(reference))
    }

    private static func drawnPixels(_ image: CGImage) -> [UInt8]? {
        let stride = image.width * 4
        var bytes = [UInt8](repeating: 0, count: stride * image.height)
        return bytes.withUnsafeMutableBytes { storage in
            guard let context = CGContext(data: storage.baseAddress, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: stride, space: image.colorSpace!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        } ? bytes : nil
    }

}

extension LongshotSnapshotTests {
    func testVectorReplayMatchesScalarAtEveryStepAndAfterUndo() throws {
        var verifiedUndo = 0
        for width in [7, 101, 1231, 4097] {
            let height = 111, stride = (width + 9) * 4
            let offsets = [0, 0, 25, 52, 75, 52, 90, 118, 127]
            let frames = offsets.map { top -> LongshotContext in
                var bytes = [UInt8]()
                bytes.reserveCapacity(height * stride)
                for y in 0..<height {
                    for x in 0..<(width + 9) {
                        let row = x < 9 || y < 12 || y >= height - 5 ? y : y + top
                        let value = (row * 299 + x * 69 + (row / 5) * (x / 3)) & 255
                        bytes += [UInt8(value), UInt8(255 - value), UInt8(value ^ (x & 255)), UInt8((x + y) & 255)]
                    }
                }
                return LongshotContext(image: PixelBufferRGBA(width: width + 9, height: height, rgba: bytes),
                                       selection: PixelRect(x: 3, y: 1, width: width, height: height - 2),
                                       scrollRegion: PixelRect(x: 0, y: 0, width: width + 9, height: height))
            }
            func replay() -> (steps: [LongshotStepResult], pixels: [PixelBufferRGBA?], offsets: [Int], undone: Bool) {
                let canvas = LongshotCanvas(width: width, frameHeight: height - 2)
                canvas.seed(context: frames[0])
                var steps: [LongshotStepResult] = []
                var outputs = [canvas.exportBuffer()]
                var offsets: [Int] = []
                var undone = false
                for (i, frame) in frames.dropFirst().enumerated() {
                    if i == 4 {
                        undone = canvas.undoLast()
                        outputs.append(canvas.exportBuffer())
                        offsets.append(canvas.viewportOffset)
                    }
                    steps.append(canvas.push(context: frame))
                    outputs.append(canvas.exportBuffer())
                    offsets.append(canvas.viewportOffset)
                }
                return (steps, outputs, offsets, undone)
            }
            let scalar = RowSignatures.$useScalar.withValue(true) { replay() }
            let vector = replay()
            if vector.undone { verifiedUndo += 1 }
            XCTAssertEqual(vector.undone, scalar.undone)
            XCTAssertEqual(vector.offsets, scalar.offsets)
            XCTAssertEqual(vector.steps, scalar.steps, "width \(width)")
            for (actual, expected) in zip(vector.pixels, scalar.pixels) {
                XCTAssertTrue(actual == expected, "pixel difference, width \(width)")
            }
        }
        XCTAssertGreaterThan(verifiedUndo, 0)
    }
}

extension LongshotSnapshotTests {
    func testBenchmarkSIMDExactRowSignaturesAndFullPush() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["ISNIP_RUN_3C_BENCH"] == "1", "Opt-in paired longshot benchmark")
        let phase = Int(env["ISNIP_3C_BENCH_ORDER"] ?? "") ?? 0
        let height = 660
        for width in [1839, 4097] {
            func frame(top: Int) -> PixelBufferRGBA {
                var bytes = [UInt8](repeating: 255, count: width * height * 4)
                for y in 0..<height {
                    let row = y + top
                    for x in 0..<width {
                        let i = (y * width + x) * 4
                        bytes[i] = UInt8(truncatingIfNeeded: row * 89 + x * 7 + row / 9 * (x / 7))
                        bytes[i + 1] = UInt8(truncatingIfNeeded: row * 17 + x / 8 * 29)
                        bytes[i + 2] = UInt8(truncatingIfNeeded: row * 51 + x * 11)
                    }
                }
                return PixelBufferRGBA(width: width, height: height, rgba: bytes)
            }
            let first = frame(top: 0), next = frame(top: 221)
            let (reference, expected) = RowSignatures.$useScalar.withValue(true) {
                let canvas = LongshotCanvas(width: width, frameHeight: height)
                canvas.seed(first)
                return (RowSignatures(rgba: first.rgba, width: width, height: height).data, canvas.push(next))
            }
            var samples = [Bool: (signature: [Double], push: [Double])]()
            for i in 0..<40 {
                for scalar in (i + phase).isMultiple(of: 2) ? [true, false] : [false, true] {
                    RowSignatures.$useScalar.withValue(scalar) {
                        let start = DispatchTime.now().uptimeNanoseconds
                        let signature = RowSignatures(rgba: first.rgba, width: width, height: height)
                        samples[scalar, default: ([], [])].signature.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                        XCTAssertTrue(signature.data == reference)
                        let canvas = LongshotCanvas(width: width, frameHeight: height)
                        canvas.seed(first)
                        let push = DispatchTime.now().uptimeNanoseconds
                        let step = canvas.push(next)
                        samples[scalar, default: ([], [])].push.append(Double(DispatchTime.now().uptimeNanoseconds - push) / 1e6)
                        XCTAssertEqual(step, expected)
                    }
                }
            }
            for (scalar, measured) in samples {
                for (op, values) in [("signature", measured.signature), ("push", measured.push)] {
                    let sorted = values.sorted()
                    print("[3C-04] \(width)x\(height) \(op) scalar=\(scalar) n=\(sorted.count) P50=\(sorted[20]) P95=\(sorted[37]) max=\(sorted.last!) ms")
                }
            }
        }
    }
}
