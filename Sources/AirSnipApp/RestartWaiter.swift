import AirSnipCore
import Darwin
import Foundation

/// Guards the quit decision without holding the lock during filesystem work.
final class QuitAttempt: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true
    private var admitted = false
    func cancel() {
        lock.withLock { valid = false }
    }

    var active: Bool { lock.withLock { valid } }
    func admit() -> Bool {
        lock.withLock {
            guard valid, !admitted else { return false }
            admitted = true
            return true
        }
    }
}

/// Relaunches the app only after the parent approves the restart and exits.
struct RestartWaiter {
    let grant: () -> Bool
    let stop: () -> Void
    static let argument = "--wait-for-approved-restart"

    static func start(arguments: [String]) throws -> Self {
        guard let identity = ResourceWorkspace.ProcessOwner.identify(getpid()), let executable = Bundle.main.executableURL else {
            throw CocoaError(.executableNotLoadable)
        }
        let pipe = Pipe()
        let sender = pipe.fileHandleForWriting
        guard fcntl(sender.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw POSIXError(.EIO) }
        let process = Process()
        process.executableURL = executable
        process.arguments = [argument, try JSONEncoder().encode(identity).base64EncodedString()] + arguments
        process.standardInput = pipe
        try process.run()
        try? pipe.fileHandleForReading.close()
        return Self(grant: {
            var token: UInt8 = 1
            let ok = Darwin.write(sender.fileDescriptor, &token, 1) == 1
            try? sender.close()
            return ok
        }, stop: { try? sender.close() })
    }

    static func runChild(_ arguments: [String]) -> Bool {
        guard let encoded = arguments.first, let bytes = Data(base64Encoded: encoded),
              let owner = try? JSONDecoder().decode(ResourceWorkspace.ProcessOwner.self, from: bytes) else { return false }
        let permitted = arguments.dropFirst().filter { ["--request-screen-capture", "--request-accessibility"].contains($0) }
        return waitForExit(receive: {
            var fd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            var token: UInt8 = 0
            return poll(&fd, 1, 30000) > 0 && read(STDIN_FILENO, &token, 1) == 1 && token == 1
        }, gone: { owner.isGone }, now: { ProcessInfo.processInfo.systemUptime }, pause: { usleep(50000) }, launch: {
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = ["-n", Bundle.main.bundlePath] + (permitted.isEmpty ? [] : ["--args"] + permitted)
            do {
                try open.run()
                open.waitUntilExit()
                return open.terminationStatus == 0
            } catch {
                return false
            }
        })
    }

    static func waitForExit(receive: () -> Bool, gone: () -> Bool, now: () -> TimeInterval, pause: () -> Void,
                            launch: () -> Bool) -> Bool {
        guard receive() else { return false }
        let end = now() + 20
        while !gone() {
            guard now() < end else { return false }
            pause()
        }
        return launch()
    }
}
