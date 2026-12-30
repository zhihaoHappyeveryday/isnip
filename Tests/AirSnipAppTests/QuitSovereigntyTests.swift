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

        // Create an orphan failed save (simulating a pin whose save failed even after the pin closed).
        let failed = expectation(description: "Save job entered failed state")
        let targetURL = fixture.directory.appendingPathComponent("orphan-failed.png")
        let choice = OutputService.SavePanelSelection(url: targetURL, format: .png, smartPngCompression: false, quality: .balanced)
        app.saves.reportFailure = { _, _ in }
        app.saves.writeOriginal = { _, _, completion in
            completion(.failure(CocoaError(.fileWriteNoPermission)))
        }
        app.saves.save(image: image, scale: 1, config: fixture.config, forceDialog: true, choose: { _ in choice }) { result in
            if case .failed = result { failed.fulfill() }
        }
        await fulfillment(of: [failed], timeout: 3)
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

        let failed = expectation(description: "Save job failed")
        let targetURL = fixture.directory.appendingPathComponent("force-quit-failed.png")
        let choice = OutputService.SavePanelSelection(url: targetURL, format: .png, smartPngCompression: false, quality: .balanced)
        app.saves.reportFailure = { _, _ in }
        app.saves.writeOriginal = { _, _, completion in
            completion(.failure(CocoaError(.fileWriteNoPermission)))
        }
        app.saves.save(image: image, scale: 1, config: fixture.config, forceDialog: true, choose: { _ in choice }) { result in
            if case .failed = result { failed.fulfill() }
        }
        await fulfillment(of: [failed], timeout: 3)

        // Start a real helper subprocess right when the user confirms force-quit
        // to prove executeForceQuit itself cancels and reaps live helper subprocesses.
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
    func testConfirmForceRestartPreservesArgumentsWithoutLeakingAcrossCancelledPrompts() async throws {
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

        // 2. Subsequent normal quit must show "仍要退出", not leaked restart mode.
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

        // 3. Trigger restart again and confirm -> starts & grants RestartWaiter with captured arguments.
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
    func testSystemPowerOffSkipsBlockingAlertAndUnregistersObserverOnDeinit() async throws {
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
            let replied = expectation(description: "Power-off quit replied false without blocking alert")
            delegate.quitReply = { _, ok in
                XCTAssertFalse(ok)
                replied.fulfill()
            }
            delegate.confirmForceQuit = { _ in
                confirmCalls += 1
                return true
            }
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willPowerOffNotification, object: NSWorkspace.shared)
            XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
            await fulfillment(of: [replied], timeout: 3)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(confirmCalls, 0, "System power-off must never present blocking force-quit alert")
        }
        XCTAssertNil(weakDelegate, "AirSnipAppDelegate must not leak via willPowerOffNotification observer")
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willPowerOffNotification, object: NSWorkspace.shared)
    }

    private func makeImage(width: Int, height: Int) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(ctx.makeImage())
    }
}
