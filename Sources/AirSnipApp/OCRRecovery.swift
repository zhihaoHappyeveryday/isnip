import AirSnipCore
import CoreGraphics
import Foundation

@MainActor
final class OCRRecovery {
    typealias MainRecognition = @MainActor (CGImage, String, Bool) async throws -> OCRRecognitionResult
    typealias Worker = @MainActor (CGImage, OCRAttempt) async throws -> OCRRecognitionResult

    enum Phase: Equatable {
        case healthy, suspected, rescuing(slow: Bool), unavailable
    }

    private enum Route: Equatable {
        case main, candidate(UUID), direct
    }

    struct Failure: Error {
        let reason: OCRWorkerError
        let volume: OCRVolume
        let count: Int
        let retryAfter: ContinuousClock.Instant
    }

    // Application-wide admission is separate from per-profile evidence.
    private static var active: Task<OCRRecognitionResult, Error>?
    var schedule: FeedbackScheduler = scheduleFeedback
    var now: () -> ContinuousClock.Instant = { .now }
    private var failures: [OCRProfile: Failure] = [:]
    private let verification: OCRVerification
    private let worker: Worker
    private var routes: [OCRProfile: Route] = [:]

    init(verification: OCRVerification, worker: @escaping Worker) {
        self.verification = verification
        self.worker = worker
    }

    func recognize(
        _ image: CGImage, attempt: OCRAttempt, main: MainRecognition,
        current: @escaping () -> Bool = { true }, progress: @escaping (Phase) -> Void = { _ in }
    ) async throws -> OCRRecognitionResult {
        func check() throws {
            try Task.checkCancellation()
            if !current() { throw CancellationError() }
        }
        func report(_ phase: Phase) throws {
            progress(phase)
            // A published phase can synchronously close or replace the result.
            try check()
        }
        try check()
        let profile = attempt.profile
        if !attempt.manual, let failure = failures[profile], now() < failure.retryAfter {
            try report(.unavailable)
            throw failure
        }
        let route = routes[profile] ?? .main
        var volume: OCRVolume?
        if route != .direct {
            let outcome: Result<OCRRecognitionResult, Error>
            do { outcome = .success(try await main(image, profile.language, profile.detectBarcodes)) }
            catch { outcome = .failure(error) }
            try check()
            let decision = try await verification.assess(outcome, attempt: attempt) { try report(.suspected) }
            try check()
            switch decision {
            case .present:
                try report(.healthy)
                routes[profile] = nil
                let result = try outcome.get()
                if result.hasText { failures[profile] = nil }
                return result
            case .outOfSpace(let snapshot):
                try report(.unavailable)
                throw fail(profile, reason: .outOfSpace, volume: snapshot)
            case .rescue(let snapshot):
                volume = snapshot
            }
        }

        let result: OCRRecognitionResult
        do {
            result = try await runWorker(image, attempt: attempt, current: current, progress: progress)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try check()
            let reason = OCRVolume.writeFailed(error) ? .outOfSpace : (error as? OCRWorkerError ?? .transport)
            let snapshot: OCRVolume
            if let volume { snapshot = volume } else { snapshot = await verification.capacity() }
            try check()
            try report(.unavailable)
            throw fail(profile, reason: reason, volume: snapshot)
        }
        try check()
        try report(.healthy)
        if result.hasText { failures[profile] = nil }
        if route != .direct {
            if !result.hasText {
                routes[profile] = nil
            } else if case .candidate(let previous) = route, previous != attempt.resultID {
                routes[profile] = .direct
            } else {
                routes[profile] = .candidate(attempt.resultID)
            }
        }
        return result
    }

    private func runWorker(
        _ image: CGImage, attempt: OCRAttempt, current: @escaping () -> Bool, progress: @escaping (Phase) -> Void
    ) async throws -> OCRRecognitionResult {
        let deadline = now() + .seconds(OCRWorker.timeout)
        progress(.rescuing(slow: false))
        let previous = Self.active
        let task = Task { [worker] in
            // A cancelled transfer only completes after the child has been reaped.
            if let previous { _ = await previous.result }
            try Task.checkCancellation()
            guard current() else { throw CancellationError() }
            guard now() < deadline else { throw OCRWorkerError.timeout }
            return try await worker(image, attempt)
        }
        Self.active = task
        var finished = false
        let clearNotice = schedule(10) {
            if !finished, current(), !task.isCancelled { progress(.rescuing(slow: true)) }
        }
        let clearWatchdog = schedule(OCRWorker.timeout) { if !finished { task.cancel() } }
        defer {
            finished = true
            clearNotice()
            clearWatchdog()
            if Self.active == task { Self.active = nil }
        }
        let output = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        try Task.checkCancellation()
        guard current() else { throw CancellationError() }
        guard now() < deadline else { throw OCRWorkerError.timeout }
        return try output.get()
    }

    private func fail(_ profile: OCRProfile, reason: OCRWorkerError, volume: OCRVolume) -> Failure {
        if routes[profile] != .direct { routes[profile] = nil }
        let failure = Failure(reason: reason, volume: volume, count: (failures[profile]?.count ?? 0) + 1,
                              retryAfter: now() + .seconds(60))
        failures[profile] = failure
        return failure
    }
}
