import Darwin
import Foundation
import ImageIO
import zlib

/// Read a regular file through a pinned FD, without trusting its extension or following a symlink/FIFO.
struct FileFingerprint: Equatable {
    let device: dev_t, inode: ino_t, size: Int, seconds: Int, nanos: Int
    let permissions: mode_t
    init?(_ s: stat) {
        guard s.st_mode & S_IFMT == S_IFREG, let size = Int(exactly: s.st_size), size >= 0 else { return nil }
        device = s.st_dev; inode = s.st_ino; self.size = size
        seconds = s.st_mtimespec.tv_sec; nanos = s.st_mtimespec.tv_nsec
        permissions = s.st_mode & 0o7777
    }
    init?(at url: URL) {
        var s = stat()
        guard lstat(url.path, &s) == 0 else { return nil }
        self.init(s)
    }
}

struct PNGGeometry {
    let width: Int, height: Int
    let dpiX: Double, dpiY: Double

    init?(_ url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 else { return nil }
        width = w; height = h
        let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any]
        dpiX = (png?[kCGImagePropertyPNGXPixelsPerMeter] as? Double).map { $0 * 0.0254 } ?? (properties[kCGImagePropertyDPIWidth] as? Double ?? 72)
        dpiY = (png?[kCGImagePropertyPNGYPixelsPerMeter] as? Double).map { $0 * 0.0254 } ?? (properties[kCGImagePropertyDPIHeight] as? Double ?? 72)
    }
}

private final class PNGScanlines {
    private var stream = z_stream()
    private var rows: [(count: Int, length: Int)]
    private var rowOffset = 0
    private var ended = false
    private var buffer = [UInt8](repeating: 0, count: 65536)

    init?(width: Int, height: Int, bits: Int, interlaced: Bool) {
        let passes = interlaced ? [(0,0,8,8),(4,0,8,8),(0,4,4,8),(2,0,4,4),(0,2,2,4),(1,0,2,2),(0,1,1,2)] : [(0,0,1,1)]
        rows = passes.reversed().compactMap { x, y, dx, dy in
            guard width > x, height > y else { return nil }
            return ((height - y + dy - 1) / dy, 1 + (((width - x + dx - 1) / dx) * bits + 7) / 8)
        }
        guard inflateInit_(&stream, zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
    }
    deinit { inflateEnd(&stream) }
    var complete: Bool { ended && rows.isEmpty && rowOffset == 0 }

    func feed(_ data: Data, valid: () -> Bool) -> Bool {
        guard !ended || data.isEmpty else { return false }
        return data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = UInt32(input.count)
            while stream.avail_in > 0 {
                guard valid() else { return false }
                let rc = buffer.withUnsafeMutableBufferPointer { output in
                    stream.next_out = output.baseAddress
                    stream.avail_out = UInt32(output.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                guard rc == Z_OK || rc == Z_STREAM_END else { return false }
                let end = buffer.count - Int(stream.avail_out)
                var index = 0
                while index < end {
                    guard let row = rows.last, rowOffset != 0 || buffer[index] <= 4 else { return false }
                    let n = min(end - index, row.length - rowOffset)
                    index += n
                    rowOffset += n
                    if rowOffset == row.length {
                        rowOffset = 0
                        rows[rows.count - 1].count -= 1
                        if rows.last?.count == 0 { rows.removeLast() }
                    }
                }
                if rc == Z_STREAM_END { ended = true; return stream.avail_in == 0 }
            }
            return true
        }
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
        guard read(8) == Data([137,80,78,71,13,10,26,10]) else { return false }
        var remaining = identity.size - 8, palette = false, color = 0, sawIDAT = false, previous = ""
        var raster: PNGScanlines?
        while remaining >= 12 {
            guard let length = read(4).map(word).map(Int.init), length <= remaining - 12,
                  let name = read(4) else { return false }
            remaining -= length + 12
            let type = String(decoding: name, as: UTF8.self)
            if raster == nil && type != "IHDR" { return false }
            var crc = name.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, 4) }
            var n = length
            switch type {
            case "IHDR": guard previous.isEmpty, length == 13 else { return false }
            case "PLTE":
                guard !palette, !sawIDAT, ![0,4].contains(color), length > 0, length <= 768, length.isMultiple(of: 3) else { return false }
                palette = true
            case "IDAT":
                guard !sawIDAT || previous == type, color != 3 || palette else { return false }
                sawIDAT = true
            case "IEND": guard length == 0, remaining == 0, raster?.complete == true else { return false }
            default: guard name[0] & 32 != 0 else { return false }
            }
            while n > 0 {
                guard let block = read(min(n, 65536)) else { return false }
                crc = block.withUnsafeBytes { crc32(crc, $0.bindMemory(to: UInt8.self).baseAddress, UInt32(block.count)) }
                n -= block.count
                if type == "IHDR" {
                    color = Int(block[9])
                    let validDepths = [0:[1,2,4,8,16], 2:[8,16], 3:[1,2,4,8], 4:[8,16], 6:[8,16]]
                    guard word(block) == geometry.width, word(block.dropFirst(4)) == geometry.height,
                          let channels = [0:1,2:3,3:1,4:2,6:4][color], validDepths[color]?.contains(Int(block[8])) == true,
                          block[10] == 0, block[11] == 0, block[12] <= 1 else { return false }
                    raster = PNGScanlines(width: geometry.width, height: geometry.height, bits: channels * Int(block[8]), interlaced: block[12] == 1)
                } else if type == "IDAT", raster?.feed(block, valid: valid) != true { return false }
            }
            guard read(4).map(word) == UInt32(crc) else { return false }
            if type == "IEND" {
                guard valid(), let actual = PNGGeometry(url) else { return false }
                return abs(actual.dpiX - geometry.dpiX) < 0.5 && abs(actual.dpiY - geometry.dpiY) < 0.5
                    && FileFingerprint(at: url) == identity && valid()
            }
            previous = type
        }
        return false
    }
}
