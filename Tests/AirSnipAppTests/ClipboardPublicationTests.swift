import AppKit
import Carbon
import CoreText
import ImageIO
import zlib
import XCTest
@testable import AirSnipCore
@testable import AirSnipApp

final class ClipboardPublicationTests: XCTestCase {
    @MainActor
    func testRealHelperPublishesOnceBeforeReturning() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let image = try screenshotFixture()
        XCTAssertNotNil(PngSmartCompressor.resolveHelperBinary(named: "pngquant"))
        let raw = try ImageEncoder.encode(image, format: .png, scale: 2)
        let initial = board.changeCount
        var successes = 0
        OutputService.copyImageToClipboard(image, backingScale: 2, to: board) {
            successes += 1
        }
        XCTAssertEqual(successes, 1)
        XCTAssertEqual(board.changeCount, initial + 1)
        XCTAssertEqual(board.pasteboardItems?.count, 1)
        let png = try XCTUnwrap(board.data(forType: .png))
        print("[clipboard] Real pngquant: raw=\(raw.count), published=\(png.count), revision delta=\(board.changeCount - initial)")
        XCTAssertLessThanOrEqual(png.count, raw.count) // A slow real helper may legitimately time out.
        try assertImage(on: board, width: image.width, height: image.height)
        XCTAssertNil(board.data(forType: legacyMarker))
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(successes, 1)
        XCTAssertEqual(board.changeCount, initial + 1)
    }

    private func bitmap(width: Int, height: Int) throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    }

    private func screenshotFixture() throws -> CGImage {
        let context = try bitmap(width: 1838, height: 599)
        context.setFillColor(CGColor(gray: 0.96, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1838, height: 599))
        for column in 0..<3 {
            let x = CGFloat(28 + column * 602)
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: x, y: 24, width: 576, height: 551))
            for row in 0..<12 {
                let y = CGFloat(535 - row * 43)
                context.setFillColor(CGColor(srgbRed: 0.2, green: CGFloat(3 + row % 5) / 10,
                                             blue: CGFloat(5 + column) / 10, alpha: 1))
                context.fill(CGRect(x: x + 18, y: y, width: 18 + CGFloat(row), height: 16))
                let font = CTFontCreateWithName("Helvetica" as CFString, row == 0 ? 24 : 19, nil)
                let text = NSAttributedString(string: "\(column + 1).\(row + 1)   Screenshot review / Status: Ready",
                                              attributes: [.font: font])
                context.textPosition = CGPoint(x: x + 66, y: y)
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
            }
        }
        return try XCTUnwrap(context.makeImage())
    }
}

extension ClipboardPublicationTests {
    private var legacyMarker: NSPasteboard.PasteboardType { .init("io.zzusec.airsnip.clipboard-rewrite") }

    // A 16 x 12 white RGB PNG with a Retina (5669 px/m) resolution.
    private var smallPNG: Data {
        Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAABAAAAAMCAIAAADkharWAAAACXBIWXMAABYlAAAWJQFJUiTwAAAAE0lEQVR4nGP4TyJgGNUwqgE7AAATaT3feQFNJQAAAABJRU5ErkJggg==")!
    }

