import AirSnipCore
import AppKit
import CoreImage
import CoreText
import XCTest
@testable import AirSnipApp

final class OCRWorkerTests: XCTestCase {
    private var executable: URL {
        if let path = ProcessInfo.processInfo.environment["ISNIP_PACKAGED_APP"], !path.isEmpty {
            return URL(fileURLWithPath: path).appendingPathComponent("Contents/MacOS/iSnip")
        }
        return Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("iSnip")
    }

    private func isolated(_ process: Process) throws -> Process {
        let home = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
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
        let codes = try await LocalVisionOCR.recognizeBarcodes(image)
        XCTAssertEqual(codes, expected.barcodes)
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
                    XCTAssertNotEqual(child?.isActive, true)
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return samples
        }
        defer { watcher.cancel() }
        let attempt = OCRAttempt(resultID: UUID(), profile: profile, manual: false)
        let verification = OCRVerification(capacity: { .init(available: 1536 * 1_048_576, important: nil) },
                                           probe: { _ in .missingAnchors })
        let recovery = OCRRecovery(verification: verification) { image, request in
            XCTAssertEqual(request.id, attempt.id)
            return try await OCRWorker.run(image, attempt: request, process: process)
        }
        var mainCalls = 0
        let result: OCRRecognitionResult
        do {
            result = try await recovery.recognize(image, attempt: attempt, main: { _, _, _ in
                mainCalls += 1
                throw NSError(domain: "TextRecognition.CRImageReaderError", code: 9)
            })
        } catch {
            return XCTFail(attempt.diagnostics.summary ?? "No diagnostic summary")
        }
        XCTAssertEqual(mainCalls, 1)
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

    @MainActor
    func testLateDispatchNotifiesTheOtherInstanceAndExitsZeroWithoutAResult() async throws {
        // The negative control uses a private notification name, never the installed app's.
        let key = "ISNIP_TEST_LATE_WORKER"
        if let token = ProcessInfo.processInfo.environment[key], let id = UUID(uuidString: token) {
            AirSnipAppController.exitIfDuplicate([getppid()], notification: .init("iSnip.tests.\(id)"))
            _exit(OCRWorker.runChild())
        }
        let child = try isolated(Process())
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "AirSnipAppTests.OCRWorkerTests/testLateDispatchNotifiesTheOtherInstanceAndExitsZeroWithoutAResult",
                           Bundle(for: Self.self).bundlePath]
        let id = UUID()
        child.environment?[key] = id.uuidString
        let activated = expectation(description: "Late dispatch took the duplicate-instance path")
        let center = DistributedNotificationCenter.default()
        let observer = center.addObserver(forName: .init("iSnip.tests.\(id)"), object: nil, queue: .main) { _ in activated.fulfill() }
        defer { center.removeObserver(observer) }

