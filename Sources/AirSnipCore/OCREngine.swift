import Foundation
import CoreGraphics
import CoreML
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

    public init(rawText: String, paragraphText: String, barcodes: [String] = []) {
        self.rawText = rawText
        self.paragraphText = paragraphText
        self.barcodes = barcodes
    }

    public var isEmpty: Bool {
        rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && barcodes.isEmpty
    }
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

public enum LocalVisionOCR {
    private static let timing = OSSignposter(subsystem: "io.zzusec.airsnip", category: "OCR")

    private final class VisionWork: @unchecked Sendable {
        private let lock = NSLock()
        private var activeRequest: VNRequest?

        func perform(_ request: VNRequest, using handler: VNImageRequestHandler) throws {
            lock.withLock { activeRequest = request }
            defer { lock.withLock { activeRequest = nil } }
            try Task.checkCancellation()
            do {
                try handler.perform([request])
            } catch {
                try Task.checkCancellation()
                throw error
            }
            try Task.checkCancellation()
        }

        func cancel() {
            let request = lock.withLock { activeRequest }
            request?.cancel()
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

    /// Shared request configuration so the real OCR path and the warm-up path load the exact same Vision models.
    static func configure(_ request: VNRecognizeTextRequest, languagePreference: String) {
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true

        // `automaticallyDetectsLanguage = true` makes Vision compile a model set per candidate language on the
        // first run of every new binary (measured ~52 s vs ~14 s with a fixed list), so "auto" uses a fixed,
        // priority-ordered list instead. zh-Hans first covers Simplified/Traditional Chinese, Japanese and English;
        // Korean text needs the explicit 한국어 option (a Hangul-first list would drop Chinese lines).
        request.automaticallyDetectsLanguage = false
        if languagePreference == "auto" || languagePreference.isEmpty {
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]
        } else {
            switch languagePreference {
            case "zh-Hans":
                request.recognitionLanguages = ["zh-Hans", "en-US"]
            case "zh-Hant":
                request.recognitionLanguages = ["zh-Hant", "en-US"]
            default:
                request.recognitionLanguages = [languagePreference, "en-US"]
            }
        }
    }

    private static func pinToCPU(_ request: VNRequest) {
        guard let cpuDevice = MLComputeDevice.allComputeDevices.first(where: {
            if case .cpu = $0 { return true }
            return false
        }), let stages = try? request.supportedComputeStageDevices.keys else {
            return
        }
        for stage in stages {
            request.setComputeDevice(cpuDevice, for: stage)
        }
    }

    static func performTextRecognition(
        languagePreference: String,
        perform: (VNRecognizeTextRequest) throws -> Void
    ) throws -> [VNRecognizedTextObservation] {
        // Tier 1: Default hardware-accelerated .accurate (GPU/ANE on Apple Silicon & supported Intel/AMD GPUs)
        let primary = VNRecognizeTextRequest()
        configure(primary, languagePreference: languagePreference)
        do {
            try perform(primary)
            return primary.results ?? []
        } catch is CancellationError {
            throw CancellationError()
        } catch {}

        // Tier 2: Fresh .accurate pinned to MLCPUComputeDevice (handles unsupported Radeon/Metal shader drivers on amd64 Macs)
        try Task.checkCancellation()
        let cpuAccurate = VNRecognizeTextRequest()
        configure(cpuAccurate, languagePreference: languagePreference)
        pinToCPU(cpuAccurate)
        do {
            try perform(cpuAccurate)
            return cpuAccurate.results ?? []
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            let fastFallback = VNRecognizeTextRequest()
            fastFallback.recognitionLevel = .fast
            fastFallback.usesLanguageCorrection = true
            guard let supported = try? fastFallback.supportedRecognitionLanguages(),
                  primary.recognitionLanguages.allSatisfy({ supported.contains($0) }) else {
                throw NSError(domain: "iSnip.OCR", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: L10n.tr(
                        "高精度文字识别暂时不可用，备用识别引擎不支持当前语言。请重试；如仍失败，请重新启动 iSnip。",
                        "Accurate text recognition is unavailable, and the fallback engine does not support the selected languages. Please retry, or restart iSnip if the problem persists."
                    ),
                    NSUnderlyingErrorKey: error
                ])
            }
            fastFallback.recognitionLanguages = primary.recognitionLanguages
            pinToCPU(fastFallback)
            try perform(fastFallback)
            return fastFallback.results ?? []
        }
    }

    /// Vision loads / compiles its recognition models on the first request after boot or cache eviction,
    /// which was measured at 16–25 s. Running one tiny request in the background at launch moves that cost
    /// off the user's critical path so the first real screenshot OCR is fast.
    public static func prewarm(languagePreference: String = "auto") -> Task<Void, Never> {
        Task(priority: .utility) {
            _ = try? await runInBackground(priority: .utility) { work in
                try Task.checkCancellation()
                let interval = timing.beginInterval("OCR prewarm", id: timing.makeSignpostID())
                defer { timing.endInterval("OCR prewarm", interval) }
                guard let image = makeWarmupImage() else { return }
                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                _ = try performTextRecognition(languagePreference: languagePreference) {
                    try work.perform($0, using: handler)
                }
            }
        }
    }