    private func whiteImage(width: Int = 16, height: Int = 12) throws -> CGImage {
        let context = try bitmap(width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    @MainActor
    private func assertImage(on board: NSPasteboard, width: Int, height: Int, scale: Double = 2) throws {
        let png = try XCTUnwrap(board.data(forType: .png))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, width)
        XCTAssertEqual(image.height, height)
        let size = try XCTUnwrap(NSImage(pasteboard: board)).size
        XCTAssertEqual(size.width, Double(width) / scale, accuracy: 0.5)
        XCTAssertEqual(size.height, Double(height) / scale, accuracy: 0.5)
    }

    func testClipboardPNGValidatesAdam7AndZlibAcrossIDATChunks() throws {
        let original = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAABEAAAANCAYAAABPeYUaAAAACXBIWXMAABYlAAAWJQFJUiTwAAAAGElEQVR4nGM4rGyzhVLMMGrIqCGjhpCFAQ0rlc56SBx8AAAAAElFTkSuQmCC"))
        // 17×13 RGBA, at 144 DPI. Includes an empty IDAT after the zlib end marker.
        let cases = [
            ("Adam7", "iVBORw0KGgoAAAANSUhEUgAAABEAAAANCAYAAAE4frWMAAAACXBIWXMAABYlAAAWJQFJUiTwAAAAD0lEQVR4nGM4rGyzBYYZsHIwGTgZIbGJAAAAD0lEQVT14BSkhgDRttNG0QhRQLXd5DV8AAAAC0lEQVQAHTWEdAwA3/OVztsU+0oAAAAASURBVDWvBh4AAAAASUVORK5CYII=", true),
            ("truncated checksum", "iVBORw0KGgoAAAANSUhEUgAAABEAAAANCAYAAABPeYUaAAAACXBIWXMAABYlAAAWJQFJUiTwAAAAD0lEQVR4nGM4rGyzhVLMMGrIqCFRTEQqAAAABklEQVSjhpCFAQ2szEqBAAAAAElEQVQ1rwYeAAAAAElFTkSuQmCC", false),
            ("extra compressed bytes", "iVBORw0KGgoAAAANSUhEUgAAABEAAAANCAYAAABPeYUaAAAACXBIWXMAABYlAAAWJQFJUiTwAAAAD0lEQVR4nGM4rGyzhVLMMGrIqCFRTEQqAAAADklEQVSjhpCFAQ0rlc4AanVua9yExzgAAAAASURBVDWvBh4AAAAASUVORK5CYII=", false),
        ]
        for (name, png, complete) in cases {
            let candidate = try XCTUnwrap(Data(base64Encoded: png))
            XCTAssertEqual(PngSmartCompressor.isCompleteClipboardPNG(candidate, matching: original), complete, name)
        }
    }

    func testClipboardPNGToleratesSubpixelDensityRoundingButRejectsDPILoss() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let helper = dir.appendingPathComponent("pngquant")
        let script = """
        #!/bin/sh
        set -eu
        while [ "$1" != "--output" ]; do shift; done
        exec /bin/cp "$0.png" "$2"
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)

        let image = try whiteImage()
        func png(pixelsPerMeter: Int) throws -> Data {
            try ImageEncoder.encode(image, format: .png, scale: Double(pixelsPerMeter) * 0.0254 / 72)
        }
        let original = try png(pixelsPerMeter: 5688)
        let raw = paddedPNG(original, size: original.count + 128)
        // 5688 and 5689 straddle ImageIO's 144/145 DPI rounding boundary but differ by only 0.0254 DPI.
        for (ppm, accept) in [(5689, true), (5668, false), (2835, false)] {
            let candidate = try png(pixelsPerMeter: ppm)
            XCTAssertLessThan(candidate.count, raw.count)
            try candidate.write(to: helper.appendingPathExtension("png"))
            XCTAssertEqual(PngSmartCompressor.clipboardPNG(raw, quality: .balanced, pngquant: helper).data,
                           accept ? candidate : raw, "Candidate density: \(ppm) px/m")
        }
    }

    @MainActor
    func testEncodingFallbackAndFailedPublicationNeverRetry() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let image = try whiteImage()
        for fallback in [true, false] {
            for succeeds in [true, false] {
                OutputService.copyStringToClipboard("previous", to: board)
                let baseline = board.changeCount
                var writes = 0, callbacks = 0
                OutputService.copyImageToClipboard(image, backingScale: 2, config: nil, to: board, encodePNG: {
                    XCTAssertEqual(board.changeCount, baseline)
                    XCTAssertEqual(board.string(forType: .string), "previous")
                    if fallback { throw CocoaError(.coderInvalidValue) }
                    return try ImageEncoder.encode($0, format: .png, scale: $1)
                }, write: { target, object in
                    writes += 1
                    XCTAssertTrue(target === board)
                    if fallback {
                        XCTAssertEqual((object as? NSImage)?.size, NSSize(width: 8, height: 6))
                    } else {
                        XCTAssertTrue(object is NSPasteboardItem)
                    }
                    return succeeds && target.writeObjects([object])
                }, onPublished: {
                    callbacks += 1
                    XCTAssertNotNil(NSImage(pasteboard: board))
                })
                XCTAssertEqual(writes, 1)
                XCTAssertEqual(callbacks, succeeds ? 1 : 0)
                XCTAssertEqual(board.changeCount, baseline + 1)
                XCTAssertNil(board.data(forType: legacyMarker))
                if succeeds {
                    XCTAssertEqual(board.pasteboardItems?.count, 1)
                } else {
                    XCTAssertNil(NSImage(pasteboard: board))
                }
            }
        }
    }

    @MainActor
    func testFullSizeSuccessiveCopiesAndExternalWriter() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var baseline = board.changeCount
        for (width, height) in [(1838, 599), (2880, 1800), (1200, 6000)] {
            OutputService.copyImageToClipboard(try whiteImage(width: width, height: height), to: board)
            baseline += 1
            XCTAssertEqual(board.changeCount, baseline)
            try assertImage(on: board, width: width, height: height)
        }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(board.changeCount, baseline)
        try assertImage(on: board, width: 1200, height: 6000)
        OutputService.copyImageToClipboard(try whiteImage(), to: board)
        baseline += 1
        XCTAssertTrue(OutputService.copyStringToClipboard("external C", to: board))
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(board.changeCount, baseline + 1)
        XCTAssertEqual(board.string(forType: .string), "external C")
    }

    @MainActor
    func testIsolatedHelperMatrixAndUnreadPublicationSurvivesExit() async throws {
        let env = ProcessInfo.processInfo.environment
        let boardKey = "ISNIP_TEST_UNREAD_BOARD"
        if let name = env[boardKey], let path = env["ISNIP_HELPERS_DIR"] {
            try await checkHelperMatrix(in: URL(fileURLWithPath: path))
            let board = NSPasteboard(name: .init(name))
            OutputService.copyImageToClipboard(try whiteImage(), to: board)
            let large = NSPasteboard(name: .init(try XCTUnwrap(env["ISNIP_TEST_UNREAD_LARGE"])))
            OutputService.copyImageToClipboard(try whiteImage(width: 1200, height: 6000), to: large)
            return // No read here: first consumer arrives only after the publisher exits.
        }

        let board = NSPasteboard.withUniqueName()
        let large = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); large.releaseGlobally() }
        let largeBaseline = large.changeCount
        let baseline = board.changeCount
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        // Make a reference with the bundled binary outside the deadline. Replay it through
        // the fast helper below so a busy CI machine must still accept genuine pngquant data.
        let referenceTool = Process()
        referenceTool.executableURL = try XCTUnwrap(PngSmartCompressor.resolveHelperBinary(named: "pngquant"))
        let referenceInput = dir.appendingPathComponent("source.png")
        try ImageEncoder.encode(try whiteImage(), format: .png, scale: 2).write(to: referenceInput)
        referenceTool.arguments = ["--speed", "11", "--output", dir.appendingPathComponent("reference.png").path, "--", referenceInput.path]
        try referenceTool.run()
        referenceTool.waitUntilExit()
        XCTAssertEqual(referenceTool.terminationStatus, 0)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "AirSnipAppTests.ClipboardPublicationTests/testIsolatedHelperMatrixAndUnreadPublicationSurvivesExit",
                           Bundle(for: Self.self).bundlePath]
        child.environment = env.merging(["ISNIP_HELPERS_DIR": dir.path, boardKey: board.name.rawValue, "ISNIP_TEST_UNREAD_LARGE": large.name.rawValue]) { _, test in test }
        let finished = expectation(description: "Isolated helper matrix exited")
        child.terminationHandler = { _ in finished.fulfill() }
        try child.run()
        await fulfillment(of: [finished], timeout: 30)
        if child.isRunning {
            kill(child.processIdentifier, SIGKILL)
        }
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        XCTAssertEqual(large.changeCount, largeBaseline + 1)
        try assertImage(on: large, width: 1200, height: 6000)
        XCTAssertEqual(board.changeCount, baseline + 1)
        XCTAssertEqual(board.data(forType: .png), smallPNG)
        try assertImage(on: board, width: 16, height: 12)
    }

    @MainActor
    private func checkHelperMatrix(in dir: URL) async throws {
        let fm = FileManager.default
        let tool = dir.appendingPathComponent("pngquant")
        let oxi = dir.appendingPathComponent("oxipng")
        let output = dir.appendingPathComponent("fixture.png")
        let modeURL = dir.appendingPathComponent("mode")
        let calls = dir.appendingPathComponent("calls")
        let image = try whiteImage()
        let raw = try ImageEncoder.encode(image, format: .png, scale: 2)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        // Log actual invocations; both fake tools are visible only in this XCTest child.
        let script = #"""
        #!/bin/sh
        set -eu
        dir=$ISNIP_HELPERS_DIR
        name=$(basename "$0")
        echo "$name" >> "$dir/calls"
        printf '%s\n' "$@" > "$dir/$name.args"
        echo "$$" > "$dir/pid"
        while [ "$1" != "--output" ] && [ "$1" != "--out" ]; do shift; done
        out=$2
        echo "$out" > "$dir/output-path"
        mode=$(cat "$dir/mode")
        case "$mode" in
          no-output) exit 0 ;;
          fifo) mkfifo "$out"; exit 0 ;;
          quality) exit 99 ;;
          failure) exit 1 ;;
          early) sleep 0.32 ;;
          noisy) dd if=/dev/zero bs=65536 count=8; dd if=/dev/zero bs=65536 count=8 >&2 ;;
        esac
        cp "$dir/fixture.png" "$out"
        case "$mode" in
          late) exec sleep 3 ;;
          ignore) trap '' TERM; exec sleep 3 ;;
          wrapper) (trap '' TERM; exec sleep 5) & echo $! > "$dir/worker"; wait ;;
        esac
        """#
        func install(_ text: String, at url: URL) throws {
            try text.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        try install(script, at: tool)
        try install(script, at: oxi)
        try smallPNG.write(to: output)
        try "ok".write(to: modeURL, atomically: true, encoding: .utf8)
        var config = AirSnipConfig()
        func publish(expected: Data, label: String) {
            let baseline = board.changeCount
            var callbacks = 0
            let receipt = OutputService.copyImageToClipboard(image, backingScale: 2, config: config, to: board) {
                callbacks += 1
                XCTAssertEqual(board.data(forType: .png), expected, label)
            }
            XCTAssertEqual(receipt?.allowsAnnotationHandoff, expected == raw, label)
            XCTAssertEqual(receipt?.version.changeCount, baseline + 1, label)
            XCTAssertEqual(callbacks, 1, label)
            XCTAssertEqual(board.changeCount, baseline + 1, label)
            XCTAssertEqual(board.pasteboardItems?.count, 1, label)
            XCTAssertEqual(board.data(forType: .png), expected, label)
            XCTAssertNil(board.data(forType: legacyMarker), label)
        }

        try Data().write(to: calls)
        var fallbackCallbacks = 0
        OutputService.copyImageToClipboard(image, backingScale: 2, config: config, to: board,
            encodePNG: { _, _ in throw CocoaError(.coderInvalidValue) }, write: { $0.writeObjects([$1]) },
            onPublished: { fallbackCallbacks += 1 })
        XCTAssertEqual(fallbackCallbacks, 1)
        XCTAssertEqual(try String(contentsOf: calls), "")

        for smart in [false, true] {
            for clipboard in [false, true] {
                config.smartPngCompression = smart
                config.compressClipboardPng = clipboard
                try Data().write(to: calls)
                publish(expected: smart && clipboard ? smallPNG : raw, label: "switches \(smart)/\(clipboard)")
                XCTAssertEqual(try String(contentsOf: calls), smart && clipboard ? "pngquant\n" : "")
            }
        }
        for (preset, quality) in [(PngCompressionQualityPreset.visuallyLossless, []), (.balanced, ["--quality", "65-90"]),
                                  (.compact, ["--quality", "45-75"])] {
            try Data().write(to: calls)
            config.pngCompressionQuality = preset
            publish(expected: smallPNG, label: preset.rawValue)
            let args = try String(contentsOf: dir.appendingPathComponent("pngquant.args")).components(separatedBy: "\n")
            XCTAssertEqual(Array(args.prefix(4 + quality.count)), ["--speed", "11"] + quality + ["--force", "--output"])
            XCTAssertEqual(try String(contentsOf: calls), "pngquant\n")
            try assertImage(on: board, width: 16, height: 12)
        }
        // A valid black substitute for the white source: geometry and DPI cannot establish provenance.
        let black = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAABAAAAAMCAIAAADkharWAAAACXBIWXMAABYlAAAWJQFJUiTwAAAAD0lEQVR4nGNgGAWjgDoAAAJMAAF39xgkAAAAAElFTkSuQmCC"))
        try black.write(to: output)
        publish(expected: black, label: "same-size different pixels")
        let decoded = try XCTUnwrap(OutputService.readPinFromClipboard(from: board, excluding: nil))
        XCTAssertEqual(try XCTUnwrap(PixelBufferRGBA(cgImage: decoded.cgImage)).pixel(x: 0, y: 0).r, 0)
        let fixture = try PinAnnotationFixture { $0.smartPngCompression = true; $0.compressClipboardPng = true }
        defer { fixture.cleanUp() }
        let object = AnnotationObject(style: .init(color: .init(r: 255, g: 255, b: 255)),
                                      kind: .rect(a: ASPoint(0, 0), b: ASPoint(8, 6), cornerRadius: 0, filled: true))
        let state = PinAnnotationState(baseImage: decoded.cgImage, pixelsPerPoint: CGSize(width: 2, height: 2),
                                      document: .init(objects: [object], undoStack: [[]]))
        let session = fixture.app.makeSessionCoordinator(mode: .normalCapture)
        let copy = try XCTUnwrap(session.copyOutput)
        for accepted in [true, false] {
            try (accepted ? black : Data("invalid PNG".utf8)).write(to: output)
            copy(PinAnnotationOutput(image: image, state: state), 2)
            await fixture.pressF3()
            let pin = try XCTUnwrap(fixture.app.pinManager.windows.last)
            XCTAssertEqual(try XCTUnwrap(PixelBufferRGBA(cgImage: pin.cgImage)).pixel(x: 0, y: 0).r, accepted ? 0 : 255)
            XCTAssertEqual(pin.pinAnnotationState?.assetID, accepted ? nil : state.assetID)
            pin.closeSelf()
        }
        let reference = try Data(contentsOf: dir.appendingPathComponent("reference.png"))
        XCTAssertLessThan(reference.count, raw.count)
        try reference.write(to: output)
        publish(expected: reference, label: "real speed-11 output")
        try smallPNG.write(to: output)
        for mode in ["fifo", "no-output", "quality", "failure", "early", "noisy", "late", "ignore", "wrapper"] {
            try mode.write(to: modeURL, atomically: true, encoding: .utf8)
            let start = ContinuousClock.now
            publish(expected: ["early", "noisy"].contains(mode) ? smallPNG : raw, label: mode)
            let elapsed = start.duration(to: .now)
            if ["late", "ignore", "wrapper"].contains(mode) {
                XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(495), mode)
                XCTAssertLessThan(elapsed, .seconds(1.5), mode)
            }
            await withCheckedContinuation { done in HelperSupervisor.shared.whenClipboardIsIdle { done.resume() } }
            let pid = try XCTUnwrap(Int32(try String(contentsOf: dir.appendingPathComponent("pid")).trimmingCharacters(in: .newlines)))
            let probe = kill(pid, 0)
            let probeError = errno
            XCTAssertEqual(probe, -1, mode)
            XCTAssertEqual(probeError, ESRCH, mode)
            if mode == "wrapper" {
                let worker = try XCTUnwrap(Int32(try String(contentsOf: dir.appendingPathComponent("worker")).trimmingCharacters(in: .newlines)))
                // launchd reaps the orphan after the group is killed.
                let deadline = ContinuousClock.now + .seconds(1)
                while kill(worker, 0) == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(kill(worker, 0), -1)
            }
            let path = try String(contentsOf: dir.appendingPathComponent("output-path")).trimmingCharacters(in: .newlines)
            XCTAssertFalse(fm.fileExists(atPath: (path as NSString).deletingLastPathComponent), mode)
        }

        // Own the slot explicitly: even on a slow CI runner the previous process can already
        // have been reaped by the time the test thread is scheduled again.
        do {
            let callsBefore = try String(contentsOf: calls)
            let held = try XCTUnwrap(HelperSupervisor.shared.admit(.clipboard, deadline: .distantFuture))
            withExtendedLifetime(held) {
                publish(expected: raw, label: "busy clipboard slot")
                XCTAssertEqual(try? String(contentsOf: calls), callsBefore)
            }
        }
        try "ok".write(to: modeURL, atomically: true, encoding: .utf8)
        var badCRC = smallPNG
        badCRC[badCRC.count - 13] ^= 1
        let shortRaster = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAABAAAAAMCAIAAADkharWAAAACXBIWXMAABYlAAAWJQFJUiTwAAAADElEQVR4nGP4TyIAAJPVL9HD6TctAAAAAElFTkSuQmCC")!
        for (label, candidate) in [("equal", paddedPNG(smallPNG, size: raw.count)), ("larger", paddedPNG(smallPNG, size: raw.count + 1)),
                                   ("invalid", Data("not PNG".utf8)), ("truncated", smallPNG.dropLast(7)),
                                   ("bad CRC", badCRC), ("incomplete pixels", shortRaster), ("second IEND", smallPNG + smallPNG.suffix(12))] {
            try candidate.write(to: output)
            publish(expected: raw, label: label)
        }
        XCTAssertEqual(PngSmartCompressor.clipboardPNG(raw, quality: .balanced, pngquant: nil).data, raw)
        try install("#!/missing/isnip-test-interpreter\n", at: tool)
        publish(expected: raw, label: "launch failed")
        try install(script, at: tool)
        try smallPNG.write(to: output)
        try await checkFileSave(in: dir, image: image, raw: raw)
    }

    // Different valid bytes of exactly the requested length: add a tEXt chunk before IEND.
    private func paddedPNG(_ png: Data, size: Int) -> Data {
        var payload = Data("tEXtNote\0".utf8)
        payload.append(Data(repeating: 65, count: size - png.count - 8 - payload.count))
        let crc = payload.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count)) }
        var chunk = withUnsafeBytes(of: UInt32(payload.count - 4).bigEndian) { Data($0) }
        chunk.append(payload)
        withUnsafeBytes(of: UInt32(crc).bigEndian) { chunk.append(contentsOf: $0) }
        return png.dropLast(12) + chunk + png.suffix(12)
    }

    @MainActor
    private func checkFileSave(in dir: URL, image: CGImage, raw: Data) async throws {
        var config = AirSnipConfig()
        config.lastSaveDirectory = dir.path
        config.askBeforeSave = false
        config.lastSaveFormat = .png
        config.pngCompressionQuality = .compact
        config.compressClipboardPng = false
        let calls = dir.appendingPathComponent("calls")
        try Data().write(to: calls)
        config.smartPngCompression = false
        func save(_ optimized: OutputService.OptimizationReply? = nil) async -> OutputService.SaveOutcome? {
            let operations = SaveOperations()
            return await withCheckedContinuation { done in
                operations.save(image: image, scale: 2, config: config, forceDialog: false, choose: { _ in nil },
                                write: isolatedPNGWriter(registry: dir.appendingPathComponent("registry")), report: { _, _ in }, optimized: optimized) { result in
                    if case .saved(let saved) = result { done.resume(returning: saved) } else { done.resume(returning: nil) }
                }
            }
        }
        let original = await save()
        let plain = try XCTUnwrap(original)
        XCTAssertEqual(try Data(contentsOf: plain.url), raw)
        XCTAssertEqual(try String(contentsOf: calls), "")

        config.smartPngCompression = true
        let finished = expectation(description: "File optimization completed")
        let result = await save { _, _ in finished.fulfill() }
        let saved = try XCTUnwrap(result)
        XCTAssertNotNil(NSImage(contentsOf: saved.url))
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(try String(contentsOf: calls), "pngquant\noxipng\n")
        XCTAssertEqual(try Data(contentsOf: saved.url), smallPNG)
        XCTAssertNotNil(NSImage(contentsOf: saved.url))
        XCTAssertTrue(try String(contentsOf: dir.appendingPathComponent("pngquant.args")).hasPrefix("--speed\n1\n--quality\n45-75\n"))
        XCTAssertTrue(try String(contentsOf: dir.appendingPathComponent("oxipng.args")).hasPrefix("-o\nmax\n"))
    }
}

extension ClipboardPublicationTests {
    @MainActor
    func testLegacyIdentityRequiresMatchingBootBoardAndWrittenRevision() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let image = try whiteImage()
        OutputService.copyImageToClipboard(image, to: board)
        let originalRevision = board.changeCount
        let consumed = try XCTUnwrap(OutputService.readPinFromClipboard(from: board, excluding: nil)).copyID
        XCTAssertNil(OutputService.readPinFromClipboard(from: board, excluding: consumed))
        for mismatch in ["none", "boot", "board", "revision"] {
            let revision = board.clearContents()
            let marker: [String: Any] = [
                "bootSessionID": (mismatch == "boot" ? UUID() : consumed.bootSessionID).uuidString,
                "pasteboardName": mismatch == "board" ? "different board" : board.name.rawValue,
                "changeCount": mismatch == "revision" ? revision - 1 : revision,
                "originalChangeCount": originalRevision
            ]
            let item = NSPasteboardItem()
            XCTAssertTrue(item.setData(smallPNG, forType: .png))
            XCTAssertTrue(item.setPropertyList(marker, forType: legacyMarker))
            XCTAssertTrue(board.writeObjects([item]))
            let newPin = OutputService.readPinFromClipboard(from: board, excluding: consumed)
            XCTAssertEqual(newPin == nil, mismatch == "none", mismatch)
        }
        OutputService.copyImageToClipboard(image, to: board)
        XCTAssertNotNil(OutputService.readPinFromClipboard(from: board, excluding: consumed))
        XCTAssertNil(board.data(forType: legacyMarker))
    }
}

extension ClipboardPublicationTests {
    @MainActor
    func testQuantizationAdmissionUsesFinalPixelsBeforeResolvingHelper() throws {
        for (width, height, admitted) in [(0, 5, false), (1, -1, false), (Int.max, 2, false),
                                          (1, 5_999_999, true), (1, 6_000_000, true), (1, 6_000_001, false)] {
            XCTAssertEqual(OutputService.allowsClipboardQuantization(width: width, height: height), admitted)
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let helper = dir.appendingPathComponent("probe")
        try """
        #!/bin/sh
        echo ran >> "$0.calls"
        while [ "$1" != "--output" ]; do shift; done
        echo corrupt > "$2"
        """.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let calls = helper.appendingPathExtension("calls")
        for (width, height, eligible) in [(2880, 1800, true), (2400, 2500, true), (2401, 2500, false), (1200, 6000, false)] {
            let image = try whiteImage(width: width, height: height)
            let raw = try ImageEncoder.encode(image, format: .png, scale: 2)
            for smart in [false, true] {
                for clipboard in [false, true] {
                    var config = AirSnipConfig()
                    config.smartPngCompression = smart
                    config.compressClipboardPng = clipboard
                    var resolutions = 0, validations = 0
                    try Data().write(to: calls)
                    let before = board.changeCount
                    OutputService.copyImageToClipboard(image, backingScale: .nan, config: config, to: board,
                        encodePNG: { _, scale in XCTAssertEqual(scale, 2); return raw },
                        resolveQuantizer: { resolutions += 1; return helper },
                        validateCandidate: { candidate, original in
                            validations += 1
                            return PngSmartCompressor.isCompleteClipboardPNG(candidate, matching: original)
                        },
                        write: { $0.writeObjects([$1]) }, onPublished: nil)
                    let expected = eligible && smart && clipboard ? 1 : 0
                    XCTAssertEqual(resolutions, expected)
                    XCTAssertEqual(try String(contentsOf: calls), expected == 1 ? "ran\n" : "")
                    XCTAssertEqual(validations, expected)
                    XCTAssertEqual(board.changeCount, before + 1)
                    XCTAssertEqual(board.data(forType: .png), raw)
                }
            }
        }
    }

    @MainActor
    func testUnpreparableClipboardItemLeavesPreviousVersionAlone() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        OutputService.copyStringToClipboard("previous", to: board)
        let baseline = board.changeCount
        OutputService.copyImageToClipboard(try whiteImage(), backingScale: .infinity, config: nil, to: board,
            encodePNG: { try ImageEncoder.encode($0, format: .png, scale: $1) }, resolveQuantizer: { nil },
            prepareItem: { _, _ in false }, write: { _, _ in XCTFail("unexpected write"); return false },
            onPublished: { XCTFail("unexpected success") })
        XCTAssertEqual(board.changeCount, baseline)
        XCTAssertEqual(board.string(forType: .string), "previous")
    }
}


extension ClipboardPublicationTests {
    @MainActor
    func testPublicationAndFallbackUseSameScaleWithTransparentWideGamutPixels() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 92, height: 60, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: [0.92, 0.1, 0.5, 0.35])))
        ctx.fill(CGRect(x: 10, y: 10, width: 50, height: 30))
        let image = try XCTUnwrap(ctx.makeImage())
        var config = AirSnipConfig()
        config.smartPngCompression = false
        for (input, expected): (Double, Double) in [(1, 1), (2, 2), (1.5, 1.5), (0.25, 1), (.nan, 2), (.infinity, 2), (-.infinity, 2)] {
            OutputService.copyImageToClipboard(image, backingScale: input, config: config, to: board)
            let bytes = try XCTUnwrap(board.data(forType: .png))
            XCTAssertEqual(bytes, try ImageEncoder.encode(image, format: .png, scale: expected))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            let png = try XCTUnwrap(props[kCGImagePropertyPNGDictionary] as? [CFString: Any])
            XCTAssertEqual(png[kCGImagePropertyPNGXPixelsPerMeter] as? Int, Int((72 * expected / 0.0254).rounded()))
            XCTAssertEqual(props[kCGImagePropertyHasAlpha] as? Bool, true)
            XCTAssertEqual(CGImageSourceCreateImageAtIndex(source, 0, nil)?.colorSpace?.name, CGColorSpace.displayP3)
            OutputService.copyImageToClipboard(image, backingScale: input, config: config, to: board,
                encodePNG: { _, _ in throw CocoaError(.coderInvalidValue) },
                write: { target, object in
                    XCTAssertEqual((object as? NSImage)?.size, CGSize(width: 92 / expected, height: 60 / expected))
                    return target.writeObjects([object])
                }, onPublished: nil)
        }
    }
}

extension ClipboardPublicationTests {
    @MainActor
    func testDeferredPNGIsOneVersionEvenOnImmediateReadAndQuit() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let image = try screenshotFixture()
        let clipboard = DeferredClipboard()
        let before = board.changeCount
        let publication = try XCTUnwrap(clipboard.publish(.init(image, scale: 1.625), to: board, config: .init(), mode: .promised))
        XCTAssertEqual(publication.version.changeCount, before + 1)
        XCTAssertTrue(clipboard.borrow(from: board)?.source.loadImage() === image)
        let ready = expectation(description: "System requested the promised item")
        clipboard.fulfillBeforeQuit { success in XCTAssertTrue(success); ready.fulfill() }
        await fulfillment(of: [ready], timeout: 5)
        let png = try XCTUnwrap(board.data(forType: .png))
        XCTAssertEqual(board.data(forType: .png), png)
        XCTAssertEqual(board.changeCount, before + 1)
        XCTAssertEqual(board.pasteboardItems?.map(\.types), [[.png]])
        let decoded = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(decoded, 0, nil).flatMap(PixelBufferRGBA.init(cgImage:)), PixelBufferRGBA(cgImage: image))
        XCTAssertEqual(PNGGeometry(source: decoded)?.dpiX ?? 0, 117, accuracy: 0.02)
    }
}

extension ClipboardPublicationTests {
    @MainActor
    func testPromisedPNGSurvivesProducerQuitBeforeIndependentFirstPaste() async throws {
        let env = ProcessInfo.processInfo.environment
        let key = "ISNIP_3C_QUIT_BOARD"
        let image = try screenshotFixture()
        if let name = env[key] {
            let application = NSApplication.shared
            let board = NSPasteboard(name: .init(name))
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let app = AirSnipAppController(configURL: root.appendingPathComponent("config.json"), pinPasteboard: board)
            let delegate = AirSnipAppDelegate(controller: app)
            let quit = expectation(description: "One safe quit reply")
            var replies = 0
            delegate.quitReply = { _, success in
                replies += 1
                XCTAssertTrue(success)
                quit.fulfill()
            }
            let before = board.changeCount
            app.clipboardDeliveryMode = .promised
            let session = app.makeSessionCoordinator(mode: .normalCapture)
            try XCTUnwrap(session.copyOutput)(PinAnnotationOutput(image: image, state: nil), 1.625)
            XCTAssertNotNil(app.deferredClipboard.borrow(from: board))
            let started = DispatchTime.now().uptimeNanoseconds
            XCTAssertEqual(delegate.applicationShouldTerminate(application), .terminateLater)
            XCTAssertEqual(delegate.applicationShouldTerminate(application), .terminateLater)
            await fulfillment(of: [quit], timeout: 12)
            XCTAssertEqual(replies, 1)
            XCTAssertEqual(board.changeCount, before + 1)
            print("[3C-02] producer quit reply ms=\(Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6)")
            return
        }

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let before = board.changeCount
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "AirSnipAppTests.ClipboardPublicationTests/testPromisedPNGSurvivesProducerQuitBeforeIndependentFirstPaste",
                           Bundle(for: Self.self).bundlePath]
        child.environment = env.merging([key: board.name.rawValue]) { _, new in new }
        let exited = expectation(description: "Producer process exited")
        child.terminationHandler = { _ in exited.fulfill() }
        try child.run()
        await fulfillment(of: [exited], timeout: 20)
        if child.isRunning { kill(child.processIdentifier, SIGKILL) }
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        XCTAssertEqual(board.changeCount, before + 1)
        let data = try XCTUnwrap(board.data(forType: .png))
        let png = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(PNGGeometry(source: png)?.dpiX ?? 0, 117, accuracy: 0.02)
        XCTAssertTrue(CGImageSourceCreateImageAtIndex(png, 0, nil).flatMap(PixelBufferRGBA.init(cgImage:)) == PixelBufferRGBA(cgImage: image))
        XCTAssertEqual(board.changeCount, before + 1)
    }

    @MainActor
    func testNewPreparationMayFailWithoutCancellingTheOldPromise() async throws {
        let board = NSPasteboard.withUniqueName()
        let other = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); other.releaseGlobally() }
        let image = try whiteImage()
        let clipboard = DeferredClipboard()
        let config = AirSnipConfig()
        let first = try XCTUnwrap(clipboard.publish(.init(image, scale: 2), to: board, config: config, mode: .promised))
        XCTAssertNil(clipboard.publish(.init(image, scale: .greatestFiniteMagnitude), to: board, config: config, mode: .promised))
        XCTAssertNil(clipboard.borrow(from: board))
        XCTAssertEqual(board.changeCount, first.version.changeCount)
        try assertImage(on: board, width: image.width, height: image.height)

        let later = try XCTUnwrap(clipboard.publish(.init(image, scale: 2), to: other, config: config, mode: .promised))
        XCTAssertNil(clipboard.borrow(from: board))
        XCTAssertEqual(clipboard.borrow(from: other)?.receipt.version, later.version)
        let external = NSPasteboard(name: other.name)
        external.clearContents()
        external.setString("external", forType: .string)
        let ready = expectation(description: "Not indebted to the external version")
        clipboard.fulfillBeforeQuit { success in XCTAssertTrue(success); ready.fulfill() }
        await fulfillment(of: [ready], timeout: 5)
        XCTAssertEqual(other.string(forType: .string), "external")
    }

    @MainActor
    func testColdClipboardRetainsNativeP3SixteenBitAlphaAndRewritesOnlyDeliveryDensity() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let icc = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let context = try XCTUnwrap(CGContext(data: nil, width: 91, height: 59, bitsPerComponent: 16, bytesPerRow: 0,
            space: icc, bitmapInfo: CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(try XCTUnwrap(CGColor(colorSpace: icc, components: [0.82349, 0.11915, 0.52103, 0.56849])))
        context.fill(CGRect(x: 4, y: 7, width: 87, height: 52))
        let image = try XCTUnwrap(context.makeImage())
        let clipboard = DeferredClipboard()
        let owner = try ResourceWorkspace(root: FileManager.default.temporaryDirectory, prefix: "isnip-3c-p3-test-")
        let original = owner.url.appendingPathComponent("native.png")
        try ImageEncoder.writeOriginalPNG(image, scale: 1.25, to: original)
        let cold = try XCTUnwrap(DeferredClipboard.Source(validatingPNG: original, ownedBy: owner, scale: 1.625))
        let reference = try XCTUnwrap(cold.loadImage())
        let before = try Data(contentsOf: original)
        var config = AirSnipConfig()
        config.smartPngCompression = true
        for source in [cold, .init(image, scale: 1.625)] {
            for high in [false, true] {
                config.compressClipboardPng = high
                XCTAssertNotNil(clipboard.publish(source, to: board, config: config, mode: .prepared))
                let png = try XCTUnwrap(board.data(forType: .png))
                let reader = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
                let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(reader, 0, nil))
                XCTAssertEqual(decoded.bitsPerComponent, 16)
                XCTAssertEqual(decoded.alphaInfo, reference.alphaInfo)
                XCTAssertEqual(decoded.colorSpace?.copyICCData() as Data?, reference.colorSpace?.copyICCData() as Data?)
                XCTAssertEqual(decoded.dataProvider?.data as Data?, reference.dataProvider?.data as Data?)
                XCTAssertEqual(PNGGeometry(source: reader)?.dpiX ?? 0, 117, accuracy: 0.02)
                let idat = try XCTUnwrap(png.range(of: Data("IDAT".utf8)))
                XCTAssertEqual(png[idat.upperBound + 1] >> 6, high ? 2 : 0)
            }
        }
        XCTAssertEqual(try Data(contentsOf: original), before)
        XCTAssertEqual(PNGGeometry(original)?.dpiX ?? 0, 90, accuracy: 0.02)
    }
}

extension ClipboardPublicationTests {
    @MainActor
    func testBenchmarkDeferredAndLegacyImmediateReaders() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["ISNIP_RUN_3C_BENCH"] == "1", "Opt-in paired named-pasteboard benchmark")
        let readerKey = "ISNIP_3C_BENCH_READER"
        if let name = env[readerKey] {
            let board = NSPasteboard(name: .init(name))
            let input = FileHandle.standardInput, output = FileHandle.standardOutput
            try output.write(contentsOf: Data("READY-3C\n".utf8))
            while let signal = try input.read(upToCount: 1), !signal.isEmpty {
                let start = DispatchTime.now().uptimeNanoseconds
                let png = try XCTUnwrap(board.data(forType: .png))
                let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
                try output.write(contentsOf: Data("READ-3C \(png.count) \(ms)\n".utf8))
            }
            return
        }

        let quartzInput = env["ISNIP_3C_QUARTZ_INPUT"] == "1"
        try XCTSkipUnless(!quartzInput || CGPreflightPostEventAccess(), "Process-targeted Quartz keys are not authorized")
        let phase = Int(env["ISNIP_3C_BENCH_ORDER"] ?? "") ?? 0
        _ = NSApplication.shared
        if quartzInput { NSApp.setActivationPolicy(.accessory) }
        let screen = try XCTUnwrap(NSScreen.main)
        let scale = screen.backingScaleFactor
        let frame = screen.frame
        let backdrop = try bitmap(width: Int(frame.width * scale), height: Int(frame.height * scale))
        backdrop.draw(try screenshotFixture(), in: CGRect(x: 0, y: 0, width: backdrop.width, height: backdrop.height))
        let snapshot = CapturedScreenSnapshot(screen: screen, frameInGlobalAppKit: frame,
            frameTopDown: .init(x: 0, y: 0, width: frame.width, height: frame.height), cgImage: try XCTUnwrap(backdrop.makeImage()),
            backingScale: scale, windowsLocalTopDown: [])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("config.json")
        var config = AirSnipConfig()
        config.language = .en
        config.windowSnap = false
        config.showCompletionToast = false
        config.pinHistoryLimit = 0
        try config.save(to: configURL)
        let app = AirSnipAppController(configURL: configURL, pinPasteboard: board)
        defer { app.settingsController = nil }

        let child = Process()
        let send = Pipe(), receive = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "AirSnipAppTests.ClipboardPublicationTests/testBenchmarkDeferredAndLegacyImmediateReaders",
                           Bundle(for: Self.self).bundlePath]
        child.environment = env.merging([readerKey: board.name.rawValue]) { _, new in new }
        child.standardInput = send
        child.standardOutput = receive
        let exited = expectation(description: "Independent reader exited")
        child.terminationHandler = { _ in exited.fulfill() }
        try child.run()
        let timeout = Task {
            try await Task.sleep(for: .seconds(180))
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
        }
        defer {
            timeout.cancel()
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
        }
        try? receive.fileHandleForWriting.close()
        var replies = receive.fileHandleForReading.bytes.lines.makeAsyncIterator()
        func nextReply(_ prefix: String) async throws -> String {
            while let line = try await replies.next() {
                if line.hasPrefix(prefix) { return line }
            }
            throw CocoaError(.fileReadUnknown)
        }
        _ = try await nextReply("READY-3C")

        let modes: [DeferredClipboard.Mode?] = [nil, .promised, .prepared]
        print("[3C-03] pid=\(getpid()) \(ProcessInfo.processInfo.operatingSystemVersionString) screen=\(backdrop.width)x\(backdrop.height) scale=\(scale) language=en input=\(quartzInput ? "Quartz-PID" : "AppKit-queue")")
        for blur in [false, true] {
            for high in [false, true] {
                app.updateConfig { $0.compressClipboardPng = high }
                for offset in modes.indices {
                    let mode = modes[(offset + phase) % modes.count]
                    let scenario = "\(blur ? "blur" : "plain")-\(high ? "high" : "fast")-\(mode?.rawValue ?? "legacy")"
                    if let only = env["ISNIP_3C_COPY_CASE"], only != scenario { continue }
                    app.clipboardDeliveryMode = mode
                    var samples: [String: [Double]] = [:]
                    var accepted = 0, missedKeys = 0
                    var pngBytes = 0, maxGap = 0.0
                    var heartbeat = DispatchTime.now().uptimeNanoseconds
                    let timer = Timer(timeInterval: 0.002, repeats: true) { _ in
                        MainActor.assumeIsolated {
                            let now = DispatchTime.now().uptimeNanoseconds
                            maxGap = max(maxGap, Double(now - heartbeat) / 1e6)
                            heartbeat = now
                        }
                    }
                    RunLoop.main.add(timer, forMode: .common)
                    defer { timer.invalidate() }
                    while accepted < 40 && missedKeys < 5 {
                        let before = board.changeCount
                        guard let copy = try autoreleasepool(invoking: {
                            try copyWithKey(app, snapshot: snapshot, blur: blur, quartzInput: quartzInput) {
                                heartbeat = DispatchTime.now().uptimeNanoseconds
                            }
                        }) else {
                            missedKeys += 1
                            continue
                        }
                        try send.fileHandleForWriting.write(contentsOf: Data([1]))
                        let reply = try await nextReply("READ-3C ").split(separator: " ")
                        samples["keyToRead", default: []].append(Double(DispatchTime.now().uptimeNanoseconds - copy.start) / 1e6)
                        pngBytes = try XCTUnwrap(Int(reply[1]))
                        XCTAssertEqual(board.changeCount, before + 1)
                        samples["firstRead", default: []].append(try XCTUnwrap(Double(reply[2])))
                        for (stage, ms) in copy.steps { samples[stage, default: []].append(ms) }
                        accepted += 1
                        try await Task.sleep(for: .milliseconds(3))
                    }
                    let tag = "mode=\(mode?.rawValue ?? "legacy") high=\(high) blur=\(blur)"
                    let stats = samples.keys.sorted().map { stage in "\(stage)=\(timingPercentiles(samples[stage]!))" }
                    print("[3C-03] \(tag) n=\(accepted) missedKeys=\(missedKeys) P50/P95/max ms \(stats.joined(separator: " ")) maxMainGap=\(maxGap) PNG=\(pngBytes)")
                    XCTAssertEqual(accepted, 40, tag)
                }
            }
        }
        try send.fileHandleForWriting.close()
        await fulfillment(of: [exited], timeout: 10)
        XCTAssertEqual(child.terminationStatus, 0)
    }

    @MainActor
    private func copyWithKey(_ app: AirSnipAppController, snapshot: CapturedScreenSnapshot, blur: Bool, quartzInput: Bool,
                             beforeDispatch: () -> Void) throws -> (start: UInt64, steps: [String: Double])? {
        let session = app.makeSessionCoordinator(mode: .normalCapture)
        session.startWithSnapshots([snapshot])
        defer { if session.hasVisibleWindows { session.cancelSession() } }
        let window = try XCTUnwrap(NSApp.windows.first { session.activeWindowNumbers.contains($0.windowNumber) })
        let canvas = try XCTUnwrap(window.captureCanvas)
        let selection = ASRect(x: 48, y: 48, width: 850, height: 320)
        let toolbar = try XCTUnwrap(session.renderToolbarVerificationSample(selection: selection))
        if blur {
            func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1))
            }
            let button = try XCTUnwrap(toolbar.buttons.first { $0.id == "tool.blur" }?.rect)
            let center = CGPoint(x: button.midX, y: button.midY)
            canvas.mouseDown(with: try mouse(.leftMouseDown, center))
            canvas.mouseUp(with: try mouse(.leftMouseUp, center))
            for inset: CGFloat in [20, 55] {
                let start = CGPoint(x: selection.minX + inset, y: selection.minY + inset)
                let end = CGPoint(x: selection.maxX - inset, y: selection.maxY - inset)
                canvas.mouseDown(with: try mouse(.leftMouseDown, start))
                canvas.mouseDragged(with: try mouse(.leftMouseDragged, end))
                canvas.mouseUp(with: try mouse(.leftMouseUp, end))
            }
        }
        canvas.displayPendingCanvasLayers()
        var steps: [CaptureSessionCoordinator.CopyStep: UInt64] = [:]
        session.observeCopyStep = { steps[$0] = DispatchTime.now().uptimeNanoseconds }
        let code = CGKeyCode(kVK_ANSI_C)
        let quartz = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
        quartz.flags = .maskCommand
        let tag = Int64(bitPattern: DispatchTime.now().uptimeNanoseconds)
        quartz.setIntegerValueField(.eventSourceUserData, value: tag)
        let start = DispatchTime.now().uptimeNanoseconds
        beforeDispatch()
        if quartzInput {
            let release = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false))
            release.flags = .maskCommand
            quartz.postToPid(getpid())
            release.postToPid(getpid())
        } else {
            NSApp.postEvent(try XCTUnwrap(NSEvent(cgEvent: quartz)), atStart: true)
        }
        let deadline = Date(timeIntervalSinceNow: 1)
        while let event = NSApp.nextEvent(matching: [.keyDown, .keyUp], until: deadline, inMode: .default, dequeue: true) {
            guard event.type == .keyDown, event.cgEvent?.getIntegerValueField(.eventSourceUserData) == tag else { continue }
            let dispatch = DispatchTime.now().uptimeNanoseconds
            window.sendEvent(event)
            let returned = DispatchTime.now().uptimeNanoseconds
            let prepared = try XCTUnwrap(steps[.prepared])
            let closed = try XCTUnwrap(steps[.overlayClosed])
            let published = try XCTUnwrap(steps[.publicationReturned])
            let cropped = try XCTUnwrap(steps[.cropped])
            let baked = blur ? try XCTUnwrap(steps[.baked], "Strict blur must run before publishing") : cropped
            XCTAssertEqual(session.phase, .terminated)
            return (start, [
                "key": Double(returned - start) / 1e6,
                "handler": Double(returned - dispatch) / 1e6,
                "strictBake": Double(baked - cropped) / 1e6,
                "prepare": Double(prepared - dispatch) / 1e6,
                "close": Double(closed - prepared) / 1e6,
                "publish": Double(published - closed) / 1e6,
            ])
        }
        return nil
    }

    private func timingPercentiles(_ values: [Double]) -> String {
        let sorted = values.sorted()
        let p50 = (sorted.count + 1) / 2 - 1
        let p95 = (sorted.count * 95 + 99) / 100 - 1
        return String(format: "%.3f/%.3f/%.3f", sorted[p50], sorted[p95], sorted[sorted.count - 1])
    }
}

extension ClipboardPublicationTests {
    @MainActor
    func testQuitVetoKeepsTheSamePasteboardVersionAndCanRetry() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = try ResourceWorkspace(root: FileManager.default.temporaryDirectory, prefix: "isnip-3c-retry-")
        let sourceURL = owner.url.appendingPathComponent("source.png")
        let held = owner.url.appendingPathComponent("held.png")
        let image = try whiteImage()
        try ImageEncoder.writeOriginalPNG(image, scale: 2, to: sourceURL)
        let source = try XCTUnwrap(DeferredClipboard.Source(validatingPNG: sourceURL, ownedBy: owner, scale: 2))
        let app = AirSnipAppController(configURL: owner.url.appendingPathComponent("config.json"), pinPasteboard: board)
        let delegate = AirSnipAppDelegate(controller: app)
        let before = board.changeCount
        var moveError: Error?
        XCTAssertNotNil(app.deferredClipboard.publish(source, to: board, config: .init(), mode: .promised) {
            do { try FileManager.default.moveItem(at: sourceURL, to: held) }
            catch { moveError = error }
        })
        XCTAssertNil(moveError)
        let first = expectation(description: "Vetoed quit")
        delegate.quitReply = { _, ok in XCTAssertFalse(ok); first.fulfill() }
        let nsApp = NSApplication.shared
        XCTAssertEqual(delegate.applicationShouldTerminate(nsApp), .terminateLater)
        await fulfillment(of: [first], timeout: 12)
        XCTAssertEqual(board.changeCount, before + 1)
        XCTAssertNil(app.deferredClipboard.borrow(from: board), "The old F3 slot must not return after a veto")

        try FileManager.default.moveItem(at: held, to: sourceURL)
        let second = expectation(description: "Quit after retry")
        delegate.quitReply = { _, ok in XCTAssertTrue(ok); second.fulfill() }
        XCTAssertEqual(delegate.applicationShouldTerminate(nsApp), .terminateLater)
        await fulfillment(of: [second], timeout: 12)
        XCTAssertEqual(board.changeCount, before + 1)
        try assertImage(on: board, width: image.width, height: image.height)
    }
}
