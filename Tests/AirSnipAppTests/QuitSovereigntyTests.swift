import AppKit
import Darwin
import XCTest
@testable import AirSnipCore
@testable import AirSnipApp

final class QuitSovereigntyTests: XCTestCase {
    @MainActor
    func testRealBlockerRepliesFalseFirstInventoriesAllUnsavedItemsAndCancelPreservesState() async throws {
        let fixture = try PinAnnotationFixture {
            $0.language = .zhHans
            $0.pinHistoryLimit = 5
            $0.askBeforeSave = false
        }
        defer { fixture.cleanUp() }
        let app = fixture.app
        let image = try makeImage(width: 48, height: 32)
        XCTAssertTrue(app.pinManager.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: fixture.config))
        app.pinManager.history.canWrite = { _ in false }
        await enqueueFailedSave(in: app, image: image, config: fixture.config, filename: "orphan-failed.png", directory: fixture.directory)
        XCTAssertEqual(app.saves.failedCount, 1)
        XCTAssertEqual(app.pinManager.count, 1)

        let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
        var events: [String] = []
        var capturedPrompt: QuitBlockerPrompt?
        let prompted = expectation(description: "Force-quit confirmation presented after quitReply(false)")
        delegate.quitReply = { _, ok in
            events.append("reply:\(ok)")
        }
        delegate.confirmForceQuit = { prompt in
            events.append("confirm")
            capturedPrompt = prompt
            prompted.fulfill()
            return false
        }

        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        await fulfillment(of: [prompted], timeout: 3)

        XCTAssertEqual(events, ["reply:false", "confirm"], "quitReply(false) must fire before presenting confirmation")
        let prompt = try XCTUnwrap(capturedPrompt)
        XCTAssertFalse(prompt.isRestart)
        XCTAssertEqual(prompt.cancelButtonTitle, "取消")
        XCTAssertEqual(prompt.forceButtonTitle, "仍要退出")
        XCTAssertEqual(prompt.inventory.failedSaveCount, 1)
        XCTAssertEqual(prompt.inventory.openPinCount, 1)
        XCTAssertTrue(prompt.message.contains("1 项文件保存失败"), "Must report failed saves: \(prompt.message)")
        XCTAssertTrue(prompt.message.contains("菜单栏"), "Must mention menu bar retry hint: \(prompt.message)")
        XCTAssertTrue(prompt.message.contains("1 张打开的贴图"), "Must report open pins even when saves failed first: \(prompt.message)")

