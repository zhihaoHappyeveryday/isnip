import Foundation
import CoreGraphics
import CoreText
import Vision
import os

public struct OCRTextSegment: Equatable, Sendable {
    public var left: Double
    public var top: Double
    public var bottom: Double
    public var words: [String]

    public init(left: Double, top: Double, bottom: Double, words: [String]) {
        self.left = left
        self.top = top
        self.bottom = bottom
        self.words = words
    }

    public var centerY: Double { (top + bottom) * 0.5 }
    public var height: Double { max(1.0, bottom - top) }
}

public struct OCRRecognitionResult: Equatable, Sendable {
    public var rawText: String
    public var paragraphText: String
    public var barcodes: [String]
    package var issues: [OCRIssue] = []

    public init(rawText: String, paragraphText: String, barcodes: [String] = []) {
        self.rawText = rawText
        self.paragraphText = paragraphText
        self.barcodes = barcodes
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rawText == rhs.rawText && lhs.paragraphText == rhs.paragraphText && lhs.barcodes == rhs.barcodes
    }

    package var hasText: Bool { !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    public var isEmpty: Bool { !hasText && barcodes.isEmpty }
}

public enum OCRLinesJoiner {
    public static func joinSegments(_ input: [OCRTextSegment]) -> String {
        joinSegments(input, checkpoint: {})
    }

    static func joinSegments(_ input: [OCRTextSegment], checkpoint: () throws -> Void) rethrows -> String {
        let sorted = try input.sorted { try checkpoint(); return $0.centerY < $1.centerY }
        var rows: [[OCRTextSegment]] = []

        for seg in sorted {
            try checkpoint()
            if let head = rows.last?.first,
               abs(seg.centerY - head.centerY) <= max(head.height, seg.height) * 0.5 {
                rows[rows.count - 1].append(seg)
            } else {
                rows.append([seg])
            }
        }

        var output = ""
        var prevBottom: Double?

        for var row in rows {
            try row.sort { try checkpoint(); return $0.left < $1.left }
            let words = row
                .flatMap { $0.words }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if words.isEmpty { continue }

            let rowTop = row.map(\.top).min() ?? 0
            let rowBottom = row.map(\.bottom).max() ?? rowTop
            let rowHeight = max(1.0, rowBottom - rowTop)

            if !output.isEmpty {
                if let pb = prevBottom, (rowTop - pb) > rowHeight * 0.95 {
                    output.append("\n\n")
                } else {
                    output.append("\n")
                }
            }
            prevBottom = rowBottom

            for (i, w) in words.enumerated() {
                if i > 0 && needSpace(between: words[i - 1], and: w) {
                    output.append(" ")
                }
                output.append(w)
            }
        }
        return try stripCJKSpaces(output, checkpoint: checkpoint)
    }

    /// Merges single-line soft wraps within paragraphs while keeping blank-line paragraph breaks and bullet lists intact.
    public static func mergeWrappedParagraphs(_ raw: String) -> String {
        mergeWrappedParagraphs(raw, checkpoint: {})
    }

    static func mergeWrappedParagraphs(_ raw: String, checkpoint: () throws -> Void) rethrows -> String {
        var paragraphs: [String] = []
        var current = ""

        func appendLine(_ rawLine: Substring) throws {
            try checkpoint()
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                if !current.isEmpty {
                    paragraphs.append(current)
                    current = ""
                }
                return
            }

            if current.isEmpty {
                current = trimmed
            } else if isListItemStart(trimmed) || endsWithHardSentenceStopAndShort(current) {
                paragraphs.append(current)
                current = trimmed
            } else {
                if current.hasSuffix("-") && !current.hasSuffix("--"),
                   let beforeHyphen = current.dropLast().last,
                   beforeHyphen.isLetter && !isCJK(beforeHyphen),
                   let nextFirst = trimmed.first, nextFirst.isLowercase {
                    current.removeLast()
                    current.append(trimmed)
                } else {
                    if needSpace(between: current, and: trimmed) {
                        current.append(" ")
                    }
                    current.append(trimmed)
                }
            }
        }
        // Do not split the entire document before the first cancellation checkpoint.
        let scalars = raw.unicodeScalars
        var start = scalars.startIndex
        var visited = 0
        for index in scalars.indices {
            if visited % 128 == 0 { try checkpoint() }
            visited += 1
            if scalars[index] == "\n" {
                try appendLine(raw[start..<index])
                start = scalars.index(after: index)
            }
        }
        try appendLine(raw[start...])
        if !current.isEmpty {
            paragraphs.append(current)
        }
        return try stripCJKSpaces(paragraphs.joined(separator: "\n\n"), checkpoint: checkpoint)
    }

