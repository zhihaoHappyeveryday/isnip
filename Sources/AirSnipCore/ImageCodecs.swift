import Accelerate
import Darwin
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

public enum ExportImageFormat: String, Codable, CaseIterable, Sendable {
    case png
    case jpeg
    case webp

    public var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        case .webp: return "webp"
        }
    }

    public var displayName: String {
        switch self {
        case .png: return "PNG"
        case .jpeg: return "JPEG"
        case .webp: return "WebP"
        }
    }
}

public struct PixelRect: Equatable, Hashable, Codable, Sendable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = max(0, width)
        self.height = max(0, height)
    }

    public var maxX: Int { x + width }
    public var maxY: Int { y + height }
    public var isEmpty: Bool { width <= 0 || height <= 0 }

    public func clamped(toWidth maxW: Int, height maxH: Int) -> PixelRect {
        let x0 = max(0, min(maxW, x))
        let y0 = max(0, min(maxH, y))
        let x1 = max(x0, min(maxW, x + width))
        let y1 = max(y0, min(maxH, y + height))
        return PixelRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }
}

public struct RGBAColor: Equatable, Hashable, Codable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8
    public var a: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public init(hex: UInt32, alpha: UInt8 = 255) {
        self.r = UInt8((hex >> 16) & 0xFF)
        self.g = UInt8((hex >> 8) & 0xFF)
        self.b = UInt8(hex & 0xFF)
        self.a = alpha
    }

    public var hexString: String {
        String(format: "#%02X%02X%02X", r, g, b)
    }

    public var rgbString: String {
        "\(r), \(g), \(b)"
    }

    public var cgColor: CGColor {
        CGColor(
            srgbRed: CGFloat(r) / 255.0,
            green: CGFloat(g) / 255.0,
            blue: CGFloat(b) / 255.0,
            alpha: CGFloat(a) / 255.0
        )
    }
}

