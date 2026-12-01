import XCTest
import CoreGraphics
import CoreText
import CoreImage
import Vision
@testable import AirSnipCore

final class LocalVisionOCRTests: XCTestCase {
    func testUncertainInteriorWordMustNotDiscardEitherLinesUniqueSuffix() throws {
        let tiles = [CGRect(x: 0, y: 0, width: 100, height: 90), CGRect(x: 40, y: 0, width: 100, height: 90)]
        let left = "lead shared UNIQUE", right = "other shared tail"
        func line(_ text: String, tile: Int) -> LocalVisionOCR.RecognizedLine {
            LocalVisionOCR.line(text, bounds: CGRect(x: 10 + tile * 24, y: 14, width: 90, height: 12), confidence: 1, tile: tile) { range in
                let x = text[range] == "shared" ? 59 : (range.lowerBound == text.startIndex ? 10 + tile * 24 : 81 + tile * 20)
                return CGRect(x: x, y: 14, width: 18, height: 12)
            }
        }
        let lines = try LocalVisionOCR.mergeTileLines([line(left, tile: 0), line(right, tile: 1)], tiles: tiles)
        XCTAssertEqual(lines.flatMap(\.words), [left, right])
    }

    func testFourTileCornerAndCancellationWithinSeamComparisons() throws {
        let tiles = [CGPoint.zero, CGPoint(x: 80, y: 0), CGPoint(x: 0, y: 80), CGPoint(x: 80, y: 80)]
            .map { CGRect(origin: $0, size: CGSize(width: 100, height: 100)) }
        let lines = tiles.indices.map { index in
            LocalVisionOCR.RecognizedLine(text: "Corner", bounds: CGRect(x: 82, y: 84, width: 14, height: 6),
                                         confidence: 0.8, tileIndex: index)
        }
        let merged = try LocalVisionOCR.mergeTileLines(lines, tiles: tiles)
        XCTAssertEqual(merged.flatMap(\.words), ["Corner"])
        var comparisons = 0
        XCTAssertThrowsError(try LocalVisionOCR.mergeTileLines(lines, tiles: tiles, compared: { comparisons += 1 },
            checkpoint: { if comparisons == 1 { throw CancellationError() } })) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(comparisons, 1)
    }