    private static func isListItemStart(_ s: String) -> Bool {
        let bullets: [Character] = ["•", "·", "-", "*", "—", "▪", "▸"]
        if let first = s.first, bullets.contains(first) {
            return true
        }
        // e.g. "1. ", "2) ", "(1)"
        if s.range(of: #"^(\(?\d+[\.\)、\)]|[一二三四五六七八九十]+[、\.])\s*"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    private static func endsWithHardSentenceStopAndShort(_ s: String) -> Bool {
        false
    }

    public static func stripCJKSpaces(_ src: String) -> String {
        stripCJKSpaces(src, checkpoint: {})
    }

    private static func stripCJKSpaces(_ src: String, checkpoint: () throws -> Void) rethrows -> String {
        var out = ""
        var index = src.startIndex
        var previous: Character?
        while index < src.endIndex {
            try checkpoint()
            let c = src[index]
            let next = src.index(after: index)
            if !(c == " " && previous.map(usesUnspacedScript) == true && next < src.endIndex && usesUnspacedScript(src[next])) { out.append(c) }
            previous = c
            index = next
        }
        return out
    }

    public static func needSpace(between prev: String, and next: String) -> Bool {
        guard let a = prev.last, let b = next.first else { return false }
        return !(usesUnspacedScript(a) || usesUnspacedScript(b))
    }

    // Hangul belongs to CJK but, unlike Han and kana, uses explicit lexical spaces.
    fileprivate static func usesUnspacedScript(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first?.value else { return false }
        return isCJK(ch) && !(0xAC00...0xD7AF).contains(scalar)
    }

    public static func isCJK(_ ch: Character) -> Bool {
        guard let v = ch.unicodeScalars.first?.value else { return false }
        switch v {
        case 0x3000...0x303F, // CJK punctuation
             0x3040...0x30FF, // Hiragana & Katakana
             0x3400...0x4DBF, // CJK Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xAC00...0xD7AF, // Hangul syllables
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0xFF00...0xFFEF: // Fullwidth forms
            return true
        default:
            return false
        }
    }
}

package enum OCRProbeResult: Sendable { case healthy, missingAnchors, inconclusive }

struct OCRProbeFixture {
    let anchor: String
    let font: String

    init?(language: String) {
        switch language {
        case "auto", "zh-Hans": (anchor, font) = ("截图识字", "PingFangSC-Regular")
        case "zh-Hant": (anchor, font) = ("截圖識字", "PingFangTC-Regular")
        case "en-US": (anchor, font) = ("Screen Text", "Helvetica")
        case "ja-JP": (anchor, font) = ("日本語の文字", "HiraginoSans-W4")
        case "ko-KR": (anchor, font) = ("한국어 문자", "AppleSDGothicNeo-Regular")
        default: return nil
        }
    }

    func matches(_ text: String) -> Bool {
        func normalized(_ value: String) -> String {
            value.lowercased().filter { !$0.isWhitespace }
                .replacingOccurrences(of: "圖", with: "图").replacingOccurrences(of: "識", with: "识")
        }
        let value = normalized(text)
        return value.contains(normalized(anchor)) && value.contains("isnipocr")
    }
}

public enum LocalVisionOCR {
    private static let timing = OSSignposter(subsystem: "io.zzusec.airsnip", category: "OCR")

    private final class VisionWork: @unchecked Sendable {
        private let lock = NSLock()
        private var active: [ObjectIdentifier: VNRequest] = [:]
        private var cancelled = false

        func check() throws {
            try Task.checkCancellation()
            if lock.withLock({ cancelled }) { throw CancellationError() }
        }

        func perform(_ request: VNRequest, using handler: VNImageRequestHandler) throws {
            let key = ObjectIdentifier(request)
            try lock.withLock {
                guard !cancelled else { throw CancellationError() }
                active[key] = request
            }
            defer { lock.withLock { active[key] = nil } }
            try check()
            do {
                try handler.perform([request])
            } catch {
                try check()
                throw error
            }
            try check()
        }

        func cancel() {
            let requests = lock.withLock {
                cancelled = true
                return Array(active.values)
            }
            for request in requests { request.cancel() }
        }
    }

