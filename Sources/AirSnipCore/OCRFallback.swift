import CoreML
import Foundation
import Vision

/// Only recognition inputs belong in the routing key. The Vision revision is fixed by the OS.
package struct OCRProfile: Hashable, Sendable {
    package let language: String
    package let detectBarcodes: Bool

    package init(language: String, detectBarcodes: Bool) {
        self.language = language.isEmpty ? "auto" : language
        self.detectBarcodes = detectBarcodes
    }

    package var languages: [String] {
        language == "auto" ? ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"] : [language, "en-US"]
    }
}

/// Keep the reasons for skipped tiers separate from failures of requests that actually ran.
package struct OCRIssue: Equatable, Sendable {
    package enum Tier: Sendable { case concurrent, accurate, cpuAccurate, cpuFast, barcode, cpuBarcode }
    package enum Stage: Equatable, Sendable {
        case execution, deviceQuery, noStages, unsupportedCPU(String), assignment(String), languageQuery, missingLanguage
    }

    package struct Cause: Equatable, Sendable {
        package let domain: String
        package let code: Int
    }

    package let tier: Tier
    package let stage: Stage
    package let causes: [Cause]

    init(_ tier: Tier, _ stage: Stage, _ error: Error) {
        self.tier = tier
        self.stage = stage
        var pending = error is OCRCapabilities.Skip ? [] : [error as NSError]
        var seen = Set<ObjectIdentifier>()
        var chain: [Cause] = []
        while let failure = pending.popLast() {
            guard seen.insert(ObjectIdentifier(failure)).inserted else { continue }
            chain.append(Cause(domain: failure.domain, code: failure.code))
            let info = failure.userInfo
            if let many = info[NSMultipleUnderlyingErrorsKey] as? [NSError] { pending.append(contentsOf: many.reversed()) }
            if let one = info[NSUnderlyingErrorKey] as? NSError { pending.append(one) }
        }
        causes = chain
    }

    package enum Kind { case cancelled, image, suspected, other }

    package static func classify(_ error: Error) -> Kind {
        if error is CancellationError { return .cancelled }
        let issues = history(of: error)
        if issues.contains(where: \.cancelled) { return .cancelled }
        let text = issues.filter { $0.stage == .execution && $0.tier != .barcode && $0.tier != .cpuBarcode }.flatMap(\.causes)
        if text.contains(where: { $0.domain == VNErrorDomain && $0.code == VNErrorCode.invalidImage.rawValue }) {
            return .image
        }
        if text.contains(where: \.permissionDenied) { return .other }
        return text.contains(where: \.engineFailure) ? .suspected : .other
    }

    var cancelled: Bool {
        causes.contains {
            ($0.domain == VNErrorDomain && $0.code == VNErrorCode.requestCancelled.rawValue)
                || ($0.domain == NSCocoaErrorDomain && $0.code == NSUserCancelledError)
                || ($0.domain == MLModelErrorDomain && $0.code == MLModelError.predictionCancelled.rawValue)
        }
    }

    private static let historyKey = "iSnip.OCR.issues"

    package static func history(of error: Error) -> [Self] {
        (error as NSError).userInfo[historyKey] as? [Self] ?? [Self(.accurate, .execution, error)]
    }

    static func attaching(_ issues: [Self], to error: Error) -> NSError {
        let failure = error as NSError
        var info = failure.userInfo
        info[historyKey] = issues
        return NSError(domain: failure.domain, code: failure.code, userInfo: info)
    }
}

private extension OCRIssue.Cause {
    var permissionDenied: Bool {
        (domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(code))
            || (domain == NSCocoaErrorDomain && [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(code))
    }

    var engineFailure: Bool {
        if domain == "TextRecognition.CRImageReaderError" { return code == 1 || code == 9 }
        if domain == MLModelErrorDomain { return code == MLModelError.io.rawValue }
        guard domain == VNErrorDomain, let reason = VNErrorCode(rawValue: code) else { return false }
        #if canImport(Vision, _version: 10)
        if #available(macOS 27, *), reason == .resourceUnavailable || reason == .resourceCorrupted { return true }
        #endif
        switch reason {
        case .invalidModel, .internalError, .outOfMemory, .dataUnavailable, .timeout: return true
        default: return false
        }
    }
}

struct OCRCapabilities {
    enum Skip: Error { case unavailable }

