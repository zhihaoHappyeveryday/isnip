@testable import AirSnipCore
import AppKit
import Vision
import XCTest
@testable import AirSnipApp

@MainActor
final class OCRDiagnosticsTests: XCTestCase {
    func testOnlyAnExplicitCurrentActionCanCopyTheSameAllowlistAsTheLog() async throws {
        _ = NSApplication.shared
        let secret = "PRIVATE-60423"
        let url = "https://example.invalid/Users/\(secret)"
        let dynamic = NSError(domain: url, code: 123, userInfo: [NSLocalizedDescriptionKey: secret])
        let cr = NSError(domain: "TextRecognition.CRImageReaderError", code: 9,
                         userInfo: [NSMultipleUnderlyingErrorsKey: [dynamic, POSIXError(.ENOSPC) as NSError]])
        let error = NSError(domain: "iSnip.OCR", code: 1, userInfo: [NSUnderlyingErrorKey: cr, "clipboard": secret])
        var logs: [String] = [], writes: [String] = []
        var reads = 0
        let verification = OCRVerification(capacity: {
            reads += 1
            return .init(available: nil, important: nil)
        }, probe: { _ in XCTFail(); return .missingAnchors })
        let recovery = OCRRecovery(verification: verification, scan: { _ in [secret] }) { _, _ in
            XCTFail()
            throw OCRWorkerError.transport
        }
        recovery.log = { logs.append($0) }
        let manager = OCRBubbleManager(recognizeImage: { _, _, _ in throw error },
                                        writeText: { writes.append($0); return true }, recovery: recovery)
        defer { manager.dismiss() }
        var config = AirSnipConfig()
        config.ocr.autoCopy = false
        config.showCompletionToast = false
        let pixels = Array(secret.utf8) + Array(repeating: UInt8(255), count: 64 - secret.utf8.count)
        let image = try XCTUnwrap(PixelBufferRGBA(width: 4, height: 4, rgba: pixels).makeCGImage())
        manager.recognizeAndPresent(rawSelectionImage: image, anchorScreenPoint: nil, config: config)
        try await waitForEditRecognition(manager)
        let action = try XCTUnwrap(manager.feedbackID)
        XCTAssertTrue(writes.isEmpty)
        XCTAssertEqual(manager.barcodes, [secret])
        manager.copyDiagnostics(for: action)
        manager.dismiss()
        manager.copyDiagnostics(for: action)
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes, logs)
        let summary = try XCTUnwrap(writes.first)
        for value in ["iSnip.OCR/1", "CR/9", "other", "POSIX/28", "outOfSpace", "unknown", "notStarted", "scan=hit"] {
            XCTAssertTrue(summary.contains(value), value)
        }
        XCTAssertFalse(summary.contains(secret))
        XCTAssertFalse(summary.contains("https:"))
        XCTAssertEqual(reads, 1)
    }
}

extension OCRDiagnosticsTests {
    func testDiagnosticBudgetsCannotHideAWriteFailureOrAnInvalidImageFromRecovery() throws {
        let padding = (0..<300).map { NSError(domain: "other", code: $0) }
        func wrapped(_ error: NSError) -> NSError {
            NSError(domain: "TextRecognition.CRImageReaderError", code: 9,
                    userInfo: [NSMultipleUnderlyingErrorsKey: padding + [error]])
        }
        XCTAssertTrue(OCRVolume.writeFailed(wrapped(POSIXError(.ENOSPC) as NSError)))
        XCTAssertTrue(OCRVolume.writeFailed(wrapped(CocoaError(.fileWriteOutOfSpace) as NSError)))
        XCTAssertEqual(OCRIssue.classify(wrapped(NSError(domain: VNErrorDomain, code: 13))), .image)
        XCTAssertEqual(OCRIssue.classify(wrapped(CocoaError(.userCancelled) as NSError)), .cancelled)
    }

    func testComputeStageIsAllowlistedAndPreservedAcrossTheWire() throws {
        let id = UUID()
        let error = POSIXError(.EIO)
        let issues = [
            OCRIssue(.cpuAccurate, .unsupportedCPU(VNComputeStage.main.rawValue), error),
            OCRIssue(.cpuFast, .assignment(VNComputeStage.postProcessing.rawValue), error),
            OCRIssue(.cpuBarcode, .assignment("PRIVATE_STAGE"), error)
        ]
        let frame = try OCRWire.response(id: id, payload: .recognitionFailed, milliseconds: 2, issues: issues)
        XCTAssertNil(frame.range(of: Data("PRIVATE_STAGE".utf8)))
        var report = OCRWorkerReport()
        XCTAssertThrowsError(try OCRWire.deliver(frame, id: id, exitStatus: 1, report: &report))
        XCTAssertEqual(report.issues.map(\.label), [
            "cpuAccurate.unsupportedCPU.main:POSIX/5", "cpuFast.assignment.postProcessing:POSIX/5",
            "cpuBarcode.assignment.other:POSIX/5"
        ])
    }

    func testCyclicAndOversizedErrorsAreBoundedBeforeMetadataEncoding() throws {
        final class Cycle: NSError, @unchecked Sendable {
            override var userInfo: [String: Any] { [NSUnderlyingErrorKey: self] }
        }
        let huge = Cycle(domain: String(repeating: "SECRET", count: 10000), code: 77)
        let children = (0..<300).map { NSError(domain: "SECRET\($0)", code: $0) }
        let error = NSError(domain: VNErrorDomain, code: 13,
                            userInfo: [NSUnderlyingErrorKey: huge, NSMultipleUnderlyingErrorsKey: children])
        let history = OCRIssue.history(of: error)
        XCTAssertLessThanOrEqual(OCRDiagnosticIssue(try XCTUnwrap(history.first)).causes.count, 6)
        let id = UUID()
        let frame = try OCRWire.response(id: id, payload: .recognitionFailed, milliseconds: 1,
                                         issues: Array(repeating: history, count: 1000).flatMap { $0 })
        XCTAssertLessThanOrEqual(frame.count, OCRWire.diagnosticLimit + 4)
        XCTAssertNil(frame.range(of: Data("SECRET".utf8)))
        var report = OCRWorkerReport()
        XCTAssertThrowsError(try OCRWire.deliver(frame, id: id, exitStatus: 1, report: &report))
        XCTAssertTrue(try XCTUnwrap(report.issues.first).label.hasPrefix("accurate.execution:VN/13>other"))
    }
}
