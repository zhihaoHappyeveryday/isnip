import CoreGraphics
import Foundation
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