public struct PixelBufferRGBA: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public var rgba: [UInt8] // Top-down, non-premultiplied RGBA, 4 bytes per pixel

    public init(width: Int, height: Int, rgba: [UInt8]) {
        precondition(width > 0 && height > 0 && rgba.count == width * height * 4)
        self.width = width
        self.height = height
        self.rgba = rgba
    }

    public init?(cgImage: CGImage) {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &buf,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        // Unpremultiply partially transparent pixels so lossless codecs preserve exact straight RGBA
        let total = w * h
        for i in 0..<total {
            let a = buf[i * 4 + 3]
            if a > 0 && a < 255 {
                let af = Int(a)
                buf[i * 4] = UInt8(min(255, (Int(buf[i * 4]) * 255 + af / 2) / af))
                buf[i * 4 + 1] = UInt8(min(255, (Int(buf[i * 4 + 1]) * 255 + af / 2) / af))
                buf[i * 4 + 2] = UInt8(min(255, (Int(buf[i * 4 + 2]) * 255 + af / 2) / af))
            }
        }
        self.width = w
        self.height = h
        self.rgba = buf
    }

    public func pixel(x: Int, y: Int) -> RGBAColor {
        let cx = max(0, min(width - 1, x))
        let cy = max(0, min(height - 1, y))
        let idx = (cy * width + cx) * 4
        return RGBAColor(r: rgba[idx], g: rgba[idx + 1], b: rgba[idx + 2], a: rgba[idx + 3])
    }

    public func cropped(to rect: PixelRect) -> PixelBufferRGBA? {
        let r = rect.clamped(toWidth: width, height: height)
        guard !r.isEmpty else { return nil }
        var out = [UInt8](repeating: 0, count: r.width * r.height * 4)
        let rowBytes = r.width * 4
        for row in 0..<r.height {
            let srcStart = ((r.y + row) * width + r.x) * 4
            let dstStart = row * rowBytes
            out[dstStart..<(dstStart + rowBytes)] = rgba[srcStart..<(srcStart + rowBytes)]
        }
        return PixelBufferRGBA(width: r.width, height: r.height, rgba: out)
    }

    public func makeCGImage() -> CGImage? {
        var premul = rgba
        let total = width * height
        for i in 0..<total {
            let a = Int(premul[i * 4 + 3])
            if a < 255 {
                if a == 0 {
                    premul[i * 4] = 0
                    premul[i * 4 + 1] = 0
                    premul[i * 4 + 2] = 0
                } else {
                    premul[i * 4] = UInt8((Int(premul[i * 4]) * a + 127) / 255)
                    premul[i * 4 + 1] = UInt8((Int(premul[i * 4 + 1]) * a + 127) / 255)
                    premul[i * 4 + 2] = UInt8((Int(premul[i * 4 + 2]) * a + 127) / 255)
                }
            }
        }
        let data = Data(premul) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

/// Three-pass O(1)-per-pixel separable box blur approximating a true Gaussian kernel on CPU.
public enum BoxBlurEngine {
    static let tileWorkingBudget = 32 * 1024 * 1024

    // A tile's packed input plus at most three more rasters (sampling, scalar
    // passes or encoding a detached core). The final output canvas isn't a tile.
    static func fitsTile(_ window: PixelRect) -> Bool {
        window.width * window.height * 4 <= tileWorkingBudget / 4
    }

    static func annotationTile(_ source: PixelBufferRGBA, radius: Int, core: PixelRect) -> PixelBufferRGBA? {
        accelerated(source, radius: radius, core: core) ?? blur(source, radius: radius).cropped(to: core)
    }

    /// Six-pass vImage box blur on arm64 (0/255 diff vs `blur`), falling back to scalar `blur`.
    package static func blurAccelerated(_ source: PixelBufferRGBA, radius: Int) -> PixelBufferRGBA {
        accelerated(source, radius: radius) ?? blur(source, radius: radius)
    }

    // vImage rounds each 1-D pass to the nearest byte, just like the scalar
    // passes. A single 2-D box would lose that intermediate rounding.
    static func accelerated(_ source: PixelBufferRGBA, radius: Int, core: PixelRect? = nil) -> PixelBufferRGBA? {
        #if arch(arm64)
        let radius = max(1, min(96, radius))
        let kernel = UInt32(radius * 2 + 1)
        let bytes = source.rgba.count
        let full = PixelRect(x: 0, y: 0, width: source.width, height: source.height)
        let core = core?.clamped(toWidth: full.width, height: full.height) ?? full
        guard fitsTile(full), !core.isEmpty else { return nil }

        // After each pass, keep only the halo the *remaining* passes can read.
        // Offsets are relative to the preceding window, so a true image edge
        // still clamps to the same pixel as the full scalar convolution.
        typealias Pass = (input: PixelRect, output: PixelRect, horizontal: Bool)
        var window = full
        let passes: [Pass] = (0..<6).map { axis in
            let x = radius * ((5 - axis) / 2), y = radius * ((6 - axis) / 2)
            let next = PixelRect(x: core.x - x, y: core.y - y, width: core.width + 2 * x, height: core.height + 2 * y)
                .clamped(toWidth: source.width, height: source.height)
            defer { window = next }
            return (window, next, axis.isMultiple(of: 2))
        }
        let flags = vImage_Flags(kvImageEdgeExtend | kvImageDoNotTile)
        func convolve(_ pass: Pass, from input: UnsafeMutableRawPointer?, to output: UnsafeMutableRawPointer?,
                      scratch: UnsafeMutableRawPointer?, flags: vImage_Flags) -> vImage_Error {
            var src = vImage_Buffer(data: input, height: vImagePixelCount(pass.input.height),
                                    width: vImagePixelCount(pass.input.width), rowBytes: pass.input.width * 4)
            var dst = vImage_Buffer(data: output, height: vImagePixelCount(pass.output.height),
                                    width: vImagePixelCount(pass.output.width), rowBytes: pass.output.width * 4)
            return vImageBoxConvolve_ARGB8888(&src, &dst, scratch, vImagePixelCount(pass.output.x - pass.input.x),
                                               vImagePixelCount(pass.output.y - pass.input.y),
                                               pass.horizontal ? 1 : kernel, pass.horizontal ? kernel : 1, nil, flags)
        }
        let scratchSizes = passes.map { convolve($0, from: nil, to: nil, scratch: nil, flags: flags | vImage_Flags(kvImageGetTempBufferSize)) }
        guard scratchSizes.allSatisfy({ $0 >= 0 }), let scratchBytes = scratchSizes.max(), scratchBytes <= tileWorkingBudget - 3 * bytes,
              let scratch = malloc(max(1, scratchBytes)) else { return nil }
        defer { free(scratch) }

        var ping = [UInt8](repeating: 0, count: bytes)
        var pong = ping
        let success = source.rgba.withUnsafeBytes { original in
            ping.withUnsafeMutableBytes { between in
                pong.withUnsafeMutableBytes { result in
                    var input = UnsafeMutableRawPointer(mutating: original.baseAddress)
                    for pass in passes {
                        let output = pass.horizontal ? between.baseAddress : result.baseAddress
                        guard convolve(pass, from: input, to: output, scratch: scratch, flags: flags) == kvImageNoError else { return false }
                        input = output
                    }
                    return true
                }
            }
        }
        guard success else { return nil }
        pong.removeLast(bytes - core.width * core.height * 4)
        return PixelBufferRGBA(width: core.width, height: core.height, rgba: pong)
        #else
        return nil
        #endif
    }

    public static func blur(_ source: PixelBufferRGBA, radius: Int) -> PixelBufferRGBA {
        let r = max(1, min(96, radius))
        var src = source.rgba
        var dst = [UInt8](repeating: 0, count: src.count)
        let w = source.width
        let h = source.height

        for _ in 0..<3 {
            horizontalPass(src: src, dst: &dst, width: w, height: h, radius: r)
            verticalPass(src: dst, dst: &src, width: w, height: h, radius: r)
        }
        return PixelBufferRGBA(width: w, height: h, rgba: src)
    }

    private static func horizontalPass(src: [UInt8], dst: inout [UInt8], width: Int, height: Int, radius: Int) {
        let kernel = radius * 2 + 1
        src.withUnsafeBufferPointer { sPtr in
            dst.withUnsafeMutableBufferPointer { dPtr in
                guard let sb = sPtr.baseAddress, let db = dPtr.baseAddress else { return }
                for y in 0..<height {
                    let rowOffset = y * width * 4
                    var sumR = 0, sumG = 0, sumB = 0, sumA = 0
                    for k in -radius...radius {
                        let cx = max(0, min(width - 1, k)) * 4 + rowOffset
                        sumR += Int(sb[cx])
                        sumG += Int(sb[cx + 1])
                        sumB += Int(sb[cx + 2])
                        sumA += Int(sb[cx + 3])
                    }
                    for x in 0..<width {
                        let outIdx = rowOffset + x * 4
                        db[outIdx] = UInt8((sumR + radius) / kernel)
                        db[outIdx + 1] = UInt8((sumG + radius) / kernel)
                        db[outIdx + 2] = UInt8((sumB + radius) / kernel)
                        db[outIdx + 3] = UInt8((sumA + radius) / kernel)

                        let removeX = max(0, x - radius) * 4 + rowOffset
                        let addX = min(width - 1, x + radius + 1) * 4 + rowOffset
                        sumR += Int(sb[addX]) - Int(sb[removeX])
                        sumG += Int(sb[addX + 1]) - Int(sb[removeX + 1])
                        sumB += Int(sb[addX + 2]) - Int(sb[removeX + 2])
                        sumA += Int(sb[addX + 3]) - Int(sb[removeX + 3])
                    }
                }
            }
        }
    }

    private static func verticalPass(src: [UInt8], dst: inout [UInt8], width: Int, height: Int, radius: Int) {
        let kernel = radius * 2 + 1
        let stride = width * 4
        src.withUnsafeBufferPointer { sPtr in
            dst.withUnsafeMutableBufferPointer { dPtr in
                guard let sb = sPtr.baseAddress, let db = dPtr.baseAddress else { return }
                for x in 0..<width {
                    let colOffset = x * 4
                    var sumR = 0, sumG = 0, sumB = 0, sumA = 0
                    for k in -radius...radius {
                        let cy = max(0, min(height - 1, k)) * stride + colOffset
                        sumR += Int(sb[cy])
                        sumG += Int(sb[cy + 1])
                        sumB += Int(sb[cy + 2])
                        sumA += Int(sb[cy + 3])
                    }
                    for y in 0..<height {
                        let outIdx = y * stride + colOffset
                        db[outIdx] = UInt8((sumR + radius) / kernel)
                        db[outIdx + 1] = UInt8((sumG + radius) / kernel)
                        db[outIdx + 2] = UInt8((sumB + radius) / kernel)
                        db[outIdx + 3] = UInt8((sumA + radius) / kernel)

                        let removeY = max(0, y - radius) * stride + colOffset
                        let addY = min(height - 1, y + radius + 1) * stride + colOffset
                        sumR += Int(sb[addY]) - Int(sb[removeY])
                        sumG += Int(sb[addY + 1]) - Int(sb[removeY + 1])
                        sumB += Int(sb[addY + 2]) - Int(sb[removeY + 2])
                        sumA += Int(sb[addY + 3]) - Int(sb[removeY + 3])
                    }
                }
            }
        }
    }
}

public enum ImageEncodingError: LocalizedError {
    case invalidImage
    case destinationCreationFailed
    case finalizeFailed
    case webpDimensionsExceeded(width: Int, height: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidImage:
            return L10n.tr("无效图像数据", "Invalid image data")
        case .destinationCreationFailed:
            return L10n.tr("无法创建编码器", "Failed to create image encoder")
        case .finalizeFailed:
            return L10n.tr("写入图像失败", "Failed to write image data")
        case .webpDimensionsExceeded(let w, let h):
            let limit = ImageEncoder.maximumWebPDimension
            return L10n.tr(
                "WebP 单边上限 \(limit) px（当前 \(w)×\(h)），请改存 PNG",
                "WebP maximum dimension is \(limit) px (current \(w)×\(h)); please save as PNG"
            )
        }
    }
}

public struct PngCompressionResult: Sendable, Equatable {
    public let data: Data
    public let originalBytes: Int
    public let compressedBytes: Int
    public let usedPngquant: Bool
    public let usedOxipng: Bool

