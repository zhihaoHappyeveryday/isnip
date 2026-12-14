import AirSnipCore
import CoreGraphics
import Foundation

@MainActor
final class OCRRecovery {
    typealias MainRecognition = @MainActor (CGImage, String, Bool) async throws -> OCRRecognitionResult
    typealias Worker = @MainActor (CGImage, OCRAttempt) async throws -> OCRRecognitionResult

    typealias Scan = @MainActor (CGImage) async throws -> [String]

    struct CodesOnly: Error {
        let codes: [String]
        let failure: Error
    }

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
    var log: (String) -> Void = OCRDiagnostics.record
    var schedule: FeedbackScheduler = scheduleFeedback
    var now: () -> ContinuousClock.Instant = { .now }
    private var failures: [OCRProfile: Failure] = [:]
    private let verification: OCRVerification
    private let worker: Worker
    private let scan: Scan
    private var routes: [OCRProfile: Route] = [:]

    init(verification: OCRVerification, scan: @escaping Scan = LocalVisionOCR.recognizeBarcodes, worker: @escaping Worker) {
        self.verification = verification
        self.scan = scan
        self.worker = worker
    }

    func recognize(
        _ image: CGImage, attempt: OCRAttempt, main: MainRecognition,
        current: @escaping () -> Bool = { true },
        progress: @escaping (Phase) -> Void = { _ in }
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
        let diagnostics = attempt.diagnostics
        defer {
            if Task.isCancelled || !current() { diagnostics.action = .cancelled }
            diagnostics.finish(log: log)
        }
        try check()
        let profile = attempt.profile
        if !attempt.manual, let failure = failures[profile], now() < failure.retryAfter {
            diagnostics.route = .cooldown
            diagnostics.action = .cooldown
            diagnostics.reason = failure.reason
            diagnostics.failures = failure.count
            diagnostics.volume = failure.volume
            try report(.unavailable)
            throw failure
        }
        let route = routes[profile] ?? .main
        if route == .direct { diagnostics.route = .direct }
        if case .candidate = route { diagnostics.route = .candidate }
        var volume: OCRVolume?
        var needsScan = false
        @MainActor @Sendable func independentCodes() async throws -> [String] {
            try check()
            let codes: [String]
            do { codes = try await scan(image) }
            catch {
                try check()
                diagnostics.scan = .failed
                return []
            }
            diagnostics.scan = codes.isEmpty ? .empty : .hit
            try check()
            var seen = Set<String>()
            return codes.filter { seen.insert($0).inserted }
        }
        func failure(_ error: Error, codes: [String]) -> Error {
            if let failure = error as? Failure {
                diagnostics.reason = failure.reason
                diagnostics.failures = failure.count
                diagnostics.volume = failure.volume
            }
            return codes.isEmpty ? error : CodesOnly(codes: codes, failure: error)
        }
        if route != .direct {
            let outcome: Result<OCRRecognitionResult, Error>
            let start = DispatchTime.now().uptimeNanoseconds
            do {
                let result = try await main(image, profile.language, profile.detectBarcodes)
                diagnostics.mainIssues = result.issues.prefix(8).map(OCRDiagnosticIssue.init)
                outcome = .success(result)
            } catch {
                diagnostics.mainIssues = OCRIssue.history(of: error).prefix(8).map(OCRDiagnosticIssue.init)
                outcome = .failure(error)
            }
            diagnostics.mainMS = OCRDiagnostics.elapsed(start)
            try check()
            let decision = try await verification.assess(outcome, attempt: attempt) { try report(.suspected) }
            try check()
            if case .failure(let error) = outcome, profile.detectBarcodes, OCRIssue.classify(error) != .image {
                needsScan = OCRIssue.history(of: error).contains {
                    $0.stage == .execution && $0.tier != .barcode && $0.tier != .cpuBarcode
                }
            }
            switch decision {
            case .present:
                let codes = needsScan ? try await independentCodes() : []
                try report(.healthy)
                routes[profile] = nil
                if case .failure(let error) = outcome { throw failure(error, codes: codes) }
                let result = try outcome.get()
                if result.hasText { failures[profile] = nil }
                return result
            case .outOfSpace(let snapshot):
                diagnostics.action = .stopped
                let codes = needsScan ? try await independentCodes() : []
                try report(.unavailable)
                throw failure(fail(profile, reason: .outOfSpace, volume: snapshot), codes: codes)
            case .rescue(let snapshot):
                volume = snapshot
                diagnostics.volume = snapshot
            }
        }

        // The fallback and the whole-image worker are independent. Never schedule a second scan
        // when both the main engine and the worker fail on the same authorized image.
        diagnostics.action = route == .direct ? .direct : .rescue
        let scanMain = needsScan
        async let extra = scanMain ? independentCodes() : []
        var result: OCRRecognitionResult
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
            let codes: [String]
            if !needsScan, profile.detectBarcodes, reason == .recognition || reason == .outOfSpace {
                codes = try await independentCodes()
            } else {
                codes = try await extra
            }
            try report(.unavailable)
            throw failure(fail(profile, reason: reason, volume: snapshot), codes: codes)
        }
        let additional = try await extra
        try check()
        var seen = Set(result.barcodes)
        result.barcodes.append(contentsOf: additional.filter { seen.insert($0).inserted })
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
        let start = DispatchTime.now().uptimeNanoseconds
        defer { attempt.diagnostics.workerMS = OCRDiagnostics.elapsed(start) }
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
