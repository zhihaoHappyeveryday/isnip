import Foundation

/// Physical matching stays serial even if the logical capture run was invalidated.
@MainActor
final class LongshotMatchLane {
    var beforeCompute: @Sendable () -> Void = {}
    private var running = false
    private var waiting: CheckedContinuation<Void, Never>?

    func waitUntilIdle() async throws {
        while running {
            try Task.checkCancellation()
            await withCheckedContinuation {
                waiting?.resume()
                waiting = $0
            }
        }
        try Task.checkCancellation()
    }

    func run<Value>(_ compute: @escaping () -> Value) async -> Value {
        precondition(!running)
        running = true
        defer {
            running = false
            waiting?.resume()
            waiting = nil
        }
        return await Task.detached(priority: .userInitiated) { [beforeCompute] in
            beforeCompute()
            return compute()
        }.value
    }
}
