import Foundation
import CoreGraphics
import simd

public struct LongshotParams: Equatable, Sendable {
    public var minRatio: Double
    public var minFixedRows: Int

    public init(minRatio: Double = 0.88, minFixedRows: Int = 8) {
        self.minRatio = minRatio
        self.minFixedRows = minFixedRows
    }
}

public struct LongshotMatch: Equatable, Sendable {
    /// >0 scrolled down (content moved up); <0 scrolled up (content moved down); 0 still
    public var offset: Int
    /// Inclusive start, exclusive end row in `new` frame to append/prepend
    public var startRow: Int
    public var endRow: Int
    public var confident: Bool
    /// Number of trailing overlap rows to refresh in-place when dynamic/lazy-loaded bottom content finished rendering
    public var overlapRefreshRows: Int

    public init(offset: Int, startRow: Int, endRow: Int, confident: Bool, overlapRefreshRows: Int = 0) {
        self.offset = offset
        self.startRow = startRow
        self.endRow = endRow
        self.confident = confident
        self.overlapRefreshRows = overlapRefreshRows
    }
}

@inline(__always)
private func rgbDifference<T: BinaryInteger>(_ a: [T], _ i: Int, _ b: [T], _ j: Int) -> Int {
    abs(Int(a[i]) - Int(b[j]))
        + abs(Int(a[i + 1]) - Int(b[j + 1]))
        + abs(Int(a[i + 2]) - Int(b[j + 2]))
}

/// A read-only crop of straight RGBA pixels; the array backing is shared.
fileprivate struct PixelView: Sendable {
    let bytes: [UInt8]
    let stride: Int
    let width: Int
    let height: Int
    private let origin: Int

    init(_ image: PixelBufferRGBA) {
        self.init(bytes: image.rgba, stride: image.width * 4, width: image.width, height: image.height)
    }

    init(bytes: [UInt8], stride: Int, width: Int, height: Int, origin: Int = 0) {
        self.bytes = bytes
        self.stride = stride
        self.width = width
        self.height = height
        self.origin = origin
    }

    func cropped(to rect: PixelRect) -> PixelView? {
        let crop = rect.clamped(toWidth: width, height: height)
        guard !crop.isEmpty else { return nil }
        return PixelView(bytes: bytes, stride: stride, width: crop.width, height: crop.height,
                         origin: index(x: crop.x, y: crop.y))
    }

    func index(x: Int = 0, y: Int) -> Int { origin + y * stride + x * 4 }

    func row(_ y: Int) -> ArraySlice<UInt8> {
        let start = index(y: y)
        return bytes[start..<(start + width * 4)]
    }

    func hasSamePixels(as other: PixelView) -> Bool {
        guard width == other.width, height == other.height else { return false }
        let rowBytes = width * 4
        return bytes.withUnsafeBytes { a in
            other.bytes.withUnsafeBytes { b in
                let left = a.baseAddress!.advanced(by: origin)
                let right = b.baseAddress!.advanced(by: other.origin)
                if left == right && stride == other.stride { return true }
                if stride == rowBytes && other.stride == rowBytes {
                    return memcmp(left, right, rowBytes * height) == 0
                }
                return (0..<height).allSatisfy { y in
                    memcmp(left + y * stride, right + y * other.stride, rowBytes) == 0
                }
            }
        }
    }
}

/// Multi-bin perceptual horizontal row signatures (RGB block averages in 1/8-unit fixed point + horizontal edge contrast).
/// Resilient to macOS Retina ColorSync/compositor subpixel noise, right-edge scrollbars, fixed sidebars, and animated avatars,
/// while remaining strict against false matches on sparse white webpages.
struct RowSignatures: Sendable {
    // Keep an exact scalar reference for unqualified architectures and replay tests.
    #if arch(arm64)
    @TaskLocal static var useScalar = false
    #else
    @TaskLocal static var useScalar = true
    #endif

    private let scalar: Bool
    let width: Int
    let height: Int
    let binCount: Int
    let startX: Int
    let endX: Int
    /// Packed `[r8, g8, b8, edge8]` (`UInt16`, 1/8 RGB scale `0..2040`) of length `height * binCount * 4`
    let data: [UInt16]
    fileprivate init(_ image: PixelView) {
        self.init(width: image.width, height: image.height, row: image.row)
    }

    init(rgba: [UInt8], width: Int, height: Int, startX: Int? = nil, endX: Int? = nil) {
        let stride = width * 4
        self.init(width: width, height: height, startX: startX, endX: endX,
                  valid: rgba.count >= stride * height) { y in rgba[(y * stride)..<((y + 1) * stride)] }
    }

    init(width: Int, height: Int, startX: Int? = nil, endX: Int? = nil, valid: Bool = true,
         row: (Int) -> ArraySlice<UInt8>) {
        self.width = width
        self.height = height
        guard width > 0, height > 0, valid else {
            self.scalar = true
            self.binCount = 0
            self.startX = 0
            self.endX = 0
            self.data = []
            return
        }

        let margin = LongshotStitcher.defaultHorizontalMargin(forWidth: width)
        let x0 = max(0, min(width - 1, startX ?? margin))
        let x1 = max(x0 + 1, min(width, endX ?? (width - margin)))
        let innerW = x1 - x0
        let bins = min(32, max(4, innerW / 4))
        // Use SIMD only when every bin can fill a four-sample group after
        // its predecessor. Vector setup for just a few bins costs more.
        let scalar = innerW < bins * 5 || Self.useScalar

        self.scalar = scalar
        self.startX = x0
        self.endX = x1
        self.binCount = bins

        var out = [UInt16](repeating: 0, count: height * bins * 4)

        var binRanges: [(start: Int, step: Int, count: Int)] = []
        binRanges.reserveCapacity(bins)
        for b in 0..<bins {
            let bx0 = x0 + (b * innerW) / bins
            let bx1 = max(bx0 + 1, x0 + ((b + 1) * innerW) / bins)
            let bw = bx1 - bx0
            let step = max(1, bw / 32)
            binRanges.append((bx0, step, (bw - 1) / step + 1))
        }

        for y in 0..<height {
            row(y).withUnsafeBufferPointer { ptr in
                guard let rowPtr = ptr.baseAddress else { return }
                let rowOutBase = y * bins * 4

                for b in 0..<bins {
                    let range = binRanges[b]
                    let stats = Self.sample(rowPtr + range.start * 4, count: range.count, stride: range.step * 4, scalar: scalar)
                    let dst = rowOutBase + b * 4
                    let count = Int32(range.count)
                    let averages = (stats.rgb &* 8) / count
                    out[dst] = UInt16(averages.x)
                    out[dst + 1] = UInt16(averages.y)
                    out[dst + 2] = UInt16(averages.z)
                    let edgeDenom = max(1, range.count - 1) * 3
                    out[dst + 3] = UInt16(min(2040, stats.edge * 8 / edgeDenom))
                }
            }
        }
        self.data = out
    }

    @inline(__always)
    private static func sample(_ row: UnsafePointer<UInt8>, count: Int, stride: Int, scalar: Bool)
        -> (rgb: SIMD4<Int32>, edge: Int) {
        var previous = UnsafeRawPointer(row)
        var rgb = SIMD4<Int32>(wideningAt: previous)
        var edge = 0
        var remaining = count - 1

        if !scalar {
            // Two pairs of packed RGBA samples per load. Widen before subtracting
            // and keep the predecessor from the same bin, including at a group seam.
            var colors = SIMD8<Int16>.zero
            var edges = SIMD8<Int16>.zero
            while remaining >= 4 {
                let current = pixels(previous + stride, stride: stride)
                let prior = pixels(previous, stride: stride)
                let low = SIMD8<Int16>(truncatingIfNeeded: current.lowHalf)
                let high = SIMD8<Int16>(truncatingIfNeeded: current.highHalf)
                let beforeLow = SIMD8<Int16>(truncatingIfNeeded: prior.lowHalf)
                let beforeHigh = SIMD8<Int16>(truncatingIfNeeded: prior.highHalf)
                colors &+= low &+ high
                edges &+= simd_abs(low &- beforeLow) &+ simd_abs(high &- beforeHigh)
                previous += stride * 4
                remaining -= 4
            }
            // A bin has at most 63 samples: 63 × 255 fits in signed 16 bits.
            rgb &+= SIMD4<Int32>(truncatingIfNeeded: colors.lowHalf &+ colors.highHalf)
            edge = (edges.lowHalf &+ edges.highHalf).rgbSum
        }
        var red = Int32(rgb.x), green = Int32(rgb.y), blue = Int32(rgb.z)
        var prior = previous.assumingMemoryBound(to: UInt8.self)
        while remaining > 0 {
            let pixel = prior + stride
            let r = Int32(pixel[0]), g = Int32(pixel[1]), b = Int32(pixel[2])
            red &+= r
            green &+= g
            blue &+= b
            edge += abs(Int(r) - Int(prior[0])) + abs(Int(g) - Int(prior[1])) + abs(Int(b) - Int(prior[2]))
            prior = pixel
            remaining -= 1
        }
        return (SIMD4(red, green, blue, 0), edge)
    }

    @inline(__always)
    private static func pixels(_ bytes: UnsafeRawPointer, stride: Int) -> SIMD16<UInt8> {
        if stride == 4 { return bytes.loadUnaligned(as: SIMD16<UInt8>.self) }
        let samples = SIMD4<UInt32>(bytes.loadUnaligned(as: UInt32.self),
                                   bytes.loadUnaligned(fromByteOffset: stride, as: UInt32.self),
                                   bytes.loadUnaligned(fromByteOffset: stride * 2, as: UInt32.self),
                                   bytes.loadUnaligned(fromByteOffset: stride * 3, as: UInt32.self))
        return unsafeBitCast(samples, to: SIMD16<UInt8>.self)
    }

    @inline(__always)
    private func difference(_ left: UnsafePointer<UInt16>, _ right: UnsafePointer<UInt16>) -> SIMD4<Int32> {
        if scalar {
            return SIMD4(abs(Int32(left[0]) - Int32(right[0])), abs(Int32(left[1]) - Int32(right[1])),
                         abs(Int32(left[2]) - Int32(right[2])), abs(Int32(left[3]) - Int32(right[3])))
        }
        let a = SIMD4<Int32>(truncatingIfNeeded: UnsafeRawPointer(left).loadUnaligned(as: SIMD4<UInt16>.self))
        let b = SIMD4<Int32>(truncatingIfNeeded: UnsafeRawPointer(right).loadUnaligned(as: SIMD4<UInt16>.self))
        return simd_abs(a &- b)
    }

    /// Mean per-channel RGB difference (in `0..255` scale) between `self[rowA]` and `other[rowB]` across `bins`.
    @inline(__always)
    func rowDiff(rowA: Int, other: RowSignatures, rowB: Int, bins: [Int]) -> Double {
        guard !bins.isEmpty else { return 255.0 }
        let baseA = rowA * binCount * 4
        let baseB = rowB * other.binCount * 4
        let diff8 = data.withUnsafeBufferPointer { left in
            other.data.withUnsafeBufferPointer { right in
                let a = left.baseAddress! + baseA, b = right.baseAddress! + baseB
                return bins.reduce(0) { sum, bin in
                    sum + difference(a + bin * 4, b + bin * 4).rgbSum
                }
            }
        }
        return Double(diff8) / Double(bins.count * 24)
    }

