import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import AirSnipCore

enum BaseImageBacking {
    case raw(CGImage)
    case compressedPNG(Data)
}

struct PinAnnotationState {
    struct Recipe {
        let assetID: UUID
        let pixelWidth: Int
        let pixelHeight: Int
        let pixelsPerPoint: CGSize
        var document: AnnotationDocument.Snapshot
        // PNG assigns sRGB/gray to untagged device images. Preserve their original interpretation.
        var untaggedBaseSpace: CGColorSpace?

        func matches(_ image: CGImage) -> Bool {
            pixelWidth == image.width && pixelHeight == image.height && !document.objects.isEmpty
        }
    }

    private(set) var recipe: Recipe
    var baseImage: BaseImageBacking
    var assetID: UUID { recipe.assetID }
    var pixelWidth: Int { recipe.pixelWidth }
    var pixelHeight: Int { recipe.pixelHeight }
    var pixelsPerPoint: CGSize { recipe.pixelsPerPoint }
    var document: AnnotationDocument.Snapshot {
        get { recipe.document }
        set { recipe.document = newValue }
    }

    init(baseImage: CGImage, pixelsPerPoint: CGSize, document: AnnotationDocument.Snapshot) {
        recipe = Recipe(assetID: UUID(), pixelWidth: baseImage.width, pixelHeight: baseImage.height,
                        pixelsPerPoint: pixelsPerPoint, document: document)
        self.baseImage = .raw(baseImage)
    }

    fileprivate init(recipe: Recipe, baseImage: BaseImageBacking) {
        self.recipe = recipe
        self.baseImage = baseImage
    }

    func matching(_ image: CGImage) -> Self? { recipe.matches(image) ? self : nil }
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

