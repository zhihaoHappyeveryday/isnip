import CoreGraphics
import Darwin
import Foundation

private struct FileIdentity: Hashable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) { device = info.st_dev; inode = info.st_ino }
    init(_ file: FileFingerprint) { device = file.device; inode = file.inode }
}

private final class Directory {
    let fd: Int32
    let identity: FileIdentity
    init(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { close(descriptor); throw CocoaError(.fileReadUnknown) }
        fd = descriptor
        identity = FileIdentity(info)
    }
    deinit { close(fd) }
    func stillNames(_ url: URL) -> Bool {
        var info = stat()
        return stat(url.path, &info) == 0 && FileIdentity(info) == identity
    }
    func file(_ name: String) -> FileFingerprint? {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        return FileFingerprint(info)
    }
}

/// A panel decision is about this directory entry before confirmation, not whatever
/// happens to occupy its path by the time encoding finishes.
package struct SaveTarget {
    package enum Policy { case exclusiveCreate, replaceVerified(FileFingerprint) }
    package let url: URL
    package let policy: Policy
    fileprivate let parent: FileIdentity?
    fileprivate let numbered: Bool

    package static func quick(_ url: URL) -> Self {
        Self(url: url, policy: .exclusiveCreate, parent: nil, numbered: true)
    }

    package func creatingNewFile(at candidate: URL) -> Self? {
        guard let parent, candidate.deletingLastPathComponent() == url.deletingLastPathComponent() else { return nil }
        return Self(url: candidate, policy: .exclusiveCreate, parent: parent, numbered: false)
    }

    package static func inspect(_ url: URL) -> Self? {
        guard let dir = try? Directory(url.deletingLastPathComponent()) else { return nil }
        var info = stat()
        let status = fstatat(dir.fd, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW)
        if status == 0, let existing = FileFingerprint(info) {
            return Self(url: url, policy: .replaceVerified(existing), parent: dir.identity, numbered: false)
        }
        guard status == -1 && errno == ENOENT else { return nil }
        return Self(url: url, policy: .exclusiveCreate, parent: dir.identity, numbered: false)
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
    case formatted(CGImage, ExportImageFormat, scale: Double)
    case encoded(URL, width: Int, height: Int, stride: Int, scale: Double, original: FileFingerprint? = nil)

    fileprivate var dimensions: (width: Int, height: Int, stride: Int) {
        switch self {
        case .image(let image, _), .formatted(let image, _, _): return (image.width, image.height, image.bytesPerRow)
        case .encoded(_, let width, let height, let stride, _, _): return (width, height, stride)
        }
    }

    fileprivate func prepare(at url: URL, clone: (URL, URL) -> Bool, valid: () -> Bool) throws {
        switch self {
        case .image(let image, let scale):
            try ImageEncoder.encode(image, format: .png, scale: scale).write(to: url)
        case .formatted(let image, let format, let scale):
            try ImageEncoder.encode(image, format: format, scale: scale).write(to: url)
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
        // Only accessed on commits. Outstanding replaces and optimization tickets are
        // keyed by the kernel identity, never an application-normalized filename.
        var versions: [FileIdentity: UUID] = [:]
    }
    private struct WeakGate { weak var gate: Gate? }
    private let lock = NSLock()
    private var gates: [FileIdentity: WeakGate] = [:]
    private let admissions = DispatchQueue(label: "io.zzusec.isnip.png-paths", qos: .userInitiated)
    private let supervisor: HelperSupervisor
    var cloneOriginal = cloneRegularFile
    package var helper: (String) -> URL? = PngSmartCompressor.resolveHelperBinary(named:)
    var renameEntry: (Int32, String, Int32, String, UInt32) -> Int32 = { renameatx_np($0, $1, $2, $3, $4) }
    var beforeFinalCommit: (() -> Void)?
    var deadline: () -> DispatchTime = { .now() + .seconds(15) }

    private let workspace: (URL, String) throws -> ResourceWorkspace
    init(supervisor: HelperSupervisor = .shared, workspace: @escaping (URL, String) throws -> ResourceWorkspace = {
        try ResourceWorkspace(root: $0, prefix: $1)
    }) {
        self.supervisor = supervisor
        self.workspace = workspace
    }

    package convenience init(registry: URL, supervisor: HelperSupervisor = .shared) {
        self.init(supervisor: supervisor, workspace: { try ResourceWorkspace(root: $0, prefix: $1, registry: registry) })
    }

    private func gate(for url: FileIdentity) -> Gate {
        lock.withLock {
            if let existing = gates[url]?.gate { return existing }
            gates = gates.filter { $0.value.gate != nil }
            let gate = Gate()
            gates[url] = WeakGate(gate: gate)
            return gate
        }
    }

    package func save(_ source: PNGSource, target: SaveTarget, optimize: Bool, quality: PngCompressionQualityPreset,
                      isCurrent: @escaping () -> Bool = { true }, original: @escaping (Result<URL, Error>) -> Void,
                      finished: ((PNGOptimizationOutcome) -> Void)? = nil) {
        admissions.async {
            do {
                let parent = target.url.deletingLastPathComponent()
                if target.numbered { try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true) }
                let directory = try Directory(parent)
                guard target.parent == nil || directory.identity == target.parent else { throw CocoaError(.fileWriteNoPermission) }
                let gate = self.gate(for: directory.identity)
                let version = UUID()
                if case .replaceVerified(let file) = target.policy {
                    gate.commits.sync { gate.versions[FileIdentity(file)] = version }
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let work = try self.workspace(parent, ".isnip-prepare-")
                        let staging = try Directory(work.url)
                        let prepared = work.url.appendingPathComponent("original")
                        try source.prepare(at: prepared, clone: self.cloneOriginal, valid: isCurrent)
                        let commit = { (staging: Directory, file: URL) throws -> (URL, FileFingerprint) in
                            try gate.commits.sync {
                                var url = target.url
                                var suffix = 2
                                while true {
                                    do {
                                        let stamp = try self.transfer(file.lastPathComponent, from: staging, to: url, directory: directory,
                                                                    policy: target.policy, gate: gate, version: version, current: isCurrent)
                                        return (url, stamp)
                                    } catch let error as POSIXError where target.numbered && error.code == .EEXIST {
                                        let stem = target.url.deletingPathExtension().lastPathComponent
                                        url = parent.appendingPathComponent("\(stem)-\(suffix)").appendingPathExtension(target.url.pathExtension)
                                        suffix += 1
                                    }
                                }
                            }
                        }
                        let delivered: (URL, FileFingerprint)
                        do { delivered = try commit(staging, prepared) }
                        catch let error as POSIXError where error.code == .EXDEV {
                            guard directory.stillNames(parent) else { throw error }
                            let local = try self.workspace(parent, ".isnip-transfer-")
                            let localDirectory = try Directory(local.url)
                            let copy = local.url.appendingPathComponent("original")
                            try copyRegularFile(prepared, to: copy, valid: isCurrent)
                            guard let stamp = FileFingerprint(at: prepared), chmod(copy.path, stamp.permissions) == 0 else { throw error }
                            delivered = try withExtendedLifetime(local) { try commit(localDirectory, copy) }
                        }
                        withExtendedLifetime(work) {}
                        let (url, identity) = delivered
                        let ticket = optimize ? self.optimizationTicket(for: source, pngBytes: identity.size) : nil
                        original(.success(url))
                        if let ticket {
                            self.dispatchOptimization(target: url, directory: directory, identity: identity, gate: gate,
                                                      version: version, ticket: ticket, quality: quality, finished: finished)
                        } else if optimize {
                            finished?(.keptOriginal)
                        }
                    } catch { original(.failure(error)) }
                }
            } catch { original(.failure(error)) }
        }
    }

    private func optimizationTicket(for source: PNGSource, pngBytes: Int) -> HelperSupervisor.Ticket? {
        let size = source.dimensions
        guard let pixels = PixelCost.bytes(width: size.width, height: size.height, stride: size.stride),
              let weight = Self.weight(pixels, pngBytes) else { return nil }
        return supervisor.admit(.file(weight), deadline: deadline())
    }

    static func weight(_ bitmapBytes: Int, _ pngBytes: Int) -> Int? {
        let (u, a) = bitmapBytes.multipliedReportingOverflow(by: 2)
        let (p, b) = pngBytes.multipliedReportingOverflow(by: 3)
        let (sum, c) = u.addingReportingOverflow(p)
        return a || b || c || sum <= 0 ? nil : sum
    }

    private func dispatchOptimization(target: URL, directory: Directory, identity: FileFingerprint, gate: Gate, version: UUID,
                                      ticket: HelperSupervisor.Ticket, quality: PngCompressionQualityPreset,
                                      finished: ((PNGOptimizationOutcome) -> Void)?) {
        DispatchQueue.global(qos: .utility).async {
            let current = { ticket.valid }
            var result = PNGOptimizationOutcome.keptOriginal
            defer { finished?(result) }
            do {
                guard current(), FileFingerprint(at: target) == identity else { return }
                let work = try self.workspace(target.deletingLastPathComponent(), ".isnip-optimize-")
                ticket.workspace = work
                let staging = try Directory(work.url)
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
                      self.supervisor.run(tool, arguments: PngSmartCompressor.optimizeArguments(input: best, output: oxi),
                                          ticket: ticket, until: ticket.deadline),
                      acceptable(oxi), let candidate = FileFingerprint(at: oxi) else { return }
                self.beforeFinalCommit?()
                try gate.commits.sync {
                    guard staging.file(oxi.lastPathComponent) == candidate else { return }
                    _ = try self.transfer(oxi.lastPathComponent, from: staging, to: target, directory: directory,
                                          policy: .replaceVerified(identity), gate: gate, version: version, current: current)
                    result = .replaced(bytes: candidate.size)
                }
            } catch { return }
        }
    }

    private func transfer(_ name: String, from staging: Directory, to url: URL, directory: Directory, policy: SaveTarget.Policy,
                          gate: Gate, version: UUID, current: () -> Bool) throws -> FileFingerprint {
        let flags: UInt32
        switch policy {
        case .exclusiveCreate: flags = UInt32(RENAME_EXCL)
        case .replaceVerified(let original):
            guard gate.versions[FileIdentity(original)] == version, directory.file(url.lastPathComponent) == original,
                  fchmodat(staging.fd, name, original.permissions, 0) == 0 else { throw CocoaError(.fileWriteNoPermission) }
            flags = 0
        }
        guard let candidate = staging.file(name), directory.stillNames(url.deletingLastPathComponent()), current() else { throw CancellationError() }
        guard renameEntry(staging.fd, name, directory.fd, url.lastPathComponent, flags) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        gate.versions[FileIdentity(candidate)] = version
        // Use the prepared inode, not a new path lookup which could name an external replacement.
        return candidate
    }
}