    public init(
        data: Data,
        originalBytes: Int,
        compressedBytes: Int,
        usedPngquant: Bool,
        usedOxipng: Bool
    ) {
        self.data = data
        self.originalBytes = originalBytes
        self.compressedBytes = compressedBytes
        self.usedPngquant = usedPngquant
        self.usedOxipng = usedOxipng
    }

    fileprivate init(data: Data, originalBytes: Int? = nil, usedPngquant: Bool = false, usedOxipng: Bool = false) {
        self.init(data: data, originalBytes: originalBytes ?? data.count, compressedBytes: data.count,
                  usedPngquant: usedPngquant, usedOxipng: usedOxipng)
    }

    public var savedRatioPercent: Int {
        guard originalBytes > 0, compressedBytes < originalBytes else { return 0 }
        let pct = (Double(originalBytes - compressedBytes) / Double(originalBytes)) * 100.0
        return max(0, min(99, Int(pct.rounded())))
    }

    public var formattedSummary: String {
        let compStr = PngSmartCompressor.formatByteCount(compressedBytes)
        if savedRatioPercent >= 3 {
            let origStr = PngSmartCompressor.formatByteCount(originalBytes)
            return "\(origStr) → \(compStr) (-\(savedRatioPercent)%)"
        }
        return compStr
    }

    public var compactBadgeSummary: String {
        let compStr = PngSmartCompressor.formatByteCount(compressedBytes)
        if savedRatioPercent >= 3 {
            return "\(compStr) (-\(savedRatioPercent)%)"
        }
        return compStr
    }
}

/// Smart PNG compression pipeline matching:
/// `pngquant --speed 1 - <"$f" | oxipng -o max --out "[压缩后]$f" -`
public enum PngSmartCompressor {
    public enum Mode: Sendable, Equatable {
        case fastQuantizeOnly
        case fullPipeline(oxipngMax: Bool)
    }

    public static func formatByteCount(_ bytes: Int) -> String {
        if bytes >= 1_000_000 {
            return String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
        } else if bytes >= 1024 {
            return String(format: "%d KB", max(1, Int((Double(bytes) / 1024.0).rounded())))
        } else {
            return "\(bytes) B"
        }
    }

    private static func bundledHelper(named name: String) -> URL {
        Bundle.main.bundleURL.resolvingSymlinksInPath().appendingPathComponent("Contents/Helpers").appendingPathComponent(name)
    }

    public static func resolveHelperBinary(named name: String) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []

        if let envDir = ProcessInfo.processInfo.environment["ISNIP_HELPERS_DIR"] ?? ProcessInfo.processInfo.environment["AIRSNIP_HELPERS_DIR"], !envDir.isEmpty {
            candidates.append(URL(fileURLWithPath: envDir, isDirectory: true).appendingPathComponent(name))
        }

        candidates.append(bundledHelper(named: name))

        // Source-tree fallback (used during `swift test` and local CLI development):
        // #filePath = .../Sources/AirSnipCore/ImageCodecs.swift -> .../Vendor/Helpers/<name>
        let sourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        candidates.append(
            sourceRoot
                .appendingPathComponent("Vendor", isDirectory: true)
                .appendingPathComponent("Helpers", isDirectory: true)
                .appendingPathComponent(name)
        )

        candidates.append(URL(fileURLWithPath: "/opt/homebrew/bin/\(name)"))
        candidates.append(URL(fileURLWithPath: "/usr/local/bin/\(name)"))

