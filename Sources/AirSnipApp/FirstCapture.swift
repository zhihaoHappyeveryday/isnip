import AppKit

/// Logical attempts can end without waiting for a hung ScreenCaptureKit call. Physical slots
/// belong to those calls until they return, not to a task group or an overlay.
@MainActor
final class FirstCapture {
    typealias FrameRead = @MainActor () async -> CapturedScreenSnapshot?

    // A second framework call, if needed, stays inside this read's physical slot.
    @TaskLocal static var frameReadIsCurrent: (@MainActor @Sendable () -> Bool)?

    struct Outcome {
        let snapshots: [CapturedScreenSnapshot]
        let hasMissingDisplays: Bool
    }

    enum Failure: Error, Equatable {
        case busy
        case timeout
    }

    private static let captureTimeout: TimeInterval = 5
    private static let collectionWindow: TimeInterval = 0.1
    private static let maxConcurrentReads = 2

    var displays = CaptureDisplay.connected
    var pointer: () -> CGPoint = { NSEvent.mouseLocation }
    var enumerate: ([CaptureDisplay]) async throws -> [CGDirectDisplayID: FrameRead] = {
        try await ScreenCaptureService.displayReaders(for: $0)
    }
    var schedule: FeedbackScheduler = scheduleFeedback
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var enumerating = false
    private var framesInFlight = 0

    private final class Attempt {
        let displays: [CaptureDisplay]
        let deadline: TimeInterval
        var collectionDeadline: TimeInterval?
        let priority: [CGDirectDisplayID]
        var pending: [(CGDirectDisplayID, FrameRead)] = []
        var frames: [CGDirectDisplayID: CapturedScreenSnapshot] = [:]
        var running = 0
        var enumeration: Task<Void, Never>?
        var cancelTimeoutTimer: (@MainActor () -> Void)?
        var cancelCollectionTimer: (@MainActor () -> Void)?
        let reply: CheckedContinuation<Outcome, Error>

        init(_ displays: [CaptureDisplay], pointer: CGPoint, deadline: TimeInterval,
             reply: CheckedContinuation<Outcome, Error>) {
            self.deadline = deadline
            self.displays = displays
            let first = displays.first { $0.frame.contains(pointer) } ?? displays.first
            priority = (first.map { [$0.id] } ?? []) + displays.map(\.id).filter { $0 != first?.id }
            self.reply = reply
        }
    }
    private var current: Attempt?

    func capture(_ screens: [CaptureDisplay], pointer: CGPoint) async throws -> Outcome {
        guard !enumerating, framesInFlight < Self.maxConcurrentReads, current == nil else { throw Failure.busy }
        guard !screens.isEmpty else { return Outcome(snapshots: [], hasMissingDisplays: false) }
        return try await withCheckedThrowingContinuation { reply in
            let attempt = Attempt(screens, pointer: pointer, deadline: now() + Self.captureTimeout, reply: reply)
            current = attempt
            attempt.cancelTimeoutTimer = schedule(Self.captureTimeout) { [weak self, weak attempt] in
                guard let self, let attempt, self.current === attempt else { return }
                self.seal(attempt, emptyFailure: .timeout)
            }
            enumerating = true
            attempt.enumeration = Task { [self, attempt] in
                let reads = acceptsResults(attempt) ? (try? await enumerate(screens)) ?? [:] : [:]
                enumerating = false
                attempt.enumeration = nil
                guard acceptsResults(attempt) else { return }
                attempt.pending = attempt.priority.compactMap { id in reads[id].map { (id, $0) } }
                pump(attempt)
            }
        }
    }

    private func acceptsResults(_ attempt: Attempt) -> Bool {
        guard current === attempt else { return false }
        // A framework callback can be dequeued before an overdue main-thread timer.
        if now() >= attempt.deadline {
            seal(attempt, emptyFailure: .timeout)
            return false
        }
        if let deadline = attempt.collectionDeadline, now() >= deadline {
            seal(attempt)
            return current === attempt
        }
        return true
    }

