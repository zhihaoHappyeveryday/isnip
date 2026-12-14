import AirSnipCore
import XCTest
@testable import AirSnipApp

final class OCRStorageTests: XCTestCase {
    @MainActor
    func testVolumeIsAdvisoryAndOnlyExplicitWriteErrorsBlockRescue() async throws {
        let cr = NSError(domain: "TextRecognition.CRImageReaderError", code: 9)
        let success = OCRRecognitionResult(rawText: "hot", paragraphText: "hot")
        let blank = OCRRecognitionResult(rawText: "", paragraphText: "")
        var probes = 0, reads = 0
        var volume = OCRVolume(available: nil, important: nil)
        var answer = OCRProbeResult.missingAnchors
        let verification = OCRVerification(capacity: { reads += 1; return volume }) { _ in
            probes += 1
            return answer
        }
        let profile = OCRProfile(language: "auto", detectBarcodes: true)
        let request = OCRAttempt(resultID: UUID(), profile: profile, manual: false)
        func check(_ result: Result<OCRRecognitionResult, Error>, _ expected: OCRVerification.Decision, manual: Bool = false) async throws {
            let attempt = OCRAttempt(resultID: request.resultID, profile: profile, manual: manual)
            let decision = try await verification.assess(result, attempt: attempt)
            XCTAssertEqual(decision, expected)
        }
        try await check(.failure(cr), .rescue(volume))
        XCTAssertFalse(volume.isLow)
        let values = [50.0, 200, 500, 999, 1536, 37.9922, 38.1055, 33.0117, 14.4414, 0]
        for (index, mib) in values.enumerated() {
            volume = OCRVolume(available: Int64(mib * 1_048_576), important: 8_589_934_592)
            try await check(.success(success), .present)
            try await check(.success(blank), .present)
            answer = .healthy
            try await check(.success(blank), .present, manual: true)
            XCTAssertEqual(reads, index + 1)
            answer = .missingAnchors
            try await check(.failure(cr), .rescue(volume))
            XCTAssertEqual(reads, index + 2)
            XCTAssertEqual(volume.isLow, mib < 1024)
        }
        let before = probes
        for full in [POSIXError(.ENOSPC) as NSError, CocoaError(.fileWriteOutOfSpace) as NSError] {
            let nested = NSError(domain: "iSnip.OCR", code: 1, userInfo: [NSMultipleUnderlyingErrorsKey: [cr, full]])
            try await check(.failure(nested), .outOfSpace(volume))
        }
        XCTAssertEqual(probes, before)
        let bare = NSError(domain: "Unknown", code: 28, userInfo: [NSUnderlyingErrorKey: cr])
        try await check(.failure(bare), .rescue(volume))
        XCTAssertEqual(reads, values.count + 4)
    }
}

extension OCRStorageTests {
    func testStorageAdviceNeverCallsLowOrUnknownCapacityFullAndHasManualNavigation() {
        let unknown = OCRVolume(available: nil, important: nil)
        let low = OCRVolume(available: nil, important: 500)
        XCTAssertNil(unknown.advice(writeFailed: false))
        XCTAssertEqual(unknown.advice(writeFailed: true), .full)
        XCTAssertEqual(low.advice(writeFailed: false), .low)
        XCTAssertEqual(OCRStorageAdvice.low.message(in: .en),
                       "Storage is low and may affect text recognition. Free up space and retry.")
        XCTAssertNil(OCRStorageAdvice.openSettings(in: .en) { _ in true })
        XCTAssertEqual(OCRStorageAdvice.openSettings(in: .en) { url in
            XCTAssertEqual(url.absoluteString, "x-apple.systempreferences:com.apple.settings.Storage")
            return false
        }, "System Settings → General → Storage")
    }
}