        for url in candidates {
            if fm.isExecutableFile(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    public static var hasBundledOrSystemTools: Bool {
        resolveHelperBinary(named: "pngquant") != nil || resolveHelperBinary(named: "oxipng") != nil
    }

    private static func isValidPNG(_ data: Data) -> Bool {
        data.count > PNGMemoryValidation.signature.count && data.starts(with: PNGMemoryValidation.signature)
    }

    static func quantizeArguments(speed: Int, quality: PngCompressionQualityPreset, input: URL, output: URL) -> [String] {
        var args = ["--speed", String(speed)]
        if let range = quality.qualityArgument { args += ["--quality", range] }
        return args + ["--force", "--output", output.path, "--", input.path]
    }

    static func optimizeArguments(input: URL, output: URL, max: Bool = true) -> [String] {
        ["-o", max ? "max" : "4", "--strip", "safe", "--out", output.path, input.path]
    }

    package static func makeClipboardWorkspace() throws -> ResourceWorkspace {
        try ResourceWorkspace(root: FileManager.default.temporaryDirectory, prefix: "isnip-clipboard-")
    }

    package struct ClipboardPNG {
        package enum Source {
            case original, bundledQuantizer, externalQuantizer
        }

        package let data: Data
        package let source: Source

        package init(data: Data, source: Source) {
            self.data = data
            self.source = source
        }
    }

    /// Selects the one PNG to publish. The file encoder retains its separate, untimed pipeline.
    package static func clipboardPNG(
        _ raw: Data, quality: PngCompressionQualityPreset, pngquant: URL? = resolveHelperBinary(named: "pngquant"),
        workspace makeWorkspace: () throws -> ResourceWorkspace = makeClipboardWorkspace,
        readCandidate: (URL) throws -> Data = { try Data(contentsOf: $0) },
        validateCandidate: (Data, Data) -> Bool = isCompleteClipboardPNG
    ) -> ClipboardPNG {
        let original = ClipboardPNG(data: raw, source: .original)
        guard let pngquant else { return original }
        let bundled = bundledHelper(named: "pngquant")
        let usesBundledQuantizer = pngquant.resolvingSymlinksInPath() == bundled
        // Launch the known bundled path, not a mutable alias. Preserve external helpers' invocation paths.
        let executable = usesBundledQuantizer ? bundled : pngquant
        guard let ticket = HelperSupervisor.shared.admit(.clipboard, deadline: .distantFuture) else { return original }
        do {
            let workspace = try makeWorkspace()
            ticket.workspace = workspace
            let input = workspace.url.appendingPathComponent("input.png")
            let output = workspace.url.appendingPathComponent("quant.png")
            try raw.write(to: input)
            let args = quantizeArguments(speed: 11, quality: quality, input: input, output: output)
            guard HelperSupervisor.shared.run(executable, arguments: args, ticket: ticket, until: .now() + .milliseconds(500)),
                  let info = try? output.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, let size = info.fileSize, size > 0, size < raw.count,
                  let candidate = try? readCandidate(output), candidate.count == size,
                  validateCandidate(candidate, raw), ticket.valid else { return original }
            let source: ClipboardPNG.Source = usesBundledQuantizer ? .bundledQuantizer : .externalQuantizer
            return ClipboardPNG(data: candidate, source: source)
        } catch {
            return original
        }
    }

    package static func isCompleteClipboardPNG(_ data: Data, width: Int, height: Int, dpi: Double) -> Bool {
        isCompleteClipboardPNG(data, matching: PNGGeometry(width: width, height: height, dpi: dpi))
    }

    package static func isCompleteClipboardPNG(_ data: Data, matching raw: Data) -> Bool {
        guard let original = CGImageSourceCreateWithData(raw as CFData, nil),
              let before = PNGGeometry(source: original) else { return false }
        return isCompleteClipboardPNG(data, matching: before)
    }

    private static func isCompleteClipboardPNG(_ data: Data, matching before: PNGGeometry) -> Bool {
        guard isValidPNG(data), let source = CGImageSourceCreateWithData(data as CFData, nil),
              let after = PNGGeometry(source: source),
              before.width == after.width, before.height == after.height, after.matchesDensity(of: before),
              PNGMemoryValidation.validateClipboardRaster(data, width: before.width, height: before.height) else { return false }
        return CGImageSourceCreateImageAtIndex(source, 0, nil) != nil && CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    }

    private static func withPNGInput(
        _ data: Data, prefix: String, name: String, _ compress: (URL) -> PngCompressionResult
    ) -> PngCompressionResult? {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        guard (try? fm.createDirectory(at: directory, withIntermediateDirectories: true)) != nil else { return nil }
        defer { try? fm.removeItem(at: directory) }
        let input = directory.appendingPathComponent(name)
        guard (try? data.write(to: input, options: .atomic)) != nil else { return nil }
        return compress(input)
    }

    private static func candidate(_ tool: URL, arguments: [String], output: URL, atMost byteLimit: Int) -> Data? {
        func runTool() -> Bool {
            let deadline = DispatchTime.now() + .seconds(15)
            let supervisor = HelperSupervisor.shared
            guard let ticket = supervisor.admit(.file(PixelCost.budget + 1), deadline: deadline) else { return false }
            return supervisor.run(tool, arguments: arguments, ticket: ticket, until: deadline)
        }
        guard runTool() else { return nil }
        guard let data = try? Data(contentsOf: output), data.count <= byteLimit, isValidPNG(data) else { return nil }
        return data
    }

    public static func compress(
        _ rawPngData: Data,
        quality: PngCompressionQualityPreset = .visuallyLossless,
        mode: Mode = .fullPipeline(oxipngMax: true)
    ) -> PngCompressionResult {
        let original = PngCompressionResult(data: rawPngData)
        guard isValidPNG(rawPngData) else { return original }

        return withPNGInput(rawPngData, prefix: "isnip-png", name: "input.png") { input in
            let directory = input.deletingLastPathComponent()
            let quant = directory.appendingPathComponent("quant.png")
            var quantized: Data?
            if let tool = resolveHelperBinary(named: "pngquant") {
                quantized = candidate(tool, arguments: quantizeArguments(speed: 1, quality: quality, input: input, output: quant),
                                      output: quant, atMost: rawPngData.count - 1)
            }
            let current = quantized ?? rawPngData
            var optimized: Data?
            if case .fullPipeline(let maximum) = mode, let tool = resolveHelperBinary(named: "oxipng") {
                let oxi = directory.appendingPathComponent("oxi.png")
                optimized = candidate(tool, arguments: optimizeArguments(input: quantized == nil ? input : quant, output: oxi, max: maximum),
                                      output: oxi, atMost: current.count)
            }
            return PngCompressionResult(data: optimized ?? current, originalBytes: rawPngData.count,
                                        usedPngquant: quantized != nil, usedOxipng: optimized != nil)
        } ?? original
    }

    /// Runs lossless oxipng on an already-quantized (or raw) PNG buffer.
    public static func optimizeWithOxipng(
        _ currentPngData: Data,
        originalBytes: Int,
        usedPngquant: Bool,
        oxipngMax: Bool = true
    ) -> PngCompressionResult {
        let original = PngCompressionResult(data: currentPngData, originalBytes: originalBytes, usedPngquant: usedPngquant)
        guard isValidPNG(currentPngData), let tool = resolveHelperBinary(named: "oxipng") else { return original }
        return withPNGInput(currentPngData, prefix: "isnip-oxi", name: "in.png") { input in
            let output = input.deletingLastPathComponent().appendingPathComponent("out.png")
            guard let optimized = candidate(tool, arguments: optimizeArguments(input: input, output: output, max: oxipngMax),
                                            output: output, atMost: currentPngData.count) else { return original }
            return PngCompressionResult(data: optimized, originalBytes: originalBytes, usedPngquant: usedPngquant, usedOxipng: true)
        } ?? original
    }

}

public enum ImageEncoder {
    // VP8L permits 16,384 px per side, but macOS ImageIO cannot decode WebP at that boundary.
    static let maximumWebPDimension = 16_383

    package static func webPDimensionError(width: Int, height: Int) -> ImageEncodingError? {
        guard max(width, height) > maximumWebPDimension else { return nil }
        return .webpDimensionsExceeded(width: width, height: height)
    }

    package static func effectiveScale(_ scale: Double) -> Double {
        max(1.0, scale.isFinite ? scale : 2.0)
    }

    /// Computes physical DPI metadata (`72 * scale`, e.g. `144 DPI` / `5669 px/m` on 2x Retina) matching macOS `screencapture`
    /// so macOS Preview, Finder Quick Look, Notes, Browsers, and `NSImage` open screenshots at exact 1:1 physical Retina scale
    /// instead of magnifying 2x (`72 DPI`) with bilinear blur.
    public static func dpiForBackingScale(_ scale: Double) -> Double {
        72.0 * effectiveScale(scale)
    }

    private static func dpiProperties(for format: ExportImageFormat, scale: Double, jpegQuality: Double = 0.92) -> [CFString: Any] {
        let dpi = dpiForBackingScale(scale)
        let ppm = Int((dpi / 0.0254).rounded())
        var props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFXResolution: dpi,
                kCGImagePropertyTIFFYResolution: dpi,
                kCGImagePropertyTIFFResolutionUnit: 2,
            ],
        ]
        switch format {
        case .png:
            props[kCGImagePropertyPNGDictionary] = [
                kCGImagePropertyPNGXPixelsPerMeter: ppm,
                kCGImagePropertyPNGYPixelsPerMeter: ppm,
            ]
        case .jpeg:
            let roundedDPI = max(72, Int(dpi.rounded()))
            props[kCGImageDestinationLossyCompressionQuality] = jpegQuality
            props[kCGImageDestinationBackgroundColor] = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
            props[kCGImagePropertyJFIFDictionary] = [
                kCGImagePropertyJFIFXDensity: roundedDPI,
                kCGImagePropertyJFIFYDensity: roundedDPI,
                kCGImagePropertyJFIFDensityUnit: 1,
            ]
        case .webp:
            break
        }
        return props
    }

    public static func encode(
        _ image: CGImage,
        format: ExportImageFormat,
        scale: Double = 1.0,
        jpegQuality: Double = 0.92,
        smartPngCompression: Bool = false,
        pngQuality: PngCompressionQualityPreset = .visuallyLossless,
        oxipngMax: Bool = true
    ) throws -> Data {
        switch format {
        case .png:
            let raw = try encodeOriginalPNG(image, scale: scale)
            if smartPngCompression {
                return PngSmartCompressor.compress(raw, quality: pngQuality, mode: .fullPipeline(oxipngMax: oxipngMax)).data
            }
            return raw
        case .jpeg:
            let props = dpiProperties(for: .jpeg, scale: scale, jpegQuality: jpegQuality)
            return try encodeWithImageIO(image, utType: UTType.jpeg.identifier, properties: props)
        case .webp:
            if let error = webPDimensionError(width: image.width, height: image.height) { throw error }
            guard let buf = PixelBufferRGBA(cgImage: image) else {
                throw ImageEncodingError.invalidImage
            }
            return try VP8LLosslessEncoder.encode(buf, scale: scale)
        }
    }

