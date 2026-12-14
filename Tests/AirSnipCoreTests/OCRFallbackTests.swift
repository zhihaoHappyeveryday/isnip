import CoreML
import Vision
import XCTest
@testable import AirSnipCore

final class OCRFallbackTests: XCTestCase {
    func testMissingCPUAtOneStageNeverRunsAnUnpinnedTier() throws {
        let devices = MLComputeDevice.allComputeDevices
        let cpu = try XCTUnwrap(devices.first { if case .cpu = $0 { true } else { false } })
        let main = VNComputeStage(rawValue: "Main")
        let post = VNComputeStage(rawValue: "Post")
        var executions = 0
        let engine = NSError(domain: "TextRecognition.CRImageReaderError", code: 9)
        XCTAssertThrowsError(try LocalVisionOCR.performTextRecognition(languagePreference: "en-US",
            capabilities: .init(devices: { _ in [main: [cpu], post: []] })) { _ in
            executions += 1
            throw engine
        }) { error in
            let issues = OCRIssue.history(of: error)
            XCTAssertEqual(issues.map(\.tier), [.accurate, .cpuAccurate, .cpuFast])
            XCTAssertEqual(issues.map(\.stage), [.execution, .unsupportedCPU("Post"), .unsupportedCPU("Post")])
            XCTAssertEqual(issues.first?.causes.first?.code, 9)
        }
        XCTAssertEqual(executions, 1)
    }
}

