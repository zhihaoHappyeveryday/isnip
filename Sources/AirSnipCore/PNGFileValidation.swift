import Darwin
import Foundation
import ImageIO
import zlib

/// Read a regular file through a pinned FD, without trusting its extension or following a symlink/FIFO.
package struct FileFingerprint: Equatable {
    package let device: dev_t, inode: ino_t, size: Int, seconds: Int, nanos: Int
    let permissions: mode_t
    init?(_ s: stat) {
        guard s.st_mode & S_IFMT == S_IFREG, let size = Int(exactly: s.st_size), size >= 0 else { return nil }
        device = s.st_dev; inode = s.st_ino; self.size = size
        seconds = s.st_mtimespec.tv_sec; nanos = s.st_mtimespec.tv_nsec
        permissions = s.st_mode & 0o7777
    }
    package init?(at url: URL) {
        var s = stat()
        guard lstat(url.path, &s) == 0 else { return nil }
        self.init(s)
    }
}

struct PNGGeometry {
    let width: Int, height: Int
    let dpiX: Double, dpiY: Double

    init(width: Int, height: Int, dpi: Double) {
        self.width = width
        self.height = height
        self.dpiX = dpi
        self.dpiY = dpi
    }

    init?(_ url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        self.init(source: source)
    }

    init?(source: CGImageSource) {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 else { return nil }
        width = w
        height = h
        let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any]
        // Prefer pHYs: ImageIO rounds its top-level DPI, and no DPI means one point per pixel.
        dpiX = (png?[kCGImagePropertyPNGXPixelsPerMeter] as? Double).map { $0 * 0.0254 } ?? (properties[kCGImagePropertyDPIWidth] as? Double ?? 72)
        dpiY = (png?[kCGImagePropertyPNGYPixelsPerMeter] as? Double).map { $0 * 0.0254 } ?? (properties[kCGImagePropertyDPIHeight] as? Double ?? 72)
    }

    func matchesDensity(of other: Self) -> Bool {
        abs(dpiX - other.dpiX) < 0.5 && abs(dpiY - other.dpiY) < 0.5
    }
}

private struct PNGHeader {
    let width: Int, height: Int
    let depth: Int, color: Int
    let bitsPerPixel: Int
    let interlaced: Bool

    private static let depths = [0: [1, 2, 4, 8, 16], 2: [8, 16], 3: [1, 2, 4, 8], 4: [8, 16], 6: [8, 16]]
    private static let channels = [0: 1, 2: 3, 3: 1, 4: 2, 6: 4]

    init?(_ bytes: UnsafeRawBufferPointer) {
        depth = Int(bytes[8])
        color = Int(bytes[9])
        guard bytes[10] == 0, bytes[11] == 0, bytes[12] <= 1,
              Self.depths[color]?.contains(depth) == true, let channels = Self.channels[color] else { return nil }
        width = Int(UInt32(bigEndian: bytes.loadUnaligned(as: UInt32.self)))
        height = Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))
        bitsPerPixel = channels * depth
        interlaced = bytes[12] == 1
    }

    func scanlines() -> PNGScanlines? {
        PNGScanlines(width: width, height: height, bits: bitsPerPixel, interlaced: interlaced)
    }
}

private final class PNGScanlines {
    private var stream = z_stream()
    private var rows: [(count: Int, length: Int, pixels: Int)]
    private let bits: Int
    private var rowFilter: UInt8 = 0
    private var previousIndexedRow = [UInt8]()
    private var indexedRow = [UInt8]()
    private var rowOffset = 0
    private var ended = false
    private var buffer = [UInt8](repeating: 0, count: 65536)

