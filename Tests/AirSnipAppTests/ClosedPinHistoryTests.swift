import AppKit
import XCTest
import AirSnipCore
@testable import AirSnipApp

extension ClosedPinHistory {
    func remember(_ snapshots: [PinSnapshot], historyRoot: URL, closedAt: Date = Date()) {
        for snapshot in snapshots { remember(snapshot, historyRoot: historyRoot, closedAt: closedAt) }
    }

    func remember(_ snapshot: PinSnapshot, historyRoot: URL, closedAt: Date) {
        remember(Transfer(snapshot, ledger: ledger), root: { historyRoot }, closedAt: closedAt)
    }
}

final class ClosedPinHistoryTests: XCTestCase {
    @MainActor
    func testRemountedVolumeKeepsUntrackedDirectoriesOnCloseLimitZeroAndQuit() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let volume = root.appendingPathComponent("volume")
        let offline = root.appendingPathComponent("disconnected")
        let historyRoot = volume.appendingPathComponent(AirSnipConfig.defaultPinHistoryDirectoryName)
        let session = historyRoot.appendingPathComponent(UUID().uuidString)
        let empty = historyRoot.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: session, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: empty, withIntermediateDirectories: false)
        let note = root.appendingPathComponent("external.txt")
        try Data("keep".utf8).write(to: note)
        let link = session.appendingPathComponent("user-link")
        try files.createSymbolicLink(at: link, withDestinationURL: note)

        let config = root.appendingPathComponent("config.json")
        try files.moveItem(at: volume, to: offline)
        let history = ClosedPinHistory(configURL: config)
        await withCheckedContinuation { done in history.finishPendingWrites { done.resume() } }
        try files.moveItem(at: offline, to: volume)
        history.remember([try makeSnapshot(width: 32)], historyRoot: historyRoot)
        await withCheckedContinuation { done in history.finishPendingWrites { done.resume() } }
        let applied = await withCheckedContinuation { done in
            history.updateLimit(to: 0) { done.resume(returning: $0) }
        }
        XCTAssertEqual(applied, 0)
        let saved = await withCheckedContinuation { done in
            history.prepareQuit(count: 0, root: { historyRoot }, date: Date(), snapshot: { _ in nil }) { done.resume(returning: $0) }
        }
        XCTAssertTrue(saved)
        let reopened = ClosedPinHistory(configURL: config)
        await withCheckedContinuation { done in reopened.finishPendingWrites { done.resume() } }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: empty.path), [])
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), note.path)
        XCTAssertEqual(try Data(contentsOf: note), Data("keep".utf8))
    }

    @MainActor
    func testTimestampedFilesRestoreInOrderWithoutOverwritingUserFiles() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("isnip-history-test-\(UUID())")
        let day = root.appendingPathComponent("2026-11-21", isDirectory: true)
        try fileManager.createDirectory(at: day, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }

        let configURL = root.appendingPathComponent("config.json")

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let closedAt = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 21, hour: 19, minute: 3, second: 6
        )))
        let baseName = "isnip-20261121-190306"
        let existingText = day.appendingPathComponent("\(baseName)-3.txt")
        try "keep this file".write(to: existingText, atomically: true, encoding: .utf8)

        let first = try makeSnapshot(width: 32)
        let second = try makeSnapshot(width: 40, text: "new text")
        let third = try makeSnapshot(width: 48)
        let history = ClosedPinHistory(configURL: configURL)
        history.remember([first, second], historyRoot: root, closedAt: closedAt)
        history.remember([third], historyRoot: root, closedAt: closedAt)
        await withCheckedContinuation { done in
            history.finishPendingWrites { done.resume() }
        }

        XCTAssertEqual(Set(try fileManager.contentsOfDirectory(atPath: day.path)), [
            "\(baseName).png", "\(baseName)-2.png", "\(baseName)-2.txt",
            existingText.lastPathComponent, "\(baseName)-4.png"
        ])

        let restarted = ClosedPinHistory(configURL: configURL)
        for expected in [third, second, first] {
            let restored = await restoreLast(from: restarted)
            let snapshot = try XCTUnwrap(restored)
            XCTAssertEqual(snapshot.image.width, expected.image.width)
            XCTAssertEqual(snapshot.originalText, expected.originalText)
        }
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: day.path), [existingText.lastPathComponent])
        XCTAssertEqual(try String(contentsOf: existingText, encoding: .utf8), "keep this file")
    }

    @MainActor
    func testQueuedF3ChecksEligibilityBeforeClipboardAndAgainBeforeDroppingUnreadableHistory() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("config.json")
        let snapshot = try makeSnapshot(width: 42, text: "Recover me")
        await savePin(snapshot, under: root, configURL: configURL)
        let reading = expectation(description: "The first F3 gate passed and history is reading the image")
        let resumeRead = DispatchSemaphore(value: 0)
        let failNextRead = DispatchSemaphore(value: 0)
        let manager = PinManager(pasteboard: board, historyConfigURL: configURL, readHistoryImage: { url in
            guard failNextRead.wait(timeout: .now()) == .success else { return ClosedPinHistory.readImageFile(url) }
            reading.fulfill()
            XCTAssertEqual(resumeRead.wait(timeout: .now() + 5), .success)
            return nil
        }) { _ in root }
        let config = AirSnipConfig()
        let editor = CaptureSessionCoordinator(config: config)
        let filesBefore = try Data(contentsOf: ClosedPinHistory.manifestURL(for: configURL))
        // Stage 1 rejection: no clipboard acceptance, even if a copy is ready.
        await withCheckedContinuation { done in
            manager.restoreLastClosedPin(config: config, canAcceptRestore: { false }, handleClipboard: {
                XCTFail("Rejected F3 consumed clipboard"); return true
            }, completion: { done.resume() })
        }
        failNextRead.signal()
        var requestFinished = false
        var checks = 0
        ToastHUD.dismiss(ToastHUD.show("Reset", kind: .information))
        editor.onSaveImage = { _, _, _, _ in
            let panel = NSPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            let timeout = Timer(timeInterval: 3, repeats: false) { _ in MainActor.assumeIsolated { NSApp.abortModal() } }
            RunLoop.main.add(timeout, forMode: .modalPanel)
            resumeRead.signal()
            NSApp.runModal(for: panel)
            timeout.invalidate()
            panel.close()
            XCTAssertTrue(requestFinished, "History acceptance must run inside the modal panel loop")
            return .cancelled
        }
        manager.restoreLastClosedPin(config: config, canAcceptRestore: {
            checks += 1
            return editor.phase == .editing
        }, completion: {
            requestFinished = true
            if NSApp.modalWindow != nil { NSApp.stopModal() }
        })
        await fulfillment(of: [reading], timeout: 3)
        editor.finishWithSave(image: snapshot.image, scale: 1, forceDialog: true)
        XCTAssertEqual(checks, 2)
        XCTAssertFalse(ToastHUD.isShowing)
        XCTAssertEqual(try Data(contentsOf: ClosedPinHistory.manifestURL(for: configURL)), filesBefore)
        await withCheckedContinuation { done in
            manager.restoreLastClosedPin(config: config, completion: { done.resume() })
        }
        XCTAssertEqual(manager.windows.first?.cgImage.width, 42)
        manager.closeAll()
        await withCheckedContinuation { done in manager.finishHistoryWrites { done.resume() } }
    }

    @MainActor
    func testRestoredBackupAvoidsEncodingButUnavailableCloneAndEditedImageReencode() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = ClosedPinHistory(configURL: root.appendingPathComponent("config.json"))
        var encodes = 0
        history.willEncode = { encodes += 1 }
        let state = try makeSnapshot(width: 48).displayState
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 48, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 1, green: 0.2, blue: 0.1, alpha: 0.5)
        ctx.fill(CGRect(x: 0, y: 0, width: 48, height: 32))
        let original = PinSnapshot(image: try XCTUnwrap(ctx.makeImage()), originalText: "unmodified", displayState: state)
        func close(_ pin: PinSnapshot) async {
            history.remember([pin], historyRoot: root)
            await withCheckedContinuation { done in history.finishPendingWrites { done.resume() } }
        }
        await close(original)
        let restored = await restoreLast(from: history)
        let pin = try XCTUnwrap(restored)
        XCTAssertNotNil(pin.backup)
        await close(pin)
        XCTAssertEqual(encodes, 1)
        // A volume that cannot supply a local clone must deliver independent decoded pixels instead.
        history.makeBackup = { _, _, _ in nil }
        let memory = await restoreLast(from: history)
        let unbacked = try XCTUnwrap(memory)
        XCTAssertNil(unbacked.backup)
        XCTAssertEqual(unbacked.originalText, original.originalText)
        await close(unbacked)
        XCTAssertEqual(encodes, 2)
        XCTAssertEqual(unbacked.image.colorSpace?.name, original.image.colorSpace?.name)
        XCTAssertTrue(PixelBufferRGBA(cgImage: unbacked.image) == PixelBufferRGBA(cgImage: original.image))

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let manager = PinManager(pasteboard: board, historyConfigURL: root.appendingPathComponent("config.json")) { _ in root }
        var editedEncodes = 0
        manager.history.willEncode = { editedEncodes += 1 }
        await withCheckedContinuation { done in manager.restoreLastClosedPin(config: AirSnipConfig(), completion: { done.resume() }) }
        let window = try XCTUnwrap(manager.windows.last)
        window.finishAnnotation(image: try makeSnapshot(width: 37).image, preserveGeometry: true)
        manager.closeAll()
        await withCheckedContinuation { done in manager.finishHistoryWrites { done.resume() } }
        XCTAssertEqual(editedEncodes, 1)
        let edited = await restoreLast(from: manager.history)
        XCTAssertEqual(edited?.image.width, 37)
    }

    @MainActor
    func testTemporaryReadFailureSkipsWithoutConsumingImageTextOrRecoveryRecord() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let configURL = root.appendingPathComponent("config.json")
        var readable = false
        let history = ClosedPinHistory(configURL: configURL, readImage: {
            readable ? ClosedPinHistory.readImageFile($0) : nil
        })
        history.remember([try makeSnapshot(width: 48, text: "Still mine")], historyRoot: root)
        await withCheckedContinuation { done in history.finishPendingWrites { done.resume() } }
        let before = try Data(contentsOf: ClosedPinHistory.manifestURL(for: configURL))
        let rejected = await restoreLast(from: history, expectReadable: false)
        XCTAssertNil(rejected)
        XCTAssertEqual(try Data(contentsOf: ClosedPinHistory.manifestURL(for: configURL)), before)
        readable = true
        let retry = await restoreLast(from: history)
        XCTAssertEqual(retry?.originalText, "Still mine")
    }

    @MainActor
    func testTrimPreservesExternallyReplacedPNGAndText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config.json")
        try await savePin(makeSnapshot(width: 24, text: "mine"), under: root, configURL: config)
        let history = ClosedPinHistory(configURL: config)
        await withCheckedContinuation { done in history.finishPendingWrites { done.resume() } }
        let replacement = Data("User-owned replacement".utf8)
        let paths = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { ["png", "txt"].contains($0.pathExtension) }
        XCTAssertEqual(paths.count, 2)
        for path in paths { try replacement.write(to: path, options: .atomic) }
        await withCheckedContinuation { done in
            history.updateLimit(to: 0) { value in XCTAssertEqual(value, 0); done.resume() }
        }
        for path in paths { XCTAssertEqual(try Data(contentsOf: path), replacement) }
    }

    @MainActor
    func testBlockedDestinationProbeDoesNotBlockF3OrNextCloseRegistration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = ClosedPinHistory(configURL: root.appendingPathComponent("config.json"))
        let started = expectation(description: "Resolving the first history volume")
        let release = DispatchSemaphore(value: 0)
        history.remember(.init(try makeSnapshot(width: 120)), root: {
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            _ = release.wait(timeout: .now() + 5)
            return root
        }, closedAt: Date())
        await fulfillment(of: [started], timeout: 2)
        history.remember([try makeSnapshot(width: 96, text: "new")], historyRoot: root)
        let restored = await restoreLast(from: history)
        XCTAssertEqual(restored?.image.width, 96)
        release.signal()
        await withCheckedContinuation { done in history.finishPendingWrites { done.resume() } }
    }

    @MainActor
    func testLegacyAndMixedManifestSilentlyAutoRepairsPreservingDiskFilesAndValidEntries() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let day = root.appendingPathComponent("2026-11-21", isDirectory: true)
        try fm.createDirectory(at: day, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let configURL = root.appendingPathComponent("config.json")
        let manifestURL = ClosedPinHistory.manifestURL(for: configURL)
        let backupURL = ClosedPinHistory.corruptBackupURL(for: manifestURL)

        // Seed one valid latest-schema pin via normal save so we have a real valid record + file fingerprint.
        let validSnapshot = try makeSnapshot(width: 44, text: "keep-valid")
        await savePin(validSnapshot, under: root, configURL: configURL)
        let validManifestObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        let validRecords = try XCTUnwrap(validManifestObj["records"] as? [[String: Any]])
        XCTAssertEqual(validRecords.count, 1)

        // Create legacy v1.0.5 files on disk and append a legacy record missing `baseName`.
        let legacyID = UUID()
        let legacyImage = day.appendingPathComponent("\(legacyID.uuidString).png")
        let legacyText = day.appendingPathComponent("\(legacyID.uuidString).txt")
        let legacyImageBytes = Data("legacy-png-bytes".utf8)
        let legacyTextBytes = Data("legacy-txt-bytes".utf8)
        try legacyImageBytes.write(to: legacyImage)
        try legacyTextBytes.write(to: legacyText)
        let legacyRecord: [String: Any] = [
            "files": [
                "dayDirectory": day.absoluteString,
                "id": legacyID.uuidString,
                "hasOriginalText": true
            ],
            "displayState": try XCTUnwrap(validRecords[0]["displayState"])
        ]
        let mixedPayload: [String: Any] = [
            "effectiveLimit": 15,
            "records": [legacyRecord, validRecords[0]],
            "filesToRemove": []
        ]
        let originalMixedBytes = try JSONSerialization.data(withJSONObject: mixedPayload)
        try originalMixedBytes.write(to: manifestURL)

        var failures: [ClosedPinHistory.Failure] = []
        let gate = DispatchSemaphore(value: 0)
        let history = ClosedPinHistory(configURL: configURL, limit: 20, beforeLoad: {
            _ = gate.wait(timeout: .now() + 3)
        })
        history.onFailure = { failures.append($0) }
        gate.signal()

        let effectiveLimit = await withCheckedContinuation { done in
            history.readEffectiveLimit { done.resume(returning: $0) }
        }
        XCTAssertEqual(effectiveLimit, 15)
        XCTAssertTrue(failures.isEmpty, "Auto-repair must finish silently without startup warning failure")
        XCTAssertEqual(try Data(contentsOf: backupURL), originalMixedBytes)
        // Legacy files on disk must remain untouched.
        XCTAssertEqual(try Data(contentsOf: legacyImage), legacyImageBytes)
        XCTAssertEqual(try Data(contentsOf: legacyText), legacyTextBytes)
        // Rewritten manifest must contain only the valid latest-schema record and decode cleanly.
        let rewrittenObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        XCTAssertEqual(rewrittenObj["effectiveLimit"] as? Int, 15)
        XCTAssertEqual((rewrittenObj["records"] as? [Any])?.count, 1)

        let restored = await restoreLast(from: history)
        XCTAssertEqual(restored?.image.width, 44)
        XCTAssertEqual(restored?.originalText, "keep-valid")
    }

    @MainActor
    func testCorruptManifestVariantsAndWrongTypeEffectiveLimitAutoRepairWithSingleBackup() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let configURL = root.appendingPathComponent("config.json")
        let manifestURL = ClosedPinHistory.manifestURL(for: configURL)
        let backupURL = ClosedPinHistory.corruptBackupURL(for: manifestURL)

        // Prepare one valid record to reuse in the wrong-type effectiveLimit case.
        await savePin(try makeSnapshot(width: 52, text: "survives-bad-limit"), under: root, configURL: configURL)
        let validObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        let validRecords = try XCTUnwrap(validObj["records"] as? [[String: Any]])

        // 1. Wrong-type effectiveLimit ("20") with valid records -> preserves valid records & uses fallback limit.
        let wrongLimitBytes = try JSONSerialization.data(withJSONObject: [
            "effectiveLimit": "20",
            "records": validRecords,
            "filesToRemove": []
        ])
        try wrongLimitBytes.write(to: manifestURL)
        var failures: [ClosedPinHistory.Failure] = []
        let gate1 = DispatchSemaphore(value: 0)
        let h1 = ClosedPinHistory(configURL: configURL, limit: 12, beforeLoad: { _ = gate1.wait(timeout: .now() + 3) })
        h1.onFailure = { failures.append($0) }
        gate1.signal()
        let lim1 = await withCheckedContinuation { done in h1.readEffectiveLimit { done.resume(returning: $0) } }
        XCTAssertEqual(lim1, 12)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(try Data(contentsOf: backupURL), wrongLimitBytes)
        let restored1 = await restoreLast(from: h1)
        XCTAssertEqual(restored1?.image.width, 52)
        XCTAssertEqual(restored1?.originalText, "survives-bad-limit")

        // 2. Empty object `{}` (missing records/filesToRemove) -> clean empty reset, overwrites single backup.
        let emptyObjBytes = Data("{}".utf8)
        try emptyObjBytes.write(to: manifestURL)
        let gate2 = DispatchSemaphore(value: 0)
        let h2 = ClosedPinHistory(configURL: configURL, limit: 9, beforeLoad: { _ = gate2.wait(timeout: .now() + 3) })
        h2.onFailure = { failures.append($0) }
        gate2.signal()
        let lim2 = await withCheckedContinuation { done in h2.readEffectiveLimit { done.resume(returning: $0) } }
        XCTAssertEqual(lim2, 9)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(try Data(contentsOf: backupURL), emptyObjBytes)

        // 3. Truncated JSON -> clean empty reset, overwrites single backup (no backup file proliferation).
        let truncatedBytes = Data("{\"records\":[".utf8)
        try truncatedBytes.write(to: manifestURL)
        let gate3 = DispatchSemaphore(value: 0)
        let h3 = ClosedPinHistory(configURL: configURL, limit: 11, beforeLoad: { _ = gate3.wait(timeout: .now() + 3) })
        h3.onFailure = { failures.append($0) }
        gate3.signal()
        let lim3 = await withCheckedContinuation { done in h3.readEffectiveLimit { done.resume(returning: $0) } }
        XCTAssertEqual(lim3, 11)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(try Data(contentsOf: backupURL), truncatedBytes)
        let backupMatches = try fm.contentsOfDirectory(atPath: root.path).filter { $0.contains("corrupt") }
        XCTAssertEqual(backupMatches, [backupURL.lastPathComponent])
    }

    @MainActor
    func testAutoRepairFailureFallsBackToManifestUnreadableAndTransientIODoesNotReportSaveLimit() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let configURL = root.appendingPathComponent("config.json")
        let manifestURL = ClosedPinHistory.manifestURL(for: configURL)
        let backupURL = ClosedPinHistory.corruptBackupURL(for: manifestURL)

        // Case 1: Corrupt manifest, but backup destination is occupied by a directory (permission-independent write failure).
        let corruptBytes = Data("{bad json".utf8)
        try corruptBytes.write(to: manifestURL)
        try fm.createDirectory(at: backupURL, withIntermediateDirectories: false)

        let reportedRepairFail = expectation(description: "Reported manifestUnreadable when backup write fails")
        var repairFailures: [ClosedPinHistory.Failure] = []
        let gate1 = DispatchSemaphore(value: 0)
        let h1 = ClosedPinHistory(configURL: configURL, limit: 10, beforeLoad: { _ = gate1.wait(timeout: .now() + 3) })
        h1.onFailure = { failure in
            repairFailures.append(failure)
            if failure == .manifestUnreadable { reportedRepairFail.fulfill() }
        }
        gate1.signal()
        await fulfillment(of: [reportedRepairFail], timeout: 3)
        XCTAssertEqual(repairFailures, [.manifestUnreadable])
        XCTAssertEqual(try Data(contentsOf: manifestURL), corruptBytes)
        // Updating limit while manifest is unreadable still fails and reports .saveLimit specifically.
        let applied = await withCheckedContinuation { done in h1.updateLimit(to: 5) { done.resume(returning: $0) } }
        XCTAssertEqual(applied, 10)
        XCTAssertEqual(repairFailures, [.manifestUnreadable, .saveLimit])

        // Case 2: Transient I/O unreadable (directory placeholder at manifestURL) reports .manifestUnreadable, not .saveLimit.
        try fm.removeItem(at: backupURL)
        try fm.removeItem(at: manifestURL)
        try fm.createDirectory(at: manifestURL, withIntermediateDirectories: false)

        let reportedIO = expectation(description: "Reported manifestUnreadable on EISDIR")
        var ioFailures: [ClosedPinHistory.Failure] = []
        let gate2 = DispatchSemaphore(value: 0)
        let h2 = ClosedPinHistory(configURL: configURL, limit: 10, beforeLoad: { _ = gate2.wait(timeout: .now() + 3) })
        h2.onFailure = { failure in
            ioFailures.append(failure)
            if failure == .manifestUnreadable { reportedIO.fulfill() }
        }
        gate2.signal()
        await fulfillment(of: [reportedIO], timeout: 3)
        XCTAssertEqual(ioFailures, [.manifestUnreadable])
        var isDir: ObjCBool = false
        XCTAssertTrue(fm.fileExists(atPath: manifestURL.path, isDirectory: &isDir) && isDir.boolValue)

        // Verify distinct localized copy for .manifestUnreadable vs .saveLimit.
        let unreadableCopy = PinManager.historyFailureMessage(for: .manifestUnreadable, language: .zhHans)
        let saveLimitCopy = PinManager.historyFailureMessage(for: .saveLimit, language: .zhHans)
        XCTAssertEqual(unreadableCopy.title, "贴图历史暂不可读")
        XCTAssertEqual(unreadableCopy.detail, "请检查目录权限或磁盘状态")
        XCTAssertEqual(saveLimitCopy.title, "无法保存可恢复贴图数")
        XCTAssertNotEqual(unreadableCopy.title, saveLimitCopy.title)
    }

    @MainActor
    func testIdleQuitSkipsManifestRewriteAndPassesUnderUnreadableManifestWhilePreservingAdmissionAndDurability() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let configURL = root.appendingPathComponent("config.json")
        let manifestURL = ClosedPinHistory.manifestURL(for: configURL)

        // Case A: Normal valid manifest, 0 open pins, 0 pending writes -> skips manifest rewrite yet runs ready() + admit().
        await savePin(try makeSnapshot(width: 32), under: root, configURL: configURL)
        let normalHistory = ClosedPinHistory(configURL: configURL)
        await withCheckedContinuation { done in normalHistory.finishPendingWrites { done.resume() } }
        var commitAttempts = 0
        normalHistory.canCommitManifest = {
            commitAttempts += 1
            return false
        }
        var readyCalls = 0
        let attemptA = QuitAttempt()
        let savedA = await withCheckedContinuation { done in
            normalHistory.prepareQuit(count: 0, attempt: attemptA, preparedForCommit: {
                readyCalls += 1
                return true
            }, root: { root }, date: Date(), snapshot: { _ in nil }) { done.resume(returning: $0) }
        }
        XCTAssertTrue(savedA)
        XCTAssertEqual(commitAttempts, 0, "Idle quit must skip unnecessary manifest rewrite")
        XCTAssertEqual(readyCalls, 1, "Idle quit must still invoke preparedForCommit()")
        XCTAssertFalse(attemptA.admit(), "Idle quit must have already admitted the QuitAttempt")

        // Case B: Transient unreadable manifest (EISDIR) with 0 open pins & 0 unadjudicated closes -> passes quit.
        try fm.removeItem(at: manifestURL)
        try fm.createDirectory(at: manifestURL, withIntermediateDirectories: false)
        let unreadableHistory = ClosedPinHistory(configURL: configURL)
        var readyCallsB = 0
        let attemptB = QuitAttempt()
        let savedB = await withCheckedContinuation { done in
            unreadableHistory.prepareQuit(count: 0, attempt: attemptB, preparedForCommit: {
                readyCallsB += 1
                return true
            }, root: { root }, date: Date(), snapshot: { _ in nil }) { done.resume(returning: $0) }
        }
        XCTAssertTrue(savedB)
        XCTAssertEqual(readyCallsB, 1)

        // Case C: Cancelled attempt before commit is rejected on idle path too.
        let paused = expectation(description: "Idle quit reached beforeQuitCommit")
        var resumeCommit: (() -> Void)?
        unreadableHistory.beforeQuitCommit = {
            resumeCommit = $0
            paused.fulfill()
        }
        let attemptC = QuitAttempt()
        let finishedC = expectation(description: "Cancelled idle quit finished")
        var savedC = true
        unreadableHistory.prepareQuit(count: 0, attempt: attemptC, preparedForCommit: { true }, root: { root }, date: Date(), snapshot: { _ in nil }) {
            savedC = $0
            finishedC.fulfill()
        }
        await fulfillment(of: [paused], timeout: 3)
        attemptC.cancel()
        resumeCommit?()
        await fulfillment(of: [finishedC], timeout: 3)
        XCTAssertFalse(savedC)
        unreadableHistory.beforeQuitCommit = { $0() }

        // Case D: Unreadable manifest WITH an open pin or unadjudicated close still vetoes quit.
        let savedOpen = await withCheckedContinuation { done in
            unreadableHistory.prepareQuit(count: 1, attempt: QuitAttempt(), preparedForCommit: { true }, root: { root }, date: Date(), snapshot: { _ in
                try? self.makeSnapshot(width: 24)
            }) { done.resume(returning: $0) }
        }
        XCTAssertFalse(savedOpen, "Open pin under unreadable manifest must still veto quit")

        unreadableHistory.remember([try makeSnapshot(width: 28)], historyRoot: root)
        let savedUnadjudicated = await withCheckedContinuation { done in
            unreadableHistory.prepareQuit(count: 0, attempt: QuitAttempt(), preparedForCommit: { true }, root: { root }, date: Date(), snapshot: { _ in nil }) {
                done.resume(returning: $0)
            }
        }
        XCTAssertFalse(savedUnadjudicated, "Unadjudicated close under unreadable manifest must still veto quit")
    }

    @MainActor
    private func savePin(_ snapshot: PinSnapshot, under root: URL, configURL: URL) async {
        let history = ClosedPinHistory(configURL: configURL)
        history.remember([snapshot], historyRoot: root)
        await withCheckedContinuation { done in history.finishPendingWrites { done.resume() } }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ClosedPinHistory.manifestURL(for: configURL).path))
    }

    private func makeSnapshot(width: Int, text: String? = nil) throws -> PinSnapshot {
        let height = 16
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        let size = CGSize(width: width, height: height)
        let state = PinDisplayState(
            frame: CGRect(origin: .zero, size: size), baseSize: size,
            backingScale: 1, zoomScale: 1, preferredOpacity: 1, effectiveWindowOpacity: 1,
            showBorder: true, isClickThrough: false
        )
        return PinSnapshot(image: image, originalText: text, displayState: state)
    }

    @MainActor
    private func restoreLast(from history: ClosedPinHistory, expectReadable: Bool = true) async -> PinSnapshot? {
        await withCheckedContinuation { done in
            var snapshot: PinSnapshot?
            history.restoreLast(if: { $0 }, accept: { pin in
                snapshot = pin
                return true
            }, completion: { restored, skippedUnreadable in
                XCTAssertEqual(restored, expectReadable)
                XCTAssertEqual(skippedUnreadable, !expectReadable)
                done.resume(returning: snapshot)
            })
        }
    }
}
