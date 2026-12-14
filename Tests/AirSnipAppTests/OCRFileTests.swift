import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import AirSnipApp
import AirSnipCore

final class OCRFileTests: XCTestCase {
    @MainActor
    func testReplacingSelectedFileBeforeDecodeAndRetryCannotChangeTheAuthorizedImage() async throws {
        _ = NSApplication.shared
        let url = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        func write(_ width: Int) throws {
            let image = PixelBufferRGBA(width: width, height: 10, rgba: Array(repeating: 255, count: width * 40))
            let file = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(file, try XCTUnwrap(image.makeCGImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(file))
        }
        var widths: [Int] = []
        let manager = OCRBubbleManager(recognizeImage: { image, _, _ in
            widths.append(image.width)
            return .init(rawText: "original", paragraphText: "original")
        }, writeText: { _ in XCTFail(); return false })
        defer { manager.dismiss() }
        var config = AirSnipConfig()
        config.ocr.autoCopy = false
        try write(29)
        let replacement = try Data(contentsOf: url)
        for inPlace in [false, true] {
            widths.removeAll()
            try write(13)
            manager.recognizeFile(url, config: config)
            if inPlace {
                let writer = try FileHandle(forWritingTo: url)
                try writer.truncate(atOffset: 0)
                try writer.write(contentsOf: replacement)
                try writer.close()
            } else {
                try replacement.write(to: url, options: .atomic)
            }
            let end = ContinuousClock.now + .seconds(3)
            while widths.isEmpty, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
            manager.retryRecognition()
            try await waitForEditRecognition(manager)
            XCTAssertEqual(widths, [13, 13])
        }
    }

    func testFullResolutionOrientedPixelsBeforeRecognition() async throws {
        // Storage is the inverse EXIF transform of the same upright 3-column, 2-row image.
        let storage = [[1,2,3,4,5,6], [3,2,1,6,5,4], [6,5,4,3,2,1], [4,5,6,1,2,3],
                       [1,4,2,5,3,6], [3,6,2,5,1,4], [6,3,5,2,4,1], [4,1,5,2,6,3]]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        for orientation in 0...8 {
            let index = max(0, orientation - 1)
            let width = orientation < 5 ? 3 : 2
            let bytes = storage[index].flatMap { [UInt8($0 * 30), UInt8(0), UInt8(0), UInt8(255)] }
            let original = PixelBufferRGBA(width: width, height: 6 / width, rgba: bytes)
            let url = root.appendingPathComponent("source.tiff")
            let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, try XCTUnwrap(original.makeCGImage()),
                (orientation == 0 ? [:] : [kCGImagePropertyOrientation: orientation]) as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            let permitRead = DispatchSemaphore(value: 0)
            let upright = try await OCRFileImage.load(url) {
                XCTAssertFalse(Thread.isMainThread)
                // A main-queue event must run while the decoder is parked, not after it returns.
                DispatchQueue.main.async { permitRead.signal() }
                XCTAssertEqual(permitRead.wait(timeout: .now() + 3), .success)
            }
            let pixels = try XCTUnwrap(PixelBufferRGBA(cgImage: upright))
            XCTAssertEqual(pixels.width, 3)
            XCTAssertEqual(pixels.height, 2)
            XCTAssertEqual(stride(from: 0, to: pixels.rgba.count, by: 4).map { pixels.rgba[$0] }, [30,60,90,120,150,180], "EXIF \(orientation)")
        }
    }
}
