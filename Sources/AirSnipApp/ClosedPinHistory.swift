import AirSnipCore
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct PinDisplayState: Codable {
    let frame: CGRect
    let baseSize: CGSize
    let backingScale: Double
    let zoomScale: CGFloat
    let preferredOpacity: CGFloat
    let effectiveWindowOpacity: CGFloat
    let showBorder: Bool
    let isClickThrough: Bool
    var imageOrigin: CGPoint? = nil
}

/// A same-volume clone, outside the public date directories. An open window never trusts
/// a public history path to continue representing its pixels.
final class PinBackup {
    let image: URL
    let text: URL?
    private let directory: URL
    init?(image: URL, text: URL?, privateRoot: URL) {
        let fm = FileManager.default
        directory = privateRoot.appendingPathComponent(UUID().uuidString)
        self.image = directory.appendingPathComponent("pin.png")
        self.text = text == nil ? nil : directory.appendingPathComponent("pin.txt")
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard clonefile(image.path, self.image.path, 0) == 0 else { throw CocoaError(.fileWriteUnknown) }
            if let text, let dest = self.text, clonefile(text.path, dest.path, 0) != 0 { throw CocoaError(.fileWriteUnknown) }
        } catch { try? fm.removeItem(at: directory); return nil }
    }
    deinit {
        let dir = directory
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: dir) }
    }
}

struct PinSnapshot {
    let image: CGImage
    let originalText: String?
    let displayState: PinDisplayState
    var backup: PinBackup? = nil
}

final class ClosedPinHistory: @unchecked Sendable {
    enum Failure {
        case savePin, trim, saveLimit
    }

    private struct HistoryRootIdentity: Codable, Hashable {
        let fileNumber: UInt64
        let volumeUUID: String?

        init?(at url: URL) {
            let directory = url.resolvingSymlinksInPath()
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path),
                  attributes[.type] as? FileAttributeType == .typeDirectory,
                  let number = attributes[.systemFileNumber] as? NSNumber,
                  directory.withUnsafeFileSystemRepresentation({ path in
                      guard let path else { return false }
                      return access(path, X_OK) == 0
                  }) else { return nil }
            fileNumber = number.uint64Value
            volumeUUID = (try? directory.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
        }
    }

    private struct FileID: Codable, Hashable {
        let dev: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int
        let adoptedLegacyFile: Bool?
        init?(_ url: URL, legacy: Bool = false) {
            adoptedLegacyFile = legacy ? true : nil
            guard let file = FileFingerprint(at: url) else { return nil }
            dev = file.device; inode = file.inode; size = off_t(file.size)
            seconds = file.seconds; nanos = file.nanos
        }
    }

    private struct PinFiles: Codable, Hashable {
        let dayDirectory: URL
        let id: UUID
        let baseName: String?
        let hasOriginalText: Bool
        let rootIdentity: HistoryRootIdentity?

        var isHistoryRootAvailable: Bool {
            let root = dayDirectory.deletingLastPathComponent()
            guard let identity = HistoryRootIdentity(at: root) else { return false }
            // Manifests from earlier builds recorded the directory path alone.
            return rootIdentity == nil || rootIdentity == identity
        }

        var imageID: FileID?
        var textID: FileID?
        func capturingIDs(legacy: Bool = false) -> Self {
            var files = self
            if imageID == nil || !legacy { files.imageID = FileID(imageURL, legacy: legacy) }
            if let textURL, textID == nil || !legacy { files.textID = FileID(textURL, legacy: legacy) }
            return files
        }

        var matches: Bool {
            func matches(_ expected: FileID?, at url: URL) -> Bool {
                guard let expected else { return true }
                guard let actual = FileID(url) else { return false }
                if expected.adoptedLegacyFile == true { return actual.dev == expected.dev && actual.inode == expected.inode }
                return actual == expected
            }
            return isHistoryRootAvailable && matches(imageID, at: imageURL)
                && (textURL.map { matches(textID, at: $0) } ?? true)
        }

        private var baseURL: URL {
            // Older manifests derived the filename from the record ID.
            dayDirectory.appending(component: baseName ?? "pin-\(id.uuidString)")
        }