    init?(width: Int, height: Int, bits: Int, interlaced: Bool) {
        self.bits = bits
        let passes = interlaced ? [(0,0,8,8),(4,0,8,8),(0,4,4,8),(2,0,4,4),(0,2,2,4),(1,0,2,2),(0,1,1,2)] : [(0,0,1,1)]
        rows = passes.reversed().compactMap { x, y, dx, dy in
            guard width > x, height > y else { return nil }
            let pixels = (width - x + dx - 1) / dx
            return ((height - y + dy - 1) / dy, 1 + (pixels * bits + 7) / 8, pixels)
        }
        guard inflateInit_(&stream, zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
    }
    deinit { inflateEnd(&stream) }
    var complete: Bool { ended && rows.isEmpty && rowOffset == 0 }
    var coversClipboardRowLengths: Bool { rows.allSatisfy { $0.length <= UInt32.max } }

    // Indexed PNGs may have fewer palette entries than the bit depth permits. Unfilter
    // only those rows, including Adam7 pass boundaries, before trusting their indices.
    private func appendIndexByte(_ byte: UInt8, column: Int, pixels: Int, colors: Int) -> Bool {
        let left = indexedRow.last ?? 0
        let above = previousIndexedRow.isEmpty ? 0 : previousIndexedRow[column]
        let upperLeft = column == 0 || previousIndexedRow.isEmpty ? 0 : previousIndexedRow[column - 1]
        let predictor: UInt8
        switch rowFilter {
        case 1: predictor = left
        case 2: predictor = above
        case 3: predictor = UInt8((Int(left) + Int(above)) / 2)
        case 4:
            let p = Int(left) + Int(above) - Int(upperLeft)
            let a = abs(p - Int(left)), b = abs(p - Int(above)), c = abs(p - Int(upperLeft))
            predictor = a <= b && a <= c ? left : (b <= c ? above : upperLeft)
        default: predictor = 0
        }
        let value = byte &+ predictor
        indexedRow.append(value)
        let perByte = 8 / bits, mask = (1 << bits) - 1
        for i in 0..<min(perByte, pixels - column * perByte) {
            if (Int(value) >> (8 - (i + 1) * bits)) & mask >= colors { return false }
        }
        return true
    }

    func feed(_ data: Data, paletteCount: Int?, valid: () -> Bool) -> Bool {
        data.withUnsafeBytes { feed($0, paletteCount: paletteCount, valid: valid) }
    }

    func feed(_ input: UnsafeRawBufferPointer, paletteCount: Int?, valid: () -> Bool) -> Bool {
        guard !ended || input.isEmpty else { return false }
        guard !input.isEmpty else { return true }
        stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
        stream.avail_in = UInt32(input.count)
        repeat {
            guard valid() else { return false }
            let result = buffer.withUnsafeMutableBufferPointer { output in
                stream.next_out = output.baseAddress
                stream.avail_out = UInt32(output.count)
                return inflate(&stream, Z_NO_FLUSH)
            }
            if result == Z_BUF_ERROR, stream.avail_in == 0 { return true }
            guard result == Z_OK || result == Z_STREAM_END else { return false }
            let end = buffer.count - Int(stream.avail_out)
            var index = 0
            while index < end {
                guard let row = rows.last, rowOffset != 0 || buffer[index] <= 4 else { return false }
                let count = min(end - index, row.length - rowOffset)
                if let colors = paletteCount, colors < (1 << bits) {
                    for i in 0..<count {
                        let offset = rowOffset + i
                        if offset == 0 { rowFilter = buffer[index + i] }
                        else if !appendIndexByte(buffer[index + i], column: offset - 1, pixels: row.pixels, colors: colors) { return false }
                    }
                }
                index += count
                rowOffset += count
                if rowOffset == row.length {
                    rowOffset = 0
                    rows[rows.count - 1].count -= 1
                    if !indexedRow.isEmpty {
                        swap(&indexedRow, &previousIndexedRow)
                        indexedRow.removeAll(keepingCapacity: true)
                    }
                    if rows.last?.count == 0 {
                        rows.removeLast()
                        previousIndexedRow.removeAll(keepingCapacity: true)
                    }
                }
            }
            if result == Z_STREAM_END {
                ended = true
                return stream.avail_in == 0
            }
        } while stream.avail_in > 0 || stream.avail_out == 0
        return true
    }
}

enum PNGFileValidation {
    static func accepts(_ url: URL, smallerThan upper: Int, matching geometry: PNGGeometry, valid: () -> Bool) -> Bool {
        guard valid(), let identity = FileFingerprint(at: url), identity.size < upper, identity.size >= 45 else { return false }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0, FileFingerprint(st) == identity else { return false }
        func read(_ n: Int) -> Data? {
            guard valid(), let data = try? file.read(upToCount: n), data.count == n else { return nil }
            return data
        }
        func word(_ data: Data) -> UInt32 { data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) } }
        guard read(8) == Data(PNGMemoryValidation.signature) else { return false }
        var remaining = identity.size - 8, paletteCount = 0, depth = 0, color = 0, sawIDAT = false, previous = ""
        var sawTransparency = false, sawDensity = false
        var raster: PNGScanlines?
        while remaining >= 12 {
            guard let length = read(4).map(word).map(Int.init), length <= remaining - 12,
                  let name = read(4) else { return false }
            remaining -= length + 12
            let type = String(decoding: name, as: UTF8.self)
            if raster == nil && type != "IHDR" { return false }
            guard name.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }), name[2] & 32 == 0 else { return false }
            var crc = name.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, 4) }
            var n = length
            switch type {
            case "IHDR": guard previous.isEmpty, length == 13 else { return false }
            case "PLTE":
                guard paletteCount == 0, !sawTransparency, !sawIDAT, ![0,4].contains(color), length > 0, length <= 768, length.isMultiple(of: 3) else { return false }
                paletteCount = length / 3
                guard color != 3 || paletteCount <= 1 << depth else { return false }
            case "tRNS":
                guard !sawTransparency, !sawIDAT, color == 0 && length == 2 || color == 2 && length == 6
                    || color == 3 && length > 0 && length <= paletteCount else { return false }
                sawTransparency = true
            case "pHYs":
                guard !sawDensity, !sawIDAT, length == 9 else { return false }
                sawDensity = true
            case "IDAT":
                guard !sawIDAT || previous == type, color != 3 || paletteCount > 0 else { return false }
                sawIDAT = true
            case "IEND": guard length == 0, remaining == 0, raster?.complete == true else { return false }
            default: guard name[0] & 32 != 0 else { return false }
            }
            while n > 0 {
                guard let block = read(min(n, 65536)) else { return false }
                crc = block.withUnsafeBytes { crc32(crc, $0.bindMemory(to: UInt8.self).baseAddress, UInt32(block.count)) }
                n -= block.count
                if type == "IHDR" {
                    guard let header = block.withUnsafeBytes(PNGHeader.init),
                          header.width == geometry.width, header.height == geometry.height else { return false }
                    depth = header.depth
                    color = header.color
                    raster = header.scanlines()
                } else if type == "pHYs", block[8] > 1 { return false }
                else if type == "IDAT", raster?.feed(block, paletteCount: color == 3 ? paletteCount : nil, valid: valid) != true { return false }
            }
            guard read(4).map(word) == UInt32(crc) else { return false }
            if type == "IEND" {
                guard valid(), let actual = PNGGeometry(url) else { return false }
                return actual.matchesDensity(of: geometry)
                    && FileFingerprint(at: url) == identity && valid()
            }
            previous = type
        }
        return false
    }
}

