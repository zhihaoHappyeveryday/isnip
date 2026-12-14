import AirSnipCore
import CoreGraphics
import Foundation
import Vision

enum OCRWorkerError: String, Error, Equatable {
    case invalidFrame, limit, transport, exit, recognition, outOfSpace, timeout
}

/// V1: big-endian UInt32 lengths, a JSON header, then tightly packed upright sRGB pixels.
/// One 16 KiB header, 512 KiB stripes, 100k per edge and 2 GiB total. The receiver owns one raster.
/// One 12 MiB response including 1 KiB metadata, two 4 MiB strings and up to 4096 codes of 16 KiB.
/// The parent shares a 64 KiB drain buffer between stdout and discarded stderr.
enum OCRWire {
    static let version = 1
    static let headerLimit = 16 * 1024
    static let chunkLimit = 512 * 1024
    static let imageLimit = 2 * 1024 * 1024 * 1024
    static let maxEdge = 100_000

    struct Header: Codable {
        var version = OCRWire.version
        let id: UUID
        var language: String
        let detectBarcodes: Bool
        var revision = VNRecognizeTextRequest.defaultRevision
        var strategy = "accurate-corrected-fixed-languages-v1"
        var width, height, stride, byteCount: Int
        var format = "RGBA8"
        var alpha = "premultipliedLast"
        var orientation = 1
        var colorSpace = "sRGB"

        var profile: OCRProfile { OCRProfile(language: language, detectBarcodes: detectBarcodes) }

        init(id: UUID, profile: OCRProfile, width: Int, height: Int) throws {
            self.id = id
            self.language = profile.language
            self.detectBarcodes = profile.detectBarcodes
            self.width = width
            self.height = height
            (stride, byteCount) = try Self.layout(width: width, height: height)
            try validate()
        }

        private static func layout(width: Int, height: Int) throws -> (Int, Int) {
            // Bounding each operand first also bounds every row offset and the final addition.
            guard (1...maxEdge).contains(width), (1...maxEdge).contains(height),
                  height <= imageLimit / (width * 4) else { throw OCRWorkerError.limit }
            return (width * 4, width * 4 * height)
        }

        func validate() throws {
            guard version == OCRWire.version, OcrConfig.supportedOptions.contains(where: { $0.tag == language }),
                  revision == VNRecognizeTextRequest.defaultRevision, strategy == "accurate-corrected-fixed-languages-v1",
                  format == "RGBA8", alpha == "premultipliedLast", orientation == 1, colorSpace == "sRGB",
                  try (stride, byteCount) == Self.layout(width: width, height: height) else { throw OCRWorkerError.invalidFrame }
        }
    }