        var imageURL: URL { baseURL.appendingPathExtension("png") }
        var textURL: URL? { hasOriginalText ? baseURL.appendingPathExtension("txt") : nil }
    }

    private struct Record: Codable {
        let files: PinFiles
        let displayState: PinDisplayState
        var target: PinFiles?
    }

    private struct Manifest: Codable {
        let records: [Record]
        // Register files before writing. Publishing a saved record takes its files off this list.
        // Retired records and unfinished writes stay listed until their files are removed.
        let cleanupCandidates: Set<PinFiles>

        private enum CodingKeys: String, CodingKey {
            case records
            case cleanupCandidates = "filesToRemove"
        }
    }

    /// The ledger lock protects counters only, never a queue hand-off or I/O. A transfer can
    /// wait behind settings or outlive eviction in the writer; both count its image exactly once.
    final class Ledger {
        private let lock = NSLock()
        private var assets: [ObjectIdentifier: (cost: Int, owners: Int)] = [:]
        var bytes: Int { lock.withLock { assets.values.reduce(0) { $0 + min(Int.max - $0, $1.cost) } } }
        func retain(_ image: CGImage) {
            lock.withLock {
                let id = ObjectIdentifier(image)
                let cost = PixelCost.bytes(width: image.width, height: image.height, stride: image.bytesPerRow) ?? Int.max
                assets[id] = (cost, (assets[id]?.owners ?? 0) + 1)
            }
        }
        func release(_ image: CGImage) {
            lock.withLock {
                let id = ObjectIdentifier(image)
                guard let item = assets[id] else { return }
                assets[id] = item.owners == 1 ? nil : (item.cost, item.owners - 1)
            }
        }
    }
    let ledger = Ledger()
    final class Transfer {
        let image: CGImage?
        let text: String?
        let backup: PinBackup?
        let displayState: PinDisplayState
        private let ledger: Ledger?
        init(_ snapshot: PinSnapshot, ledger: Ledger? = nil) {
            image = snapshot.backup == nil ? snapshot.image : nil
            text = snapshot.originalText
            backup = snapshot.backup
            displayState = snapshot.displayState
            self.ledger = ledger
            if let image { ledger?.retain(image) }
        }
        deinit { if let image { ledger?.release(image) } }
        func loadImage() -> CGImage? { image ?? backup.flatMap { ClosedPinHistory.readImageFile($0.image) } }
    }

    private final class PendingClose {
        let id = UUID()
        let transfer: Transfer
        private let root: () -> URL
        private let day: String
        private let name: String

        init(_ transfer: Transfer, root: @escaping () -> URL, date: Date) {
            self.transfer = transfer
            self.root = root
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = .current
            formatter.dateFormat = "yyyy-MM-dd"
            day = formatter.string(from: date)
            name = NameStyle.datetime.formatBaseName(date: date)
        }

        // Accessed only on the single writer. Freeze the original destination across retries.
        lazy var target: PinFiles = {
            let directory = root()
            return PinFiles(dayDirectory: directory.appendingPathComponent(day, isDirectory: true),
                            id: id, baseName: name, hasOriginalText: transfer.text != nil,
                            rootIdentity: HistoryRootIdentity(at: directory))
        }()
    }

    private enum Entry {
        case pending(PendingClose)
        case stored(Record)

        var id: UUID {
            switch self {
            case .pending(let close): return close.id
            case .stored(let record): return record.files.id
            }
        }
        var storedRecord: Record? {
            if case .stored(let record) = self { return record }
            return nil
        }
        var needsWrite: Bool {
            switch self {
            case .pending: return true
            case .stored(let record): return record.target != nil
            }
        }
    }

    private enum SnapshotReadResult {
        case loaded(PinSnapshot, files: PinFiles?)
        case rootUnavailable
        case unreadable
    }

