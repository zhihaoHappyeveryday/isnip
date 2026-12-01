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
    func testFailedLimitCommitNeverWritesCopyButFailedCopyCannotUndoHistoryOrVetoQuit() async throws {
        try await withHistory([48]) { app, board in
            let manifest = ClosedPinHistory.manifestURL(for: app.configURL)
            let original = try Data(contentsOf: manifest)
            let oldLimit = app.config.pinHistoryLimit
            var writes = 0
            app.preferences.write = { _, _ in writes += 1; throw CocoaError(.fileWriteNoPermission) }
            app.pinManager.history.canCommitManifest = { false }
            await withCheckedContinuation { done in app.updateConfig({ $0.pinHistoryLimit = 0 }) { done.resume() } }
            XCTAssertEqual(try Data(contentsOf: manifest), original)
            XCTAssertEqual(writes, 0); XCTAssertEqual(app.config.pinHistoryLimit, oldLimit)
            app.pinManager.history.canCommitManifest = { true }
            await withCheckedContinuation { done in app.updateConfig({ $0.pinHistoryLimit = 0 }) { done.resume() } }
            XCTAssertEqual(writes, 1); XCTAssertEqual(app.config.pinHistoryLimit, 0)
            XCTAssertEqual(AirSnipConfig.load(from: app.configURL).pinHistoryLimit, oldLimit)
            let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
            let replied = expectation(description: "Only the config copy failed")
            delegate.quitReply = { _, ok in XCTAssertTrue(ok); replied.fulfill() }
            XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
            await fulfillment(of: [replied], timeout: 3)
            let reopened = AirSnipAppController(configURL: app.configURL, pinPasteboard: board)
            await withCheckedContinuation { done in reopened.triggerPinOrRestore { done.resume() } }
            XCTAssertEqual(reopened.config.pinHistoryLimit, 0)
            XCTAssertTrue(reopened.pinManager.windows.isEmpty)
        }
    }

    @MainActor
    func testRestartWaitsForOriginalAndPreparedCopiesAndHonorsEachFailureBoundary() async throws {
        for fault in ["start", "manifest", "signal", "none"] {
            try await withHistory([]) { app, _ in
                let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
                delegate.restartArguments = ["--request-accessibility"]
                var starts = 0, signals = 0, stops = 0
                delegate.startWaiter = { args in
                    starts += 1
                    XCTAssertEqual(args, ["--request-accessibility"])
                    if fault == "start" { throw CocoaError(.executableNotLoadable) }
                    return RestartWaiter(grant: { signals += 1; return fault != "signal" }, stop: { stops += 1 })
                }
                try self.openPin(width: 48, in: app)
                let ready = self.expectation(description: "Preparing history"), proceed = DispatchSemaphore(value: 0)
                app.pinManager.history.beforeWrite = { ready.fulfill(); _ = proceed.wait(timeout: .now() + 3) }
                app.pinManager.history.canCommitManifest = { fault != "manifest" }
                var complete: OutputService.OriginalReply?
                app.saves.writeOriginal = { _, _, _, _, _, _, _, _, original in complete = original }
                app.updateConfig { $0.askBeforeSave = false }
                let pin = try XCTUnwrap(app.pinManager.windows.first)
                pin.savePin()
                let replied = self.expectation(description: "One reply")
                delegate.quitReply = { _, accepted in
                    XCTAssertEqual(accepted, ["signal", "none"].contains(fault))
                    replied.fulfill()
                }
                XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
                XCTAssertEqual(starts, 0)
                complete?(.success(app.configURL.deletingLastPathComponent().appendingPathComponent("image.png")))
                await self.fulfillment(of: [ready], timeout: 3)
                XCTAssertEqual(starts, 0); XCTAssertEqual(app.pinManager.count, 1)
                proceed.signal()
                await self.fulfillment(of: [replied], timeout: 4)
                XCTAssertEqual(starts, 1)
                XCTAssertEqual(signals, ["signal", "none"].contains(fault) ? 1 : 0)
                XCTAssertEqual(stops, fault == "manifest" ? 1 : 0)
                XCTAssertEqual(app.pinManager.count, ["signal", "none"].contains(fault) ? 0 : 1)
            }
        }
    }

    @MainActor
    func testQuitDoesNotWaitForRetiredAssetCleanupAfterManifestCommit() async throws {
        try await withHistory([32]) { app, _ in
            await withCheckedContinuation { done in app.updateConfig({ $0.pinHistoryLimit = 1 }) { done.resume() } }
            try self.openPin(width: 64, in: app)
            let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
            let clock = FeedbackTestClock()
            delegate.quitClock = clock.schedule
            let cleanup = expectation(description: "Removing retired file registration")
            let release = DispatchSemaphore(value: 0)
            var commits = 0
            app.pinManager.history.canCommitManifest = {
                commits += 1
                if commits == 2 { cleanup.fulfill(); _ = release.wait(timeout: .now() + 4) }
                return true
            }
            var replies: [Bool] = []
            let replied = expectation(description: "Finished")
            delegate.quitReply = { _, ok in replies.append(ok); replied.fulfill() }
            XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
            await fulfillment(of: [cleanup], timeout: 3)
            clock.advance(to: 15)
            await fulfillment(of: [replied], timeout: 3)
            release.signal()
            XCTAssertEqual(replies, [true], "Only preservation, not deferred cleanup, can veto quit")
        }
    }

    @MainActor
    func testFirstCloseWaitsForManifestAndUnreadableManifestIsNotReplaced() async throws {
        try await withHistory([]) { app, board in
            let configURL = app.configURL
            let manifest = ClosedPinHistory.manifestURL(for: configURL)
            for effective in [20, 0] {
                var config = app.config
                config.pinHistoryLimit = effective == 0 ? 20 : 0
                try config.save(to: configURL)
                let data = try JSONSerialization.data(withJSONObject: ["effectiveLimit": effective, "records": [], "filesToRemove": []])
                try data.write(to: manifest)
                let gate = DispatchSemaphore(value: 0)
                let cold = AirSnipAppController(configURL: configURL, pinPasteboard: board, pinHistoryCloseTime: Date.init,
                                               beforeHistoryLoad: { _ = gate.wait(timeout: .now() + 3) })
                try self.openPin(width: 48, in: cold)
                cold.pinManager.closeAll()
                XCTAssertEqual(cold.pinManager.count, 0)
                gate.signal()
                await withCheckedContinuation { done in cold.triggerPinOrRestore { done.resume() } }
                XCTAssertEqual(cold.pinManager.count, effective == 0 ? 0 : 1)
                XCTAssertEqual(cold.config.pinHistoryLimit, effective)
                await withCheckedContinuation { done in cold.flushPreferences { done.resume() } }
                self.hidePins(in: cold)
                await withCheckedContinuation { done in cold.pinManager.finishHistoryWrites { done.resume() } }
            }
            let oversized = try JSONSerialization.data(withJSONObject: ["effectiveLimit": 500, "records": [], "filesToRemove": []])
            try oversized.write(to: manifest)
            let bounded = AirSnipAppController(configURL: configURL, pinPasteboard: board)
            let actual = await withCheckedContinuation { done in bounded.pinManager.history.readEffectiveLimit { done.resume(returning: $0) } }
            XCTAssertEqual(actual, AirSnipConfig.pinHistoryLimitRange.upperBound)
            await withCheckedContinuation { done in bounded.flushPreferences { done.resume() } }
            let corrupt = Data([0x7b, 0, 1])
            try corrupt.write(to: manifest)
            let cold = AirSnipAppController(configURL: configURL, pinPasteboard: board)
            await withCheckedContinuation { done in cold.updateConfig({ $0.pinHistoryLimit = 7 }) { done.resume() } }
            XCTAssertEqual(try Data(contentsOf: manifest), corrupt)
            XCTAssertNotEqual(cold.config.pinHistoryLimit, 7)
        }
    }

    @MainActor
    func testLatePreferenceCallbackCannotGrantOrReplyTwiceAfterQuitDeadline() async throws {
        try await withHistory([]) { app, _ in
            let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
            delegate.restartArguments = []
            let prepared = expectation(description: "History committed")
            var expire: (() -> Void)?
            delegate.quitClock = { delay, action in
                if delay < 1 { expire = action; prepared.fulfill() }
                return {}
            }
            let release = DispatchSemaphore(value: 0)
            app.preferences.write = { _, _ in _ = release.wait(timeout: .now() + 4) }
            app.updateConfig { $0.showCompletionToast.toggle() }
            var grants = 0, replies = 0
            delegate.startWaiter = { _ in RestartWaiter(grant: { grants += 1; return true }, stop: { XCTFail() }) }
            let done = expectation(description: "Approved once")
            delegate.quitReply = { _, ok in XCTAssertTrue(ok); replies += 1; if replies == 1 { done.fulfill() } }
            XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
            await fulfillment(of: [prepared], timeout: 3)
            expire?()
            await fulfillment(of: [done], timeout: 3)
            release.signal()
            await withCheckedContinuation { done in app.flushPreferences { done.resume() } }
            XCTAssertEqual(grants, 1)
            XCTAssertEqual(replies, 1)
        }
    }

    @MainActor
    func testMountNotificationCleansReleasedWorkspaceAtNewMountButNotImpostor() async throws {
        try await withHistory([]) { app, _ in
            let parent = app.configURL.deletingLastPathComponent(), files = FileManager.default
            let old = parent.appendingPathComponent("mount"), new = parent.appendingPathComponent("remounted")
            let registry = parent.appendingPathComponent("owners")
            try files.createDirectory(at: old, withIntermediateDirectories: false)
            var work: ResourceWorkspace? = try ResourceWorkspace(root: old, prefix: ".isnip-file-", registry: registry)
            let name = try XCTUnwrap(work?.url.lastPathComponent)
            let recordURL = try XCTUnwrap(files.contentsOfDirectory(at: registry, includingPropertiesForKeys: nil).first)
            var record = try JSONDecoder().decode(ResourceWorkspace.Registration.self, from: Data(contentsOf: recordURL))
            record.volumeUUID = "test-volume"
            record.relativeDirectory = name
            try JSONEncoder().encode(record).write(to: recordURL)
            try files.moveItem(at: old, to: new)
            work = nil // the source path is offline at operation end: retain its registration
            let impostor = old.appendingPathComponent(name)
            try files.createDirectory(at: impostor, withIntermediateDirectories: true)
            let cleaned = expectation(description: "Mount triggered background reconciliation")
            app.pinManager.cleanMountedWorkspaces = {
                DispatchQueue.global(qos: .utility).async {
                    ResourceWorkspace.cleanOrphans(in: registry, volume: { path in
                        path.path.hasPrefix(new.path) ? ("test-volume", new) : ("other-volume", old)
                    }, mounts: { [old, new] })
                    cleaned.fulfill()
                }
            }
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didMountNotification, object: NSWorkspace.shared)
            await fulfillment(of: [cleaned], timeout: 3)
            XCTAssertTrue(files.fileExists(atPath: impostor.path))
            XCTAssertFalse(files.fileExists(atPath: new.appendingPathComponent(name).path))
            XCTAssertFalse(files.fileExists(atPath: recordURL.path))
        }
    }

    @MainActor
    func testFirstPinClosedWhileManifestIsUnreadableSurvivesUntilAuthorityReturns() async throws {
        try await withHistory([]) { app, board in
            var config = app.config
            config.pinHistoryLimit = 0
            try config.save(to: app.configURL)
            let manifest = ClosedPinHistory.manifestURL(for: app.configURL)
            let broken = Data("incomplete".utf8)
            try broken.write(to: manifest)
            let reopened = AirSnipAppController(configURL: app.configURL, pinPasteboard: board)
            try self.openPin(width: 39, in: reopened)
            reopened.pinManager.closeAll()
            await withCheckedContinuation { done in reopened.pinManager.finishHistoryWrites { done.resume() } }
            XCTAssertEqual(try Data(contentsOf: manifest), broken)
            let repaired = try JSONSerialization.data(withJSONObject: ["effectiveLimit": 20, "records": [], "filesToRemove": []])
            try repaired.write(to: manifest, options: .atomic)
            await withCheckedContinuation { done in reopened.triggerPinOrRestore { done.resume() } }
            XCTAssertEqual(reopened.pinManager.windows.first?.cgImage.width, 39)
            XCTAssertEqual(reopened.config.pinHistoryLimit, 20)
            self.hidePins(in: reopened)
            await withCheckedContinuation { done in reopened.pinManager.finishHistoryWrites { done.resume() } }
        }
    }

    @MainActor
    func testPreparedQuitCannotRestorePinsTrimmedByANewerHistoryLimit() async throws {
        try await withHistory([32]) { app, _ in
            try self.openPin(width: 64, in: app)
            let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
            let ready = expectation(description: "Publication pending")
            let replied = expectation(description: "Obsolete proposal vetoed")
            var publish: (() -> Void)?
            app.pinManager.history.beforeQuitCommit = { publish = $0; ready.fulfill() }
            delegate.quitReply = { _, success in XCTAssertFalse(success); replied.fulfill() }
            XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
            await fulfillment(of: [ready], timeout: 3)
            await withCheckedContinuation { done in app.updateConfig({ $0.pinHistoryLimit = 0 }) { done.resume() } }
            publish?()
            await fulfillment(of: [replied], timeout: 3)
            let file = ClosedPinHistory.manifestURL(for: app.configURL)
            let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            XCTAssertEqual((manifest["records"] as? [Any])?.count, 0)
            XCTAssertEqual(app.pinManager.count, 1)
        }
    }

    @MainActor
    func testQuitCancelledDuringManifestPreparationDoesNotPublishPreparedState() async throws {
        try await withHistory([32]) { app, _ in
            try self.openPin(width: 64, in: app)
            let url = ClosedPinHistory.manifestURL(for: app.configURL)
            let before = try Data(contentsOf: url)
            let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
            let clock = FeedbackTestClock()
            delegate.quitClock = clock.schedule
            let blocked = expectation(description: "Preparing manifest for publication")
            let resume = DispatchSemaphore(value: 0)
            app.pinManager.history.canCommitManifest = {
                blocked.fulfill()
                _ = resume.wait(timeout: .now() + 4)
                return true
            }
            var answers: [Bool] = []
            delegate.quitReply = { _, result in answers.append(result) }
            XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
            await fulfillment(of: [blocked], timeout: 3)
            clock.advance(to: 11)
            resume.signal()
            await withCheckedContinuation { done in app.pinManager.finishHistoryWrites { done.resume() } }
            XCTAssertEqual(answers, [false])
            XCTAssertEqual(app.pinManager.count, 1)
            XCTAssertEqual(try Data(contentsOf: url), before)
        }
    }

    @MainActor
    func testLateQuitPreparationCannotCommitOrReleaseWaiterForNextAttempt() async throws {
        try await withHistory([]) { app, _ in
            try self.openPin(width: 64, in: app)
            let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
            let clock = FeedbackTestClock()
            delegate.quitClock = clock.schedule
            var continuations: [() -> Void] = []
            let first = self.expectation(description: "Prepared, not committed")
            let next = self.expectation(description: "Next preparation")
            app.pinManager.history.beforeQuitCommit = { resume in
                continuations.append(resume)
                if continuations.count == 1 { first.fulfill() } else { next.fulfill() }
            }
            var released = 0, stopped = 0, started = 0
            delegate.startWaiter = { _ in
                started += 1
                return RestartWaiter(grant: { released += 1; return true }, stop: { stopped += 1 })
            }
            delegate.restartArguments = []
            let replied = self.expectation(description: "Current attempt committed")
            var replies: [Bool] = []
            delegate.quitReply = { _, value in replies.append(value); if value { replied.fulfill() } }
            XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
            await self.fulfillment(of: [first], timeout: 3)
            XCTAssertEqual(started, 1)
            clock.advance(to: 30)
            XCTAssertEqual(replies, [false]); XCTAssertEqual(stopped, 1)
            XCTAssertEqual(app.pinManager.count, 1)
            XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
            await self.fulfillment(of: [next], timeout: 3)
            continuations.forEach { $0() }
            await self.fulfillment(of: [replied], timeout: 3)
            XCTAssertEqual(replies, [false, true])
            XCTAssertEqual(started, 1, "An ordinary quit does not resume a cancelled restart")
            XCTAssertEqual(released, 0)
            XCTAssertEqual(app.pinManager.count, 0)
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