    private static func runInBackground<Value: Sendable>(
        priority: TaskPriority,
        _ operation: @escaping @Sendable (VisionWork) throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let work = VisionWork()
        let task = Task.detached(priority: priority) { try operation(work) }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            task.cancel()
            work.cancel()
        }
    }
    /// Vision downsizes large images internally, losing small text in long screenshots and even throwing
    /// VNErrorInvalidImage when the short edge collapses to two pixels. Keep native pixels in overlapping
    /// tiles for long/oversized images; ordinary screenshots still use a single request.
    static func recognitionTiles(width: Int, height: Int) -> [CGRect] {
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        if max(width, height) <= 4096 && max(width, height) <= min(width, height) * 4 {
            return [bounds]
        }
        let tileSize = 2048
        let overlap = 256
        func starts(length: Int) -> [Int] {
            guard length > tileSize else { return [0] }
            var result = [0]
            while let last = result.last, last + tileSize < length {
                result.append(min(last + tileSize - overlap, length - tileSize))
            }
            return result
        }
        return starts(length: height).flatMap { y in
            starts(length: width).map { x in
                CGRect(x: x, y: y, width: min(tileSize, width - x), height: min(tileSize, height - y))
            }
        }
    }

    struct RecognizedLine {
        let text: String
        let bounds: CGRect
        let confidence: Float
        let tileIndex: Int
        var fragments: [(range: Range<String.Index>, box: CGRect)] = []

        var segment: OCRTextSegment {
            OCRTextSegment(left: bounds.minX, top: bounds.minY, bottom: bounds.maxY, words: [text])
        }
    }

    static func imageBox(_ box: CGRect, in tile: CGRect) -> CGRect {
        CGRect(x: tile.minX + box.minX * tile.width, y: tile.minY + (1 - box.maxY) * tile.height,
               width: box.width * tile.width, height: box.height * tile.height)
    }

    static func barcode(_ raw: String?, normalizedBox: CGRect, in tile: CGRect) -> (payload: String, bounds: CGRect)? {
        guard let payload = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !payload.isEmpty else { return nil }
        return (payload, imageBox(normalizedBox, in: tile))
    }

    static func line(_ text: String, bounds: CGRect, confidence: Float, tile: Int,
                     box: (Range<String.Index>) throws -> CGRect?) rethrows -> RecognizedLine {
        let whole = RecognizedLine(text: text, bounds: bounds, confidence: confidence, tileIndex: tile)
        var result = whole
        // CGRect only gained native Hashable conformance in macOS 15.
        var claimed = Set<NSValue>()
        var cursor = text.startIndex
        while cursor < text.endIndex {
            let start = cursor
            cursor = text.index(after: cursor)
            if text[start].isWhitespace { continue }
            if !OCRLinesJoiner.usesUnspacedScript(text[start]) {
                while cursor < text.endIndex, !text[cursor].isWhitespace, !OCRLinesJoiner.usesUnspacedScript(text[cursor]) {
                    cursor = text.index(after: cursor)
                }
            }
            let range = start..<cursor
            // Accurate Vision localizes words, not individual glyphs. If even one word is
            // missing or two lexical units claim the same box, keep the complete candidate.
            guard let rect = try box(range), rect.width.isFinite, rect.height.isFinite,
                  rect.minX.isFinite, rect.minY.isFinite, rect.width > 0, rect.height > 0,
                  claimed.insert(NSValue(rect: rect)).inserted else { return whole }
            result.fragments.append((range, rect))
        }
        return result
    }

