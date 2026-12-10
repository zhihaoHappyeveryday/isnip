import CoreGraphics
import CoreText
import Darwin
import Foundation
import ImageIO
import XCTest
@testable import AirSnipCore

final class BaselineBenchmarkTests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ISNIP_RUN_BASELINE_BENCH"] == "1",
                          "Set ISNIP_RUN_BASELINE_BENCH=1 to run the synthetic baselines")
    }

    func testA1CanvasRedraw() throws {
        let bounds = CGRect(x: 0, y: 0, width: 5120, height: 2880)
        let selection = ASRect(x: 0, y: 0, width: 5120, height: 2880)
        let background = try fixtureImage(width: 5120, height: 2880)
        let canvas = try bitmap(width: 5120, height: 2880)
        let style = AnnotationStyle(color: RGBAColor(r: 205, g: 35, b: 85, a: 220), lineWidth: 4)
        let objects = (0..<24).map { index in
            let start = ASPoint(105 + Double(index % 6) * 760, 110 + Double(index / 6) * 605)
            return AnnotationObject(style: style, kind: .rect(a: start, b: ASPoint(start.x + 140, start.y + 110),
                                                              cornerRadius: 10, filled: index.isMultiple(of: 3)))
        }
        // The scene stays the same; only the clip changes, as it would for a dirty AppKit backing.
        let regions = [bounds, CGRect(x: 96, y: 96, width: 200, height: 200),
                       CGRect(x: 96, y: 96, width: 266, height: 357)]
        var samples = regions.map { _ in [UInt64]() }
        for round in 0..<43 {
            for slot in regions.indices {
                let index = (round + slot) % regions.count
                let (_, elapsed) = timed {
                    canvas.saveGState()
                    canvas.clip(to: regions[index])
                    canvas.draw(background, in: bounds)
                    canvas.setFillColor(gray: 0, alpha: 0.45)
                    canvas.fill(bounds)
                    AnnotationRenderer.drawAnnotations(in: canvas, objects: objects, source: nil,
                                                       rawOrigin: ASPoint(0, 0), pixelScale: 1, clipBounds: selection)
                    canvas.restoreGState()
                    canvas.flush()
                }
                if round >= 3 { samples[index].append(elapsed) }
            }
        }
        for (index, region) in regions.enumerated() {
            let area = Int(region.width * region.height)
            try report("A1", ["width": Int(region.width), "height": Int(region.height), "pixels": area,
                              "full_area_ratio": bounds.width * bounds.height / Double(area),
                              "full_mean_time_ratio": Double(samples[0].reduce(0, +)) / Double(samples[index].reduce(0, +)),
                              "draw": timings(samples[index])])
        }
    }

    func testA2PinResidency() throws {
        let temporaryRoot = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
        let directory = temporaryRoot.appendingPathComponent("isnip-pin-baseline-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }

        let width = 3840, height = 2160, count = 20
        let files = (0..<count).map { directory.appendingPathComponent("pin-\($0).png") }
        let before = try footprint()
        let (decoded, diskBytes) = try autoreleasepool {
            let images = try files.indices.map { index in
                try autoreleasepool { try residentImage(fixtureImage(width: width, height: height, seed: index)) }
            }
            let decoded = try footprint()
            var diskBytes = 0
            for (image, file) in zip(images, files) {
                try autoreleasepool { try ImageEncoder.writeOriginalPNG(image, scale: 2, to: file) }
                diskBytes += try XCTUnwrap(file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            }
            return (decoded, diskBytes)
        }
        let released = try footprint()

        let (restored, elapsed) = try timed {
            try autoreleasepool {
                let source = try XCTUnwrap(CGImageSourceCreateWithURL(files[0] as CFURL, nil))
                let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0,
                    [kCGImageSourceShouldCacheImmediately: true] as CFDictionary))
                return try residentImage(image)
            }
        }
        let afterRestore = try withExtendedLifetime(restored) { try footprint() }
        XCTAssertEqual(restored.width, width)
        XCTAssertEqual(restored.height, height)
        try report("A2", ["width": width, "height": height, "count": count, "png_disk_bytes": diskBytes,
                          "raster_bytes": width * height * 4 * count,
                          "before_bytes": before.current, "decoded_bytes": decoded.current,
                          "disk_only_bytes": released.current, "one_restored_bytes": afterRestore.current,
                          "restore_ms": milliseconds(elapsed)])
    }

    func testA3LongshotStitchAndExport() throws {
        let width = 1200, frameHeight = 1000, outputHeight = 15_000, step = 500
        let selection = PixelRect(x: 0, y: 0, width: width, height: frameHeight)
        let measurement = LongshotScrollMeasurement(offset: step, viewportRows: 0..<frameHeight)
        let before = try footprint()
        var canvas = LongshotCanvas(width: width, frameHeight: frameHeight)
        var samples: [UInt64] = []
        let wallStart = DispatchTime.now().uptimeNanoseconds
        let initial = scrollFrame(width: width, height: frameHeight, top: 0)
        let (_, seedTime) = timed { canvas.seed(initial, context: .init(image: initial, selection: selection)) }
        var sampledPeak = try footprint().current
        for top in stride(from: step, through: outputHeight - frameHeight, by: step) {
            let frame = scrollFrame(width: width, height: frameHeight, top: top)
            let (result, elapsed) = timed {
                let next = canvas.matchSnapshot()
                let result = next.push(frame, context: .init(image: frame, selection: selection),
                                       downwardOnly: true, measurement: measurement)
                canvas = next
                return result
            }
            XCTAssertEqual(result, .appended(offset: step, rows: step), "scroll top \(top)")
            samples.append(elapsed)
            sampledPeak = max(sampledPeak, try footprint().current)
        }
        let wallTime = DispatchTime.now().uptimeNanoseconds - wallStart
        XCTAssertEqual(canvas.totalHeight, outputHeight)
        let preExport = try footprint()
        let (image, exportTime) = try timed {
            let output = try XCTUnwrap(canvas.makeOutput())
            return try XCTUnwrap(output.makeCGImage())
        }
        let postExport = try withExtendedLifetime((canvas, image)) { try footprint() }
        let exportPeakDelta = postExport.peak - preExport.peak
        XCTAssertEqual(image.width, width)
        XCTAssertEqual(image.height, outputHeight)
        XCTAssertLessThan(exportPeakDelta, 1_048_576)
        XCTAssertLessThan(exportTime, 1_000_000)
        let stepTime = samples.reduce(0, +)
        try report("A3", ["width": width, "viewport_height": frameHeight, "output_height": outputHeight,
                          "step_rows": step, "before_bytes": before.current, "sampled_stitch_peak_bytes": sampledPeak,
                          "pre_export_bytes": preExport.current, "pre_export_process_peak_bytes": preExport.peak,
                          "post_export_bytes": postExport.current, "post_export_process_peak_bytes": postExport.peak,
                          "export_peak_delta_bytes": exportPeakDelta, "export_ms": milliseconds(exportTime),
                          "seed_ms": milliseconds(seedTime), "stitch_ms": milliseconds(seedTime + stepTime),
                          "steps_ms": milliseconds(stepTime), "wall_ms": milliseconds(wallTime), "step": timings(samples)])

        let png = FileManager.default.temporaryDirectory.appendingPathComponent("isnip-a3-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: png) }
        XCTAssertTrue(FileManager.default.createFile(atPath: png.path, contents: nil))
        let nativePNG = ProcessInfo.processInfo.environment["ISNIP_A3_NATIVE_PNG"] == "1"
        let beforePNG = try footprint()
        let (_, pngTime) = try timed {
            try autoreleasepool {
                if nativePNG { try ImageEncoder.writeOriginalPNG(image, scale: 2, to: png) }
                else { try LongshotOutput.writePNG(image, scale: 2, to: png) }
            }
        }
        let afterPNG = try footprint()
        let pngPeakAboveStart = afterPNG.peak - Int64(beforePNG.current)
        if !nativePNG {
            XCTAssertLessThanOrEqual(pngPeakAboveStart, 3 * 1_048_576)
        }
        // Verify the whole image after sampling the writer's peak, not during it.
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(png as CFURL, nil))
        let geometry = try XCTUnwrap(PNGGeometry(source: source))
        XCTAssertEqual(geometry.width, width)
        XCTAssertEqual(geometry.height, outputHeight)
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let header = try XCTUnwrap(properties[kCGImagePropertyPNGDictionary] as? [CFString: Any])
        XCTAssertEqual(header[kCGImagePropertyPNGXPixelsPerMeter] as? Int, 5669)
        XCTAssertEqual(header[kCGImagePropertyPNGYPixelsPerMeter] as? Int, 5669)
        let decoded = ImagePixelSource(try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil)))
        for top in stride(from: 0, to: outputHeight, by: frameHeight) {
            try autoreleasepool {
                let band = try XCTUnwrap(decoded.pixels(in: .init(x: 0, y: top, width: width, height: frameHeight)))
                XCTAssertTrue(band == scrollFrame(width: width, height: frameHeight, top: top), "PNG rows at \(top)")
            }
        }
        try report(nativePNG ? "A3-PNG-ImageIO" : "A3-PNG",
                   ["before_bytes": beforePNG.current, "before_process_peak_bytes": beforePNG.peak,
                    "after_bytes": afterPNG.current, "after_process_peak_bytes": afterPNG.peak,
                    "peak_above_start_bytes": pngPeakAboveStart, "write_ms": milliseconds(pngTime),
                    "file_bytes": try XCTUnwrap(png.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                    "validated_pixels": width * outputHeight, "pixels_per_meter": 5669])
    }

    func testA4ImageEncoding() throws {
        for (width, height) in [(2880, 1800), (1200, 6000)] {
            let image = try fixtureImage(width: width, height: height)
            for format: ExportImageFormat in [.png, .webp, .jpeg] {
                var samples: [UInt64] = []
                var bytes = 0
                for iteration in 0..<8 {
                    try autoreleasepool {
                        let (data, elapsed) = try timed { try ImageEncoder.encode(image, format: format, scale: 2) }
                        bytes = data.count
                        if iteration > 0 { samples.append(elapsed) }
                        if iteration == 0 {
                            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
                            let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
                            XCTAssertEqual(decoded.width, width)
                            XCTAssertEqual(decoded.height, height)
                        }
                    }
                }
                try report("A4-encode", ["width": width, "height": height, "format": format.rawValue,
                                         "encoded_bytes": bytes, "encode": timings(samples)])
            }
        }
    }

    func testA4OCR() async throws {
        let width = 1200, height = 450
        let context = try bitmap(width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Helvetica" as CFString, 48, nil)
        let attributes = [NSAttributedString.Key(kCTFontAttributeName as String): font]
        for (index, text) in ["iSnip Baseline Benchmark", "Sample text for offline recognition", "Pixel accuracy 5120 x 2880"].enumerated() {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            context.textPosition = CGPoint(x: 55, y: 330 - index * 100)
            CTLineDraw(line, context)
        }
        let image = try XCTUnwrap(context.makeImage())
        var samples: [UInt64] = []
        for _ in 0..<6 {
            let start = DispatchTime.now().uptimeNanoseconds
            let result = try await LocalVisionOCR.recognizeInBackground(cgImage: image, languagePreference: "en",
                                                                        detectBarcodes: false)
            samples.append(DispatchTime.now().uptimeNanoseconds - start)
            XCTAssertTrue(result.rawText.lowercased().contains("baseline benchmark"), result.rawText)
        }
        try report("A4-OCR", ["width": width, "height": height, "first_request_ms": milliseconds(samples[0]),
                              "warm": timings(Array(samples.dropFirst()))])
    }

    private func bitmap(width: Int, height: Int, data: UnsafeMutableRawPointer? = nil) throws -> CGContext {
        try XCTUnwrap(CGContext(data: data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    private func residentImage(_ image: CGImage) throws -> CGImage {
        let width = image.width, height = image.height
        let bytes = width * height * 4
        // Own populated pages so neither Quartz lazy images nor malloc's retained pages define the result.
        guard let memory = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              memory != MAP_FAILED else { throw POSIXError(.init(rawValue: errno) ?? .ENOMEM) }
        guard let provider = CGDataProvider(dataInfo: nil, data: memory, size: bytes, releaseData: { _, data, size in
            _ = munmap(UnsafeMutableRawPointer(mutating: data), size)
        }) else {
            munmap(memory, bytes)
            throw CocoaError(.fileReadUnknown)
        }
        let context = try bitmap(width: width, height: height, data: memory)
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.flush()
        return try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                    bytesPerRow: width * 4, space: XCTUnwrap(context.colorSpace),
                                    bitmapInfo: context.bitmapInfo, provider: provider, decode: nil,
                                    shouldInterpolate: true, intent: .defaultIntent))
    }

    private func fixtureImage(width: Int, height: Int, seed: Int = 0) throws -> CGImage {
        let context = try bitmap(width: width, height: height)
        context.setFillColor(red: 0.88, green: 0.91, blue: 0.95, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for y in stride(from: 20, to: height, by: 44) {
            let shade = CGFloat((y / 44 + seed) % 19) / 24
            for (index, x) in stride(from: 18, to: width, by: 154).enumerated() {
                context.setFillColor(red: shade, green: CGFloat(index % 7) / 8, blue: 0.46, alpha: 1)
                context.fill(CGRect(x: x, y: y, width: 40 + (index * 9 + y + seed) % 105, height: 12))
            }
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func scrollFrame(width: Int, height: Int, top: Int) -> PixelBufferRGBA {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { buffer in
            let pixels = buffer.bindMemory(to: UInt32.self)
            for row in 0..<height {
                // An absolute-row pattern keeps overlapping pixels identical without retaining a full source image.
                var color = UInt32(row + top + 1) &* 0x9E37_79B9
                for x in stride(from: 0, to: width, by: 40) {
                    color = (color ^ (color >> 15)) &* 0x85EB_CA6B
                    let value = (0xFF00_0000 | (color & 0x00FF_FFFF)).littleEndian
                    for column in x..<min(width, x + 40) { pixels[row * width + column] = value }
                }
            }
        }
        return PixelBufferRGBA(width: width, height: height, rgba: bytes)
    }

    private func footprint() throws -> (current: UInt64, peak: Int64) {
        var info = task_vm_info_data_t()
        let capacity = MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { throw NSError(domain: NSMachErrorDomain, code: Int(status)) }
        return (info.phys_footprint, info.ledger_phys_footprint_peak)
    }

    private func timed<Value>(_ operation: () throws -> Value) rethrows -> (Value, UInt64) {
        let start = DispatchTime.now().uptimeNanoseconds
        let value = try operation()
        return (value, DispatchTime.now().uptimeNanoseconds - start)
    }

    private func milliseconds(_ nanoseconds: UInt64) -> Double { Double(nanoseconds) / 1_000_000 }

    private func timings(_ samples: [UInt64]) -> [String: Double] {
        let sorted = samples.sorted()
        return ["n": Double(sorted.count), "mean_ms": milliseconds(sorted.reduce(0, +)) / Double(sorted.count),
                "p50_ms": milliseconds(sorted[(sorted.count - 1) / 2]),
                "p95_ms": milliseconds(sorted[(sorted.count * 95 + 99) / 100 - 1])]
    }

    private func report(_ name: String, _ fields: [String: Any]) throws {
        let json = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        print("ISNIP_BASELINE \(name) \(String(decoding: json, as: UTF8.self))")
    }
}
