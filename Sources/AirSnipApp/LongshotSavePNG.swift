import AirSnipCore
import AppKit

/// An original belongs to one page-save operation, including a quick-save retry in Save As.
final class LongshotSavePNG: @unchecked Sendable {
    struct IO {
        var clipboardWorkspace = PngSmartCompressor.makeClipboardWorkspace
        var resolveQuantizer = { PngSmartCompressor.resolveHelperBinary(named: "pngquant") }
        var writeClipboard: (NSPasteboard, NSPasteboardWriting) -> Bool = { $0.writeObjects([$1]) }
        var delivery = PNGFileDelivery.shared
        var workspace = { try ResourceWorkspace(root: FileManager.default.temporaryDirectory, prefix: "isnip-longshot-png-", ownership: .processLifetime) }
        var encode = LongshotOutput.writePNG
        var read = { (url: URL) in try Data(contentsOf: url) }
    }

    private enum Original {
        case unattempted, unavailable
        case ready(ResourceWorkspace, URL, FileFingerprint)
    }

    private let image: CGImage
    private let scale: Double
    private let files: IO
    private let lock = NSLock()
    private var original = Original.unattempted

    init(_ image: CGImage, scale: Double, files: IO) {
        self.image = image
        self.scale = ImageEncoder.effectiveScale(scale)
        self.files = files
    }

    private func preparedFile() throws -> (ResourceWorkspace, URL, FileFingerprint) {
        try lock.withLock { try prepareOriginal() }
    }

    private func prepareOriginal() throws -> (ResourceWorkspace, URL, FileFingerprint) {
        if case .unattempted = original {
            let workspace = try files.workspace()
            let url = workspace.url.appendingPathComponent("original.png")
            let fd = open(url.path, O_WRONLY | O_EXCL | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
            close(fd)
            original = .unavailable // From this line on, no format change or retry can call the encoder twice.
            try files.encode(image, scale, url)
            guard chmod(url.path, 0o600) == 0, let stamp = FileFingerprint(at: url),
                  stamp.size > 0, access(url.path, R_OK) == 0 else { throw CocoaError(.fileReadCorruptFile) }
            original = .ready(workspace, url, stamp)
        }
        guard case let .ready(workspace, url, stamp) = original, FileFingerprint(at: url) == stamp,
              access(url.path, R_OK) == 0 else { throw CocoaError(.fileReadCorruptFile) }
        return (workspace, url, stamp)
    }

    /// The clipboard lease keeps the same original alive independently of the save.
    func clipboardSource() throws -> DeferredClipboard.Source {
        let (owner, url, _) = try preparedFile()
        guard let source = DeferredClipboard.Source(validatingPNG: url, ownedBy: owner, scale: scale) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return source
    }

    @MainActor func publish(config: AirSnipConfig, to board: NSPasteboard, using clipboard: DeferredClipboard,
                            mode: DeferredClipboard.Mode?) {
        autoreleasepool {
            if let mode {
                guard let source = try? clipboardSource() else { return }
                clipboard.publish(source, to: board, config: config, mode: mode)
                return
            }
            _ = OutputService.copyImageToClipboard(image, backingScale: scale, config: config, to: board, encodePNG: { _, _ in
                let (_, url, stamp) = try self.preparedFile()
                let data = try self.files.read(url)
                guard data.count == stamp.size else { throw CocoaError(.fileReadCorruptFile) }
                return data
            }, resolveQuantizer: files.resolveQuantizer, clipboardWorkspace: files.clipboardWorkspace, readCandidate: files.read, write: files.writeClipboard, onPublished: nil)
        }
    }

    @MainActor
    func write(
        _ request: OutputService.ImageWriteRequest,
        onFinalCompressed: OutputService.OptimizationReply?,
        original: @escaping OutputService.OriginalReply
    ) {
        let target = request.target
        let scale = request.scale
        let quality = request.quality
        let permit = request.permit
        if request.format == .png {
            let optimizePNG = request.smartPngCompression
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    guard permit.isCurrent() else { throw CancellationError() }
                    let (_, url, stamp) = try self.preparedFile()
                    let source = PNGSource.encoded(url, width: self.image.width, height: self.image.height, stride: self.image.bytesPerRow,
                                                   scale: scale, original: stamp)
                    OutputService.deliverImage(
                        source,
                        target: target,
                        optimizePNG: optimizePNG,
                        quality: quality,
                        permit: permit,
                        delivery: self.files.delivery,
                        onFinalCompressed: onFinalCompressed,
                        original: original
                    )
                } catch {
                    RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { original(.failure(error)) } }
                }
            }
        } else {
            OutputService.deliverImage(
                .formatted(image, request.format, scale: scale),
                target: target,
                optimizePNG: false,
                quality: quality,
                permit: permit,
                delivery: files.delivery,
                onFinalCompressed: nil,
                original: original
            )
        }
    }
}