    fileprivate struct RasterFormat {
        let untaggedSpace: CGColorSpace?

        // ImageIO owns the decoded backing. Copying its provider's pixels leaves
        // full-size, freed allocations in the malloc cache after the next spill.
        func decode(_ data: Data) -> CGImage? {
            let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, options),
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
            guard let untaggedSpace else { return image }
            return image.copy(colorSpace: untaggedSpace)
        }
    }

    fileprivate struct VerifiedPNG {
        let digest: SHA256.Digest
        let width: Int
        let height: Int
        let depth: Int
        let bitsPerPixel: Int
        let bytesPerRow: Int
        let colorSpace: CGColorSpace?
        let bitmapInfo: CGBitmapInfo
        let decodedBytes: Int

        init(digest: SHA256.Digest, decoded image: CGImage, originalStride: Int = 0) {
            self.digest = digest
            width = image.width
            height = image.height
            depth = image.bitsPerComponent
            bitsPerPixel = image.bitsPerPixel
            bytesPerRow = image.bytesPerRow
            colorSpace = image.colorSpace
            bitmapInfo = image.bitmapInfo
            // Allow for the decoder's expansion to four channels and aligned rows.
            let stride = max(originalStride, image.bytesPerRow, (width * 4 * ((depth + 7) / 8) + 63) & ~63)
            decodedBytes = PixelCost.bytes(width: width, height: height, stride: stride) ?? Int.max
        }
    }

    final class File {
        let url: URL
        let oversized: Bool
        var pixelWidth: Int { png.width }
        var pixelHeight: Int { png.height }
        let decodeCost: Int
        private let workspace: ResourceWorkspace
        private let identity: FileFingerprint
        private let png: VerifiedPNG
        fileprivate let format: RasterFormat

        fileprivate init(url: URL, workspace: ResourceWorkspace, identity: FileFingerprint, png: VerifiedPNG,
                         oversized: Bool, format: RasterFormat) {
            self.url = url
            self.workspace = workspace
            self.identity = identity
            self.png = png
            self.oversized = oversized
            self.format = format
            // Count the ImageIO data/provider and a transient decode copy as well
            // as the raster that will wait for installation on the main thread.
            let (bytes, overflow) = png.decodedBytes.addingReportingOverflow(identity.size)
            decodeCost = oversized || overflow || bytes > Int.max / 2 ? Int.max : bytes * 2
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
            guard let data = readPNG(), let image = format.decode(data), isIntact else { return nil }
            return image
        }

        func readPNG() -> Data? {
            // ImageIO may keep the encoded bytes. Read an owned snapshot, not a
            // mapping of a spill file which will be removed after reveal.
            guard isIntact, let data = try? Data(contentsOf: url), isIntact,
                  SHA256.hash(data: data) == png.digest else { return nil }
            return data
        }

        private final class DeferredPixels {
            let file: File
            private let lock = NSLock()
            private var data: CFData?

            init(file: File) { self.file = file }

            var hasDecoded: Bool { lock.withLock { data != nil } }

            func bytes() -> UnsafeRawPointer? {
                lock.withLock {
                    if data == nil {
                        data = autoreleasepool { file.decode()?.dataProvider?.data }
                    }
                    guard let data, CFDataGetLength(data) >= file.png.bytesPerRow * file.png.height else { return nil }
                    return CFDataGetBytePtr(data).map(UnsafeRawPointer.init)
                }
            }
        }

        fileprivate func deferredImage() -> CGImage? {
            guard isIntact, png.decodedBytes != Int.max, let space = png.colorSpace else { return nil }
            // Attach the lease to the *raster's* provider. An ImageIO source may
            // detach its encoded provider when it constructs the CGImage.
            let pixels = DeferredPixels(file: self)
            var callbacks = CGDataProviderDirectCallbacks(
                version: 0, getBytePointer: { info in
                    Unmanaged<DeferredPixels>.fromOpaque(info!).takeUnretainedValue().bytes()
                },
                releaseBytePointer: nil, getBytesAtPosition: nil,
                releaseInfo: { info in Unmanaged<DeferredPixels>.fromOpaque(info!).release() }
            )
            let info = Unmanaged.passRetained(pixels)
            guard let provider = CGDataProvider(directInfo: info.toOpaque(), size: off_t(png.bytesPerRow) * off_t(png.height),
                                                callbacks: &callbacks) else {
                info.release()
                return nil
            }
            let image = CGImage(width: pixelWidth, height: pixelHeight, bitsPerComponent: png.depth,
                                bitsPerPixel: png.bitsPerPixel, bytesPerRow: png.bytesPerRow, space: space,
                                bitmapInfo: png.bitmapInfo, provider: provider, decode: nil, shouldInterpolate: true,
                                intent: .defaultIntent)
            return pixels.hasDecoded ? nil : image
        }

        func copy(to destination: URL) throws -> Bool {
            guard isIntact else { return false }
            if clonefile(url.path, destination.path, 0) != 0 {
                try FileManager.default.copyItem(at: url, to: destination)
            }
            return isIntact
        }
    }

    struct Draft {
        let recipe: PinAnnotationState.Recipe
        let file: File

        func load() -> PinAnnotationState? {
            guard let data = file.readPNG(), autoreleasepool(invoking: {
                file.format.decode(data).map(recipe.matches) == true
            }) else { return nil }
            return PinAnnotationState(recipe: recipe, baseImage: .compressedPNG(data))
        }
    }

    struct Original {
        let raster: File
        let draft: Draft?

        var revealCost: Int {
            let (bytes, overflow) = raster.decodeCost.addingReportingOverflow(draft?.file.decodeCost ?? 0)
            return overflow ? Int.max : bytes
        }

        func loadPin() -> PinAnnotationOutput? {
            let state = draft?.load()
            guard draft == nil || state != nil, let image = raster.decode(),
                  state?.recipe.matches(image) != false else { return nil }
            return PinAnnotationOutput(image: image, state: state)
        }
    }

    struct PreviewProjection: Equatable {
        let pixels: CGRect
        let colorSpace: CGColorSpace

        init?(pixels: CGRect, colorSpace: CGColorSpace, image: CGImage) {
            // The area uses outward device pixels, not the window's minimum
            // size in points. Only pixel-aligned projections are prefiltered.
            let integral = pixels.integral
            guard let width = Int(exactly: integral.width), let height = Int(exactly: integral.height),
                  width > 0, height > 0 else { return nil }
            let (area, overflow) = width.multipliedReportingOverflow(by: height)
            let (original, originalOverflow) = image.width.multipliedReportingOverflow(by: image.height)
            guard !overflow, !originalOverflow, area <= original / 4, integral == pixels,
                  image.bitsPerComponent == 8, !image.bitmapInfo.contains(.floatComponents),
                  colorSpace.model == .rgb else { return nil }
            self.pixels = pixels
            self.colorSpace = colorSpace
        }

        fileprivate func render(_ image: CGImage) -> CGImage? {
            guard let context = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                            | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(origin: .zero, size: pixels.size))
            return context.makeImage()
        }
    }

    struct Preview {
        let image: CGImage
        let originalImage: CGImage
        let clipboardSource: DeferredClipboard.Source
    }

    struct Assets {
        var raster: File?
        var draft: Draft?
        var preview: Preview?

        var original: Original? { raster.map { Original(raster: $0, draft: draft) } }
    }

    final class Write: @unchecked Sendable {
        fileprivate struct Input {
            let raster: CGImage?
            let annotation: PinAnnotationState?
        }

        private let lock = NSLock()
        private var input: Input?
        private var cancelled = false
        let projection: PreviewProjection?
        let clipboardScale: Double

        init(raster: CGImage? = nil, annotation: PinAnnotationState? = nil, projection: PreviewProjection? = nil,
             clipboardScale: Double = 1) {
            input = Input(raster: raster, annotation: annotation)
            self.projection = projection
            self.clipboardScale = clipboardScale
        }

        func cancel() {
            lock.withLock {
                cancelled = true
                input = nil
            }
        }

        fileprivate var isCancelled: Bool { lock.withLock { cancelled } }

        fileprivate func takeInput() -> Input? {
            lock.withLock {
                defer { input = nil }
                return input
            }
        }
    }

    private let root: URL
    private let writeQueue: DispatchQueue
    let readQueue = DispatchQueue(label: "io.zzusec.isnip.cold-pin-read", qos: .userInitiated)
    private let revealQueue = DispatchQueue(label: "io.zzusec.isnip.cold-pin-reveal", qos: .userInitiated, attributes: .concurrent)
    private weak var workspace: ResourceWorkspace? // Accessed only on the writer.

    init(root: URL, writeQueue: DispatchQueue) {
        self.root = root
        self.writeQueue = writeQueue
    }

    func write(_ job: Write, encodeBase: @escaping (CGImage) -> Data?, completion: @escaping @MainActor (Assets?) -> Void) {
        writeQueue.async {
            let assets = autoreleasepool { self.store(job, encodeBase: encodeBase) }
            guard !job.isCancelled else { return }
            DispatchQueue.main.async { completion(assets) }
        }
    }

    func read<Value>(_ load: @escaping () -> Value?, completion: @escaping @MainActor (Value?) -> Void) {
        Self.read(on: readQueue, load, completion: completion)
    }

    func readForReveal(parallel: Bool, _ load: @escaping () -> PinAnnotationOutput?,
                       completion: @escaping @MainActor (PinAnnotationOutput?) -> Void) {
        Self.read(on: parallel ? revealQueue : readQueue, load, completion: completion)
    }

    private static func read<Value>(on queue: DispatchQueue, _ load: @escaping () -> Value?,
                                    completion: @escaping @MainActor (Value?) -> Void) {
        queue.async {
            let value = autoreleasepool { load() }
            DispatchQueue.main.async { completion(value) }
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

    private func store(_ job: Write, encodeBase: (CGImage) -> Data?) -> Assets? {
        guard let input = job.takeInput(), !job.isCancelled else { return nil }
        do {
            let workspace = try openWorkspace()
            var assets = Assets()
            if let image = input.raster {
                let format = RasterFormat(untaggedSpace: Self.untaggedSpace(of: image))
                let cost = PixelCost.bytes(width: image.width, height: image.height, stride: image.bytesPerRow) ?? Int.max
                assets.raster = try autoreleasepool {
                    try stage(in: workspace, job: job, format: format, oversized: cost > PixelCost.budget) { url in
                        guard Self.supportsPNG(image) else { return nil }
                        try ImageEncoder.writeOriginalPNG(image, scale: 1, to: url)
                        return Self.verifyPNG(url, against: image, job: job, format: format)
                    }
                }
                guard assets.raster != nil else { return nil }
            }
            if let annotation = input.annotation {
                var recipe = annotation.recipe
                if case .raw(let image) = annotation.baseImage {
                    recipe.untaggedBaseSpace = Self.untaggedSpace(of: image)
                }
                let format = RasterFormat(untaggedSpace: recipe.untaggedBaseSpace)
                guard let file = try stage(in: workspace, job: job, format: format, prepare: { url in
                    switch annotation.baseImage {
                    case .raw(let image):
                        guard Self.supportsPNG(image), let data = encodeBase(image), !job.isCancelled else { return nil }
                        try data.write(to: url)
                        return Self.verifyPNG(url, against: image, job: job, format: format)
                    case .compressedPNG(let data):
                        try data.write(to: url)
                        let stored = try Data(contentsOf: url, options: .alwaysMapped)
                        guard !job.isCancelled, stored == data, let image = format.decode(stored),
                              annotation.recipe.matches(image) else { return nil }
                        return VerifiedPNG(digest: SHA256.hash(data: stored), decoded: image)
                    }
                }) else { return nil }
                assets.draft = Draft(recipe: recipe, file: file)
            }
            if let projection = job.projection {
                guard !job.isCancelled, let raster = assets.raster, let image = input.raster,
                      let preview = projection.render(image), let original = raster.deferredImage(),
                      let source = DeferredClipboard.Source(borrowing: raster, scale: job.clipboardScale) else { return nil }
                assets.preview = Preview(image: preview, originalImage: original, clipboardSource: source)
            }
            return assets
        } catch {
            return nil
        }
    }

    private func stage(in workspace: ResourceWorkspace, job: Write, format: RasterFormat, oversized: Bool = false,
                       prepare: (URL) throws -> VerifiedPNG?) throws -> File? {
        let url = workspace.url.appendingPathComponent(UUID().uuidString).appendingPathExtension("png")
        let stage = url.appendingPathExtension("partial")
        defer { _ = unlink(stage.path) }
        guard !job.isCancelled, let png = try prepare(stage), !job.isCancelled, chmod(stage.path, 0o600) == 0,
              let identity = FileFingerprint(at: stage),
              renamex_np(stage.path, url.path, UInt32(RENAME_EXCL)) == 0 else { return nil }
        return File(url: url, workspace: workspace, identity: identity, png: png, oversized: oversized, format: format)
    }

    private static func supportsPNG(_ image: CGImage) -> Bool {
        !image.bitmapInfo.contains(.floatComponents) && [8, 16].contains(image.bitsPerComponent)
    }

    private static func untaggedSpace(of image: CGImage) -> CGColorSpace? {
        guard let space = image.colorSpace,
              space == CGColorSpaceCreateDeviceRGB() || space == CGColorSpaceCreateDeviceGray() else { return nil }
        return space
    }

    private static func verifyPNG(_ url: URL, against image: CGImage, job: Write, format: RasterFormat) -> VerifiedPNG? {
        guard let bytes = try? Data(contentsOf: url, options: .alwaysMapped),
              PinBaseImagePNG.matches(bytes, image: image, valid: { !job.isCancelled }), !job.isCancelled,
              let restored = format.decode(bytes),
              sameRaster(image, restored, valid: { !job.isCancelled }) else { return nil }
        return VerifiedPNG(digest: SHA256.hash(data: bytes), decoded: restored, originalStride: image.bytesPerRow)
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

        // Compare at original precision/color using two bands, not two more full rasters.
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
                guard valid(), let sourceBand = original.cropping(to: region),
                      let restoredBand = restored.cropping(to: region) else { return false }
                let destination = CGRect(x: 0, y: 0, width: width, height: rows)
                let drawRect = CGRect(x: 0, y: rows - count, width: width, height: count)
                lhs.clear(destination)
                rhs.clear(destination)
                lhs.draw(sourceBand, in: drawRect)
                rhs.draw(restoredBand, in: drawRect)
                return memcmp(lhsBytes, rhsBytes, lhs.bytesPerRow * count) == 0
            }
            if !equal { return false }
        }
        return valid()
    }
}
