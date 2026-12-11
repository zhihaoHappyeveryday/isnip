import CoreGraphics
import Foundation

struct BlurGrid: Hashable {
    let source: UUID
    let region: PixelRect
    let radius: Int
    let scaleX: Double, scaleY: Double
    let phaseX: Double, phaseY: Double
    let originX: Double, originY: Double
    var fitted: Bool { max(scaleX, scaleY) < 0.7 }
    var width: Int { fitted ? max(1, Int(ceil(Double(region.width) * scaleX))) : region.width }
    var height: Int { fitted ? max(1, Int(ceil(Double(region.height) * scaleY))) : region.height }
}

struct PreviewTile: Hashable {
    let grid: BlurGrid
    let core: PixelRect

    func render(_ source: ImagePixelSource) -> CGImage? { render(PreviewRead(source)) }

    fileprivate func render(_ read: PreviewRead) -> CGImage? {
        let sx = Double(grid.width) / Double(grid.region.width), sy = Double(grid.height) / Double(grid.region.height)
        let rx = Double(grid.radius) * sx, ry = Double(grid.radius) * sy
        let haloX = Int(ceil(rx)) * 3, haloY = Int(ceil(ry)) * 3
        let window = PixelRect(x: core.x - haloX, y: core.y - haloY, width: core.width + 2 * haloX,
                               height: core.height + 2 * haloY).clamped(toWidth: grid.width, height: grid.height)
        guard BoxBlurEngine.fitsTile(window) else { return nil }
        let coreInWindow = PixelRect(x: core.x - window.x, y: core.y - window.y, width: core.width, height: core.height)
        let filtered: PixelBufferRGBA?
        if grid.fitted {
            let sample = CGRect(x: Double(grid.region.x) + Double(window.x) / sx,
                                y: Double(grid.region.y) + Double(window.y) / sy,
                                width: Double(window.width) / sx, height: Double(window.height) / sy)
            guard let pixels = read.take()?.sample(sample, width: window.width, height: window.height), read.current else { return nil }
            filtered = BoxBlurEngine.preview(pixels, radiusX: rx, radiusY: ry).cropped(to: coreInWindow)
        } else {
            let sample = PixelRect(x: grid.region.x + window.x, y: grid.region.y + window.y, width: window.width, height: window.height)
            guard let pixels = read.take()?.pixels(in: sample), read.current else { return nil }
            filtered = BoxBlurEngine.annotationTile(pixels, radius: grid.radius, core: coreInWindow)
        }
        // Detach the halo before caching, rather than charging only the visible part of its provider.
        return filtered?.makeCGImage()
    }
}

/// Cancellation releases an unstarted read without waiting for the worker. After the one
/// native read returns only detached pixels, not the old full-size source, are needed.
private final class PreviewRead {
    private let lock = NSLock()
    private var source: ImagePixelSource?
    private var cancelled = false
    init(_ source: ImagePixelSource) { self.source = source }
    var current: Bool { lock.withLock { !cancelled } }
    func take() -> ImagePixelSource? { lock.withLock { defer { source = nil }; return source } }
    func cancel() { lock.withLock { cancelled = true; source = nil } }
}

/// All control-plane methods run on the overlay thread. Only one tile can be off-thread;
/// a redraw replaces the remaining lightweight descriptions instead of queuing another raster job.
public final class BlurPreview {
    static let byteBudget = 16 * 1024 * 1024
    package enum MissingTile {
        case showSource
        case coverSource
    }

    public private(set) var sourceID: UUID
    private var invalidate: (CGRect) -> Void
    private let queue: DispatchQueue
    private let missingTile: MissingTile
    private let coveredObjectIDs: Set<UUID>?
    private var tiles: [PreviewTile: (image: CGImage, cost: Int, use: UInt64)] = [:]
    let textLayouts = AnnotationTextLayoutCache()

    private var use: UInt64 = 0
    private(set) var bytes = 0
    private typealias Job = (source: ImagePixelSource, rect: CGRect, demands: Set<Demand>)
    private var batch: [PreviewTile: Job] = [:]
    private var pending: [PreviewTile: Job] = [:]
    private var running: (PreviewTile, PreviewRead)?
    private var stopped = false

    public convenience init(sourceID: UUID = UUID(), invalidate: @escaping (CGRect) -> Void) {
        self.init(sourceID: sourceID, missingTile: .showSource, invalidate: invalidate)
    }

    package init(sourceID: UUID = UUID(), workerQueue: DispatchQueue? = nil, missingTile: MissingTile,
                 coveredObjectIDs: Set<UUID>? = nil, invalidate: @escaping (CGRect) -> Void) {
        self.sourceID = sourceID
        self.queue = workerQueue ?? DispatchQueue(label: "io.zzusec.isnip.blur-preview", qos: .userInitiated)
        self.missingTile = missingTile
        self.coveredObjectIDs = coveredObjectIDs
        self.invalidate = invalidate
    }

    func coversMissingTile(for objectID: UUID) -> Bool {
        missingTile == .coverSource && (coveredObjectIDs?.contains(objectID) ?? true)
    }

    struct Demand: Hashable { let bounds: ASRect; let radius: Double }
    private var scene: [Demand] = []
    private var selection: ASRect?
    private var displayTransform = CGAffineTransform.identity
    public func changeSource(invalidate: @escaping (CGRect) -> Void) {
        self.invalidate = invalidate
        textLayouts.removeAll()
        sourceID = UUID()
        tiles.removeAll()
        bytes = 0
        running?.1.cancel()
        scene.removeAll()
        pending.removeAll()
        batch.removeAll()
    }