// ImageIO alone can tolerate corrupt chunks. Scan without copying the raster.
enum PNGMemoryValidation {
    static let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]

    static func validateRaster(_ data: Data, width: Int, height: Int, depth: Int, valid: () -> Bool) -> Bool {
        scanRaster(data, width: width, height: height, backingDepth: depth, valid: valid)
    }

    static func validateClipboardRaster(_ data: Data, width: Int, height: Int) -> Bool {
        scanRaster(data, width: width, height: height, backingDepth: nil, valid: { true })
    }

    private static func scanRaster(_ data: Data, width: Int, height: Int, backingDepth: Int?, valid: () -> Bool) -> Bool {
        guard valid(), width > 0, height > 0 else { return false }
        var raster: PNGScanlines?
        var compressedCount = 0
        let complete = scan(data, readHeader: { header in
            guard header.width == width, header.height == height,
                  backingDepth == nil || header.depth == backingDepth,
                  let scanlines = header.scanlines() else { return false }
            raster = scanlines
            return backingDepth != nil || scanlines.coversClipboardRowLengths
        }, readImageData: { bytes, paletteCount in
            // Only backing and file validation enforce palette indices. Clipboard still
            // asks ImageIO to decode and report a complete image after this scan.
            if backingDepth == nil {
                compressedCount += bytes.count
                guard compressedCount <= UInt32.max else { return false }
            }
            return raster?.feed(bytes, paletteCount: backingDepth == nil ? nil : paletteCount, valid: valid) == true
        })
        return complete && raster?.complete == true && valid()
    }

    static func validate(_ data: Data) -> Bool {
        scan(data, readHeader: { _ in true }, readImageData: { _, _ in true })
    }

    private static func scan(
        _ data: Data, readHeader: (PNGHeader) -> Bool, readImageData: (UnsafeRawBufferPointer, Int?) -> Bool
    ) -> Bool {
        guard data.count >= 33, data.starts(with: signature) else { return false }
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
            var offset = signature.count
            var imageDataLength = 0
            var previous = ""
            var paletteCount = 0
            var startedImageData = false
            while bytes.count - offset >= 12 {
                let length = Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                guard length <= Int(Int32.max), length <= bytes.count - offset - 12 else { return false }
                let type = String(decoding: bytes[offset + 4..<offset + 8], as: UTF8.self)
                let payload = bytes.bindMemory(to: UInt8.self).baseAddress!.advanced(by: offset + 4)
                let storedCRC = bytes.loadUnaligned(fromByteOffset: offset + 8 + length, as: UInt32.self)
                guard crc32(0, payload, UInt32(length + 4)) == UInt32(bigEndian: storedCRC) else { return false }
                if previous.isEmpty && type != "IHDR" { return false }
                offset += length + 12
                switch type {
                case "IHDR":
                    guard previous.isEmpty, length == 13,
                          let header = PNGHeader(UnsafeRawBufferPointer(start: payload + 4, count: length)),
                          readHeader(header) else { return false }
                case "PLTE":
                    guard paletteCount == 0, !startedImageData, bytes[25] != 0, bytes[25] != 4, length > 0,
                          length <= 768, length.isMultiple(of: 3) else { return false }
                    paletteCount = length / 3
                case "IDAT":
                    let indexed = bytes[25] == 3
                    guard !startedImageData || previous == "IDAT", !indexed || paletteCount > 0 else { return false }
                    startedImageData = true
                    imageDataLength += length
                    guard readImageData(UnsafeRawBufferPointer(start: payload + 4, count: length), indexed ? paletteCount : nil) else { return false }
                case "IEND":
                    return length == 0 && offset == bytes.count && imageDataLength > 0
                default:
                    // Unknown critical chunks cannot be safely ignored.
                    guard payload.pointee & 0x20 != 0 else { return false }
                }
                previous = type
            }
            return false
        }
    }
}
