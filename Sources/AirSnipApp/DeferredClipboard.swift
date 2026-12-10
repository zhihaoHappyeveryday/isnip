import AirSnipCore
import AppKit
import ImageIO

/// Candidate publication seam. The caller chooses prepared delivery or an experimentally
/// qualified promise; the regular copy actions still use ADR 0004 until 3C-03/08.
@MainActor
final class DeferredClipboard {
    enum Mode { case prepared, promised }

    /// An independent lease on the final (flattened) pixels, not the annotation base.
    /// Borrowers may retain it after the board changes. Cold loading is synchronous I/O.
    struct Source: Sendable {
        private enum Backing: Sendable {
            case hot(CGImage)
            case cold(ColdPNG)
        }

        // Both owners are immutable; the pin's file object (not its pathname)
        // keeps its private original and color-space restore data alive.
        private enum ColdOwner: @unchecked Sendable {
            case workspace(ResourceWorkspace)
            case pin(PinColdStore.File)
        }

        private struct ColdPNG: Sendable {
            let url: URL
            let owner: ColdOwner
            let stamp: FileFingerprint

            var intact: Bool { FileFingerprint(at: url) == stamp }
        }

        private let backing: Backing
        let width: Int
        let height: Int
        let scale: Double
        let estimatedBytes: Int

        init(_ image: CGImage, scale: Double) {
            backing = .hot(image)
            width = image.width
            height = image.height
            self.scale = ImageEncoder.effectiveScale(scale)
            estimatedBytes = PixelCost.bytes(width: width, height: height, stride: image.bytesPerRow) ?? Int.max
        }

        /// Validate once, where the private original is produced, before announcing a copy.
        /// The owner keeps the original alive; the producer must not rewrite it in place.
        init?(validatingPNG url: URL, ownedBy owner: ResourceWorkspace, scale: Double) {
            guard url.deletingLastPathComponent().standardizedFileURL == owner.url.standardizedFileURL else { return nil }
            self.init(validatingPNG: url, owner: .workspace(owner), scale: scale)
        }

        /// 3A holds the existing cold file lease, even when revealing or closing
        /// its pin would otherwise delete the original. Prepare on the cold-store lane.
        init?(borrowing original: PinColdStore.File, scale: Double) {
            self.init(validatingPNG: original.url, owner: .pin(original), scale: scale)
        }

        private init?(validatingPNG url: URL, owner: ColdOwner, scale: Double) {
            guard let stamp = FileFingerprint(at: url),
                  let geometry = StreamingPNG.validatedOriginal(url),
                  FileFingerprint(at: url) == stamp else { return nil }
            backing = .cold(ColdPNG(url: url, owner: owner, stamp: stamp))
            width = geometry.width
            height = geometry.height
            self.scale = ImageEncoder.effectiveScale(scale)
            estimatedBytes = geometry.estimatedBytes
        }

        var isCold: Bool {
            if case .cold = backing { return true }
            return false
        }

        func loadImage() -> CGImage? {
            switch backing {
            case .hot(let image): return image
            case .cold(let file):
                if case .pin(let original) = file.owner { return original.decode() }
                let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
                guard file.intact, let png = try? Data(contentsOf: file.url),
                      let original = CGImageSourceCreateWithData(png as CFData, nil),
                      let image = CGImageSourceCreateImageAtIndex(original, 0, options),
                      CGImageSourceGetStatusAtIndex(original, 0) == .statusComplete, file.intact else { return nil }
                return image
            }
        }

        fileprivate var canDeliver: Bool {
            guard UInt32(exactly: (ImageEncoder.dpiForBackingScale(scale) / 0.0254).rounded()) != nil else { return false }
            switch backing {
            case .hot(let image): return image.bitsPerComponent <= 16 && !image.bitmapInfo.contains(.floatComponents)
            case .cold(let file): return file.intact
            }
        }

        fileprivate var canPromise: Bool {
            switch backing {
            case .hot(let image): return StreamingPNG.acceptsRaster(image)
            case .cold: return true
            }
        }

        fileprivate func pngInMemory(_ compression: StreamingPNG.Compression) throws -> Data {
            switch backing {
            case .hot(let image):
                if StreamingPNG.acceptsRaster(image) {
                    return try StreamingPNG.rasterData(image, scale: scale, compression: compression)
                }
                let original = try ImageEncoder.encode(image, format: .png, scale: scale)
                try checkNativeDepth(CGImageSourceCreateWithData(original as CFData, nil), of: image)
                return try StreamingPNG.recompressedData(original, scale: scale, compression: compression)
            case .cold(let file) where file.intact:
                let data = try StreamingPNG.recompressedData(file.url, scale: scale, compression: compression)
                guard file.intact else { throw CocoaError(.fileReadCorruptFile) }
                return data
            default:
                throw ImageEncodingError.finalizeFailed
            }
        }