    /// Perceptual row match across `bins`: tolerates ±3.5 RGB subpixel noise everywhere, and allows 1–2 outlier bins
    /// (e.g. animated user avatar) ONLY when at least 3 other matching bins carry real horizontal visual structure.
    @inline(__always)
    func rowsMatch(rowA: Int, other: RowSignatures, rowB: Int, bins: [Int]) -> Bool {
        let count = bins.count
        guard count > 0 else { return false }
        let baseA = rowA * binCount * 4
        let baseB = rowB * other.binCount * 4

        // Per-bin threshold in 1/8 RGB units summed across R+G+B (`24` = 1.0 RGB/channel; `216` = 9.0 RGB/channel sum = 3.0 RGB avg/channel)
        let binRGBTol8 = 216
        let binEdgeTol8 = 96

        let refA0 = baseA + bins[0] * 4
        let refA1 = baseA + bins[count - 1] * 4
        let bgR = (Int(data[refA0]) + Int(data[refA1])) / 2
        let bgG = (Int(data[refA0 + 1]) + Int(data[refA1 + 1])) / 2
        let bgB = (Int(data[refA0 + 2]) + Int(data[refA1 + 2])) / 2

        var outlierBins = 0
        var structuredMatchingBins = 0
        var matchedDiffSum8 = 0
        let hardMaxOutliers = count >= 16 ? max(1, count / 12) : 0

        let survived = data.withUnsafeBufferPointer { left in
            other.data.withUnsafeBufferPointer { right in
                let a = left.baseAddress! + baseA, b = right.baseAddress! + baseB
                for bin in bins {
                    let ia = bin * 4
                    let delta = difference(a + ia, b + ia)
                    let rgbDiff = delta.rgbSum
                    if rgbDiff <= binRGBTol8 && delta.w <= binEdgeTol8 {
                        matchedDiffSum8 += rgbDiff
                        let dev = abs(Int(a[ia]) - bgR) + abs(Int(a[ia + 1]) - bgG) + abs(Int(a[ia + 2]) - bgB)
                        if dev > 64 || a[ia + 3] > 24 { structuredMatchingBins += 1 }
                    } else {
                        outlierBins += 1
                        if outlierBins > hardMaxOutliers { return false }
                    }
                }
                return true
            }
        }
        guard survived else { return false }

        if outlierBins > 0 && structuredMatchingBins < 3 {
            // Prevent a short 1-2 word line on a white page from ever falsely matching a blank white row!
            return false
        }

        let matchedCount = max(1, count - outlierBins)
        // Average per-channel diff across matching bins must be <= ~1.8 RGB (`1.8 * 24 = 43.2`)
        return matchedDiffSum8 <= matchedCount * 44
    }

    /// True if row `y` differs perceptually from row `y - 1` in at least one active bin (marks text/UI edges vs uniform background).
    @inline(__always)
    func isVerticalFeature(row y: Int, bins: [Int]) -> Bool {
        guard y > 0, y < height, !bins.isEmpty else { return false }
        let curBase = y * binCount * 4
        let prevBase = (y - 1) * binCount * 4
        var sumDiff8 = 0
        for b in bins {
            let ic = curBase + b * 4
            let ip = prevBase + b * 4
            let d = rgbDifference(data, ic, data, ip)
            if d > 120 { // > 5.0 RGB/channel change in a single bin
                return true
            }
            sumDiff8 += d
        }
        return sumDiff8 > bins.count * 36 // > 1.5 RGB/channel change across the row
    }

    func samples(in rows: Range<Int>) -> ArraySlice<UInt16> {
        let stride = binCount * 4
        return data[(rows.lowerBound * stride)..<(rows.upperBound * stride)]
    }

    /// Finds a displacement supported by separate parts of the same scrolling content.
    func stableColumnsOffset(
        to next: RowSignatures, rows: Range<Int>, expectedOffset: Int? = nil, minRatio: Double
    ) -> Int? {
        let minimumOverlap = max(8, min(40, rows.count / 4))
        let maximumOffset = rows.count - minimumOverlap
        guard binCount == next.binCount, maximumOffset >= 0 else { return nil }
        let stripWidth = binCount >= 16 ? 4 : 2
        let stride = binCount * 4
        var stripVotes: [Int: [Int]] = [:]

        for start in Swift.stride(from: 0, to: binCount - stripWidth + 1, by: stripWidth) {
            let bins = Array(start..<(start + stripWidth))
            func uniqueFeatures(in signatures: RowSignatures) -> [ArraySlice<UInt16>: Int] {
                var features: [ArraySlice<UInt16>: Int] = [:]
                for row in rows.dropFirst() where signatures.isVerticalFeature(row: row, bins: bins) {
                    let lower = row * stride + start * 4
                    let key = signatures.data[lower..<(lower + stripWidth * 4)]
                    features[key] = features[key] == nil ? row : -1
                }
                return features
            }

            let before = uniqueFeatures(in: self)
            let after = uniqueFeatures(in: next)
            var featureVotes: [Int: Int] = [:]
            for (key, newRow) in after where newRow >= 0 {
                guard let oldRow = before[key], oldRow >= 0 else { continue }
                let offset = oldRow - newRow
                guard abs(offset) <= maximumOffset, expectedOffset == nil || expectedOffset == offset else { continue }
                featureVotes[offset, default: 0] += 1
            }

            for (offset, count) in featureVotes where count >= 4 {
                let oldStart = rows.lowerBound + max(0, offset)
                let newStart = rows.lowerBound + max(0, -offset)
                let overlap = rows.count - abs(offset)
                var matching = 0
                for row in 0..<overlap where rowsMatch(rowA: oldStart + row, other: next, rowB: newStart + row, bins: bins) {
                    matching += 1
                }
                if Double(matching) >= Double(overlap) * minRatio {
                    stripVotes[offset, default: []].append(start)
                }
            }
        }

        let offsets = stripVotes.filter { _, strips in
            guard strips.count >= 2, let left = strips.first, let right = strips.last else { return false }
            // Without an independent offset, a sidebar alone must not establish the body's movement.
            return expectedOffset != nil || right - left >= binCount / 2
        }.keys
        return offsets.count == 1 ? offsets.first : nil
    }

    /// Identifies horizontal bins belonging to the scrolling content area, automatically excluding static sidebars
    /// (including stationary sidebar pills/highlights) and wide empty margins when content columns moved.
    static func detectScrollingBins(prev: RowSignatures, next: RowSignatures, bandTop: Int, bandBottom: Int) -> [Int] {
        let bins = min(prev.binCount, next.binCount)
        guard bins > 0 else { return [] }
        let allBins = Array(0..<bins)
        let y0 = max(0, min(prev.height - 1, bandTop))
        let y1 = max(y0 + 1, min(prev.height, bandBottom))
        let span = y1 - y0
        guard bins >= 8, span >= 16 else { return allBins }

        let yStep = max(1, span / 96)
        var statDiffPerBin = [Double](repeating: 0, count: bins)
        var maxStatDiffPerBin = [Double](repeating: 0, count: bins)

        for b in 0..<bins {
            var statSum = 0
            var maxDiff = 0
            var count = 0
            var y = y0
            while y < y1 {
                let ip = (y * prev.binCount + b) * 4
                let inx = (y * next.binCount + b) * 4
                let d = rgbDifference(prev.data, ip, next.data, inx)
                statSum += d
                if d > maxDiff { maxDiff = d }
                count += 1
                y += yStep
            }
            statDiffPerBin[b] = Double(statSum) / Double(max(1, count) * 24)
            maxStatDiffPerBin[b] = Double(maxDiff) / 24.0
        }

        let movingBins = allBins.filter { b in
            statDiffPerBin[b] > 1.8 || maxStatDiffPerBin[b] > 12.0
        }
        guard movingBins.count >= max(3, bins / 5) else {
            return allBins
        }
        return movingBins
    }
}

private extension SIMD4 where Scalar == Int32 {
    init(wideningAt bytes: UnsafeRawPointer) {
        self.init(truncatingIfNeeded: bytes.loadUnaligned(as: SIMD4<UInt8>.self))
    }
}

private extension SIMD4 where Scalar: FixedWidthInteger {
    var rgbSum: Int { Int(x) + Int(y) + Int(z) }
}

public enum LongshotStitcher {
    public static func rowHash(_ bytes: UnsafePointer<UInt8>, count: Int) -> UInt64 {
        let offsetBasis: UInt64 = 0xcbf2_9ce4_8422_2325
        let prime: UInt64 = 0x0000_0100_0000_01b3
        var h = offsetBasis
        let chunks = count / 8
        for c in 0..<chunks {
            var v: UInt64 = 0
            let base = c * 8
            for b in 0..<8 {
                v |= UInt64(bytes[base + b] & 0xFC) << (b * 8)
            }
            h = (h ^ v) &* prime
        }
        for i in (chunks * 8)..<count {
            h = (h ^ UInt64(bytes[i] & 0xFC)) &* prime
        }
        return h
    }

    public static func defaultHorizontalMargin(forWidth width: Int) -> Int {
        width >= 96 ? min(64, width / 12) : 0
    }

    public static func rowHashes(
        rgba: [UInt8],
        width: Int,
        height: Int,
        startX: Int? = nil,
        endX: Int? = nil
    ) -> [UInt64] {
        guard width > 0, height > 0 else { return [] }
        let (stride, strideOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !strideOverflow else { return [] }
        let (required, sizeOverflow) = height.multipliedReportingOverflow(by: stride)
        guard !sizeOverflow, rgba.count >= required else { return [] }
        let margin = defaultHorizontalMargin(forWidth: width)
        let x0 = max(0, min(width - 1, startX ?? margin))
        let x1 = max(x0 + 1, min(width, endX ?? (width - margin)))
        let byteOffset = x0 * 4
        let byteCount = (x1 - x0) * 4

        var result = [UInt64](repeating: 0, count: height)
        rgba.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            for y in 0..<height {
                result[y] = rowHash(base.advanced(by: y * stride + byteOffset), count: byteCount)
            }
        }
        return result
    }

    private static func hasVisualStructure(
        _ image: PixelView, rows: Range<Int>, startX: Int, endX: Int
    ) -> Bool {
        guard !rows.isEmpty, endX > startX else { return false }
        let first = image.index(x: startX, y: rows.lowerBound)
        let xStep = max(1, (endX - startX) / 28)
        let yStep = max(1, rows.count / 16)
        for y in Swift.stride(from: rows.lowerBound, to: rows.upperBound, by: yStep) {
            for x in Swift.stride(from: startX, to: endX, by: xStep) {
                let offset = image.index(x: x, y: y)
                if (0..<3).contains(where: { abs(Int(image.bytes[offset + $0]) - Int(image.bytes[first + $0])) > 6 }) {
                    return true
                }
            }
        }
        return false
    }

    private static func preliminaryStaticRegions(
        prev: RowSignatures, next: RowSignatures, first: PixelView, params: LongshotParams
    ) -> (top: Int, bottom: Int) {
        let height = prev.height
        let bins = Array(0..<prev.binCount)
        func fixedRows(percent: Int, available: Int, bottom: Bool) -> Int {
            let limit = min(available, max(params.minFixedRows, height * percent / 100))
            var rows = 0
            while rows < limit {
                let y = bottom ? height - 1 - rows : rows
                guard prev.rowDiff(rowA: y, other: next, rowB: y, bins: bins) <= 3.2 else { break }
                rows += 1
            }
            let range = bottom ? (height - rows)..<height : 0..<rows
            return rows >= params.minFixedRows
                && hasVisualStructure(first, rows: range, startX: prev.startX, endX: prev.endX) ? rows : 0
        }
        let top = fixedRows(percent: 42, available: height, bottom: false)
        return (top, fixedRows(percent: 35, available: height - top, bottom: true))
    }

    /// Detects stationary rounded window corners at the bottom-left / bottom-right of a full-window capture so corner notches
    /// are held in the rolling bottom cap instead of repeating at every stitch seam.
    private static func detectBottomCornerCapRows(
        first: PixelView, next: PixelView,
        headerHeight: Int,
        currentFooter: Int
    ) -> Int {
        let width = first.width
        let height = first.height
        guard width >= 400, height >= 400, currentFooter < 64 else { return currentFooter }

        let midY = max(headerHeight + 24, min(height - 64, height / 2))
        let maxScan = min(64, max(0, height - headerHeight - 96))
        guard maxScan >= 8 else { return currentFooter }

        let edgeProbeCols = [0, 1, 2, 3, 4, 5, width - 6, width - 5, width - 4, width - 3, width - 2, width - 1]
        var highestCornerB = -1

        for b in 0..<maxScan {
            let y = height - 1 - b
            var hasStationaryCornerExterior = false
            for x in edgeProbeCols where x >= 0 && x < width {
                let o = first.index(x: x, y: y)
                let m = first.index(x: x, y: midY)
                let n = next.index(x: x, y: y)
                let diffFromStraightEdge = rgbDifference(first.bytes, o, first.bytes, m)
                let statDiff = rgbDifference(first.bytes, o, next.bytes, n)
                if diffFromStraightEdge > 84 && statDiff <= 18 {
                    hasStationaryCornerExterior = true
                    break
                }
            }
            if hasStationaryCornerExterior {
                highestCornerB = b
            }
        }

        if highestCornerB + 1 >= 8 {
            return max(currentFooter, min(64, highestCornerB + 3))
        }
        return currentFooter
    }

