@testable import AirSnipCore
import CoreGraphics
import XCTest
@testable import AirSnipApp

final class OCRWireTests: XCTestCase {
    let id = UUID()
    let profile = OCRProfile(language: "auto", detectBarcodes: true)

    func testRequestTransportsOnlyTightUprightVisiblePixelsAcrossShortReads() throws {
        var bytes: [UInt8] = []
        for red: UInt8 in [10, 20] {
            bytes += [99, 99, 99, 255, red, 0, 0, 255, 90, 80, 70, 0, 99, 99, 99, 255]
            bytes += Array(repeating: 77, count: 16)
        }
        let image = try XCTUnwrap(CGImage(width: 4, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 32,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: .init(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData)), decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let crop = try XCTUnwrap(image.cropping(to: CGRect(x: 1, y: 0, width: 2, height: 2)))
        var wire = Data()
        try OCRWire.write(crop, id: id, profile: profile) { wire.append(contentsOf: $0) }
        let expected: [UInt8] = [10, 0, 0, 255, 0, 0, 0, 0, 20, 0, 0, 255, 0, 0, 0, 0]
        XCTAssertEqual(Array(wire.suffix(16)), expected)
        let (header, decoded) = try receive(wire)
        XCTAssertEqual(header.id, id)
        XCTAssertEqual(header.profile, profile)
        XCTAssertEqual(header.stride, 8)
        XCTAssertEqual(try XCTUnwrap(decoded.dataProvider?.data) as Data, Data(expected))
        XCTAssertThrowsError(try receive(wire.dropLast()))
        XCTAssertThrowsError(try receive(wire + Data([0])))
    }

    func receive(_ input: Data, maxRead: Int = 3) throws -> (OCRWire.Header, CGImage) {
        var remaining = input[...]
        return try OCRWire.read { buffer in
            let count = min(remaining.count, buffer.count, maxRead)
            _ = remaining.prefix(count).copyBytes(to: buffer.bindMemory(to: UInt8.self))
            remaining = remaining.dropFirst(count)
            return count
        }
    }

    func testDecodedOpaqueStripesStillQualifyForExactTileSkipping() throws {
        let raster = PixelBufferRGBA(width: 512, height: 512, rgba: Array(repeating: 255, count: 512 * 512 * 4))
        var wire = Data()
        var chunks: [Int] = []
        try OCRWire.write(XCTUnwrap(raster.makeCGImage()), id: id, profile: profile) {
            chunks.append($0.count)
            wire.append(contentsOf: $0)
        }
        XCTAssertEqual(chunks.suffix(2), [512 * 1024, 512 * 1024])
        let (_, image) = try receive(wire, maxRead: 4096)
        let crop = try XCTUnwrap(image.cropping(to: CGRect(x: 51, y: 240, width: 128, height: 130)))
        XCTAssertTrue(LocalVisionOCR.isUniformOpaque(crop, checkpoint: {}))
    }

    func testHeaderBudgetsAndLayoutAreCheckedBeforeReadingPixels() throws {
        let header = try OCRWire.Header(id: id, profile: profile, width: 2048, height: 8000)
        XCTAssertEqual(header.stride, 8192)
        XCTAssertEqual(header.byteCount, 65_536_000)
        XCTAssertNoThrow(try OCRWire.Header(id: id, profile: profile, width: 2048, height: 100_000))
        XCTAssertNoThrow(try OCRWire.Header(id: id, profile: profile, width: 8192, height: 65_536))
        for (width, height) in [(0, 1), (1, -1), (1, 100_001), (8192, 65_537), (Int.max, 1), (4, Int.max)] {
            XCTAssertThrowsError(try OCRWire.Header(id: id, profile: profile, width: width, height: height))
        }
        let edits: [(inout OCRWire.Header) -> Void] = [
            { $0.version += 1 }, { $0.width = Int.max }, { $0.height = 0 }, { $0.stride += 1 }, { $0.stride -= 1 }, { $0.stride = Int.max }, { $0.byteCount -= 1 },
            { $0.format = "BGRA8" }, { $0.alpha = "straight" }, { $0.orientation = 6 }, { $0.colorSpace = "unknown" },
            { $0.language = "other" }, { $0.revision += 1 }, { $0.strategy = "fast" }
        ]
        for mutate in edits {
            var bad = header
            mutate(&bad)
            XCTAssertThrowsError(try bad.validate())
        }
        XCTAssertThrowsError(try receive(Data([255, 255, 255, 255])))
    }
}

extension OCRWireTests {
    func testOnlyOneMatchingCompleteResponseAndNormalZeroExitDeliver() throws {
        let result = OCRRecognitionResult(rawText: "a\nb", paragraphText: "a b", barcodes: ["码", "QR"])
        let frame = try OCRWire.response(id: id, payload: .success(result), milliseconds: 55)
        func deliver(_ data: Data, status: Int32? = 0) throws -> OCRRecognitionResult {
            try OCRWire.deliver(data, id: id, exitStatus: status)
        }
        XCTAssertEqual(try deliver(frame), result)
        let blank = OCRRecognitionResult(rawText: "", paragraphText: "")
        XCTAssertEqual(try deliver(OCRWire.response(id: id, payload: .success(blank), milliseconds: 0)), blank)
        XCTAssertThrowsError(try OCRWire.deliver(frame, id: UUID(), exitStatus: 0))
        XCTAssertThrowsError(try deliver(frame, status: 1))
        XCTAssertThrowsError(try deliver(frame, status: nil))
        for count in 0..<frame.count { XCTAssertThrowsError(try deliver(frame.prefix(count))) }
        for invalid in [frame + frame, frame + Data([0]), Data([0, 1, 0, 0]), Data(repeating: 0, count: 12 * 1024 * 1024 + 1)] {
            XCTAssertThrowsError(try deliver(invalid))
        }
        var wrong = frame
        let range = try XCTUnwrap(frame.range(of: Data("\"version\":1".utf8)))
        wrong[range.upperBound - 1] = 50
        XCTAssertThrowsError(try deliver(wrong))
        wrong = frame
        wrong[wrong.endIndex - 1] = 255
        XCTAssertThrowsError(try deliver(wrong))
        let failure = try OCRWire.response(id: id, payload: .outOfSpace, milliseconds: 1)
        XCTAssertThrowsError(try deliver(failure))
        XCTAssertThrowsError(try deliver(failure, status: 1)) { XCTAssertEqual($0 as? OCRWorkerError, .outOfSpace) }
    }