        fileprivate func writePNG(_ compression: StreamingPNG.Compression, to url: URL, in workspace: ResourceWorkspace) throws {
            switch backing {
            case .hot(let image):
                if StreamingPNG.acceptsRaster(image) {
                    try StreamingPNG.writeRaster(image, scale: scale, compression: compression, to: url)
                } else {
                    let original = workspace.url.appendingPathComponent("imageio.png")
                    defer { try? FileManager.default.removeItem(at: original) }
                    try ImageEncoder.writeOriginalPNG(image, scale: scale, to: original)
                    try checkNativeDepth(CGImageSourceCreateWithURL(original as CFURL, nil), of: image)
                    try StreamingPNG.recompress(original, scale: scale, compression: compression, to: url)
                }
            case .cold(let file):
                guard file.intact else { throw CocoaError(.fileReadCorruptFile) }
                try StreamingPNG.recompress(file.url, scale: scale, compression: compression, to: url)
                guard file.intact else { throw CocoaError(.fileReadCorruptFile) }
            }
        }
        private func checkNativeDepth(_ encoded: CGImageSource?, of image: CGImage) throws {
            guard let encoded, let props = CGImageSourceCopyPropertiesAtIndex(encoded, 0, nil) as? [CFString: Any],
                  (props[kCGImagePropertyDepth] as? Int ?? 0) >= image.bitsPerComponent else {
                throw ImageEncodingError.finalizeFailed
            }
        }
    }

    /// Optional same-copy recipe. Keep it out of the provider: consuming F3's draft
    /// must neither cancel public delivery nor keep the annotation base alive through it.
    enum Annotation {
        case hot(PinAnnotationState)
        case cold(PinColdStore.Draft)

        var recipe: PinAnnotationState.Recipe {
            switch self {
            case .hot(let state): state.recipe
            case .cold(let draft): draft.recipe
            }
        }

        var isCold: Bool {
            if case .cold = self { return true }
            return false
        }

        func load() -> PinAnnotationState? {
            switch self {
            case .hot(let state): state
            case .cold(let draft): draft.load()
            }
        }
    }

    struct Receipt: Equatable, Sendable {
        let version: OutputService.ClipboardVersion
        let copyID: OutputService.ClipboardCopyID
        let token: UUID
    }

    struct Lease {
        let receipt: Receipt
        let source: Source
        fileprivate(set) var annotation: Annotation?

        func loadPin() -> PinAnnotationOutput? {
            guard let image = source.loadImage() else { return nil }
            guard let annotation else { return PinAnnotationOutput(image: image, state: nil) }
            guard annotation.recipe.matches(image), let state = annotation.load(),
                  state.assetID == annotation.recipe.assetID, state.pixelsPerPoint == annotation.recipe.pixelsPerPoint else { return nil }
            return PinAnnotationOutput(image: image, state: state)
        }
    }

    private struct Promise {
        let board: NSPasteboard
        let version: OutputService.ClipboardVersion
        let delivery: Delivery
    }

    private var offered: (board: NSPasteboard, lease: Lease)?
    private var promises: [NSPasteboard.Name: Promise] = [:]
    private var accepting = true

    @discardableResult
    func publish(
        _ source: Source, annotation: Annotation? = nil, to board: NSPasteboard, config: AirSnipConfig,
        mode: Mode, onPublished: (() -> Void)? = nil
    ) -> OutputService.ClipboardPublication? {
        guard accepting else { return nil }
        let token = OutputService.beginClipboardPublication()
        prune()
        guard source.canDeliver else { return nil }
        let delivery = Delivery(source, compression: .init(config: config))
        let promised = mode == .promised && source.canPromise && delivery.hasDestination
        let item = NSPasteboardItem()
        if promised {
            let provider = Provider(delivery: delivery) { [weak self] in
                RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { self?.prune() } }
            }
            guard item.setDataProvider(provider, forTypes: [.png]) else { return nil }
        } else {
            guard let data = try? delivery.data(), item.setData(data, forType: .png) else { return nil }
        }