    private static let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    static func write(_ image: CGImage, id: UUID, profile: OCRProfile, send: (UnsafeRawBufferPointer) throws -> Void) throws {
        let header = try Header(id: id, profile: profile, width: image.width, height: image.height)
        let data = try JSONEncoder().encode(header)
        guard data.count <= headerLimit else { throw OCRWorkerError.limit }
        try withUnsafeBytes(of: UInt32(data.count).bigEndian, send)
        try data.withUnsafeBytes(send)

        // A crop's provider can include the rest of a screenshot. Never transmit it or row padding.
        let rows = chunkLimit / header.stride
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw OCRWorkerError.transport }
        for start in stride(from: 0, to: image.height, by: rows) {
            try autoreleasepool {
                let count = min(rows, image.height - start)
                let rect = CGRect(x: 0, y: start, width: image.width, height: count)
                guard let stripe = image.cropping(to: rect),
                      let context = CGContext(data: nil, width: image.width, height: count, bitsPerComponent: 8,
                                              bytesPerRow: header.stride, space: space, bitmapInfo: bitmap),
                      let pixels = context.data else { throw OCRWorkerError.transport }
                context.interpolationQuality = .none
                context.setBlendMode(.copy)
                context.draw(stripe, in: CGRect(origin: .zero, size: rect.size))
                let bytes = UnsafeMutableRawBufferPointer(start: pixels, count: count * header.stride)
                for offset in stride(from: 0, to: bytes.count, by: 4) where bytes[offset + 3] == 0 {
                    bytes.storeBytes(of: UInt32(0), toByteOffset: offset, as: UInt32.self)
                }
                try withExtendedLifetime(context) { try send(UnsafeRawBufferPointer(bytes)) }
            }
        }
    }

    static func read(onHeader: (Header) -> Void = { _ in }, receive: (UnsafeMutableRawBufferPointer) throws -> Int) throws -> (Header, CGImage) {
        func fill(_ bytes: UnsafeMutableRawBufferPointer) throws {
            var offset = 0
            while offset < bytes.count {
                let end = min(bytes.count, offset + chunkLimit)
                let count = try receive(UnsafeMutableRawBufferPointer(rebasing: bytes[offset..<end]))
                guard count > 0, count <= end - offset else { throw OCRWorkerError.invalidFrame }
                offset += count
            }
        }
        var size: UInt32 = 0
        try withUnsafeMutableBytes(of: &size, fill)
        let length = Int(UInt32(bigEndian: size))
        guard (1...headerLimit).contains(length) else { throw OCRWorkerError.limit }
        var data = Data(count: length)
        try data.withUnsafeMutableBytes(fill)
        let header = try JSONDecoder().decode(Header.self, from: data)
        try header.validate()
        onHeader(header)

        guard let pixels = malloc(header.byteCount) else { throw OCRWorkerError.limit }
        var transferred = false
        defer { if !transferred { free(pixels) } }
        try fill(UnsafeMutableRawBufferPointer(start: pixels, count: header.byteCount))
        var extra: UInt8 = 0
        guard try withUnsafeMutableBytes(of: &extra, receive) == 0,
              let provider = CGDataProvider(dataInfo: nil, data: pixels, size: header.byteCount,
                                            releaseData: { _, bytes, _ in free(UnsafeMutableRawPointer(mutating: bytes)) })
        else { throw OCRWorkerError.invalidFrame }
        transferred = true
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: header.width, height: header.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: header.stride, space: space, bitmapInfo: CGBitmapInfo(rawValue: bitmap),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw OCRWorkerError.invalidFrame }
        return (header, image)
    }
}

extension OCRWire {
    static let responseLimit = 12 * 1024 * 1024
    static let diagnosticLimit = 1024
    static let textLimit = 4 * 1024 * 1024
    static let barcodeLimit = 16 * 1024
    static let maxBarcodes = 4096

    enum Payload {
        case success(OCRRecognitionResult), recognitionFailed, outOfSpace, resultTooLarge, invalidInput
    }

    private struct Terminal: Codable {
        enum Status: String, Codable { case success, recognitionFailed, outOfSpace, resultTooLarge, invalidInput }
        let version: Int
        let id: UUID
        let status: Status
        let milliseconds: UInt64
        var issues: [OCRDiagnosticIssue]?
    }

    // Only the terminal metadata is JSON. The business strings have their own byte budgets.
    static func response(id: UUID, payload: Payload, milliseconds: UInt64, issues: [OCRIssue] = []) throws -> Data {
        let status: Terminal.Status
        var remaining = responseLimit - 4
        func reserve(_ value: String, limit: Int) throws {
            let count = value.utf8.count
            guard count <= limit, remaining >= 4 + count else { throw OCRWorkerError.limit }
            remaining -= 4 + count
        }
        switch payload {
        case .success(let result):
            status = .success
            guard result.barcodes.count <= maxBarcodes else { throw OCRWorkerError.limit }
            remaining -= 4
            try reserve(result.rawText, limit: textLimit)
            try reserve(result.paragraphText, limit: textLimit)
            for code in result.barcodes { try reserve(code, limit: barcodeLimit) }
        case .recognitionFailed: status = .recognitionFailed
        case .outOfSpace: status = .outOfSpace
        case .resultTooLarge: status = .resultTooLarge
        case .invalidInput: status = .invalidInput
        }
        var terminal = Terminal(version: version, id: id, status: status, milliseconds: milliseconds)
        var metadata = try JSONEncoder().encode(terminal)
        // Error history is optional. It must never crowd a successful result out of its budget.
        let budget = min(remaining, diagnosticLimit)
        for issue in issues.prefix(8) {
            terminal.issues = (terminal.issues ?? []) + [OCRDiagnosticIssue(issue)]
            let next = try JSONEncoder().encode(terminal)
            guard next.count <= budget else { break }
            metadata = next
        }
        guard metadata.count <= budget else { throw OCRWorkerError.limit }
        var data = Data()
        func appendCount(_ count: Int) {
            withUnsafeBytes(of: UInt32(count).bigEndian) { data.append(contentsOf: $0) }
        }
        func append(_ value: String) {
            appendCount(value.utf8.count)
            data.append(contentsOf: value.utf8)
        }
        appendCount(metadata.count)
        data.append(metadata)
        if case .success(let result) = payload {
            append(result.rawText)
            append(result.paragraphText)
            appendCount(result.barcodes.count)
            for code in result.barcodes { append(code) }
        }
        return data
    }