    // The history queue owns the ordered entries and their manifest. Encoding one PNG at
    // a time on the write queue lets a pending pin still be restored directly from memory.
    private let queue = DispatchQueue(label: "io.zzusec.airsnip.closed-pin-history", qos: .userInitiated)
    private let writeQueue = DispatchQueue(label: "io.zzusec.airsnip.closed-pin-write", qos: .utility)
    private let readImage: (URL) -> CGImage?
    private let manifestURL: URL?
    private var legacySessions: LegacyPinHistorySessions?
    private var limit: Int
    private let offerLock = NSLock()
    private var eligibleIDs: Set<UUID> = []
    private var entries: [Entry] = [] {
        didSet {
            let ids = Set(entries.map { $0.id })
            offerLock.withLock { eligibleIDs = ids }
            failedIDs.formIntersection(ids)
        }
    }
    private var cleanupCandidates: Set<PinFiles> = []
    private var inFlightWrite: UUID?
    private var readingID: UUID?
    private var failedIDs = Set<UUID>()
    private var failureReported = false
    private var retiredFiles = Set<PinFiles>()
    private var restoreQueue: [() -> Void] = []
    private var restoring = false
    private let readQueue = DispatchQueue(label: "io.zzusec.isnip.history-read", qos: .userInitiated)
    private let privateRoot: URL
    var makeBackup: (URL, URL?, URL) -> PinBackup? = PinBackup.init(image:text:privateRoot:)
    var willEncode: (() -> Void)?
    var canCommitManifest: () -> Bool = { true }
    var beforeWrite: (() -> Void)?
    var canWrite: (URL) -> Bool = { _ in true }
    private var writeCompletions: [@MainActor () -> Void] = []
    @MainActor var onFailure: ((Failure) -> Void)?

    static func manifestURL(for configURL: URL) -> URL {
        configURL.deletingPathExtension().appendingPathExtension("pin-history.json")
    }