    public static func encodePNGWithReport(
        _ image: CGImage,
        scale: Double = 1.0,
        smartCompression: Bool,
        quality: PngCompressionQualityPreset = .visuallyLossless,
        mode: PngSmartCompressor.Mode = .fullPipeline(oxipngMax: true)
    ) throws -> PngCompressionResult {
        let raw = try encodeOriginalPNG(image, scale: scale)
        return smartCompression ? PngSmartCompressor.compress(raw, quality: quality, mode: mode) : PngCompressionResult(data: raw)
    }

    private static func encodeOriginalPNG(_ image: CGImage, scale: Double) throws -> Data {
        try encodeWithImageIO(image, utType: UTType.png.identifier, properties: dpiProperties(for: .png, scale: scale))
    }

    private static func encodeWithImageIO(_ image: CGImage, utType: String, properties: [CFString: Any]?) throws -> Data {
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, utType as CFString, 1, nil) else {
            throw ImageEncodingError.destinationCreationFailed
        }
        try finalize(image, at: dest, properties: properties)
        return mutableData as Data
    }

    package static func writeOriginalPNG(_ image: CGImage, scale: Double, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw ImageEncodingError.destinationCreationFailed
        }
        try finalize(image, at: dest, properties: dpiProperties(for: .png, scale: scale))
    }

    private static func finalize(_ image: CGImage, at dest: CGImageDestination, properties: [CFString: Any]?) throws {
        CGImageDestinationAddImage(dest, image, properties as CFDictionary?)
        guard CGImageDestinationFinalize(dest) else {
            throw ImageEncodingError.finalizeFailed
        }
    }
}

/// Pure-Swift RFC 9649 compliant Lossless WebP (VP8L) encoder with Subtract-Green transform and LZ77 spatial back-references.
public enum VP8LLosslessEncoder {
    private static let clOrder = [17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]

    private final class BitWriter {
        private var storage: UnsafeMutablePointer<UInt8>?
        private var capacity: Int
        private(set) var offset: Int
        private var buffer: UInt64 = 0
        private var bitCount: Int = 0

        init(initialCapacity: Int, headerBytes: Int) {
            let cap = max(headerBytes + 64, initialCapacity)
            let raw = malloc(cap)!.assumingMemoryBound(to: UInt8.self)
            storage = raw
            capacity = cap
            offset = headerBytes
        }

        deinit {
            if let storage { free(storage) }
        }

        @inline(never)
        private func grow(for extra: Int) {
            let required = offset + extra
            var newCap = capacity
            while newCap < required { newCap = max(newCap * 2, required) }
            let next = realloc(storage, newCap)!.assumingMemoryBound(to: UInt8.self)
            storage = next
            capacity = newCap
        }

        @inline(__always)
        func writeBits(_ value: Int, count: Int) {
            guard count > 0 else { return }
            let mask: UInt64 = (UInt64(1) &<< count) &- 1
            writeMaskedBits(UInt64(bitPattern: Int64(value)) & mask, count: count)
        }

        @inline(__always)
        func writeMaskedBits(_ value: UInt64, count: Int) {
            buffer |= value &<< bitCount
            bitCount += count
            if bitCount >= 32 {
                if offset + 4 > capacity { grow(for: 4) }
                UnsafeMutableRawPointer(storage!).storeBytes(
                    of: UInt32(truncatingIfNeeded: buffer).littleEndian,
                    toByteOffset: offset,
                    as: UInt32.self
                )
                offset += 4
                buffer >>= 32
                bitCount -= 32
            }
        }

        func flushBits() {
            if offset + 8 > capacity { grow(for: 8) }
            let dst = storage!
            while bitCount > 0 {
                dst[offset] = UInt8(truncatingIfNeeded: buffer)
                offset += 1
                buffer >>= 8
                bitCount = max(0, bitCount - 8)
            }
        }

        func appendByte(_ byte: UInt8) {
            if offset + 1 > capacity { grow(for: 1) }
            storage![offset] = byte
            offset += 1
        }

        func appendBytes(_ bytes: [UInt8]) {
            guard !bytes.isEmpty else { return }
            if offset + bytes.count > capacity { grow(for: bytes.count) }
            bytes.withUnsafeBufferPointer { src in
                _ = memcpy(storage! + offset, src.baseAddress!, bytes.count)
            }
            offset += bytes.count
        }

        func appendU32LE(_ value: UInt32) {
            if offset + 4 > capacity { grow(for: 4) }
            UnsafeMutableRawPointer(storage!).storeBytes(of: value.littleEndian, toByteOffset: offset, as: UInt32.self)
            offset += 4
        }

        func writeHeader(_ body: (UnsafeMutablePointer<UInt8>) -> Void) {
            body(storage!)
        }

        func takeData() -> Data {
            let ptr = storage!
            let count = offset
            storage = nil
            return Data(bytesNoCopy: ptr, count: count, deallocator: .free)
        }
    }

    private struct PrefixCode {
        let lengths: [Int]
        let codes: [Int]
        let packed: [UInt64] // (UInt64(length) << 32) | UInt64(code); length == 0 for single-symbol tree
        let singleSymbol: Int?

        init(lengths: [Int], codes: [Int], singleSymbol: Int?) {
            self.lengths = lengths
            self.codes = codes
            self.singleSymbol = singleSymbol
            if singleSymbol != nil {
                self.packed = Array(repeating: 0, count: lengths.count)
            } else {
                self.packed = (0..<lengths.count).map { (UInt64(lengths[$0]) << 32) | UInt64(codes[$0]) }
            }
        }
    }

    private static func reverseBits(_ code: Int, length: Int) -> Int {
        var c = code
        var r = 0
        for _ in 0..<length {
            r = (r << 1) | (c & 1)
            c >>= 1
        }
        return r
    }

    private static func canonicalCodes(from lengths: [Int]) -> [Int] {
        let maxLen = lengths.max() ?? 0
        if maxLen == 0 { return Array(repeating: 0, count: lengths.count) }
        var blCount = Array(repeating: 0, count: maxLen + 1)
        for l in lengths where l > 0 { blCount[l] += 1 }
        var nextCode = Array(repeating: 0, count: maxLen + 1)
        var code = 0
        for bits in 1...maxLen {
            code = (code + blCount[bits - 1]) << 1
            nextCode[bits] = code
        }
        var codes = Array(repeating: 0, count: lengths.count)
        for i in 0..<lengths.count {
            let l = lengths[i]
            if l > 0 {
                codes[i] = reverseBits(nextCode[l], length: l)
                nextCode[l] += 1
            }
        }
        return codes
    }

