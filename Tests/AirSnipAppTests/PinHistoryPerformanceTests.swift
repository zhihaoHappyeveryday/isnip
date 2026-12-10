import AppKit
import Carbon
import Darwin
import ImageIO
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
                app.saves.writeOriginal = { _, _, original in complete = original }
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
    func testColdPinShortcutF3AndNormalQuitAcrossProcesses() async throws {
        let env = ProcessInfo.processInfo.environment
        let producerKey = "ISNIP_3A_COLD_PRODUCER_BOARD"
        let pasteAcknowledgement = "ISNIP_3A_COLD_PASTE_ACK"
        let large = env["ISNIP_PIN_JOINT_4K"] == "1"
        let application = NSApplication.shared
        if let name = env[producerKey] {
            let board = NSPasteboard(name: .init(name))
            let fixture = try PinAnnotationFixture(pasteboard: board)
            // The consumer owns the named board and reads it after this host exits.
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let app = fixture.app
            let idle = PinIdleClock()
            fixture.enableShrunkenSpill(schedulingWith: idle.schedule)
            let scale = fixture.screen.backingScaleFactor * 2
            let (pin, assetID, snapshot) = try autoreleasepool {
                let image = try jointPinImage(large: large)
                let document = AnnotationDocument()
                let style = AnnotationStyle(color: RGBAColor(r: 30, g: 70, b: 200), lineWidth: 3)
                document.add(AnnotationObject(style: style, kind: .line(from: ASPoint(12, 16), to: ASPoint(100, 18))))
                document.add(AnnotationObject(style: style, kind: .line(from: ASPoint(10, 40), to: ASPoint(110, 42))))
                document.undo()
                let state = PinAnnotationState(baseImage: image, pixelsPerPoint: CGSize(width: scale, height: scale),
                                               document: document.snapshot)
                let pin = try XCTUnwrap(app.pinManager.reservePin(cgImage: image, backingScale: scale,
                                                                  preferredScreenOriginAppKit: nil, config: fixture.config,
                                                                  annotationState: state))
                pin.show()
                return (pin, state.assetID, state.document)
            }
            idle.advance(by: 2_500)
            await fixture.drainPinWriter()
            let path = try XCTUnwrap(pin.originalLease?.raster.url)
            XCTAssertTrue(pin.window.isVisible)
            let before = board.changeCount
            let keyStart = DispatchTime.now()
            try pressPinKey(pin, kVK_ANSI_C, "c", modifiers: .command)
            let returned = elapsedMS(since: keyStart)
            XCTAssertEqual(board.changeCount, before + 1)
            XCTAssertEqual(app.deferredClipboard.borrow(from: board)?.annotation?.recipe.assetID, assetID)
            let loopBack = await withCheckedContinuation { done in
                DispatchQueue.main.async { done.resume(returning: self.elapsedMS(since: keyStart)) }
            }
            pin.closeSelf()
            XCTAssertTrue(FileManager.default.fileExists(atPath: path.path), "The copy owns the lease, not the source window")
            app.readClipboardOffer = { _, _, _ in XCTFail("Immediate F3 must not request the public PNG"); return nil }
            let f3Start = DispatchTime.now()
            await fixture.pressF3()
            application.updateWindows()
            CATransaction.flush()
            let f3 = elapsedMS(since: f3Start)
            let restored = try XCTUnwrap(app.pinManager.windows.first)
            XCTAssertTrue(restored.window.isVisible)
            XCTAssertEqual(restored.pinAnnotationState?.assetID, assetID)
            XCTAssertEqual(restored.pinAnnotationState?.document, snapshot)
            XCTAssertEqual(restored.backingScale, scale)
            if let ack = env[pasteAcknowledgement] {
                try await waitForPinBench("Independent consumer pulled the live PNG") { FileManager.default.fileExists(atPath: ack) }
            }

            let delegate = AirSnipAppDelegate(controller: app, supervisor: HelperSupervisor())
            let quit = expectation(description: "Normal quit fulfills the copied PNG")
            delegate.quitReply = { _, saved in XCTAssertTrue(saved); quit.fulfill() }
            let quitting = DispatchTime.now()
            XCTAssertEqual(delegate.applicationShouldTerminate(application), .terminateLater)
            await fulfillment(of: [quit], timeout: 12)
            XCTAssertEqual(app.pinManager.count, 0)
            XCTAssertEqual(board.changeCount, before + 1)
            try reportPinBench("S25-COLD-KEY", [
                "large": large, "key_begin_ns": keyStart.uptimeNanoseconds, "return_ms": returned,
                "main_loop_ms": loopBack, "presented_f3_ms": f3, "quit_ms": elapsedMS(since: quitting),
                "version_delta": board.changeCount - before, "live_reader": env[pasteAcknowledgement] != nil
            ])
            return
        }

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let before = board.changeCount
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "AirSnipAppTests.PinHistoryPerformanceTests/testColdPinShortcutF3AndNormalQuitAcrossProcesses",
                           Bundle(for: Self.self).bundlePath]
        var childEnv = env
        childEnv[producerKey] = board.name.rawValue
        let live = env["ISNIP_PIN_JOINT_LIVE_PASTE"] == "1"
        let ack = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        if live { childEnv[pasteAcknowledgement] = ack.path }
        defer { try? FileManager.default.removeItem(at: ack) }
        child.environment = childEnv
        let exited = expectation(description: "Cold-pin producer process exited")
        child.terminationHandler = { _ in exited.fulfill() }
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        if live {
            try await waitForPinBench("The hotkey announced a PNG version", interval: .milliseconds(2)) {
                board.changeCount == before + 1 && board.availableType(from: [.png]) == .png
            }
        } else {
            await fulfillment(of: [exited], timeout: 25)
        }
        let started = DispatchTime.now()
        let png = try XCTUnwrap(board.data(forType: .png))
        let obtained = DispatchTime.now()
        if live {
            try Data().write(to: ack)
            await fulfillment(of: [exited], timeout: 25)
        }
        guard !child.isRunning else { return }
        XCTAssertEqual(child.terminationStatus, 0)
        XCTAssertEqual(board.changeCount, before + 1)
        XCTAssertEqual(board.pasteboardItems?.map(\.types), [[.png]])
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let restored = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let expected = try jointPinImage(large: large)
        XCTAssertEqual(PixelBufferRGBA(cgImage: restored), PixelBufferRGBA(cgImage: expected))
        let scale = try XCTUnwrap(NSScreen.main).backingScaleFactor * 2
        XCTAssertEqual(try XCTUnwrap(PNGGeometry(source: source)).dpiX, ImageEncoder.dpiForBackingScale(scale), accuracy: 0.02)
        try reportPinBench("S25-COLD-PASTE", [
            "large": large, "live_reader": live, "read_begin_ns": started.uptimeNanoseconds,
            "obtained_ns": obtained.uptimeNanoseconds, "bytes": png.count
        ])
    }

    private func jointPinImage(large: Bool) throws -> CGImage {
        if large { return try resident4K(seed: 8) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 256, height: 192, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.78, green: 0.2, blue: 0.5, alpha: 0.5)
        context.fill(CGRect(x: 22, y: 30, width: 190, height: 110))
        return try XCTUnwrap(context.makeImage())
    }

    @MainActor
    func testA2RealWindowResidency() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["ISNIP_RUN_PIN_BENCH"] == "1", "Opt-in 20×4K WindowServer benchmark")
        let fixture = try PinAnnotationFixture {
            $0.pinMaxCount = 20
            $0.pinHistoryLimit = 2
        }
        defer { fixture.cleanUp() }
        let manager = fixture.app.pinManager
        manager.coldRevealParallelism = Int(environment["ISNIP_PIN_REVEAL_PARALLELISM"] ?? "") ?? 1
        let relief = environment["ISNIP_PIN_HEAP_RELIEF"].flatMap(PinHeapTrial.Target.init).map(PinHeapTrial.init)
        let probeInteraction = environment["ISNIP_PIN_RELIEF_OVERLAP"] == "1"
        let rounds = environment["ISNIP_PIN_FIRST_ROUND_ONLY"] == "1" ? 1 : 3
        if probeInteraction { await LocalVisionOCR.prewarm(languagePreference: "en").value }
        markPinBench("idle")
        try await Task.sleep(for: .milliseconds(250))
        let idle = try pinFootprint()
        var inputs: [WeakRaster] = []
        for index in 0..<20 {
            try autoreleasepool {
                let image = try resident4K(seed: index)
                inputs.append(WeakRaster(image))
                XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 2, preferredScreenOriginAppKit: nil, config: fixture.config))
            }
        }
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(manager.windows.filter { $0.window.isVisible }.count, 20)
        let hot = try pinFootprint()

        let writer = DispatchSemaphore(value: 0)
        manager.annotationCompressionQueue.async { writer.wait() }
        markPinBench("spill-1")
        manager.changeVisibility(.hideAll)
        XCTAssertEqual(manager.hiddenCount, 20)
        XCTAssertTrue(manager.windows.allSatisfy { !$0.window.isVisible })
        let pending = try pinFootprint()
        let spillStart = DispatchTime.now()
        writer.signal()
        await fixture.drainPinWriter()
        let spillMS = elapsedMS(since: spillStart)
        let urls = fixture.coldPinFiles()
        XCTAssertEqual(urls.count, 20)
        try await waitForPinBench("Drop all original 4K providers") { inputs.allSatisfy { $0.image == nil } }
        let disk = try urls.reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        let diskAllocated = try urls.reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize ?? 0) }

        var firstTimes: [Double] = [], batchTimes: [Double] = [], installedMS: [[Double]] = []
        var presentMS: [[Double]] = [], frameGaps: [[Double]] = []
        var coldRounds: [[[String: UInt64]]] = []
        var shownRounds: [[String: UInt64]] = []
        var maxReads: [Int] = []
        var actionProbe: [String: Double] = [:]
        var first: [String: UInt64] = [:]
        for cycle in 0..<rounds {
            let collideWithInput = probeInteraction && cycle == rounds - 1
            try await waitForPinBench("No outstanding reveal deliveries") { manager.pendingRevealReads == 0 }
            markPinBench("cold-\(cycle + 1)")
            let cooledAt = ContinuousClock.now
            let quiet = collideWithInput ? nil : relief?.submit(after: .milliseconds(40))
            var samples: [[String: UInt64]] = []
            for offset in [200, 1_000, 5_000] {
                try await Task.sleep(until: cooledAt + .milliseconds(offset), clock: .continuous)
                samples.append(try pinFootprint())
            }
            coldRounds.append(samples)

            var times: [Double] = [], drawn: [Double] = [], gaps: [Double] = []
            var seen = Set<Int>()
            var peakReads = 0
            markPinBench("reveal-\(cycle + 1)")
            let start = DispatchTime.now()
            manager.onHiddenPinCountChanged = {
                guard manager.hiddenCount < 20, times.count < 20 - manager.hiddenCount else { return }
                times.append(self.elapsedMS(since: start))
                peakReads = max(peakReads, manager.pendingRevealReads)
                if cycle == 0, times.count == 1 { first = (try? self.pinFootprint()) ?? [:] }
            }
            defer { manager.onHiddenPinCountChanged = nil }
            quiet?.cancel() // New input replaces a pressure attempt that hasn't started.
            let started = DispatchSemaphore(value: 0)
            let competing = collideWithInput ? relief?.submit(after: .nanoseconds(0), started: started) : nil
            if competing != nil {
                // Only the overlap trial waits for entry, not for pressure relief to finish.
                _ = autoreleasepool { started.wait(timeout: .now() + .milliseconds(20)) }
            }
            let inputAt = DispatchTime.now()
            let ocr = collideWithInput ? Task {
                let image = try fixture.whiteImage(width: 480, height: 96)
                let start = DispatchTime.now()
                _ = try await LocalVisionOCR.recognizeInBackground(cgImage: image, languagePreference: "en", detectBarcodes: false)
                return self.elapsedMS(since: start)
            } : nil
            manager.changeVisibility(.showAll)
            peakReads = max(peakReads, manager.pendingRevealReads)
            var tick = DispatchTime.now()
            try await waitForPinBench("Paint and order all twenty original windows", interval: .milliseconds(4)) {
                let now = DispatchTime.now()
                gaps.append(elapsedMS(since: tick))
                tick = now
                guard drawn.count < times.count else { return drawn.count == 20 }
                NSApp.updateWindows()
                CATransaction.flush()
                let ordered = Set((NSWindow.windowNumbers(options: [.allSpaces]) ?? []).map(\.intValue))
                for pin in manager.windows where pin.window.isVisible && pin.window.contentView?.needsDisplay == false {
                    let number = pin.window.windowNumber
                    if ordered.contains(number), seen.insert(number).inserted { drawn.append(elapsedMS(since: start)) }
                }
                return drawn.count == 20
            }
            maxReads.append(peakReads)
            if let ocr {
                if let pin = manager.windows.first(where: { $0.window.isVisible }) {
                    let zoomStart = DispatchTime.now()
                    try scrollPin(pin, by: 1, modifiers: [])
                    NSApp.updateWindows()
                    CATransaction.flush()
                    actionProbe["zoom_paint_ms"] = elapsedMS(since: zoomStart)
                }
                actionProbe["ocr_ms"] = try await ocr.value
                actionProbe["input_uptime_ms"] = Double(inputAt.uptimeNanoseconds) / 1_000_000
            }
            markPinBench("shown-\(cycle + 1)")
            shownRounds.append(try pinFootprint())
            XCTAssertEqual(times.count, 20)
            firstTimes.append(try XCTUnwrap(drawn.first))
            batchTimes.append(try XCTUnwrap(drawn.last))
            installedMS.append(times)
            presentMS.append(drawn)
            frameGaps.append(gaps)
            if environment["ISNIP_PIN_BENCH_VMMAP"] == "1" {
                try await Task.sleep(for: .milliseconds(800))
            }
            if cycle + 1 < rounds {
                markPinBench("spill-\(cycle + 2)")
                manager.changeVisibility(.hideAll)
                await fixture.drainPinWriter()
                XCTAssertEqual(fixture.coldPinFiles().count, 20)
            }
        }

        try await waitForPinBench("Release all workspace files after reveal") {
            (try? FileManager.default.contentsOfDirectory(atPath: fixture.coldRoot.path).isEmpty) == true
        }
        var metrics: [String: Any] = [
            "idle": idle, "hot": hot, "pending": pending, "cold_rounds": coldRounds, "shown_rounds": shownRounds, "first": first,
            "disk_bytes": disk, "allocated_bytes": diskAllocated,
            "spill_ms": spillMS, "first_ms": firstTimes, "batch_ms": batchTimes, "installed_ms": installedMS,
            "present_ms": presentMS, "event_loop_gaps_ms": frameGaps,
            "ready_or_reading": maxReads, "reveal_limit": manager.coldRevealParallelism, "heap_relief": relief?.samples ?? [],
            "heap_target": relief?.target.rawValue ?? "none", "interaction_probe": actionProbe,
            "display_scale": fixture.screen.backingScaleFactor, "display_width": fixture.screen.frame.width,
            "display_height": fixture.screen.frame.height
        ]
        if environment["ISNIP_PIN_BENCH_SKIP_TAIL"] == "1" {
            try reportPinBench("A2-REAL", metrics)
            return
        }
        try FileManager.default.removeItem(at: fixture.coldRoot)
        let obstruction = Data("not a directory".utf8)
        try obstruction.write(to: fixture.coldRoot)
        let warm = manager.windows.map { WeakRaster($0.cgImage) }
        manager.changeVisibility(.hideAll)
        await fixture.drainPinWriter()
        let failed = try pinFootprint()
        XCTAssertEqual(try Data(contentsOf: fixture.coldRoot), obstruction)
        let hotReveal = DispatchTime.now()
        manager.changeVisibility(.showAll)
        NSApp.updateWindows()
        CATransaction.flush()
        let hotRevealMS = elapsedMS(since: hotReveal)
        XCTAssertEqual(manager.hiddenCount, 0)
        XCTAssertTrue(zip(manager.windows, warm).allSatisfy { $0.cgImage === $1.image })

        try FileManager.default.removeItem(at: fixture.coldRoot)
        manager.changeVisibility(.hideAll)
        await fixture.drainPinWriter()
        XCTAssertEqual(fixture.coldPinFiles().count, 20)
        manager.history.willEncode = { XCTFail("Quit must store already-validated PNGs without re-encoding") }
        let delegate = AirSnipAppDelegate(controller: fixture.app, supervisor: HelperSupervisor())
        let quit = expectation(description: "Quit after preserving a suffix of cold windows")
        delegate.quitReply = { _, saved in
            XCTAssertTrue(saved)
            quit.fulfill()
        }
        let quitStart = DispatchTime.now()
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        await fulfillment(of: [quit], timeout: 12)
        let quitMS = elapsedMS(since: quitStart)
        XCTAssertEqual(manager.count, 0)
        try await waitForPinBench("Release all leases after quit") { fixture.coldPinFiles().isEmpty }
        XCTAssertEqual(try fixture.historyFiles().filter { $0.pathExtension == "png" }.count, 2)

        metrics["failure_hot"] = failed
        metrics["failure_reveal_ms"] = hotRevealMS
        metrics["after_quit"] = try pinFootprint()
        metrics["quit_ms"] = quitMS
        try reportPinBench("A2-REAL", metrics)
    }

    @MainActor
    func testS25RealPinFileSave() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["ISNIP_RUN_ACTIVE_PIN_BENCH"] == "1", "Opt-in 4K hot and cold file save")
        let spill = environment["ISNIP_PIN_ACTIVE_SPILL"] == "1"
        let fixture = try PinAnnotationFixture {
            $0.askBeforeSave = false
            $0.lastSaveFormat = .png
            $0.smartPngCompression = true
        }
        defer { fixture.cleanUp() }
        let idle = PinIdleClock()
        if spill { fixture.enableShrunkenSpill(schedulingWith: idle.schedule) }
        let scale = fixture.screen.backingScaleFactor * 2
        let pin = try autoreleasepool {
            try XCTUnwrap(fixture.app.pinManager.reservePin(cgImage: resident4K(seed: 8), backingScale: scale,
                                                            preferredScreenOriginAppKit: nil, config: fixture.config))
        }
        pin.show()
        idle.advance(by: 2_500)
        await fixture.drainPinWriter()
        XCTAssertEqual(pin.originalLease != nil, spill)

        let write = isolatedPNGWriter(registry: fixture.directory.appendingPathComponent("owners"))
        let original = expectation(description: "Full original file committed")
        let optimized = expectation(description: "Independent file optimization settled")
        var file: URL?
        var writerMS = 0.0, originalMS = 0.0, optimizedMS = 0.0
        var outcome: PNGOptimizationOutcome?
        let start = DispatchTime.now()
        fixture.app.saves.writeOriginal = { request, _, reply in
            writerMS = self.elapsedMS(since: start)
            XCTAssertEqual(request.image.width, 3840)
            XCTAssertEqual(request.image.height, 2160)
            XCTAssertTrue(request.smartPngCompression)
            write(request, { _, result in
                optimizedMS = self.elapsedMS(since: start)
                outcome = result
                optimized.fulfill()
            }, { result in
                originalMS = self.elapsedMS(since: start)
                file = try? result.get()
                reply(result)
                original.fulfill()
            })
        }
        try pressPinKey(pin, kVK_ANSI_S, "s", modifiers: .command)
        let returnMS = elapsedMS(since: start)
        await fulfillment(of: [original, optimized], timeout: 20, enforceOrder: true)
        XCTAssertNil(pin.originalLease)
        let geometry = try XCTUnwrap(PNGGeometry(XCTUnwrap(file)))
        XCTAssertEqual(geometry.width, 3840)
        XCTAssertEqual(geometry.height, 2160)
        XCTAssertEqual(geometry.dpiX, ImageEncoder.dpiForBackingScale(scale), accuracy: 0.02)
        try reportPinBench("S25-PIN-SAVE", [
            "spill": spill, "return_ms": returnMS, "writer_ms": writerMS, "original_ms": originalMS,
            "optimized_ms": optimizedMS, "outcome": String(describing: XCTUnwrap(outcome))
        ])
    }

    @MainActor
    func testS25RealShrunkenWindowResidency() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["ISNIP_RUN_ACTIVE_PIN_BENCH"] == "1", "Opt-in shrunken 20×4K windows")
        let fixture = try PinAnnotationFixture { $0.pinMaxCount = 20 }
        defer { fixture.cleanUp() }
        let manager = fixture.app.pinManager
        let spill = environment["ISNIP_PIN_ACTIVE_SPILL"] == "1"
        let divisor = CGFloat(Int(environment["ISNIP_PIN_SHRINK_DIVISOR"] ?? "") ?? 5)
        let scale = fixture.screen.backingScaleFactor
        if spill {
            fixture.enableShrunkenSpill { delay, work in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
        }
        markPinBench("active-idle")
        let idle = try pinFootprint()
        var inputs: [WeakRaster] = []
        for index in 0..<20 {
            try autoreleasepool {
                let image = try resident4K(seed: index)
                inputs.append(WeakRaster(image))
                XCTAssertTrue(manager.createPin(cgImage: image, backingScale: divisor == 5 ? scale : scale * divisor,
                                                preferredScreenOriginAppKit: nil, config: fixture.config))
                // 20% is reachable through the ordinary zoom floor, without a
                // synthetic frame change or a different source backing scale.
                if divisor == 5, let pin = manager.windows.last {
                    for _ in 0..<32 where pin.zoomScale > 0.2 { try scrollPin(pin, by: -1, modifiers: []) }
                    XCTAssertEqual(pin.zoomScale, 0.2)
                }
            }
        }
        let frames = manager.windows.map(\.window.frame)
        let numbers = manager.windows.map(\.window.windowNumber)
        let displayPixels = manager.windows.compactMap { pin in
            pin.window.contentView?.convertToBacking(pin.window.convertFromScreen(pin.projectedImageFrame)).integral.size
        }
        let key = NSApp.keyWindow
        NSApp.updateWindows()
        CATransaction.flush()
        markPinBench("active-hot")
        let hot = try pinFootprint()
        let start = DispatchTime.now()
        if spill {
            try await waitForPinBench("Drop the original providers after the real idle deadline", timeout: .seconds(120)) {
                inputs.allSatisfy { $0.image == nil } && manager.windows.allSatisfy { $0.originalLease != nil }
            }
        } else {
            let hold = Int(environment["ISNIP_PIN_HOT_HOLD_MS"] ?? "") ?? 2_700
            try await Task.sleep(for: .milliseconds(hold))
            XCTAssertTrue(inputs.allSatisfy { $0.image != nil })
        }
        let settledMS = elapsedMS(since: start)
        try await Task.sleep(for: .milliseconds(200))
        markPinBench("active-settled")
        let settled = try pinFootprint()
        XCTAssertEqual(manager.windows.map(\.window.frame), frames)
        XCTAssertEqual(manager.windows.map(\.window.windowNumber), numbers)
        XCTAssertEqual(manager.visibleCount, 20)
        XCTAssertTrue(manager.windows.allSatisfy(\.window.isVisible))
        XCTAssertTrue(NSApp.keyWindow === key)
        let disk = try fixture.coldPinFiles().reduce(0) {
            $0 + (try $1.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize ?? 0)
        }
        if environment["ISNIP_PIN_BENCH_VMMAP"] == "1" {
            try await Task.sleep(for: .milliseconds(800))
        }
        var inputMS: [Double] = [], drawMS: [Double] = [], sharpMS: [Double] = []
        markPinBench("active-zoom")
        for pin in manager.windows {
            let start = DispatchTime.now()
            try scrollPin(pin, by: 1, modifiers: [])
            inputMS.append(elapsedMS(since: start))
            NSApp.updateWindows()
            CATransaction.flush()
            drawMS.append(elapsedMS(since: start))
            try await waitForPinBench("The original replaces the bridge", interval: .milliseconds(2)) { pin.originalLease == nil }
            NSApp.updateWindows()
            CATransaction.flush()
            sharpMS.append(elapsedMS(since: start))
        }
        try reportPinBench("S25-SHRUNKEN", [
            "spill": spill, "divisor": divisor, "idle": idle, "hot": hot, "settled": settled, "settle_ms": settledMS,
            "original_RGBA_bytes": manager.count * 3840 * 2160 * 4,
            "display_RGBA_bytes_without_stride": displayPixels.reduce(0) { $0 + Int($1.width * $1.height) * 4 },
            "display_pixel_width": displayPixels.first?.width ?? 0, "display_pixel_height": displayPixels.first?.height ?? 0,
            "disk_allocated_bytes": disk, "display_scale": scale, "frame_width": frames.first?.width ?? 0,
            "frame_height": frames.first?.height ?? 0, "input_return_ms": inputMS, "first_paint_ms": drawMS, "sharp_paint_ms": sharpMS
        ])
    }

    @MainActor
    func testA2RealClipboardDraftResidency() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ISNIP_RUN_PIN_BENCH"] == "1", "Opt-in 4K F3 benchmark")
        let fixture = try PinAnnotationFixture()
        defer { fixture.cleanUp() }
        let idle = try pinFootprint()
        let asset = try autoreleasepool {
            let base = try resident4K(seed: 1)
            let image = try resident4K(seed: 2)
            let document = AnnotationDocument()
            document.add(AnnotationObject(style: AnnotationStyle(color: RGBAColor(r: 255, g: 0, b: 0), lineWidth: 3),
                                          kind: .line(from: ASPoint(12, 16), to: ASPoint(150, 16))))
            let state = PinAnnotationState(baseImage: base, pixelsPerPoint: CGSize(width: 2, height: 2), document: document.snapshot)
            let session = fixture.app.makeSessionCoordinator(mode: .normalCapture)
            session.copyOutput?(PinAnnotationOutput(image: image, state: state), 2)
            return WeakRaster(base)
        }
        let pending = try pinFootprint()
        await fixture.drainPinWriter()
        try await waitForPinBench("Release copied base pixels") { asset.image == nil }
        let cold = try pinFootprint()
        let file = try XCTUnwrap(fixture.coldPinFiles().first)
        let disk = try XCTUnwrap(file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let revision = fixture.board.changeCount
        let start = DispatchTime.now()
        await fixture.pressF3()
        let f3MS = elapsedMS(since: start)
        let pin = try XCTUnwrap(fixture.app.pinManager.windows.first)
        let visible = try pinFootprint()
        XCTAssertTrue(pin.window.isVisible)
        XCTAssertEqual(pin.cgImage.width, 3840)
        XCTAssertNotNil(pin.pinAnnotationState)
        let editStart = DispatchTime.now()
        let editor = try await fixture.reopenAfterDecoding(pin)
        let editMS = elapsedMS(since: editStart)
        try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
        try editor.key(kVK_ANSI_Z, "z", modifiers: [.command, .shift])
        try editor.key(kVK_Escape, "\u{1b}")
        XCTAssertEqual(fixture.board.changeCount, revision)
        try await waitForPinBench("F3 consumed the lease") { fixture.coldPinFiles().isEmpty }
        try reportPinBench("A2-F3", ["idle": idle, "pending": pending, "cold": cold, "visible": visible,
                                     "after_editor": pinFootprint(), "disk_bytes": disk, "f3_ms": f3MS, "editor_ms": editMS])
    }

    private final class WeakRaster {
        weak var image: CGImage?
        init(_ image: CGImage) { self.image = image }
    }

    private func resident4K(seed: Int) throws -> CGImage {
        let width = 3840, height = 2160
        let bytes = width * height * 4
        guard let memory = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              memory != MAP_FAILED else { throw POSIXError(.ENOMEM) }
        guard let provider = CGDataProvider(dataInfo: nil, data: memory, size: bytes, releaseData: { _, data, size in
            munmap(UnsafeMutableRawPointer(mutating: data), size)
        }) else {
            munmap(memory, bytes)
            throw CocoaError(.fileReadUnknown)
        }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: memory, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: space, bitmapInfo: info.rawValue))
        context.setFillColor(red: 0.88, green: 0.91, blue: 0.95, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for y in stride(from: 20, to: height, by: 44) {
            let shade = CGFloat((y / 44 + seed) % 19) / 24
            for (index, x) in stride(from: 18, to: width, by: 154).enumerated() {
                context.setFillColor(red: shade, green: CGFloat(index % 7) / 8, blue: 0.46, alpha: 1)
                context.fill(CGRect(x: x, y: y, width: 40 + (index * 9 + y + seed) % 105, height: 12))
            }
        }
        context.flush()
        return try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                    bytesPerRow: width * 4, space: space, bitmapInfo: info, provider: provider,
                                    decode: nil, shouldInterpolate: true, intent: .defaultIntent))
    }

    @MainActor
    private func waitForPinBench(_ label: String, interval: Duration = .milliseconds(20), timeout: Duration = .seconds(12),
                                 until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            _ = try XCTUnwrap(ContinuousClock.now < deadline ? true : nil, label)
            try await Task.sleep(for: interval)
        }
    }

    private func markPinBench(_ phase: String) {
        let stamp = "\(getpid()) \(phase) \(DispatchTime.now().uptimeNanoseconds)"
        if let path = ProcessInfo.processInfo.environment["ISNIP_PIN_BENCH_PHASE_FILE"] {
            try? Data(stamp.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        print("[PIN-PHASE] \(stamp)")
        fflush(stdout)
    }

    private func pinFootprint() throws -> [String: UInt64] {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        guard status == 0 else { throw POSIXError(.EIO) }
        var memory = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let memoryStatus = withUnsafeMutablePointer(to: &memory) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard memoryStatus == KERN_SUCCESS else { throw POSIXError(.EIO) }
        var sample = ["phys": usage.ri_phys_footprint, "rss": usage.ri_resident_size,
                      "peak": usage.ri_lifetime_max_phys_footprint, "compressed": memory.compressed,
                      "internal": memory.internal, "external": memory.external, "reusable": memory.reusable,
                      "cpu_ticks": usage.ri_user_time + usage.ri_system_time, "wakeups": usage.ri_pkg_idle_wkups,
                      "energy_billed": usage.ri_billed_energy, "disk_read_bytes": usage.ri_diskio_bytesread]
        if let pid = ProcessInfo.processInfo.environment["ISNIP_PIN_WS_PID"].flatMap(Int32.init) {
            var server = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &server) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            if status == 0 { sample["windowserver_phys"] = server.ri_phys_footprint }
        }
        return sample
    }

    private func elapsedMS(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }

    private func reportPinBench(_ name: String, _ metrics: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: metrics, options: [.sortedKeys])
        print("[\(name)] \(String(decoding: data, as: UTF8.self))")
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

private final class PinHeapTrial {
    enum Target: String {
        case defaultZone = "default"
        case allZones = "all"
    }

    let target: Target
    private let queue = DispatchQueue(label: "io.zzusec.isnip.test-idle-relief", qos: .background)
    private let lock = NSLock()
    private var results: [[String: UInt64]] = []

    init(_ target: Target) { self.target = target }

    var samples: [[String: UInt64]] { lock.withLock { results } }

    func submit(after delay: DispatchTimeInterval, started: DispatchSemaphore? = nil) -> DispatchWorkItem {
        let work = DispatchWorkItem {
            let before = DispatchTime.now().uptimeNanoseconds
            started?.signal()
            let zone = self.target == .defaultZone ? malloc_default_zone() : nil
            let bytes = malloc_zone_pressure_relief(zone, 24 * 1024 * 1024)
            let after = DispatchTime.now().uptimeNanoseconds
            self.lock.withLock {
                self.results.append(["start_ns": before, "duration_ns": after - before, "reported_bytes": UInt64(bytes)])
            }
        }
        queue.asyncAfter(deadline: .now() + delay, execute: work)
        return work
    }
}
