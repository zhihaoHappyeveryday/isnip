import CoreGraphics
import Foundation
import zlib

/// Writes a lossless PNG in short raster bands.
package enum StreamingPNG {
    package static func acceptsRaster(_ image: CGImage) -> Bool {
        guard let space = image.colorSpace, space.name == CGColorSpace.sRGB,
              space == CGColorSpace(name: CGColorSpace.sRGB), image.bitsPerComponent == 8,
              !image.bitmapInfo.contains(.floatComponents), image.decode == nil else { return false }
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast, .premultipliedFirst, .premultipliedLast: return true
        default: return false // Straight alpha can carry meaningful RGB even at alpha zero.
        }
    }

    package static func writeRaster(_ image: CGImage, scale: Double, to url: URL) throws {
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        let output: (Data) throws -> Void = { try file.write(contentsOf: $0) }
        let width = image.width, height = image.height
        try output(Data(PNGMemoryValidation.signature))
        try chunk("IHDR", (UInt32(width).pngBytes + UInt32(height).pngBytes + [8, 6, 0, 0, 0])[...], to: output)
        try chunk("sRGB", [0], to: output)
        try chunk("pHYs", density(scale), to: output)

        let deflater = try Deflater(output: output)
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

        init(output: @escaping (Data) throws -> Void) throws {
            self.output = output
            guard deflateInit_(&stream, Z_BEST_SPEED, zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK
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