    private static func aligned(_ a: RecognizedLine, _ b: RecognizedLine, tiles: [CGRect], checkpoint: () throws -> Void) rethrows -> RecognizedLine? {
        let (left, right) = a.bounds.minX <= b.bounds.minX ? (a,b) : (b,a)
        let overlap = left.bounds.intersection(right.bounds)
        guard overlap.height >= min(left.bounds.height, right.bounds.height) * 0.5, overlap.width > 0 else { return nil }
        let samePlace = overlap.width >= max(left.bounds.width, right.bounds.width) * 0.75
        let best = a.confidence == b.confidence ? (a.text.count >= b.text.count ? a : b) : (a.confidence > b.confidence ? a : b)
        if left.text == right.text, samePlace { return best }

        func union(_ text: String) -> RecognizedLine {
            RecognizedLine(text: text, bounds: left.bounds.union(right.bounds), confidence: max(a.confidence,b.confidence), tileIndex: left.tileIndex)
        }
        // When the entire shorter reading is contained, its location must agree as well.
        for (outer, inner) in [(left,right),(right,left)] where outer.text.count > inner.text.count {
            if outer.text.contains(inner.text), outer.bounds.insetBy(dx: -3, dy: -3).contains(inner.bounds) { return outer }
        }
        if !samePlace || left.bounds.maxX < right.bounds.maxX - 3 {
            // Vision can misread a word cut exactly at a tile edge ("brown" → "vn").
            // Disregard that partial token only when a longer word spans its box and
            // agrees at the *uncut* end. Interior words retain their original spelling.
            func clippedEdge(of partial: RecognizedLine, within full: RecognizedLine, leading: Bool) throws -> Range<String.Index>? {
                guard let fragment = leading ? partial.fragments.first : partial.fragments.last else { return nil }
                let tile = tiles[partial.tileIndex]
                let cut = leading ? fragment.box.minX - tile.minX : tile.maxX - fragment.box.maxX
                guard abs(cut) <= 4 else { return nil }
                for other in full.fragments {
                    try checkpoint()
                    let intactEdge = leading ? fragment.box.maxX - other.box.maxX : fragment.box.minX - other.box.minX
                    guard abs(intactEdge) <= 4, other.box.width > fragment.box.width + 4,
                          other.box.intersects(fragment.box) else { continue }
                    let short = partial.text[fragment.range], long = full.text[other.range]
                    if long.count > short.count, leading ? short.last == long.last : short.first == long.first {
                        return fragment.range
                    }
                }
                return nil
            }
            let rightStart = try clippedEdge(of: right, within: left, leading: true)?.upperBound ?? right.text.startIndex
            let leftEnd = try clippedEdge(of: left, within: right, leading: false)?.lowerBound ?? left.text.endIndex
            // Prefer word-box anchors. This also handles truncated words at opposite tile edges.
            for x in left.fragments.reversed() {
                try checkpoint()
                for y in right.fragments {
                    try checkpoint()
                    guard x.box.intersects(y.box) else { continue }
                    // An interior anchor alone cannot justify dropping distinct words on
                    // either side. Everything discarded at the splice must also align.
                    if left.text[x.range] == right.text[y.range],
                       y.range.lowerBound >= rightStart, x.range.upperBound <= leftEnd,
                       left.text[..<x.range.lowerBound].hasSuffix(right.text[rightStart..<y.range.lowerBound]),
                       right.text[y.range.upperBound...].hasPrefix(left.text[x.range.upperBound..<leftEnd]),
                       abs(x.box.midX - y.box.midX) <= max(3, min(x.box.width,y.box.width) * 0.3) {
                        return union(String(left.text[..<x.range.lowerBound]) + String(right.text[y.range.lowerBound...]))
                    }
                }
            }
            // Missing boxes: accept a suffix/prefix only if its projected widths agree
            // with the measured intersection; otherwise neither original is disposable.
            for length in stride(from: min(left.text.count,right.text.count), through: 1, by: -1) {
                try checkpoint()
                let suffix = left.text.suffix(length)
                guard right.text.hasPrefix(suffix), suffix.first?.isWhitespace == false else { continue }
                let predicted = min(left.bounds.width * CGFloat(length) / CGFloat(left.text.count),
                                    right.bounds.width * CGFloat(length) / CGFloat(right.text.count))
                if abs(predicted - overlap.width) <= max(4, predicted * 0.5) {
                    return union(left.text + right.text.dropFirst(length))
                }
            }
        }
        // A single OCR insertion/deletion within an otherwise identical word (Hello/Helo).
        if samePlace, min(a.text.count, b.text.count) >= 3 {
            let prefix = zip(a.text,b.text).prefix(while: ==).count
            let suffix = zip(a.text.dropFirst(prefix).reversed(), b.text.dropFirst(prefix).reversed()).prefix(while: ==).count
            if prefix > 0, suffix > 0, max(a.text.count,b.text.count) - prefix - suffix <= 1 { return best }
        }
        return nil
    }

