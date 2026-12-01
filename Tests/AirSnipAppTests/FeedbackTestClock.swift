import Foundation
import XCTest
@testable import AirSnipApp

@MainActor
final class FeedbackTestClock {
    private final class Entry {
        let deadline: TimeInterval
        let action: @MainActor () -> Void
        var isCancelled = false

        init(deadline: TimeInterval, action: @escaping @MainActor () -> Void) {
            self.deadline = deadline
            self.action = action
        }
    }

    private(set) var now: TimeInterval = 0
    private var entries: [Entry] = []

    var pendingDeadlines: [TimeInterval] {
        entries.filter { !$0.isCancelled }.map(\.deadline)
    }

    func installForToastDismissal(in test: XCTestCase) {
        let previous = ToastHUD.scheduleDismissal
        ToastHUD.scheduleDismissal = schedule
        test.addTeardownBlock {
            await MainActor.run { ToastHUD.scheduleDismissal = previous }
        }
    }

    func schedule(_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        let entry = Entry(deadline: now + delay, action: action)
        entries.append(entry)
        entries.sort { $0.deadline < $1.deadline }
        return { entry.isCancelled = true }
    }

    func advance(to time: TimeInterval, deliveringCancelled: Bool = false) {
        precondition(time >= now)
        while let next = entries.first, next.deadline <= time {
            entries.removeFirst()
            now = next.deadline
            // Deliberately deliver a retired callback to exercise generation checks.
            if !next.isCancelled || deliveringCancelled { next.action() }
        }
        now = time
    }
}