extension OCRFallbackTests {
    func testOnlyExecutionEvidenceSurvivesEveryTierAndNestedError() throws {
        final class Cycle: NSError, @unchecked Sendable {
            override var userInfo: [String: Any] { [NSUnderlyingErrorKey: self] }
        }
        for code in [1, 9] {
            let cr = NSError(domain: "TextRecognition.CRImageReaderError", code: code)
            let wrapped = NSError(domain: "iSnip.OCR", code: 1, userInfo: [
                NSUnderlyingErrorKey: cr, NSMultipleUnderlyingErrorsKey: [cr, Cycle(domain: "Loop", code: 7)]
            ])
            var attempts = 0
            XCTAssertThrowsError(try LocalVisionOCR.performTextRecognition(languagePreference: "auto",
                capabilities: .init(languages: { _ in ["en-US"] })) { request in
                attempts += 1
                XCTAssertEqual(request.recognitionLanguages, ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"])
                XCTAssertTrue(request.usesLanguageCorrection)
                XCTAssertFalse(request.automaticallyDetectsLanguage)
                throw attempts == 1 ? wrapped : NSError(domain: "Other", code: 13)
            }) { error in
                let issues = OCRIssue.history(of: error)
                XCTAssertEqual(issues.flatMap(\.causes).map(\.code), [1, code, 7, 13])
                XCTAssertEqual(issues.last?.stage, .missingLanguage)
                XCTAssertEqual(OCRIssue.classify(error), .suspected)
            }
            XCTAssertEqual(OCRIssue.classify(cr), .suspected)
            XCTAssertEqual(attempts, 2)
        }
        for error in [NSError(domain: "Other", code: 1), NSError(domain: "Other", code: 9),
                      NSError(domain: "Other", code: 28, userInfo: [NSLocalizedDescriptionKey: "E5RT"]),
                      POSIXError(.EACCES) as NSError, CocoaError(.fileReadNoPermission) as NSError] {
            XCTAssertEqual(OCRIssue.classify(error), .other)
        }
        XCTAssertEqual(OCRIssue.classify(NSError(domain: VNErrorDomain, code: 13)), .image)
        XCTAssertEqual(OCRIssue.classify(NSError(domain: VNErrorDomain, code: VNErrorCode.invalidModel.rawValue)), .suspected)
        var calls = 0
        XCTAssertThrowsError(try LocalVisionOCR.performTextRecognition(languagePreference: "en-US") { _ in
            calls += 1
            throw NSError(domain: VNErrorDomain, code: VNErrorCode.requestCancelled.rawValue)
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(calls, 1)
    }
}

extension OCRFallbackTests {
    func testOptionalBarcodesKeepExecutionAndDeviceFailuresSeparateFromText() throws {
        let engine = NSError(domain: "TextRecognition.CRImageReaderError", code: 1)
        let query = NSError(domain: "Capabilities", code: 9)
        var issues: [OCRIssue] = []
        let result = try LocalVisionOCR.performBarcodeRecognition(capabilities: .init(devices: { _ in throw query }),
            record: { issues.append($0) }) { _ in throw engine }
        XCTAssertTrue(result.isEmpty)
        XCTAssertEqual(issues.map(\.stage), [.execution, .deviceQuery])
        XCTAssertEqual(issues.flatMap(\.causes).map(\.code), [1, 9])
        XCTAssertEqual(OCRIssue.classify(OCRIssue.attaching(issues, to: query)), .other)
    }

    func testCPUAndFastFailClosedWithoutChangingTheRequestedLanguagesOrRevision() throws {
        let configuration = OCRProfile(language: "", detectBarcodes: true)
        XCTAssertEqual(configuration.language, "auto")
        XCTAssertNotEqual(configuration, OCRProfile(language: "auto", detectBarcodes: false))
        let tags = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]
        let failure = NSError(domain: "TextRecognition.CRImageReaderError", code: 1)
        var cpuFailures = 0
        for missing in tags + ["all but English"] {
            var first: VNRecognizeTextRequest?
            XCTAssertThrowsError(try LocalVisionOCR.performTextRecognition(languagePreference: configuration.language,
                capabilities: .init(languages: { request in
                    XCTAssertEqual(request.recognitionLevel, .fast)
                    XCTAssertEqual(request.revision, first?.revision)
                    return missing == "all but English" ? ["en-US"] : tags.filter { $0 != missing }
                })) { request in
                XCTAssertEqual(request.recognitionLevel, .accurate)
                XCTAssertEqual(request.recognitionLanguages, tags)
                if let first {
                    XCTAssertFalse(request === first)
                    XCTAssertEqual(request.revision, first.revision)
                    cpuFailures += 1
                } else { first = request }
                throw failure
            }) { XCTAssertEqual(OCRIssue.classify($0), .suspected) }
        }
        XCTAssertEqual(cpuFailures, 6)
        for tag in tags where tag != "en-US" {
            var executions = 0
            XCTAssertThrowsError(try LocalVisionOCR.performTextRecognition(languagePreference: tag,
                capabilities: .init(devices: { _ in [:] }, languages: { _ in throw failure })) { request in
                XCTAssertEqual(request.recognitionLanguages, [tag, "en-US"])
                executions += 1
                throw NSError(domain: "Revision2Replay", code: 1)
            }) { error in
                XCTAssertEqual(OCRIssue.history(of: error).map(\.stage), [.execution, .noStages, .languageQuery])
                XCTAssertEqual(OCRIssue.classify(error), .other)
            }
            XCTAssertEqual(executions, 1)
        }
        for failAssignment in [false, true] {
            let capabilities = OCRCapabilities(assign: { _, _, _ in if failAssignment { throw failure } })
            XCTAssertThrowsError(try LocalVisionOCR.performTextRecognition(languagePreference: "en-US",
                capabilities: capabilities) { request in
                XCTAssertEqual(request.recognitionLanguages, ["en-US", "en-US"])
                throw failure
            }) { error in
                for issue in OCRIssue.history(of: error).dropFirst() {
                    guard case .assignment = issue.stage else { return XCTFail() }
                    XCTAssertEqual(issue.causes.count, failAssignment ? 1 : 0)
                }
            }
        }
    }
}

extension OCRFallbackTests {
    func testFallbackHistoryDoesNotChangeTheDeliveredResult() {
        let reference = OCRRecognitionResult(rawText: "a\nb", paragraphText: "a b", barcodes: ["QR"])
        var recovered = reference
        recovered.issues = [OCRIssue(.accurate, .execution, POSIXError(.EIO))]
        XCTAssertEqual(recovered, reference)
        recovered.barcodes = []
        XCTAssertNotEqual(recovered, reference)
    }

    func testFirstFailingTileIsVerifiedBeforeAnySerialRestart() throws {
        let cr = NSError(domain: "TextRecognition.CRImageReaderError", code: 1)
        let prior = OCRIssue(.concurrent, .execution, cr)
        var order: [Int] = []
        XCTAssertThrowsError(try LocalVisionOCR.serialTiles(count: 44, preceding: [prior], retryFirst: 22) { index in
            order.append(index)
            if index == 22 { throw cr }
            return .init(barcodes: ["partial"])
        }) { error in
            XCTAssertEqual(OCRIssue.history(of: error), [prior, OCRIssue(.accurate, .execution, cr)])
        }
        XCTAssertEqual(order, [22])

        order.removeAll()
        let tiles = try LocalVisionOCR.serialTiles(count: 4, preceding: [prior], retryFirst: 2) { index in
            order.append(index)
            return .init(barcodes: [String(index)])
        }
        XCTAssertEqual(order, [2, 0, 1, 3])
        XCTAssertEqual(tiles.flatMap(\.barcodes), ["0", "1", "2", "3"])
    }

    func testFailureOnALaterTileKeepsEarlierWriteFailuresAndConcurrentOrigin() {
        let cr = NSError(domain: "TextRecognition.CRImageReaderError", code: 9)
        let prior = OCRIssue(.concurrent, .execution, cr)
        let full = OCRIssue(.accurate, .execution, POSIXError(.ENOSPC))
        XCTAssertThrowsError(try LocalVisionOCR.serialTiles(count: 2, preceding: [prior]) { index in
            if index == 0 { return .init(issues: [full]) }
            throw cr
        }) { error in
            XCTAssertEqual(OCRIssue.history(of: error), [prior, full, OCRIssue(.accurate, .execution, cr)])
        }
    }

    func testConcurrentFirstAttemptUsesTheDefaultAccurateDevice() throws {
        let capabilities = OCRCapabilities(devices: { _ in
            XCTFail("The first parallel pass must not require CPU support")
            return [:]
        })
        var executions = 0
        _ = try LocalVisionOCR.performTextRecognition(languagePreference: "auto", allowFallback: false,
            capabilities: capabilities) { request in
            XCTAssertEqual(request.recognitionLevel, .accurate)
            executions += 1
        }
        XCTAssertEqual(executions, 1)
    }

    func testConcurrentFailureDoesNotLoseItsOriginOrSelectAnOlderRevision() {
        // The four recorded Revision 2 failures have the same CR cause, not a reason to try Revision 2.
        for _ in 0..<4 {
            let observed = NSError(domain: "TextRecognition.CRImageReaderError", code: 1)
            XCTAssertThrowsError(try LocalVisionOCR.performTextRecognition(languagePreference: "auto", allowFallback: false) { request in
                XCTAssertEqual(request.revision, VNRecognizeTextRequest.defaultRevision)
                throw observed
            }) { error in
                XCTAssertEqual(OCRIssue.history(of: error).map(\.tier), [.concurrent])
                XCTAssertEqual(OCRIssue.classify(error), .suspected)
            }
        }
    }
}