    public func beginFrame(selection: ASRect, objects: [AnnotationObject], transform: CGAffineTransform = .identity) {
        let live = Set(objects.compactMap { object -> UUID? in
            if case .text = object.kind { return object.id }; return nil
        })
        textLayouts.retain(live)
        let demand: [Demand] = objects.compactMap { object in
            guard case .blur(let a, let b, let radius, _) = object.kind else { return nil }
            return Demand(bounds: .between(a, b), radius: radius)
        }
        let viewportChanged = self.selection != selection || displayTransform != transform
        if viewportChanged || demand != scene {
            if viewportChanged {
                pending.removeAll()
            } else {
                // Picking up one blur must not retire work for the other committed blurs.
                let remaining = Set(demand)
                pending = pending.filter { !$0.value.demands.isDisjoint(with: remaining) }
            }
            if let (key, read) = running, pending[key] == nil { read.cancel() }
            scene = demand
            self.selection = selection
            displayTransform = transform
        }
        batch.removeAll(keepingCapacity: true)
    }
    func request(_ tile: PreviewTile, source: ImagePixelSource, dest: CGRect, demands: Set<Demand> = []) -> CGImage? {
        use &+= 1
        if let hit = tiles[tile] {
            tiles[tile]?.use = use
            return hit.image
        }
        batch[tile, default: (source, dest, [])].demands.formUnion(demands)
        return nil
    }
    public func endFrame() {
        pending.merge(batch) { previous, latest in
            (latest.source, latest.rect, previous.demands.union(latest.demands))
        }
        batch.removeAll()
        schedule()
    }

    public func stop() {
        stopped = true
        textLayouts.removeAll()
        running?.1.cancel()
        tiles.removeAll()
        pending.removeAll()
        batch.removeAll()
        bytes = 0
    }

    private func schedule() {
        guard !stopped, running == nil, let (key, job) = pending.first else { return }
        let read = PreviewRead(job.source)
        running = (key, read)
        queue.async { [weak self] in
            let image = autoreleasepool { key.render(read) }
            DispatchQueue.main.async { [weak self] in self?.receive(image, for: key) }
        }
    }

    private func receive(_ image: CGImage?, for key: PreviewTile) {
        let accepted = running?.1.current == true
        running = nil
        if accepted, !stopped, let job = pending.removeValue(forKey: key), let image {
            let cost = image.bytesPerRow * image.height
            while bytes + cost > Self.byteBudget, let least = tiles.min(by: { $0.value.use < $1.value.use }) {
                bytes -= least.value.cost
                tiles.removeValue(forKey: least.key)
            }
            use &+= 1
            tiles[key] = (image, cost, use)
            bytes += cost
            invalidate(job.rect)
        }
        schedule()
    }
}

extension ImagePixelSource {
    func sample(_ area: CGRect, width: Int, height: Int) -> PixelBufferRGBA? {
        let bounds = area.integral.intersection(CGRect(x: 0, y: 0, width: self.width, height: self.height))
        guard let crop = image.cropping(to: bounds),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let sx = CGFloat(width) / area.width, sy = CGFloat(height) / area.height
        ctx.interpolationQuality = .high
        ctx.draw(crop, in: CGRect(x: (bounds.minX - area.minX) * sx, y: (area.maxY - bounds.maxY) * sy,
                                  width: bounds.width * sx, height: bounds.height * sy))
        return ctx.makeImage().flatMap(PixelBufferRGBA.init(cgImage:))
    }
}

extension BoxBlurEngine {
    /// Fractional edge weights, not a rounded-up one-display-pixel radius. The inner box sum is
    /// updated incrementally. The outer two samples contribute only the fractional remainder.
    static func preview(_ input: PixelBufferRGBA, radiusX: Double, radiusY: Double) -> PixelBufferRGBA {
        func pass(_ src: [UInt8], _ dst: inout [UInt8], radius: Double, vertical: Bool) {
            let r = Int(floor(radius)), fraction = radius - Double(r)
            let divisor = 2 * radius + 1
            let length = vertical ? input.height : input.width, lanes = vertical ? input.width : input.height
            let step = vertical ? input.width * 4 : 4
            for lane in 0..<lanes {
                let base = vertical ? lane * 4 : lane * input.width * 4
                for channel in 0..<4 {
                    func value(_ i: Int) -> Int { Int(src[base + max(0, min(length - 1, i)) * step + channel]) }
                    var sum = (-r...r).reduce(0) { $0 + value($1) }
                    for i in 0..<length {
                        let edges = value(i - r - 1) + value(i + r + 1)
                        dst[base + i * step + channel] = UInt8(clamping: Int(((Double(sum) + fraction * Double(edges)) / divisor).rounded()))
                        sum += value(i + r + 1) - value(i - r)
                    }
                }
            }
        }
        var src = input.rgba, dst = [UInt8](repeating: 0, count: src.count)
        for _ in 0..<3 {
            pass(src, &dst, radius: radiusX, vertical: false)
            pass(dst, &src, radius: radiusY, vertical: true)
        }
        return PixelBufferRGBA(width: input.width, height: input.height, rgba: src)
    }
}
