import CoreGraphics
import Darwin
import Foundation

private struct DirectoryIdentity: Equatable {
    let dev: dev_t
    let inode: ino_t
    init?(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        dev = info.st_dev
        inode = info.st_ino
    }
}

private func cloneRegularFile(_ source: URL, to target: URL) -> Bool {
    clonefile(source.path, target.path, UInt32(CLONE_NOFOLLOW)) == 0
}

/// A clone does not read the whole original. The non-clone path checks cancellation between bounded reads.
private func copyRegularFile(_ source: URL, to target: URL, clone: (URL, URL) -> Bool = cloneRegularFile, valid: () -> Bool) throws {
    guard valid(), let identity = FileFingerprint(at: source) else { throw CancellationError() }
    if clone(source, target) {
        guard valid(), FileFingerprint(at: source) == identity, FileFingerprint(at: target)?.size == identity.size
        else { throw CancellationError() }
        return
    }
    let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
    let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, FileFingerprint(info) == identity else { throw CancellationError() }
    let outputFD = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard outputFD >= 0 else { throw CocoaError(.fileWriteUnknown) }
    let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
    var remaining = identity.size
    while remaining > 0 {
        guard valid(), let block = try input.read(upToCount: min(remaining, 256 * 1024)), !block.isEmpty else { throw CancellationError() }
        try output.write(contentsOf: block)
        remaining -= block.count
    }
    try output.close()
    guard valid(), FileFingerprint(at: source) == identity else { throw CancellationError() }
}