        let image = try XCTUnwrap(PixelBufferRGBA(width: 4, height: 4, rgba: Array(repeating: 255, count: 64)).makeCGImage())
        let profile = OCRProfile(language: "auto", detectBarcodes: false)
        let attempt = OCRAttempt(resultID: UUID(), profile: profile, manual: false)
        do {
            _ = try await OCRWorker.run(image, attempt: attempt, process: child)
            XCTFail("Duplicate-instance exit is not a successful response")
        } catch { XCTAssertTrue(error is OCRWorkerError) }
        await fulfillment(of: [activated], timeout: 3)
        XCTAssertEqual(child.terminationStatus, 0)
        XCTAssertFalse(child.isRunning)
    }

    func testBrokenStreamsFakeExitAndBackpressureCannotDeliverPartialResults() async throws {
        let image = try fixture()
        let profile = OCRProfile(language: "en-US", detectBarcodes: false)
        for script in [
            "exit 0",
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

    @MainActor
    func testLongPaddedDisplayP3TransferIsTightAndDoesNotBlockTheUI() async throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 2048, height: 8000, bitsPerComponent: 8, bytesPerRow: 8256,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2048, height: 8000))
        let image = try XCTUnwrap(context.makeImage())
        let process = try fixtureProcess(#"""
            read(STDIN, $n, 4) == 4 or die;
            read(STDIN, $h, unpack('N', $n)) or die;
            ($id) = $h =~ /"id":"([A-Fa-f0-9-]+)"/ or die;
            $h =~ /"stride":8192/ && $h =~ /"byteCount":65536000/ or die;
            while ($n = read(STDIN, $data, 32768)) {
                $size += $n;
                select undef, undef, undef, 0.002 if $size % 524288 == 0;
            }
            $size == 65536000 or die;
            $m = '{"version":1,"id":"' . $id . '","status":"success","milliseconds":0}';
            print pack('N',length($m)), $m, pack('N',3), 'abc', pack('N',3), 'abc', pack('N',0);
            """#)
        let heartbeat = Task {
            var count = 0
            while !Task.isCancelled {
                if process.isRunning { count += 1 }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return count
        }
        defer { heartbeat.cancel() }
        let attempt = OCRAttempt(resultID: UUID(), profile: .init(language: "auto", detectBarcodes: true), manual: false)
        let result = try await OCRWorker.run(image, attempt: attempt, process: process)
        heartbeat.cancel()
        let beats = await heartbeat.value
        XCTAssertGreaterThan(beats, 10)
        XCTAssertEqual(result.rawText, "abc")
        XCTAssertFalse(process.isRunning)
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

    func testAnUnidentifiedChildGetsNoImageAndTransientIdentityLossCannotBlockReaping() async throws {
        let image = try fixture()
        let profile = OCRProfile(language: "auto", detectBarcodes: false)
        let attempt = OCRAttempt(resultID: UUID(), profile: profile, manual: false)
        let unverified = try fixtureProcess("exit(read(STDIN, $s, 1) ? 2 : 0)")
        do {
            _ = try await OCRWorker.run(image, attempt: attempt, process: unverified, identify: { _ in nil })
            XCTFail("An unidentified child is not trusted")
        } catch { XCTAssertEqual(error as? OCRWorkerError, .transport) }
        XCTAssertFalse(unverified.isRunning)
        XCTAssertEqual(unverified.terminationStatus, 0)

        let stalled = try fixtureProcess("sleep 5")
        try stalled.run()
        defer { if stalled.isRunning { stalled.terminate() }; stalled.waitUntilExit() }
        let owner = try XCTUnwrap(ResourceWorkspace.ProcessOwner.identify(stalled.processIdentifier))
        var calls = 0
        OCRWorker.terminate(stalled, owner: owner) { pid in
            calls += 1
            return calls == 1 ? nil : ResourceWorkspace.ProcessOwner.identify(pid)
        }
        XCTAssertFalse(stalled.isRunning)
        XCTAssertGreaterThanOrEqual(calls, 2)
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

    func testWorkerExitsWhenResponseReaderClosesEvenIfParentCannotSignal() async throws {
        let process = try isolated(OCRWorker.process(executable: executable))
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(process.isRunning)
        try output.fileHandleForReading.close()
        let deadline = ContinuousClock.now + .seconds(2)
        while process.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(process.isRunning)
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
    func testRevokingAHalfOrCompleteFrameWhileChildIsStillAliveReapsIt() async throws {
        let image = try fixture()
        for complete in [false, true] {
            let attempt = OCRAttempt(resultID: UUID(), profile: .init(language: "auto", detectBarcodes: false), manual: false)
            let script = #"""
                $| = 1;
                read(STDIN, $n, 4) == 4 or die;
                read(STDIN, $h, unpack('N', $n)) or die;
                ($id) = $h =~ /"id":"([A-Fa-f0-9-]+)"/ or die;
                while (read(STDIN, $data, 8192)) {}
                $m = '{"version":1,"id":"' . $id . '","status":"success","milliseconds":0}';
                print pack('N',length($m)), $m, pack('N',3), 'a';
                if (\#(complete ? 1 : 0)) { print 'bc', pack('N',3), 'abc', pack('N',0); }
                kill 'STOP', $$;
                """#
            let process = try fixtureProcess(script)
            let task = Task { try await OCRWorker.run(image, attempt: attempt, process: process) }
            var info = proc_bsdinfo()
            let end = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < end {
                if process.isRunning, proc_pidinfo(process.processIdentifier, PROC_PIDTBSDINFO, 0, &info,
                                                   Int32(MemoryLayout<proc_bsdinfo>.size)) > 0, info.pbi_status == SSTOP { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            task.cancel()
            do { _ = try await task.value; XCTFail("Revoked response") } catch is CancellationError {}
            XCTAssertEqual(Int32(info.pbi_status), SSTOP)
            XCTAssertFalse(process.isRunning)
        }
    }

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

extension OCRWorkerTests {
    @MainActor
    func testBusinessFrameAndErrorStreamCannotEnterTheDiagnosticChannel() async throws {
        let image = try fixture()
        for mode in ["missing", "mismatch", "complete"] {
            let process = try fixtureProcess(#"""
                read(STDIN, $n, 4) == 4 or die;
                read(STDIN, $h, unpack('N', $n)) or die;
                ($id) = $h =~ /"id":"([A-Fa-f0-9-]+)"/ or die;
                while (read(STDIN, $data, 8192)) {}
                print STDERR 'SECRET_STDERR' x 12000;
                exit 0 if '\#(mode)' eq 'missing';
                $id = '00000000-0000-0000-0000-000000000000' if '\#(mode)' eq 'mismatch';
                $m = '{"version":1,"id":"' . $id . '","status":"success","milliseconds":17}';
                print pack('N',length($m)), $m;
                for ('SECRET_TEXT', 'SECRET_PARAGRAPH') { print pack('N',length), $_; }
                print pack('N',1), pack('N',9), 'SECRET_QR';
                """#)
            process.environment?["USER"] = "SECRET_ENV"
            process.arguments?.append("SECRET_COMMAND")
            let attempt = OCRAttempt(resultID: UUID(), profile: .init(language: "auto", detectBarcodes: true), manual: false)
            let recovery = OCRRecovery(verification: OCRVerification(capacity: { .init(available: nil, important: nil) },
                probe: { _ in .missingAnchors }), scan: { _ in [] }) { image, request in
                    try await OCRWorker.run(image, attempt: request, process: process)
                }
            var log = ""
            recovery.log = { log = $0 }
            do {
                let value = try await recovery.recognize(image, attempt: attempt, main: { _, _, _ in
                    throw NSError(domain: "TextRecognition.CRImageReaderError", code: 1)
                })
                XCTAssertEqual(mode, "complete")
                XCTAssertEqual(value.rawText, "SECRET_TEXT")
                XCTAssertEqual(value.paragraphText, "SECRET_PARAGRAPH")
                XCTAssertEqual(value.barcodes, ["SECRET_QR"])
            } catch { XCTAssertNotEqual(mode, "complete") }
            XCTAssertEqual(attempt.diagnostics.summary, log)
            XCTAssertTrue(log.contains("frame=\(mode) exit=zero"), log)
            XCTAssertTrue(log.contains("workerPID=\(process.processIdentifier)"))
            XCTAssertFalse(log.contains("SECRET"))
            XCTAssertFalse(process.isRunning)
        }
    }
}
