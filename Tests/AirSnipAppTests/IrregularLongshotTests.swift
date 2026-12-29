import CoreGraphics
import XCTest
@testable import AirSnipCore
@testable import AirSnipApp

final class IrregularLongshotTests: XCTestCase {
    // Integer quarter-points keep the oracle independent of CGRect rounding in production.
    private struct Generator {
        var state: UInt64 = 0x4D10_C0FF_EE
        mutating func next(_ n: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int(state >> 32) % n
        }
    }

    @MainActor
    func testSeededCropsStitchExactColumnsAndRowsAndRejectOnePixelMismatch() async throws {
        let lane = LongshotMatchLane()
        var rng = Generator()
        for scale in [1,2] {
            let origin = CGPoint(x: scale == 1 ? 0 : -309, y: scale == 1 ? 0 : -137)
            let screen = CGRect(origin: .zero, size: CGSize(width: 121, height: 99))
            for sample in 0..<12 {
                var w = 105 + rng.next(210), h = 105 + rng.next(170)
                if sample == 4 { w = 96 }
                if sample == 5 { h = 96 }
                if sample == 6 { w = 97 }
                if sample == 7 { h = 97 }
                var x = rng.next(484-w+1), y = rng.next(396-h+1)
                if sample < 4 { x = sample % 2 == 0 ? 0 : 484-w; y = sample < 2 ? 0 : 396-h }
                if sample == 8 { x = 484-w }
                if sample == 9 { y = 396-h }
                if sample == 10 { x = 5; y = 6; w = 135; h = 143 }
                let rect = CGRect(x: Double(x)/4, y: Double(y)/4, width: Double(w)/4, height: Double(h)/4)
                let box = LongshotCrop(viewportOnScreen: rect.offsetBy(dx: origin.x, dy: origin.y), origin: origin,
                    scale: CGFloat(scale), contextOnDisplay: rect.insetBy(dx: -6,dy: -8).intersection(screen), hasScrollArea: true)
                func pixel(_ quarters: Int) -> Int { (quarters * scale + 2) / 4 }
                let left = pixel(x), top = pixel(y), right = pixel(x+w), bottom = pixel(y+h)
                let width = right-left, height = bottom-top
                let header = 2 + rng.next(3), footer = 2 + rng.next(3)
                let firstBody = top+header, lastBody = bottom-footer
                let captureX = Int(box.sourceRect.minX)*scale, captureY = Int(box.sourceRect.minY)*scale
                let description = "seed 4D10C0FFEE, case \(sample), \(scale)x, \(rect)"
                func color(_ column: Int, _ row: Int, rail: Bool) -> [UInt8] {
                    if rail { return [UInt8(column & 255), 29, 247, 255] }
                    return [UInt8((row * 89 + column * 5) & 255), UInt8(row & 255), UInt8(column & 255), 255]
                }
                func capture(_ scroll: Int) throws -> LongshotCaptureSource.Frame {
                    var bytes: [UInt8] = []
                    for line in 0..<box.height {
                        let globalY = line + captureY
                        let body = firstBody..<lastBody ~= globalY
                        for c in 0..<box.width {
                            let col = c + captureX
                            bytes += color(col, globalY + (body ? scroll : 0), rail: body && col >= right-2)
                        }
                    }
                    return try XCTUnwrap(box.frame(PixelBufferRGBA(width: box.width, height: box.height, rgba: bytes),
                                                   position: nil, measurement: nil), description)
                }
                func reference(_ scroll: Int) -> [UInt8] {
                    var bytes: [UInt8] = []
                    for row in top..<(bottom+scroll) {
                        let body = firstBody..<(lastBody+scroll) ~= row
                        let documentRow = row >= lastBody+scroll ? row-scroll : row
                        for col in left..<right { bytes += color(col, documentRow, rail: body && col >= right-2) }
                    }
                    return bytes
                }
                let first = try capture(0)
                XCTAssertEqual(first.image.width, width, description)
                XCTAssertEqual(first.image.height, height, description)
                guard first.image.rgba == reference(0) else { XCTFail("Wrong crop: " + description); continue }
                var canvas = LongshotCanvas(width: width, frameHeight: height)
                canvas.seed(context: first.context)
                XCTAssertTrue(canvas.isAtStart(context: first.context, positionMatches: true), description)
                XCTAssertEqual(canvas.reconnect(context: first.context, positionIsUnchanged: true), .still, description)
                let synchronous = LongshotCanvas(width: width, frameHeight: height)
                synchronous.seed(first.image, context: first.context)
                func signatures(_ frame: LongshotCaptureSource.Frame) -> RowSignatures {
                    RowSignatures(rgba: frame.image.rgba, width: width, height: height)
                }
                var previousSignature = signatures(first)
                var offset = 0
                for step in [2+rng.next(2), 4+rng.next(2), 1+rng.next(2)] {
                    offset += step
                    let frame = try capture(offset)
                    let nextSignature = signatures(frame)
                    func score(indexed: Bool) -> (match: LongshotMatch, score: Double) {
                        LongshotStitcher.locateWithSignaturesScored(prev: previousSignature, next: nextSignature,
                            fixedTop: header, fixedBottom: footer, activeBins: [], params: .init(), reuseComparisons: indexed)
                    }
                    let baseline = score(indexed: false), optimized = score(indexed: true)
                    XCTAssertEqual(optimized.match, baseline.match, description)
                    XCTAssertEqual(optimized.score, baseline.score, description)
                    previousSignature = nextSignature
                    let worker = canvas.matchSnapshot()
                    let motion = LongshotScrollMeasurement(offset: step, viewportRows: (firstBody-captureY)..<(lastBody-captureY))
                    let result = try await lane.run { worker.push(context: frame.context, measurement: motion) }
                    XCTAssertEqual(result, synchronous.push(frame.image, context: frame.context, measurement: motion), description)
                    XCTAssertEqual(worker.exportBuffer()?.rgba == synchronous.exportBuffer()?.rgba, true, description)
                    guard case .appended = result else { XCTFail("Missing step \(step): " + description); break }
                    canvas = worker
                    let expected = reference(offset)
                    guard canvas.exportBuffer()?.rgba == expected else { XCTFail("Dropped, shifted, or duplicated pixels: " + description); break }
                }
                for (badW,badH) in [(box.width-1,box.height), (box.width,box.height+1)] {
                    let bad = PixelBufferRGBA(width: badW,height: badH,rgba: .init(repeating: 0,count: badW*badH*4))
                    XCTAssertNil(box.frame(bad, position: nil, measurement: nil), description)
                }
                let previous = canvas.exportBuffer()
                // Exactly the right buffer size, but sampled one pixel to the side of the admitted grid.
                // Use the available margin (inwards when the selection touches a screen edge).
                let live = try capture(offset + 2)
                for horizontal in [true, false] {
                    let s = box.selection
                    let dx = horizontal ? (s.x == 0 ? 1 : -1) : 0
                    let dy = horizontal ? 0 : (s.y == 0 ? 1 : -1)
                    let wrong = PixelRect(x: s.x + dx, y: s.y + dy, width: width, height: height)
                    let shifted = try XCTUnwrap(live.context.image.cropped(to: wrong), description)
                    XCTAssertEqual(shifted.width, width, description)
                    XCTAssertEqual(shifted.height, height, description)
                    let shiftedContext = LongshotContext(image: live.context.image, selection: wrong, scrollRegion: box.region)
                    let probe = canvas.matchSnapshot()
                    let result = try await lane.run { probe.push(shifted, context: shiftedContext) }
                    XCTAssertEqual(result, .failed, description)
                    XCTAssertEqual(probe.exportBuffer() == previous, true, description)
                }
                let blank = PixelBufferRGBA(width: width,height: height,rgba: .init(repeating: 255,count: width*height*4))
                XCTAssertEqual(canvas.push(blank, context: .init(image: blank, selection: .init(x: 0,y: 0,width: width,height: height))), .failed)
                XCTAssertEqual(canvas.exportBuffer() == previous, true, description)
                let bad = PixelBufferRGBA(width: width+1,height: height,rgba: .init(repeating: 0,count: (width+1)*height*4))
                XCTAssertEqual(canvas.push(bad, context: first.context), .failed)
                XCTAssertEqual(canvas.exportBuffer(), previous, description)
            }
        }
    }