    /// Detects a stationary structured left sidebar (`0 ..< endX`) and extracts a clean, vertically-invariant background+divider
    /// cross-section row so subsequent appended segments extend a clean sidebar column instead of repeating chopped sidebar menus.
    fileprivate static func detectLeftSidebarExtrusionRow(
        first: PixelView, next: PixelView,
        bodyTop: Int,
        bodyBottom: Int
    ) -> SidebarFill? {
        let width = first.width
        let height = first.height
        let bodyH = bodyBottom - bodyTop
        guard width >= 480, height >= 320, bodyH >= 160 else { return nil }

        let maxSidebarW = (width * 35) / 100
        let stripW = 8
        var stationaryEndX = 0

        var sx = 0
        while sx + stripW <= maxSidebarW {
            var diffSum = 0
            var samples = 0
            for y in Swift.stride(from: bodyTop + 8, to: bodyBottom - 8, by: 4) {
                for x in Swift.stride(from: sx, to: sx + stripW, by: 2) {
                    let o = first.index(x: x, y: y)
                    let n = next.index(x: x, y: y)
                    diffSum += rgbDifference(first.bytes, o, next.bytes, n)
                    samples += 3
                }
            }
            let mad = Double(diffSum) / Double(max(1, samples))
            if mad <= 1.8 {
                stationaryEndX = sx + stripW
                sx += stripW
            } else {
                break
            }
        }

        guard stationaryEndX >= 64 else { return nil }

        // Check that this stationary left region actually contains sidebar text/icons (not just a blank margin)
        var textLikeRows = 0
        for y in Swift.stride(from: bodyTop + 8, to: bodyBottom - 8, by: 2) {
            var transitions = 0
            for x in 6..<(stationaryEndX - 6) {
                let o = first.index(x: x, y: y)
                let p = o - 4
                let stepDiff = rgbDifference(first.bytes, o, first.bytes, p)
                if stepDiff > 24 {
                    transitions += 1
                }
            }
            if transitions >= 8 {
                textLikeRows += 1
            }
        }
        guard textLikeRows >= 8 else { return nil }

        // Find the cleanest vertically-invariant gap row (preserves exact window left edge + sidebar background + vertical divider)
        var bestRow: (y: Int, score: Int)?
        for y in (bodyTop + 10)..<(bodyBottom - 10) {
            let rPrev = first.index(y: y - 2)
            let rCur = first.index(y: y)
            let rNext = first.index(y: y + 2)

            var maxVertDiff = 0
            var horizTransitions = 0
            for x in 0..<stationaryEndX {
                let c = rCur + x * 4
                let vp = rPrev + x * 4
                let vn = rNext + x * 4
                let vd1 = rgbDifference(first.bytes, c, first.bytes, vp)
                let vd2 = rgbDifference(first.bytes, c, first.bytes, vn)
                let vd = max(vd1, vd2)
                if vd > maxVertDiff {
                    maxVertDiff = vd
                    if maxVertDiff > 12 { break }
                }
                if x > 0 {
                    let prevPx = c - 4
                    let hd = rgbDifference(first.bytes, c, first.bytes, prevPx)
                    if hd > 18 {
                        horizTransitions += 1
                    }
                }
            }

            guard maxVertDiff <= 12, horizTransitions <= 8 else { continue }
            let score = horizTransitions * 100 + maxVertDiff
            if score < (bestRow?.score ?? .max) { bestRow = (y, score) }
        }

        guard let chosen = bestRow else { return nil }
        let rowBytes = Array(first.row(chosen.y).prefix(stationaryEndX * 4))
        return SidebarFill(columns: 0..<stationaryEndX, rowBytes: rowBytes, smoothsFirstSeam: true)
    }

    /// Atomically discovers fixed/sticky `headerHeight`, `footerHeight`, and initial scroll `LongshotMatch` between `first` and `next`.
    /// Handles opaque browser toolbars (even when active tab spinners/titles update at `y = 0..30`), translucent `backdrop-filter: blur`
    /// sticky site headers, fixed left/right sidebars, and bottom window borders / status bars.
    fileprivate static func discoverInitialStep(
        firstSig: RowSignatures,
        nextSig: RowSignatures,
        first: PixelView,
        next: PixelView,
        params: LongshotParams,
        includesWindowCorners: Bool = true
    ) -> (headerHeight: Int, footerHeight: Int, activeBins: [Int], match: LongshotMatch)? {
        let height = firstSig.height
        guard height >= 16, firstSig.binCount > 0 else { return nil }

        let activeBins = RowSignatures.detectScrollingBins(
            prev: firstSig,
            next: nextSig,
            bandTop: (height * 26) / 100,
            bandBottom: (height * 82) / 100
        )

        let (staticTop, staticBottom) = preliminaryStaticRegions(
            prev: firstSig, next: nextSig, first: first, params: params
        )

        // Probe interior vertical bands so unstripped sticky headers (or tab bars with changing favicons) never poison shift discovery
        var probeBands: [(top: Int, bottom: Int)] = [(staticTop, staticBottom)]
        if height >= 96 {
            let pTop24 = max(staticTop, (height * 24) / 100)
            let pTop36 = max(staticTop, (height * 36) / 100)
            let pBot16 = max(staticBottom, (height * 16) / 100)
            probeBands.append((pTop24, staticBottom))
            probeBands.append((pTop36, staticBottom))
            probeBands.append((pTop24, pBot16))
            probeBands.append((staticTop, pBot16))
        }

        var bestProbe: (match: LongshotMatch, score: Double)?
        for band in probeBands where height - band.top - band.bottom >= 20 {
            let candidate = locateWithSignaturesScored(
                prev: firstSig, next: nextSig, fixedTop: band.top, fixedBottom: band.bottom,
                activeBins: activeBins, params: params
            )
            guard candidate.match.confident, candidate.match.offset != 0 else { continue }
            if bestProbe == nil || candidate.score > bestProbe!.score + 0.012 { bestProbe = candidate }
            if candidate.score >= 0.94 { break }
        }

        guard let locked = bestProbe else { return nil }
        let shift = abs(locked.match.offset)
        let earlier = locked.match.offset > 0 ? firstSig : nextSig
        let later = locked.match.offset > 0 ? nextSig : firstSig

        func refineEdge(staticRows: Int, limit: Int, bottom: Bool) -> Int {
            guard limit >= params.minFixedRows else { return staticRows }
            func row(_ depth: Int) -> Int { bottom ? height - 1 - depth : depth }
            func pair(_ depth: Int) -> (Int, Int) {
                let y = row(depth)
                return bottom ? (y, y - shift) : (y + shift, y)
            }
            func shiftMatches(_ depth: Int) -> Bool {
                let (a, b) = pair(depth)
                return earlier.rowsMatch(rowA: a, other: later, rowB: b, bins: activeBins)
            }
            var candidate = staticRows
            for depth in 0..<limit where !shiftMatches(depth) {
                let (a, b) = pair(depth)
                let shiftDiff = earlier.rowDiff(rowA: a, other: later, rowB: b, bins: activeBins)
                let y = row(depth)
                let staticDiff = earlier.rowDiff(rowA: y, other: later, rowB: y, bins: activeBins)
                guard staticDiff <= 5.5 || staticDiff < shiftDiff * 0.60 else { continue }
                // Ignore isolated weak mismatches.
                if (depth > 0 && !shiftMatches(depth - 1))
                    || (depth + 1 < limit && !shiftMatches(depth + 1)) || shiftDiff > 12.0 {
                    candidate = max(candidate, depth + 1)
                }
            }
            let range = bottom ? (height - candidate)..<height : 0..<candidate
            guard candidate >= params.minFixedRows,
                  hasVisualStructure(first, rows: range, startX: firstSig.startX, endX: firstSig.endX) else { return staticRows }
            let stationary = range.reduce(into: 0) { count, y in
                if firstSig.rowDiff(rowA: y, other: nextSig, rowB: y, bins: activeBins) <= 8.5 { count += 1 }
            }
            return Double(stationary) / Double(candidate) >= 0.45 ? candidate : staticRows
        }

        let refinedTop = refineEdge(staticRows: staticTop, limit: min(height * 45 / 100, height - staticBottom - shift - 8),
                                    bottom: false)
        var refinedBottom = refineEdge(staticRows: staticBottom, limit: min(height * 35 / 100, height - refinedTop - shift - 8),
                                       bottom: true)
        if includesWindowCorners {
            refinedBottom = detectBottomCornerCapRows(
                first: first,
                next: next,
                headerHeight: refinedTop,
                currentFooter: refinedBottom
            )
        }

        let finalResult = locateWithSignaturesScored(
            prev: firstSig,
            next: nextSig,
            fixedTop: refinedTop,
            fixedBottom: refinedBottom,
            activeBins: activeBins,
            params: params
        )
        if finalResult.match.confident && finalResult.match.offset != 0 {
            return (refinedTop, refinedBottom, activeBins, finalResult.match)
        }

        // Fallback to preliminary static regions if refined re-check failed
        let staticResult = locateWithSignaturesScored(
            prev: firstSig,
            next: nextSig,
            fixedTop: staticTop,
            fixedBottom: staticBottom,
            activeBins: activeBins,
            params: params
        )
        if staticResult.match.confident && staticResult.match.offset != 0 {
            return (staticTop, staticBottom, activeBins, staticResult.match)
        }
        return nil
    }

    final class ComparisonCounts {
        var indexed = 0
        var full = 0
    }

    /// IDs come from equality of the full packed row, not from hash values. A cached
    /// perceptual result therefore uses exactly the bins and bytes of the original test.
    private final class RowComparisons {
        struct Pair: Hashable { let a, b: Int }
        let prev, next: RowSignatures
        let bins: [Int]
        let beforeIDs, afterIDs: [Int]
        let beforeFeatures, afterFeatures: [Bool]
        let counts: ComparisonCounts?
        private var cache: [Pair: (Bool, Double)] = [:]

        init(_ prev: RowSignatures, _ next: RowSignatures, bins: [Int], reuse: Bool, counts: ComparisonCounts?) {
            self.prev = prev; self.next = next; self.bins = bins; self.counts = counts
            beforeFeatures = (0..<prev.height).map { prev.isVerticalFeature(row: $0, bins: bins) }
            afterFeatures = (0..<next.height).map { next.isVerticalFeature(row: $0, bins: bins) }
            func ids(_ signatures: RowSignatures) -> [Int] {
                guard reuse else { return [] }
                var known: [ArraySlice<UInt16>: Int] = [:]
                let values = (0..<signatures.height).map { y in
                    let signature = signatures.samples(in: y..<(y+1))
                    if let id = known[signature] { return id }
                    known[signature] = y
                    return y
                }
                counts?.indexed += signatures.height
                return known.count < values.count ? values : []
            }
            beforeIDs = ids(prev); afterIDs = ids(next)
        }

        func compare(_ a: Int, _ b: Int) -> (matches: Bool, difference: Double) {
            let pair = Pair(a: beforeIDs.isEmpty ? a : beforeIDs[a], b: afterIDs.isEmpty ? b : afterIDs[b])
            let repeated = !beforeIDs.isEmpty || !afterIDs.isEmpty
            if repeated, let value = cache[pair] { return value }
            counts?.full += 1
            let value = (prev.rowsMatch(rowA: a, other: next, rowB: b, bins: bins),
                         prev.rowDiff(rowA: a, other: next, rowB: b, bins: bins))
            if repeated, cache.count < 4096 { cache[pair] = value }
            return value
        }
    }