    func testOptionalDiagnosticsCannotCrowdOutAnOtherwiseValidResponse() throws {
        let text = String(repeating: "x", count: OCRWire.textLimit)
        let code = String(repeating: "Q", count: OCRWire.barcodeLimit)
        var result = OCRRecognitionResult(rawText: text, paragraphText: text, barcodes: Array(repeating: code, count: 255))
        let base = try OCRWire.response(id: id, payload: .success(result), milliseconds: 0)
        result.barcodes.append(String(repeating: "Q", count: OCRWire.responseLimit - base.count - 4))
        let history = OCRIssue.history(of: POSIXError(.EIO))
        let frame = try OCRWire.response(id: id, payload: .success(result), milliseconds: 0, issues: history)
        XCTAssertEqual(frame.count, OCRWire.responseLimit)
        XCTAssertEqual(try OCRWire.deliver(frame, id: id, exitStatus: 0), result)
    }

    func testResultLengthsAndCountsAreBoundedOnBothSides() throws {
        func roundTrip(_ text: String, _ codes: [String]) throws {
            let result = OCRRecognitionResult(rawText: text, paragraphText: text, barcodes: codes)
            let frame = try OCRWire.response(id: id, payload: .success(result), milliseconds: 0)
            XCTAssertEqual(try OCRWire.deliver(frame, id: id, exitStatus: 0), result)
        }
        let text = String(repeating: "x", count: 4 * 1024 * 1024)
        let code = String(repeating: "Q", count: 16 * 1024)
        try roundTrip(text, [code])
        try roundTrip("", Array(repeating: "1", count: 4096))
        XCTAssertThrowsError(try roundTrip(text + "x", []))
        XCTAssertThrowsError(try roundTrip("", [code + "x"]))
        XCTAssertThrowsError(try roundTrip("", Array(repeating: "1", count: 4097)))
        XCTAssertThrowsError(try roundTrip(text, Array(repeating: code, count: 256)))
    }
}

extension OCRWireTests {
    func testFramingLimitsBeforeAllocationAndUnknownMetadataRejection() throws {
        let result = OCRRecognitionResult(rawText: "", paragraphText: "")
        let frame = try OCRWire.response(id: id, payload: .success(result), milliseconds: 0)
        let count = frame.prefix(4).reduce(0) { ($0 << 8) + Int($1) }
        let metadata = frame[4..<(count + 4)]
        func replacingMetadata(_ data: Data) -> Data {
            withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) } + data + frame.dropFirst(4 + count)
        }
        func padded(_ length: Int) -> Data { metadata + Data(repeating: 32, count: length - count) }
        XCTAssertEqual(try OCRWire.deliver(replacingMetadata(padded(1024)), id: id, exitStatus: 0), result)
        XCTAssertThrowsError(try OCRWire.deliver(replacingMetadata(padded(1025)), id: id, exitStatus: 0))
        let unknown = metadata.dropLast() + Data(",\"stderr\":\"sentinel\"}".utf8)
        XCTAssertThrowsError(try OCRWire.deliver(replacingMetadata(unknown), id: id, exitStatus: 0))
        var header = try JSONEncoder().encode(OCRWire.Header(id: id, profile: profile, width: 1, height: 1))
        header += Data(repeating: 32, count: 16 * 1024 - header.count)
        XCTAssertNoThrow(try receive(Data([0, 0, 64, 0]) + header + Data([1, 2, 3, 255])))
        XCTAssertThrowsError(try receive(Data([0, 0, 64, 1]) + header + Data([32, 1, 2, 3, 255])))
    }
}