    var devices: (VNRequest) throws -> [VNComputeStage: [MLComputeDevice]] = { try $0.supportedComputeStageDevices }
    var assign: (VNRequest, MLComputeDevice, VNComputeStage) throws -> Void = { $0.setComputeDevice($1, for: $2) }
    var languages: (VNRecognizeTextRequest) throws -> [String] = { try $0.supportedRecognitionLanguages() }

    func supportsAllLanguages(_ request: VNRecognizeTextRequest) throws -> Bool {
        let supported = try languages(request)
        return request.recognitionLanguages.allSatisfy(supported.contains)
    }

    func pinToCPU(_ request: VNRequest, stage: inout OCRIssue.Stage) throws {
        stage = .deviceQuery
        let supported = try devices(request)
        guard !supported.isEmpty else { stage = .noStages; throw Skip.unavailable }
        for key in supported.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let cpu = supported[key]?.first(where: { if case .cpu = $0 { true } else { false } }) else {
                stage = .unsupportedCPU(key.rawValue)
                throw Skip.unavailable
            }
            stage = .assignment(key.rawValue)
            try assign(request, cpu, key)
            guard case .cpu? = request.computeDevice(for: key) else { throw Skip.unavailable }
        }
    }
}

extension LocalVisionOCR {
    static func performBarcodeRecognition(
        allowFallback: Bool, capabilities: OCRCapabilities = .init(), record: (OCRIssue) -> Void,
        perform: (VNDetectBarcodesRequest) throws -> Void
    ) throws -> [VNBarcodeObservation] {
        for tier in [OCRIssue.Tier.barcode, .cpuBarcode] {
            let request = VNDetectBarcodesRequest()
            var stage = OCRIssue.Stage.execution
            do {
                if tier == .cpuBarcode { try capabilities.pinToCPU(request, stage: &stage) }
                stage = .execution
                try perform(request)
                return request.results ?? []
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let issue = OCRIssue(tier, stage, error)
                if issue.cancelled { throw CancellationError() }
                record(issue)
                if !allowFallback { throw OCRIssue.attaching([issue], to: error) }
            }
        }
        return []
    }

    static func performTextRecognition(
        languagePreference: String, allowFallback: Bool = true, checkpoint: () throws -> Void = Task.checkCancellation,
        capabilities: OCRCapabilities = .init(), record: (OCRIssue) -> Void = { _ in },
        perform: (VNRecognizeTextRequest) throws -> Void
    ) throws -> [VNRecognizedTextObservation] {
        let tiers: [OCRIssue.Tier] = allowFallback ? [.accurate, .cpuAccurate, .cpuFast] : [.concurrent]
        var issues: [OCRIssue] = []
        var lastError: Error?
        for tier in tiers {
            try checkpoint()
            let request = VNRecognizeTextRequest()
            configure(request, languagePreference: languagePreference)
            var stage = OCRIssue.Stage.execution
            do {
                if tier == .cpuFast {
                    request.recognitionLevel = .fast
                    stage = .languageQuery
                    guard try capabilities.supportsAllLanguages(request) else {
                        stage = .missingLanguage
                        throw OCRCapabilities.Skip.unavailable
                    }
                }
                if tier == .cpuAccurate || tier == .cpuFast { try capabilities.pinToCPU(request, stage: &stage) }
                try checkpoint()
                stage = .execution
                try perform(request)
                return request.results ?? []
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let issue = OCRIssue(tier, stage, error)
                if issue.cancelled { throw CancellationError() }
                issues.append(issue)
                record(issue)
                if !(error is OCRCapabilities.Skip) { lastError = error }
            }
        }
        if let lastError, issues.last?.stage == .execution {
            throw OCRIssue.attaching(issues, to: lastError)
        }
        var info: [String: Any] = [NSLocalizedDescriptionKey: L10n.tr(
            "高精度文字识别暂时不可用，无法使用备用识别引擎。请重试。",
            "Accurate text recognition and the fallback engine are unavailable. Please retry."
        )]
        info[NSUnderlyingErrorKey] = lastError
        throw OCRIssue.attaching(issues, to: NSError(domain: "iSnip.OCR", code: 1, userInfo: info))
    }
}