        // Cancel must keep all live state intact.
        XCTAssertEqual(app.pinManager.count, 1)
        XCTAssertEqual(app.saves.failedCount, 1)
        XCTAssertFalse(app.pinManager.isQuitting)
    }

    @MainActor
    func testFullInventoryCoversInFlightSaveUnwrittenClosedPinUnreadableManifestAndClipboardTimeout() async throws {
        let fixture = try PinAnnotationFixture {
            $0.language = .en
            $0.pinHistoryLimit = 5
            $0.askBeforeSave = false
            $0.smartPngCompression = true
            $0.compressClipboardPng = true
        }
        defer { fixture.cleanUp() }
        let fm = FileManager.default
        let manifestURL = ClosedPinHistory.manifestURL(for: fixture.app.configURL)
        try? fm.removeItem(at: manifestURL)
        try fm.createDirectory(at: manifestURL, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: manifestURL) }

        let app = AirSnipAppController(configURL: fixture.app.configURL, pinPasteboard: fixture.board)
        defer { app.pinManager.finishQuit(true) }
        await withCheckedContinuation { done in
            app.updateConfig({
                $0.language = .en
                $0.pinHistoryLimit = 5
                $0.smartPngCompression = true
                $0.compressClipboardPng = true
            }) { done.resume() }
        }
        let image = try makeImage(width: 40, height: 24)
        let rawPNG = try ImageEncoder.encode(image, format: .png, scale: 1)

        // 1. Unadjudicated closed pin under unreadable manifest + 1 open pin.
        XCTAssertTrue(app.pinManager.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: app.config))
        app.pinManager.closeAll()
        XCTAssertTrue(app.pinManager.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: app.config))
        await withCheckedContinuation { done in app.pinManager.finishHistoryWrites { done.resume() } }

        // 2. In-flight save stuck on disk write.
        let saveStarted = expectation(description: "In-flight save started")
        app.saves.reportFailure = { _, _ in }
        app.saves.writeOriginal = { _, _, _ in
            saveStarted.fulfill()
        }
        let choice = OutputService.SavePanelSelection(
            url: fixture.directory.appendingPathComponent("inflight.png"),
            format: .png, smartPngCompression: false, quality: .balanced
        )
        app.saves.save(image: image, scale: 1, config: app.config, forceDialog: true, choose: { _ in choice }) { _ in }
        await fulfillment(of: [saveStarted], timeout: 3)
        defer { app.saves.abandonAllForForceQuit() }

        // 3. Pending clipboard publication stuck until timeout.
        let clipEntered = expectation(description: "Clipboard preparation entered")
        let releaseClip = DispatchSemaphore(value: 0)
        defer { releaseClip.signal() }
        app.prepareClipboardImage = { _, _, _, _ in
            clipEntered.fulfill()
            _ = releaseClip.wait(timeout: .now() + 5)
            return OutputService.PreparedClipboardImage(payload: .png(rawPNG), allowsAnnotationHandoff: false)
        }
        app.makeSessionCoordinator(mode: .normalCapture).copyOutput?(PinAnnotationOutput(image: image, state: nil), 1)
        await fulfillment(of: [clipEntered], timeout: 3)

        let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
        let clock = FeedbackTestClock()
        delegate.quitClock = clock.schedule
        var capturedPrompt: QuitBlockerPrompt?
        let prompted = expectation(description: "Full inventory prompt shown after clipboard timeout")
        delegate.quitReply = { _, ok in XCTAssertFalse(ok) }
        delegate.confirmForceQuit = { prompt in
            capturedPrompt = prompt
            prompted.fulfill()
            return false
        }

        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        clock.advance(to: 11)
        await fulfillment(of: [prompted], timeout: 3)

        let prompt = try XCTUnwrap(capturedPrompt)
        XCTAssertEqual(prompt.inventory.inFlightSaveCount, 1)
        XCTAssertEqual(prompt.inventory.openPinCount, 1)
        XCTAssertEqual(prompt.inventory.unsavedClosedPinCount, 1)
        XCTAssertTrue(prompt.inventory.manifestUnreadable)
        XCTAssertTrue(prompt.inventory.hasPendingClipboardPublication)
        XCTAssertTrue(prompt.message.contains("1 file save(s) still in progress"))
        XCTAssertTrue(prompt.message.contains("1 open pin(s)"))
        XCTAssertTrue(prompt.message.contains("1 closed pin(s)"))
        XCTAssertTrue(prompt.message.contains("check directory permissions or disk status"))
        XCTAssertTrue(prompt.message.contains("Clipboard image publication"))
    }

    @MainActor
    func testConfirmForceQuitAbandonsSavesRetiresPinsSettlesHelpersAndTerminates() async throws {
        let fixture = try PinAnnotationFixture {
            $0.language = .zhHans
            $0.pinHistoryLimit = 5
            $0.askBeforeSave = false
        }
        defer { fixture.cleanUp() }
        let app = fixture.app
        let image = try makeImage(width: 40, height: 28)
        XCTAssertTrue(app.pinManager.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: fixture.config))
        app.pinManager.history.canWrite = { _ in false }
        await enqueueFailedSave(in: app, image: image, config: fixture.config, filename: "force-quit-failed.png", directory: fixture.directory)

        let supervisor = HelperSupervisor()
        let pidFile = fixture.directory.appendingPathComponent("helper.pid")
        let script = fixture.directory.appendingPathComponent("slow-helper.sh")
        try "#!/bin/sh\necho $$ > \"\(pidFile.path)\"\nexec sleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        var helperPID: Int32 = 0
        defer { if helperPID > 0 { _ = kill(helperPID, SIGKILL) } }

        let delegate = AirSnipAppDelegate(controller: app, supervisor: supervisor)
        var replies: [Bool] = []
        let terminated = expectation(description: "Force-quit completed with reply(true)")
        delegate.quitReply = { _, ok in
            replies.append(ok)
            if ok { terminated.fulfill() }
        }
        delegate.confirmForceQuit = { _ in
            if let ticket = supervisor.admit(.clipboard, deadline: .now() + .seconds(30)) {
                DispatchQueue.global().async {
                    _ = supervisor.run(URL(fileURLWithPath: "/bin/sh"), arguments: [script.path], ticket: ticket, until: ticket.deadline)
                }
                let waitUntil = Date().addingTimeInterval(3)
                while Date() < waitUntil {
                    if let pid = (try? String(contentsOf: pidFile).trimmingCharacters(in: .whitespacesAndNewlines)).flatMap(Int32.init) {
                        helperPID = pid
                        break
                    }
                    usleep(10_000)
                }
            }
            return true
        }

        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        await fulfillment(of: [terminated], timeout: 5)

        XCTAssertGreaterThan(helperPID, 0, "Helper subprocess must have launched before force-quit")
        XCTAssertEqual(replies, [false, true])
        XCTAssertEqual(app.pinManager.count, 0)
        XCTAssertEqual(app.saves.failedCount, 0)
        XCTAssertEqual(app.saves.activeCount, 0)
        XCTAssertEqual(kill(helperPID, 0), -1)
        XCTAssertEqual(errno, ESRCH, "Force-quit must reap helper subprocesses")
    }

    @MainActor
    func testConfirmForceRestartPreservesArgumentsWithoutLeakingAndDisarmsIfTerminateDeclines() async throws {
        let fixture = try PinAnnotationFixture {
            $0.language = .zhHans
            $0.pinHistoryLimit = 5
        }
        defer { fixture.cleanUp() }
        let app = fixture.app
        XCTAssertTrue(app.pinManager.createPin(cgImage: try makeImage(width: 32, height: 24), backingScale: 1, preferredScreenOriginAppKit: nil, config: fixture.config))
        app.pinManager.history.canWrite = { _ in false }

        let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
        var startedArgs: [[String]] = []
        var grants = 0
        delegate.startWaiter = { args in
            startedArgs.append(args)
            return RestartWaiter(grant: { grants += 1; return true }, stop: {})
        }

        // 1. Trigger restart, cancel at confirmation -> no waiter started, restart args must not leak.
        delegate.restartArguments = [PermissionReset.requestScreenCaptureArgument]
        var firstPrompt: QuitBlockerPrompt?
        let prompt1 = expectation(description: "Restart confirmation shown")
        delegate.quitReply = { _, _ in }
        delegate.confirmForceQuit = { prompt in
            firstPrompt = prompt
            prompt1.fulfill()
            return false
        }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        await fulfillment(of: [prompt1], timeout: 3)
        XCTAssertEqual(firstPrompt?.isRestart, true)
        XCTAssertEqual(firstPrompt?.forceButtonTitle, "仍要重启")
        XCTAssertTrue(startedArgs.isEmpty)
        XCTAssertEqual(grants, 0)

        // 2. If triggerTerminate does not re-enter applicationShouldTerminate, pendingForceQuit must auto-disarm.
        delegate.restartArguments = [PermissionReset.requestScreenCaptureArgument]
        let defaultTrigger = delegate.triggerTerminate
        var declinedTriggerCalls = 0
        delegate.triggerTerminate = { declinedTriggerCalls += 1 }
        let promptDeclined = expectation(description: "Confirmed prompt with declined terminate")
        delegate.confirmForceQuit = { _ in
            promptDeclined.fulfill()
            return true
        }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        await fulfillment(of: [promptDeclined], timeout: 3)
        XCTAssertEqual(declinedTriggerCalls, 1)
        delegate.triggerTerminate = defaultTrigger

        // 3. Subsequent normal quit must NOT silently force-quit or carry stale restart arguments.
        var secondPrompt: QuitBlockerPrompt?
        let prompt2 = expectation(description: "Normal quit confirmation shown")
        delegate.confirmForceQuit = { prompt in
            secondPrompt = prompt
            prompt2.fulfill()
            return false
        }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        await fulfillment(of: [prompt2], timeout: 3)
        XCTAssertEqual(secondPrompt?.isRestart, false)
        XCTAssertEqual(secondPrompt?.forceButtonTitle, "仍要退出")
        XCTAssertEqual(app.pinManager.count, 1)

        // 4. Trigger restart again and confirm -> starts & grants RestartWaiter with captured arguments.
        delegate.restartArguments = [PermissionReset.requestScreenCaptureArgument]
        var replies: [Bool] = []
        let finished = expectation(description: "Force-restart finished")
        delegate.quitReply = { _, ok in
            replies.append(ok)
            if ok { finished.fulfill() }
        }
        delegate.confirmForceQuit = { prompt in
            XCTAssertTrue(prompt.isRestart)
            XCTAssertEqual(prompt.forceButtonTitle, "仍要重启")
            return true
        }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertEqual(replies, [false, true])
        XCTAssertEqual(startedArgs, [[PermissionReset.requestScreenCaptureArgument]])
        XCTAssertEqual(grants, 1)
        XCTAssertEqual(app.pinManager.count, 0)
    }

    @MainActor
    func testReentrancyGuardPreventsDuplicatePromptsOnRapidOrNestedQuit() async throws {
        let fixture = try PinAnnotationFixture {
            $0.language = .zhHans
            $0.pinHistoryLimit = 5
            $0.askBeforeSave = false
        }
        defer { fixture.cleanUp() }
        let app = fixture.app
        let image = try makeImage(width: 32, height: 24)
        await enqueueFailedSave(in: app, image: image, config: fixture.config, filename: "reentrant.png", directory: fixture.directory)

        let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
        var confirmCalls = 0
        var nestedReply: NSApplication.TerminateReply?
        let prompted = expectation(description: "Single confirmation shown")
        delegate.quitReply = { _, _ in }
        delegate.confirmForceQuit = { _ in
            confirmCalls += 1
            nestedReply = delegate.applicationShouldTerminate(NSApp)
            prompted.fulfill()
            return false
        }

        // Two rapid synchronous failed quits before the run-loop turn must coalesce into
        // a single confirmation prompt (superseding the stale queued prompt), and a nested
        // quit while the alert is showing must be rejected immediately.
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        await fulfillment(of: [prompted], timeout: 3)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(confirmCalls, 1)
        XCTAssertEqual(nestedReply, .terminateCancel)
    }

    @MainActor
    func testSystemPowerOffSkipsBlockingAlertResetsAfterCancelAndUnregistersObserverOnDeinit() async throws {
        let fixture = try PinAnnotationFixture {
            $0.language = .zhHans
            $0.pinHistoryLimit = 5
        }
        defer { fixture.cleanUp() }
        let app = fixture.app
        XCTAssertTrue(app.pinManager.createPin(cgImage: try makeImage(width: 32, height: 24), backingScale: 1, preferredScreenOriginAppKit: nil, config: fixture.config))
        app.pinManager.history.canWrite = { _ in false }

        weak var weakDelegate: AirSnipAppDelegate?
        do {
            let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
            weakDelegate = delegate
            var confirmCalls = 0
            let powerOffReplied = expectation(description: "Power-off quit replied false without blocking alert")
            delegate.quitReply = { _, ok in
                XCTAssertFalse(ok)
                powerOffReplied.fulfill()
            }
            delegate.confirmForceQuit = { _ in
                confirmCalls += 1
                return false
            }
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willPowerOffNotification, object: NSWorkspace.shared)
            XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
            await fulfillment(of: [powerOffReplied], timeout: 3)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(confirmCalls, 0, "System power-off must never present blocking force-quit alert")

            // After a cancelled shutdown, a subsequent user-initiated quit MUST still offer the escape hatch!
            let manualPrompted = expectation(description: "Subsequent manual quit still shows force-quit confirmation")
            delegate.quitReply = { _, _ in }
            delegate.confirmForceQuit = { _ in
                confirmCalls += 1
                manualPrompted.fulfill()
                return false
            }
            XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
            await fulfillment(of: [manualPrompted], timeout: 3)
            XCTAssertEqual(confirmCalls, 1)
        }
        XCTAssertNil(weakDelegate, "AirSnipAppDelegate must not leak via willPowerOffNotification observer")
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willPowerOffNotification, object: NSWorkspace.shared)
    }

    @MainActor
    func testRequestRestartClearsRestartArgumentsWhenTerminateDeclines() async throws {
        let fixture = try PinAnnotationFixture {
            $0.language = .zhHans
            $0.pinHistoryLimit = 5
        }
        defer { fixture.cleanUp() }
        let app = fixture.app
        defer { app.pinManager.finishQuit(true) }
        XCTAssertTrue(app.pinManager.createPin(cgImage: try makeImage(width: 32, height: 24), backingScale: 1, preferredScreenOriginAppKit: nil, config: fixture.config))
        app.pinManager.history.canWrite = { _ in false }

        let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
        var triggerCalls = 0
        delegate.triggerTerminate = { triggerCalls += 1 }
        delegate.requestRestart(arguments: [PermissionReset.requestScreenCaptureArgument])
        XCTAssertEqual(triggerCalls, 1)
        XCTAssertNil(delegate.restartArguments, "restartArguments must be cleared if terminate declines re-entry")

        // Subsequent normal quit must not inherit stale restart arguments.
        var capturedPrompt: QuitBlockerPrompt?
        let prompted = expectation(description: "Subsequent normal quit prompt shown")
        delegate.quitReply = { _, _ in }
        delegate.confirmForceQuit = { prompt in
            capturedPrompt = prompt
            prompted.fulfill()
            return false
        }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        await fulfillment(of: [prompted], timeout: 3)
        XCTAssertEqual(capturedPrompt?.isRestart, false)
        XCTAssertEqual(capturedPrompt?.forceButtonTitle, "仍要退出")
    }

    @MainActor
    private func enqueueFailedSave(
        in app: AirSnipAppController,
        image: CGImage,
        config: AirSnipConfig,
        filename: String,
        directory: URL
    ) async {
        let failed = expectation(description: "Save job entered failed state (\(filename))")
        let targetURL = directory.appendingPathComponent(filename)
        let choice = OutputService.SavePanelSelection(url: targetURL, format: .png, smartPngCompression: false, quality: .balanced)
        app.saves.reportFailure = { _, _ in }
        app.saves.writeOriginal = { _, _, completion in
            completion(.failure(CocoaError(.fileWriteNoPermission)))
        }
        app.saves.save(image: image, scale: 1, config: config, forceDialog: true, choose: { _ in choice }) { result in
            if case .failed = result { failed.fulfill() }
        }
        await fulfillment(of: [failed], timeout: 3)
    }

    private func makeImage(width: Int, height: Int) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(ctx.makeImage())
    }
}