    static func locateWithSignaturesScored(
        prev: RowSignatures, next: RowSignatures, fixedTop: Int, fixedBottom: Int, activeBins: [Int],
        params: LongshotParams, reuseComparisons: Bool = true, counts: ComparisonCounts? = nil
    ) -> (match: LongshotMatch, score: Double) {
        let end = prev.height - fixedBottom
        let contentH = end - fixedTop
        let failure = LongshotMatch(offset: 0, startRow: prev.height, endRow: prev.height, confident: false)
        guard contentH >= 8, prev.binCount > 0, next.binCount == prev.binCount else { return (failure, 0) }
        let bins = activeBins.isEmpty ? Array(0..<prev.binCount) : activeBins
        let kernel = ScoringKernel(prev: prev, next: next, bins: bins)
        let still = kernel.score(before: fixedTop, after: fixedTop, rows: contentH)
        let minRatio = params.minRatio
        let zeroFeaturesAgree = still.features == 0 || still.featureRatio >= max(0.82, minRatio - 0.04)
        if still.ratio >= max(0.90, minRatio), zeroFeaturesAgree {
            return (LongshotMatch(offset: 0, startRow: prev.height, endRow: prev.height, confident: true), still.ratio)
        }

        let minOverlap = max(8, min(40, contentH / 12))
        let maxShift = max(1, min(contentH * 92 / 100, contentH - minOverlap))
        let index = RowComparisons(prev, next, bins: bins, reuse: reuseComparisons, counts: counts)
        let body = fixedTop..<end
        let down = kernel.bestShift(.down, body: body, maxShift: maxShift, minRatio: minRatio,
                                    frameHasFeatures: still.features > 0, index: index)
        let up = kernel.bestShift(.up, body: body, maxShift: maxShift, minRatio: minRatio,
                                  frameHasFeatures: still.features > 0, index: index)
        if let down, up == nil || down.score > up!.score + 0.02
            || (abs(down.score - up!.score) <= 0.02 && down.shift <= up!.shift) {
            return (LongshotMatch(offset: down.shift, startRow: end - down.shift, endRow: end, confident: true), down.score)
        }
        if let up {
            return (LongshotMatch(offset: -up.shift, startRow: fixedTop, endRow: fixedTop + up.shift, confident: true), up.score)
        }
        guard contentH >= 80 else { return (failure, 0) }

        // Lazy-loaded bottom content may still have a reliable anchor in the upper overlap.
        if let anchored = kernel.bestShift(.anchor, body: body, maxShift: maxShift, minRatio: minRatio) {
            return (LongshotMatch(offset: anchored.shift, startRow: end - anchored.shift, endRow: end, confident: true,
                                  overlapRefreshRows: anchored.refreshRows), anchored.score)
        }
        let upperRows = contentH * 60 / 100
        let upper = kernel.score(before: fixedTop, after: fixedTop, rows: upperRows)
        if upper.ratio >= 0.94, upper.features >= 4, upper.featureRatio >= 0.90 {
            return (LongshotMatch(offset: 0, startRow: end, endRow: end, confident: true,
                                  overlapRefreshRows: contentH - upperRows), 0.94)
        }
        return (failure, 0)
    }

    private struct ScoringKernel {
        enum Search { case down, up, anchor }

        struct Agreement {
            let rows: Int
            var matches = 0
            var features = 0
            var matchedFeatures = 0
            var difference = 0.0

            var ratio: Double { Double(matches) / Double(rows) }
            var featureRatio: Double { Double(matchedFeatures) / Double(features) }

            func fidelity(weight: Double) -> Double {
                let average = difference / Double(rows)
                return max(0, (4 - min(4, average)) / 4) * weight
            }
        }

        let prev: RowSignatures
        let next: RowSignatures
        let bins: [Int]

        func score(before: Int, after: Int, rows: Int, index: RowComparisons? = nil, fidelity: Bool = false) -> Agreement {
            var result = Agreement(rows: rows)
            for i in 0..<rows {
                let a = before + i, b = after + i
                let equal: Bool
                if let index {
                    let comparison = index.compare(a, b)
                    equal = comparison.matches
                    result.difference += comparison.difference
                } else {
                    equal = prev.rowsMatch(rowA: a, other: next, rowB: b, bins: bins)
                    if fidelity { result.difference += prev.rowDiff(rowA: a, other: next, rowB: b, bins: bins) }
                }
                if equal { result.matches += 1 }
                if i > 0 && (index.map { $0.beforeFeatures[a] || $0.afterFeatures[b] }
                    ?? (prev.isVerticalFeature(row: a, bins: bins) || next.isVerticalFeature(row: b, bins: bins))) {
                    result.features += 1
                    if equal { result.matchedFeatures += 1 }
                }
            }
            return result
        }

        private func passesProbe(before: Int, after: Int, rows: Int, probes: Int, required: Int) -> Bool {
            let step = rows / probes
            var misses = 0
            for i in 0..<probes {
                if !prev.rowsMatch(rowA: before + i * step, other: next, rowB: after + i * step, bins: bins) {
                    misses += 1
                    if misses > probes - required { return false }
                }
            }
            return true
        }

        func bestShift(
            _ search: Search, body: Range<Int>, maxShift: Int, minRatio: Double,
            frameHasFeatures: Bool = false, index: RowComparisons? = nil
        ) -> (shift: Int, refreshRows: Int, score: Double)? {
            let anchor = search == .anchor
            let contentH = body.count
            let top = body.lowerBound
            var best: (shift: Int, refreshRows: Int, score: Double)?

            for shift in 1...maxShift {
                let overlap = contentH - shift
                guard overlap >= (anchor ? 44 : 8) else { continue }
                let rows = anchor ? max(28, overlap * 55 / 100) : overlap
                let before = top + (search == .up ? 0 : shift)
                let after = top + (search == .up ? shift : 0)
                if rows >= (anchor ? 48 : 64),
                   !passesProbe(before: before, after: after, rows: rows, probes: anchor ? 12 : 16, required: anchor ? 9 : 11) {
                    continue
                }

                let agreement = score(before: before, after: after, rows: rows, index: index, fidelity: anchor)
                let narrow = !anchor && contentH >= 120 && overlap < max(24, contentH / 7)
                let requiredRatio = anchor ? max(0.90, min(0.96, minRatio + 0.04)) : (narrow ? max(minRatio, 0.88) : minRatio)
                if agreement.ratio < requiredRatio { continue }
                let minimumFeatures = anchor ? 4 : (frameHasFeatures ? (narrow ? 3 : 1) : 0)
                guard agreement.features >= minimumFeatures else { continue }

                let rawScore: Double
                if agreement.features > 0 {
                    let featureFloor = max(0.70, minRatio - 0.14)
                    let required = anchor ? max(0.84, min(0.94, minRatio)) : (narrow ? max(featureFloor, 0.82) : featureFloor)
                    if agreement.featureRatio < required { continue }
                    rawScore = agreement.featureRatio * 0.70 + agreement.ratio * 0.26
                } else {
                    rawScore = agreement.ratio * 0.96
                }

                let overlapBonus = anchor ? 0 : min(0.014, Double(overlap) / Double(contentH) * 0.020)
                let candidate = rawScore + agreement.fidelity(weight: anchor ? 0.04 : 0.035) + overlapBonus
                if best == nil || candidate > best!.score + (anchor ? 0.008 : 0.006) {
                    best = (shift, overlap - rows, candidate)
                }
            }
            return best
        }
    }
}

public enum LongshotStepResult: Equatable, Sendable {
    case appended(offset: Int, rows: Int)
    case revisited(offset: Int)
    case still
    case failed
    case limitReached
}

/// Pixels from the same window and instant as the output crop. Both rectangles use image pixels.
public struct LongshotContext: Sendable {
    public let image: PixelBufferRGBA
    public let selection: PixelRect
    public let scrollRegion: PixelRect?

    public init(image: PixelBufferRGBA, selection: PixelRect, scrollRegion: PixelRect? = nil) {
        self.image = image
        self.selection = selection
        self.scrollRegion = scrollRegion
    }
}

/// Independent movement in backing pixels, with the visible vertical range of the moving content when available.
public struct LongshotScrollMeasurement: Equatable, Sendable {
    public let offset: Int
    public let viewportRows: Range<Int>?

    public init(offset: Int, viewportRows: Range<Int>? = nil) {
        self.offset = offset
        self.viewportRows = viewportRows
    }
}

extension LongshotContext {
    fileprivate var region: PixelRect {
        scrollRegion ?? PixelRect(x: 0, y: 0, width: image.width, height: image.height)
    }

    fileprivate var selectedPixels: PixelView? {
        guard selection == selection.clamped(toWidth: image.width, height: image.height) else { return nil }
        return PixelView(image).cropped(to: selection)
    }
}

fileprivate struct SidebarFill {
    let columns: Range<Int>
    let rowBytes: [UInt8]
    var smoothsFirstSeam = false
}

/// Signed logical rows allow either end to grow without relocating existing pixels.
struct StitchedRows {
    private final class Page {
        var bytes: [UInt8]
        init(byteCount: Int) { bytes = Array(repeating: 0, count: byteCount) }
        init(copying page: Page) { bytes = page.bytes }
    }
    private let stride: Int
    private(set) var bytesWritten = 0
    private(set) var pagesCopied = 0
    private let pageRows = 16
    private var pages: [Int: Page] = [:]
    private(set) var first = 0
    private(set) var end = 0
    init(width: Int) { stride = width * 4 }

    private func address(_ row: Int) -> (page: Int, byte: Int) {
        let index = row >= 0 ? row / pageRows : (row + 1) / pageRows - 1
        return (index, (row - index * pageRows) * stride)
    }

    func row(_ index: Int) -> ArraySlice<UInt8> {
        let (page, offset) = address(index)
        return pages[page]!.bytes[offset..<(offset + stride)]
    }

    mutating func write(_ bytes: [UInt8], startingAt start: Int) {
        let count = bytes.count / stride
        let view = PixelView(bytes: bytes, stride: stride, width: stride / 4, height: count)
        write(view, rows: 0..<count, startingAt: start)
    }

    fileprivate mutating func write(
        _ source: PixelView, rows: Range<Int>, startingAt start: Int,
        fills: [SidebarFill] = [], fillFrom: Int? = nil
    ) {
        bytesWritten += rows.count * stride
        source.bytes.withUnsafeBytes { input in
            var row = rows.lowerBound
            while row < rows.upperBound {
                let (id, offset) = address(start + row - rows.lowerBound)
                let length = min(rows.upperBound - row, pageRows - offset / stride)
                // Detach the dictionary before testing page identity, so its frozen readers keep their pixels.
                func overwrite(_ page: inout Page) {
                    if !isKnownUniquelyReferenced(&page) {
                        page = Page(copying: page)
                        pagesCopied += 1
                    }
                    page.bytes.withUnsafeMutableBytes { output in
                        let dest = output.baseAddress! + offset
                        let src = input.baseAddress! + source.index(y: row)
                        if source.stride == stride {
                            memcpy(dest, src, length * stride)
                        } else {
                            for y in 0..<length {
                                memcpy(dest + y * stride, src + y * source.stride, stride)
                            }
                        }
                        let fillStart = max(0, (fillFrom ?? row) - row)
                        for fill in fills where fillStart < length {
                            fill.rowBytes.withUnsafeBytes { template in
                                let start = dest + fill.columns.lowerBound * 4
                                for y in fillStart..<length {
                                    memcpy(start + y * stride, template.baseAddress!, template.count)
                                }
                            }
                        }
                    }
                }
                overwrite(&pages[id, default: Page(byteCount: pageRows * stride)])
                row += length
            }
        }
        first = min(first, start)
        end = max(end, start + rows.count)
    }

    mutating func trim(first newFirst: Int, end newEnd: Int) {
        if newFirst == newEnd { pages.removeAll() }
        else {
            for id in address(first).page..<address(newFirst).page { pages[id] = nil }
            for id in (address(newEnd - 1).page + 1)..<(address(end - 1).page + 1) { pages[id] = nil }
        }
        first = newFirst
        end = newEnd
    }
}

/// Only output rows are frozen. The previous capture, matching features and undo history stay with the canvas.
fileprivate struct LongshotRaster {
    let width: Int
    let height: Int
    let seed: PixelView?
    let seedHeight: Int
    let header: [[UInt8]]
    let body: StitchedRows
    let bodyHeight: Int
    let footer: [[UInt8]]

    func row(_ y: Int) -> ArraySlice<UInt8> {
        if let seed {
            return y < seedHeight ? seed.row(y) : body.row(y - seedHeight)
        }
        if y < header.count { return header[y][...] }
        let index = y - header.count
        return index < bodyHeight ? body.row(body.first + index) : footer[index - bodyHeight][...]
    }
}