    private static func makeWarmupImage() -> CGImage? {
        let width = 480, height = 96
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let attributed = NSAttributedString(
            string: "截图识字 iSnip OCR 123",
            attributes: [
                .font: CTFontCreateWithName("PingFangSC-Regular" as CFString, 40, nil),
                .foregroundColor: CGColor(gray: 0, alpha: 1)
            ]
        )
        let line = CTLineCreateWithAttributedString(attributed)
        ctx.textPosition = CGPoint(x: 16, y: 32)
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
        try recognizeDetailed(cgImage: cgImage, languagePreference: languagePreference, detectBarcodes: detectBarcodes) {
            try $1.perform([$0])
        }
    }

    public static func recognizeInBackground(
        cgImage: CGImage,
        languagePreference: String,
        detectBarcodes: Bool
    ) async throws -> OCRRecognitionResult {
        try await runInBackground(priority: .userInitiated) { work in
            let interval = timing.beginInterval("OCR recognition", id: timing.makeSignpostID())
            defer { timing.endInterval("OCR recognition", interval) }
            return try recognizeDetailed(
                cgImage: cgImage, languagePreference: languagePreference, detectBarcodes: detectBarcodes
            ) { try work.perform($0, using: $1) }
        }
    }

    private static func recognizeDetailed(
        cgImage: CGImage,
        languagePreference: String,
        detectBarcodes: Bool,
        perform: (VNRequest, VNImageRequestHandler) throws -> Void
    ) throws -> OCRRecognitionResult {
        try Task.checkCancellation()
        // There cannot be legible text or a barcode in a one-/two-pixel-wide image. Vision throws
        // VNErrorInvalidImage for these inputs; return the normal empty result instead.
        guard cgImage.width > 2, cgImage.height > 2 else {
            return OCRRecognitionResult(rawText: "", paragraphText: "")
        }

        var lines: [RecognizedLine] = []
        var detectedPayloads: [String] = []
        let tiles = recognitionTiles(width: cgImage.width, height: cgImage.height)
        let hasHorizontalSeams = tiles.contains { $0.minX > 0 }

        for (tileIndex, tile) in tiles.enumerated() {
            try Task.checkCancellation()
            // Release Vision's intermediate images after every tile, not after the entire longshot.
            try autoreleasepool {
                let image: CGImage
                if tiles.count == 1 {
                    image = cgImage
                } else if let crop = cgImage.cropping(to: tile) {
                    image = crop
                } else {
                    throw NSError(domain: VNErrorDomain, code: VNErrorCode.invalidImage.rawValue,
                                  userInfo: [NSLocalizedDescriptionKey: L10n.tr("无法读取识别图片，请重新截图。", "Unable to read image for OCR. Please capture again.")])
                }

                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                let observations: [VNRecognizedTextObservation]
                do {
                    let interval = timing.beginInterval("OCR text", id: timing.makeSignpostID())
                    defer { timing.endInterval("OCR text", interval) }
                    observations = try performTextRecognition(languagePreference: languagePreference) {
                        try perform($0, handler)
                    }
                }

                for observation in observations {
                    guard let candidate = observation.topCandidates(1).first else { continue }
                    let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    try Task.checkCancellation()
                    let bounds = imageBox(observation.boundingBox, in: tile)
                    if hasHorizontalSeams {
                        lines.append(try line(candidate.string, bounds: bounds, confidence: candidate.confidence, tile: tileIndex) { range in
                            try Task.checkCancellation()
                            return (try? candidate.boundingBox(for: range)).map { imageBox($0.boundingBox, in: tile) }
                        })
                    } else {
                        lines.append(RecognizedLine(text: text, bounds: bounds, confidence: candidate.confidence, tileIndex: tileIndex))
                    }
                }

                if detectBarcodes {
                    try Task.checkCancellation()
                    let interval = timing.beginInterval("OCR barcodes", id: timing.makeSignpostID())
                    defer { timing.endInterval("OCR barcodes", interval) }
                    // Barcode detection is optional: a failure must not discard successfully recognized text.
                    let barcodeRequest = VNDetectBarcodesRequest()
                    let barcodes: [VNBarcodeObservation]
                    do {
                        try perform(barcodeRequest, handler)
                        barcodes = barcodeRequest.results ?? []
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        try Task.checkCancellation()
                        let cpuBarcodeRequest = VNDetectBarcodesRequest()
                        pinToCPU(cpuBarcodeRequest)
                        _ = try? perform(cpuBarcodeRequest, handler)
                        try Task.checkCancellation()
                        barcodes = cpuBarcodeRequest.results ?? []
                    }
                    for item in barcodes {
                        try Task.checkCancellation()
                        if let hit = barcode(item.payloadStringValue, normalizedBox: item.boundingBox, in: tile),
                           !detectedPayloads.contains(hit.payload) {
                            detectedPayloads.append(hit.payload)
                        }
                    }
                }
            }
        }

        try Task.checkCancellation()
        let segments = try tiles.count == 1 ? lines.map { try Task.checkCancellation(); return $0.segment } : mergeTileLines(lines, tiles: tiles)
        let rawText = try OCRLinesJoiner.joinSegments(segments, checkpoint: Task.checkCancellation)
        let paragraphText = try OCRLinesJoiner.mergeWrappedParagraphs(rawText, checkpoint: Task.checkCancellation)
        return OCRRecognitionResult(
            rawText: rawText,
            paragraphText: paragraphText,
            barcodes: detectedPayloads
        )
    }
}
