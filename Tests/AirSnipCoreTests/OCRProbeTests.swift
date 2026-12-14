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