    static func mergeTileLines(_ lines: [RecognizedLine], tiles: [CGRect],
                               compared: () -> Void = {}, checkpoint: () throws -> Void = Task.checkCancellation) throws -> [OCRTextSegment] {
        var groups = lines.map(Optional.some)
        var parent = Array(lines.indices)
        func root(_ i: Int) -> Int {
            var r = i
            while r != parent[r] { parent[r] = parent[parent[r]]; r = parent[r] }
            return r
        }
        // Each tile only visits buckets occupied by earlier neighbouring tiles. The
        // per-seam y buckets exclude interior text before enumerating candidate pairs.
        var byTile = [[Int]](repeating: [], count: tiles.count)
        for i in lines.indices { try checkpoint(); byTile[lines[i].tileIndex].append(i) }
        var grid: [GridCell: [Int]] = [:]
        for (t, tile) in tiles.enumerated() {
            try checkpoint()
            let cells = GridCell.covering(tile, size: 2048)
            let neighbours = Set(cells.flatMap { grid[$0] ?? [] })
            for earlier in neighbours.sorted() {
                let intersection = tiles[earlier].intersection(tile)
                guard !intersection.isEmpty else { continue }
                let seam = intersection.insetBy(dx: -3, dy: -3)
                var bands: [Int: [Int]] = [:]
                for i in byTile[earlier] {
                    try checkpoint()
                    let box = lines[i].bounds
                    guard box.intersects(seam) else { continue }
                    for y in Int(floor(box.minY / 32))...Int(floor(box.maxY / 32)) { bands[y, default: []].append(i) }
                }
                for j in byTile[t] {
                    try checkpoint()
                    let box = lines[j].bounds
                    guard box.intersects(seam) else { continue }
                    var seen = Set<Int>()
                    for y in Int(floor(box.minY / 32))...Int(floor(box.maxY / 32)) {
                        for i in bands[y] ?? [] {
                            try checkpoint()
                            guard seen.insert(i).inserted, lines[i].bounds.intersects(box) else { continue }
                            let x = root(i), z = root(j)
                            guard x != z, let a = groups[x], let b = groups[z] else { continue }
                            compared()
                            if let joined = try aligned(a, b, tiles: tiles, checkpoint: checkpoint) {
                                parent[z] = x
                                groups[x] = joined
                                groups[z] = nil
                            }
                        }
                    }
                }
            }
            for cell in cells { grid[cell,default: []].append(t) }
        }
        return try groups.compactMap { try checkpoint(); return $0?.segment }
    }

    private struct GridCell: Hashable {
        let x, y: Int
        static func covering(_ box: CGRect, size: CGFloat) -> [Self] {
            (Int(floor(box.minY/size))...Int(floor(box.maxY/size))).flatMap { y in
                (Int(floor(box.minX/size))...Int(floor(box.maxX/size))).map { Self(x: $0, y: y) }
            }
        }
    }

    static func configure(_ request: VNRecognizeTextRequest, languagePreference: String) {
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true

        // `automaticallyDetectsLanguage = true` makes Vision compile a model set per candidate language on the
        // first run of every new binary (measured ~52 s vs ~14 s with a fixed list), so "auto" uses a fixed,
        // priority-ordered list instead. zh-Hans first covers Simplified/Traditional Chinese, Japanese and English;
        // Korean text needs the explicit 한국어 option (a Hangul-first list would drop Chinese lines).
        request.automaticallyDetectsLanguage = false
        request.recognitionLanguages = OCRProfile(language: languagePreference, detectBarcodes: false).languages
    }

    static func probeRequest(_ profile: OCRProfile, capabilities: OCRCapabilities = .init()) throws -> VNRecognizeTextRequest? {
        let request = VNRecognizeTextRequest()
        configure(request, languagePreference: profile.language)
        do {
            return try capabilities.supportsAllLanguages(request) ? request : nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OCRIssue.attaching([OCRIssue(.accurate, .languageQuery, error)], to: error)
        }
    }

    package static func probe(_ profile: OCRProfile) async throws -> OCRProbeResult {
        try await runInBackground(priority: .userInitiated) { work in
            guard let fixture = OCRProbeFixture(language: profile.language),
                  let image = makeWarmupImage(fixture),
                  let request = try probeRequest(profile) else { return .inconclusive }
            try work.perform(request, using: VNImageRequestHandler(cgImage: image, options: [:]))
            let words = request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
            return fixture.matches(words.joined()) ? .healthy : .missingAnchors
        }
    }

    private static func makeWarmupImage(_ fixture: OCRProbeFixture) -> CGImage? {
        let width = 720, height = 120
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let attributed = NSAttributedString(
            string: fixture.anchor + "   iSnip OCR",
            attributes: [
                .font: CTFontCreateWithName(fixture.font as CFString, 48, nil),
                .foregroundColor: CGColor(gray: 0, alpha: 1)
            ]
        )
        let line = CTLineCreateWithAttributedString(attributed)
        ctx.textPosition = CGPoint(x: 24, y: 42)
        CTLineDraw(line, ctx)
        return ctx.makeImage()
    }

