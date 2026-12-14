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
    enum Decision: Equatable { case present, rescue(OCRVolume), outOfSpace(OCRVolume) }

    private var lastEmpty: OCRAttempt?
    let capacity: () async -> OCRVolume
    private let probe: (OCRProfile) async throws -> OCRProbeResult

    init(capacity: @escaping () async -> OCRVolume = OCRVolume.current,
         probe: @escaping (OCRProfile) async throws -> OCRProbeResult = LocalVisionOCR.probe) {
        self.capacity = capacity
        self.probe = probe
    }

    /// A retry belongs to a result session, never to a pixel hash or a file name.
    func assess(_ outcome: Result<OCRRecognitionResult, Error>, attempt: OCRAttempt,
                suspected: () -> Void = {}) async throws -> Decision {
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
            if OCRVolume.writeFailed(error) { return .outOfSpace(await capacity()) }
            guard kind == .suspected else { return .present }
        }

        suspected()
        do {
            let answer = try await probe(attempt.profile)
            try Task.checkCancellation()
            guard answer == .missingAnchors else { return .present }
        } catch {
            try Task.checkCancellation()
            let kind = OCRIssue.classify(error)
            if kind == .cancelled { throw CancellationError() }
            if OCRVolume.writeFailed(error) { return .outOfSpace(await capacity()) }
            guard kind == .suspected else { return .present }
        }
        lastEmpty = nil
        return .rescue(await capacity())
    }
}
