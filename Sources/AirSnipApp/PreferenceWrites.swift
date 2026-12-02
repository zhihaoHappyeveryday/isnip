import AirSnipCore
import Foundation

/// The main thread owns versions; a single worker writes immutable snapshots.
@MainActor
final class PreferenceWrites {
    var schedule: FeedbackScheduler = scheduleFeedback
    var write: (AirSnipConfig, URL) throws -> Void = { try $0.save(to: $1) }
    private let queue = DispatchQueue(label: "io.zzusec.isnip.preferences", qos: .utility)
    private var cancelTimer: (@MainActor () -> Void)?
    private var version = 0
    private var durable = 0
    private var writing: Int?
    private var waiters: [(version: Int, onAttemptFinished: () -> Void)] = []
    private var pending: (AirSnipConfig, URL)?

    func modified(_ config: AirSnipConfig, at url: URL) {
        version += 1
        pending = (config, url)
        cancelTimer?()
        cancelTimer = schedule(0.25) { [weak self] in self?.flush() }
    }

    /// Callbacks wait for the write attempt, not for a successful write.
    func flush(onAttemptFinished: (() -> Void)? = nil) {
        cancelTimer?()
        cancelTimer = nil
        guard durable != version, let (config, url) = pending else {
            onAttemptFinished?()
            return
        }
        if let onAttemptFinished {
            waiters.append((version, onAttemptFinished))
        }
        guard writing == nil else { return }
        let started = version
        let write = self.write
        writing = started
        queue.async {
            let success = (try? write(config, url)) != nil
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    self.writing = nil
                    if success {
                        self.durable = started
                    }
                    let due = self.waiters.filter { $0.version <= started }
                    self.waiters.removeAll { $0.version <= started }
                    for waiter in due {
                        waiter.onAttemptFinished()
                    }
                    if self.version > started && self.cancelTimer == nil {
                        self.flush()
                    }
                }
            }
        }
    }
}