    private func pump(_ attempt: Attempt) {
        while current === attempt, framesInFlight < Self.maxConcurrentReads, !attempt.pending.isEmpty {
            let (id, read) = attempt.pending.removeFirst()
            framesInFlight += 1
            attempt.running += 1
            Task { [self, attempt] in
                let frame: CapturedScreenSnapshot? = if acceptsResults(attempt) {
                    await Self.$frameReadIsCurrent.withValue({ [weak self, weak attempt] in
                        guard let self, let attempt, self.current === attempt else { return false }
                        let now = self.now()
                        return now < attempt.deadline && now < (attempt.collectionDeadline ?? attempt.deadline)
                            && self.unchangedDisplay(id, in: attempt) != nil
                    }, operation: read)
                } else { nil }
                framesInFlight -= 1
                // The result in hand still counts as pending while validating the collection
                // deadline: a disconnected first screen must not seal out this live one.
                let canDeliver = acceptsResults(attempt)
                attempt.running -= 1
                guard canDeliver else {
                    if let current, !current.pending.isEmpty { pump(current) }
                    return
                }
                if let frame, valid(frame, id: id, in: attempt) {
                    attempt.frames[id] = frame
                    if attempt.cancelCollectionTimer == nil {
                        attempt.collectionDeadline = now() + Self.collectionWindow
                        attempt.cancelCollectionTimer = schedule(Self.collectionWindow) { [weak self, weak attempt] in
                            guard let self, let attempt, self.current === attempt else { return }
                            self.seal(attempt)
                        }
                    }
                }
                pump(attempt)
            }
        }
        if attempt.running == 0 && attempt.pending.isEmpty { seal(attempt) }
    }

    private func unchangedDisplay(_ id: CGDirectDisplayID, in attempt: Attempt) -> CaptureDisplay? {
        guard let initial = attempt.displays.first(where: { $0.id == id }),
              let live = displays().first(where: { $0.id == id }),
              initial.frame == live.frame, initial.scale == live.scale else { return nil }
        return live
    }

    private func valid(_ frame: CapturedScreenSnapshot, id: CGDirectDisplayID, in attempt: Attempt) -> Bool {
        guard frame.displayID == id, let live = unchangedDisplay(id, in: attempt) else { return false }
        return frame.frameInGlobalAppKit == live.frame && frame.backingScale == live.scale
    }

    private func seal(_ attempt: Attempt, emptyFailure: Failure? = nil) {
        guard current === attempt else { return }
        let accepted = attempt.displays.compactMap { display -> CapturedScreenSnapshot? in
            guard let frame = attempt.frames[display.id], valid(frame, id: display.id, in: attempt) else { return nil }
            return frame
        }
        if accepted.isEmpty, emptyFailure == nil, attempt.running > 0 || !attempt.pending.isEmpty {
            attempt.cancelCollectionTimer?()
            attempt.cancelCollectionTimer = nil
            attempt.collectionDeadline = nil
            attempt.frames.removeAll()
            return
        }
        retire(attempt)
        if accepted.isEmpty, let emptyFailure {
            attempt.reply.resume(throwing: emptyFailure)
        } else {
            attempt.reply.resume(returning: Outcome(
                snapshots: accepted,
                hasMissingDisplays: accepted.count < attempt.displays.count
            ))
        }
    }

    private func retire(_ attempt: Attempt) {
        current = nil
        attempt.enumeration?.cancel()
        attempt.enumeration = nil
        attempt.cancelTimeoutTimer?()
        attempt.cancelCollectionTimer?()
        attempt.pending.removeAll()
        attempt.frames.removeAll()
    }

    func cancel() {
        guard let attempt = current else { return }
        retire(attempt)
        attempt.reply.resume(throwing: CancellationError())
    }
}
