import CoreGraphics
import Darwin
import Foundation
import ImageIO
import AirSnipCore

enum BaseImageBacking {
    case raw(CGImage)
    case compressedPNG(Data)
}

struct PinAnnotationState {
    let assetID: UUID
    let pixelWidth: Int
    let pixelHeight: Int
    let pixelsPerPoint: CGSize
    var baseImage: BaseImageBacking
    var document: AnnotationDocument.Snapshot

    init(baseImage: CGImage, pixelsPerPoint: CGSize, document: AnnotationDocument.Snapshot) {
        assetID = UUID()
        pixelWidth = baseImage.width
        pixelHeight = baseImage.height
        self.pixelsPerPoint = pixelsPerPoint
        self.baseImage = .raw(baseImage)
        self.document = document
    }

    func matching(_ image: CGImage) -> Self? {
        guard pixelWidth == image.width, pixelHeight == image.height, !document.objects.isEmpty else { return nil }
        return self
    }
}

struct PinAnnotationOutput {
    let image: CGImage
    let state: PinAnnotationState?
}

/// Dropping a queued job releases its raster without waiting for earlier encodes.
final class PinBaseImageCompression: @unchecked Sendable {
    let assetID: UUID
    private let lock = NSLock()
    private var image: CGImage?
    private var cancelled = false

    init(assetID: UUID, image: CGImage) {
        self.assetID = assetID
        self.image = image
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            image = nil
        }
    }

    var isCancelled: Bool { lock.withLock { cancelled } }

    func encode(using encoder: (CGImage) -> Data?) -> Data? {
        let input = lock.withLock {
            defer { image = nil }
            return image
        }
        // ImageIO cannot interrupt an active encode, but cancellation stops validation and delivery.
        guard let input, !isCancelled, let data = encoder(input),
              PinBaseImagePNG.matches(data, image: input, valid: { !isCancelled }) else { return nil }
        return data
    }
}

/// A private, session-only store shared by the two owners of cold pin pixels.
final class PinColdStore: @unchecked Sendable {
    static let prefix = ".isnip-cold-pin-"

    final class File {
        let url: URL
        let oversized: Bool
        private let workspace: ResourceWorkspace
        private let identity: FileFingerprint

        fileprivate init(url: URL, workspace: ResourceWorkspace, identity: FileFingerprint, oversized: Bool) {
            self.url = url
            self.workspace = workspace
            self.identity = identity
            self.oversized = oversized
        }

        deinit {
            let url = url, identity = identity, workspace = workspace
            DispatchQueue.global(qos: .utility).async {
                withExtendedLifetime(workspace) {
                    if FileFingerprint(at: url) == identity { _ = unlink(url.path) }
                }
            }
        }

        fileprivate var isIntact: Bool { FileFingerprint(at: url) == identity }

        func decode() -> CGImage? {
            guard isIntact, let image = PinColdStore.decode(url), isIntact else { return nil }
            return image
        }

        func copy(to destination: URL) throws -> Bool {
            guard isIntact else { return false }
            if clonefile(url.path, destination.path, 0) != 0 {
                try FileManager.default.copyItem(at: url, to: destination)
            }
            return isIntact
        }
    }

    final class Write: @unchecked Sendable {
        private let lock = NSLock()
        private var image: CGImage?
        private var cancelled = false

        init(_ image: CGImage) { self.image = image }

        func cancel() {
            lock.withLock {
                cancelled = true
                image = nil
            }
        }

        fileprivate var isCancelled: Bool { lock.withLock { cancelled } }

        fileprivate func takeImage() -> CGImage? {
            lock.withLock {
                defer { image = nil }
                return image
            }
        }
    }

    private let root: URL
    private let writeQueue: DispatchQueue
    let readQueue = DispatchQueue(label: "io.zzusec.isnip.cold-pin-read", qos: .userInitiated)
    private weak var workspace: ResourceWorkspace? // Accessed only on the writer.

    init(root: URL, writeQueue: DispatchQueue) {
        self.root = root
        self.writeQueue = writeQueue
    }

    func write(_ job: Write, completion: @escaping @MainActor (File?) -> Void) {
        writeQueue.async {
            let file = autoreleasepool { self.store(job) }
            guard !job.isCancelled else { return }
            DispatchQueue.main.async { completion(file) }
        }
    }