    private static func buildLimitedLengths(freqs: [Int], maxBits: Int) -> [Int] {
        let n = freqs.count
        let active = freqs.enumerated().filter { $0.element > 0 }
        if active.isEmpty {
            var res = Array(repeating: 0, count: n)
            res[0] = 1
            return res
        }
        if active.count == 1 {
            var res = Array(repeating: 0, count: n)
            res[active[0].offset] = 1
            return res
        }

        struct Node {
            let weight: Int
            let symbol: Int
            let left: Int
            let right: Int
        }

        var scale = 1
        while true {
            var nodes: [Node] = []
            nodes.reserveCapacity(active.count * 2 - 1)
            for entry in active {
                nodes.append(Node(weight: max(1, (entry.element + scale - 1) / scale), symbol: entry.offset, left: -1, right: -1))
            }
            var heap = Array(0..<nodes.count)

            @inline(__always)
            func less(_ lhs: Int, _ rhs: Int) -> Bool {
                let lw = nodes[lhs].weight
                let rw = nodes[rhs].weight
                return lw != rw ? lw < rw : lhs < rhs
            }

            func siftDown(_ start: Int) {
                var idx = start
                let count = heap.count
                while true {
                    let left = (idx << 1) + 1
                    guard left < count else { break }
                    let right = left + 1
                    let smallest = (right < count && less(heap[right], heap[left])) ? right : left
                    guard less(heap[smallest], heap[idx]) else { break }
                    heap.swapAt(idx, smallest)
                    idx = smallest
                }
            }

            func popMin() -> Int {
                let minIdx = heap[0]
                let last = heap.removeLast()
                if !heap.isEmpty {
                    heap[0] = last
                    siftDown(0)
                }
                return minIdx
            }

            func push(_ nodeIndex: Int) {
                var idx = heap.count
                heap.append(nodeIndex)
                while idx > 0 {
                    let parent = (idx - 1) >> 1
                    guard less(heap[idx], heap[parent]) else { break }
                    heap.swapAt(idx, parent)
                    idx = parent
                }
            }

            if heap.count > 1 {
                for i in stride(from: (heap.count >> 1) - 1, through: 0, by: -1) {
                    siftDown(i)
                }
            }

            while heap.count > 1 {
                let a = popMin()
                let b = popMin()
                nodes.append(Node(weight: nodes[a].weight + nodes[b].weight, symbol: -1, left: a, right: b))
                push(nodes.count - 1)
            }

            var lengths = Array(repeating: 0, count: n)
            var maxDepth = 0
            func dfs(_ idx: Int, _ depth: Int) {
                let node = nodes[idx]
                if node.symbol >= 0 {
                    lengths[node.symbol] = depth
                    if depth > maxDepth { maxDepth = depth }
                } else {
                    dfs(node.left, depth + 1)
                    dfs(node.right, depth + 1)
                }
            }
            dfs(heap[0], 0)
            if maxDepth <= maxBits {
                return lengths
            }
            scale *= 2
        }
    }

    private static func writePrefixTree(_ freqs: [Int], bw: BitWriter) -> PrefixCode {
        let n = freqs.count
        var active = freqs.enumerated().filter { $0.element > 0 }.map { $0.offset }
        if active.isEmpty { active = [0] }

        if active.count == 1 && active[0] < 256 {
            let s0 = active[0]
            bw.writeBits(1, count: 1)
            bw.writeBits(0, count: 1)
            bw.writeBits(1, count: 1)
            bw.writeBits(s0, count: 8)
            var lengths = Array(repeating: 0, count: n)
            lengths[s0] = 0
            return PrefixCode(lengths: lengths, codes: Array(repeating: 0, count: n), singleSymbol: s0)
        }
        if active.count == 2 && active[0] < 256 && active[1] < 256 {
            let s0 = active[0], s1 = active[1]
            bw.writeBits(1, count: 1)
            bw.writeBits(1, count: 1)
            bw.writeBits(1, count: 1)
            bw.writeBits(s0, count: 8)
            bw.writeBits(s1, count: 8)
            var lengths = Array(repeating: 0, count: n)
            var codes = Array(repeating: 0, count: n)
            lengths[s0] = 1; codes[s0] = 0
            lengths[s1] = 1; codes[s1] = 1
            return PrefixCode(lengths: lengths, codes: codes, singleSymbol: nil)
        }

        var modFreqs = freqs
        if active.count == 1 {
            let dummy = active[0] == 0 ? 1 : 0
            modFreqs[dummy] = 1
        }
        let lengths = buildLimitedLengths(freqs: modFreqs, maxBits: 15)
        let codes = canonicalCodes(from: lengths)

        struct Token { let sym: Int; let extra: Int; let extraBits: Int }
        var tokens: [Token] = []
        var i = 0
        while i < n {
            if lengths[i] == 0 {
                var run = 1
                while i + run < n && lengths[i + run] == 0 && run < 138 { run += 1 }
                if run >= 11 {
                    tokens.append(Token(sym: 18, extra: run - 11, extraBits: 7))
                    i += run
                } else if run >= 3 {
                    tokens.append(Token(sym: 17, extra: run - 3, extraBits: 3))
                    i += run
                } else {
                    tokens.append(Token(sym: 0, extra: 0, extraBits: 0))
                    i += 1
                }
            } else {
                tokens.append(Token(sym: lengths[i], extra: 0, extraBits: 0))
                i += 1
            }
        }

        var clFreqs = Array(repeating: 0, count: 19)
        for t in tokens { clFreqs[t.sym] += 1 }
        if clFreqs.filter({ $0 > 0 }).count == 1 {
            let only = clFreqs.firstIndex { $0 > 0 }!
            clFreqs[only == 0 ? 1 : 0] = 1
        }
        let clLengths = buildLimitedLengths(freqs: clFreqs, maxBits: 7)
        let clCodes = canonicalCodes(from: clLengths)

        bw.writeBits(0, count: 1)
        var numCL = 19
        while numCL > 4 && clLengths[clOrder[numCL - 1]] == 0 { numCL -= 1 }
        bw.writeBits(numCL - 4, count: 4)
        for k in 0..<numCL {
            bw.writeBits(clLengths[clOrder[k]], count: 3)
        }
        bw.writeBits(0, count: 1)

        for t in tokens {
            bw.writeBits(clCodes[t.sym], count: clLengths[t.sym])
            if t.extraBits > 0 {
                bw.writeBits(t.extra, count: t.extraBits)
            }
        }
        return PrefixCode(lengths: lengths, codes: codes, singleSymbol: nil)
    }

    @inline(__always)
    private static func prefixEncodeValue(_ val: Int) -> (sym: Int, extraBits: Int, extraVal: Int) {
        let v = val - 1
        if v < 4 {
            return (v, 0, 0)
        }
        let highestBit = Int.bitWidth - 1 - v.leadingZeroBitCount
        let extraBits = highestBit - 1
        let secondBit = (v >> extraBits) & 1
        let sym = 2 + (2 * extraBits) + secondBit
        let extraVal = v & ((1 << extraBits) - 1)
        return (sym, extraBits, extraVal)
    }

