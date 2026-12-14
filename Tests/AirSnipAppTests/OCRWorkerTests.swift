import AirSnipCore
import AppKit
import CoreImage
import CoreText
import XCTest
@testable import AirSnipApp

final class OCRWorkerTests: XCTestCase {
    private var executable: URL {
        Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("iSnip")
    }

    private func isolated(_ process: Process) throws -> Process {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: home) }
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home.path
        environment["CFFIXED_USER_HOME"] = home.path
        process.environment = environment
        return process
    }

    private func fixture() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1120, height: 260, bitsPerComponent: 8, bytesPerRow: 0,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1120, height: 260))
        let text = NSAttributedString(string: "截图识字 Hello 123", attributes: [
            .font: CTFontCreateWithName("PingFangSC-Regular" as CFString, 52, nil), .foregroundColor: CGColor(gray: 0, alpha: 1)
        ])
        context.textPosition = CGPoint(x: 28, y: 110)
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        let filter = try XCTUnwrap(CIFilter(name: "CIQRCodeGenerator"))
        filter.setValue(Data("synthetic".utf8), forKey: "inputMessage")
        let qr = try XCTUnwrap(filter.outputImage)
        context.interpolationQuality = .none
        context.draw(try XCTUnwrap(CIContext().createCGImage(qr, from: qr.extent)), in: CGRect(x: 840, y: 20, width: 210, height: 210))
        return try XCTUnwrap(context.makeImage())
    }

    @MainActor
    func testEarlyWorkerDeliversSameThreeFieldsAndExitsWithoutActivation() async throws {
        let image = try fixture()
        let profile = OCRProfile(language: "auto", detectBarcodes: true)
        let expected = try await LocalVisionOCR.recognizeInBackground(cgImage: image, languagePreference: "auto", detectBarcodes: true)
        XCTAssertTrue(expected.rawText.contains("Hello 123"))
        XCTAssertEqual(expected.barcodes, ["synthetic"])
        let process = try isolated(OCRWorker.process(executable: executable))
        XCTAssertEqual(process.arguments, ["--ocr-rescue-worker"])
        let center = DistributedNotificationCenter.default()
        let observer = center.addObserver(forName: .init("io.zzusec.airsnip.activateSettings"), object: nil, queue: .main) { _ in
            XCTFail("Unexpected duplicate instance notification")
        }
        defer { center.removeObserver(observer) }
        let watcher = Task {
            var samples = 0
            while !Task.isCancelled {
                if process.isRunning {
                    samples += 1
                    let child = NSRunningApplication(processIdentifier: process.processIdentifier)
                    XCTAssertNotEqual(child?.activationPolicy, .regular)
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return samples
        }
        defer { watcher.cancel() }
        let attempt = OCRAttempt(resultID: UUID(), profile: profile, manual: false)
        let result = try await OCRWorker.run(image, attempt: attempt, process: process)
        watcher.cancel()
        let samples = await watcher.value
        XCTAssertGreaterThan(samples, 0)
        XCTAssertEqual(result.rawText, expected.rawText)
        XCTAssertEqual(result.paragraphText, expected.paragraphText)
        XCTAssertEqual(result.barcodes, expected.barcodes)
        XCTAssertFalse(process.isRunning)
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertNotEqual(process.processIdentifier, getpid())
    }
}

extension OCRWorkerTests {
    private func fixtureProcess(_ script: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", script]
        return try isolated(process)
    }

    func testBrokenStreamsFakeExitAndBackpressureCannotDeliverPartialResults() async throws {
        let image = try fixture()
        let profile = OCRProfile(language: "en-US", detectBarcodes: false)
        for script in [
            "exit 0", // Late single-instance dispatch: nominal success without a frame.
            "kill 9, $$",
            "print STDERR 'e' x 500000; print STDOUT 'x' x 14000000; sleep 30",
            "print STDERR 'e' x 500000; while (read STDIN, $s, 3) {} print pack('N', 200), '{}';"
        ] {
            let process = try fixtureProcess(script)
            let start = ContinuousClock.now
            do {
                _ = try await OCRWorker.run(image, attempt: .init(resultID: UUID(), profile: profile, manual: false), process: process)
                XCTFail("A protocol failure must not deliver")
            } catch { XCTAssertTrue(error is OCRWorkerError) }
            XCTAssertFalse(process.isRunning)
            XCTAssertLessThan(start.duration(to: .now), .seconds(8))
        }
        let invalid = try isolated(OCRWorker.process(executable: executable))
        invalid.arguments = ["--ocr-rescue-worker", "extra"]
        try invalid.run()
        invalid.waitUntilExit()
        XCTAssertEqual(invalid.terminationStatus, 1)
    }

    func testCancelStopsAStalledWriterEvenWhenTheChildIgnoresTerm() async throws {
        let process = try fixtureProcess("$SIG{TERM} = 'IGNORE'; read STDIN, $s, 500000; sleep 30")
        let profile = OCRProfile(language: "auto", detectBarcodes: false)
        let image = try fixture()
        let request = OCRAttempt(resultID: UUID(), profile: profile, manual: false)
        let task = Task { try await OCRWorker.run(image, attempt: request, process: process) }
        let start = ContinuousClock.now
        while !process.isRunning, start.duration(to: .now) < .seconds(2) { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled transfer published")
        } catch is CancellationError {}
        XCTAssertFalse(process.isRunning)
        XCTAssertEqual(process.terminationStatus, SIGKILL)
        XCTAssertLessThan(start.duration(to: .now), .seconds(4))
    }

    func testReusedPIDCannotReceiveASignalForAnEarlierWorker() throws {
        let child = try fixtureProcess("sleep 3")
        try child.run()
        defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
        let old = try JSONDecoder().decode(ResourceWorkspace.ProcessOwner.self, from: Data(
            "{\"pid\":\(child.processIdentifier),\"seconds\":1,\"microseconds\":0}".utf8))
        OCRWorker.terminate(child, owner: old)
        XCTAssertTrue(child.isRunning)
    }

    func testWorkerExitsWhenParentDiesEvenWithStdinHeldOpen() async throws {
        // Keep another writer alive in XCTest. Only the independent parent monitor can end the read.
        let parent = try fixtureProcess(#"""
            my $pid = fork(); die unless defined $pid;
            if (!$pid) { exec $ARGV[0], '--ocr-rescue-worker'; die; }
            $| = 1; print "$pid\n"; sleep 30;
            """#)
        parent.arguments?.append(executable.path)
        let input = Pipe(), output = Pipe()
        parent.standardInput = input
        parent.standardOutput = output
        try parent.run()
        defer {
            try? input.fileHandleForWriting.close()
            if parent.isRunning { parent.terminate() }
            parent.waitUntilExit()
        }
        var ready = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 3000) == 1 else { return XCTFail("Fixture parent did not start") }
        var bytes = [UInt8](repeating: 0, count: 64)
        let count = Darwin.read(ready.fd, &bytes, bytes.count)
        let data = bytes.prefix(max(0, count))
        let pid = try XCTUnwrap(pid_t(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let identity = try XCTUnwrap(ResourceWorkspace.ProcessOwner.identify(pid))
        defer { if ResourceWorkspace.ProcessOwner.identify(pid) == identity { kill(pid, SIGKILL) } }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(identity.isGone)
        XCTAssertEqual(kill(parent.processIdentifier, SIGKILL), 0)
        parent.waitUntilExit()
        let end = ContinuousClock.now + .seconds(3)
        while !identity.isGone, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(identity.isGone)
    }
}

extension OCRWorkerTests {
    func testRealChildCannotPublishBeforeExitEvenAfterAValidFrame() async throws {
        let image = try fixture()
        let profile = OCRProfile(language: "en-US", detectBarcodes: true)
        // Both child output streams fill before the request fits. No business data in argv.
        let script = #"""
            use strict;
            $| = 1;
            print STDERR '!' x 400000;
            my $n; read(STDIN, $n, 4) == 4 or die;
            my $h; read(STDIN, $h, unpack('N', $n)) or die;
            my ($id) = $h =~ /"id":"([A-Fa-f0-9-]+)"/ or die;
            my $m = '{"version":1,"id":"' . $id . '","status":"success","milliseconds":0}';
            print pack('N',length($m)), $m, pack('N',100000), 'a' x 100000, pack('N',100000), 'b' x 100000, pack('N',0);
            my $part;
            while (read(STDIN, $part, 8192)) {}
            """#
        for ending in ["exit 0", "exit 2", "kill 9, $$"] {
            let process = try fixtureProcess(script + "\n" + ending)
            let attempt = OCRAttempt(resultID: UUID(), profile: profile, manual: false)
            do {
                let result = try await OCRWorker.run(image, attempt: attempt, process: process)
                XCTAssertEqual(ending, "exit 0")
                XCTAssertEqual(result.rawText.count, 100000)
                XCTAssertEqual(result.paragraphText.count, 100000)
            } catch {
                XCTAssertNotEqual(ending, "exit 0")
                XCTAssertEqual(error as? OCRWorkerError, .exit)
            }
            XCTAssertFalse(process.isRunning)
        }
    }
}
