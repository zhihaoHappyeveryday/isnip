import AirSnipCore
import AppKit

/// An original belongs to one page-save operation, including a quick-save retry in Save As.
@MainActor
final class LongshotSavePNG {
    struct IO {
        var resolveQuantizer = { PngSmartCompressor.resolveHelperBinary(named: "pngquant") }
        var writeClipboard: (NSPasteboard, NSPasteboardWriting) -> Bool = { $0.writeObjects([$1]) }
        var delivery = PNGFileDelivery.shared
        var workspace = { try ResourceWorkspace(root: FileManager.default.temporaryDirectory, prefix: "isnip-longshot-png-", ownership: .processLifetime) }
        var encode = ImageEncoder.writeOriginalPNG
        var read = { (url: URL) in try Data(contentsOf: url) }
    }

    private enum Original {
        case unattempted, unavailable
        case ready(ResourceWorkspace, URL, FileFingerprint)
    }

    private let image: CGImage
    private let scale: Double
    private let files: IO
    private var original = Original.unattempted

    init(_ image: CGImage, scale: Double, files: IO) {
        self.image = image
        self.scale = ImageEncoder.effectiveScale(scale)
        self.files = files
    }

    private func preparedFile() throws -> (URL, FileFingerprint) {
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
        guard case let .ready(_, url, stamp) = original, FileFingerprint(at: url) == stamp,
              access(url.path, R_OK) == 0 else { throw CocoaError(.fileReadCorruptFile) }
        return (url, stamp)
    }

    func publish(config: AirSnipConfig, to board: NSPasteboard) {
        autoreleasepool {
            OutputService.copyImageToClipboard(image, backingScale: scale, config: config, to: board, encodePNG: { _, _ in
                let (url, stamp) = try self.preparedFile()
                let data = try self.files.read(url)
                guard data.count == stamp.size else { throw CocoaError(.fileReadCorruptFile) }
                return data
            }, resolveQuantizer: files.resolveQuantizer, readCandidate: files.read, write: files.writeClipboard, onPublished: nil)
        }
    }

    func save(config: AirSnipConfig, forceDialog: Bool, chooseDestination: OutputService.ChooseSaveDestination,
              reportFailure: @MainActor (AirSnipConfig, Error) -> Void) -> OutputService.SaveResult {
        OutputService.attemptSave(for: image, backingScale: scale, config: config, forceDialog: forceDialog,
            chooseDestination: { settings in
                let selection = chooseDestination(settings)
                if selection?.format != .png { self.original = .unavailable }
                return selection
            }, write: { _, destination, format, _, smart, quality, completion in
                try self.write(to: destination, format: format, smartCompress: smart, quality: quality, onFinalCompressed: completion)
            }, reportFailure: { settings, error in
                self.original = .unavailable
                reportFailure(settings, error)
            })
    }

    private func write(to destination: URL, format: ExportImageFormat, smartCompress: Bool,
                       quality: PngCompressionQualityPreset,
                       onFinalCompressed: (@MainActor @Sendable (URL, PNGOptimizationOutcome) -> Void)?) throws {
        if format == .png {
            let (url, stamp) = try preparedFile()
            try OutputService.writePNG(.encoded(url, width: image.width, height: image.height, stride: image.bytesPerRow,
                                                scale: scale, original: stamp), to: destination, smartCompress: smartCompress,
                                       quality: quality, delivery: files.delivery, onFinalCompressed: onFinalCompressed)
        } else {
            try OutputService.writeEncodedImage(image, to: destination, format: format, scale: scale, smartCompress: smartCompress,
                                                quality: quality, onFinalCompressed: onFinalCompressed)
        }
    }
}