    private static func makeMinimalDPIExifPayload(dpi: Double) -> [UInt8] {
        // Minimal little-endian TIFF/EXIF IFD0 (66 bytes) storing XResolution (0x011A), YResolution (0x011B),
        // and ResolutionUnit = 2 (inches, 0x0128) so macOS ImageIO / Preview / NSImage honor Retina DPI on WebP too.
        let num = UInt32(max(72000, Int((dpi * 1000.0).rounded())))
        let den: UInt32 = 1000
        var bytes: [UInt8] = [
            0x49, 0x49, 0x2A, 0x00, // "II*\0"
            0x08, 0x00, 0x00, 0x00, // IFD0 offset = 8
            0x03, 0x00,             // 3 IFD entries (offset 8 + 2 + 36 + 4 = 50)
        ]
        func appendU16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { bytes.append(contentsOf: $0) } }
        func appendU32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { bytes.append(contentsOf: $0) } }
        // Entry 1: XResolution (0x011A), RATIONAL (5), count 1, offset 50
        appendU16(0x011A); appendU16(5); appendU32(1); appendU32(50)
        // Entry 2: YResolution (0x011B), RATIONAL (5), count 1, offset 58
        appendU16(0x011B); appendU16(5); appendU32(1); appendU32(58)
        // Entry 3: ResolutionUnit (0x0128), SHORT (3), count 1, value = 2 (inches)
        appendU16(0x0128); appendU16(3); appendU32(1); appendU16(2); appendU16(0)
        // Next IFD offset = 0
        appendU32(0)
        // RATIONAL values at offsets 50 and 58
        appendU32(num); appendU32(den)
        appendU32(num); appendU32(den)
        return bytes
    }

    /// Throws if either dimension exceeds the macOS ImageIO compatibility limit.
    public static func encode(_ buffer: PixelBufferRGBA, scale: Double = 1.0) throws -> Data {
        let width = buffer.width
        let height = buffer.height
        if let error = ImageEncoder.webPDimensionError(width: width, height: height) { throw error }
        let rgba = buffer.rgba
        let count = width * height

        // Compact 4-byte packed token stream + 1-bit copy bitmap (4.125 B/token vs 24 B enum Op).
        // Copy token bit layout (29 bits total): bits 17..28 = (length - 1) [0...4095], bits 0..16 = distCode [1...65656].
        let initialCapacity = min(count, 262_144)
        var tokens = ContiguousArray<UInt32>()
        tokens.reserveCapacity(initialCapacity)
        var copyBitmap = ContiguousArray<UInt64>()
        copyBitmap.reserveCapacity((initialCapacity + 63) >> 6)

        var gFreq = Array(repeating: 0, count: 280)
        var rFreq = Array(repeating: 0, count: 256)
        var bFreq = Array(repeating: 0, count: 256)
        var aFreq = Array(repeating: 0, count: 256)
        var dFreq = Array(repeating: 0, count: 40)

        var hasAlpha = false
        let hashBits = 14
        var hashTable = ContiguousArray<Int32>(repeating: -1, count: 1 << hashBits)

        @inline(__always)
        func hashRawPixel(_ raw: UInt32) -> Int {
            Int((raw &* 0x1e35a7bd) >> (32 - hashBits))
        }

        var bitWord: UInt64 = 0
        var bitOffset = 0

        @inline(__always)
        func appendToken(_ value: UInt32, isCopy: Bool) {
            if isCopy { bitWord |= (UInt64(1) &<< bitOffset) }
            bitOffset += 1
            if bitOffset == 64 {
                copyBitmap.append(bitWord)
                bitWord = 0
                bitOffset = 0
            }
            tokens.append(value)
        }

        rgba.withUnsafeBytes { rawBuf in
            guard let rawBase = rawBuf.baseAddress else { return }
            let bytes = rawBase.assumingMemoryBound(to: UInt8.self)
            hashTable.withUnsafeMutableBufferPointer { htBuf in
                gFreq.withUnsafeMutableBufferPointer { gBuf in
                    rFreq.withUnsafeMutableBufferPointer { rBuf in
                        bFreq.withUnsafeMutableBufferPointer { bBuf in
                            aFreq.withUnsafeMutableBufferPointer { aBuf in
                                dFreq.withUnsafeMutableBufferPointer { dBuf in
                                    let ht = htBuf.baseAddress!
                                    let gf = gBuf.baseAddress!
                                    let rf = rBuf.baseAddress!
                                    let bf = bBuf.baseAddress!
                                    let af = aBuf.baseAddress!
                                    let df = dBuf.baseAddress!

                                    // Subtract-Green is bijective on 32-bit pixels, so raw RGBA equality matches transformed equality.
                                    @inline(__always)
                                    func rawPixel(_ idx: Int) -> UInt32 {
                                        rawBase.loadUnaligned(fromByteOffset: idx &<< 2, as: UInt32.self)
                                    }

                                    var pos = 0
                                    while pos < count {
                                        let p = rawPixel(pos)
                                        var bestLen = 0
                                        var bestDistCode = 0

                                        if pos >= 1 && rawPixel(pos - 1) == p {
                                            var l = 1
                                            let limit = min(4096, count - pos)
                                            while l < limit && rawPixel(pos + l) == rawPixel(pos - 1 + l) { l += 1 }
                                            if l > bestLen { bestLen = l; bestDistCode = 2 }
                                        }
                                        if pos >= width && rawPixel(pos - width) == p {
                                            var l = 1
                                            let limit = min(4096, count - pos)
                                            while l < limit && rawPixel(pos + l) == rawPixel(pos - width + l) { l += 1 }
                                            if l > bestLen { bestLen = l; bestDistCode = 1 }
                                        }

                                        let h = hashRawPixel(p)
                                        let prev = Int(ht[h])
                                        ht[h] = Int32(pos)
                                        if prev >= 0 && pos - prev <= 65536 && pos - prev != 1 && pos - prev != width && rawPixel(prev) == p {
                                            var l = 1
                                            let limit = min(4096, count - pos)
                                            while l < limit && rawPixel(pos + l) == rawPixel(prev + l) { l += 1 }
                                            if l > bestLen && l >= 3 {
                                                bestLen = l
                                                bestDistCode = (pos - prev) + 120
                                            }
                                        }

                                        if bestLen >= 2 {
                                            let packed = (UInt32(bestLen - 1) << 17) | UInt32(bestDistCode)
                                            appendToken(packed, isCopy: true)
                                            gf[256 + prefixEncodeValue(bestLen).sym] += 1
                                            df[prefixEncodeValue(bestDistCode).sym] += 1
                                            let recordSteps = min(bestLen, 32)
                                            for step in 1..<recordSteps {
                                                ht[hashRawPixel(rawPixel(pos + step))] = Int32(pos + step)
                                            }
                                            pos += bestLen
                                        } else {
                                            let off = pos &<< 2
                                            let r = bytes[off]
                                            let g = bytes[off + 1]
                                            let b = bytes[off + 2]
                                            let a = bytes[off + 3]
                                            if a != 255 { hasAlpha = true }
                                            let rSub = r &- g
                                            let bSub = b &- g
                                            let packed = (UInt32(a) << 24) | (UInt32(rSub) << 16) | (UInt32(g) << 8) | UInt32(bSub)
                                            appendToken(packed, isCopy: false)
                                            gf[Int(g)] += 1
                                            rf[Int(rSub)] += 1
                                            bf[Int(bSub)] += 1
                                            af[Int(a)] += 1
                                            pos += 1
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        if bitOffset > 0 {
            copyBitmap.append(bitWord)
        }

        let dpi = ImageEncoder.dpiForBackingScale(scale)
        let hasExif = dpi > 72.05
        let headerBytes = hasExif ? 38 : 20
        let bw = BitWriter(initialCapacity: headerBytes + min(max(4096, tokens.count), 4 * 1024 * 1024), headerBytes: headerBytes)
        bw.writeBits(0x2F, count: 8)
        bw.writeBits(width - 1, count: 14)
        bw.writeBits(height - 1, count: 14)
        bw.writeBits(hasAlpha ? 1 : 0, count: 1)
        bw.writeBits(0, count: 3)

        bw.writeBits(1, count: 1)
        bw.writeBits(2, count: 2)
        bw.writeBits(0, count: 1)

        bw.writeBits(0, count: 1)
        bw.writeBits(0, count: 1)

        let gTree = writePrefixTree(gFreq, bw: bw)
        let rTree = writePrefixTree(rFreq, bw: bw)
        let bTree = writePrefixTree(bFreq, bw: bw)
        let aTree = writePrefixTree(aFreq, bw: bw)
        let dTree = writePrefixTree(dFreq, bw: bw)

        let tokenCount = tokens.count
        tokens.withUnsafeBufferPointer { tokPtr in
            copyBitmap.withUnsafeBufferPointer { bitPtr in
                gTree.packed.withUnsafeBufferPointer { gPtr in
                    rTree.packed.withUnsafeBufferPointer { rPtr in
                        bTree.packed.withUnsafeBufferPointer { bPtr in
                            aTree.packed.withUnsafeBufferPointer { aPtr in
                                dTree.packed.withUnsafeBufferPointer { dPtr in
                                    guard let tokBase = tokPtr.baseAddress, let bitBase = bitPtr.baseAddress,
                                          let gp = gPtr.baseAddress, let rp = rPtr.baseAddress,
                                          let bp = bPtr.baseAddress, let ap = aPtr.baseAddress,
                                          let dp = dPtr.baseAddress else { return }
                                    @inline(__always)
                                    func emitPacked(_ entry: UInt64) {
                                        let len = Int(entry >> 32)
                                        if len > 0 {
                                            bw.writeMaskedBits(entry & 0xFFFF_FFFF, count: len)
                                        }
                                    }
                                    for i in 0..<tokenCount {
                                        let tok = tokBase[i]
                                        let isCopy = ((bitBase[i >> 6] >> (i & 63)) & 1) != 0
                                        if isCopy {
                                            let length = Int(tok >> 17) + 1
                                            let distCode = Int(tok & 0x1FFFF)
                                            let lenEnc = prefixEncodeValue(length)
                                            emitPacked(gp[256 + lenEnc.sym])
                                            if lenEnc.extraBits > 0 {
                                                bw.writeMaskedBits(UInt64(lenEnc.extraVal), count: lenEnc.extraBits)
                                            }
                                            let distEnc = prefixEncodeValue(distCode)
                                            emitPacked(dp[distEnc.sym])
                                            if distEnc.extraBits > 0 {
                                                bw.writeMaskedBits(UInt64(distEnc.extraVal), count: distEnc.extraBits)
                                            }
                                        } else {
                                            emitPacked(gp[Int((tok >> 8) & 0xFF)])
                                            emitPacked(rp[Int((tok >> 16) & 0xFF)])
                                            emitPacked(bp[Int(tok & 0xFF)])
                                            emitPacked(ap[Int((tok >> 24) & 0xFF)])
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        bw.flushBits()
        let vp8lLen = UInt32(bw.offset - headerBytes)
        let paddedVp8lLen = vp8lLen + (vp8lLen & 1)
        if (vp8lLen & 1) == 1 { bw.appendByte(0) }

        if hasExif {
            let exif = makeMinimalDPIExifPayload(dpi: dpi)
            let exifLen = UInt32(exif.count)
            let paddedExifLen = exifLen + (exifLen & 1)
            let vp8xFlags: UInt32 = 0x08 | (hasAlpha ? 0x10 : 0x00)
            let wMinus1 = UInt32(max(0, width - 1))
            let hMinus1 = UInt32(max(0, height - 1))
            let riffLen: UInt32 = 4 + 18 + (8 + paddedVp8lLen) + (8 + paddedExifLen)

            bw.appendBytes([0x45, 0x58, 0x49, 0x46]) // EXIF
            bw.appendU32LE(exifLen)
            bw.appendBytes(exif)
            if (exifLen & 1) == 1 { bw.appendByte(0) }

            bw.writeHeader { h in
                let raw = UnsafeMutableRawPointer(h)
                h[0] = 0x52; h[1] = 0x49; h[2] = 0x46; h[3] = 0x46 // RIFF
                raw.storeBytes(of: riffLen.littleEndian, toByteOffset: 4, as: UInt32.self)
                h[8] = 0x57; h[9] = 0x45; h[10] = 0x42; h[11] = 0x50 // WEBP
                h[12] = 0x56; h[13] = 0x50; h[14] = 0x38; h[15] = 0x58 // VP8X
                raw.storeBytes(of: UInt32(10).littleEndian, toByteOffset: 16, as: UInt32.self)
                raw.storeBytes(of: vp8xFlags.littleEndian, toByteOffset: 20, as: UInt32.self)
                h[24] = UInt8(truncatingIfNeeded: wMinus1)
                h[25] = UInt8(truncatingIfNeeded: wMinus1 >> 8)
                h[26] = UInt8(truncatingIfNeeded: wMinus1 >> 16)
                h[27] = UInt8(truncatingIfNeeded: hMinus1)
                h[28] = UInt8(truncatingIfNeeded: hMinus1 >> 8)
                h[29] = UInt8(truncatingIfNeeded: hMinus1 >> 16)
                h[30] = 0x56; h[31] = 0x50; h[32] = 0x38; h[33] = 0x4C // VP8L
                raw.storeBytes(of: vp8lLen.littleEndian, toByteOffset: 34, as: UInt32.self)
            }
            return bw.takeData()
        }

        let riffLen = 4 + 8 + paddedVp8lLen
        bw.writeHeader { h in
            let raw = UnsafeMutableRawPointer(h)
            h[0] = 0x52; h[1] = 0x49; h[2] = 0x46; h[3] = 0x46 // RIFF
            raw.storeBytes(of: riffLen.littleEndian, toByteOffset: 4, as: UInt32.self)
            h[8] = 0x57; h[9] = 0x45; h[10] = 0x42; h[11] = 0x50 // WEBP
            h[12] = 0x56; h[13] = 0x50; h[14] = 0x38; h[15] = 0x4C // VP8L
            raw.storeBytes(of: vp8lLen.littleEndian, toByteOffset: 16, as: UInt32.self)
        }
        return bw.takeData()
    }
}
