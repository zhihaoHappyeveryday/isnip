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
    enum Failure: Equatable {
        case savePin, trim, saveLimit, manifestUnreadable
    }

    struct UnsavedSnapshot: Equatable {
        let pendingWriteCount: Int
        let unadjudicatedCount: Int
        let manifestUnreadable: Bool

        var unsavedClosedCount: Int { pendingWriteCount + unadjudicatedCount }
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
        init?(_ url: URL) {
            guard let file = FileFingerprint(at: url) else { return nil }
            dev = file.device; inode = file.inode; size = off_t(file.size)
            seconds = file.seconds; nanos = file.nanos
        }
    }

    private struct PinFiles: Codable, Hashable {
        let dayDirectory: URL
        let id: UUID
        let baseName: String
        let hasOriginalText: Bool
        let rootIdentity: HistoryRootIdentity?

        var isHistoryRootAvailable: Bool {
            let root = dayDirectory.deletingLastPathComponent()
            guard let identity = HistoryRootIdentity(at: root) else { return false }
            return rootIdentity == nil || rootIdentity == identity
        }

        var imageID: FileID?
        var textID: FileID?
        var matches: Bool {
            func matches(_ expected: FileID?, at url: URL) -> Bool {
                guard let expected else { return false }
                return FileID(url) == expected
            }
            return isHistoryRootAvailable && matches(imageID, at: imageURL)
                && (textURL.map { matches(textID, at: $0) } ?? true)
        }

        private var baseURL: URL {
            dayDirectory.appending(component: baseName)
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
        var effectiveLimit: Int?
        // Register files before writing. Publishing a saved record takes its files off this list.
        // Retired records and unfinished writes stay listed until their files are removed.
        let cleanupCandidates: Set<PinFiles>

        private enum CodingKeys: String, CodingKey {
            case records, effectiveLimit
            case cleanupCandidates = "filesToRemove"
        }
    }

    private struct Lossy<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws {
            value = try? Value(from: decoder)
        }
    }

    private struct TolerantManifest: Decodable {
        let records: Lossy<[Lossy<Record>]>?
        let effectiveLimit: Lossy<Int>?
        let cleanupCandidates: Lossy<[Lossy<PinFiles>]>?

        private enum CodingKeys: String, CodingKey {
            case records, effectiveLimit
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
        let cold: PinColdStore.File?
        let text: String?
        let backup: PinBackup?
        let displayState: PinDisplayState
        private let ledger: Ledger?

        convenience init(_ snapshot: PinSnapshot, ledger: Ledger? = nil) {
            self.init(image: snapshot.image, cold: nil, text: snapshot.originalText,
                      displayState: snapshot.displayState, backup: snapshot.backup, ledger: ledger)
        }

        init(image: CGImage?, cold: PinColdStore.File?, text: String?, displayState: PinDisplayState,
             backup: PinBackup?, ledger: Ledger?) {
            self.image = backup == nil ? image : nil
            self.cold = cold
            self.text = text
            self.backup = backup
            self.displayState = displayState
            self.ledger = ledger
            if let image = self.image { ledger?.retain(image) }
        }

        deinit { if let image { ledger?.release(image) } }

        func loadImage() -> CGImage? {
            image ?? cold?.decode() ?? backup.flatMap { ClosedPinHistory.readImageFile($0.image) }
        }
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
    private var unreadableManifest = false {
        didSet { syncUnsavedSnapshot() }
    }
    private var unadjudicatedCloses: [Entry] = [] {
        didSet { syncUnsavedSnapshot() }
    }
    private var pendingLimitReads: [@MainActor (Int) -> Void] = []
    private var limit: Int
    // Only the history queue compares/invalidates this proposal. A committed
    // limit change must never be overwritten by an older prepared window list.
    private weak var pendingQuitProposal: QuitAttempt?
    private let offerLock = NSLock()
    private var eligibleIDs: Set<UUID> = []
    private var _unsavedSnapshot = UnsavedSnapshot(pendingWriteCount: 0, unadjudicatedCount: 0, manifestUnreadable: false)
    private var entries: [Entry] = [] {
        didSet {
            let ids = Set(entries.map { $0.id })
            let snapshot = makeUnsavedSnapshot()
            offerLock.withLock {
                eligibleIDs = ids
                _unsavedSnapshot = snapshot
            }
            failedIDs.formIntersection(ids)
        }
    }

    var unsavedSnapshot: UnsavedSnapshot {
        offerLock.withLock { _unsavedSnapshot }
    }

    private func makeUnsavedSnapshot() -> UnsavedSnapshot {
        UnsavedSnapshot(
            pendingWriteCount: entries.reduce(0) { $0 + ($1.needsWrite ? 1 : 0) },
            unadjudicatedCount: unadjudicatedCloses.count,
            manifestUnreadable: unreadableManifest
        )
    }

    private func syncUnsavedSnapshot() {
        let snapshot = makeUnsavedSnapshot()
        offerLock.withLock { _unsavedSnapshot = snapshot }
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

    static func corruptBackupURL(for manifestURL: URL) -> URL {
        manifestURL.deletingPathExtension().appendingPathExtension("corrupt.json")
    }

    init(configURL: URL?, limit: Int = AirSnipConfig.defaultPinHistoryLimit,
         beforeLoad: @escaping () -> Void = {}, readImage: @escaping (URL) -> CGImage? = ClosedPinHistory.readImageFile) {
        privateRoot = (configURL?.deletingPathExtension() ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            .appendingPathExtension("pin-assets")
        self.readImage = readImage
        manifestURL = configURL.map(Self.manifestURL(for:))
        self.limit = AirSnipConfig.clampedPinHistoryLimit(limit)
        queue.async {
            beforeLoad()
            self.loadManifest()
        }
    }

    private func retryUnreadableManifest() {
        if unreadableManifest { loadManifest() }
    }

    private func loadManifest() {
        guard let manifestURL else { return }
        let data: Data
        do {
            data = try Data(contentsOf: manifestURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return
        } catch {
            if !unreadableManifest { report(.manifestUnreadable) }
            unreadableManifest = true
            return
        }
        let manifest: Manifest
        do {
            manifest = try JSONDecoder().decode(Manifest.self, from: data)
        } catch is DecodingError {
            guard let recovered = recoverManifest(from: data, at: manifestURL) else {
                if !unreadableManifest { report(.manifestUnreadable) }
                unreadableManifest = true
                return
            }
            manifest = recovered
        } catch {
            if !unreadableManifest { report(.manifestUnreadable) }
            unreadableManifest = true
            return
        }
        unreadableManifest = false
        if let authoritative = manifest.effectiveLimit { limit = AirSnipConfig.clampedPinHistoryLimit(authoritative) }
        let staged = unadjudicatedCloses
        unadjudicatedCloses.removeAll()
        entries = manifest.records.filter { $0.files.dayDirectory.isFileURL }.map(Entry.stored) + staged
        let reads = pendingLimitReads, effective = limit
        pendingLimitReads.removeAll()
        Self.onMain { reads.forEach { $0(effective) } }
        cleanupCandidates = manifest.cleanupCandidates.filter { $0.dayDirectory.isFileURL }
        cleanUnusedFiles()
        _ = enforceLimit()
        writeNext()
    }

    private func recoverManifest(from rawData: Data, at manifestURL: URL) -> Manifest? {
        guard canCommitManifest() else { return nil }
        let recovered: Manifest
        if let tolerant = try? JSONDecoder().decode(TolerantManifest.self, from: rawData),
           tolerant.records?.value != nil || tolerant.cleanupCandidates?.value != nil {
            let effectiveLimit = tolerant.effectiveLimit?.value.map(AirSnipConfig.clampedPinHistoryLimit) ?? limit
            let validRecords = (tolerant.records?.value ?? []).compactMap(\.value).filter { $0.files.dayDirectory.isFileURL }
            let validCleanup = Set((tolerant.cleanupCandidates?.value ?? []).compactMap(\.value).filter { $0.dayDirectory.isFileURL })
            recovered = Manifest(records: validRecords, effectiveLimit: effectiveLimit, cleanupCandidates: validCleanup)
        } else {
            recovered = Manifest(records: [], effectiveLimit: limit, cleanupCandidates: [])
        }
        let backupURL = Self.corruptBackupURL(for: manifestURL)
        do {
            let cleanData = try JSONEncoder().encode(recovered)
            try FileManager.default.createDirectory(at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try rawData.write(to: backupURL, options: .atomic)
            try cleanData.write(to: manifestURL, options: .atomic)
            NSLog("iSnip: auto-repaired closed pin manifest (backup: %@, kept %d records)", backupURL.lastPathComponent, recovered.records.count)
            return recovered
        } catch {
            return nil
        }
    }

    func remember(_ transfer: Transfer, root: @escaping () -> URL, closedAt: Date) {
        queue.async {
            let entry = Entry.pending(PendingClose(transfer, root: root, date: closedAt))
            if self.unreadableManifest {
                // The config copy is not authority to discard this transfer. Its pixels
                // remain owned and charged to the existing ledger until the manifest returns.
                self.unadjudicatedCloses.append(entry)
                self.retryUnreadableManifest()
                return
            }
            guard self.limit > 0 else { return }
            if self.ledger.bytes >= PixelCost.budget { self.failedIDs.removeAll() }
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

    func readEffectiveLimit(_ receive: @escaping @MainActor (Int) -> Void) {
        queue.async {
            if self.unreadableManifest { self.pendingLimitReads.append(receive); return }
            let effective = self.limit
            Self.onMain { receive(effective) }
        }
    }

    func updateLimit(to requested: Int, completion: @escaping @MainActor (Int) -> Void) {
        queue.async {
            self.retryUnreadableManifest()
            self.saveLimitChange(requested)
            let applied = self.limit
            Self.onMain { completion(applied) }
        }
    }

    private func saveLimitChange(_ value: Int) {
        let requested = AirSnipConfig.clampedPinHistoryLimit(value)
        let keep = Array(entries.suffix(requested))
        let retired = entries.dropLast(keep.count).compactMap { $0.storedRecord?.files }
        guard saveAndApply(keep, cleanupCandidates: cleanupCandidates.union(retired), newLimit: requested) else {
            report(.saveLimit)
            return
        }
        cleanUnusedFiles()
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
        restoreLast(whenReady: { hasHistory, proceed in proceed(shouldRestore(hasHistory)) },
                    reserveOversized: reserveOversized, releaseOversized: releaseOversized, accept: accept, completion: completion)
    }

    func restoreLast(
        whenReady: @escaping @MainActor (Bool, @escaping (Bool) -> Void) -> Void,
        reserveOversized: @escaping @MainActor () -> Bool,
        releaseOversized: @escaping @MainActor () -> Void,
        accept: @escaping @MainActor (PinSnapshot?) -> Bool,
        completion: @escaping @MainActor (Bool, Bool) -> Void
    ) {
        queue.async {
            self.retryUnreadableManifest()
            self.failedIDs.removeAll()
            self.writeNext()
            _ = self.enforceLimit()
            if !self.cleanupCandidates.isEmpty || !self.retiredFiles.isEmpty { _ = self.persist() }
            let eligible = self.entries.suffix(self.limit).reversed().map { $0.id }
            self.restoreQueue.append {
                Self.onMain {
                    whenReady(!eligible.isEmpty) { proceed in
                        self.queue.async {
                            guard proceed else { self.finishRestore(false, false, completion); return }
                            let request = RestoreRequest(reserveOversized: reserveOversized, releaseOversized: releaseOversized,
                                                         accept: accept, completion: completion)
                            self.offer(eligible[...], to: request, skipped: false)
                        }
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
    var beforeQuitCommit: @MainActor (@escaping () -> Void) -> Void = { $0() }

    func prepareQuit(count: Int, attempt: QuitAttempt = QuitAttempt(), preparedForCommit: @escaping @MainActor () -> Bool = { true }, root: @escaping () -> URL, date: Date,
                     snapshot: @escaping @MainActor (Int) -> PinSnapshot?,
                     completion: @escaping @MainActor (Bool) -> Void) {
        prepareQuit(count: count, attempt: attempt, preparedForCommit: preparedForCommit, root: root, date: date,
                    transfer: { snapshot($0).map { Transfer($0) } }, completion: completion)
    }

    func prepareQuit(count: Int, attempt: QuitAttempt, preparedForCommit: @escaping @MainActor () -> Bool, root: @escaping () -> URL, date: Date,
                     transfer: @escaping @MainActor (Int) -> Transfer?,
                     completion: @escaping @MainActor (Bool) -> Void) {
        queue.async {
            self.retryUnreadableManifest()
            if count == 0 && self.unadjudicatedCloses.isEmpty && !self.entries.contains(where: \.needsWrite) {
                Self.onMain {
                    guard attempt.active, preparedForCommit() else { completion(false); return }
                    self.beforeQuitCommit {
                        self.queue.async {
                            guard attempt.admit() else { Self.onMain { completion(false) }; return }
                            Self.onMain { completion(true) }
                        }
                    }
                }
                return
            }
            guard !self.unreadableManifest else { Self.onMain { completion(false) }; return }
            self.failedIDs.removeAll()
            self.writeCompletions.append {
                self.queue.async {
                    guard attempt.active else { Self.onMain { completion(false) }; return }
                    self.pendingQuitProposal = attempt
                    let keep = min(count, self.limit)
                    let previous = Array(self.entries.suffix(max(0, self.limit - keep)))
                    guard previous.allSatisfy({ $0.storedRecord != nil }) else {
                        Self.onMain { completion(false) }; return
                    }
                    self.prepareWindow(at: count - keep, count: count, attempt: attempt, ready: preparedForCommit, root: root, date: date,
                                       previous: previous, prepared: [], transfer: transfer, completion: completion)
                }
            }
            self.writeNext()
        }
    }

    private func prepareWindow(at index: Int, count: Int, attempt: QuitAttempt, ready: @escaping @MainActor () -> Bool, root: @escaping () -> URL, date: Date, previous: [Entry], prepared: [Record],
                               transfer: @escaping @MainActor (Int) -> Transfer?,
                               completion: @escaping @MainActor (Bool) -> Void) {
        func abort() {
            for record in prepared { _ = Self.removeFiles(record.files) }
            Self.onMain { completion(false) }
        }
        guard attempt.active, pendingQuitProposal === attempt else { abort(); return }
        if index == count {
            let proposed = previous + prepared.map { Entry.stored($0) }
            let keep = Set(previous.map { $0.id })
            let retired = entries.filter { !keep.contains($0.id) }.compactMap { $0.storedRecord?.files }
            Self.onMain {
                guard attempt.active, ready() else { self.queue.async { abort() }; return }
                self.beforeQuitCommit {
                    self.queue.async {
                        guard self.pendingQuitProposal === attempt,
                              self.saveAndApply(proposed, cleanupCandidates: self.cleanupCandidates.union(retired).union(self.retiredFiles),
                                              quitAttempt: attempt) else {
                            abort(); return
                        }
                        self.retiredFiles.removeAll()
                        Self.onMain { completion(true) }
                        self.cleanUnusedFiles()
                    }
                }
            }
            return
        }
        Self.onMain {
            let current = transfer(index)
            self.queue.async {
                guard let current else { abort(); return }
                let entry = Entry.pending(PendingClose(current, root: root, date: date))
                self.writeQueue.async {
                    self.beforeWrite?()
                    let record = self.store(entry)
                    self.queue.async {
                        guard let record else { abort(); return }
                        self.prepareWindow(at: index + 1, count: count, attempt: attempt, ready: ready, root: root, date: date, previous: previous,
                                           prepared: prepared + [record], transfer: transfer, completion: completion)
                    }
                }
            }
        }
    }

    func retryCleanup() {
        queue.async { self.retryUnreadableManifest(); self.failedIDs.removeAll(); self.failureReported = false; _ = self.persist(); self.writeNext() }
    }

    private func report(_ failure: Failure) {
        Self.onMain { self.onFailure?(failure) }
    }

    private static func onMain(_ action: @escaping @MainActor () -> Void) {
        // AppKit can wait for a reply in a modal run loop during termination.
        RunLoop.onMainCommon(action)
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
                if let cold = payload.cold {
                    guard try cold.copy(to: temp) else { return false }
                } else {
                    guard let image = payload.loadImage(),
                          let dest = CGImageDestinationCreateWithURL(temp as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
                    self.willEncode?()
                    CGImageDestinationAddImage(dest, image, nil)
                    guard CGImageDestinationFinalize(dest) else { return false }
                }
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
            let base = target.baseName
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

    private func saveAndApply(_ next: [Entry], cleanupCandidates nextCleanupCandidates: Set<PinFiles>, newLimit: Int? = nil,
                              quitAttempt: QuitAttempt? = nil) -> Bool {
        guard !unreadableManifest else { return false }
        if let manifestURL {
            guard canCommitManifest() else { return false }
            let manifest = Manifest(records: next.compactMap(\.storedRecord), effectiveLimit: newLimit ?? limit, cleanupCandidates: nextCleanupCandidates)
            do {
                try FileManager.default.createDirectory(at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(manifest)
                if let quitAttempt {
                    // Write the potentially slow body before admission; the only operation
                    // after winning against cancellation is the atomic publication itself.
                    var template = Array((manifestURL.path + ".XXXXXX").utf8CString)
                    let fd = mkstemp(&template)
                    guard fd >= 0 else { return false }
                    let staged = String(cString: template)
                    defer { _ = unlink(staged) }
                    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    try file.write(contentsOf: data)
                    try file.close()
                    guard quitAttempt.admit(), rename(staged, manifestURL.path) == 0 else { return false }
                } else {
                    try data.write(to: manifestURL, options: .atomic)
                }
            } catch {
                return false
            }
        } else if let quitAttempt, !quitAttempt.admit() { return false }
        if let newLimit, limit != newLimit {
            pendingQuitProposal = nil
            limit = newLimit
        }
        entries = next
        cleanupCandidates = nextCleanupCandidates
        return true
    }

    private func planRead(_ entry: Entry) -> ReadPlan {
        switch entry {
        case .pending(let close):
            let transfer = close.transfer
            // Pending hot pixels already belong to the ledger. A cold file is not a resident
            // asset or a history backup, so opening an oversized one needs the normal reservation.
            return ReadPlan(oversized: transfer.backup == nil && transfer.cold?.oversized == true) {
                guard let image = transfer.loadImage() else { return .rootUnavailable }
                return .loaded(PinSnapshot(image: image, originalText: transfer.text,
                                           displayState: transfer.displayState, backup: transfer.backup), files: nil)
            }
        case .stored(let record):
            let files = record.files
            guard files.matches else { return ReadPlan { .rootUnavailable } }
            let backup = makeBackup(files.imageURL, files.textURL, privateRoot.appendingPathComponent("leases"))
            let cost = backup == nil ? Self.decodedCost(at: files.imageURL) : nil
            return ReadPlan(oversized: (cost ?? 0) > PixelCost.budget) {
                if let snapshot = self.readStoredSnapshot(record, backup: backup) { return .loaded(snapshot, files: files) }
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
            // A cleanup record without a file identity cannot claim a file at that path.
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
