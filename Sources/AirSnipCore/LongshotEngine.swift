import Foundation
import CoreGraphics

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
    let width: Int
    let height: Int
    let binCount: Int
    let startX: Int
    let endX: Int
    /// Packed `[r8, g8, b8, edge8]` (`UInt16`, 1/8 RGB scale `0..2040`) of length `height * binCount * 4`
    let data: [UInt16]
    /// Per-row dominant background deviation count (how many bins deviate from the row's median/edge tint, used to detect structured rows)
    let structuredBinCount: [UInt8]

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
            self.binCount = 0
            self.startX = 0
            self.endX = 0
            self.data = []
            self.structuredBinCount = []
            return
        }

        let margin = LongshotStitcher.defaultHorizontalMargin(forWidth: width)
        let x0 = max(0, min(width - 1, startX ?? margin))
        let x1 = max(x0 + 1, min(width, endX ?? (width - margin)))
        let innerW = x1 - x0
        let bins = min(32, max(4, innerW / 4))

        self.startX = x0
        self.endX = x1
        self.binCount = bins

        var out = [UInt16](repeating: 0, count: height * bins * 4)
        var structCounts = [UInt8](repeating: 0, count: height)

        // Precompute `[bx0, bx1, xStep]` per bin
        var binRanges: [(bx0: Int, bx1: Int, step: Int)] = []
        binRanges.reserveCapacity(bins)
        for b in 0..<bins {
            let bx0 = x0 + (b * innerW) / bins
            let bx1 = max(bx0 + 1, x0 + ((b + 1) * innerW) / bins)
            let bw = bx1 - bx0
            let step = max(1, bw / 32)
            binRanges.append((bx0, bx1, step))
        }

        for y in 0..<height {
            row(y).withUnsafeBufferPointer { ptr in
                guard let rowPtr = ptr.baseAddress else { return }
                let rowOutBase = y * bins * 4

                for b in 0..<bins {
                    let range = binRanges[b]
                    var rSum = 0
                    var gSum = 0
                    var bSum = 0
                    var edgeSum = 0
                    var samples = 0
                    var prevR = 0
                    var prevG = 0
                    var prevB = 0

                    var x = range.bx0
                    while x < range.bx1 {
                        let o = x * 4
                        let cr = Int(rowPtr[o])
                        let cg = Int(rowPtr[o + 1])
                        let cb = Int(rowPtr[o + 2])
                        rSum += cr
                        gSum += cg
                        bSum += cb
                        if samples > 0 {
                            edgeSum += abs(cr - prevR) + abs(cg - prevG) + abs(cb - prevB)
                        }
                        prevR = cr
                        prevG = cg
                        prevB = cb
                        samples += 1
                        x += range.step
                    }

                    let dst = rowOutBase + b * 4
                    if samples > 0 {
                        out[dst] = UInt16((rSum * 8) / samples)
                        out[dst + 1] = UInt16((gSum * 8) / samples)
                        out[dst + 2] = UInt16((bSum * 8) / samples)
                        let edgeDenom = max(1, samples - 1) * 3
                        out[dst + 3] = UInt16(min(2040, (edgeSum * 8) / edgeDenom))
                    }
                }

                // Count how many bins on this row contain visual structure (either internal crisp edges or color distinct from row endpoints)
                let refIdx0 = rowOutBase
                let refIdx1 = rowOutBase + (bins - 1) * 4
                let bgR = (Int(out[refIdx0]) + Int(out[refIdx1])) / 2
                let bgG = (Int(out[refIdx0 + 1]) + Int(out[refIdx1 + 1])) / 2
                let bgB = (Int(out[refIdx0 + 2]) + Int(out[refIdx1 + 2])) / 2
                var sc: UInt8 = 0
                for b in 0..<bins {
                    let idx = rowOutBase + b * 4
                    let dev = abs(Int(out[idx]) - bgR) + abs(Int(out[idx + 1]) - bgG) + abs(Int(out[idx + 2]) - bgB)
                    // > ~6 RGB channel sum deviation (`6 * 8 = 48`) or internal edge contrast > ~3 RGB (`24`)
                    if dev > 64 || out[idx + 3] > 24 {
                        sc &+= 1
                    }
                }
                structCounts[y] = sc
            }
        }

        self.data = out
        self.structuredBinCount = structCounts
    }

    /// Mean per-channel RGB difference (in `0..255` scale) between `self[rowA]` and `other[rowB]` across `bins`.
    @inline(__always)
    func rowDiff(rowA: Int, other: RowSignatures, rowB: Int, bins: [Int]) -> Double {
        guard !bins.isEmpty else { return 255.0 }
        let baseA = rowA * binCount * 4
        let baseB = rowB * other.binCount * 4
        var diff8 = 0
        for b in bins {
            let ia = baseA + b * 4
            let ib = baseB + b * 4
            diff8 += abs(Int(data[ia]) - Int(other.data[ib]))
            diff8 += abs(Int(data[ia + 1]) - Int(other.data[ib + 1]))
            diff8 += abs(Int(data[ia + 2]) - Int(other.data[ib + 2]))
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

        for b in bins {
            let ia = baseA + b * 4
            let ib = baseB + b * 4
            let dr = abs(Int(data[ia]) - Int(other.data[ib]))
            let dg = abs(Int(data[ia + 1]) - Int(other.data[ib + 1]))
            let db = abs(Int(data[ia + 2]) - Int(other.data[ib + 2]))
            let de = abs(Int(data[ia + 3]) - Int(other.data[ib + 3]))
            let rgbDiff = dr + dg + db

            if rgbDiff <= binRGBTol8 && de <= binEdgeTol8 {
                matchedDiffSum8 += rgbDiff
                let dev = abs(Int(data[ia]) - bgR) + abs(Int(data[ia + 1]) - bgG) + abs(Int(data[ia + 2]) - bgB)
                if dev > 64 || data[ia + 3] > 24 {
                    structuredMatchingBins += 1
                }
            } else {
                outlierBins += 1
                if outlierBins > hardMaxOutliers {
                    return false
                }
            }
        }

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
            let d = abs(Int(data[ic]) - Int(data[ip]))
                + abs(Int(data[ic + 1]) - Int(data[ip + 1]))
                + abs(Int(data[ic + 2]) - Int(data[ip + 2]))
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
                let d = abs(Int(prev.data[ip]) - Int(next.data[inx]))
                    + abs(Int(prev.data[ip + 1]) - Int(next.data[inx + 1]))
                    + abs(Int(prev.data[ip + 2]) - Int(next.data[inx + 2]))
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

    fileprivate static func hasVisualStructure(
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

    public static func fixedRegions(
        prev: [UInt8],
        next: [UInt8],
        width: Int,
        height: Int,
        params: LongshotParams
    ) -> (top: Int, bottom: Int) {
        let prevSig = RowSignatures(rgba: prev, width: width, height: height)
        let nextSig = RowSignatures(rgba: next, width: width, height: height)
        let first = PixelView(bytes: prev, stride: width * 4, width: width, height: height)
        let second = PixelView(bytes: next, stride: width * 4, width: width, height: height)
        if let discovered = discoverInitialStep(
            firstSig: prevSig,
            nextSig: nextSig,
            first: first,
            next: second,
            params: params
        ) {
            return (discovered.headerHeight, discovered.footerHeight)
        }
        return preliminaryStaticRegions(prevSig: prevSig, nextSig: nextSig, first: first, params: params)
    }

    fileprivate static func preliminaryStaticRegions(
        prevSig: RowSignatures,
        nextSig: RowSignatures,
        first: PixelView,
        params: LongshotParams
    ) -> (top: Int, bottom: Int) {
        let height = prevSig.height
        let allBins = Array(0..<prevSig.binCount)
        guard height > 0, !allBins.isEmpty else { return (0, 0) }

        let maxTop = max(params.minFixedRows, (height * 42) / 100)
        var top = 0
        while top < min(height, maxTop) && prevSig.rowDiff(rowA: top, other: nextSig, rowB: top, bins: allBins) <= 3.2 {
            top += 1
        }
        if top < params.minFixedRows
            || !hasVisualStructure(first, rows: 0..<top, startX: prevSig.startX, endX: prevSig.endX) {
            top = 0
        }

        let maxBottom = max(params.minFixedRows, (height * 35) / 100)
        var bottom = 0
        while bottom < min(height, maxBottom)
            && prevSig.rowDiff(rowA: height - 1 - bottom, other: nextSig, rowB: height - 1 - bottom, bins: allBins) <= 3.2 {
            bottom += 1
        }
        if top + bottom > height {
            bottom = max(0, height - top)
        }
        if bottom < params.minFixedRows
            || !hasVisualStructure(first, rows: (height - bottom)..<height, startX: prevSig.startX, endX: prevSig.endX) {
            bottom = 0
        }
        return (top, bottom)
    }

    /// Detects stationary rounded window corners at the bottom-left / bottom-right of a full-window capture so corner notches
    /// are held in the rolling bottom cap instead of repeating at every stitch seam.
    fileprivate static func detectBottomCornerCapRows(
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
                let diffFromStraightEdge = abs(Int(first.bytes[o]) - Int(first.bytes[m]))
                    + abs(Int(first.bytes[o + 1]) - Int(first.bytes[m + 1]))
                    + abs(Int(first.bytes[o + 2]) - Int(first.bytes[m + 2]))
                let statDiff = abs(Int(first.bytes[o]) - Int(next.bytes[n]))
                    + abs(Int(first.bytes[o + 1]) - Int(next.bytes[n + 1]))
                    + abs(Int(first.bytes[o + 2]) - Int(next.bytes[n + 2]))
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
    ) -> (endX: Int, rowBytes: [UInt8])? {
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
                    diffSum += abs(Int(first.bytes[o]) - Int(next.bytes[n]))
                        + abs(Int(first.bytes[o + 1]) - Int(next.bytes[n + 1]))
                        + abs(Int(first.bytes[o + 2]) - Int(next.bytes[n + 2]))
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
                let stepDiff = abs(Int(first.bytes[o]) - Int(first.bytes[p]))
                    + abs(Int(first.bytes[o + 1]) - Int(first.bytes[p + 1]))
                    + abs(Int(first.bytes[o + 2]) - Int(first.bytes[p + 2]))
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
                let vd1 = abs(Int(first.bytes[c]) - Int(first.bytes[vp]))
                    + abs(Int(first.bytes[c + 1]) - Int(first.bytes[vp + 1]))
                    + abs(Int(first.bytes[c + 2]) - Int(first.bytes[vp + 2]))
                let vd2 = abs(Int(first.bytes[c]) - Int(first.bytes[vn]))
                    + abs(Int(first.bytes[c + 1]) - Int(first.bytes[vn + 1]))
                    + abs(Int(first.bytes[c + 2]) - Int(first.bytes[vn + 2]))
                let vd = max(vd1, vd2)
                if vd > maxVertDiff {
                    maxVertDiff = vd
                    if maxVertDiff > 12 { break }
                }
                if x > 0 {
                    let prevPx = c - 4
                    let hd = abs(Int(first.bytes[c]) - Int(first.bytes[prevPx]))
                        + abs(Int(first.bytes[c + 1]) - Int(first.bytes[prevPx + 1]))
                        + abs(Int(first.bytes[c + 2]) - Int(first.bytes[prevPx + 2]))
                    if hd > 18 {
                        horizTransitions += 1
                    }
                }
            }

            guard maxVertDiff <= 12, horizTransitions <= 8 else { continue }
            let score = horizTransitions * 100 + maxVertDiff
            if let current = bestRow {
                if score < current.score {
                    bestRow = (y, score)
                }
            } else {
                bestRow = (y, score)
            }
        }

        guard let chosen = bestRow else { return nil }
        let rowBytes = Array(first.row(chosen.y).prefix(stationaryEndX * 4))
        return (stationaryEndX, rowBytes)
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
            prevSig: firstSig,
            nextSig: nextSig,
            first: first,
            params: params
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

        var bestProbe: (match: LongshotMatch, score: Double, probeTop: Int, probeBottom: Int)?
        for band in probeBands {
            if height - band.top - band.bottom < 20 { continue }
            let candidate = locateWithSignaturesScored(
                prev: firstSig,
                next: nextSig,
                fixedTop: band.top,
                fixedBottom: band.bottom,
                activeBins: activeBins,
                params: params
            )
            guard candidate.match.confident, candidate.match.offset != 0 else { continue }
            if let existing = bestProbe {
                if candidate.score > existing.score + 0.012 {
                    bestProbe = (candidate.match, candidate.score, band.top, band.bottom)
                }
            } else {
                bestProbe = (candidate.match, candidate.score, band.top, band.bottom)
            }
            if candidate.score >= 0.94 {
                break
            }
        }

        guard let locked = bestProbe else { return nil }
        let offset = locked.match.offset
        let s = abs(offset)
        let earlier = offset > 0 ? firstSig : nextSig
        let later = offset > 0 ? nextSig : firstSig

        // Refine exact `headerHeight` by scanning for the seam between stationary/sticky header rows and `s`-shifted content rows
        let maxHeader = min((height * 45) / 100, height - staticBottom - s - 8)
        var refinedTop = staticTop
        if maxHeader >= params.minFixedRows {
            var lastStickyRow = -1
            for y in 0..<maxHeader {
                let shiftMatched = earlier.rowsMatch(rowA: y + s, other: later, rowB: y, bins: activeBins)
                if !shiftMatched {
                    let shiftDiff = earlier.rowDiff(rowA: y + s, other: later, rowB: y, bins: activeBins)
                    let statDiff = earlier.rowDiff(rowA: y, other: later, rowB: y, bins: activeBins)
                    if statDiff <= 5.5 || statDiff < shiftDiff * 0.60 {
                        // Require either proximity to another mismatched row or non-trivial diff to ignore single-row noise
                        let prevMismatch = (y > 0) && !earlier.rowsMatch(rowA: y - 1 + s, other: later, rowB: y - 1, bins: activeBins)
                        let nextMismatch = (y + 1 < maxHeader) && !earlier.rowsMatch(rowA: y + 1 + s, other: later, rowB: y + 1, bins: activeBins)
                        if prevMismatch || nextMismatch || shiftDiff > 12.0 {
                            lastStickyRow = y
                        }
                    }
                }
            }
            let candidateTop = max(staticTop, lastStickyRow + 1)
            if candidateTop >= params.minFixedRows
                && hasVisualStructure(
                    first, rows: 0..<candidateTop,
                    startX: firstSig.startX,
                    endX: firstSig.endX
                ) {
                var stationaryLikeRows = 0
                for y in 0..<candidateTop {
                    if firstSig.rowDiff(rowA: y, other: nextSig, rowB: y, bins: activeBins) <= 8.5 {
                        stationaryLikeRows += 1
                    }
                }
                if Double(stationaryLikeRows) / Double(candidateTop) >= 0.45 {
                    refinedTop = candidateTop
                }
            }
        }

        // Refine exact `footerHeight` symmetrically at the bottom
        let maxFooter = min((height * 35) / 100, height - refinedTop - s - 8)
        var refinedBottom = staticBottom
        if maxFooter >= params.minFixedRows {
            var lastStickyBottom = -1
            for b in 0..<maxFooter {
                let pRow = height - 1 - b
                let nRow = pRow - s
                if nRow < refinedTop { break }
                let shiftMatched = earlier.rowsMatch(rowA: pRow, other: later, rowB: nRow, bins: activeBins)
                if !shiftMatched {
                    let shiftDiff = earlier.rowDiff(rowA: pRow, other: later, rowB: nRow, bins: activeBins)
                    let statDiff = earlier.rowDiff(rowA: pRow, other: later, rowB: pRow, bins: activeBins)
                    if statDiff <= 5.5 || statDiff < shiftDiff * 0.60 {
                        let prevMismatch = (b > 0) && !earlier.rowsMatch(rowA: pRow + 1, other: later, rowB: nRow + 1, bins: activeBins)
                        let nextMismatch = (b + 1 < maxFooter && nRow - 1 >= refinedTop)
                            && !earlier.rowsMatch(rowA: pRow - 1, other: later, rowB: nRow - 1, bins: activeBins)
                        if prevMismatch || nextMismatch || shiftDiff > 12.0 {
                            lastStickyBottom = b
                        }
                    }
                }
            }
            let candidateBottom = max(staticBottom, lastStickyBottom + 1)
            if candidateBottom >= params.minFixedRows
                && hasVisualStructure(
                    first, rows: (height - candidateBottom)..<height,
                    startX: firstSig.startX,
                    endX: firstSig.endX
                ) {
                var stationaryLikeRows = 0
                for y in (height - candidateBottom)..<height {
                    if firstSig.rowDiff(rowA: y, other: nextSig, rowB: y, bins: activeBins) <= 8.5 {
                        stationaryLikeRows += 1
                    }
                }
                if Double(stationaryLikeRows) / Double(candidateBottom) >= 0.45 {
                    refinedBottom = candidateBottom
                }
            }
        }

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

    public static func locate(
        prev: [UInt8],
        next: [UInt8],
        width: Int,
        height: Int,
        fixedTop: Int,
        fixedBottom: Int,
        params: LongshotParams
    ) -> LongshotMatch {
        let prevSig = RowSignatures(rgba: prev, width: width, height: height)
        let nextSig = RowSignatures(rgba: next, width: width, height: height)
        let activeBins = RowSignatures.detectScrollingBins(
            prev: prevSig,
            next: nextSig,
            bandTop: max(fixedTop, (height * 22) / 100),
            bandBottom: min(height - fixedBottom, (height * 82) / 100)
        )
        return locateWithSignaturesScored(
            prev: prevSig,
            next: nextSig,
            fixedTop: fixedTop,
            fixedBottom: fixedBottom,
            activeBins: activeBins,
            params: params
        ).match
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
        prev: RowSignatures,
        next: RowSignatures,
        fixedTop: Int,
        fixedBottom: Int,
        activeBins: [Int],
        params: LongshotParams, reuseComparisons: Bool = true, counts: ComparisonCounts? = nil
    ) -> (match: LongshotMatch, score: Double) {
        let height = prev.height
        let ct = fixedTop
        let contentH = max(0, height - fixedTop - fixedBottom)
        let allBins = Array(0..<prev.binCount)
        if contentH < 8 || prev.binCount == 0 || next.binCount != prev.binCount {
            return (LongshotMatch(offset: 0, startRow: height, endRow: height, confident: false), 0)
        }
        let bins = activeBins.isEmpty ? allBins : activeBins

        // 1. Check stationary (`offset == 0`) across `bins`
        var sameTotal = 0
        var featureCount = 0
        var featureSame = 0
        for i in 0..<contentH {
            let idx = ct + i
            let eq = prev.rowsMatch(rowA: idx, other: next, rowB: idx, bins: bins)
            if eq { sameTotal += 1 }
            if i > 0 && (prev.isVerticalFeature(row: idx, bins: bins) || next.isVerticalFeature(row: idx, bins: bins)) {
                featureCount += 1
                if eq { featureSame += 1 }
            }
        }
        let totalZeroRatio = Double(sameTotal) / Double(contentH)
        let minZeroRatio = max(0.90, params.minRatio)
        let minZeroFeatureRatio = max(0.82, params.minRatio - 0.04)
        let zeroFeaturesAgree = (featureCount == 0) || (Double(featureSame) / Double(featureCount) >= minZeroFeatureRatio)
        if totalZeroRatio >= minZeroRatio && zeroFeaturesAgree {
            return (LongshotMatch(offset: 0, startRow: height, endRow: height, confident: true), totalZeroRatio)
        }

        // 2. Search downward (`offset > 0`) and upward (`offset < 0`) scroll shifts up to 92% of `contentH`
        let minOverlap = max(8, min(40, contentH / 12))
        let maxShift = max(1, min((contentH * 92) / 100, contentH - minOverlap))

        let index = RowComparisons(prev, next, bins: bins, reuse: reuseComparisons, counts: counts)
        let down = bestConsistentShift(
            prev: prev,
            next: next,
            ct: ct,
            ch: contentH,
            maxShift: maxShift,
            minRatio: params.minRatio,
            bins: bins,
            frameHasFeatures: featureCount > 0, comparisons: index,
            up: false
        )
        let up = bestConsistentShift(
            prev: prev,
            next: next,
            ct: ct,
            ch: contentH,
            maxShift: maxShift,
            minRatio: params.minRatio,
            bins: bins,
            frameHasFeatures: featureCount > 0, comparisons: index,
            up: true
        )

        switch (down, up) {
        case (nil, nil):
            // 3. Infinite-scroll / lazy-load fallback: lock onto upper overlap anchor when bottom skeletons turn into real content
            if let anchored = bestAnchoredUpperBandShift(
                prev: prev,
                next: next,
                ct: ct,
                ch: contentH,
                maxShift: maxShift,
                minRatio: params.minRatio,
                bins: bins
            ) {
                return (
                    LongshotMatch(
                        offset: anchored.shift,
                        startRow: ct + contentH - anchored.shift,
                        endRow: ct + contentH,
                        confident: true,
                        overlapRefreshRows: anchored.refreshRows
                    ),
                    anchored.score
                )
            }
            // Stationary frame where bottom lazy-loaded content expanded in-place (`offset == 0`, upper 60% identical)
            if contentH >= 80 {
                let anchorZeroLen = (contentH * 60) / 100
                var zeroAnchorSame = 0
                var zeroAnchorFeat = 0
                var zeroAnchorFeatSame = 0
                for i in 0..<anchorZeroLen {
                    let idx = ct + i
                    let eq = prev.rowsMatch(rowA: idx, other: next, rowB: idx, bins: bins)
                    if eq { zeroAnchorSame += 1 }
                    if i > 0 && (prev.isVerticalFeature(row: idx, bins: bins) || next.isVerticalFeature(row: idx, bins: bins)) {
                        zeroAnchorFeat += 1
                        if eq { zeroAnchorFeatSame += 1 }
                    }
                }
                if Double(zeroAnchorSame) / Double(anchorZeroLen) >= 0.94
                    && zeroAnchorFeat >= 4
                    && Double(zeroAnchorFeatSame) / Double(zeroAnchorFeat) >= 0.90 {
                    return (
                        LongshotMatch(
                            offset: 0,
                            startRow: ct + contentH,
                            endRow: ct + contentH,
                            confident: true,
                            overlapRefreshRows: contentH - anchorZeroLen
                        ),
                        0.94
                    )
                }
            }
            return (LongshotMatch(offset: 0, startRow: height, endRow: height, confident: false), 0)

        case (let d?, nil):
            return (
                LongshotMatch(offset: d.shift, startRow: ct + contentH - d.shift, endRow: ct + contentH, confident: true),
                d.score
            )
        case (nil, let u?):
            return (
                LongshotMatch(offset: -u.shift, startRow: ct, endRow: ct + u.shift, confident: true),
                u.score
            )
        case (let d?, let u?):
            if d.score > u.score + 0.02 || (abs(d.score - u.score) <= 0.02 && d.shift <= u.shift) {
                return (
                    LongshotMatch(offset: d.shift, startRow: ct + contentH - d.shift, endRow: ct + contentH, confident: true),
                    d.score
                )
            } else {
                return (
                    LongshotMatch(offset: -u.shift, startRow: ct, endRow: ct + u.shift, confident: true),
                    u.score
                )
            }
        }
    }

    private static func bestAnchoredUpperBandShift(
        prev: RowSignatures,
        next: RowSignatures,
        ct: Int,
        ch: Int,
        maxShift: Int,
        minRatio: Double,
        bins: [Int]
    ) -> (shift: Int, refreshRows: Int, score: Double)? {
        guard ch >= 80 else { return nil }
        let strictTotal = max(0.90, min(0.96, minRatio + 0.04))
        let strictFeat = max(0.84, min(0.94, minRatio))
        var best: (shift: Int, refreshRows: Int, score: Double)?

        for s in 1...maxShift {
            let overlap = ch - s
            if overlap < 44 { continue }
            let anchorLen = max(28, (overlap * 55) / 100)
            if anchorLen >= overlap { continue }

            if anchorLen >= 48 {
                let probeStep = anchorLen / 12
                var coarseHits = 0
                for k in 0..<12 {
                    let i = k * probeStep
                    if prev.rowsMatch(rowA: ct + i + s, other: next, rowB: ct + i, bins: bins) {
                        coarseHits += 1
                    }
                }
                if coarseHits < 9 { continue }
            }

            var matches = 0
            var featTotal = 0
            var featMatches = 0
            var diffSum = 0.0
            for i in 0..<anchorLen {
                let pIdx = ct + i + s
                let nIdx = ct + i
                let equal = prev.rowsMatch(rowA: pIdx, other: next, rowB: nIdx, bins: bins)
                if equal { matches += 1 }
                diffSum += prev.rowDiff(rowA: pIdx, other: next, rowB: nIdx, bins: bins)
                if i > 0 && (prev.isVerticalFeature(row: pIdx, bins: bins) || next.isVerticalFeature(row: nIdx, bins: bins)) {
                    featTotal += 1
                    if equal { featMatches += 1 }
                }
            }
            guard featTotal >= 4 else { continue }
            let totalRatio = Double(matches) / Double(anchorLen)
            let featRatio = Double(featMatches) / Double(featTotal)
            if totalRatio < strictTotal || featRatio < strictFeat { continue }

            let avgDiff = diffSum / Double(anchorLen)
            let fidelityBonus = max(0.0, (4.0 - min(4.0, avgDiff)) / 4.0) * 0.04
            let score = featRatio * 0.70 + totalRatio * 0.26 + fidelityBonus
            let refreshRows = overlap - anchorLen
            if let current = best {
                if score > current.score + 0.008 {
                    best = (s, refreshRows, score)
                }
            } else {
                best = (s, refreshRows, score)
            }
        }
        return best
    }

    private static func bestConsistentShift(
        prev: RowSignatures,
        next: RowSignatures,
        ct: Int,
        ch: Int,
        maxShift: Int,
        minRatio: Double,
        bins: [Int],
        frameHasFeatures: Bool,
        comparisons: RowComparisons,
        up: Bool
    ) -> (shift: Int, score: Double)? {
        let minFeatureRatio = max(0.70, minRatio - 0.14)
        var best: (shift: Int, score: Double)?

        for s in 1...maxShift {
            let overlap = ch - s
            if overlap < 8 { continue }
            let isNarrowSeam = (ch >= 120 && overlap < max(24, ch / 7))

            // Fast coarse pre-filter on tall Retina frames: sample 16 rows across overlap before full scan
            if overlap >= 64 {
                let probeStep = overlap / 16
                var coarseHits = 0
                for k in 0..<16 {
                    let i = k * probeStep
                    let pIdx = up ? (ct + i) : (ct + i + s)
                    let nIdx = up ? (ct + i + s) : (ct + i)
                    if prev.rowsMatch(rowA: pIdx, other: next, rowB: nIdx, bins: bins) {
                        coarseHits += 1
                    }
                }
                if coarseHits < 11 { continue }
            }

            var matches = 0
            var featTotal = 0
            var featMatches = 0
            var diffSum = 0.0
            for i in 0..<overlap {
                let pIdx = up ? (ct + i) : (ct + i + s)
                let nIdx = up ? (ct + i + s) : (ct + i)
                let (equal, difference) = comparisons.compare(pIdx, nIdx)
                if equal { matches += 1 }
                diffSum += difference
                if i > 0 && (comparisons.beforeFeatures[pIdx] || comparisons.afterFeatures[nIdx]) {
                    featTotal += 1
                    if equal { featMatches += 1 }
                }
            }
            let totalRatio = Double(matches) / Double(overlap)
            let requiredTotal = isNarrowSeam ? max(minRatio, 0.88) : minRatio
            if totalRatio < requiredTotal { continue }

            let rawScore: Double
            if featTotal > 0 {
                if isNarrowSeam && frameHasFeatures && featTotal < 3 { continue }
                let featRatio = Double(featMatches) / Double(featTotal)
                let requiredFeat = isNarrowSeam ? max(minFeatureRatio, 0.82) : minFeatureRatio
                if featRatio < requiredFeat { continue }
                rawScore = featRatio * 0.70 + totalRatio * 0.26
            } else {
                if frameHasFeatures { continue }
                rawScore = totalRatio * 0.96
            }

            let avgDiff = diffSum / Double(overlap)
            let fidelityBonus = max(0.0, (4.0 - min(4.0, avgDiff)) / 4.0) * 0.035
            let overlapBonus = min(0.014, (Double(overlap) / Double(max(1, ch))) * 0.020)
            let score = rawScore + fidelityBonus + overlapBonus

            if let current = best {
                if score > current.score + 0.006 {
                    best = (s, score)
                }
            } else {
                best = (s, score)
            }
        }
        return best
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

fileprivate typealias SidebarFill = (columns: Range<Int>, rowBytes: [UInt8])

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

/// The provider retains this single finished backing; no second full-size Data/premultiply copy.
package final class LongshotOutput {
    private let bytes: NSMutableData
    private let width: Int
    private let height: Int
    fileprivate init?(width: Int, height: Int, row: (Int) -> ArraySlice<UInt8>) {
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, pixels > 0, pixels <= Int.max / 4, let storage = NSMutableData(length: pixels * 4) else { return nil }
        self.width = width
        self.height = height
        self.bytes = storage
        let dest = storage.mutableBytes.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            row(y).withUnsafeBufferPointer { source in
                let start = y * width * 4
                for x in 0..<width {
                    let i = x * 4
                    let alpha = Int(source[i + 3])
                    for c in 0..<3 { dest[start + i + c] = UInt8((Int(source[i + c]) * alpha + 127) / 255) }
                    dest[start + i + 3] = UInt8(alpha)
                }
            }
        }
    }
    package func makeCGImage() -> CGImage? {
        let owner = Unmanaged.passRetained(bytes)
        guard let provider = CGDataProvider(dataInfo: owner.toOpaque(), data: bytes.bytes, size: bytes.length, releaseData: { info, _, _ in
            if let info { Unmanaged<NSMutableData>.fromOpaque(info).release() }
        }) else { owner.release(); return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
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

    private struct CanvasState {
        var firstFrame: PixelView?
        var firstSignatures: RowSignatures?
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
        var leftSidebarFill: (endX: Int, rowBytes: [UInt8])?
        var contextSidebarFills: [SidebarFill] = []
        var headerBytes: [UInt8] = []
        var headerHeight = 0
        var footerRows: [[UInt8]] = []
        var footerHeight = 0
        var bodyRows: StitchedRows
        var topRowCount = 0
        var bottomRowCount = 0
        var visibleTailRows = 0
        var segments: [(prepended: Bool, rows: Int, prevFooter: [[UInt8]]?)] = []
        var unstitchedOffset: Int?

        init(width: Int) { bodyRows = StitchedRows(width: width) }
    }

    private var state: CanvasState

    public var headerHeight: Int { state.headerHeight }
    public var footerHeight: Int { state.footerHeight }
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
        state = CanvasState(width: width)
        state.firstFrame = frame
        state.firstSignatures = signatures
        state.prevFrame = frame
        state.prevSignatures = signatures
        state.previousContext = context
        if let checkpoint {
            state.contextSample = sample ?? checkpoint
            state.checkpoints = [Checkpoint(offset: 0, signatures: checkpoint.rows)]
        }
    }

    public func push(_ frame: PixelBufferRGBA) -> LongshotStepResult {
        guard frame.width == width && frame.height == frameHeight else { return .failed }
        if totalHeight >= maxHeight { return .limitReached }
        let pixels = PixelView(frame)
        let nextSig = RowSignatures(pixels)

        if let first = state.firstFrame {
            let fSig = state.firstSignatures!
            let allBins = Array(0..<fSig.binCount)
            let initCheck = LongshotStitcher.locateWithSignaturesScored(
                prev: fSig,
                next: nextSig,
                fixedTop: 0,
                fixedBottom: 0,
                activeBins: allBins,
                params: params
            ).match
            if initCheck.confident && initCheck.offset == 0 {
                // Keep `state.firstFrame` alive until actual page movement occurs; refresh stationary pixels (e.g. settled lazy images)
                state.firstFrame = pixels
                state.firstSignatures = nextSig
                state.prevFrame = pixels
                state.prevSignatures = nextSig
                return .still
            }

            // Atomically lock fixed/sticky header + footer and first scroll shift; if unconfident (mid-paint), keep `state.firstFrame` intact!
            guard let discovered = LongshotStitcher.discoverInitialStep(
                firstSig: fSig,
                nextSig: nextSig,
                first: first,
                next: pixels,
                params: params
            ) else {
                return .failed
            }

            startContent(first, next: pixels, header: discovered.headerHeight,
                         footer: discovered.footerHeight, activeBins: discovered.activeBins)
            return applyMatch(discovered.match, pixels: pixels, nextSig: nextSig, prepend: discovered.match.offset < 0)
        }

        return pushInner(pixels, nextSig: nextSig)
    }

    public func push(
        _ frame: PixelBufferRGBA, context: LongshotContext, downwardOnly: Bool = false,
        refreshStationaryFrame: Bool = true, measurement: LongshotScrollMeasurement? = nil,
        preserveVerifiedEnd: Bool = false
    ) -> LongshotStepResult {
        push(PixelView(frame), context: context, allowBacktracking: !downwardOnly, allowPrepending: !downwardOnly,
             refreshStationaryFrame: refreshStationaryFrame, measurement: measurement,
             preserveVerifiedEnd: preserveVerifiedEnd)
    }

    package func push(
        context: LongshotContext, downwardOnly: Bool = false, refreshStationaryFrame: Bool = true,
        measurement: LongshotScrollMeasurement? = nil, preserveVerifiedEnd: Bool = false
    ) -> LongshotStepResult {
        guard let frame = context.selectedPixels else {
            state.unstitchedOffset = nil
            return .failed
        }
        return push(frame, context: context, allowBacktracking: !downwardOnly, allowPrepending: !downwardOnly,
                    refreshStationaryFrame: refreshStationaryFrame, measurement: measurement,
                    preserveVerifiedEnd: preserveVerifiedEnd)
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
        if context.image == previousContext.image {
            return push(frame, context: context, allowBacktracking: false, allowPrepending: false, refreshStationaryFrame: false,
                        measurement: positionIsUnchanged ? LongshotScrollMeasurement(offset: 0) : nil)
        }
        if state.firstFrame != nil {
            return push(frame, context: context, allowBacktracking: false, allowPrepending: false,
                        refreshStationaryFrame: false)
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
        state.previousContext = context
        state.contextSample = sample
        state.prevFrame = frame
        state.prevSignatures = selectionSignatures(frame, context: context, sample: sample)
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
        let left = state.contextSidebarFills.first { $0.columns.lowerBound == 0 }?.columns.upperBound ?? 0
        let right = state.contextSidebarFills.first { $0.columns.upperBound == width }?.columns.lowerBound ?? width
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

    private func push(
        _ frame: PixelView, context: LongshotContext, allowBacktracking: Bool, allowPrepending: Bool,
        refreshStationaryFrame: Bool, measurement: LongshotScrollMeasurement? = nil, preserveVerifiedEnd: Bool = false
    ) -> LongshotStepResult {
        state.unstitchedOffset = nil
        guard frame.width == width, frame.height == frameHeight,
              let previousContext = state.previousContext, sameViewport(previousContext, context) else { return .failed }
        if totalHeight >= maxHeight { return .limitReached }

        let region = context.region
        let viewport = region.y..<region.maxY
        let measuredViewport = measurement?.viewportRows?.clamped(to: viewport)
        let searchBody = state.contextBody ?? measuredViewport ?? viewport
        var estimate = estimateMotion(from: previousContext.image, to: context.image, columns: region, rows: searchBody,
                                      measuredOffset: measurement?.offset, includesWindowCorners: measuredViewport == nil)
        if state.contextBody == nil, estimate?.ambiguous != true,
           estimate?.match.confident != true || estimate?.match.offset == 0 {
            // A parent scroll area may surround a much smaller nested scroller. Try the original rows too.
            let start = max(region.y, context.selection.y)
            let end = min(region.maxY, context.selection.maxY)
            if end - start >= 20, start..<end != searchBody,
               let selected = estimateMotion(from: previousContext.image, to: context.image,
                                             columns: region, rows: start..<end, measuredOffset: measurement?.offset,
                                             includesWindowCorners: measuredViewport == nil),
               selected.match.confident, selected.match.offset != 0 {
                estimate = selected
            }
        }
        guard let estimate, !estimate.ambiguous else { return .failed }
        let motion = estimate.match
        func signatures() -> RowSignatures { selectionSignatures(frame, context: context, sample: estimate.sample) }
        guard motion.confident, allowBacktracking || motion.offset >= 0 else { return .failed }

        let firstBodyRow = estimate.body.lowerBound
        let bodyEnd = estimate.body.upperBound
        let top = max(0, firstBodyRow - context.selection.y)
        let bottom = min(frameHeight, bodyEnd - context.selection.y)
        let refreshStart = max(top, bodyEnd - max(0, motion.offset)
                               - motion.overlapRefreshRows - context.selection.y)
        if motion.offset == 0 {
            guard refreshStationaryFrame, top < bottom else { return .still }
            if let previous = state.prevFrame, frame.hasSamePixels(as: previous) {
                state.previousContext = context
                state.contextSample = estimate.sample
                return .still
            }
            let start: Int
            if preserveVerifiedEnd {
                guard let filled = newlyFilledTail(signatures(), rows: top..<bottom) else { return .still }
                start = filled
            } else {
                start = motion.overlapRefreshRows > 0 ? min(bottom, refreshStart) : top
            }
            if state.firstFrame != nil {
                seed(frame, context: context, sample: estimate.sample)
            } else if state.currentOffset == state.furthestOffset, state.visibleTailRows == 0 {
                let refresh = LongshotMatch(offset: 0, startRow: bottom, endRow: bottom, confident: true,
                                            overlapRefreshRows: bottom - start)
                state.previousContext = context
                state.contextSample = estimate.sample
                return applyMatch(refresh, pixels: frame, nextSig: signatures(), prepend: false)
            }
            return .still
        }
        state.unstitchedOffset = motion.offset

        let nextOffset = state.currentOffset + motion.offset
        guard allowPrepending || nextOffset >= state.earliestOffset else { return .failed }
        let added = nextOffset > state.furthestOffset ? nextOffset - state.furthestOffset : min(0, nextOffset - state.earliestOffset)
        let overlap = bottom - top - max(abs(motion.offset), abs(added))
        guard overlap >= max(4, min(40, (bottom - top) / 4)) else { return .failed }

        // A larger sample can identify motion. Only rows present in the original selection can establish its seam.
        guard let beforeSelection = state.prevSignatures else { return .failed }
        let afterSelection = signatures()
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
                return .failed
            }
        }

        if let first = state.firstFrame {
            discardVisibleTail()
            state.contextBody = firstBodyRow..<bodyEnd
            startContent(first, next: frame, header: top, footer: frameHeight - bottom,
                         activeBins: seamBins, preserveFirstFrame: true)
            let left = min(width, max(0, region.x - context.selection.x))
            let right = max(left, min(width, region.maxX - context.selection.x))
            let body = top..<bottom
            let fixedLeft = left > 0 ? 0..<left :
                fixedColumns(in: first, next: frame, body: body, offset: motion.offset, fromRight: false)
            let fixedRight = right < width ? right..<width :
                fixedColumns(in: first, next: frame, body: body, offset: motion.offset, fromRight: true)
            state.contextSidebarFills = [fixedLeft, fixedRight].compactMap { $0 }.map {
                sidebarFill(columns: $0, body: body, in: first)
            }
        }
        state.currentOffset = nextOffset
        state.previousContext = context
        state.contextSample = estimate.sample
        state.unstitchedOffset = nil
        if added == 0 {
            state.prevFrame = frame
            state.prevSignatures = afterSelection
            return .revisited(offset: motion.offset)
        }
        discardVisibleTail()
        let startRow = added > 0 ? bottom - added : top
        let match = LongshotMatch(offset: motion.offset, startRow: startRow,
                                  endRow: startRow + abs(added), confident: true,
                                  overlapRefreshRows: matchesAcrossSelection && added > 0 && motion.overlapRefreshRows > 0
                                      ? max(0, startRow - refreshStart) : 0)
        let previousHeight = totalHeight
        let result = applyMatch(match, pixels: frame, nextSig: afterSelection, prepend: added < 0)
        let growth = totalHeight - previousHeight
        if added > 0 { state.furthestOffset += growth } else { state.earliestOffset -= growth }
        if case .appended = result,
           abs(state.currentOffset - (state.checkpoints.last?.offset ?? 0)) >= max(8, region.height / 2),
           let checkpoint = checkpointSample(for: context, reuse: estimate.sample) {
            state.checkpoints.append(Checkpoint(offset: state.currentOffset, signatures: checkpoint.rows))
            if state.checkpoints.count > 8 { state.checkpoints.remove(at: 1) }
        }
        return result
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

    private func startContent(
        _ first: PixelView, next: PixelView, header t: Int, footer b: Int, activeBins: [Int],
        preserveFirstFrame: Bool = false
    ) {
        state.firstFrame = nil
        state.firstSignatures = nil
        state.lockedActiveBins = activeBins

        if t > 0 {
            state.headerBytes.reserveCapacity(t * width * 4)
            for y in 0..<t { state.headerBytes.append(contentsOf: first.row(y)) }
            state.headerHeight = t
        }
        if b > 0 {
            state.footerRows = (frameHeight - b..<frameHeight).map { Array(first.row($0)) }
            state.footerHeight = b
        }
        if !preserveFirstFrame {
            state.leftSidebarFill = LongshotStitcher.detectLeftSidebarExtrusionRow(
                first: first, next: next, bodyTop: headerHeight, bodyBottom: frameHeight - footerHeight
            )
        }

        let body = headerHeight..<(frameHeight - footerHeight)
        guard !body.isEmpty else { return }
        if let sidebar = state.leftSidebarFill,
           let cut = sidebarBreak(in: first, rows: body, endX: sidebar.endX, template: sidebar.rowBytes) {
            state.bodyRows.write(first, rows: body, startingAt: 0,
                                 fills: [(0..<sidebar.endX, sidebar.rowBytes)], fillFrom: cut)
        } else {
            state.bodyRows.write(first, rows: body, startingAt: 0)
        }
        state.bottomRowCount += body.count
    }

    /// Avoid slicing a bottom-pinned sidebar item in half at the first seam.
    private func sidebarBreak(in first: PixelView, rows: Range<Int>, endX: Int, template: [UInt8]) -> Int? {
        guard endX > 0, rows.count > 80, let last = rows.last else { return nil }
        func matchesTemplate(_ y: Int) -> Bool {
            var different = 0
            for x in 0..<endX {
                let offset = first.index(x: x, y: y)
                let sample = x * 4
                let difference = abs(Int(first.bytes[offset]) - Int(template[sample]))
                    + abs(Int(first.bytes[offset + 1]) - Int(template[sample + 1]))
                    + abs(Int(first.bytes[offset + 2]) - Int(template[sample + 2]))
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

    private func pushInner(_ pixels: PixelView, nextSig: RowSignatures) -> LongshotStepResult {
        guard let previous = state.prevSignatures else { return .failed }
        let activeBins = state.lockedActiveBins ?? RowSignatures.detectScrollingBins(
            prev: previous, next: nextSig,
            bandTop: max(headerHeight, (frameHeight * 24) / 100),
            bandBottom: min(frameHeight - footerHeight, (frameHeight * 82) / 100)
        )
        let match = LongshotStitcher.locateWithSignaturesScored(
            prev: previous, next: nextSig, fixedTop: headerHeight, fixedBottom: footerHeight,
            activeBins: activeBins, params: params
        ).match

        // On a failed match keep the previous frame for the next settled capture.
        guard match.confident else { return .failed }
        return applyMatch(match, pixels: pixels, nextSig: nextSig, prepend: match.offset < 0)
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
            }
        }

        let requested = match.endRow - match.startRow
        let rows = min(requested, max(0, maxHeight - totalHeight))
        if match.offset != 0 && rows <= 0 && requested != 0 { return .limitReached }
        state.prevFrame = pixels
        state.prevSignatures = nextSig
        guard match.offset != 0, rows > 0 else { return .still }

        let start = prepend ? match.endRow - rows : match.startRow
        let dest = prepend ? state.bodyRows.first - rows : state.bodyRows.end
        state.bodyRows.write(pixels, rows: start..<(start + rows), startingAt: dest, fills: sidebarFills(prepend: prepend))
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
        for y in 0..<footerHeight {
            let original = pixels.row(frameHeight - footerHeight + y)
            let prior = state.footerRows[y]
            if let sb = state.leftSidebarFill, sb.endX > 32, footerHeight > 6, y < footerHeight - 4 {
                let clean = (32 * 4)..<(sb.endX * 4)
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
        guard !prepend, let sidebar = state.leftSidebarFill else { return state.contextSidebarFills }
        return state.contextSidebarFills + [(0..<sidebar.endX, sidebar.rowBytes)]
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
                let difference = abs(Int(pixels.bytes[a]) - Int(pixels.bytes[b]))
                    + abs(Int(pixels.bytes[a + 1]) - Int(pixels.bytes[b + 1])) + abs(Int(pixels.bytes[a + 2]) - Int(pixels.bytes[b + 2]))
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
        return (columns, Array(pixels.bytes[(offset + start)..<(offset + end)]))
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
                for channel in 0..<3 {
                    samePositionChange += abs(Int(first.bytes[index + channel]) - Int(next.bytes[live + channel]))
                    shiftedChange += abs(Int(first.bytes[shifted + channel]) - Int(next.bytes[live + channel]))
                }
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
    }

    private func discardVisibleTail() {
        guard state.visibleTailRows > 0 else { return }
        state.bodyRows.trim(first: state.bodyRows.first, end: state.bodyRows.end - state.visibleTailRows)
        state.bottomRowCount -= state.visibleTailRows
        state.visibleTailRows = 0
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
        return true
    }

    private func outputRow(_ y: Int) -> ArraySlice<UInt8> {
        let stride = width * 4
        if let firstFrame = state.firstFrame {
            let seedHeight = min(frameHeight, maxHeight)
            if y < seedHeight { return firstFrame.row(y) }
            return state.bodyRows.row(y - seedHeight)
        }
        if y < headerHeight { return state.headerBytes[y * stride..<(y + 1) * stride] }
        let index = y - headerHeight
        if index < contentHeight { return state.bodyRows.row(state.bodyRows.first + index) }
        return state.footerRows[index - contentHeight][...]
    }

    package func makeOutput() -> LongshotOutput? {
        LongshotOutput(width: width, height: totalHeight, row: outputRow)
    }

    public func exportBuffer() -> PixelBufferRGBA? {
        guard totalHeight > 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(totalHeight * width * 4)
        for y in 0..<totalHeight { bytes.append(contentsOf: outputRow(y)) }
        return PixelBufferRGBA(width: width, height: totalHeight, rgba: bytes)
    }

    public func makeThumbnail(maxWidth: Int, maxHeight: Int) -> CGImage? {
        let totalH = totalHeight
        guard width > 0, totalH > 0, maxWidth > 0, maxHeight > 0 else { return nil }
        let scale = min(1, Double(maxWidth) / Double(width), Double(maxHeight) / Double(totalH))
        let tw = max(1, min(maxWidth, Int((Double(width) * scale).rounded())))
        let th = max(1, min(maxHeight, Int((Double(totalH) * scale).rounded())))
        var thumb = [UInt8](repeating: 0, count: tw * th * 4)
        for ty in 0..<th {
            let sy = (ty * totalH) / th
            let row = outputRow(sy)
            let rowStart = row.startIndex
            for tx in 0..<tw {
                let sx = ((tx * width) / tw) * 4
                let dst = (ty * tw + tx) * 4
                thumb[dst] = row[rowStart + sx]
                thumb[dst + 1] = row[rowStart + sx + 1]
                thumb[dst + 2] = row[rowStart + sx + 2]
                thumb[dst + 3] = row[rowStart + sx + 3]
            }
        }
        return PixelBufferRGBA(width: tw, height: th, rgba: thumb).makeCGImage()
    }
}