    @MainActor
    func testCaptureRasterKeepsOpaqueAndTransparentPixelsEqualToTheCodec() throws {
        let rgb: [UInt8] = [12, 80, 33, 97, 24, 30, 96, 52, 41, 61, 29, 114]
        let opaqueExpected = PixelBufferRGBA(width: 2, height: 2, rgba: (0..<4).flatMap {
            rgb[($0 * 3)..<($0 * 3 + 3)] + [UInt8(255)]
        })
        let first = (0..<4).flatMap { [UInt8(73)] + rgb[($0 * 3)..<($0 * 3 + 3)] }
        let last = (0..<4).flatMap { rgb[($0 * 3)..<($0 * 3 + 3)] + [UInt8(73)] }
        let alpha: [UInt8] = [17, 81, 31, 128, 0, 0, 0, 0, 95, 52, 41, 255, 17, 28, 31, 63]
        let alphaExpected = PixelBufferRGBA(width: 2, height: 2, rgba: [
            34, 161, 62, 128, 0, 0, 0, 0, 95, 52, 41, 255, 69, 113, 125, 63,
        ])
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        for (info, bytes, stride, expected): (CGImageAlphaInfo, [UInt8], Int, PixelBufferRGBA) in [
            (.none, rgb, 6, opaqueExpected), (.noneSkipFirst, first, 8, opaqueExpected),
            (.noneSkipLast, last, 8, opaqueExpected), (.premultipliedLast, alpha, 8, alphaExpected),
        ] {
            let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
            let image = try XCTUnwrap(CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: stride * 4,
                                              bytesPerRow: stride, space: space, bitmapInfo: CGBitmapInfo(rawValue: info.rawValue),
                                              provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent))
            XCTAssertEqual(try XCTUnwrap(PixelBufferRGBA(cgImage: image)), expected, "\(info)")
        }
    }

    func testMinimumIsInPointsNotRoundedPixels() {
        for short in [23.5,23.75,24,24.25] {
            for (w,h) in [(short,90),(85,short)] {
                XCTAssertEqual(LongshotCrop.accepts(ASRect(x: 0.5,y: 0.25,width: w,height: h)), short >= 24)
            }
        }
    }
}

