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
        settle: (@escaping () -> Void) -> Void = { $0() },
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
            diagnostics.record(failure)
            try report(.unavailable)
            throw failure
        }
        let route = routes[profile] ?? .main
        if route == .direct { diagnostics.route = .direct }
        if case .candidate = route { diagnostics.route = .candidate }
        var volume: OCRVolume?
        var needsScan = false
        func withCodes(_ error: Error, _ codes: [String]) -> Error {
            codes.isEmpty ? error : CodesOnly(codes: codes, failure: error)
        }
        func unavailable(_ reason: OCRWorkerError, _ volume: OCRVolume, codes: [String]) throws -> Never {
            try report(.unavailable)
            let failure = Failure(reason: reason, volume: volume, count: (failures[profile]?.count ?? 0) + 1,
                                  retryAfter: now() + .seconds(60))
            diagnostics.record(failure)
            settle { [self] in
                if route != .direct { routes[profile] = nil }
                failures[profile] = failure
            }
            throw withCodes(failure, codes)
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
                needsScan = OCRIssue.history(of: error).contains(where: \.isTextExecution)
            }
            switch decision {
            case .present:
                let codes = needsScan ? await independentCodes(image, attempt: attempt, current: current) : []
                try report(.healthy)
                let hasText = (try? outcome.get().hasText) == true
                settle { [self] in
                    routes[profile] = nil
                    if hasText { failures[profile] = nil }
                }
                if case .failure(let error) = outcome { throw withCodes(error, codes) }
                return try outcome.get()
            case .outOfSpace(let snapshot):
                diagnostics.action = .stopped
                let codes = needsScan ? await independentCodes(image, attempt: attempt, current: current) : []
                try unavailable(.outOfSpace, snapshot, codes: codes)
            case .rescue(let snapshot):
                volume = snapshot
                diagnostics.volume = snapshot
            }
        }

        // The fallback and the whole-image worker are independent. Never schedule a second scan
        // when both the main engine and the worker fail on the same authorized image.
        diagnostics.action = route == .direct ? .direct : .rescue
        let (outcome, codes) = try await runWorker(image, attempt: attempt, scanMain: needsScan,
                                                    current: current, progress: progress)
        switch outcome {
        case .failure(let error):
            let reason = OCRVolume.writeFailed(error) ? .outOfSpace : (error as? OCRWorkerError ?? .transport)
            let snapshot: OCRVolume
            if let volume { snapshot = volume } else { snapshot = await verification.capacity() }
            try check()
            try unavailable(reason, snapshot, codes: codes)
        case .success(var result):
            var seen = Set(result.barcodes)
            result.barcodes.append(contentsOf: codes.filter { seen.insert($0).inserted })
            try report(.healthy)
            let hasText = result.hasText
            settle { [self] in
                if hasText { failures[profile] = nil }
                guard route != .direct else { return }
                if !hasText {
                    routes[profile] = nil
                } else if case .candidate(let previous) = route, previous != attempt.resultID {
                    routes[profile] = .direct
                } else {
                    routes[profile] = .candidate(attempt.resultID)
                }
            }
            return result
        }
    }

    private func independentCodes(_ image: CGImage, attempt: OCRAttempt, current: () -> Bool) async -> [String] {
        guard !Task.isCancelled, current() else { return [] }
        do {
            let codes = try await scan(image)
            guard !Task.isCancelled, current() else { return [] }
            attempt.diagnostics.scan = codes.isEmpty ? .empty : .hit
            var seen = Set<String>()
            return codes.filter { seen.insert($0).inserted }
        } catch {
            if !Task.isCancelled, current() { attempt.diagnostics.scan = .failed }
            return []
        }
    }

    private func runWorker(
        _ image: CGImage, attempt: OCRAttempt, scanMain: Bool,
        current: @escaping () -> Bool, progress: @escaping (Phase) -> Void
    ) async throws -> (Result<OCRRecognitionResult, Error>, [String]) {
        let start = DispatchTime.now().uptimeNanoseconds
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
        // A Vision call can remain blocked even after cancellation. Stop waiting on its
        // single reply at the shared deadline, but always wait for the worker to be reaped.
        let replies = AsyncStream<[String]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var scanning: Task<Void, Never>?
        func startScan() {
            attempt.diagnostics.scan = .pending
            scanning = Task {
                let codes = await independentCodes(image, attempt: attempt, current: current)
                replies.continuation.yield(codes)
                replies.continuation.finish()
            }
        }
        if scanMain { startScan() }
        var finished = false
        let clearNotice = schedule(10) {
            if !finished, current(), !task.isCancelled { progress(.rescuing(slow: true)) }
        }
        let clearWatchdog = schedule(OCRWorker.timeout) {
            guard !finished else { return }
            task.cancel()
            scanning?.cancel()
            replies.continuation.finish()
        }
        defer {
            finished = true
            scanning?.cancel()
            replies.continuation.finish()
            clearNotice()
            clearWatchdog()
            if Self.active == task { Self.active = nil }
        }
        let output = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        attempt.diagnostics.workerMS = OCRDiagnostics.elapsed(start)
        try Task.checkCancellation()
        guard current() else { throw CancellationError() }
        if !scanMain, attempt.profile.detectBarcodes, now() < deadline, case .failure(let error) = output {
            let reason = error as? OCRWorkerError
            if reason == .recognition || reason == .outOfSpace || OCRVolume.writeFailed(error) { startScan() }
        }
        var codes: [String] = []
        if scanning != nil {
            var iterator = replies.stream.makeAsyncIterator()
            codes = await iterator.next() ?? []
        }
        try Task.checkCancellation()
        guard current() else { throw CancellationError() }
        guard now() < deadline else { return (.failure(OCRWorkerError.timeout), codes) }
        if case .failure(is CancellationError) = output { throw CancellationError() }
        return (output, codes)
    }
}