    func read(_ file: File, completion: @escaping @MainActor (CGImage?) -> Void) {
        readQueue.async {
            let image = autoreleasepool { file.decode() }
            DispatchQueue.main.async { completion(image) }
        }
    }

    private func openWorkspace() throws -> ResourceWorkspace {
        if let workspace { return workspace }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let workspace = try ResourceWorkspace(root: root, prefix: Self.prefix)
        self.workspace = workspace
        return workspace
    }

    private func store(_ job: Write) -> File? {
        guard let image = job.takeImage(), !job.isCancelled,
              !image.bitmapInfo.contains(.floatComponents),
              [8, 16].contains(image.bitsPerComponent) else { return nil }
        do {
            let workspace = try openWorkspace()
            let url = workspace.url.appendingPathComponent(UUID().uuidString).appendingPathExtension("png")
            let stage = url.appendingPathExtension("partial")
            defer { _ = unlink(stage.path) }
            try ImageEncoder.writeOriginalPNG(image, scale: 1, to: stage)
            guard chmod(stage.path, 0o600) == 0,
                  let bytes = try? Data(contentsOf: stage, options: .alwaysMapped),
                  PinBaseImagePNG.matches(bytes, image: image, valid: { !job.isCancelled }),
                  let restored = Self.decode(stage),
                  Self.sameRaster(image, restored, valid: { !job.isCancelled }),
                  let identity = FileFingerprint(at: stage), !job.isCancelled,
                  renamex_np(stage.path, url.path, UInt32(RENAME_EXCL)) == 0 else { return nil }
            let cost = PixelCost.bytes(width: image.width, height: image.height, stride: image.bytesPerRow) ?? Int.max
            return File(url: url, workspace: workspace, identity: identity, oversized: cost > PixelCost.budget)
        } catch {
            return nil
        }
    }

    private static func decode(_ url: URL) -> CGImage? {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, options),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        return image
    }

    private static func sameRaster(_ original: CGImage, _ restored: CGImage, valid: () -> Bool) -> Bool {
        let width = original.width, height = original.height, depth = original.bitsPerComponent
        guard width == restored.width, height == restored.height, depth == restored.bitsPerComponent,
              let space = original.colorSpace, let decodedSpace = restored.colorSpace,
              space == decodedSpace || space.copyICCData().map({ $0 == decodedSpace.copyICCData() }) == true else { return false }
        let hasAlpha: (CGImage) -> Bool = {
            [.first, .last, .premultipliedFirst, .premultipliedLast].contains($0.alphaInfo)
        }
        guard hasAlpha(original) == hasAlpha(restored) else { return false }
        let alpha: CGImageAlphaInfo
        switch space.model {
        case .rgb: alpha = .premultipliedLast
        case .monochrome: alpha = hasAlpha(original) ? .premultipliedLast : .none
        default: return false
        }

        // Compare at original precision/color in small bands, not two more full rasters.
        let rows = min(height, 64)
        func band() -> CGContext? {
            CGContext(data: nil, width: width, height: rows, bitsPerComponent: depth,
                      bytesPerRow: 0, space: space, bitmapInfo: alpha.rawValue)
        }
        guard let lhs = band(), let rhs = band(), let lhsBytes = lhs.data, let rhsBytes = rhs.data else { return false }
        lhs.setBlendMode(.copy)
        rhs.setBlendMode(.copy)
        for y in stride(from: 0, to: height, by: rows) {
            let equal = autoreleasepool {
                let count = min(rows, height - y)
                let region = CGRect(x: 0, y: y, width: width, height: count)
                let destination = CGRect(x: 0, y: 0, width: width, height: rows)
                guard valid(), let a = original.cropping(to: region), let b = restored.cropping(to: region) else { return false }
                let drawRect = CGRect(x: 0, y: rows - count, width: width, height: count)
                lhs.clear(destination)
                rhs.clear(destination)
                lhs.draw(a, in: drawRect)
                rhs.draw(b, in: drawRect)
                return memcmp(lhsBytes, rhsBytes, lhs.bytesPerRow * count) == 0
            }
            if !equal { return false }
        }
        return valid()
    }
}