struct LongshotTestRandom {
    static let seed: UInt64 = {
        let value = ProcessInfo.processInfo.environment["ISNIP_LONGSHOT_SEED"]
        if value == "random" { return UInt64.random(in: UInt64.min...UInt64.max) }
        return value.flatMap { UInt64($0, radix: 16) } ?? 0x3C04_05DE_CAFE_1234
    }()
    static var label: String { String(seed, radix: 16) }
    private var state: UInt64

    init(salt: UInt64 = 0) { state = Self.seed ^ salt }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        state &+= 0x9E37_79B9_7F4A_7C15
        var bits = state
        bits = (bits ^ (bits >> 30)) &* 0xBF58_476D_1CE4_E5B9
        bits = (bits ^ (bits >> 27)) &* 0x94D0_49BB_1331_11EB
        return range.lowerBound + Int((bits ^ (bits >> 31)) % UInt64(range.count))
    }
}

extension IrregularLongshotTests {
    // Fractional, display-local quarters are sampled first. The reference then rounds
    // edges as integers, independent of LongshotCrop, and uses the document's world pixels.
    private struct Replay {
        let index: Int
        let scale: Int
        let points: CGRect
        let selected: PixelRect
        let crop: LongshotCrop
        let canvasOrigin: (x: Int, y: Int)
        let body: Range<Int>
        let steps: [Int]
        let bytesPerRow: Int
        let ink: UInt32