    func testNormalizedWordAndBarcodeUseUprightTilePixels() throws {
        let tile = CGRect(x: 81, y: 117, width: 400, height: 128)
        let normalized = CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.25)
        let expected = CGRect(x: 181, y: 149, width: 200, height: 32)
        let word = LocalVisionOCR.imageBox(normalized, in: tile)
        let barcode = try XCTUnwrap(LocalVisionOCR.barcode(" payload ", normalizedBox: normalized, in: tile))
        XCTAssertEqual(word, expected)
        XCTAssertEqual(barcode.bounds, expected)
        XCTAssertEqual(barcode.payload, "payload")
        XCTAssertTrue(OCRLinesJoiner.isCJK("한"), "Spacing is a word-boundary rule, not a change of script family.")
    }

    func testAccurateFailureRetriesCPUWithChineseSupport() throws {
        let context = try makeContext(width: 800, height: 200)
        draw("截图识字 Hello 123", at: CGPoint(x: 20, y: 70), in: context)
        let handler = VNImageRequestHandler(cgImage: try XCTUnwrap(context.makeImage()), options: [:])
        var attempts = 0
        let observations = try LocalVisionOCR.performTextRecognition(languagePreference: "zh-Hans") { request in
            attempts += 1
            XCTAssertEqual(request.recognitionLevel, .accurate)
            XCTAssertEqual(request.recognitionLanguages, ["zh-Hans", "en-US"])
            if attempts == 1 { throw NSError(domain: "OCRTest", code: 1) }
            try handler.perform([request])
        }
        XCTAssertEqual(attempts, 2)
        let text = observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        XCTAssertTrue(text.contains("截图识字"), text)
        XCTAssertTrue(text.contains("Hello 123"), text)
    }

    func testAccurateFailuresDoNotSilentlyDiscardUnsupportedLanguages() {
        for language in ["auto", "", "zh-Hans", "zh-Hant", "ja-JP", "ko-KR", "invalid-language"] {
            var attempts = 0
            let failure = NSError(domain: "OCRTest", code: 42)
            XCTAssertThrowsError(try LocalVisionOCR.performTextRecognition(languagePreference: language) { request in
                attempts += 1
                XCTAssertEqual(request.recognitionLevel, .accurate, language)
                throw failure
            }) { error in
                let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
                XCTAssertEqual(underlying?.domain, failure.domain)
                XCTAssertEqual(underlying?.code, failure.code)
            }
            XCTAssertEqual(attempts, 2, language)
        }
    }

    func testFastFallbackStillRecognizesExplicitEnglish() throws {
        let context = try makeContext(width: 800, height: 200)
        draw("Hello 123", at: CGPoint(x: 20, y: 70), in: context)
        let handler = VNImageRequestHandler(cgImage: try XCTUnwrap(context.makeImage()), options: [:])
        var attempts = 0
        let observations = try LocalVisionOCR.performTextRecognition(languagePreference: "en-US") { request in
            attempts += 1
            XCTAssertTrue(request.recognitionLanguages.allSatisfy { $0 == "en-US" })
            if attempts < 3 { throw NSError(domain: "OCRTest", code: attempts) }
            XCTAssertEqual(request.recognitionLevel, .fast)
            try handler.perform([request])
        }
        XCTAssertEqual(attempts, 3)
        XCTAssertTrue(observations.contains { $0.topCandidates(1).first?.string == "Hello 123" })
    }

    func testFastFallbackPropagatesRecognitionFailure() {
        var attempts = 0
        XCTAssertThrowsError(try LocalVisionOCR.performTextRecognition(languagePreference: "en-US") { _ in
            attempts += 1
            throw NSError(domain: "OCRTest", code: attempts)
        }) { error in
            XCTAssertEqual((error as NSError).domain, "OCRTest")
            XCTAssertEqual((error as NSError).code, 3)
        }
        XCTAssertEqual(attempts, 3)
    }

    func testCancelledOCRDoesNotTryAnotherRecognitionEngine() {
        for stage in 1...2 {
            var attempts = 0
            XCTAssertThrowsError(try LocalVisionOCR.performTextRecognition(languagePreference: "en-US") { _ in
                attempts += 1
                if attempts < stage { throw NSError(domain: "OCRTest", code: attempts) }
                throw CancellationError()
            }) { error in
                XCTAssertTrue(error is CancellationError)
            }
            XCTAssertEqual(attempts, stage)
        }
    }

    func testDarkTerminalScreenshotRecognizesChineseAndCommands() throws {
        let context = try makeContext(width: 1100, height: 220)
        context.setFillColor(CGColor(srgbRed: 0.13, green: 0.15, blue: 0.19, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        let lines = [
            "可以选择服务器作为中转，这是开放的端口：22,80,443",
            "已确认 HTTP 验证被外部连接超时阻断",
            "python3 -m venv /tmp/example/certbot-env"
        ]
        for (index, text) in lines.enumerated() {
            draw(text, at: CGPoint(x: 20, y: 20 + index * 60), in: context,
                 fontSize: 28, color: CGColor(gray: 0.9, alpha: 1))
        }
        for language in ["auto", "zh-Hans"] {
            let result = try LocalVisionOCR.recognizeDetailed(
                cgImage: XCTUnwrap(context.makeImage()), languagePreference: language, detectBarcodes: false
            )
            XCTAssertTrue(result.rawText.contains("可以选择服务器作为中转"), result.rawText)
            XCTAssertTrue(result.rawText.contains("验证被外部连接超时阻断"), result.rawText)
            XCTAssertTrue(result.rawText.contains(lines[2]), result.rawText)
        }
    }

    func testRecognitionTilesBoundWorkAndCoverImageWithOverlap() {
        for (width, height) in [(800, 200), (4096, 4096), (680, 20_000), (100_000, 40), (8200, 8200)] {
            let tiles = LocalVisionOCR.recognitionTiles(width: width, height: height)
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            XCTAssertEqual(tiles.first?.origin, .zero)
            XCTAssertEqual(tiles.last?.maxX, bounds.maxX)
            XCTAssertEqual(tiles.last?.maxY, bounds.maxY)
            for tile in tiles {
                XCTAssertTrue(bounds.contains(tile))
                XCTAssertLessThanOrEqual(tile.width, tiles.count == 1 ? 4096 : 2048)
                XCTAssertLessThanOrEqual(tile.height, tiles.count == 1 ? 4096 : 2048)
            }
            let firstRow = tiles.filter { $0.minY == 0 }
            for (previous, next) in zip(firstRow, firstRow.dropFirst()) {
                XCTAssertGreaterThanOrEqual(previous.maxX - next.minX, 256)
            }
            let firstColumn = tiles.filter { $0.minX == 0 }
            for (previous, next) in zip(firstColumn, firstColumn.dropFirst()) {
                XCTAssertGreaterThanOrEqual(previous.maxY - next.minY, 256)
            }
            if width == height || (width == 800 && height == 200) {
                if width <= 4096 { XCTAssertEqual(tiles.count, 1) }
            }
        }
    }

    func testKoreanSeamsKeepWordBoundariesAndBothUniqueEnds() throws {
        typealias Line = LocalVisionOCR.RecognizedLine
        let tiles = [CGRect(x: 0, y: 0, width: 100, height: 200), CGRect(x: 60, y: 0, width: 100, height: 200)]
        let left = Line(text: "한국 사람", bounds: CGRect(x: 20, y: 15, width: 70, height: 12), confidence: 0.5, tileIndex: 0)
        let right = Line(text: "사람 hello", bounds: CGRect(x: 64, y: 15, width: 74, height: 12), confidence: 1, tileIndex: 1)
        var comparisons = 0
        let interior = (0..<100).map { i in Line(text: "한글", bounds: CGRect(x: 0,y: i,width: 20,height: 2), confidence: 1, tileIndex: 0) }
        let merged = try LocalVisionOCR.mergeTileLines([left, right] + interior, tiles: tiles, compared: { comparisons += 1 })
        XCTAssertEqual(comparisons, 1)
        XCTAssertTrue(merged.contains { $0.words == ["한국 사람 hello"] })
        XCTAssertEqual(OCRLinesJoiner.mergeWrappedParagraphs("한국 사람"), "한국 사람")
        var singles = 0
        _ = try LocalVisionOCR.mergeTileLines([left] + interior, tiles: [tiles[0]], compared: { singles += 1 })
        XCTAssertEqual(singles, 0)
        let bounds = CGRect(x: 50, y: 0, width: 40, height: 10)
        let whole = LocalVisionOCR.line("한국 사람", bounds: bounds, confidence: 1, tile: 0) { _ in bounds }
        XCTAssertEqual(whole.text, "한국 사람")
        XCTAssertTrue(whole.fragments.isEmpty, "Identical boxes of different words cannot establish word boundaries")
        var count = 0
        let partial = LocalVisionOCR.line("one two three", bounds: bounds, confidence: 1, tile: 0) { _ in
            count += 1
            return count == 2 ? nil : bounds.offsetBy(dx: CGFloat(count * 8), dy: 0)
        }
        XCTAssertEqual(partial.text, "one two three")
        XCTAssertTrue(partial.fragments.isEmpty)
    }

    func testMergeTileLinesDeduplicatesPositionsNotRepeatedText() throws {
        let lines = [
            LocalVisionOCR.RecognizedLine(text: "Hello", bounds: CGRect(x: 10, y: 1790, width: 90, height: 30), confidence: 0.9, tileIndex: 0),
            LocalVisionOCR.RecognizedLine(text: "Helo", bounds: CGRect(x: 11, y: 1792, width: 88, height: 29), confidence: 0.7, tileIndex: 1),
            LocalVisionOCR.RecognizedLine(text: "Hello", bounds: CGRect(x: 10, y: 1850, width: 90, height: 30), confidence: 0.9, tileIndex: 1),
            LocalVisionOCR.RecognizedLine(text: "World", bounds: CGRect(x: 150, y: 1790, width: 90, height: 30), confidence: 0.9, tileIndex: 1)
        ]
        let merged = try LocalVisionOCR.mergeTileLines(lines, tiles: LocalVisionOCR.recognitionTiles(width: 1000, height: 5000))
        XCTAssertEqual(merged.count, 3)
        XCTAssertEqual(merged.filter { $0.words == ["Hello"] }.count, 2)
        XCTAssertFalse(merged.contains { $0.words == ["Helo"] })
        XCTAssertTrue(merged.contains { $0.words == ["World"] })
    }

    func testAutomaticRecognitionWithChineseEnglishAndQRCode() throws {
        let context = try makeContext(width: 800, height: 200)
        draw("截图识字 Hello 123", at: CGPoint(x: 20, y: 70), in: context)
        let payload = "https://example.com/ocr-test"
        let filter = try XCTUnwrap(CIFilter(name: "CIQRCodeGenerator"))
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        let qr = try XCTUnwrap(filter.outputImage)
        let qrImage = try XCTUnwrap(CIContext().createCGImage(qr, from: qr.extent))
        context.interpolationQuality = .none
        context.draw(qrImage, in: CGRect(x: 600, y: 20, width: 160, height: 160))

        let result = try LocalVisionOCR.recognizeDetailed(cgImage: XCTUnwrap(context.makeImage()))
        XCTAssertTrue(result.rawText.contains("截图识字"), result.rawText)
        XCTAssertTrue(result.rawText.contains("Hello 123"), result.rawText)
        XCTAssertEqual(result.barcodes, [payload])
    }

    func testTinyImagesReturnEmptyInsteadOfVisionInvalidImageError() throws {
        for (width, height) in [(1, 1), (1, 1000), (1000, 1), (2, 2)] {
            let context = try makeContext(width: width, height: height)
            for detectBarcodes in [false, true] {
                let result = try LocalVisionOCR.recognizeDetailed(
                    cgImage: XCTUnwrap(context.makeImage()), detectBarcodes: detectBarcodes
                )
                XCTAssertTrue(result.isEmpty, "\(width)x\(height)")
            }
        }
    }

    func testVeryWideImageDoesNotCollapseToTwoPixelsInsideVision() throws {
        // Vision downsizes the old single request to 4032 x 2 and throws Code=13.
        let context = try makeContext(width: 100_000, height: 40)
        draw("Hello 123", at: CGPoint(x: 20, y: 2), in: context, fontSize: 30)
        draw("World 456", at: CGPoint(x: 99_700, y: 2), in: context, fontSize: 30)
        let result = try LocalVisionOCR.recognizeDetailed(
            cgImage: XCTUnwrap(context.makeImage()), detectBarcodes: false
        )
        XCTAssertTrue(result.rawText.contains("Hello 123"), result.rawText)
        XCTAssertTrue(result.rawText.contains("World 456"), result.rawText)
    }

    func testLongScreenshotPreservesOrderAndRepeatedLinesAcrossTileSeams() throws {
        let context = try makeContext(width: 680, height: 20_000)
        // Include a line at an overlap boundary, and identical lines at different positions.
        let lines: [(CGFloat, String)] = [
            (40, "First 123"),
            (1900, "Boundary 456"),
            (3680, "Repeated 789"),
            (7250, "Repeated 789"),
            (19_800, "Last 321")
        ]
        for (top, text) in lines {
            draw(text, at: CGPoint(x: 24, y: top), in: context)
        }
        let result = try LocalVisionOCR.recognizeDetailed(
            cgImage: XCTUnwrap(context.makeImage()), detectBarcodes: false
        )
        XCTAssertEqual(
            result.rawText.components(separatedBy: .newlines).filter { !$0.isEmpty },
            lines.map(\.1)
        )
    }

    func testWideTextLineAcrossHorizontalTilesDoesNotLoseOrRepeatWords() throws {
        let context = try makeContext(width: 5000, height: 200)
        let text = "The quick brown fox jumps over the lazy dog 12345"
        draw(text, at: CGPoint(x: 1550, y: 70), in: context)
        let result = try LocalVisionOCR.recognizeDetailed(
            cgImage: XCTUnwrap(context.makeImage()), languagePreference: "en-US", detectBarcodes: false
        )
        XCTAssertEqual(result.rawText, text)
    }

    private func makeContext(width: Int, height: Int) throws -> CGContext {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context
    }

    private func draw(_ text: String, at point: CGPoint, in context: CGContext, fontSize: CGFloat = 36,
                      color: CGColor = CGColor(gray: 0, alpha: 1)) {
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: text,
            attributes: [
                .font: CTFontCreateWithName("PingFangSC-Regular" as CFString, fontSize, nil),
                .foregroundColor: color
            ]
        ))
        context.textPosition = CGPoint(x: point.x, y: CGFloat(context.height) - point.y - fontSize)
        CTLineDraw(line, context)
    }
}
