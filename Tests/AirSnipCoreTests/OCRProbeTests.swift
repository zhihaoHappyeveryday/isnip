import XCTest
@testable import AirSnipCore

final class OCRProbeTests: XCTestCase {
    func testAccurateVisionReadsBothAnchorsForEveryProfile() async throws {
        for option in OcrConfig.supportedOptions {
            let profile = OCRProfile(language: option.tag, detectBarcodes: true)
            let result = try await LocalVisionOCR.probe(profile)
            XCTAssertEqual(result, .healthy, option.tag)
        }
        let unknown = try await LocalVisionOCR.probe(OCRProfile(language: "unknown", detectBarcodes: false))
        XCTAssertEqual(unknown, .inconclusive)
    }

    func testProbeLanguageErrorsKeepTheirStageWithoutBecomingExecutionEvidence() throws {
        let profile = OCRProfile(language: "ja-JP", detectBarcodes: false)
        let missing = OCRCapabilities(languages: { _ in ["en-US"] })
        XCTAssertNil(try LocalVisionOCR.probeRequest(profile, capabilities: missing))
        for error in [POSIXError(.ENOSPC) as NSError, NSError(domain: "TextRecognition.CRImageReaderError", code: 9)] {
            let capabilities = OCRCapabilities(languages: { _ in throw error })
            XCTAssertThrowsError(try LocalVisionOCR.probeRequest(profile, capabilities: capabilities)) { failure in
                XCTAssertEqual(OCRIssue.history(of: failure), [OCRIssue(.accurate, .languageQuery, error)])
                XCTAssertEqual(OCRIssue.classify(failure), .other)
            }
        }
        let cancelled = OCRCapabilities(languages: { _ in throw CancellationError() })
        XCTAssertThrowsError(try LocalVisionOCR.probeRequest(profile, capabilities: cancelled)) { XCTAssertTrue($0 is CancellationError) }
    }

    func testNumbersOrOneMissingAnchorDoNotConfirmHealth() throws {
        let fixture = try XCTUnwrap(OCRProbeFixture(language: "auto"))
        XCTAssertTrue(fixture.matches("截圖 識字 ISNIP\nOCR"))
        for value in ["", "123", "截图识字", "iSnip OCR", "截图识字 OCR 123"] {
            XCTAssertFalse(fixture.matches(value))
        }
        XCTAssertFalse(try XCTUnwrap(OCRProbeFixture(language: "ja-JP")).matches("截图识字 iSnip OCR"))
        XCTAssertFalse(try XCTUnwrap(OCRProbeFixture(language: "ko-KR")).matches("123 iSnip OCR"))
    }
}