package enum PNGSource {
    case image(CGImage, scale: Double)
    case encoded(URL, width: Int, height: Int, stride: Int, scale: Double, original: FileFingerprint? = nil)

    fileprivate var dimensions: (width: Int, height: Int, stride: Int, scale: Double) {
        switch self {
        case .image(let image, let scale): return (image.width, image.height, image.bytesPerRow, scale)
        case .encoded(_, let width, let height, let stride, let scale, _): return (width, height, stride, scale)
        }
    }

    fileprivate func prepare(at url: URL, clone: (URL, URL) -> Bool, valid: () -> Bool) throws {
        switch self {
        case .image(let image, let scale):
            try ImageEncoder.encode(image, format: .png, scale: scale).write(to: url)
        case .encoded(let file, let w, let h, _, let scale, let original):
            guard let identity = FileFingerprint(at: file), identity.size > 0,
                  original == nil || identity == original else { throw CocoaError(.fileReadCorruptFile) }
            // Ask the filesystem for ordinary creation permissions under the current umask,
            // without ever changing the process-wide umask or the operation's private source.
            let modeFile = url.deletingLastPathComponent().appendingPathComponent("creation-mode")
            let fd = open(modeFile.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
            var modeInfo = stat()
            let hasMode = fstat(fd, &modeInfo) == 0
            close(fd)
            guard hasMode else { throw CocoaError(.fileWriteUnknown) }
            try copyRegularFile(file, to: url, clone: clone, valid: valid)
            guard FileFingerprint(at: file) == identity, chmod(url.path, modeInfo.st_mode & 0o777) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
            // Only our finalized private encoder output carries its original fingerprint.
            if original != nil { return }
            let expected = ImageEncoder.dpiForBackingScale(scale)
            guard let info = PNGGeometry(url), info.width == w, info.height == h, abs(info.dpiX - expected) < 0.5,
                  abs(info.dpiY - expected) < 0.5,
                  let identity = FileFingerprint(at: url), identity.size < Int.max,
                  PNGFileValidation.accepts(url, smallerThan: identity.size + 1, matching: info, valid: valid) else { throw CocoaError(.fileReadCorruptFile) }
        }
    }
}

package enum PNGOptimizationOutcome: Equatable, Sendable { case replaced(bytes: Int), keptOriginal }

/// No mutex used to serialize filesystem calls is ever acquired on the UI thread.
package final class PNGFileDelivery: @unchecked Sendable {
    package static let shared = PNGFileDelivery()
    private final class Gate {
        let commits = DispatchQueue(label: "io.zzusec.isnip.png-commit", qos: .userInitiated)
        private let lock = NSLock()
        private var generation: UInt64 = 0
        func reserve() -> UInt64 { lock.withLock { generation &+= 1; return generation } }
        func current(_ value: UInt64) -> Bool { lock.withLock { generation == value } }
    }
    private struct WeakGate { weak var gate: Gate? }
    private let lock = NSLock()
    private var gates: [URL: WeakGate] = [:]
    private let admissions = DispatchQueue(label: "io.zzusec.isnip.png-paths", qos: .userInitiated)
    private let supervisor: HelperSupervisor
    var cloneOriginal = cloneRegularFile
    var helper: (String) -> URL? = PngSmartCompressor.resolveHelperBinary(named:)
    var replace: (URL, URL) throws -> Void = { target, candidate in
        _ = try FileManager.default.replaceItemAt(target, withItemAt: candidate)
    }
    var beforeFinalCommit: (() -> Void)?
    var deadline: () -> DispatchTime = { .now() + .seconds(15) }

    private let workspace: (URL, String) throws -> ResourceWorkspace
    init(supervisor: HelperSupervisor = .shared, workspace: @escaping (URL, String) throws -> ResourceWorkspace = {
        try ResourceWorkspace(root: $0, prefix: $1)
    }) {
        self.supervisor = supervisor
        self.workspace = workspace
    }

    private func gate(for url: URL) -> Gate {
        lock.withLock {
            if let existing = gates[url]?.gate { return existing }
            gates = gates.filter { $0.value.gate != nil }
            let gate = Gate()
            gates[url] = WeakGate(gate: gate)
            return gate
        }
    }

    package func save(_ source: PNGSource, to destination: URL, optimize: Bool, quality: PngCompressionQualityPreset,
                      isCurrent: @escaping () -> Bool = { true },
                      original: @escaping (Result<Void, Error>) -> Void,
                      finished: ((PNGOptimizationOutcome) -> Void)? = nil) {
        admissions.async {
            self.prepareOriginal(source, destination: destination, optimize: optimize, quality: quality,
                                 isCurrent: isCurrent, original: original, finished: finished)
        }
    }

    private func prepareOriginal(_ source: PNGSource, destination: URL, optimize: Bool, quality: PngCompressionQualityPreset,
                                 isCurrent: @escaping () -> Bool, original: @escaping (Result<Void, Error>) -> Void,
                                 finished: ((PNGOptimizationOutcome) -> Void)?) {
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let target = parent.appendingPathComponent(destination.lastPathComponent)
        let gate = gate(for: target)
        let version = gate.reserve()
        let sameParent = { destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == parent }
        let size = source.dimensions
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                guard let directory = DirectoryIdentity(parent) else { throw CocoaError(.fileWriteNoPermission) }
                let work = try self.workspace(parent, ".isnip-prepare-")
                let prepared = work.url.appendingPathComponent("original.png")
                try source.prepare(at: prepared, clone: self.cloneOriginal) { gate.current(version) && isCurrent() }
                let identity = try gate.commits.sync {
                    guard gate.current(version), isCurrent(), DirectoryIdentity(parent) == directory, sameParent() else { throw CancellationError() }
                    try self.transfer(prepared, to: target, expected: FileFingerprint(at: target)) { gate.current(version) && isCurrent() && DirectoryIdentity(parent) == directory && sameParent() }
                    return FileFingerprint(at: target)
                }
                guard optimize, let identity, let pixels = PixelCost.bytes(width: size.width, height: size.height, stride: size.stride),
                      let weight = Self.weight(pixels, identity.size),
                      let ticket = self.supervisor.admit(.file(weight), deadline: self.deadline()) else {
                    original(.success(()))
                    if optimize { finished?(.keptOriginal) }
                    return
                }
                original(.success(()))
                self.dispatchOptimization(target, originalPath: destination, directory: directory, identity: identity, gate: gate, version: version,
                                          ticket: ticket, quality: quality, finished: finished)
            } catch { original(.failure(error)) }
        }
    }

    static func weight(_ bitmapBytes: Int, _ pngBytes: Int) -> Int? {
        let (u, a) = bitmapBytes.multipliedReportingOverflow(by: 2)
        let (p, b) = pngBytes.multipliedReportingOverflow(by: 3)
        let (sum, c) = u.addingReportingOverflow(p)
        return a || b || c || sum <= 0 ? nil : sum
    }

    private func dispatchOptimization(_ target: URL, originalPath: URL, directory: DirectoryIdentity, identity: FileFingerprint, gate: Gate, version: UInt64,
                                      ticket: HelperSupervisor.Ticket, quality: PngCompressionQualityPreset,
                                      finished: ((PNGOptimizationOutcome) -> Void)?) {
        DispatchQueue.global(qos: .utility).async {
            let current = { ticket.valid && gate.current(version) }
            var result = PNGOptimizationOutcome.keptOriginal
            defer { finished?(result) }
            do {
                guard current(), FileFingerprint(at: target) == identity else { return }
                let work = try self.workspace(target.deletingLastPathComponent(), ".isnip-optimize-")
                ticket.workspace = work
                let input = work.url.appendingPathComponent("original.png")
                try copyRegularFile(target, to: input, valid: current)
                guard current(), FileFingerprint(at: target) == identity, let geometry = PNGGeometry(input) else { return }
                let quant = work.url.appendingPathComponent("quant.png"), oxi = work.url.appendingPathComponent("oxi.png")
                func acceptable(_ file: URL) -> Bool {
                    PNGFileValidation.accepts(file, smallerThan: identity.size, matching: geometry, valid: current)
                }
                var best = input
                if let tool = self.helper("pngquant"), current(),
                   self.supervisor.run(tool, arguments: PngSmartCompressor.quantizeArguments(speed: 1, quality: quality, input: input, output: quant),
                                       ticket: ticket, until: ticket.deadline), acceptable(quant) { best = quant }
                guard current(), let tool = self.helper("oxipng"),
                      self.supervisor.run(tool, arguments: ["-o", "max", "--strip", "safe", "--out", oxi.path, best.path],
                                          ticket: ticket, until: ticket.deadline),
                      acceptable(oxi), let candidate = FileFingerprint(at: oxi) else { return }
                self.beforeFinalCommit?()
                try gate.commits.sync {
                    guard current(), DirectoryIdentity(target.deletingLastPathComponent()) == directory, FileFingerprint(at: target) == identity, FileFingerprint(at: oxi) == candidate,
                          originalPath.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == target.deletingLastPathComponent().standardizedFileURL
                    else { return }
                    try self.transfer(oxi, to: target, expected: identity) {
                        current() && DirectoryIdentity(target.deletingLastPathComponent()) == directory
                            && originalPath.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == target.deletingLastPathComponent().standardizedFileURL
                    }
                    result = .replaced(bytes: candidate.size)
                }
            } catch { return }
        }
    }

    private func transfer(_ candidate: URL, to target: URL, expected: FileFingerprint?,
                                 current: () -> Bool = { true }) throws {
        guard let originalCandidate = FileFingerprint(at: candidate), current() else { throw CancellationError() }
        if let expected {
            guard chmod(candidate.path, expected.permissions) == 0, FileFingerprint(at: target) == expected, current() else { throw CancellationError() }
            do {
                try replace(target, candidate)
                return
            } catch {
                guard let file = FileFingerprint(at: candidate), file.device == originalCandidate.device, file.inode == originalCandidate.inode, file.size == originalCandidate.size,
                      file.seconds == originalCandidate.seconds, file.nanos == originalCandidate.nanos,
                      FileFingerprint(at: target) == expected, current() else { throw error }
            }
        } else {
            guard renamex_np(candidate.path, target.path, UInt32(RENAME_EXCL)) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return
        }
        guard rename(candidate.path, target.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
