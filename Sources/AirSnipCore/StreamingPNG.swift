import CoreGraphics
import Foundation
import ImageIO
import zlib

/// Writes short raster bands, or changes a PNG's compression without decoding its pixels.
package enum StreamingPNG {
    package enum Compression: Int32 {
        case fast = 1
        case high = 6

        package init(config: AirSnipConfig) {
            self = config.smartPngCompression && config.compressClipboardPng ? .high : .fast
        }
    }

    package static func validatedOriginal(_ url: URL) -> (width: Int, height: Int, estimatedBytes: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) == 1,
              let geometry = PNGGeometry(source: source),
              PNGFileValidation.accepts(url, smallerThan: Int.max, matching: geometry, valid: { true }) else { return nil }
        return (geometry.width, geometry.height, PixelCost.decodedEstimate(source) ?? Int.max)
    }

    package static func acceptsRaster(_ image: CGImage) -> Bool {
        guard let space = image.colorSpace, space.name == CGColorSpace.sRGB,
              space == CGColorSpace(name: CGColorSpace.sRGB), image.bitsPerComponent == 8,
              !image.bitmapInfo.contains(.floatComponents), image.decode == nil else { return false }
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast, .premultipliedFirst, .premultipliedLast: return true
        default: return false // Straight alpha can carry meaningful RGB even at alpha zero.
        }
    }

    package static func writeRaster(_ image: CGImage, scale: Double, compression: Compression, to url: URL) throws {
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        try writeRaster(image, scale: scale, compression: compression) { try output.write(contentsOf: $0) }
    }

    package static func rasterData(_ image: CGImage, scale: Double, compression: Compression) throws -> Data {
        var png = Data()
        try writeRaster(image, scale: scale, compression: compression) { png.append($0) }
        return png
    }

    private static func writeRaster(
        _ image: CGImage, scale: Double, compression: Compression, output: @escaping (Data) throws -> Void
    ) throws {
        let width = image.width, height = image.height
        try output(Data(PNGMemoryValidation.signature))
        try chunk("IHDR", (UInt32(width).pngBytes + UInt32(height).pngBytes + [8, 6, 0, 0, 0])[...], to: output)
        try chunk("sRGB", [0], to: output)
        try chunk("pHYs", density(scale), to: output)

        let deflater = try Deflater(compression, output: output)
        let source = ImagePixelSource(image)
        let stride = width * 4
        let bandRows = 32
        let scanline = stride + 1
        var band = [UInt8](repeating: 0, count: min(bandRows, height) * scanline)
        for top in Swift.stride(from: 0, to: height, by: bandRows) {
            try autoreleasepool {
                let rows = min(bandRows, height - top)
                guard let pixels = source.pixels(in: PixelRect(x: 0, y: top, width: width, height: rows))
                else { throw ImageEncodingError.finalizeFailed }
                band.withUnsafeMutableBufferPointer { output in
                    pixels.rgba.withUnsafeBufferPointer { input in
                        for y in 0..<rows {
                            let row = input.baseAddress! + y * stride
                            let line = output.baseAddress! + y * scanline
                            line[0] = 1 // Sub: subtract the previous pixel in each channel.
                            let dest = line + 1
                            memcpy(dest, row, 4)
                            for i in 4..<stride { dest[i] = row[i] &- row[i - 4] }
                        }
                    }
                }
                try band.withUnsafeMutableBufferPointer {
                    try deflater.feed($0.baseAddress, count: rows * scanline)
                }
            }
        }
        try deflater.finish()
        try chunk("IEND", [], to: output)
    }

    /// For ImageIO output and already validated originals. Preserve scanlines, filtering,
    /// ICC/profile and palette chunks verbatim; only pHYs and the IDAT stream change.
    package static func recompress(_ original: URL, scale: Double, compression: Compression, to url: URL) throws {
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        try recompress(original, scale: scale, compression: compression) { try output.write(contentsOf: $0) }
    }

    package static func recompressedData(_ original: URL, scale: Double, compression: Compression) throws -> Data {
        var png = Data()
        try recompress(original, scale: scale, compression: compression) { png.append($0) }
        return png
    }

    package static func recompressedData(_ original: Data, scale: Double, compression: Compression) throws -> Data {
        var png = Data()
        var offset = 0
        try recompress(scale: scale, compression: compression, read: { count in
            guard count <= original.count - offset else { throw CocoaError(.fileReadCorruptFile) }
            defer { offset += count }
            return original.subdata(in: offset..<(offset + count))
        }, output: { png.append($0) })
        return png
    }

    private static func recompress(
        _ original: URL, scale: Double, compression: Compression, output: @escaping (Data) throws -> Void
    ) throws {
        let input = try FileHandle(forReadingFrom: original)
        defer { try? input.close() }
        try recompress(scale: scale, compression: compression, read: { count in
            guard let data = try input.read(upToCount: count), data.count == count else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return data
        }, output: output)
    }

    private static func recompress(
        scale: Double, compression: Compression, read: (Int) throws -> Data, output: @escaping (Data) throws -> Void
    ) throws {
        let signature = try read(8)
        guard signature.elementsEqual(PNGMemoryValidation.signature) else { throw CocoaError(.fileReadCorruptFile) }
        try output(signature)
        var inflater = z_stream()
        guard inflateInit_(&inflater, zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else { throw ImageEncodingError.finalizeFailed }
        defer { inflateEnd(&inflater) }
        let deflater = try Deflater(compression, output: output)
        var inflated = [UInt8](repeating: 0, count: 64 * 1024)
        var started = false
        var ended = false

        while true {
            let header = try read(8)
            var length = Int(header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) })
            let type = String(decoding: header.suffix(4), as: UTF8.self)
            if type == "IDAT" {
                if !started { try chunk("pHYs", density(scale), to: output); started = true }
                while length > 0 {
                    let block = try read(min(length, 64 * 1024))
                    length -= block.count
                    try block.withUnsafeBytes { bytes in
                        inflater.next_in = UnsafeMutablePointer(mutating: bytes.bindMemory(to: UInt8.self).baseAddress)
                        inflater.avail_in = uInt(bytes.count)
                        repeat {
                            guard !ended else { throw CocoaError(.fileReadCorruptFile) }
                            try inflated.withUnsafeMutableBufferPointer { buffer in
                                inflater.next_out = buffer.baseAddress
                                inflater.avail_out = uInt(buffer.count)
                                let status = inflate(&inflater, Z_NO_FLUSH)
                                if status == Z_BUF_ERROR, inflater.avail_in == 0 { return }
                                guard status == Z_OK || status == Z_STREAM_END else { throw CocoaError(.fileReadCorruptFile) }
                                try deflater.feed(buffer.baseAddress, count: buffer.count - Int(inflater.avail_out))
                                if status == Z_STREAM_END {
                                    guard inflater.avail_in == 0 else { throw CocoaError(.fileReadCorruptFile) }
                                    try deflater.finish()
                                    ended = true
                                }
                            }
                        } while !ended && (inflater.avail_in > 0 || inflater.avail_out == 0)
                    }
                }
                _ = try read(4)
            } else {
                guard !started || ended else { throw CocoaError(.fileReadCorruptFile) }
                if type != "pHYs" { try output(header) }
                length += 4 // Copy the original CRC too.
                while length > 0 {
                    let block = try read(min(length, 64 * 1024))
                    length -= block.count
                    if type != "pHYs" { try output(block) }
                }
                if type == "IEND" {
                    guard ended else { throw CocoaError(.fileReadCorruptFile) }
                    return
                }
            }
        }
    }

    private static func density(_ scale: Double) throws -> ArraySlice<UInt8> {
        let dpi = ImageEncoder.dpiForBackingScale(scale)
        guard let ppm = UInt32(exactly: (dpi / 0.0254).rounded()) else { throw ImageEncodingError.invalidImage }
        return (ppm.pngBytes + ppm.pngBytes + [1])[...]
    }

    private static func chunk(_ type: String, _ payload: ArraySlice<UInt8>, to output: (Data) throws -> Void) throws {
        var chunk = Data(UInt32(payload.count).pngBytes)
        chunk.append(contentsOf: type.utf8)
        chunk.append(contentsOf: payload)
        let checksum = chunk.withUnsafeBytes {
            crc32(0, $0.bindMemory(to: UInt8.self).baseAddress! + 4, uInt($0.count - 4))
        }
        chunk.append(contentsOf: UInt32(checksum).pngBytes)
        try output(chunk)
    }

    private final class Deflater {
        private var stream = z_stream()
        private var compressed = [UInt8](repeating: 0, count: 64 * 1024)
        private let output: (Data) throws -> Void

        init(_ compression: Compression, output: @escaping (Data) throws -> Void) throws {
            self.output = output
            guard deflateInit_(&stream, compression.rawValue, zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK
            else { throw ImageEncodingError.finalizeFailed }
        }
        deinit { deflateEnd(&stream) }

        func feed(_ bytes: UnsafeMutablePointer<UInt8>?, count: Int) throws {
            if count > 0 { try write(bytes, count: count, flush: Z_NO_FLUSH) }
        }

        func finish() throws { try write(nil, count: 0, flush: Z_FINISH) }

        private func write(_ bytes: UnsafeMutablePointer<UInt8>?, count: Int, flush: Int32) throws {
            stream.next_in = bytes
            stream.avail_in = uInt(count)
            var status = Z_OK
            repeat {
                let written = compressed.withUnsafeMutableBufferPointer { buffer in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(buffer.count)
                    status = deflate(&stream, flush)
                    return buffer.count - Int(stream.avail_out)
                }
                guard status == Z_OK || status == Z_STREAM_END else { throw ImageEncodingError.finalizeFailed }
                if written > 0 { try chunk("IDAT", compressed.prefix(written), to: output) }
            } while stream.avail_in > 0 || (flush == Z_FINISH && status != Z_STREAM_END)
        }
    }
}

private extension UInt32 {
    var pngBytes: [UInt8] { withUnsafeBytes(of: bigEndian) { Array($0) } }
}