    public static func recognize(cgImage: CGImage, languagePreference: String = "auto") throws -> String {
        let detailed = try recognizeDetailed(
            cgImage: cgImage,
            languagePreference: languagePreference,
            detectBarcodes: false
        )
        return detailed.rawText
    }

    public static func recognizeDetailed(
        cgImage: CGImage,
        languagePreference: String = "auto",
        detectBarcodes: Bool = true
    ) throws -> OCRRecognitionResult {
        try recognizeDetailed(cgImage: cgImage, languagePreference: languagePreference,
                              detectBarcodes: detectBarcodes, execution: .automatic)
    }

    enum TileExecution {
        case automatic
        case reference                  // The old serial traversal, including pure color.
        case workers(Int)               // Paired release benchmark (1 / 2 / 4).
    }

    static func recognizeDetailed(
        cgImage: CGImage, languagePreference: String, detectBarcodes: Bool = true, execution: TileExecution
    ) throws -> OCRRecognitionResult {
        try recognizeDetailed(cgImage: cgImage, languagePreference: languagePreference, detectBarcodes: detectBarcodes,
                              execution: execution, work: VisionWork())
    }

    public static func recognizeInBackground(
        cgImage: CGImage,
        languagePreference: String,
        detectBarcodes: Bool
    ) async throws -> OCRRecognitionResult {
        try await runInBackground(priority: .userInitiated) { work in
            let interval = timing.beginInterval("OCR recognition", id: timing.makeSignpostID())
            defer { timing.endInterval("OCR recognition", interval) }
            return try recognizeDetailed(cgImage: cgImage, languagePreference: languagePreference,
                                         detectBarcodes: detectBarcodes, execution: .automatic, work: work)
        }
    }

    private enum BarcodeError: Error { case detectionFailed }

    package static func recognizeBarcodes(_ image: CGImage) async throws -> [String] {
        try await runInBackground(priority: .userInitiated) { work in
            guard image.width > 2, image.height > 2 else { return [] }
            let tiles = recognitionTiles(width: image.width, height: image.height)
            var codes: [String] = []
            var seen = Set<String>()
            var failed = false
            for tile in tiles {
                try work.check()
                try autoreleasepool {
                    guard let crop = image.cropping(to: tile) else { throw CocoaError(.fileReadCorruptFile) }
                    if try isUniformOpaque(crop, checkpoint: work.check) { return }
                    let handler = VNImageRequestHandler(cgImage: crop, options: [:])
                    var result = TileResult()
                    try readBarcodes(handler, tile: tile, work: work, result: &result)
                    if result.issues.contains(where: { $0.tier == .cpuBarcode }) { failed = true }
                    for code in result.barcodes where seen.insert(code).inserted { codes.append(code) }
                }
            }
            if failed && codes.isEmpty { throw BarcodeError.detectionFailed }
            return codes
        }
    }

    struct TileResult {
        var lines: [RecognizedLine] = []
        var barcodes: [String] = []
        var issues: [OCRIssue] = []
    }

    static func serialTiles(count: Int, preceding issues: [OCRIssue], retryFirst: Int? = nil,
                            recognize: (Int) throws -> TileResult) throws -> [TileResult] {
        var history = issues
        func read(_ index: Int) throws -> TileResult {
            let result = try recognize(index)
            history.append(contentsOf: result.issues)
            return result
        }
        do {
            // Confirm failure on that tile, not the first tile of a potentially very long image.
            let verified = try retryFirst.map(read)
            return try (0..<count).map { index in
                if index == retryFirst, let verified { return verified }
                return try read(index)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OCRIssue.attaching(history + OCRIssue.history(of: error), to: error)
        }
    }

    private final class TileFeeder: @unchecked Sendable {
        private let lock = NSLock()
        private var nextIndex = 0
        private(set) var firstFailure: (index: Int, error: Error)?
        private var results: [TileResult?]

        init(count: Int) { results = Array(repeating: nil, count: count) }

        func take() -> Int? {
            lock.withLock {
                guard firstFailure == nil, nextIndex < results.count else { return nil }
                defer { nextIndex += 1 }
                return nextIndex
            }
        }

        func finish(_ index: Int, with result: Result<TileResult, Error>) {
            lock.withLock {
                switch result {
                case .success(let value): results[index] = value
                case .failure(let error): if firstFailure == nil { firstFailure = (index, error) }
                }
            }
        }

        func orderedResults() -> [TileResult]? {
            lock.withLock { firstFailure == nil ? results.compactMap { $0 } : nil }
        }
    }

    private static func workerCount(for image: CGImage) -> Int {
        // Bound our contribution; Vision allocates intermediates in addition to the
        // input tile. Formats with larger or unknown native layouts stay serial.
        let info = ProcessInfo.processInfo
        let tileBytes = UInt64(min(2048, image.width) * min(2048, image.height) * 4)
        let sourceBytes = UInt64(PixelCost.bytes(width: image.width, height: image.height, stride: image.bytesPerRow) ?? Int.max)
        let required = sourceBytes + tileBytes * 8
        guard info.activeProcessorCount >= 4, image.bitsPerComponent == 8, image.bitsPerPixel <= 32,
              required <= min(UInt64(256 * 1024 * 1024), info.physicalMemory / 64) else { return 1 }

        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var memory = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &memory) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        let reclaimable = (UInt64(memory.free_count) + UInt64(memory.inactive_count)) * UInt64(vm_kernel_page_size)
        return status == KERN_SUCCESS && required <= reclaimable / 8 ? 2 : 1
    }

