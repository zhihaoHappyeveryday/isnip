import Darwin
import Foundation
import zlib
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
            return L10n.tr(
                "WebP 单边上限 16384 px（当前 \(w)×\(h)），请改存 PNG",
                "WebP maximum dimension is 16384 px (current \(w)×\(h)); please save as PNG"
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

    private static let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    public static func formatByteCount(_ bytes: Int) -> String {
        if bytes >= 1_000_000 {
            return String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
        } else if bytes >= 1024 {
            return String(format: "%d KB", max(1, Int((Double(bytes) / 1024.0).rounded())))
        } else {
            return "\(bytes) B"
        }
    }

    public static func resolveHelperBinary(named name: String) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []

        if let envDir = ProcessInfo.processInfo.environment["ISNIP_HELPERS_DIR"] ?? ProcessInfo.processInfo.environment["AIRSNIP_HELPERS_DIR"], !envDir.isEmpty {
            candidates.append(URL(fileURLWithPath: envDir, isDirectory: true).appendingPathComponent(name))
        }

        let bundleHelpers = Bundle.main.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Helpers", isDirectory: true)
            .appendingPathComponent(name)
        candidates.append(bundleHelpers)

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
        guard data.count > pngMagic.count else { return false }
        return Array(data.prefix(pngMagic.count)) == pngMagic
    }

    @discardableResult
    private static func runTool(_ executable: URL, arguments: [String]) -> Int32 {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = arguments
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            return -1
        }
    }

    private static func quantizeArguments(speed: Int, quality: PngCompressionQualityPreset,
                                          input: URL, output: URL) -> [String] {
        var args = ["--speed", String(speed)]
        if let range = quality.qualityArgument { args += ["--quality", range] }
        return args + ["--force", "--output", output.path, "--", input.path]
    }

    /// Selects the one PNG to publish. The file encoder retains its separate, untimed pipeline.
    package static func clipboardPNG(
        _ raw: Data, quality: PngCompressionQualityPreset, pngquant: URL? = resolveHelperBinary(named: "pngquant")
    ) -> Data {
        guard let pngquant else { return raw }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("isnip-clipboard-" + UUID().uuidString)
        let input = dir.appendingPathComponent("input.png")
        let output = dir.appendingPathComponent("quant.png")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: dir) }
            try raw.write(to: input)
            let args = quantizeArguments(speed: 11, quality: quality, input: input, output: output)
            guard runClipboardTool(pngquant, arguments: args),
                  let info = try? output.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, let size = info.fileSize, size > 0, size < raw.count,
                  let candidate = try? Data(contentsOf: output), candidate.count == size,
                  isCompleteClipboardPNG(candidate, matching: raw) else { return raw }
            return candidate
        } catch {
            return raw
        }
    }

    private static func isCompleteClipboardPNG(_ data: Data, matching raw: Data) -> Bool {
        // ImageIO alone tolerates incomplete rasters and bad CRCs (including a second IEND).
        guard let compressed = pngImageData(data) else { return false }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let original = CGImageSourceCreateWithData(raw as CFData, nil),
              let before = CGImageSourceCopyPropertiesAtIndex(original, 0, nil) as? [CFString: Any],
              let after = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return false }
        for key in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight] {
            guard before[key] as? NSNumber == after[key] as? NSNumber else { return false }
        }
        func dpi(_ properties: [CFString: Any], _ dpiKey: CFString, _ ppmKey: CFString) -> Double {
            // ImageIO can round top-level DPI to integers; prefer the physical density from pHYs.
            if let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any],
               let pixelsPerMeter = png[ppmKey] as? Double {
                return pixelsPerMeter * 0.0254
            }
            // Without a physical resolution NSImage uses one point per pixel.
            return properties[dpiKey] as? Double ?? 72
        }
        for (dpiKey, ppmKey) in [(kCGImagePropertyDPIWidth, kCGImagePropertyPNGXPixelsPerMeter),
                                 (kCGImagePropertyDPIHeight, kCGImagePropertyPNGYPixelsPerMeter)] {
            let beforeDPI = dpi(before, dpiKey, ppmKey)
            let afterDPI = dpi(after, dpiKey, ppmKey)
            guard beforeDPI.isFinite, afterDPI.isFinite, abs(beforeDPI - afterDPI) < 0.5 else { return false }
        }
        guard let width = before[kCGImagePropertyPixelWidth] as? Int,
              let height = before[kCGImagePropertyPixelHeight] as? Int,
              let channels = [0: 1, 2: 3, 3: 1, 4: 2, 6: 4][Int(data[25])],
              hasCompleteRaster(compressed, width: width, height: height, bitsPerPixel: Int(data[24]) * channels,
                                interlaced: data[28] == 1) else { return false }
        return CGImageSourceCreateImageAtIndex(source, 0, nil) != nil && CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    }

    /// Return the consecutive IDAT payloads only if all chunks are intact and IEND ends the file.
    private static func pngImageData(_ data: Data) -> Data? {
        guard isValidPNG(data), data.count >= 33 else { return nil }
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Data? in
            var result = Data()
            var offset = pngMagic.count
            var previous = ""
            var hasPalette = false
            var startedImageData = false
            while bytes.count - offset >= 12 {
                let length = Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                guard length <= Int(Int32.max), length <= bytes.count - offset - 12 else { return nil }
                let type = String(decoding: bytes[offset + 4..<offset + 8], as: UTF8.self)
                let payload = bytes.bindMemory(to: UInt8.self).baseAddress!.advanced(by: offset + 4)
                let storedCRC = bytes.loadUnaligned(fromByteOffset: offset + 8 + length, as: UInt32.self)
                guard crc32(0, payload, UInt32(length + 4)) == UInt32(bigEndian: storedCRC) else { return nil }
                if previous.isEmpty && type != "IHDR" { return nil }
                offset += length + 12
                switch type {
                case "IHDR":
                    guard previous.isEmpty, length == 13, data[26] == 0, data[27] == 0, data[28] <= 1 else { return nil }
                    let depths: [Int: [UInt8]] = [0: [1, 2, 4, 8, 16], 2: [8, 16], 3: [1, 2, 4, 8], 4: [8, 16], 6: [8, 16]]
                    guard depths[Int(data[25])]?.contains(data[24]) == true else { return nil }
                case "PLTE":
                    guard !hasPalette, !startedImageData, data[25] != 0, data[25] != 4, length > 0,
                          length <= 768, length.isMultiple(of: 3) else { return nil }
                    hasPalette = true
                case "IDAT":
                    guard !startedImageData || previous == "IDAT", data[25] != 3 || hasPalette else { return nil }
                    startedImageData = true
                    result.append(payload + 4, count: length)
                case "IEND":
                    return length == 0 && offset == bytes.count && !result.isEmpty ? result : nil
                default:
                    // Unknown critical chunks cannot be safely ignored.
                    guard payload.pointee & 0x20 != 0 else { return nil }
                }
                previous = type
            }
            return nil
        }
    }

    /// Inflate one filtered scanline at a time: checking a tall screenshot doesn't need a second full bitmap.
    private static func hasCompleteRaster(_ compressed: Data, width: Int, height: Int, bitsPerPixel: Int, interlaced: Bool) -> Bool {
        guard let count = UInt32(exactly: compressed.count), width > 0, height > 0 else { return false }
        return compressed.withUnsafeBytes { input in
            var stream = z_stream()
            guard inflateInit_(&stream, zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return false }
            defer { inflateEnd(&stream) }
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = count
            // Adam7 pads each pass to a byte boundary independently.
            let passes = interlaced ? [
                (0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4),
                (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)
            ] : [(0, 0, 1, 1)]
            for (x, y, dx, dy) in passes where width > x && height > y {
                let columns = (width - x + dx - 1) / dx
                let rowSize = 1 + (columns * bitsPerPixel + 7) / 8
                guard let capacity = UInt32(exactly: rowSize) else { return false }
                var row = Data(count: rowSize)
                let complete = row.withUnsafeMutableBytes { output in
                    for _ in stride(from: y, to: height, by: dy) {
                        stream.next_out = output.bindMemory(to: UInt8.self).baseAddress
                        stream.avail_out = capacity
                        let rc = inflate(&stream, Z_NO_FLUSH)
                        guard (rc == Z_OK || rc == Z_STREAM_END), stream.avail_out == 0, output[0] <= 4 else { return false }
                    }
                    return true
                }
                guard complete else { return false }
            }
            var extra: UInt8 = 0
            return withUnsafeMutablePointer(to: &extra) { byte in
                stream.next_out = byte
                stream.avail_out = 1
                return inflate(&stream, Z_FINISH) == Z_STREAM_END && stream.avail_out == 1 && stream.avail_in == 0
            }
        }
    }

    private static func runClipboardTool(_ executable: URL, arguments: [String]) -> Bool {
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return false }
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            guard posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", O_RDWR, 0) == 0 else { return false }
        }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return false }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0 else { return false }
        var argv = ([executable.path] + arguments).map { strdup($0) }
        defer { argv.forEach { free($0) } }
        argv.append(nil)
        var pid: pid_t = 0
        let deadline = DispatchTime.now() + .milliseconds(500)
        guard posix_spawn(&pid, executable.path, &actions, &attributes, &argv, environ) == 0 else { return false }

        // Own waitpid: even if the child exits during escalation its PID cannot be reused
        // before we reap it. Neither notification nor timeout needs the main run loop.
        let exit = DispatchSemaphore(value: 0)
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .userInitiated))
        source.setEventHandler { exit.signal() }
        source.activate()
        defer { source.cancel() }
        let timely = exit.wait(timeout: deadline) == .success && DispatchTime.now() < deadline
        if !timely {
            // A wrapper can exit on TERM while its worker ignores it. Kill the private
            // process group before reaping its leader (and releasing the group ID).
            kill(-pid, SIGTERM)
            _ = exit.wait(timeout: .now() + .milliseconds(30))
            kill(-pid, SIGKILL)
        }
        var status: Int32 = 0
        var reaped: pid_t
        repeat { reaped = waitpid(pid, &status, 0) } while reaped == -1 && errno == EINTR
        return timely && reaped == pid && status == 0
    }

    public static func compress(
        _ rawPngData: Data,
        quality: PngCompressionQualityPreset = .visuallyLossless,
        mode: Mode = .fullPipeline(oxipngMax: true)
    ) -> PngCompressionResult {
        guard isValidPNG(rawPngData) else {
            return PngCompressionResult(
                data: rawPngData,
                originalBytes: rawPngData.count,
                compressedBytes: rawPngData.count,
                usedPngquant: false,
                usedOxipng: false
            )
        }

        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("isnip-png-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        } catch {
            return PngCompressionResult(
                data: rawPngData,
                originalBytes: rawPngData.count,
                compressedBytes: rawPngData.count,
                usedPngquant: false,
                usedOxipng: false
            )
        }
        defer {
            try? fm.removeItem(at: workDir)
        }

        let inputURL = workDir.appendingPathComponent("input.png")
        let quantURL = workDir.appendingPathComponent("quant.png")
        let oxiURL = workDir.appendingPathComponent("oxi.png")

        do {
            try rawPngData.write(to: inputURL, options: .atomic)
        } catch {
            return PngCompressionResult(
                data: rawPngData,
                originalBytes: rawPngData.count,
                compressedBytes: rawPngData.count,
                usedPngquant: false,
                usedOxipng: false
            )
        }

        var bestData = rawPngData
        var bestFileURL = inputURL
        var didPngquant = false
        var didOxipng = false

        if let pngquantURL = resolveHelperBinary(named: "pngquant") {
            let args = quantizeArguments(speed: 1, quality: quality, input: inputURL, output: quantURL)
            let rc = runTool(pngquantURL, arguments: args)
            if rc == 0,
               let qData = try? Data(contentsOf: quantURL),
               isValidPNG(qData),
               qData.count < bestData.count {
                bestData = qData
                bestFileURL = quantURL
                didPngquant = true
            }
        }

        if case .fullPipeline(let oxipngMax) = mode,
           let oxipngURL = resolveHelperBinary(named: "oxipng") {
            let optLevel = oxipngMax ? "max" : "4"
            let args = ["-o", optLevel, "--strip", "safe", "--out", oxiURL.path, bestFileURL.path]
            let rc = runTool(oxipngURL, arguments: args)
            if rc == 0,
               let oData = try? Data(contentsOf: oxiURL),
               isValidPNG(oData),
               oData.count <= bestData.count {
                bestData = oData
                didOxipng = true
            }
        }

        return PngCompressionResult(
            data: bestData,
            originalBytes: rawPngData.count,
            compressedBytes: bestData.count,
            usedPngquant: didPngquant,
            usedOxipng: didOxipng
        )
    }

    /// Runs lossless `oxipng -o max --strip safe` on an already-quantized (or raw) PNG buffer.
    public static func optimizeWithOxipng(
        _ currentPngData: Data,
        originalBytes: Int,
        usedPngquant: Bool,
        oxipngMax: Bool = true
    ) -> PngCompressionResult {
        guard isValidPNG(currentPngData),
              let oxipngURL = resolveHelperBinary(named: "oxipng") else {
            return PngCompressionResult(
                data: currentPngData,
                originalBytes: originalBytes,
                compressedBytes: currentPngData.count,
                usedPngquant: usedPngquant,
                usedOxipng: false
            )
        }
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("isnip-oxi-\(UUID().uuidString)", isDirectory: true)
        guard (try? fm.createDirectory(at: workDir, withIntermediateDirectories: true)) != nil else {
            return PngCompressionResult(
                data: currentPngData,
                originalBytes: originalBytes,
                compressedBytes: currentPngData.count,
                usedPngquant: usedPngquant,
                usedOxipng: false
            )
        }
        defer { try? fm.removeItem(at: workDir) }

        let inURL = workDir.appendingPathComponent("in.png")
        let outURL = workDir.appendingPathComponent("out.png")
        guard (try? currentPngData.write(to: inURL, options: .atomic)) != nil else {
            return PngCompressionResult(
                data: currentPngData,
                originalBytes: originalBytes,
                compressedBytes: currentPngData.count,
                usedPngquant: usedPngquant,
                usedOxipng: false
            )
        }
        let optLevel = oxipngMax ? "max" : "4"
        let rc = runTool(oxipngURL, arguments: ["-o", optLevel, "--strip", "safe", "--out", outURL.path, inURL.path])
        if rc == 0,
           let outData = try? Data(contentsOf: outURL),
           isValidPNG(outData),
           outData.count <= currentPngData.count {
            return PngCompressionResult(
                data: outData,
                originalBytes: originalBytes,
                compressedBytes: outData.count,
                usedPngquant: usedPngquant,
                usedOxipng: true
            )
        }
        return PngCompressionResult(
            data: currentPngData,
            originalBytes: originalBytes,
            compressedBytes: currentPngData.count,
            usedPngquant: usedPngquant,
            usedOxipng: false
        )
    }
}

