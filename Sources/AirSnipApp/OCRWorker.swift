import AirSnipCore
import CoreGraphics
import Darwin
import Foundation

enum OCRWorker {
    typealias Identify = (pid_t) -> ResourceWorkspace.ProcessOwner?
    static let timeout: TimeInterval = 180
    static let argument = "--ocr-rescue-worker"

    static func process(executable: URL? = Bundle.main.executableURL) -> Process {
        let process = Process()
        process.executableURL = executable
        process.arguments = [argument]
        return process
    }

    static func run(_ image: CGImage, attempt: OCRAttempt, process: Process = process(),
                    identify: @escaping Identify = ResourceWorkspace.ProcessOwner.identify) async throws -> OCRRecognitionResult {
        try Task.checkCancellation()
        let connection = OCRWorkerConnection(process: process)
        let result: Result<OCRRecognitionResult, Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: Result { try connection.exchange(image, attempt: attempt, identify: identify) })
                }
            }
        } onCancel: {
            connection.cancel()
        }
        await MainActor.run { attempt.diagnostics.worker = connection.report }
        return try result.get()
    }

    static func identity(of process: Process, identify: Identify) -> ResourceWorkspace.ProcessOwner? {
        for _ in 0..<3 {
            guard process.isRunning else { return nil }
            if let identity = identify(process.processIdentifier) { return identity }
            usleep(10_000)
        }
        return nil
    }

    static func terminate(_ process: Process, owner: ResourceWorkspace.ProcessOwner,
                          identify: Identify = ResourceWorkspace.ProcessOwner.identify) {
        guard identity(of: process, identify: identify) == owner else { return }
        process.terminate()
        let until = ContinuousClock.now + .milliseconds(250)
        while process.isRunning, ContinuousClock.now < until { usleep(10_000) }
        if identity(of: process, identify: identify) == owner { kill(process.processIdentifier, SIGKILL) }
    }

    // stdin EOF ends the image. Parent exit or closure of its response reader ends the worker,
    // even while Vision blocks and the parent cannot prove our identity to send a signal.
    private static func monitorParent(_ pid: pid_t) -> Bool {
        let queue = kqueue()
        guard queue >= 0 else { return false }
        var changes = [
            kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD), fflags: NOTE_EXIT, data: 0, udata: nil),
            kevent(ident: UInt(STDOUT_FILENO), filter: Int16(EVFILT_WRITE), flags: UInt16(EV_ADD | EV_CLEAR), fflags: 0, data: 0, udata: nil)
        ]
        guard kevent(queue, &changes, 2, nil, 0, nil) == 0 else { close(queue); return false }
        DispatchQueue.global(qos: .userInitiated).async {
            var event = kevent()
            while true {
                let count = kevent(queue, nil, 0, &event, 1, nil)
                if count < 0, errno == EINTR { continue }
                if count < 0 || event.filter == EVFILT_PROC || event.flags & UInt16(EV_EOF | EV_ERROR) != 0 { _exit(1) }
            }
        }
        return true
    }

    /// No application, preferences, pasteboard or recovery coordinator in this role.
    static func runChild() -> Int32 {
        let pid = getppid()
        guard pid > 1, let parent = ResourceWorkspace.ProcessOwner.identify(pid),
              fcntl(STDOUT_FILENO, F_SETNOSIGPIPE, 1) == 0 else { return 1 }
        guard monitorParent(pid), getppid() == pid, !parent.isGone else { return 1 }

        let start = DispatchTime.now().uptimeNanoseconds
        var id: UUID?
        func finish(_ payload: OCRWire.Payload, issues: [OCRIssue] = []) throws {
            guard let id else { throw OCRWorkerError.invalidFrame }
            let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            let frame = try OCRWire.response(id: id, payload: payload, milliseconds: elapsed, issues: issues)
            try frame.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let count = Darwin.write(STDOUT_FILENO, bytes.baseAddress! + sent, min(OCRWire.chunkLimit, bytes.count - sent))
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { throw OCRWorkerError.transport }
                    sent += count
                }
            }
        }

        let header: OCRWire.Header, image: CGImage
        do {
            (header, image) = try OCRWire.read(onHeader: { id = $0.id }) { bytes in
                while true {
                    let count = Darwin.read(STDIN_FILENO, bytes.baseAddress, bytes.count)
                    if count < 0, errno == EINTR { continue }
                    guard count >= 0 else { throw OCRWorkerError.transport }
                    return count
                }
            }
        } catch {
            try? finish(.invalidInput)
            return 1
        }

        let result: OCRRecognitionResult
        do {
            result = try LocalVisionOCR.recognizeDetailed(cgImage: image, languagePreference: header.language,
                                                          detectBarcodes: header.detectBarcodes)
        } catch {
            try? finish(OCRVolume.writeFailed(error) ? .outOfSpace : .recognitionFailed, issues: OCRIssue.history(of: error))
            return 1
        }
        do {
            try finish(.success(result), issues: result.issues)
            return 0
        } catch OCRWorkerError.limit {
            try? finish(.resultTooLarge)
            return 1
        } catch { return 1 }
    }
}

