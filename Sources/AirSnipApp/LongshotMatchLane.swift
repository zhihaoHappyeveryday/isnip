import Foundation

/// Capture and matching share a physical slot, even across invalidated logical runs.
@MainActor
final class LongshotMatchLane {
    var beforeCompute: @Sendable () -> Void = {}
    private var running = false
    private var waiting: CheckedContinuation<Void, Error>?

    var hasWaiter: Bool { waiting != nil }

    func acquire() async throws {
        while running {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation {
                waiting?.resume(throwing: CancellationError())
                waiting = $0
            }
        }
        try Task.checkCancellation()
        running = true
    }

    func release() {
        running = false
        waiting?.resume()
        waiting = nil
    }

    func run<Value>(_ compute: @escaping () -> Value) async throws -> Value {
        try await acquire()
        defer { release() }
        return await Task.detached(priority: .userInitiated) { [beforeCompute] in
            beforeCompute()
            return compute()
        }.value
    }
}