        init(_ index: Int, random: inout LongshotTestRandom) {
            self.index = index
            let scale = (index / 4 + index % 4).isMultiple(of: 2) ? 1 : 2
            self.scale = scale
            let display = CGRect(x: 0, y: 0, width: 3359, height: 941)
            let width: Int, height: Int
            switch index % 4 {
            case 0: (width, height) = (random.int(96...195), random.int(96...188))
            case 1: (width, height) = (random.int(96...238), random.int(500...2500))
            case 2: (width, height) = (random.int(2100...13100), random.int(96...305))
            default: (width, height) = (random.int(257...7019), random.int(243...1025))
            }
            let rightLimit = Int(display.width) * 4 - width
            let bottomLimit = Int(display.height) * 4 - height
            let edge = index / 4 % 5
            let x = edge == 0 ? random.int(0...3) : edge == 1 ? rightLimit - random.int(0...3) : random.int(0...rightLimit)
            let y = edge == 2 ? random.int(0...3) : edge == 3 ? bottomLimit - random.int(0...3) : random.int(0...bottomLimit)
            let selection = CGRect(x: Double(x) / 4, y: Double(y) / 4, width: Double(width) / 4, height: Double(height) / 4)
            points = selection
            func pixel(_ quarters: Int) -> Int { (quarters * scale + 2) / 4 }
            selected = PixelRect(x: pixel(x), y: pixel(y), width: pixel(x + width) - pixel(x), height: pixel(y + height) - pixel(y))
            let origin = CGPoint(x: random.int(-4000...(-100)), y: random.int(-2400...1100))
            let paddingX = CGFloat(random.int(5...61)) / 4
            let paddingY = CGFloat(random.int(4...49)) / 4
            let context = selection.insetBy(dx: -paddingX, dy: -paddingY).intersection(display)
            crop = LongshotCrop(viewportOnScreen: selection.offsetBy(dx: origin.x, dy: origin.y), origin: origin,
                                scale: CGFloat(scale), contextOnDisplay: context, hasScrollArea: true)
            canvasOrigin = (Int(crop.sourceRect.minX) * scale, Int(crop.sourceRect.minY) * scale)
            let movingRows = (selected.y + random.int(0...5))..<(selected.maxY - random.int(0...6))
            body = movingRows
            steps = (0..<3).map { i in random.int(1...max(1, movingRows.count / (i == 0 ? 5 : 3))) }
            let alignment = [4, 16, 32, 64][index / 8 % 4]
            bytesPerRow = (crop.width * 4 + alignment - 1) / alignment * alignment + alignment * random.int(0...3)
            ink = UInt32(random.int(0...Int(UInt32.max)))
        }

        var label: String { "seed=\(LongshotTestRandom.label) case=\(index), \(scale)× \(points), stride=\(bytesPerRow), steps=\(steps)" }

        private func rowInk(_ y: Int) -> UInt32 {
            var value = UInt32(truncatingIfNeeded: y) ^ ink
            value = (value ^ (value >> 16)) &* 0x7FEB_352D
            value = (value ^ (value >> 15)) &* 0x846C_A68B
            return value ^ (value >> 16)
        }

        private func drawRow(_ row: UInt32, x: Int, width: Int, into bytes: inout [UInt8], start: Int) {
            for column in 0..<width {
                let col = UInt32(x + column)
                let index = start + column * 4
                let texture = row ^ (col / 7 &* 0x1473_1091) ^ (col &* 0x1351)
                bytes[index] = UInt8(truncatingIfNeeded: texture)
                bytes[index + 1] = UInt8(truncatingIfNeeded: texture >> 11)
                bytes[index + 2] = UInt8(truncatingIfNeeded: texture >> 19)
            }
        }