    private static func recognizeDetailed(
        cgImage: CGImage, languagePreference: String, detectBarcodes: Bool, execution: TileExecution, work: VisionWork
    ) throws -> OCRRecognitionResult {
        try work.check()
        // Vision rejects images whose short edge collapses to two pixels.
        guard cgImage.width > 2, cgImage.height > 2 else {
            return OCRRecognitionResult(rawText: "", paragraphText: "")
        }
        let tiles = recognitionTiles(width: cgImage.width, height: cgImage.height)
        let hasHorizontalSeams = tiles.contains { $0.minX > 0 }
        let workers: Int, skipPure: Bool
        switch execution {
        case .automatic: (workers, skipPure) = (tiles.count > 1 ? workerCount(for: cgImage) : 1, true)
        case .reference: (workers, skipPure) = (1, false)
        case .workers(let count): (workers, skipPure) = (max(1, count), true)
        }

        @Sendable func recognizeTile(_ index: Int, serial: Bool, skipPure: Bool) throws -> TileResult {
            try work.check()
            return try autoreleasepool {
                let tile = tiles[index]
                let image: CGImage
                if tiles.count == 1 {
                    image = cgImage
                } else if let crop = cgImage.cropping(to: tile) {
                    image = crop
                    if skipPure, try isUniformOpaque(crop, checkpoint: work.check) { return TileResult() }
                } else {
                    throw NSError(domain: VNErrorDomain, code: VNErrorCode.invalidImage.rawValue,
                                  userInfo: [NSLocalizedDescriptionKey: L10n.tr("无法读取识别图片，请重新截图。", "Unable to read image for OCR. Please capture again.")])
                }
                return try recognizeTileImage(image, tile: tile, index: index, hasHorizontalSeams: hasHorizontalSeams,
                                              languagePreference: languagePreference, detectBarcodes: detectBarcodes,
                                              serial: serial, work: work)
            }
        }

        var issues: [OCRIssue] = []
        var parallel: [TileResult]?
        var retryFirst: Int?
        let concurrent = workers > 1 && tiles.count > 1
        if concurrent {
            let feeder = TileFeeder(count: tiles.count)
            DispatchQueue.concurrentPerform(iterations: min(workers, tiles.count)) { _ in
                while (try? work.check()) != nil, let index = feeder.take() {
                    feeder.finish(index, with: Result { try recognizeTile(index, serial: false, skipPure: skipPure) })
                }
            }
            try work.check()
            if let (index, error) = feeder.firstFailure {
                retryFirst = index
                if error is CancellationError { throw error }
                issues = OCRIssue.history(of: error)
            }
            parallel = feeder.orderedResults()
        }
        let results = try parallel ?? serialTiles(count: tiles.count, preceding: issues, retryFirst: retryFirst) {
            try recognizeTile($0, serial: true, skipPure: skipPure && $0 != retryFirst)
        }
        var lines: [RecognizedLine] = []
        var barcodes: [String] = []
        var seen = Set<String>()
        for tile in results {
            try work.check()
            issues.append(contentsOf: tile.issues)
            lines.append(contentsOf: tile.lines)
            for payload in tile.barcodes where seen.insert(payload).inserted { barcodes.append(payload) }
        }
        let segments = try tiles.count == 1 ? lines.map { try work.check(); return $0.segment }
            : mergeTileLines(lines, tiles: tiles, checkpoint: work.check)
        let raw = try OCRLinesJoiner.joinSegments(segments, checkpoint: work.check)
        let paragraphs = try OCRLinesJoiner.mergeWrappedParagraphs(raw, checkpoint: work.check)
        try work.check()
        var result = OCRRecognitionResult(rawText: raw, paragraphText: paragraphs, barcodes: barcodes)
        result.issues = issues
        return result
    }