/// The provider owns an immutable snapshot; canvas writes detach shared pages.
package final class LongshotOutput: @unchecked Sendable {
    private let raster: LongshotRaster
    private let byteCount: Int

    fileprivate init?(_ raster: LongshotRaster) {
        let (pixels, overflow) = raster.width.multipliedReportingOverflow(by: raster.height)
        guard !overflow, pixels > 0, pixels <= Int.max / 4 else { return nil }
        self.raster = raster
        byteCount = pixels * 4
    }

    func readBytes(into buffer: UnsafeMutableRawPointer, at position: Int, count: Int) -> Int {
        guard position >= 0, position < byteCount, count > 0 else { return 0 }
        let stride = raster.width * 4
        let count = min(count, byteCount - position)
        let dest = buffer.assumingMemoryBound(to: UInt8.self)
        var copied = 0
        while copied < count {
            let start = position + copied
            let offset = start % stride
            let length = min(stride - offset, count - copied)
            raster.row(start / stride).withUnsafeBufferPointer { row in
                let end = offset + length
                let alpha = Swift.stride(from: (offset / 4) * 4 + 3, to: ((end - 1) / 4) * 4 + 4, by: 4)
                if alpha.allSatisfy({ row[$0] == 255 }) {
                    memcpy(dest + copied, row.baseAddress! + offset, length)
                } else {
                    // A provider read can begin or end partway through a pixel.
                    for i in offset..<end {
                        let a = Int(row[i | 3])
                        dest[copied + (i - offset)] = i % 4 == 3 ? row[i] : UInt8((Int(row[i]) * a + 127) / 255)
                    }
                }
            }
            copied += length
        }
        return count
    }

    package func makeCGImage() -> CGImage? {
        var callbacks = CGDataProviderDirectCallbacks(
            version: 0, getBytePointer: nil, releaseBytePointer: nil,
            getBytesAtPosition: { info, buffer, offset, count in
                let output = Unmanaged<LongshotOutput>.fromOpaque(info!).takeUnretainedValue()
                return output.readBytes(into: buffer, at: Int(offset), count: count)
            },
            releaseInfo: { info in Unmanaged<LongshotOutput>.fromOpaque(info!).release() }
        )
        let owner = Unmanaged.passRetained(self)
        guard let provider = CGDataProvider(directInfo: owner.toOpaque(), size: off_t(byteCount), callbacks: &callbacks) else {
            owner.release()
            return nil
        }
        return CGImage(width: raster.width, height: raster.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: raster.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

extension LongshotOutput {
    /// ImageIO expands a tall provider image into a full raster for PNG. Write the
    /// same sRGB pixels and physical scale from short bands instead.
    package static func writePNG(_ image: CGImage, scale: Double, to url: URL) throws {
        if StreamingPNG.acceptsRaster(image) {
            try StreamingPNG.writeRaster(image, scale: scale, to: url)
        } else {
            try ImageEncoder.writeOriginalPNG(image, scale: scale, to: url)
        }
    }
}

public final class LongshotCanvas {
    private struct Checkpoint {
        let offset: Int
        let signatures: RowSignatures
    }

    public let width: Int
    public let frameHeight: Int
    public let params: LongshotParams
    public let maxHeight: Int

    private struct SignatureSample {
        let rect: PixelRect
        let rows: RowSignatures
    }

    package struct ContentVersion: Equatable, Sendable {
        fileprivate let lineageID: UUID
        fileprivate let revision: UInt64
    }

    private struct CanvasState {
        var lineageID = UUID()
        var contentRevision: UInt64 = 0
        var firstFrame: PixelView?
        var prevFrame: PixelView?
        var prevSignatures: RowSignatures?
        var previousContext: LongshotContext?
        var contextSample: SignatureSample?
        var contextBody: Range<Int>?
        var checkpoints: [Checkpoint] = []
        var currentOffset = 0
        var earliestOffset = 0
        var furthestOffset = 0
        var lockedActiveBins: [Int]?
        var sidebars: [SidebarFill] = []
        var headerRows: [[UInt8]] = []
        var footerRows: [[UInt8]] = []
        var bodyRows: StitchedRows
        var topRowCount = 0
        var bottomRowCount = 0
        var visibleTailRows = 0
        var segments: [(prepended: Bool, rows: Int, prevFooter: [[UInt8]]?)] = []
        var unstitchedOffset: Int?

        init(width: Int) { bodyRows = StitchedRows(width: width) }
    }

    private var state: CanvasState

    public var headerHeight: Int { state.headerRows.count }
    public var footerHeight: Int { state.footerRows.count }
    public var unstitchedOffset: Int? { state.unstitchedOffset }

    public init(width: Int, frameHeight: Int, params: LongshotParams = LongshotParams(), maxHeight: Int = 30000) {
        self.width = width
        self.frameHeight = frameHeight
        state = CanvasState(width: width)
        self.params = params
        self.maxHeight = maxHeight
    }

    /// Independent match state. Arrays and the page dictionary are value snapshots;
    /// taking the snapshot does not copy a single pixel. The worker owns all its writes.
    package func matchSnapshot() -> LongshotCanvas {
        let copy = LongshotCanvas(width: width, frameHeight: frameHeight, params: params, maxHeight: maxHeight)
        copy.state = state
        return copy
    }

    var rowStorageWrites: Int { state.bodyRows.bytesWritten }
    var rowStoragePagesCopied: Int { state.bodyRows.pagesCopied }
    package var contentVersion: ContentVersion {
        ContentVersion(lineageID: state.lineageID, revision: state.contentRevision)
    }

    private func bumpContentVersion() {
        state.contentRevision &+= 1
    }
    /// Diagnostics inspect storage identities, not byte equality (equal-but-copied rows count separately).
    var footerStorageBytes: Int {
        var addresses = Set<UInt>()
        for version in [state.footerRows] + state.segments.compactMap({ $0.prevFooter }) {
            for row in version {
                row.withUnsafeBytes { _ = addresses.insert(UInt(bitPattern: $0.baseAddress)) }
            }
        }
        return addresses.count * width * 4
    }

    public var contentHeight: Int { state.topRowCount + state.bottomRowCount }

    public var totalHeight: Int {
        if state.firstFrame != nil {
            return min(frameHeight, maxHeight) + state.visibleTailRows
        }
        return headerHeight + contentHeight + footerHeight
    }

    public var canUndo: Bool { state.visibleTailRows > 0 || !state.segments.isEmpty }
    public var segmentCount: Int { state.segments.count }
    public var viewportOffset: Int { state.currentOffset }
    public var isAtCapturedEnd: Bool { state.currentOffset == state.furthestOffset }

    public func seed(_ frame: PixelBufferRGBA) {
        seed(PixelView(frame), context: nil)
    }

    public func seed(_ frame: PixelBufferRGBA, context: LongshotContext) {
        seed(PixelView(frame), context: context)
    }

    package func seed(context: LongshotContext) {
        seed(context.selectedPixels!, context: context)
    }

    private func seed(_ frame: PixelView, context: LongshotContext?, sample: SignatureSample? = nil) {
        precondition(frame.width == width && frame.height == frameHeight)
        let checkpoint = context.flatMap { checkpointSample(for: $0, reuse: sample) }
        let signatures = selectionSignatures(frame, context: context, sample: sample ?? checkpoint)
        let lineage = state.lineageID
        let nextRevision = state.contentRevision &+ 1
        state = CanvasState(width: width)
        state.lineageID = lineage
        state.contentRevision = nextRevision
        state.firstFrame = frame
        rememberFrame(frame, signatures: signatures)
        state.previousContext = context
        if let checkpoint {
            state.contextSample = sample ?? checkpoint
            state.checkpoints = [Checkpoint(offset: 0, signatures: checkpoint.rows)]
        }
    }

    public func push(_ frame: PixelBufferRGBA) -> LongshotStepResult {
        advance(PixelView(frame))
    }

    public func push(
        _ frame: PixelBufferRGBA, context: LongshotContext, downwardOnly: Bool = false,
        refreshStationaryFrame: Bool = true, measurement: LongshotScrollMeasurement? = nil,
        preserveVerifiedEnd: Bool = false
    ) -> LongshotStepResult {
        advance(PixelView(frame), tracking: Tracking(context: context, downwardOnly: downwardOnly,
                refreshStationaryFrame: refreshStationaryFrame, measurement: measurement, preserveVerifiedEnd: preserveVerifiedEnd))
    }

    package func push(
        context: LongshotContext, downwardOnly: Bool = false, refreshStationaryFrame: Bool = true,
        measurement: LongshotScrollMeasurement? = nil, preserveVerifiedEnd: Bool = false
    ) -> LongshotStepResult {
        advance(context.selectedPixels, tracking: Tracking(context: context, downwardOnly: downwardOnly,
                refreshStationaryFrame: refreshStationaryFrame, measurement: measurement, preserveVerifiedEnd: preserveVerifiedEnd))
    }

    private struct Tracking {
        let context: LongshotContext
        var downwardOnly = false
        var refreshStationaryFrame = true
        var measurement: LongshotScrollMeasurement?
        var preserveVerifiedEnd = false
    }

    private struct Step {
        let match: LongshotMatch
        let signatures: RowSignatures
        var firstBody: (rows: Range<Int>, bins: [Int])?
        var movement: (estimate: MotionEstimate, added: Int)?
    }

    private enum Plan {
        case stop(LongshotStepResult)
        case stitch(Step)
    }

    private func advance(_ frame: PixelView?, tracking: Tracking? = nil) -> LongshotStepResult {
        if tracking != nil { state.unstitchedOffset = nil }
        guard let frame, frame.width == width, frame.height == frameHeight else { return .failed }
        let previous = state.previousContext
        if let tracking, previous.map({ sameViewport($0, tracking.context) }) != true { return .failed }
        if totalHeight >= maxHeight { return .limitReached }
        guard let signatures = state.prevSignatures else { return .failed }

        let plan: Plan
        if let tracking, let previous {
            plan = planTrackedStep(frame, tracking: tracking, previous: previous, signatures: signatures)
        } else {
            plan = planSelectedStep(frame, previous: signatures)
        }
        let step: Step
        switch plan {
        case .stop(let result): return result
        case .stitch(let planned): step = planned
        }

        if let first = state.firstFrame, let body = step.firstBody {
            let sidebars: [SidebarFill]
            if let tracking, let movement = step.movement {
                discardVisibleTail()
                state.contextBody = movement.estimate.body
                sidebars = trackedSidebars(first: first, next: frame, context: tracking.context,
                                           body: body.rows, offset: step.match.offset)
            } else {
                sidebars = [LongshotStitcher.detectLeftSidebarExtrusionRow(
                    first: first, next: frame, bodyTop: body.rows.lowerBound, bodyBottom: body.rows.upperBound
                )].compactMap { $0 }
            }
            startContent(first, body: body.rows, bins: body.bins, sidebars: sidebars)
        } else if tracking == nil, let first = state.firstFrame, step.match.offset == 0 {
            // Refresh a stationary first screen without starting a new stitched body.
            if !frame.hasSamePixels(as: first) {
                state.firstFrame = frame
                bumpContentVersion()
            }
            rememberFrame(frame, signatures: step.signatures)
            return .still
        }

        let added = step.movement?.added
        if let tracking, let movement = step.movement {
            state.currentOffset += step.match.offset
            acceptContext(tracking.context, sample: movement.estimate.sample)
            state.unstitchedOffset = nil
            if movement.added == 0 {
                rememberFrame(frame, signatures: step.signatures)
                return .revisited(offset: step.match.offset)
            }
            discardVisibleTail()
        }

        let previousHeight = totalHeight
        let result = applyMatch(step.match, pixels: frame, nextSig: step.signatures,
                                prepend: (added ?? step.match.offset) < 0)
        if let tracking, let added {
            let growth = totalHeight - previousHeight
            if added > 0 { state.furthestOffset += growth } else { state.earliestOffset -= growth }
            if case .appended = result { rememberCheckpoint(tracking.context, reusing: step.movement?.estimate.sample) }
        }
        return result
    }

    private func planSelectedStep(_ frame: PixelView, previous: RowSignatures) -> Plan {
        let next = RowSignatures(frame)
        let first = state.firstFrame
        let bins = state.lockedActiveBins ?? (first != nil ? Array(0..<previous.binCount) :
            RowSignatures.detectScrollingBins(
                prev: previous, next: next, bandTop: max(headerHeight, frameHeight * 24 / 100),
                bandBottom: min(frameHeight - footerHeight, frameHeight * 82 / 100)
            ))
        let match = LongshotStitcher.locateWithSignaturesScored(
            prev: previous, next: next, fixedTop: first == nil ? headerHeight : 0,
            fixedBottom: first == nil ? footerHeight : 0, activeBins: bins, params: params
        ).match
        if let first, !match.confident || match.offset != 0 {
            guard let discovered = LongshotStitcher.discoverInitialStep(
                firstSig: previous, nextSig: next, first: first, next: frame, params: params
            ) else { return .stop(.failed) }
            return .stitch(Step(match: discovered.match, signatures: next, firstBody: (
                discovered.headerHeight..<(frameHeight - discovered.footerHeight), discovered.activeBins
            )))
        }
        return match.confident ? .stitch(Step(match: match, signatures: next)) : .stop(.failed)
    }

    private func rememberFrame(_ frame: PixelView, signatures: RowSignatures) {
        state.prevFrame = frame
        state.prevSignatures = signatures
    }

    private func acceptContext(_ context: LongshotContext, sample: SignatureSample?) {
        state.previousContext = context
        state.contextSample = sample
    }

    private func rememberCheckpoint(_ context: LongshotContext, reusing sample: SignatureSample?) {
        guard abs(state.currentOffset - (state.checkpoints.last?.offset ?? 0)) >= max(8, context.region.height / 2),
              let checkpoint = checkpointSample(for: context, reuse: sample) else { return }
        state.checkpoints.append(Checkpoint(offset: state.currentOffset, signatures: checkpoint.rows))
        if state.checkpoints.count > 8 { state.checkpoints.remove(at: 1) }
    }

    /// Checks the original viewport without changing the captured result.
    public func isAtStart(_ frame: PixelBufferRGBA, context: LongshotContext, positionMatches: Bool) -> Bool {
        isAtStart(PixelView(frame), context: context, positionMatches: positionMatches)
    }

    package func isAtStart(context: LongshotContext, positionMatches: Bool) -> Bool {
        guard let frame = context.selectedPixels else { return false }
        return isAtStart(frame, context: context, positionMatches: positionMatches)
    }

    private func isAtStart(_ frame: PixelView, context: LongshotContext, positionMatches: Bool) -> Bool {
        guard frame.width == width, frame.height == frameHeight,
              offsetFromStart(in: context) == 0 else { return false }
        return positionMatches || capturedOffset(of: frame) == 0
    }

    /// Measures a nearby displacement from the original viewport, for correcting a scroll back to it.
    public func offsetFromStart(in context: LongshotContext) -> Int? {
        guard let previousContext = state.previousContext, sameViewport(previousContext, context),
              let origin = state.checkpoints.first?.signatures, let current = checkpointSample(for: context)?.rows,
              let body = checkpointBody(in: context, height: current.height) else { return nil }
        if origin.samples(in: body) == current.samples(in: body) { return 0 }
        return origin.stableColumnsOffset(to: current, rows: body, minRatio: params.minRatio)
    }

    /// Locate a viewport in the already captured content before resuming automatic scrolling.
    public func reconnect(
        _ frame: PixelBufferRGBA, context: LongshotContext, positionIsUnchanged: Bool = false
    ) -> LongshotStepResult {
        reconnect(PixelView(frame), context: context, positionIsUnchanged: positionIsUnchanged)
    }

    package func reconnect(context: LongshotContext, positionIsUnchanged: Bool = false) -> LongshotStepResult {
        guard let frame = context.selectedPixels else { return .failed }
        return reconnect(frame, context: context, positionIsUnchanged: positionIsUnchanged)
    }

    private func reconnect(
        _ frame: PixelView, context: LongshotContext, positionIsUnchanged: Bool
    ) -> LongshotStepResult {
        guard frame.width == width, frame.height == frameHeight,
              let previousContext = state.previousContext, sameViewport(previousContext, context) else { return .failed }
        let sameImage = context.image == previousContext.image
        if sameImage || state.firstFrame != nil {
            let measurement = sameImage && positionIsUnchanged ? LongshotScrollMeasurement(offset: 0) : nil
            return advance(frame, tracking: Tracking(context: context, downwardOnly: true,
                                                     refreshStationaryFrame: false, measurement: measurement))
        }
        if let offset = capturedOffset(of: frame) {
            return revisit(frame, context: context, at: offset)
        }
        guard let checkpointSample = checkpointSample(for: context),
              let body = checkpointBody(in: context, height: checkpointSample.rows.height) else { return .failed }
        let live = checkpointSample.rows
        let bins = Array(0..<live.binCount)
        let samples = live.samples(in: body)
        guard body.filter({ live.isVerticalFeature(row: $0, bins: bins) }).count >= 4 else { return .failed }
        let matching = state.checkpoints.filter { checkpoint in
            (state.earliestOffset...state.furthestOffset).contains(checkpoint.offset)
                && checkpoint.signatures.samples(in: body) == samples
        }
        guard matching.count == 1, let checkpoint = matching.first,
              capturedBytesMatch(frame, at: checkpoint.offset) else { return .failed }
        return revisit(frame, context: context, at: checkpoint.offset, sample: checkpointSample)
    }

    private func revisit(
        _ frame: PixelView, context: LongshotContext, at offset: Int, sample: SignatureSample? = nil
    ) -> LongshotStepResult {
        let movement = offset - state.currentOffset
        state.currentOffset = offset
        acceptContext(context, sample: sample)
        rememberFrame(frame, signatures: selectionSignatures(frame, context: context, sample: sample))
        state.unstitchedOffset = nil
        return .revisited(offset: movement)
    }

    private func capturedOffset(of frame: PixelView) -> Int? {
        let body = headerHeight..<(frameHeight - footerHeight)
        let capturedHeight = contentHeight - state.visibleTailRows
        let lastStart = min(capturedHeight - body.count, state.furthestOffset - state.earliestOffset)
        guard body.count >= 8, lastStart >= 0 else { return nil }

        let live = RowSignatures(frame)
        let bins = state.lockedActiveBins ?? Array(0..<live.binCount)
        let features = body.filter { live.isVerticalFeature(row: $0, bins: bins) }
        guard features.count >= 4 else { return nil }
        let probes = [features[0], features[features.count / 3],
                      features[features.count * 2 / 3], features[features.count - 1]]
        let captured = RowSignatures(width: width, height: capturedHeight) { state.bodyRows.row(state.bodyRows.first + $0) }
        var exact: Int?
        for start in 0...lastStart {
            let shift = start - body.lowerBound
            let probeHits = probes.filter { captured.rowsMatch(rowA: $0 + shift, other: live, rowB: $0, bins: bins) }
            guard probeHits.count >= 3 else { continue }
            let matches = body.filter { captured.rowsMatch(rowA: $0 + shift, other: live, rowB: $0, bins: bins) }
            guard matches.count * 100 >= body.count * 98 else { continue }
            let offset = state.earliestOffset + start
            if capturedBytesMatch(frame, at: offset) {
                guard exact == nil else { return nil }
                exact = offset
            }
        }
        return exact
    }

    // A checkpoint can narrow the search using the wider scroll context, but only
    // bytes already stored for the selected viewport can confirm that candidate.
    private func capturedBytesMatch(_ frame: PixelView, at offset: Int) -> Bool {
        let body = headerHeight..<(frameHeight - footerHeight)
        let start = state.bodyRows.first + offset - state.earliestOffset
        guard !body.isEmpty, start >= state.bodyRows.first, start + body.count <= state.bodyRows.end else { return false }
        let fills = state.sidebars.filter { !$0.smoothsFirstSeam }
        let left = fills.first { $0.columns.lowerBound == 0 }?.columns.upperBound ?? 0
        let right = fills.first { $0.columns.upperBound == width }?.columns.lowerBound ?? width
        guard left < right else { return false }
        for (index, y) in body.enumerated() {
            let stored = state.bodyRows.row(start + index)
            let old = stored.startIndex + left * 4
            let live = frame.index(x: left, y: y)
            let count = (right - left) * 4
            if !stored[old..<(old + count)].elementsEqual(frame.bytes[live..<(live + count)]) { return false }
        }
        return true
    }

    private func sameViewport(_ before: LongshotContext, _ after: LongshotContext) -> Bool {
        before.selection == after.selection && before.scrollRegion == after.scrollRegion
            && before.image.width == after.image.width && before.image.height == after.image.height
    }

    private func checkpointSample(for context: LongshotContext, reuse: SignatureSample? = nil) -> SignatureSample? {
        let rect = context.region
        if let reuse, reuse.rect == rect { return reuse }
        guard let view = PixelView(context.image).cropped(to: rect) else { return nil }
        return SignatureSample(rect: rect, rows: RowSignatures(view))
    }

    private func selectionSignatures(
        _ frame: PixelView, context: LongshotContext?, sample: SignatureSample?
    ) -> RowSignatures {
        if let context, let sample, sample.rect == context.selection, let selection = context.selectedPixels,
           frame.hasSamePixels(as: selection) {
            return sample.rows
        }
        return RowSignatures(frame)
    }

    private func checkpointBody(in context: LongshotContext, height: Int) -> Range<Int>? {
        let regionTop = context.scrollRegion?.y ?? 0
        let rows = state.contextBody.map { ($0.lowerBound - regionTop)..<($0.upperBound - regionTop) } ?? 0..<height
        guard rows.count >= 8, rows.lowerBound >= 0, rows.upperBound <= height else { return nil }
        return rows
    }

    private func planTrackedStep(
        _ frame: PixelView, tracking: Tracking, previous: LongshotContext, signatures beforeSelection: RowSignatures
    ) -> Plan {
        let context = tracking.context
        let measurement = tracking.measurement
        let region = context.region
        let viewport = region.y..<region.maxY
        let measuredViewport = measurement?.viewportRows?.clamped(to: viewport)
        let searchBody = state.contextBody ?? measuredViewport ?? viewport
        func measure(_ rows: Range<Int>) -> MotionEstimate? {
            estimateMotion(from: previous.image, to: context.image, columns: region, rows: rows,
                           measuredOffset: measurement?.offset, includesWindowCorners: measuredViewport == nil)
        }
        var estimate = measure(searchBody)
        if state.contextBody == nil, estimate?.ambiguous != true,
           estimate?.match.confident != true || estimate?.match.offset == 0 {
            // A parent scroll area may surround a much smaller nested scroller. Try the original rows too.
            let start = max(region.y, context.selection.y)
            let end = min(region.maxY, context.selection.maxY)
            if end - start >= 20, start..<end != searchBody,
               let selected = measure(start..<end),
               selected.match.confident, selected.match.offset != 0 {
                estimate = selected
            }
        }
        guard let estimate, !estimate.ambiguous else { return .stop(.failed) }
        let motion = estimate.match
        guard motion.confident, !tracking.downwardOnly || motion.offset >= 0 else { return .stop(.failed) }

        let top = max(0, estimate.body.lowerBound - context.selection.y)
        let bottom = min(frameHeight, estimate.body.upperBound - context.selection.y)
        let refreshStart = max(top, estimate.body.upperBound - max(0, motion.offset)
                               - motion.overlapRefreshRows - context.selection.y)
        if motion.offset == 0 {
            guard tracking.refreshStationaryFrame, top < bottom else { return .stop(.still) }
            if let previous = state.prevFrame, frame.hasSamePixels(as: previous) {
                acceptContext(context, sample: estimate.sample)
                return .stop(.still)
            }
            let signatures = selectionSignatures(frame, context: context, sample: estimate.sample)
            let start: Int
            if tracking.preserveVerifiedEnd {
                guard let filled = newlyFilledTail(signatures, rows: top..<bottom) else { return .stop(.still) }
                start = filled
            } else {
                start = motion.overlapRefreshRows > 0 ? min(bottom, refreshStart) : top
            }
            if state.firstFrame != nil {
                seed(frame, context: context, sample: estimate.sample)
            } else if isAtCapturedEnd, state.visibleTailRows == 0 {
                acceptContext(context, sample: estimate.sample)
                let refresh = LongshotMatch(offset: 0, startRow: bottom, endRow: bottom, confident: true,
                                            overlapRefreshRows: bottom - start)
                return .stitch(Step(match: refresh, signatures: signatures))
            }
            return .stop(.still)
        }
        state.unstitchedOffset = motion.offset

        let nextOffset = state.currentOffset + motion.offset
        guard !tracking.downwardOnly || nextOffset >= state.earliestOffset else { return .stop(.failed) }
        let added = nextOffset > state.furthestOffset ? nextOffset - state.furthestOffset : min(0, nextOffset - state.earliestOffset)
        let overlap = bottom - top - max(abs(motion.offset), abs(added))
        guard overlap >= max(4, min(40, (bottom - top) / 4)) else { return .stop(.failed) }
        let afterSelection = selectionSignatures(frame, context: context, sample: estimate.sample)

        // A larger sample can identify motion. Only rows present in the original selection can establish its seam.
        let selectedBins = RowSignatures.detectScrollingBins(
            prev: beforeSelection, next: afterSelection, bandTop: top, bandBottom: bottom
        )
        let seamBins = selectedBins.isEmpty ? Array(0..<afterSelection.binCount) : selectedBins
        let beforeStart = top + max(0, motion.offset)
        let afterStart = top + max(0, -motion.offset)
        let matchingRows = (0..<overlap).filter {
            beforeSelection.rowsMatch(rowA: beforeStart + $0,
                                      other: afterSelection, rowB: afterStart + $0, bins: seamBins)
        }.count
        let matchesAcrossSelection = Double(matchingRows) >= params.minRatio * Double(overlap)
        if !matchesAcrossSelection {
            let widerContextMatches = estimate.usedStableColumns && (estimate.body.lowerBound < context.selection.y
                || estimate.body.upperBound > context.selection.maxY
                || region.x < context.selection.x || region.maxX > context.selection.maxX)
            let verifiedOffset = measurement?.offset == motion.offset || widerContextMatches ? motion.offset : nil
            guard beforeSelection.stableColumnsOffset(to: afterSelection, rows: top..<bottom,
                                                     expectedOffset: verifiedOffset, minRatio: params.minRatio) == motion.offset else {
                return .stop(.failed)
            }
        }

        let startRow = added > 0 ? bottom - added : top
        let refresh = matchesAcrossSelection && added > 0 && motion.overlapRefreshRows > 0
            ? max(0, startRow - refreshStart) : 0
        let match = LongshotMatch(offset: motion.offset, startRow: startRow, endRow: startRow + abs(added),
                                  confident: true, overlapRefreshRows: refresh)
        return .stitch(Step(match: match, signatures: afterSelection, firstBody: (top..<bottom, seamBins),
                            movement: (estimate, added)))
    }

    private func trackedSidebars(
        first: PixelView, next: PixelView, context: LongshotContext, body: Range<Int>, offset: Int
    ) -> [SidebarFill] {
        let left = min(width, max(0, context.region.x - context.selection.x))
        let right = max(left, min(width, context.region.maxX - context.selection.x))
        let fixedLeft = left > 0 ? 0..<left :
            fixedColumns(in: first, next: next, body: body, offset: offset, fromRight: false)
        let fixedRight = right < width ? right..<width :
            fixedColumns(in: first, next: next, body: body, offset: offset, fromRight: true)
        return [fixedLeft, fixedRight].compactMap { $0 }.map { sidebarFill(columns: $0, body: body, in: first) }
    }

    private func newlyFilledTail(_ current: RowSignatures, rows: Range<Int>) -> Int? {
        guard let previous = state.prevSignatures else { return nil }
        let bins = Array(0..<previous.binCount)
        guard let start = rows.first(where: { !previous.rowsMatch(rowA: $0, other: current, rowB: $0, bins: bins) }),
              start > rows.lowerBound else { return nil }
        let suffix = (start + 1)..<rows.upperBound
        func detailRows(in signatures: RowSignatures) -> Int {
            suffix.filter { signatures.isVerticalFeature(row: $0, bins: bins) }.count
        }
        return detailRows(in: current) >= max(4, detailRows(in: previous) + 3) ? start : nil
    }

    private struct MotionEstimate {
        let match: LongshotMatch
        let body: Range<Int>
        let ambiguous: Bool
        let usedStableColumns: Bool
        let sample: SignatureSample?
    }

    private func estimateMotion(
        from before: PixelBufferRGBA, to after: PixelBufferRGBA, columns: PixelRect, rows: Range<Int>,
        measuredOffset: Int?, includesWindowCorners: Bool
    ) -> MotionEstimate? {
        let rect = PixelRect(x: columns.x, y: rows.lowerBound, width: columns.width, height: rows.count)
        guard let old = PixelView(before).cropped(to: rect), let new = PixelView(after).cropped(to: rect) else { return nil }
        let cached = state.contextSample.flatMap { $0.rect == rect ? $0 : nil }
        let identical = old.hasSamePixels(as: new)
        let still = LongshotMatch(offset: 0, startRow: 0, endRow: 0, confident: true)
        if identical && measuredOffset == 0 {
            return MotionEstimate(match: still, body: rows, ambiguous: false, usedStableColumns: false, sample: cached)
        }
        let oldRows = cached?.rows ?? RowSignatures(old)
        let newRows = identical ? oldRows : RowSignatures(new)
        let sample = SignatureSample(rect: rect, rows: newRows)
        func validate(_ match: LongshotMatch, body: Range<Int>, bins: [Int]) -> MotionEstimate {
            let bounds = (rows.lowerBound + body.lowerBound)..<(rows.lowerBound + body.upperBound)
            let verified = match.offset == 0 && measuredOffset == 0 ? match :
                verifyOverlap(before: oldRows, after: newRows, body: body, match: match, bins: bins,
                              measuredOffset: measuredOffset)
            return MotionEstimate(match: verified ?? match, body: bounds, ambiguous: verified == nil,
                                  usedStableColumns: false, sample: sample)
        }
        if identical {
            return validate(still, body: 0..<old.height, bins: Array(0..<oldRows.binCount))
        }
        if state.contextBody == nil, let initial = LongshotStitcher.discoverInitialStep(
            firstSig: oldRows, nextSig: newRows, first: old, next: new, params: params,
            includesWindowCorners: includesWindowCorners
        ) {
            return validate(initial.match, body: initial.headerHeight..<(old.height - initial.footerHeight),
                            bins: initial.activeBins)
        }
        let bins = RowSignatures.detectScrollingBins(
            prev: oldRows, next: newRows, bandTop: old.height / 5, bandBottom: old.height * 4 / 5
        )
        let motion = LongshotStitcher.locateWithSignaturesScored(
            prev: oldRows, next: newRows, fixedTop: 0, fixedBottom: 0, activeBins: bins, params: params
        ).match
        let expectedOffset = measuredOffset == 0 ? nil : measuredOffset
        if !motion.confident, let offset = oldRows.stableColumnsOffset(to: newRows, rows: 0..<old.height,
                                                                      expectedOffset: expectedOffset, minRatio: params.minRatio) {
            let match = LongshotMatch(offset: offset, startRow: 0, endRow: 0, confident: true)
            return MotionEstimate(match: match, body: rows, ambiguous: false, usedStableColumns: true, sample: sample)
        }
        return validate(motion, body: 0..<old.height, bins: bins)
    }

    private func verifyOverlap(
        before: RowSignatures, after: RowSignatures, body: Range<Int>, match: LongshotMatch,
        bins: [Int], measuredOffset: Int?
    ) -> LongshotMatch? {
        let minimumOverlap = max(8, min(40, body.count / 4))
        let maxOffset = body.count - minimumOverlap
        guard maxOffset > 0, abs(match.offset) <= maxOffset else { return match }
        let stride = before.binCount * 4
        let activeBins = bins.isEmpty ? Array(0..<before.binCount) : bins
        var features = [0]
        for row in body {
            features.append(features[features.count - 1] + (before.isVerticalFeature(row: row, bins: activeBins) ? 1 : 0))
        }
        guard features[features.count - 1] >= 4 else { return match }

        func matches(_ movement: Int) -> Bool {
            let count = body.count - abs(movement)
            let start = max(0, movement)
            // Blank margins alone cannot establish another viable displacement.
            guard features[start + count] - features[start + 1] >= 4 else { return false }
            let oldStart = body.lowerBound + max(0, movement)
            let newStart = body.lowerBound + max(0, -movement)
            let oldIndices = (oldStart * stride)..<((oldStart + count) * stride)
            let newIndices = (newStart * stride)..<((newStart + count) * stride)
            return before.data[oldIndices] == after.data[newIndices]
        }

        let candidates = -maxOffset...maxOffset
        if let measuredOffset, measuredOffset != match.offset, candidates.contains(measuredOffset),
           matches(measuredOffset) {
            return LongshotMatch(offset: measuredOffset, startRow: 0, endRow: 0, confident: true)
        }
        guard candidates.contains(where: { $0 != match.offset && matches($0) }) else { return match }
        // Repeated rows can support several offsets. Resolve them only with a second measurement and matching pixels.
        guard let measuredOffset, candidates.contains(measuredOffset), matches(measuredOffset) else { return nil }
        if match.offset == measuredOffset { return match }
        return LongshotMatch(offset: measuredOffset, startRow: 0, endRow: 0, confident: true)
    }

    private func startContent(_ first: PixelView, body: Range<Int>, bins: [Int], sidebars: [SidebarFill]) {
        state.firstFrame = nil
        state.lockedActiveBins = bins
        state.sidebars = sidebars
        state.headerRows = (0..<body.lowerBound).map { Array(first.row($0)) }
        state.footerRows = (body.upperBound..<frameHeight).map { Array(first.row($0)) }

        if let sidebar = sidebars.first(where: \.smoothsFirstSeam),
           let cut = sidebarBreak(in: first, rows: body, fill: sidebar) {
            state.bodyRows.write(first, rows: body, startingAt: 0, fills: [sidebar], fillFrom: cut)
        } else {
            state.bodyRows.write(first, rows: body, startingAt: 0)
        }
        state.bottomRowCount += body.count
        bumpContentVersion()
    }

    /// Avoid slicing a bottom-pinned sidebar item in half at the first seam.
    private func sidebarBreak(in first: PixelView, rows: Range<Int>, fill: SidebarFill) -> Int? {
        guard rows.count > 80, let last = rows.last else { return nil }
        let template = fill.rowBytes
        func matchesTemplate(_ y: Int) -> Bool {
            var different = 0
            for x in fill.columns {
                let offset = first.index(x: x, y: y)
                let sample = x * 4
                let difference = rgbDifference(first.bytes, offset, template, sample)
                if difference > 24 {
                    different += 1
                    if different > 6 { return false }
                }
            }
            return true
        }
        guard !matchesTemplate(last) else { return nil }
        let search = 1...min(64, rows.count / 6)
        return search.first { matchesTemplate(last - $0) }.map { last - $0 + 1 }
    }

    private func applyMatch(
        _ match: LongshotMatch, pixels: PixelView, nextSig: RowSignatures, prepend: Bool
    ) -> LongshotStepResult {
        if match.overlapRefreshRows > 0 && match.offset >= 0 {
            let count = min(match.overlapRefreshRows, state.bottomRowCount)
            let end = match.startRow
            let start = end - count
            if count > 0 && start >= headerHeight && end <= frameHeight - footerHeight {
                state.bodyRows.write(pixels, rows: start..<end, startingAt: state.bodyRows.end - count,
                                     fills: sidebarFills())
                bumpContentVersion()
            }
        }

        let requested = match.endRow - match.startRow
        let rows = min(requested, max(0, maxHeight - totalHeight))
        if match.offset != 0 && rows <= 0 && requested != 0 { return .limitReached }
        rememberFrame(pixels, signatures: nextSig)
        guard match.offset != 0, rows > 0 else { return .still }

        let start = prepend ? match.endRow - rows : match.startRow
        let dest = prepend ? state.bodyRows.first - rows : state.bodyRows.end
        state.bodyRows.write(pixels, rows: start..<(start + rows), startingAt: dest, fills: sidebarFills(prepend: prepend))
        bumpContentVersion()
        let savedFooter = !prepend && footerHeight > 0 ? state.footerRows : nil
        if prepend {
            state.topRowCount += rows
        } else {
            state.bottomRowCount += rows
            updateFooter(from: pixels)
        }
        state.segments.append((prepended: prepend, rows: rows, prevFooter: savedFooter))
        return totalHeight >= maxHeight ? .limitReached : .appended(offset: match.offset, rows: rows)
    }

    private func updateFooter(from pixels: PixelView) {
        let sidebar = state.sidebars.first { $0.smoothsFirstSeam && $0.columns.upperBound > 32 }
        for y in 0..<footerHeight {
            let original = pixels.row(frameHeight - footerHeight + y)
            let prior = state.footerRows[y]
            if let sb = sidebar, footerHeight > 6, y < footerHeight - 4 {
                let clean = (32 * 4)..<(sb.columns.upperBound * 4)
                if prior[..<clean.lowerBound].elementsEqual(original.prefix(clean.lowerBound)),
                   prior[clean].elementsEqual(sb.rowBytes[clean]),
                   prior[clean.upperBound...].elementsEqual(original.dropFirst(clean.upperBound)) { continue }
                var row = Array(original)
                row.replaceSubrange(clean, with: sb.rowBytes[clean])
                state.footerRows[y] = row
            } else if !prior.elementsEqual(original) {
                state.footerRows[y] = Array(original)
            }
        }
    }

    private func sidebarFills(prepend: Bool = false) -> [SidebarFill] {
        prepend ? state.sidebars.filter { !$0.smoothsFirstSeam } : state.sidebars
    }

    private func sidebarFill(
        columns: Range<Int>, body: Range<Int>, in pixels: PixelView
    ) -> SidebarFill {
        let start = columns.lowerBound * 4
        let end = columns.upperBound * 4
        // Extend a quiet background row under the first screen, without repeating fixed buttons or text.
        func changes(in row: Int) -> Int {
            let offset = pixels.index(y: row)
            return Swift.stride(from: start + 4, to: end, by: 4).reduce(into: 0) { count, x in
                let a = offset + x - 4
                let b = offset + x
                let difference = rgbDifference(pixels.bytes, a, pixels.bytes, b)
                if difference > 18 { count += 1 }
            }
        }
        var quietRow = body.lowerBound
        var fewest = changes(in: quietRow)
        for row in body.dropFirst() where fewest > 0 {
            let count = changes(in: row)
            if count < fewest { quietRow = row; fewest = count }
        }
        let offset = pixels.index(y: quietRow)
        return SidebarFill(columns: columns, rowBytes: Array(pixels.bytes[(offset + start)..<(offset + end)]))
    }

    private func fixedColumns(
        in first: PixelView, next: PixelView, body: Range<Int>, offset: Int, fromRight: Bool
    ) -> Range<Int>? {
        let firstRow = body.lowerBound + max(0, -offset)
        let endRow = body.upperBound - max(0, offset)
        let rows = Swift.stride(from: firstRow, to: endRow, by: 2)
        let sampleCount = (endRow - firstRow + 1) / 2
        var columns = 0
        var hasFixedDetail = false
        for distance in 0..<(width / 3) {
            let x = fromRight ? width - 1 - distance : distance
            var samePositionChange = 0
            var shiftedChange = 0
            for y in rows {
                let index = first.index(x: x, y: y)
                let shifted = first.index(x: x, y: y + offset)
                let live = next.index(x: x, y: y)
                samePositionChange += rgbDifference(first.bytes, index, next.bytes, live)
                shiftedChange += rgbDifference(first.bytes, shifted, next.bytes, live)
            }
            if samePositionChange > sampleCount * 6 { break }
            if shiftedChange > sampleCount * 18 { hasFixedDetail = true }
            columns += 1
        }
        guard columns >= 8, hasFixedDetail else { return nil }
        return fromRight ? (width - columns)..<width : 0..<columns
    }

    /// Include the final visible body below the original crop after forward scrolling has ended.
    public func includeVisibleTail(positionAtRegionEnd: Bool = false) {
        guard state.visibleTailRows == 0, isAtCapturedEnd,
              let context = state.previousContext else { return }
        let confirmedBottom = positionAtRegionEnd && footerHeight == 0 ? context.scrollRegion?.maxY : nil
        guard let bodyEnd = confirmedBottom ?? state.contextBody?.upperBound else { return }
        let start = context.selection.maxY
        let rows = min(bodyEnd - start, maxHeight - totalHeight)
        guard rows > 0 else { return }
        let rect = PixelRect(x: context.selection.x, y: start, width: width, height: rows)
        guard let tail = PixelView(context.image).cropped(to: rect), tail.width == width else { return }
        state.bodyRows.write(tail, rows: 0..<tail.height, startingAt: state.bodyRows.end, fills: sidebarFills())
        state.bottomRowCount += tail.height
        state.visibleTailRows = tail.height
        bumpContentVersion()
    }

    private func discardVisibleTail() {
        guard state.visibleTailRows > 0 else { return }
        state.bodyRows.trim(first: state.bodyRows.first, end: state.bodyRows.end - state.visibleTailRows)
        state.bottomRowCount -= state.visibleTailRows
        state.visibleTailRows = 0
        bumpContentVersion()
    }

    @discardableResult
    public func undoLast() -> Bool {
        if state.visibleTailRows > 0 {
            discardVisibleTail()
            return true
        }
        guard let last = state.segments.popLast() else { return false }
        if last.prepended {
            state.bodyRows.trim(first: state.bodyRows.first + last.rows, end: state.bodyRows.end)
            state.topRowCount -= last.rows
            if state.previousContext != nil { state.earliestOffset += last.rows }
        } else {
            state.bodyRows.trim(first: state.bodyRows.first, end: state.bodyRows.end - last.rows)
            state.bottomRowCount -= last.rows
            if state.previousContext != nil { state.furthestOffset -= last.rows }
            if let oldFooter = last.prevFooter {
                state.footerRows = oldFooter
            }
        }
        bumpContentVersion()
        return true
    }

    private var raster: LongshotRaster {
        LongshotRaster(width: width, height: totalHeight, seed: state.firstFrame, seedHeight: min(frameHeight, maxHeight),
                       header: state.headerRows, body: state.bodyRows, bodyHeight: contentHeight, footer: state.footerRows)
    }

    package func makeOutput() -> LongshotOutput? {
        LongshotOutput(raster)
    }

    public func exportBuffer() -> PixelBufferRGBA? {
        let image = raster
        guard image.height > 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(image.height * width * 4)
        for y in 0..<image.height { bytes.append(contentsOf: image.row(y)) }
        return PixelBufferRGBA(width: width, height: image.height, rgba: bytes)
    }

    private struct SampleAxis {
        let count: Int
        let s0: Int
        let s1: Int
        let s2: Int

        @inline(__always)
        static func make(start: Int, span: Int, stride: Int) -> SampleAxis {
            if span <= 1 {
                return SampleAxis(count: 1, s0: start * stride, s1: 0, s2: 0)
            }
            if span == 2 {
                return SampleAxis(count: 2, s0: start * stride, s1: (start + 1) * stride, s2: 0)
            }
            if span == 3 {
                return SampleAxis(count: 3, s0: start * stride, s1: (start + 1) * stride, s2: (start + 2) * stride)
            }
            return SampleAxis(
                count: 3,
                s0: (start + span / 6) * stride,
                s1: (start + span / 2) * stride,
                s2: (start + (5 * span) / 6) * stride
            )
        }
    }

    private static func copyPremultiplied1To1(from image: LongshotRaster, into dst: UnsafeMutablePointer<UInt8>) {
        let rowBytes = image.width * 4
        for y in 0..<image.height {
            let dstRow = dst + y * rowBytes
            image.row(y).withUnsafeBufferPointer { src in
                var i = 0
                while i < rowBytes {
                    let a = Int(src[i + 3])
                    if a == 255 {
                        dstRow[i] = src[i]
                        dstRow[i + 1] = src[i + 1]
                        dstRow[i + 2] = src[i + 2]
                        dstRow[i + 3] = 255
                    } else if a == 0 {
                        dstRow[i] = 0
                        dstRow[i + 1] = 0
                        dstRow[i + 2] = 0
                        dstRow[i + 3] = 0
                    } else {
                        dstRow[i] = UInt8((Int(src[i]) * a + 127) / 255)
                        dstRow[i + 1] = UInt8((Int(src[i + 1]) * a + 127) / 255)
                        dstRow[i + 2] = UInt8((Int(src[i + 2]) * a + 127) / 255)
                        dstRow[i + 3] = UInt8(a)
                    }
                    i &+= 4
                }
            }
        }
    }

    private static func downsampleSupersampled(
        from image: LongshotRaster, tw: Int, th: Int, into dst: UnsafeMutablePointer<UInt8>
    ) {
        let width = image.width
        let totalH = image.height
        var xAxes = [SampleAxis]()
        xAxes.reserveCapacity(tw)
        for tx in 0..<tw {
            let x0 = (tx * width) / tw
            let x1 = max(x0 + 1, min(width, ((tx + 1) * width) / tw))
            xAxes.append(.make(start: x0, span: x1 - x0, stride: 4))
        }
        var accum = [Int32](repeating: 0, count: tw * 4)

        @inline(__always)
        func accumulatePixel(_ src: UnsafeBufferPointer<UInt8>, at si: Int,
                             r: inout Int32, g: inout Int32, b: inout Int32, al: inout Int32) {
            let a = Int32(src[si + 3])
            if a == 255 {
                r &+= Int32(src[si])
                g &+= Int32(src[si + 1])
                b &+= Int32(src[si + 2])
                al &+= 255
            } else if a > 0 {
                r &+= (Int32(src[si]) * a + 127) / 255
                g &+= (Int32(src[si + 1]) * a + 127) / 255
                b &+= (Int32(src[si + 2]) * a + 127) / 255
                al &+= a
            }
        }

        xAxes.withUnsafeBufferPointer { xs in
            accum.withUnsafeMutableBufferPointer { acc in
                let accBase = acc.baseAddress!
                for ty in 0..<th {
                    let y0 = (ty * totalH) / th
                    let y1 = max(y0 + 1, min(totalH, ((ty + 1) * totalH) / th))
                    let yAxis = SampleAxis.make(start: y0, span: y1 - y0, stride: 1)
                    acc.initialize(repeating: 0)

                    for j in 0..<yAxis.count {
                        let sy = j == 0 ? yAxis.s0 : (j == 1 ? yAxis.s1 : yAxis.s2)
                        image.row(sy).withUnsafeBufferPointer { src in
                            for tx in 0..<tw {
                                let xAxis = xs[tx]
                                var r: Int32 = 0, g: Int32 = 0, b: Int32 = 0, al: Int32 = 0
                                accumulatePixel(src, at: xAxis.s0, r: &r, g: &g, b: &b, al: &al)
                                if xAxis.count >= 2 {
                                    accumulatePixel(src, at: xAxis.s1, r: &r, g: &g, b: &b, al: &al)
                                }
                                if xAxis.count == 3 {
                                    accumulatePixel(src, at: xAxis.s2, r: &r, g: &g, b: &b, al: &al)
                                }
                                let ai = tx * 4
                                accBase[ai] &+= r
                                accBase[ai + 1] &+= g
                                accBase[ai + 2] &+= b
                                accBase[ai + 3] &+= al
                            }
                        }
                    }

                    let dstRow = dst + ty * tw * 4
                    let ky = yAxis.count
                    for tx in 0..<tw {
                        let denom = Int32(ky * xs[tx].count)
                        let half = denom >> 1
                        let ai = tx * 4
                        dstRow[ai] = UInt8((accBase[ai] &+ half) / denom)
                        dstRow[ai + 1] = UInt8((accBase[ai + 1] &+ half) / denom)
                        dstRow[ai + 2] = UInt8((accBase[ai + 2] &+ half) / denom)
                        dstRow[ai + 3] = UInt8((accBase[ai + 3] &+ half) / denom)
                    }
                }
            }
        }
    }

    public func makeThumbnail(maxWidth: Int, maxHeight: Int) -> CGImage? {
        let image = raster
        let totalH = image.height
        guard width > 0, totalH > 0, maxWidth > 0, maxHeight > 0 else { return nil }
        let scale = min(1, Double(maxWidth) / Double(width), Double(maxHeight) / Double(totalH))
        let tw = max(1, min(maxWidth, Int((Double(width) * scale).rounded())))
        let th = max(1, min(maxHeight, Int((Double(totalH) * scale).rounded())))
        let (pixelCount, pixelOverflow) = tw.multipliedReportingOverflow(by: th)
        let (byteCount, byteOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        guard !pixelOverflow, !byteOverflow, byteCount > 0 else { return nil }

        // Bounded row-major 3x3 supersampling keeps thumbnail cost O(thumb_pixels) (< 5 ms up to 30,000 px)
        // on the main actor without a background pipeline or StitchedRows COW page copies.
        var data = Data(count: byteCount)
        data.withUnsafeMutableBytes { rawOut in
            let dst = rawOut.bindMemory(to: UInt8.self).baseAddress!
            if tw == width && th == totalH {
                Self.copyPremultiplied1To1(from: image, into: dst)
            } else {
                Self.downsampleSupersampled(from: image, tw: tw, th: th, into: dst)
            }
        }

        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGImage(
            width: tw,
            height: th,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: tw * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