/// One background owner for the three nonblocking pipe ends. Only cancellation crosses queues.
private final class OCRWorkerConnection: @unchecked Sendable {
    private let process: Process
    private let lock = NSLock()
    private var cancelled = false
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private(set) var report = OCRWorkerReport()
    private var lastRead: UInt64?
    private var response = Data()
    private var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    private var outputEnded = false, errorsEnded = false
    private let deadline = ContinuousClock.now + .seconds(OCRWorker.timeout)

    init(process: Process) { self.process = process }

    func cancel() { lock.withLock { cancelled = true } }

    private func check() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
        if ContinuousClock.now >= deadline { throw OCRWorkerError.timeout }
    }

    func exchange(_ image: CGImage, attempt: OCRAttempt, identify: OCRWorker.Identify) throws -> OCRRecognitionResult {
        try check()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        let discard = errors.fileHandleForReading
        func closePipes() {
            try? writer.close()
            try? reader.close()
            try? discard.close()
        }
        defer { closePipes() }
        for handle in [writer, reader, discard] {
            let fd = handle.fileDescriptor
            guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else { throw OCRWorkerError.transport }
        }
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0, process.executableURL != nil else {
            throw OCRWorkerError.transport
        }
        try process.run()
        report.pid = process.processIdentifier
        report.frame = .missing
        defer {
            report.exit = process.terminationReason == .exit ? (process.terminationStatus == 0 ? .zero : .nonzero) : .signal
            report.exitMS = lastRead.map(OCRDiagnostics.elapsed)
        }
        // Do not release any input until we can identify this child again at cancellation.
        guard let owner = OCRWorker.identity(of: process, identify: identify) else {
            closePipes()
            process.waitUntilExit()
            throw OCRWorkerError.transport
        }
        do {
            let start = DispatchTime.now().uptimeNanoseconds
            try OCRWire.write(image, id: attempt.id, profile: attempt.profile) { try pump($0) }
            try writer.close()
            report.sendMS = OCRDiagnostics.elapsed(start)
            try pump(nil)
            process.waitUntilExit()
            try check()
            let status = process.terminationReason == .exit ? process.terminationStatus : nil
            return try OCRWire.deliver(response, id: attempt.id, exitStatus: status, report: &report)
        } catch {
            closePipes()
            OCRWorker.terminate(process, owner: owner, identify: identify)
            process.waitUntilExit()
            throw error
        }
    }

    // Keep draining both output streams while stdin is back-pressured. A short poll also bounds
    // cancellation latency without closing a descriptor from under a concurrent read or write.
    private func pump(_ bytes: UnsafeRawBufferPointer?) throws {
        var sent = 0
        repeat {
            try check()
            var fds = [
                pollfd(fd: bytes == nil ? -1 : input.fileHandleForWriting.fileDescriptor, events: Int16(POLLOUT), revents: 0),
                pollfd(fd: outputEnded ? -1 : output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0),
                pollfd(fd: errorsEnded ? -1 : errors.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            ]
            let ready = poll(&fds, 3, 40)
            if ready < 0, errno == EINTR { continue }
            guard ready >= 0 else { throw OCRWorkerError.transport }
            if fds[1].revents != 0 { outputEnded = try drain(fds[1].fd, keep: true) }
            if fds[2].revents != 0 { errorsEnded = try drain(fds[2].fd, keep: false) }
            if let bytes, fds[0].revents != 0 {
                let count = Darwin.write(fds[0].fd, bytes.baseAddress! + sent, bytes.count - sent)
                if count < 0, errno == EINTR || errno == EAGAIN { continue }
                guard count > 0 else { throw OCRWorkerError.transport }
                sent += count
            }
        } while bytes.map({ sent < $0.count }) ?? (!outputEnded || !errorsEnded || process.isRunning)
    }

    private func drain(_ fd: Int32, keep: Bool) throws -> Bool {
        let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if count < 0, errno == EINTR || errno == EAGAIN { return false }
        guard count >= 0 else { throw OCRWorkerError.transport }
        if keep {
            lastRead = DispatchTime.now().uptimeNanoseconds
            report.frame = .invalid
            guard count <= OCRWire.responseLimit - response.count else { throw OCRWorkerError.limit }
            response.append(contentsOf: buffer.prefix(count))
        }
        return count == 0
    }
}
