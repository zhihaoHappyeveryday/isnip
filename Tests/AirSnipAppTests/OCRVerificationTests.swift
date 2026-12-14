import AirSnipCore
import Vision
import XCTest
@testable import AirSnipApp

final class OCRVerificationTests: XCTestCase {
    @MainActor
    func testOnlySuspectedErrorsOrManualRepeatOfTheSameEmptySessionSpendOneProbe() async throws {
        let profile = OCRProfile(language: "auto", detectBarcodes: true)
        var calls = 0
        var response: Result<OCRProbeResult, Error> = .success(.missingAnchors)
        let unknown = OCRVolume(available: nil, important: nil)
        let verification = OCRVerification(capacity: { unknown }) { requested in
            XCTAssertEqual(requested, profile)
            calls += 1
            return try response.get()
        }
        let id = UUID()
        let blank = OCRRecognitionResult(rawText: "", paragraphText: "")
        func check(_ outcome: Result<OCRRecognitionResult, Error>, _ expected: OCRVerification.Decision,
                   retry: Bool = false, result: UUID? = nil, language: String = "auto") async throws {
            let attempt = OCRAttempt(resultID: result ?? id, profile: .init(language: language, detectBarcodes: true), manual: retry)
            let decision = try await verification.assess(outcome, attempt: attempt)
            XCTAssertEqual(decision, expected)
        }
        try await check(.success(blank), .present)
        try await check(.success(blank), .present)
        try await check(.success(blank), .present, retry: true, result: UUID())
        try await check(.success(blank), .present, retry: true, language: "ja-JP")
        try await check(.success(.init(rawText: "", paragraphText: "", barcodes: ["QR"])), .present, retry: true)
        try await check(.success(blank), .present, retry: true)
        XCTAssertEqual(calls, 0)
        try await check(.success(blank), .rescue(unknown), retry: true)
        XCTAssertEqual(calls, 1)

        let image = NSError(domain: VNErrorDomain, code: 13)
        try await check(.failure(image), .present)
        try await check(.failure(POSIXError(.EPERM)), .present)
        XCTAssertEqual(calls, 1)
        let engine = NSError(domain: "TextRecognition.CRImageReaderError", code: 9)
        for answer in [OCRProbeResult.healthy, .inconclusive] {
            response = .success(answer)
            try await check(.failure(engine), .present)
        }
        response = .failure(image)
        try await check(.failure(engine), .present)
        response = .failure(engine)
        try await check(.failure(engine), .rescue(unknown))
        XCTAssertEqual(calls, 5)
        do {
            try await check(.failure(CancellationError()), .present)
            XCTFail()
        } catch is CancellationError {}
        XCTAssertEqual(calls, 5)
    }
}