public enum ImageEncoder {
    /// Computes physical DPI metadata (`72 * scale`, e.g. `144 DPI` / `5669 px/m` on 2x Retina) matching macOS `screencapture`
    /// so macOS Preview, Finder Quick Look, Notes, Browsers, and `NSImage` open screenshots at exact 1:1 physical Retina scale
    /// instead of magnifying 2x (`72 DPI`) with bilinear blur.
    public static func dpiForBackingScale(_ scale: Double) -> Double {
        let effectiveScale = (scale.isFinite && scale >= 1.0) ? scale : 1.0
        return 72.0 * effectiveScale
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
            let props = dpiProperties(for: .png, scale: scale)
            let raw = try encodeWithImageIO(image, utType: UTType.png.identifier, properties: props)
            if smartPngCompression {
                return PngSmartCompressor.compress(raw, quality: pngQuality, mode: .fullPipeline(oxipngMax: oxipngMax)).data
            }
            return raw
        case .jpeg:
            let props = dpiProperties(for: .jpeg, scale: scale, jpegQuality: jpegQuality)
            return try encodeWithImageIO(image, utType: UTType.jpeg.identifier, properties: props)
        case .webp:
            guard image.width <= 16384 && image.height <= 16384 else {
                throw ImageEncodingError.webpDimensionsExceeded(width: image.width, height: image.height)
            }
            guard let buf = PixelBufferRGBA(cgImage: image) else {
                throw ImageEncodingError.invalidImage
            }
            return VP8LLosslessEncoder.encode(buf, scale: scale)
        }
    }

    public static func encodePNGWithReport(
        _ image: CGImage,
        scale: Double = 1.0,
        smartCompression: Bool,
        quality: PngCompressionQualityPreset = .visuallyLossless,
        mode: PngSmartCompressor.Mode = .fullPipeline(oxipngMax: true)
    ) throws -> PngCompressionResult {
        let props = dpiProperties(for: .png, scale: scale)
        let raw = try encodeWithImageIO(image, utType: UTType.png.identifier, properties: props)
        guard smartCompression else {
            return PngCompressionResult(
                data: raw,
                originalBytes: raw.count,
                compressedBytes: raw.count,
                usedPngquant: false,
                usedOxipng: false
            )
        }
        return PngSmartCompressor.compress(raw, quality: quality, mode: mode)
    }

    private static func encodeWithImageIO(_ image: CGImage, utType: String, properties: [CFString: Any]?) throws -> Data {
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, utType as CFString, 1, nil) else {
            throw ImageEncodingError.destinationCreationFailed
        }
        CGImageDestinationAddImage(dest, image, properties as CFDictionary?)
        guard CGImageDestinationFinalize(dest) else {
            throw ImageEncodingError.finalizeFailed
        }
        return mutableData as Data
    }
}

