import AppKit
import XCTest
@testable import AirSnipCore
@testable import AirSnipApp

final class PinHistoryPerformanceTests: XCTestCase {
    @MainActor
    func testF3ReturnsBeforeReadingSavedPinsAndKeepsRequestOrder() async throws {
        try await withHistory([48, 64, 80]) { app, pasteboard in
            app.triggerPinOrRestore()
            XCTAssertEqual(app.pinManager.count, 0, "The hotkey must return before reading saved history")
            app.triggerPinOrRestore()
            pasteboard.setString("new clipboard text", forType: .string)
            app.triggerPinOrRestore()
            pasteboard.clearContents()
            await withCheckedContinuation { done in
                app.triggerPinOrRestore(completion: { done.resume() })
            }
            XCTAssertEqual(app.pinManager.windows.count, 4)
            XCTAssertEqual(app.pinManager.windows.filter { $0.originalText == nil }.map { $0.cgImage.width }, [80, 64, 48])
            XCTAssertEqual(app.pinManager.windows.dropFirst(2).first?.originalText, "new clipboard text")
        }
    }

    @MainActor
    func testQuitKeepsAnUndisplayedRestoreInHistory() async throws {
        try await withHistory([48]) { app, pasteboard in
            try self.openPin(width: 64, in: app)
            app.triggerPinOrRestore()
            await withCheckedContinuation { done in
                app.pinManager.saveOpenPinsOnQuit { done.resume() }
            }
            XCTAssertTrue(app.pinManager.windows.isEmpty)

            let restarted = AirSnipAppController(configURL: app.configURL, pinPasteboard: pasteboard)
            defer { self.hidePins(in: restarted) }
            restarted.triggerPinOrRestore()
            await withCheckedContinuation { done in
                restarted.triggerPinOrRestore(completion: { done.resume() })
            }
            XCTAssertEqual(restarted.pinManager.windows.map { $0.cgImage.width }, [64, 48])
        }
    }

    @MainActor
    func testClosingAfterReenablingHistoryUsesTheNewLimit() async throws {
        try await withHistory([]) { app, _ in
            app.updateConfig { $0.pinHistoryLimit = 0 }
            app.updateConfig { $0.pinHistoryLimit = 5 }
            try self.openPin(width: 64, in: app)
            app.pinManager.closeAll()
            await withCheckedContinuation { done in
                app.triggerPinOrRestore(completion: { done.resume() })
            }
            XCTAssertEqual(app.pinManager.windows.map { $0.cgImage.width }, [64])
        }
    }

    @MainActor
    func testBlockedWriterDoesNotBlockClosingAWindowOrRestoringPendingPixels() async throws {
        try await withHistory([]) { app, _ in
            let history = app.pinManager.history
            let entered = self.expectation(description: "writer reached")
            let release = DispatchSemaphore(value: 0)
            var first = true
            history.beforeWrite = {
                if first {
                    first = false
                    entered.fulfill()
                    _ = release.wait(timeout: .now() + 5)
                }
            }
            try self.openPin(width: 64, in: app)
            try self.openPin(width: 80, in: app)
            XCTAssertEqual(history.ledger.bytes, 0)
            app.pinManager.windows[0].window.close()
            await self.fulfillment(of: [entered], timeout: 2)
            app.pinManager.closeAll()
            XCTAssertEqual(app.pinManager.count, 0)
            XCTAssertGreaterThanOrEqual(history.ledger.bytes, (64 + 80) * 32 * 4)
            await withCheckedContinuation { done in app.triggerPinOrRestore { done.resume() } }
            XCTAssertEqual(app.pinManager.windows.map { $0.cgImage.width }, [80])
            release.signal()
            await withCheckedContinuation { done in app.pinManager.finishHistoryWrites { done.resume() } }
            XCTAssertEqual(history.ledger.bytes, 0)
        }
    }

