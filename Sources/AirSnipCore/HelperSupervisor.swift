import Foundation
import Darwin

/// The admission token lives through acceptance AND reaping; timing out a caller never frees a slot.
package final class HelperSupervisor: @unchecked Sendable {
    package static let shared = HelperSupervisor()
    enum Channel { case clipboard, file(Int) }

    final class Ticket: @unchecked Sendable {
        let deadline: DispatchTime
        let channel: Channel
        let generation: UInt64
        let supervisor: HelperSupervisor
        var workspace: ResourceWorkspace?
        var valid: Bool { DispatchTime.now() < deadline && supervisor.isValid(self) }

        init(_ supervisor: HelperSupervisor, _ channel: Channel, deadline: DispatchTime, generation: UInt64) {
            self.supervisor = supervisor
            self.channel = channel
            self.deadline = deadline
            self.generation = generation
        }
        deinit {
            workspace = nil
            supervisor.release(channel, ticketID: ObjectIdentifier(self))
        }
    }

    private let lock = NSLock()
    private let shutdown = DispatchGroup()
    private var quitting = false
    private var generation: UInt64 = 0
    private var clipboardGeneration: UInt64 = 0
    private var activeClipboardTicket: ObjectIdentifier?
    private var liveClipboardTickets = 0
    private var clipboardWaiters: [() -> Void] = []
    private var fileCount = 0
    private var fileBytes = 0
    private var children: [ObjectIdentifier: Child] = [:]

    package func currentClipboardGeneration() -> UInt64 {
        lock.withLock { clipboardGeneration }
    }

    func admit(_ channel: Channel, deadline: DispatchTime, expectedClipboardGeneration: UInt64? = nil) -> Ticket? {
        lock.withLock {
            guard !quitting else { return nil }
            switch channel {
            case .clipboard:
                if let expectedClipboardGeneration, expectedClipboardGeneration != clipboardGeneration {
                    return nil
                }
                guard activeClipboardTicket == nil else { return nil }
                let ticket = Ticket(self, channel, deadline: deadline, generation: generation)
                activeClipboardTicket = ObjectIdentifier(ticket)
                liveClipboardTickets += 1
                shutdown.enter()
                return ticket
            case .file(let weight):
                guard weight > 0, fileCount < 2,
                      fileCount == 0 || weight <= PixelCost.budget - fileBytes else { return nil }
                fileCount += 1
                fileBytes += weight
                shutdown.enter()
                return Ticket(self, channel, deadline: deadline, generation: generation)
            }
        }
    }

    private func release(_ channel: Channel, ticketID: ObjectIdentifier) {
        let waiters: [() -> Void] = lock.withLock {
            switch channel {
            case .clipboard:
                if activeClipboardTicket == ticketID {
                    activeClipboardTicket = nil
                }
                liveClipboardTickets -= 1
                guard liveClipboardTickets == 0 else { return [] }
                defer { clipboardWaiters.removeAll() }
                return clipboardWaiters
            case .file(let weight):
                fileCount -= 1
                fileBytes -= weight
                return []
            }
        }
        shutdown.leave()
        waiters.forEach { $0() }
    }

    package func cancelClipboard() {
        let active: [Child] = lock.withLock {
            clipboardGeneration &+= 1
            guard let ticketID = activeClipboardTicket else { return [] }
            activeClipboardTicket = nil
            return children.values.filter { $0.ticketID == ticketID }
        }
        active.forEach { $0.cancel() }
    }

    package func whenClipboardIsIdle(_ completion: @escaping () -> Void) {
        let idle = lock.withLock {
            if liveClipboardTickets > 0 { clipboardWaiters.append(completion) }
            return liveClipboardTickets == 0
        }
        if idle { completion() }
    }

    private func isValid(_ ticket: Ticket) -> Bool {
        lock.withLock {
            guard !quitting && generation == ticket.generation else { return false }
            if case .clipboard = ticket.channel {
                return activeClipboardTicket == ObjectIdentifier(ticket)
            }
            return true
        }
    }

    package func beginQuit() {
        let active = lock.withLock {
            quitting = true
            generation &+= 1
            clipboardGeneration &+= 1
            activeClipboardTicket = nil
            return Array(children.values)
        }
        active.forEach { $0.cancel() }
    }

    /// Deadline is measured from the quit entry, never from history completion.
    package func settleQuit(by deadline: DispatchTime, completion: @escaping () -> Void) {
        DispatchQueue.global(qos: .utility).async {
            _ = self.shutdown.wait(timeout: deadline)
            RunLoop.main.perform(inModes: [.common], block: completion)
        }
    }

    package func cancelQuit() { lock.withLock { quitting = false } }

    /// Caller waits for an answer, never for signal escalation or waitpid. File callers use a dedicated GCD worker.
    func run(_ executable: URL, arguments: [String], ticket: Ticket, until deadline: DispatchTime) -> Bool {
        let child = Child(ticket: ticket, deadline: deadline)
        let ticketID = ObjectIdentifier(ticket)
        guard lock.withLock({
            guard !quitting && generation == ticket.generation else { return false }
            if case .clipboard = ticket.channel, activeClipboardTicket != ticketID { return false }
            children[ObjectIdentifier(child)] = child
            return true
        }) else { return false }
        child.start(executable, arguments)
        guard child.answer.wait(timeout: deadline) == .success else { child.cancel(); return false }
        return child.succeeded && ticket.valid
    }

    fileprivate func finished(_ child: Child) {
        _ = lock.withLock { children.removeValue(forKey: ObjectIdentifier(child)) }
    }

    fileprivate final class Child: @unchecked Sendable {
        private let queue = DispatchQueue(label: "io.zzusec.isnip.helper-process", qos: .userInitiated)
        private var source: DispatchSourceProcess?
        private var timer: DispatchSourceTimer?
        private let ticket: Ticket
        let ticketID: ObjectIdentifier
        private let deadline: DispatchTime
        private var pid: pid_t = 0
        private var stopping = false
        private var killed = false
        let answer = DispatchSemaphore(value: 0)
        private(set) var succeeded = false

        init(ticket: Ticket, deadline: DispatchTime) {
            self.ticket = ticket
            self.ticketID = ObjectIdentifier(ticket)
            self.deadline = deadline
        }

        func start(_ executable: URL, _ arguments: [String]) {
            queue.async { [self] in
                guard !self.stopping, self.ticket.valid, DispatchTime.now() < self.deadline,
                      let child = Self.spawn(executable, arguments) else { self.finish(false); return }
                self.pid = child
                let source = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: self.queue)
                source.setEventHandler { [weak self] in self?.probe(exitNotified: true) }
                self.source = source
                source.activate()
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: self.deadline)
                timer.setEventHandler { [weak self] in self?.stop() }
                self.timer = timer
                timer.activate()
                self.probe()
            }
        }

        func cancel() { queue.async { self.stop() } }

        private func stop() {
            guard !stopping else { return }
            stopping = true
            answer.signal()
            guard pid > 0 else { return }
            kill(-pid, SIGTERM)
            queue.asyncAfter(deadline: .now() + .milliseconds(30)) {
                guard self.pid > 0 else { return }
                kill(-self.pid, SIGKILL)
                self.killed = true
                self.probe(exitNotified: true)
            }
        }

        private func probe(exitNotified: Bool = false) {
            guard pid > 0 else { return }
            if !stopping && (!ticket.valid || DispatchTime.now() >= deadline) { stop(); return }
            guard !stopping || killed else { return }
            var status: Int32 = 0
            var rc: pid_t
            repeat { rc = waitpid(pid, &status, WNOHANG) } while rc == -1 && errno == EINTR
            if rc == pid || rc == -1 {
                // A leader can exit while descendants still have our workspace open. Do not
                // accept that output or release its ticket until the private group is gone.
                if kill(-pid, 0) == 0 {
                    if !stopping { stop() }
                    else { queue.asyncAfter(deadline: .now() + .milliseconds(50)) { self.probe(exitNotified: true) } }
                    return
                }
                finish(rc == pid && status == 0 && !stopping && DispatchTime.now() < deadline)
            } else if exitNotified {
                // NOTE_EXIT or KILL can precede the status becoming waitable.
                queue.asyncAfter(deadline: .now() + .milliseconds(50)) { self.probe(exitNotified: true) }
            }
        }

        private func finish(_ ok: Bool) {
            pid = 0
            source?.cancel(); source = nil
            timer?.cancel(); timer = nil
            ticket.supervisor.finished(self)
            if !stopping { succeeded = ok; answer.signal() }
        }

        private static func spawn(_ executable: URL, _ arguments: [String]) -> pid_t? {
            var actions: posix_spawn_file_actions_t?
            guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
            defer { posix_spawn_file_actions_destroy(&actions) }
            for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
                guard posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", O_RDWR, 0) == 0 else { return nil }
            }
            var attributes: posix_spawnattr_t?
            guard posix_spawnattr_init(&attributes) == 0 else { return nil }
            defer { posix_spawnattr_destroy(&attributes) }
            guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
                  posix_spawnattr_setpgroup(&attributes, 0) == 0 else { return nil }
            var argv = ([executable.path] + arguments).map { strdup($0) }
            defer { argv.forEach { free($0) } }
            argv.append(nil)
            var pid: pid_t = 0
            return posix_spawn(&pid, executable.path, &actions, &attributes, &argv, environ) == 0 ? pid : nil
        }
    }
}