    init(configURL: URL?, limit: Int = AirSnipConfig.defaultPinHistoryLimit,
         readImage: @escaping (URL) -> CGImage? = ClosedPinHistory.readImageFile) {
        privateRoot = (configURL?.deletingPathExtension() ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            .appendingPathExtension("pin-assets")
        self.readImage = readImage
        manifestURL = configURL.map(Self.manifestURL(for:))
        self.limit = limit
        queue.async {
            self.load(configURL: configURL)
        }
    }

    private func load(configURL: URL?) {
        let legacyRegistryURL = configURL?.deletingPathExtension().appendingPathExtension("pin-history-sessions.json")
        legacySessions = LegacyPinHistorySessions(registryURL: legacyRegistryURL)
        guard let manifestURL, let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { return }
        entries = manifest.records.filter { $0.files.dayDirectory.isFileURL }.map { record in
            let files = record.files.isHistoryRootAvailable ? record.files.capturingIDs(legacy: true) : record.files
            return .stored(Record(files: files, displayState: record.displayState, target: record.target))
        }
        cleanupCandidates = manifest.cleanupCandidates.filter { $0.dayDirectory.isFileURL }
        cleanUnusedFiles()
        _ = enforceLimit()
        writeNext()
    }

    func remember(_ snapshots: [PinSnapshot], historyRoot: URL, closedAt: Date = Date()) {
        for snapshot in snapshots { remember(snapshot, historyRoot: historyRoot, closedAt: closedAt) }
    }

    func remember(_ snapshot: PinSnapshot, historyRoot: URL, closedAt: Date) {
        remember(Transfer(snapshot, ledger: ledger), root: { historyRoot }, closedAt: closedAt)
    }

    func remember(_ transfer: Transfer, root: @escaping () -> URL, closedAt: Date) {
        queue.async {
            guard self.limit > 0 else { return }
            if self.ledger.bytes >= PixelCost.budget { self.failedIDs.removeAll() }
            let entry = Entry.pending(PendingClose(transfer, root: root, date: closedAt))
            self.entries.append(entry)
            self.failureReported = !self.failedIDs.isEmpty && self.failureReported
            let excess = self.entries.count - self.limit
            if excess > 0 {
                self.retiredFiles.formUnion(self.entries.prefix(excess).compactMap { $0.storedRecord?.files })
                self.entries.removeFirst(excess)
                _ = self.persist()
            }
            self.writeNext()
        }
    }

    func updateLimit(to requested: Int, savingConfig: @escaping (Int) throws -> Void, completion: @escaping @MainActor (Int) -> Void) {
        queue.async {
            self.saveLimitChange(requested, save: savingConfig)
            let applied = self.limit
            Self.onMain { completion(applied) }
        }
    }

    private func saveLimitChange(_ requested: Int, save: (Int) throws -> Void) {
        let previous = limit
        // Retry a previously interrupted trim before allowing older history to become eligible.
        if requested > previous, !enforceLimit() {
            try? save(previous)
            return
        }
        do {
            // Startup also enforces the saved limit if a reduction is interrupted.
            try save(requested)
        } catch {
            report(.saveLimit)
            return
        }
        limit = requested
        if requested < previous, !enforceLimit() {
            limit = previous
            try? save(previous)
        }
    }

    private func enforceLimit() -> Bool {
        let excess = entries.count - limit
        guard excess > 0 else { return true }
        guard discard(entries.prefix(excess), keeping: Array(entries.dropFirst(excess))) else {
            report(.trim)
            return false
        }
        return true
    }

    func restoreLast(
        if shouldRestore: @escaping @MainActor (_ hasHistory: Bool) -> Bool,
        reserveOversized: @escaping @MainActor () -> Bool = { true },
        releaseOversized: @escaping @MainActor () -> Void = {},
        accept: @escaping @MainActor (PinSnapshot?) -> Bool,
        completion: @escaping @MainActor (_ restored: Bool, _ skippedUnreadable: Bool) -> Void
    ) {
        queue.async {
            self.failedIDs.removeAll()
            self.writeNext()
            _ = self.enforceLimit()
            if !self.cleanupCandidates.isEmpty || !self.retiredFiles.isEmpty { _ = self.persist() }
            let eligible = self.entries.suffix(self.limit).reversed().map { $0.id }
            self.restoreQueue.append {
                Self.onMain {
                    let proceed = shouldRestore(!eligible.isEmpty)
                    self.queue.async {
                        if proceed {
                            let request = RestoreRequest(reserveOversized: reserveOversized, releaseOversized: releaseOversized,
                                                         accept: accept, completion: completion)
                            self.offer(eligible[...], to: request, skipped: false)
                        }
                        else { self.finishRestore(false, false, completion) }
                    }
                }
            }
            self.startRestore()
        }
    }

    private func startRestore() {
        guard !restoring, !restoreQueue.isEmpty else { return }
        restoring = true
        restoreQueue.removeFirst()()
    }

    private func finishRestore(_ restored: Bool, _ skipped: Bool, _ completion: @escaping @MainActor (Bool, Bool) -> Void) {
        readingID = nil
        cleanUnusedFiles()
        Self.onMain { completion(restored, skipped) }
        restoring = false
        startRestore()
    }

    private struct RestoreRequest {
        let reserveOversized: @MainActor () -> Bool
        let releaseOversized: @MainActor () -> Void
        let accept: @MainActor (PinSnapshot?) -> Bool
        let completion: @MainActor (Bool, Bool) -> Void
    }

    private struct ReadPlan {
        var oversized = false
        let load: () -> SnapshotReadResult
    }

    private func offer(_ ids: ArraySlice<UUID>, to request: RestoreRequest, skipped: Bool) {
        guard let id = ids.first else { finishRestore(false, skipped, request.completion); return }
        guard let entry = entries.first(where: { $0.id == id }) else {
            offer(ids.dropFirst(), to: request, skipped: skipped); return
        }
        readingID = id
        readQueue.async {
            let plan = self.planRead(entry)
            func deliver() {
                let read = plan.load()
                Self.onMain {
                    // Release and accept in one main-thread turn, also on a stale or failed read.
                    if plan.oversized { request.releaseOversized() }
                    guard self.offerLock.withLock({ self.eligibleIDs.contains(id) }) else {
                        self.queue.async { self.offer(ids.dropFirst(), to: request, skipped: skipped) }
                        return
                    }
                    let snapshot: PinSnapshot?
                    if case .loaded(let pin, _) = read { snapshot = pin } else { snapshot = nil }
                    let accepted = request.accept(snapshot)
                    self.queue.async {
                        guard accepted else { self.finishRestore(false, skipped, request.completion); return }
                        switch read {
                        case .loaded(_, let verifiedFiles):
                            if let index = self.entries.firstIndex(where: { $0.id == id }) {
                                let entry = self.entries.remove(at: index)
                                if let files = verifiedFiles { self.retiredFiles.insert(files) }
                                if let files = entry.storedRecord?.files { self.retiredFiles.insert(files) }
                                if !self.persist() { self.report(.savePin) }
                            }
                            self.finishRestore(true, skipped, request.completion)
                        case .rootUnavailable: self.offer(ids.dropFirst(), to: request, skipped: skipped)
                        case .unreadable: self.offer(ids.dropFirst(), to: request, skipped: true)
                        }
                    }
                }
            }
            guard plan.oversized else { deliver(); return }
            Self.onMain {
                guard request.reserveOversized() else {
                    self.queue.async { self.finishRestore(false, skipped, request.completion) }
                    return
                }
                self.readQueue.async { deliver() }
            }
        }
    }

    func finishPendingWrites(enforcingLimit: Bool = false, completion: @escaping @MainActor () -> Void) {
        queue.async {
            if enforcingLimit { _ = self.enforceLimit() }
            self.writeCompletions.append(completion)
            self.writeNext()
        }
    }

    /// Prepare only the suffix which would survive a successful quit. Until the single
    /// manifest commit, neither the existing history nor the visible windows change.
    func prepareQuit(count: Int, root: @escaping () -> URL, date: Date,
                     snapshot: @escaping @MainActor (Int) -> PinSnapshot?,
                     completion: @escaping @MainActor (Bool) -> Void) {
        queue.async {
            self.failedIDs.removeAll()
            self.writeCompletions.append {
                self.queue.async {
                    let keep = min(count, self.limit)
                    let previous = Array(self.entries.suffix(max(0, self.limit - keep)))
                    guard previous.allSatisfy({ $0.storedRecord != nil }) else {
                        Self.onMain { completion(false) }; return
                    }
                    self.prepareWindow(at: count - keep, count: count, root: root, date: date,
                                       previous: previous, prepared: [], snapshot: snapshot, completion: completion)
                }
            }
            self.writeNext()
        }
    }

    private func prepareWindow(at index: Int, count: Int, root: @escaping () -> URL, date: Date, previous: [Entry], prepared: [Record],
                               snapshot: @escaping @MainActor (Int) -> PinSnapshot?,
                               completion: @escaping @MainActor (Bool) -> Void) {
        func abort() {
            for record in prepared { _ = Self.removeFiles(record.files) }
            Self.onMain { completion(false) }
        }
        if index == count {
            let proposed = previous + prepared.map { Entry.stored($0) }
            let keep = Set(previous.map { $0.id })
            let retired = entries.filter { !keep.contains($0.id) }.compactMap { $0.storedRecord?.files }
            guard saveAndApply(proposed, cleanupCandidates: cleanupCandidates.union(retired).union(retiredFiles)) else { abort(); return }
            retiredFiles.removeAll()
            cleanUnusedFiles()
            Self.onMain { completion(true) }
            return
        }
        Self.onMain {
            let current = snapshot(index)
            self.queue.async {
                guard let current else { abort(); return }
                let entry = Entry.pending(PendingClose(Transfer(current), root: root, date: date))
                self.writeQueue.async {
                    self.beforeWrite?()
                    let record = self.store(entry)
                    self.queue.async {
                        guard let record else { abort(); return }
                        self.prepareWindow(at: index + 1, count: count, root: root, date: date, previous: previous,
                                           prepared: prepared + [record], snapshot: snapshot, completion: completion)
                    }
                }
            }
        }
    }

    func retryCleanup() {
        queue.async { self.failedIDs.removeAll(); self.failureReported = false; _ = self.persist(); self.writeNext() }
    }

    private func report(_ failure: Failure) {
        Self.onMain { self.onFailure?(failure) }
    }

    private static func onMain(_ action: @escaping @MainActor () -> Void) {
        // AppKit can wait for a reply in a modal run loop during termination.
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated(action)
        }
    }