/// Pure-Swift RFC 9649 compliant Lossless WebP (VP8L) encoder with Subtract-Green transform and LZ77 spatial back-references.
public enum VP8LLosslessEncoder {
    private static let clOrder = [17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]

    private struct BitWriter {
        private(set) var bytes: [UInt8] = []
        private var buffer: UInt64 = 0
        private var bitCount: Int = 0

        mutating func writeBits(_ value: Int, count: Int) {
            guard count > 0 else { return }
            let mask: UInt64 = count == 64 ? ~0 : ((1 << count) - 1)
            buffer |= (UInt64(bitPattern: Int64(value)) & mask) << bitCount
            bitCount += count
            while bitCount >= 8 {
                bytes.append(UInt8(truncatingIfNeeded: buffer))
                buffer >>= 8
                bitCount -= 8
            }
        }

        mutating func finish() -> [UInt8] {
            if bitCount > 0 {
                bytes.append(UInt8(truncatingIfNeeded: buffer))
                buffer = 0
                bitCount = 0
            }
            return bytes
        }
    }

    private struct PrefixCode {
        let lengths: [Int]
        let codes: [Int]
        let singleSymbol: Int?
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

        var scale = 1
        while true {
            struct Node {
                let weight: Int
                let symbol: Int
                let left: Int
                let right: Int
            }
            var nodes: [Node] = active.map {
                Node(weight: max(1, ($0.element + scale - 1) / scale), symbol: $0.offset, left: -1, right: -1)
            }
            var available = Array(0..<nodes.count)
            while available.count > 1 {
                available.sort { nodes[$0].weight < nodes[$1].weight }
                let a = available.removeFirst()
                let b = available.removeFirst()
                let parent = Node(weight: nodes[a].weight + nodes[b].weight, symbol: -1, left: a, right: b)
                nodes.append(parent)
                available.append(nodes.count - 1)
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
            dfs(available[0], 0)
            if maxDepth <= maxBits {
                return lengths
            }
            scale *= 2
        }
    }