    @MainActor
    func testFailedQuitKeepsEveryWindowAndOldHistoryUntilDurableRetry() async throws {
        try await withHistory([48]) { app, board in
            await withCheckedContinuation { done in app.updateConfig({ $0.pinHistoryLimit = 2 }) { done.resume() } }
            for width in [64, 80, 96] { try self.openPin(width: width, in: app) }
            let history = app.pinManager.history
            history.canWrite = { _ in false }
            await withCheckedContinuation { done in app.pinManager.saveOpenPinsOnQuit { done.resume() } }
            XCTAssertTrue(app.pinManager.quitFailed)
            XCTAssertFalse(app.pinManager.isQuitting)
            XCTAssertEqual(app.pinManager.windows.map { $0.cgImage.width }, [64, 80, 96])
            XCTAssertTrue(app.pinManager.windows.allSatisfy { $0.window.isVisible })
            // Now allow only the private retry area, not the intended target.
            history.canWrite = { $0.pathExtension == "pin-assets" }
            await withCheckedContinuation { done in app.pinManager.saveOpenPinsOnQuit { done.resume() } }
            XCTAssertFalse(app.pinManager.quitFailed)
            XCTAssertEqual(app.pinManager.count, 0)
            let reopened = AirSnipAppController(configURL: app.configURL, pinPasteboard: board)
            defer { self.hidePins(in: reopened) }
            for _ in 0..<3 { await withCheckedContinuation { done in reopened.triggerPinOrRestore { done.resume() } } }
            XCTAssertEqual(reopened.pinManager.windows.map { $0.cgImage.width }, [96, 80])
        }
    }

    @MainActor
    func testTargetAndPrivateWriteFailNewestRemainsFirstAndEvictionDoesNotResurrect() async throws {
        try await withHistory([]) { app, _ in
            await withCheckedContinuation { done in app.updateConfig({ $0.pinHistoryLimit = 2 }) { done.resume() } }
            app.pinManager.history.canWrite = { _ in false }
            for width in [48, 64, 80] { try self.openPin(width: width, in: app) }
            app.pinManager.closeAll()
            await withCheckedContinuation { done in app.pinManager.finishHistoryWrites { done.resume() } }
            XCTAssertGreaterThan(app.pinManager.history.ledger.bytes, 0)
            for _ in 0..<3 { await withCheckedContinuation { done in app.triggerPinOrRestore { done.resume() } } }
            XCTAssertEqual(app.pinManager.windows.map { $0.cgImage.width }, [80, 64])
            await withCheckedContinuation { done in app.pinManager.finishHistoryWrites { done.resume() } }
            XCTAssertEqual(app.pinManager.history.ledger.bytes, 0)
        }
    }

    @MainActor
    func testQuitManifestFailureDoesNotConsumeOldHistoryOrDestroyOpenPins() async throws {
        try await withHistory([48]) { app, _ in
            try self.openPin(width: 64, in: app)
            let manifest = ClosedPinHistory.manifestURL(for: app.configURL)
            let original = try Data(contentsOf: manifest)
            app.pinManager.history.canCommitManifest = { false }
            await withCheckedContinuation { done in app.pinManager.saveOpenPinsOnQuit { done.resume() } }
            XCTAssertTrue(app.pinManager.quitFailed)
            XCTAssertEqual(try Data(contentsOf: manifest), original)
            XCTAssertEqual(app.pinManager.windows.map { $0.cgImage.width }, [64])
            app.pinManager.history.canCommitManifest = { true }
            await withCheckedContinuation { done in app.triggerPinOrRestore { done.resume() } }
            XCTAssertEqual(app.pinManager.windows.map { $0.cgImage.width }, [64, 48])
        }
    }