    static func ensureHistoryRootExists(_ historyRoot: URL, attributes: [FileAttributeKey: Any]? = nil) throws {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        if files.fileExists(atPath: historyRoot.path, isDirectory: &isDirectory), isDirectory.boolValue { return }
        try files.createDirectory(at: historyRoot, withIntermediateDirectories: false, attributes: attributes)
    }

    private func writeNext() {
        guard inFlightWrite == nil else { return }
        if let entry = entries.first(where: { $0.needsWrite && !failedIDs.contains($0.id) }) {
            let id = entry.id
            inFlightWrite = id
            writeQueue.async {
                self.beforeWrite?()
                let stored = self.store(entry)
                self.queue.async {
                    self.inFlightWrite = nil
                    if let index = self.entries.firstIndex(where: { $0.id == id }) {
                        if let stored {
                            var next = self.entries
                            next[index] = Entry.stored(stored)
                            let old = entry.storedRecord.map { [$0.files] } ?? []
                            if !self.saveAndApply(next, cleanupCandidates: self.cleanupCandidates.union(old)) {
                                self.retiredFiles.insert(stored.files)
                                self.failedIDs.insert(id)
                            }
                            if stored.target != nil { self.failedIDs.insert(id) }
                        } else { self.failedIDs.insert(id) }
                        if self.failedIDs.contains(id), !self.failureReported {
                            self.failureReported = true
                            self.report(.savePin)
                        }
                    } else if let stored { self.retiredFiles.insert(stored.files) }
                    _ = self.persist()
                    self.writeNext()
                }
            }
            return
        }
        guard !writeCompletions.isEmpty else { return }
        let completions = writeCompletions
        writeCompletions.removeAll()
        Self.onMain { completions.forEach { $0() } }
    }