    /// Only prove equality on an exact 8-bit sRGB crop in native-size opaque RGBA.
    /// Color conversion, straight alpha, and higher precisions are not proof.
    static func isUniformOpaque(_ image: CGImage, checkpoint: () throws -> Void) rethrows -> Bool {
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32, image.decode == nil,
              image.bitmapInfo.rawValue == CGImageAlphaInfo.premultipliedLast.rawValue,
              let space = image.colorSpace, space == CGColorSpace(name: CGColorSpace.sRGB) else { return false }
        // A short stripe can cheaply disprove equality on dense pages, but never
        // authorizes a skip. The full tile is checked at identical native precision.
        if image.height >= 64, let stripe = image.cropping(to: CGRect(x: 0, y: image.height / 2 - 8, width: image.width, height: 16)),
           try !uniformOpaquePixels(stripe, space: space, checkpoint: checkpoint) { return false }
        return try uniformOpaquePixels(image, space: space, checkpoint: checkpoint)
    }

    private static func uniformOpaquePixels(_ image: CGImage, space: CGColorSpace,
                                            checkpoint: () throws -> Void) rethrows -> Bool {
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return false }
        try checkpoint()
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let first = data.assumingMemoryBound(to: UInt32.self)
        guard data.load(fromByteOffset: 3, as: UInt8.self) == 255 else { return false }
        let pixel = first.pointee
        for x in 1..<image.width where first[x] != pixel { return false }
        let rowBytes = image.width * 4
        for y in 1..<image.height {
            if y.isMultiple(of: 32) { try checkpoint() }
            if memcmp(data, data + y * context.bytesPerRow, rowBytes) != 0 { return false }
        }
        return true
    }

    private static func recognizeTileImage(
        _ image: CGImage, tile: CGRect, index: Int, hasHorizontalSeams: Bool,
        languagePreference: String, detectBarcodes: Bool, serial: Bool, work: VisionWork
    ) throws -> TileResult {
        var result = TileResult()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        let observations: [VNRecognizedTextObservation]
        do {
            let interval = timing.beginInterval("OCR text", id: timing.makeSignpostID())
            defer { timing.endInterval("OCR text", interval) }
            observations = try performTextRecognition(languagePreference: languagePreference,
                                                      allowFallback: serial, checkpoint: work.check,
                                                      record: { result.issues.append($0) }) {
                try work.perform($0, using: handler)
            }
        }
        for observation in observations {
            try work.check()
            guard let candidate = observation.topCandidates(1).first else { continue }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let bounds = imageBox(observation.boundingBox, in: tile)
            if hasHorizontalSeams {
                result.lines.append(try line(candidate.string, bounds: bounds, confidence: candidate.confidence, tile: index) { range in
                    try work.check()
                    return (try? candidate.boundingBox(for: range)).map { imageBox($0.boundingBox, in: tile) }
                })
            } else {
                result.lines.append(RecognizedLine(text: text, bounds: bounds, confidence: candidate.confidence, tileIndex: index))
            }
        }

        if detectBarcodes { try readBarcodes(handler, tile: tile, work: work, result: &result) }
        return result
    }

    private static func readBarcodes(_ handler: VNImageRequestHandler, tile: CGRect, work: VisionWork,
                                     result: inout TileResult) throws {
        try work.check()
        let interval = timing.beginInterval("OCR barcodes", id: timing.makeSignpostID())
        defer { timing.endInterval("OCR barcodes", interval) }
        // Optional barcode failures must never trigger another pass over the text tiles.
        let barcodes = try performBarcodeRecognition(record: { result.issues.append($0) }) {
            try work.perform($0, using: handler)
        }
        try work.check()
        for item in barcodes {
            try work.check()
            if let hit = barcode(item.payloadStringValue, normalizedBox: item.boundingBox, in: tile) {
                result.barcodes.append(hit.payload)
            }
        }
    }
}
