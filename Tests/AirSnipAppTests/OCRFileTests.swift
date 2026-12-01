import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import AirSnipApp
import AirSnipCore

final class OCRFileTests: XCTestCase {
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
