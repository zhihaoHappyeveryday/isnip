import AirSnipCore
import Foundation

struct OCRAttempt {
    let id = UUID()
    let resultID: UUID
    let profile: OCRProfile
    let manual: Bool
}

@MainActor
final class OCRVerification {
    enum Decision { case present, rescue }

    private var lastEmpty: OCRAttempt?
    private let probe: (OCRProfile) async throws -> OCRProbeResult

    init(probe: @escaping (OCRProfile) async throws -> OCRProbeResult = LocalVisionOCR.probe) {
        self.probe = probe
    }

    /// A retry belongs to a result session, never to a pixel hash or a file name.
    func assess(_ outcome: Result<OCRRecognitionResult, Error>, attempt: OCRAttempt) async throws -> Decision {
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
            let kind = OCRIssue.classify(error)
            if kind == .cancelled { throw CancellationError() }
            guard kind == .suspected else { return .present }
        }

        do {
            let answer = try await probe(attempt.profile)
            try Task.checkCancellation()
            return answer == .missingAnchors ? .rescue : .present
        } catch {
            try Task.checkCancellation()
            let kind = OCRIssue.classify(error)
            if kind == .cancelled { throw CancellationError() }
            return kind == .suspected ? .rescue : .present
        }
    }
}