    @MainActor
    func testQuitCancelsBothProcessGroupsBeforeBlockedHistoryAndRepliesExactlyOnce() async throws {
        for shouldSave in [false, true] {
            try await withHistory([]) { app, _ in
                try self.openPin(width: 96, in: app)
                let root = app.configURL.deletingLastPathComponent(), supervisor = HelperSupervisor()
                let tool = root.appendingPathComponent("hold")
                try "#!/bin/sh\ntrap '' TERM\necho $$ > \"$1\"\nexec /bin/sleep 15\n"
                    .write(to: tool, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
                let children = [root.appendingPathComponent("clipboard.pid"), root.appendingPathComponent("file.pid")]
                let ready = self.expectation(description: "both process groups installed their TERM handlers")
                ready.expectedFulfillmentCount = children.count
                var sources: [DispatchSourceFileSystemObject] = []
                for (n, file) in children.enumerated() {
                    try Data().write(to: file)
                    let fd = open(file.path, O_EVTONLY | O_CLOEXEC)
                    XCTAssertGreaterThanOrEqual(fd, 0)
                    let event = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
                    event.setCancelHandler { close(fd) }
                    event.setEventHandler { event.cancel(); ready.fulfill() }
                    event.activate()
                    sources.append(event)
                    let ticket = try XCTUnwrap(supervisor.admit(n == 0 ? .clipboard : .file(1), deadline: .now() + .seconds(30)))
                    DispatchQueue.global().async {
                        let shell = URL(fileURLWithPath: "/bin/sh")
                        XCTAssertFalse(supervisor.run(shell, arguments: [tool.path, file.path], ticket: ticket, until: ticket.deadline))
                    }
                }
                defer { sources.forEach { $0.cancel() }; supervisor.beginQuit() }
                await self.fulfillment(of: [ready], timeout: 10)
                let pids = try children.map { url in try XCTUnwrap(Int32(try String(contentsOf: url).trimmingCharacters(in: .whitespacesAndNewlines))) }
                let history = app.pinManager.history
                let hold = DispatchSemaphore(value: 0), entered = self.expectation(description: "blocked history")
                history.beforeWrite = { entered.fulfill(); _ = hold.wait(timeout: .now() + 5) }
                history.canWrite = { _ in shouldSave }
                let delegate = AirSnipAppDelegate(controller: app, supervisor: supervisor)
                let replied = self.expectation(description: "single asynchronous quit reply")
                var replies: [Bool] = []
                delegate.quitReply = { _, saved in replies.append(saved); replied.fulfill() }
                XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateLater)
                await self.fulfillment(of: [entered], timeout: 2)
                try await Task.sleep(for: .milliseconds(1100)) // the actual progress toast has appeared
                XCTAssertTrue(ToastHUD.isShowing)
                XCTAssertTrue(replies.isEmpty)
                XCTAssertTrue(app.pinManager.windows[0].window.isVisible)
                for pid in pids { XCTAssertEqual(kill(pid, 0), -1); XCTAssertEqual(errno, ESRCH) }
                hold.signal()
                await self.fulfillment(of: [replied], timeout: 3)
                XCTAssertEqual(replies, [shouldSave])
                XCTAssertEqual(app.pinManager.count, shouldSave ? 0 : 1)
                XCTAssertEqual(app.pinManager.isQuitting, shouldSave)
            }
        }
    }

    @MainActor
    func testDiskHistorySmokeBaselinesWithPrivateBoardsAndTemporaryConfigurations() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try XCTUnwrap(CGContext(data: nil, width: 256, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        func config(_ name: String) -> URL { root.appendingPathComponent(name + "/config.json") }
        XCTAssertTrue(SmokeTestRunner.runDiskPinHistoryCheck(image: image, configURL: config("disk")))
        XCTAssertTrue(try SmokeTestRunner.runFailedPinHistoryWriteCheck(image: image, directory: root))
        XCTAssertTrue(try SmokeTestRunner.runPinHistoryLimitRecoveryCheck(image: image, configURL: config("limit")))
        XCTAssertTrue(try SmokeTestRunner.runUnavailablePinHistoryCheck(image: image, configURL: config("offline")))
        XCTAssertTrue(SmokeTestRunner.runPinHistoryQuitCheck(image: image, configURL: config("quit")))
    }

    @MainActor
    private func withHistory(
        _ widths: [Int],
        _ test: (AirSnipAppController, NSPasteboard) async throws -> Void
    ) async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("isnip-history-test-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let configURL = directory.appendingPathComponent("config.json")
        let pasteboard = NSPasteboard.withUniqueName()
        defer {
            pasteboard.releaseGlobally()
            try? FileManager.default.removeItem(at: directory)
        }

        var config = AirSnipConfig()
        config.lastSaveDirectory = directory.path
        try config.save(to: configURL)
        let seed = AirSnipAppController(configURL: configURL, pinPasteboard: pasteboard)
        for width in widths { try openPin(width: width, in: seed) }
        seed.pinManager.closeAll()
        await withCheckedContinuation { done in
            seed.pinManager.finishHistoryWrites { done.resume() }
        }
        seed.settingsController = nil

        let app = AirSnipAppController(configURL: configURL, pinPasteboard: pasteboard)
        defer { hidePins(in: app) }
        try await test(app, pasteboard)
    }

    @MainActor
    private func openPin(width: Int, in app: AirSnipAppController) throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        XCTAssertTrue(app.pinManager.createPin(
            cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: app.config
        ))
    }

    @MainActor
    private func hidePins(in app: AirSnipAppController) {
        for pin in app.pinManager.windows { pin.window.orderOut(nil) }
        app.settingsController = nil
    }
}
