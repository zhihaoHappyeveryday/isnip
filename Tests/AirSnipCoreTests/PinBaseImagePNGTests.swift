import CoreGraphics
import Foundation
import XCTest
import zlib
@testable import AirSnipCore

final class PinBaseImagePNGTests: XCTestCase {
    func testPNGKeepsTransparentSRGBAndDisplayP3AtBothIntegerBitDepths() throws {
        for name in [CGColorSpace.sRGB, CGColorSpace.displayP3] {
            let space = try XCTUnwrap(CGColorSpace(name: name))
            for depth in [8, 16] {
                let input = try makeImage(space: space, depth: depth)
                let png = try XCTUnwrap(PinBaseImagePNG.encode(input))
                let reference = try raster(input, space: space)
                for _ in 0..<2 {
                    let decoded = try XCTUnwrap(PinBaseImagePNG.decode(png, width: 3, height: 2))
                    XCTAssertEqual(decoded.bitsPerComponent, depth)
                    XCTAssertEqual(decoded.colorSpace?.copyICCData() as Data?, space.copyICCData() as Data?)
                    XCTAssertEqual(try raster(decoded, space: space), reference)
                }
                XCTAssertNil(PinBaseImagePNG.decode(png, width: 2, height: 3))
                XCTAssertNil(PinBaseImagePNG.decode(png.dropLast(9), width: 3, height: 2))
            }
        }
        XCTAssertNil(PinBaseImagePNG.decode(Data([0x89, 0x50, 0x4e, 0x47]), width: 3, height: 2))
    }

    func testDecodedPixelsCanOutliveTheirCompressedBacking() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let input = try makeImage(space: space, depth: 16)
        let png = try XCTUnwrap(PinBaseImagePNG.encode(input))
        var released = false
        let decoded = try autoreleasepool {
            let allocation = UnsafeMutableRawPointer.allocate(byteCount: png.count, alignment: 1)
            png.copyBytes(to: allocation.assumingMemoryBound(to: UInt8.self), count: png.count)
            let bytes = Data(bytesNoCopy: allocation, count: png.count, deallocator: .custom { buffer, _ in
                buffer.deallocate()
                released = true
            })
            return try XCTUnwrap(PinBaseImagePNG.decode(bytes, width: 3, height: 2))
        }
        XCTAssertTrue(released)
        XCTAssertEqual(try raster(decoded, space: space), try raster(input, space: space))
    }

    func testCorruptRasterWithValidChunkCRCDoesNotReplaceTheRawImage() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try makeImage(space: space, depth: 8)
        let png = try XCTUnwrap(PinBaseImagePNG.encode(image))
        let type = try XCTUnwrap(png.range(of: Data("IDAT".utf8)))
        let length = png[type.lowerBound - 4..<type.lowerBound].reduce(0) { ($0 << 8) | Int($1) }
        XCTAssertGreaterThan(length, 4)
        var corrupt = png
        corrupt[type.upperBound] ^= 0xff // Break zlib, not the PNG chunk framing.
        let chunk = corrupt[type.lowerBound..<type.upperBound + length]
        let crc = chunk.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32(chunk.count)) }
        let checksum = (0..<4).reversed().map { UInt8(truncatingIfNeeded: crc >> (8 * $0)) }
        corrupt.replaceSubrange(type.upperBound + length..<type.upperBound + length + 4, with: checksum)

        XCTAssertTrue(PinBaseImagePNG.matches(png, image: image))
        XCTAssertFalse(PinBaseImagePNG.matches(png, image: image, valid: { false }))
        XCTAssertFalse(PinBaseImagePNG.matches(corrupt, image: image))
        XCTAssertNil(PinBaseImagePNG.decode(corrupt, width: 3, height: 2))
    }

    private func makeImage(space: CGColorSpace, depth: Int) throws -> CGImage {
        let components: [UInt8] = [0, 0, 0, 0, 244, 46, 18, 127, 22, 253, 67, 255,
                                    3, 77, 240, 255, 197, 129, 68, 221, 91, 102, 19, 255]
        let bytes = depth == 8 ? components : components.flatMap { [$0, $0 ^ 0x55] }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let alpha = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
        return try XCTUnwrap(CGImage(width: 3, height: 2, bitsPerComponent: depth, bitsPerPixel: depth * 4,
                                    bytesPerRow: 3 * depth / 2, space: space,
                                    bitmapInfo: depth == 8 ? alpha : [alpha, .byteOrder16Big],
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private func raster(_ image: CGImage, space: CGColorSpace) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 3, height: 2, bitsPerComponent: image.bitsPerComponent,
                                             bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: 3, height: 2))
        let rowBytes = image.bitsPerComponent * 3 / 2
        let pixels = try XCTUnwrap(context.data)
        return Data(bytes: pixels, count: rowBytes) + Data(bytes: pixels.advanced(by: context.bytesPerRow), count: rowBytes)
    }
}
