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
        let first = (0..<4).flatMap { [UInt8(73)] + rgb[($0 * 3)..<($0 * 3 + 3)] }
        let last = (0..<4).flatMap { rgb[($0 * 3)..<($0 * 3 + 3)] + [UInt8(73)] }
        let alpha: [UInt8] = [17, 81, 31, 128, 0, 0, 0, 0, 95, 52, 41, 255, 17, 28, 31, 63]
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        for (info, bytes, stride): (CGImageAlphaInfo, [UInt8], Int) in [
            (.none, rgb, 6), (.noneSkipFirst, first, 8), (.noneSkipLast, last, 8), (.premultipliedLast, alpha, 8)
        ] {
            let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
            let image = try XCTUnwrap(CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: stride * 4,
                                              bytesPerRow: stride, space: space, bitmapInfo: CGBitmapInfo(rawValue: info.rawValue),
                                              provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent))
            XCTAssertEqual(LongshotCaptureSource.raster(image), try XCTUnwrap(PixelBufferRGBA(cgImage: image)), "\(info)")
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