    private func persist() -> Bool {
        guard saveAndApply(entries, cleanupCandidates: cleanupCandidates.union(retiredFiles)) else { return false }
        retiredFiles.removeAll()
        cleanUnusedFiles()
        return true
    }

    /// Perform heavy I/O on the writer, using private fallback only for a newly closed payload.
    private func store(_ entry: Entry) -> Record? {
        let intended: PinFiles
        let payload: Transfer
        switch entry {
        case .pending(let close):
            intended = close.target
            payload = close.transfer
            legacySessions?.cleanUp(in: intended.dayDirectory.deletingLastPathComponent())
        case .stored(let record):
            guard let target = record.target else { return nil }
            // This is a durable private retry, not an F3 open. Reuse its encoded files
            // without bringing another full decoded history asset above the soft watermark.
            guard let files = publish(target, stage: { temp, textTemp in
                guard record.files.matches else { return false }
                try FileManager.default.copyItem(at: record.files.imageURL, to: temp)
                if let text = record.files.textURL { try FileManager.default.copyItem(at: text, to: textTemp) }
                return record.files.matches
            }) else { return nil }
            return Record(files: files, displayState: record.displayState)
        }
        if let files = write(payload, target: intended) {
            return Record(files: files, displayState: payload.displayState)
        }
        let retry = PinFiles(dayDirectory: privateRoot.appendingPathComponent("retry"), id: intended.id, baseName: intended.id.uuidString,
                             hasOriginalText: intended.hasOriginalText, rootIdentity: nil)
        guard let files = write(payload, target: retry) else { return nil }
        return Record(files: files, displayState: payload.displayState, target: intended)
    }

