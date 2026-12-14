import AirSnipCore
import Foundation

struct OCRAttempt {
    let id = UUID()
    let diagnostics = OCRDiagnostics()
    let resultID: UUID
    let profile: OCRProfile
    let manual: Bool
}

@MainActor
final class OCRVerification {
    enum Decision: Equatable { case present, rescue(OCRVolume), outOfSpace(OCRVolume) }

    private var lastEmpty: OCRAttempt?
    let capacity: () async -> OCRVolume
    private let probe: (OCRProfile) async throws -> OCRProbeResult

    init(capacity: @escaping () async -> OCRVolume = OCRVolume.current,
         probe: @escaping (OCRProfile) async throws -> OCRProbeResult = LocalVisionOCR.probe) {
        self.capacity = capacity
        self.probe = probe
    }

    private func stopDecision(for error: Error) async throws -> Decision? {
        let kind = OCRIssue.classify(error)
        if kind == .cancelled { throw CancellationError() }
        if OCRVolume.writeFailed(error) { return .outOfSpace(await capacity()) }
        return kind == .suspected ? nil : .present
    }

    /// A retry belongs to a result session, never to a pixel hash or a file name.
    func assess(_ outcome: Result<OCRRecognitionResult, Error>, attempt: OCRAttempt,
                suspected: () throws -> Void = {}) async throws -> Decision {
        try Task.checkCancellation()
        let previous = lastEmpty
        lastEmpty = nil
        switch outcome {
        case .success(let result):
            guard result.isEmpty else { return .present }
            lastEmpty = attempt
            guard attempt.manual, previous?.resultID == attempt.resultID,
                  previous?.profile == attempt.profile else { return .present }
        case .failure(let error):
            if let decision = try await stopDecision(for: error) { return decision }
        }

        try suspected()
        let start = DispatchTime.now().uptimeNanoseconds
        let diagnostics = attempt.diagnostics
        do {
            let answer = try await probe(attempt.profile)
            diagnostics.probeMS = OCRDiagnostics.elapsed(start)
            switch answer {
            case .healthy: diagnostics.probe = .passed
            case .missingAnchors: diagnostics.probe = .missing
            case .inconclusive: diagnostics.probe = .inconclusive
            }
            try Task.checkCancellation()
            guard answer == .missingAnchors else { return .present }
        } catch {
            diagnostics.probeMS = OCRDiagnostics.elapsed(start)
            diagnostics.probe = .failed
            diagnostics.probeIssues = OCRIssue.history(of: error).prefix(6).map(OCRDiagnosticIssue.init)
            try Task.checkCancellation()
            if let decision = try await stopDecision(for: error) { return decision }
        }
        lastEmpty = nil
        return .rescue(await capacity())
    }
}