        guard accepting, OutputService.isCurrentClipboardPublication(token) else { return nil }
        let version = OutputService.ClipboardVersion(board, changeCount: board.clearContents())
        guard accepting, OutputService.isCurrentClipboardPublication(token), OutputService.ClipboardVersion(board) == version,
              board.writeObjects([item]), OutputService.ClipboardVersion(board) == version else { prune(); return nil }
        promises[board.name] = promised ? Promise(board: board, version: version, delivery: delivery) : nil
        guard accepting, OutputService.isCurrentClipboardPublication(token) else { return nil }
        let copyID = OutputService.directClipboardCopyID(version)
        let receipt = Receipt(version: version, copyID: copyID, token: token)
        let handoff = annotation.flatMap { candidate -> Annotation? in
            let recipe = candidate.recipe
            let editor = recipe.pixelsPerPoint
            // A fitted window editor can have different points-to-pixels ratios
            // from the final raster's physical clipboard scale.
            guard recipe.pixelWidth == source.width, recipe.pixelHeight == source.height, !recipe.document.objects.isEmpty,
                  editor.width.isFinite, editor.height.isFinite, editor.width > 0, editor.height > 0 else { return nil }
            return candidate
        }
        offered = (board, Lease(receipt: receipt, source: source, annotation: handoff))
        onPublished?()
        prune()
        guard offered?.lease.receipt == receipt else { return nil }
        if promised { delivery.warm() }
        return OutputService.ClipboardPublication(version: version, token: token, allowsAnnotationHandoff: true)
    }

    func borrow(from board: NSPasteboard) -> Lease? {
        prune()
        guard let offered, offered.board.name == board.name else { return nil }
        return offered.lease
    }

    func consumeAnnotation(_ receipt: Receipt) {
        if offered?.lease.receipt == receipt { offered?.lease.annotation = nil }
    }

    func prune() {
        if let offered, !OutputService.isCurrentClipboardPublication(offered.lease.receipt.token)
            || OutputService.ClipboardVersion(offered.board) != offered.lease.receipt.version {
            self.offered = nil
        }
        promises = promises.filter { OutputService.ClipboardVersion($0.value.board) == $0.value.version }
    }

    func beginQuit() {
        accepting = false
        offered = nil
    }

    func cancelQuit() { accepting = true }

    func fulfillBeforeQuit(_ attempt: QuitAttempt? = nil, _ completion: @escaping @MainActor (Bool) -> Void) {
        prune()
        let pending = promises.values.map { ($0.version, $0.delivery) }
        guard !pending.isEmpty else { completion(true); return }

        // Don't ask the server to consume a promise until the PNG is ready.
        // AppKit can remember an empty response for this entire board version.
        DispatchQueue.global(qos: .userInitiated).async {
            let prepared = pending.map { version, delivery in
                (version, attempt?.active != false && delivery.prepareForRequest())
            }
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    guard attempt?.active != false else { completion(false); return }
                    let verified = prepared.allSatisfy { version, ready in
                        let board = NSPasteboard(name: .init(version.pasteboardName))
                        guard OutputService.ClipboardVersion(board) == version else { return true }
                        guard ready else { return false }
                        // The provider has no encoding left to do and can respond
                        // directly, even when AppKit calls it on the main thread.
                        let png = board.data(forType: .png)
                        return OutputService.ClipboardVersion(board) != version || png?.isEmpty == false
                    }
                    completion(verified)
                }
            }
        }
    }

    // File preparation never touches AppKit or hops to main. Warm-up and any
    // readers serialize here, and reuse a completed file (not a second RGBA raster).
    private final class Delivery: @unchecked Sendable {
        private let queue = DispatchQueue(label: "io.zzusec.isnip.clipboard-png", qos: .userInitiated)
        private let source: Source
        private let compression: StreamingPNG.Compression
        private let workspace: ResourceWorkspace?
        private let url: URL?
        private enum Payload {
            case file(URL)
            case memory(Data)

            func read() throws -> Data {
                switch self {
                case .file(let url): try Data(contentsOf: url, options: .mappedIfSafe)
                case .memory(let bytes): bytes
                }
            }
        }

        private var prepared: Payload?
        var hasDestination: Bool { url != nil }

        init(_ source: Source, compression: StreamingPNG.Compression) {
            self.source = source
            self.compression = compression
            workspace = try? ResourceWorkspace(root: FileManager.default.temporaryDirectory, prefix: "isnip-clipboard-png-")
            url = workspace.flatMap { workspace in
                let path = workspace.url.appendingPathComponent("delivery.png")
                return FileManager.default.createFile(atPath: path.path, contents: nil, attributes: [.posixPermissions: 0o600]) ? path : nil
            }
        }

        func warm() { queue.async { [weak self] in _ = try? autoreleasepool { try self?.prepare() } } }

        func prepareForRequest() -> Bool {
            (try? queue.sync { try autoreleasepool { try prepare() } }) != nil
        }

        func data() throws -> Data {
            try queue.sync {
                try autoreleasepool {
                    try prepare().read()
                }
            }
        }

        private func prepare() throws -> Payload {
            if let prepared { return prepared }
            let payload = try encode()
            prepared = payload
            return payload
        }

        private func encode() throws -> Payload {
            if let workspace, let url {
                do {
                    let file = try FileHandle(forWritingTo: url)
                    try file.truncate(atOffset: 0)
                    try file.close()
                    try source.writePNG(compression, to: url, in: workspace)
                    return .file(url)
                } catch {
                    // The original remains leased. A disk fault can still deliver
                    // the same lossless stream using a single compressed buffer.
                }
            }
            return .memory(try source.pngInMemory(compression))
        }
    }

    private final class Provider: NSObject, NSPasteboardItemDataProvider {
        let delivery: Delivery
        let finished: () -> Void

        init(delivery: Delivery, finished: @escaping () -> Void) {
            self.delivery = delivery
            self.finished = finished
        }

        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            if type == .png, let png = try? delivery.data() { item.setData(png, forType: type) }
        }

        func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) { finished() }
    }
}
