import Foundation

typealias FeedbackScheduler = @MainActor (
    _ delay: TimeInterval, _ action: @escaping @MainActor () -> Void
) -> @MainActor () -> Void

@MainActor
func scheduleFeedback(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
    let deadline = ContinuousClock.now + .seconds(max(0, delay))
    let task = Task {
        try? await Task.sleep(until: deadline, clock: .continuous)
        guard !Task.isCancelled else { return }
        action()
    }
    return { task.cancel() }
}