    static func deliver(_ data: Data, id: UUID, exitStatus: Int32?) throws -> OCRRecognitionResult {
        var report = OCRWorkerReport()
        return try deliver(data, id: id, exitStatus: exitStatus, report: &report)
    }

    static func deliver(_ data: Data, id: UUID, exitStatus: Int32?, report: inout OCRWorkerReport) throws -> OCRRecognitionResult {
        report.frame = data.isEmpty ? .missing : .invalid
        guard let exitStatus else { throw OCRWorkerError.exit }
        guard data.count <= responseLimit else { throw OCRWorkerError.limit }
        var remaining = data[...]
        func count(limit: Int) throws -> Int {
            guard remaining.count >= 4 else { throw OCRWorkerError.invalidFrame }
            let value = remaining.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            remaining = remaining.dropFirst(4)
            guard value <= limit else { throw OCRWorkerError.limit }
            return value
        }
        func bytes(limit: Int) throws -> Data {
            let length = try count(limit: limit)
            guard length <= remaining.count else { throw OCRWorkerError.invalidFrame }
            defer { remaining = remaining.dropFirst(length) }
            return remaining.prefix(length)
        }
        func string(limit: Int) throws -> String {
            guard let value = String(data: try bytes(limit: limit), encoding: .utf8) else { throw OCRWorkerError.invalidFrame }
            return value
        }

        let metadata = try bytes(limit: diagnosticLimit)
        // Codable alone ignores arbitrary keys. Accept only the versioned diagnostic envelope.
        guard let fields = try? JSONSerialization.jsonObject(with: metadata) as? [String: Any],
              fields.keys.allSatisfy({ ["version", "id", "status", "milliseconds", "issues"].contains($0) }),
              let terminal = try? JSONDecoder().decode(Terminal.self, from: metadata) else { throw OCRWorkerError.invalidFrame }
        guard terminal.id == id, terminal.version == version else {
            report.frame = .mismatch
            throw OCRWorkerError.invalidFrame
        }
        report.childMS = terminal.milliseconds
        report.issues = terminal.issues ?? []
        if terminal.status != .success {
            guard remaining.isEmpty, exitStatus != 0 else { throw OCRWorkerError.invalidFrame }
            report.frame = .failure
        }
        switch terminal.status {
        case .recognitionFailed: throw OCRWorkerError.recognition
        case .outOfSpace: throw OCRWorkerError.outOfSpace
        case .resultTooLarge: throw OCRWorkerError.limit
        case .invalidInput: throw OCRWorkerError.invalidFrame
        case .success:
            guard exitStatus == 0 else { throw OCRWorkerError.exit }
        }
        let raw = try string(limit: textLimit)
        let paragraph = try string(limit: textLimit)
        let codes = try (0..<count(limit: maxBarcodes)).map { _ in try string(limit: barcodeLimit) }
        guard remaining.isEmpty else { throw OCRWorkerError.invalidFrame }
        report.frame = .complete
        return OCRRecognitionResult(rawText: raw, paragraphText: paragraph, barcodes: codes)
    }
}