    private func write(_ payload: Transfer, target: PinFiles) -> PinFiles? {
        publish(target) { temp, textTemp in
            if let backup = payload.backup, clonefile(backup.image.path, temp.path, 0) == 0 {
                if let text = backup.text, clonefile(text.path, textTemp.path, 0) != 0 { return false }
            } else {
                guard let image = payload.loadImage(),
                      let dest = CGImageDestinationCreateWithURL(temp as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
                self.willEncode?()
                CGImageDestinationAddImage(dest, image, nil)
                guard CGImageDestinationFinalize(dest) else { return false }
                if let text = payload.text { try text.write(to: textTemp, atomically: true, encoding: .utf8) }
            }
            return true
        }
    }

    private func publish(_ target: PinFiles, stage: (URL, URL) throws -> Bool) -> PinFiles? {
        let fm = FileManager.default
        let root = target.dayDirectory.deletingLastPathComponent()
        guard canWrite(root) else { return nil }
        do {
            try Self.ensureHistoryRootExists(root, attributes: [.posixPermissions: 0o700])
            guard let rootID = HistoryRootIdentity(at: root), target.rootIdentity == nil || target.rootIdentity == rootID else { return nil }
            try Self.ensureHistoryRootExists(target.dayDirectory, attributes: [.posixPermissions: 0o700])
            let temp = target.dayDirectory.appendingPathComponent(".pin-" + UUID().uuidString)
            defer { try? fm.removeItem(at: temp) }
            let textTemp = temp.appendingPathExtension("txt")
            defer { try? fm.removeItem(at: textTemp) }
            guard try stage(temp, textTemp) else { return nil }
            let base = target.baseName ?? target.id.uuidString
            var suffix = 1
            while true {
                let name = suffix == 1 ? base : "\(base)-\(suffix)"
                suffix += 1
                var files = PinFiles(dayDirectory: target.dayDirectory, id: target.id, baseName: name,
                                     hasOriginalText: target.hasOriginalText, rootIdentity: rootID)
                if fm.fileExists(atPath: target.dayDirectory.appendingPathComponent(name + ".txt").path) { continue }
                guard renamex_np(temp.path, files.imageURL.path, UInt32(RENAME_EXCL)) == 0 else { if errno == EEXIST { continue }; return nil }
                files.imageID = FileID(files.imageURL)
                if let textURL = files.textURL {
                    guard renamex_np(textTemp.path, textURL.path, UInt32(RENAME_EXCL)) == 0 else {
                        _ = Self.removeFile(at: files.imageURL, from: files)
                        return nil
                    }
                    files.textID = FileID(textURL)
                }
                return files
            }
        } catch { return nil }
    }

    private func discard(_ discarded: ArraySlice<Entry>, keeping next: [Entry]) -> Bool {
        let retiredFiles = discarded.compactMap { $0.storedRecord?.files }
        if retiredFiles.isEmpty {
            entries = next
            return true
        }
        guard saveAndApply(next, cleanupCandidates: cleanupCandidates.union(retiredFiles)) else { return false }
        cleanUnusedFiles()
        return true
    }

    private func cleanUnusedFiles() {
        let protected = Set(entries.compactMap { $0.storedRecord?.files })
        let removed = cleanupCandidates.filter { $0.id != inFlightWrite && $0.id != readingID && !protected.contains($0) && Self.removeFiles($0) }
        if !removed.isEmpty {
            _ = saveAndApply(entries, cleanupCandidates: cleanupCandidates.subtracting(removed))
        }
    }

    private func saveAndApply(_ next: [Entry], cleanupCandidates nextCleanupCandidates: Set<PinFiles>) -> Bool {
        if let manifestURL {
            guard canCommitManifest() else { return false }
            let manifest = Manifest(records: next.compactMap(\.storedRecord), cleanupCandidates: nextCleanupCandidates)
            do {
                try FileManager.default.createDirectory(at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(manifest).write(to: manifestURL, options: .atomic)
            } catch {
                return false
            }
        }
        entries = next
        cleanupCandidates = nextCleanupCandidates
        return true
    }

    private func planRead(_ entry: Entry) -> ReadPlan {
        switch entry {
        case .pending(let close):
            let transfer = close.transfer
            // These pixels already belong to one registered history asset; do not duplicate them.
            return ReadPlan {
                guard let image = transfer.loadImage() else { return .rootUnavailable }
                return .loaded(PinSnapshot(image: image, originalText: transfer.text,
                                           displayState: transfer.displayState, backup: transfer.backup), files: nil)
            }
        case .stored(let record):
            guard record.files.matches else { return ReadPlan { .rootUnavailable } }
            let files = record.files.capturingIDs()
            guard record.files.matches else { return ReadPlan { .rootUnavailable } }
            let backup = makeBackup(files.imageURL, files.textURL, privateRoot.appendingPathComponent("leases"))
            let cost = backup == nil ? Self.decodedCost(at: files.imageURL) : nil
            return ReadPlan(oversized: (cost ?? 0) > PixelCost.budget) {
                let owned = Record(files: files, displayState: record.displayState)
                if let snapshot = self.readStoredSnapshot(owned, backup: backup) { return .loaded(snapshot, files: files) }
                return files.isHistoryRootAvailable ? .unreadable : .rootUnavailable
            }
        }
    }

    private static func decodedCost(at url: URL) -> Int? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return PixelCost.decodedEstimate(source)
    }

    static func readImageFile(_ url: URL) -> CGImage? {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, options)
    }