        @MainActor func frame(at offset: Int) throws -> LongshotCaptureSource.Frame {
            var bytes = [UInt8](repeating: 255, count: bytesPerRow * crop.height)
            for row in 0..<crop.height {
                let y = canvasOrigin.y + row
                drawRow(rowInk(y + (body.contains(y) ? offset : 0)),
                        x: canvasOrigin.x, width: crop.width, into: &bytes, start: row * bytesPerRow)
            }
            let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData), label)
            let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let image = try XCTUnwrap(CGImage(width: crop.width, height: crop.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                              bytesPerRow: bytesPerRow, space: colorSpace,
                                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent), label)
            let raster = try XCTUnwrap(PixelBufferRGBA(cgImage: image), label)
            return try XCTUnwrap(crop.frame(raster, position: nil, measurement: nil), label)
        }

        func reference(at offset: Int) -> PixelBufferRGBA {
            let height = selected.height + offset
            var bytes = [UInt8](repeating: 255, count: selected.width * height * 4)
            for row in 0..<height {
                let y = selected.y + row
                let documentY = y >= body.upperBound + offset ? y - offset : y
                drawRow(rowInk(documentY), x: selected.x, width: selected.width, into: &bytes, start: row * selected.width * 4)
            }
            return PixelBufferRGBA(width: selected.width, height: height, rgba: bytes)
        }

        func motion(_ step: Int) -> LongshotScrollMeasurement {
            LongshotScrollMeasurement(offset: step, viewportRows: (body.lowerBound - canvasOrigin.y)..<(body.upperBound - canvasOrigin.y))
        }
    }

    @MainActor
    func testRandomSelectionsMatchScalarReplayAndDocumentPixels() throws {
        var random = LongshotTestRandom()
        let replays = (0..<64).map { Replay($0, random: &random) }
        func span(_ values: [Int]) -> String { "\(values.min()!)…\(values.max()!)" }
        print("[3C-random] seed=\(LongshotTestRandom.label) selections=\(replays.count) scales=1,2"
              + " xPt=\(replays.map { $0.points.minX }.min()!)…\(replays.map { $0.points.minX }.max()!)"
              + " yPt=\(replays.map { $0.points.minY }.min()!)…\(replays.map { $0.points.minY }.max()!)"
              + " widthPx=\(span(replays.map(\.selected.width))) heightPx=\(span(replays.map(\.selected.height)))"
              + " bytesPerRow=\(span(replays.map(\.bytesPerRow))) wheelPx=\(span(replays.flatMap(\.steps)))")
        for sample in replays {
            let label = sample.label
            let seed = try sample.frame(at: 0)
            let expected = sample.reference(at: 0)
            XCTAssertTrue(seed.image == expected, "Original crop: \(label)")
            let scalar = LongshotCanvas(width: expected.width, frameHeight: expected.height)
            let vector = LongshotCanvas(width: expected.width, frameHeight: expected.height)
            RowSignatures.$useScalar.withValue(true) { scalar.seed(context: seed.context) }
            RowSignatures.$useScalar.withValue(false) { vector.seed(context: seed.context) }

            func checkPixels(at offset: Int) {
                let exact = sample.reference(at: offset)
                let scalarPixels = scalar.exportBuffer(), vectorPixels = vector.exportBuffer()
                XCTAssertTrue(vectorPixels == scalarPixels, "SIMD != scalar at \(offset): \(label)")
                XCTAssertTrue(vectorPixels == exact, "Missing or shifted pixels at \(offset): \(label)")
                XCTAssertEqual(vector.viewportOffset, scalar.viewportOffset, label)
            }
            func advance(_ frame: LongshotCaptureSource.Frame, by step: Int, at offset: Int) {
                let expected = RowSignatures.$useScalar.withValue(true) {
                    scalar.push(context: frame.context, measurement: sample.motion(step))
                }
                let actual = RowSignatures.$useScalar.withValue(false) {
                    vector.push(context: frame.context, measurement: sample.motion(step))
                }
                XCTAssertEqual(actual, expected, label)
                XCTAssertEqual(actual, .appended(offset: step, rows: step), label)
                XCTAssertEqual(vector.viewportOffset, offset, label)
                checkPixels(at: offset)
            }
            var offset = 0
            for step in sample.steps {
                offset += step
                advance(try sample.frame(at: offset), by: step, at: offset)
            }
            let lastStep = try XCTUnwrap(sample.steps.last)
            let beforeUndo = offset - lastStep
            XCTAssertTrue(scalar.undoLast(), label)
            XCTAssertTrue(vector.undoLast(), label)
            checkPixels(at: beforeUndo)
            let restored = try sample.frame(at: beforeUndo)
            let prior = RowSignatures.$useScalar.withValue(true) { scalar.reconnect(context: restored.context) }
            let resumed = RowSignatures.$useScalar.withValue(false) { vector.reconnect(context: restored.context) }
            XCTAssertEqual(resumed, prior, label)
            XCTAssertEqual(resumed, .revisited(offset: -lastStep), label)
            advance(try sample.frame(at: offset), by: lastStep, at: offset)
        }
    }

    func testRandomSubvectorAndPrimeWidthsWithPaddedUnalignedRows() {
        var random = LongshotTestRandom(salt: 0x04)
        let widths = [1, 2, 3, 5, 7, 11, 15, 16, 17, 19, 23, 31, 32, 33, 47, 61, 63, 64, 65, 97, 127, 251,
                      997, 1021, 1031, 2029, 2047, 2048, 2049, 4093, 8191]
        for width in widths {
            let height = random.int(1...53)
            let offset = random.int(1...15)
            let stride = width * 4 + random.int(1...79)
            let bytes = (0..<(offset + stride * (height - 1) + width * 4)).map { _ in UInt8(random.int(0...255)) }
            let startX = random.int(0...(width / 3))
            let endX = random.int(max(startX + 1, width * 2 / 3)...width)
            func signature(_ scalar: Bool) -> [UInt16] {
                RowSignatures.$useScalar.withValue(scalar) {
                    RowSignatures(width: width, height: height, startX: startX, endX: endX) { y in
                        let start = offset + y * stride
                        return bytes[start..<(start + width * 4)]
                    }.data
                }
            }
            XCTAssertTrue(signature(false) == signature(true),
                          "seed=\(LongshotTestRandom.label) dimensions=\(width)×\(height), start=\(offset), stride=\(stride)")
        }
        print("[3C-random] seed=\(LongshotTestRandom.label) tail/padding cases=\(widths.count) widthPx=1…8191 including primes")
    }

    @MainActor
    func testBenchmarkRandomSelectedSignaturesAndPush() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ISNIP_RUN_3C_BENCH"] == "1", "Opt-in paired random-grid benchmark")
        print("[3C-random] seed=\(LongshotTestRandom.label) paired benchmark")
        var random = LongshotTestRandom()
        for index in 0..<64 {
            let sample = Replay(index, random: &random)
            let first = try sample.frame(at: 0).context
            let step = sample.steps[0]
            let next = try sample.frame(at: step)
            let selection = first.selection
            let rowStride = first.image.width * 4
            let rowOrigin = selection.y * rowStride + selection.x * 4
            func signatures() -> RowSignatures {
                RowSignatures(width: selection.width, height: selection.height) { y in
                    let start = rowOrigin + y * rowStride
                    return first.image.rgba[start..<(start + selection.width * 4)]
                }
            }
            let seeds = Dictionary(uniqueKeysWithValues: [false, true].map { scalar in
                RowSignatures.$useScalar.withValue(scalar) {
                    let canvas = LongshotCanvas(width: selection.width, frameHeight: selection.height)
                    canvas.seed(context: first)
                    return (scalar, canvas)
                }
            })
            var samples: [Bool: (signature: [UInt64], push: [UInt64])] = [:]
            let expected = RowSignatures.$useScalar.withValue(true) { signatures().data }
            for pair in 0..<15 {
                for scalar in (pair + index).isMultiple(of: 2) ? [true, false] : [false, true] {
                    RowSignatures.$useScalar.withValue(scalar) {
                        let iterations = 8
                        var sum = 0
                        let before = DispatchTime.now().uptimeNanoseconds
                        for i in 0..<iterations { sum += Int(signatures().data[i]) }
                        samples[scalar, default: ([], [])].signature.append((DispatchTime.now().uptimeNanoseconds - before) / UInt64(iterations))
                        XCTAssertEqual(sum, expected.prefix(iterations).reduce(0) { $0 + Int($1) }, sample.label)

                        let canvas = seeds[scalar]!.matchSnapshot()
                        let start = DispatchTime.now().uptimeNanoseconds
                        let result = canvas.push(context: next.context, measurement: sample.motion(step))
                        samples[scalar, default: ([], [])].push.append(DispatchTime.now().uptimeNanoseconds - start)
                        XCTAssertEqual(result, .appended(offset: step, rows: step), sample.label)
                    }
                }
            }
            func median(_ values: [UInt64]) -> Double { Double(values.sorted()[values.count / 2]) }
            let scalar = samples[true]!, vector = samples[false]!
            let scalarSig = median(scalar.signature), vectorSig = median(vector.signature)
            let scalarPush = median(scalar.push), vectorPush = median(vector.push)
            print("[3C-perf] seed=\(LongshotTestRandom.label) case=\(index) width=\(selection.width) height=\(selection.height)"
                  + " signature=\(scalarSig / vectorSig) push=\(scalarPush / vectorPush)"
                  + " signature_ns=\(scalarSig),\(vectorSig) push_ns=\(scalarPush),\(vectorPush)")
        }
    }
}