    private static func writePrefixTree(_ freqs: [Int], bw: inout BitWriter) -> PrefixCode {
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

    public static func encode(_ buffer: PixelBufferRGBA, scale: Double = 1.0) -> Data {
        let width = buffer.width
        let height = buffer.height
        let rgba = buffer.rgba
        let count = width * height

        var argb = Array(repeating: UInt32(0), count: count)
        var hasAlpha = false
        rgba.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            for idx in 0..<count {
                let r = base[idx * 4]
                let g = base[idx * 4 + 1]
                let b = base[idx * 4 + 2]
                let a = base[idx * 4 + 3]
                if a != 255 { hasAlpha = true }
                let rSub = r &- g
                let bSub = b &- g
                argb[idx] = (UInt32(a) << 24) | (UInt32(rSub) << 16) | (UInt32(g) << 8) | UInt32(bSub)
            }
        }

        enum Op {
            case literal(UInt32)
            case copy(length: Int, distCode: Int)
        }
        var ops: [Op] = []
        ops.reserveCapacity(count / 2)

        let hashBits = 14
        var hashTable = Array(repeating: -1, count: 1 << hashBits)
        @inline(__always)
        func hashPixel(_ p: UInt32) -> Int {
            Int((p &* 0x1e35a7bd) >> (32 - hashBits))
        }

        var pos = 0
        while pos < count {
            let p = argb[pos]
            var bestLen = 0
            var bestDistCode = 0

            if pos >= 1 && argb[pos - 1] == p {
                var l = 1
                let limit = min(4096, count - pos)
                while l < limit && argb[pos + l] == argb[pos - 1 + l] { l += 1 }
                if l > bestLen { bestLen = l; bestDistCode = 2 }
            }
            if pos >= width && argb[pos - width] == p {
                var l = 1
                let limit = min(4096, count - pos)
                while l < limit && argb[pos + l] == argb[pos - width + l] { l += 1 }
                if l > bestLen { bestLen = l; bestDistCode = 1 }
            }

            let h = hashPixel(p)
            let prev = hashTable[h]
            hashTable[h] = pos
            if prev >= 0 && pos - prev <= 65536 && pos - prev != 1 && pos - prev != width && argb[prev] == p {
                var l = 1
                let limit = min(4096, count - pos)
                while l < limit && argb[pos + l] == argb[prev + l] { l += 1 }
                if l > bestLen && l >= 3 {
                    bestLen = l
                    bestDistCode = (pos - prev) + 120
                }
            }

            if bestLen >= 2 {
                ops.append(.copy(length: bestLen, distCode: bestDistCode))
                let recordSteps = min(bestLen, 32)
                for step in 1..<recordSteps {
                    hashTable[hashPixel(argb[pos + step])] = pos + step
                }
                pos += bestLen
            } else {
                ops.append(.literal(p))
                pos += 1
            }
        }

        var gFreq = Array(repeating: 0, count: 280)
        var rFreq = Array(repeating: 0, count: 256)
        var bFreq = Array(repeating: 0, count: 256)
        var aFreq = Array(repeating: 0, count: 256)
        var dFreq = Array(repeating: 0, count: 40)

        for op in ops {
            switch op {
            case .literal(let px):
                gFreq[Int((px >> 8) & 0xFF)] += 1
                rFreq[Int((px >> 16) & 0xFF)] += 1
                bFreq[Int(px & 0xFF)] += 1
                aFreq[Int((px >> 24) & 0xFF)] += 1
            case .copy(let length, let distCode):
                gFreq[256 + prefixEncodeValue(length).sym] += 1
                dFreq[prefixEncodeValue(distCode).sym] += 1
            }
        }

        var bw = BitWriter()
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

        let gTree = writePrefixTree(gFreq, bw: &bw)
        let rTree = writePrefixTree(rFreq, bw: &bw)
        let bTree = writePrefixTree(bFreq, bw: &bw)
        let aTree = writePrefixTree(aFreq, bw: &bw)
        let dTree = writePrefixTree(dFreq, bw: &bw)

        @inline(__always)
        func emit(_ sym: Int, _ tree: PrefixCode) {
            if tree.singleSymbol != nil { return }
            bw.writeBits(tree.codes[sym], count: tree.lengths[sym])
        }

        for op in ops {
            switch op {
            case .literal(let px):
                emit(Int((px >> 8) & 0xFF), gTree)
                emit(Int((px >> 16) & 0xFF), rTree)
                emit(Int(px & 0xFF), bTree)
                emit(Int((px >> 24) & 0xFF), aTree)
            case .copy(let length, let distCode):
                let lenEnc = prefixEncodeValue(length)
                emit(256 + lenEnc.sym, gTree)
                if lenEnc.extraBits > 0 { bw.writeBits(lenEnc.extraVal, count: lenEnc.extraBits) }
                let distEnc = prefixEncodeValue(distCode)
                emit(distEnc.sym, dTree)
                if distEnc.extraBits > 0 { bw.writeBits(distEnc.extraVal, count: distEnc.extraBits) }
            }
        }

        let vp8l = bw.finish()
        let vp8lLen = UInt32(vp8l.count)
        let paddedVp8lLen = vp8lLen + (vp8lLen & 1)

        let dpi = ImageEncoder.dpiForBackingScale(scale)
        if dpi > 72.05 {
            let exif = makeMinimalDPIExifPayload(dpi: dpi)
            let exifLen = UInt32(exif.count)
            let paddedExifLen = exifLen + (exifLen & 1)
            let vp8xFlags: UInt32 = 0x08 | (hasAlpha ? 0x10 : 0x00) // EXIF metadata + optional Alpha
            let wMinus1 = UInt32(max(0, width - 1))
            let hMinus1 = UInt32(max(0, height - 1))
            // "WEBP" (4) + ("VP8X" 8 + 10) + ("VP8L" 8 + paddedVp8lLen) + ("EXIF" 8 + paddedExifLen)
            let riffLen: UInt32 = 4 + 18 + (8 + paddedVp8lLen) + (8 + paddedExifLen)

            var out = Data()
            out.reserveCapacity(Int(8 + riffLen))
            out.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // RIFF
            withUnsafeBytes(of: riffLen.littleEndian) { out.append(contentsOf: $0) }
            out.append(contentsOf: [0x57, 0x45, 0x42, 0x50]) // WEBP

            out.append(contentsOf: [0x56, 0x50, 0x38, 0x58]) // VP8X
            let vp8xLen: UInt32 = 10
            withUnsafeBytes(of: vp8xLen.littleEndian) { out.append(contentsOf: $0) }
            withUnsafeBytes(of: vp8xFlags.littleEndian) { out.append(contentsOf: $0) }
            out.append(UInt8(truncatingIfNeeded: wMinus1))
            out.append(UInt8(truncatingIfNeeded: wMinus1 >> 8))
            out.append(UInt8(truncatingIfNeeded: wMinus1 >> 16))
            out.append(UInt8(truncatingIfNeeded: hMinus1))
            out.append(UInt8(truncatingIfNeeded: hMinus1 >> 8))
            out.append(UInt8(truncatingIfNeeded: hMinus1 >> 16))

            out.append(contentsOf: [0x56, 0x50, 0x38, 0x4C]) // VP8L
            withUnsafeBytes(of: vp8lLen.littleEndian) { out.append(contentsOf: $0) }
            out.append(contentsOf: vp8l)
            if (vp8lLen & 1) == 1 { out.append(0) }

            out.append(contentsOf: [0x45, 0x58, 0x49, 0x46]) // EXIF
            withUnsafeBytes(of: exifLen.littleEndian) { out.append(contentsOf: $0) }
            out.append(contentsOf: exif)
            if (exifLen & 1) == 1 { out.append(0) }
            return out
        }

        let riffLen = 4 + 8 + paddedVp8lLen
        var out = Data()
        out.reserveCapacity(Int(8 + riffLen))
        out.append(contentsOf: [0x52, 0x49, 0x46, 0x46])
        withUnsafeBytes(of: riffLen.littleEndian) { out.append(contentsOf: $0) }
        out.append(contentsOf: [0x57, 0x45, 0x42, 0x50])
        out.append(contentsOf: [0x56, 0x50, 0x38, 0x4C])
        withUnsafeBytes(of: vp8lLen.littleEndian) { out.append(contentsOf: $0) }
        out.append(contentsOf: vp8l)
        if (vp8lLen & 1) == 1 { out.append(0) }
        return out
    }
}