    private func readStoredSnapshot(_ record: Record, backup: PinBackup? = nil) -> PinSnapshot? {
        guard record.files.matches else { return nil }
        // Decode from the immutable lease when available; a public file can be replaced while
        // the decoder is running. Across volumes no clone or byte-copy is attempted by F3.
        guard record.files.matches, let image = readImage(backup?.image ?? record.files.imageURL) else { return nil }
        var originalText: String?
        if let textURL = backup?.text ?? record.files.textURL {
            guard let text = try? String(contentsOf: textURL, encoding: .utf8) else { return nil }
            originalText = text
        }
        guard record.files.matches else { return nil }
        return PinSnapshot(image: image, originalText: originalText, displayState: record.displayState, backup: backup)
    }

    private static func removeFiles(_ files: PinFiles) -> Bool {
        let imageRemoved = removeFile(at: files.imageURL, from: files)
        let textRemoved = files.textURL.map { removeFile(at: $0, from: files) } ?? true
        return imageRemoved && textRemoved
    }

    private static func removeFile(at url: URL, from files: PinFiles) -> Bool {
        guard files.isHistoryRootAvailable else { return false }
        let expected = url == files.imageURL ? files.imageID : files.textID
        guard let expected, let actual = FileID(url) else {
            // No identity in an old cleanup record is not proof that a file there belongs to iSnip.
            return expected == nil || access(url.path, F_OK) != 0 && errno == ENOENT
        }
        guard actual.dev == expected.dev, actual.inode == expected.inode, actual.size == expected.size,
              actual.seconds == expected.seconds, actual.nanos == expected.nanos else { return true }
        return url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            if unlink(path) == 0 { return true }
            guard errno == ENOENT || errno == ENOTDIR else { return false }
            return files.isHistoryRootAvailable
        }
    }
}

private final class LegacyPinHistorySessions {
    private let registryURL: URL?
    private var registeredSessionDirectories: Set<URL> = []

    init(registryURL: URL?) {
        self.registryURL = registryURL
        if let registryURL, let data = try? Data(contentsOf: registryURL),
           let paths = try? JSONDecoder().decode(Set<URL>.self, from: data) {
            registeredSessionDirectories = paths.filter { url in
                url.isFileURL && UUID(uuidString: url.lastPathComponent) != nil
                    && url.deletingLastPathComponent().lastPathComponent == AirSnipConfig.defaultPinHistoryDirectoryName
            }
            removeSessionDirectories(registeredSessionDirectories)
        }
    }

    func cleanUp(in historyRoot: URL) {
        removeSessionDirectories(registeredSessionDirectories.filter {
            $0.deletingLastPathComponent() == historyRoot
        })
    }

    private func removeSessionDirectories(_ directories: Set<URL>) {
        let files = FileManager.default
        let previous = registeredSessionDirectories
        for sessionDirectory in directories {
            do {
                try files.removeItem(at: sessionDirectory)
                registeredSessionDirectories.remove(sessionDirectory)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // An unavailable volume may still contain the session directory when reconnected.
                if files.fileExists(atPath: sessionDirectory.deletingLastPathComponent().deletingLastPathComponent().path) {
                    registeredSessionDirectories.remove(sessionDirectory)
                }
            } catch {}
        }
        if previous != registeredSessionDirectories { try? saveRegistry(registeredSessionDirectories) }
    }

    private func saveRegistry(_ directories: Set<URL>) throws {
        guard let registryURL else { return }
        let files = FileManager.default
        if directories.isEmpty {
            if files.fileExists(atPath: registryURL.path) { try files.removeItem(at: registryURL) }
        } else {
            try files.createDirectory(at: registryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(directories).write(to: registryURL, options: .atomic)
        }
    }
}
