import AppKit
import XCTest
import AirSnipCore
@testable import AirSnipApp

final class ClosedPinHistoryTests: XCTestCase {
    func testLegacyRegistryMigrationNeverFollowsLinksOrDeletesDirectories() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = root.appendingPathComponent("iSnip Pin History").appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: session, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let config = root.appendingPathComponent("config.json")
        let registry = root.appendingPathComponent("config.pin-history-sessions.json")
        let notes = session.appendingPathComponent("notes.txt")
        let contents = Data("keep me".utf8)
        try contents.write(to: notes)
        func restart() async {
            let history = ClosedPinHistory(configURL: config)
            await withCheckedContinuation { done in history.finishPendingWrites { done.resume() } }
        }
        for data in [try JSONEncoder().encode([session]), Data([0xff])] {
            try data.write(to: registry)
            await restart()
            XCTAssertFalse(files.fileExists(atPath: registry.path))
            XCTAssertEqual(try Data(contentsOf: notes), contents)
        }
        try files.createSymbolicLink(at: registry, withDestinationURL: notes)
        await restart()
        XCTAssertFalse(files.fileExists(atPath: registry.path))
        XCTAssertEqual(try Data(contentsOf: notes), contents)
        try files.createDirectory(at: registry, withIntermediateDirectories: false)
        let child = registry.appendingPathComponent("child")
        try contents.write(to: child)
        await restart()
        XCTAssertEqual(try Data(contentsOf: child), contents)
    }

    @MainActor
    func testRemountedLegacyVolumeSurvivesOrdinaryCloseLimitZeroAndQuit() async throws {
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
        let registry = config.deletingPathExtension().appendingPathExtension("pin-history-sessions.json")
        try JSONEncoder().encode([session, empty]).write(to: registry)
        try files.moveItem(at: volume, to: offline)
        let history = ClosedPinHistory(configURL: config)
        await withCheckedContinuation { done in history.finishPendingWrites { done.resume() } }
        XCTAssertFalse(files.fileExists(atPath: registry.path))
        try files.moveItem(at: offline, to: volume)
        history.remember([try makeSnapshot(width: 32)], historyRoot: historyRoot)
        await withCheckedContinuation { done in history.finishPendingWrites { done.resume() } }
        let applied = await withCheckedContinuation { done in
            history.updateLimit(to: 0, savingConfig: { _ in }) { done.resume(returning: $0) }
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
    func testTimestampedFilesAndLegacyPinsRestoreTogether() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("isnip-history-test-\(UUID())")
        let day = root.appendingPathComponent("2026-11-21", isDirectory: true)
        try fileManager.createDirectory(at: day, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }

        let configURL = root.appendingPathComponent("config.json")
        let legacy = try makeSnapshot(width: 24, text: "legacy text")
        let legacyName = try saveLegacyPin(legacy, in: day, configURL: configURL)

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
            "\(legacyName).png", "\(legacyName).txt",
            "\(baseName).png", "\(baseName)-2.png", "\(baseName)-2.txt",
            existingText.lastPathComponent, "\(baseName)-4.png"
        ])

        let restarted = ClosedPinHistory(configURL: configURL)
        for expected in [third, second, first, legacy] {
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
        let day = root.appendingPathComponent("2026-11-21")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("config.json")
        let snapshot = try makeSnapshot(width: 42, text: "Recover me")
        let name = try saveLegacyPin(snapshot, in: day, configURL: configURL)
        let png = day.appendingPathComponent(name + ".png")
        let original = try Data(contentsOf: png)
        let reading = expectation(description: "The first F3 gate passed and history is reading the image")
        let resumeRead = DispatchSemaphore(value: 0)
        let manager = PinManager(pasteboard: board, historyConfigURL: configURL, readHistoryImage: { url in
            if let image = ClosedPinHistory.readImageFile(url) { return image }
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
        try Data([0]).write(to: png)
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
        try original.write(to: png)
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
    func testLegacyTrimPreservesExternallyReplacedPNGAndText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let day = root.appendingPathComponent("2026-11-21")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config.json")
        let name = try saveLegacyPin(makeSnapshot(width: 24, text: "mine"), in: day, configURL: config)
        let history = ClosedPinHistory(configURL: config)
        await withCheckedContinuation { done in history.finishPendingWrites { done.resume() } }
        let replacement = Data("User-owned replacement".utf8)
        let paths = ["png", "txt"].map { day.appendingPathComponent(name).appendingPathExtension($0) }
        for path in paths { try replacement.write(to: path, options: .atomic) }
        await withCheckedContinuation { done in
            history.updateLimit(to: 0, savingConfig: { _ in }) { value in XCTAssertEqual(value, 0); done.resume() }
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

    private func saveLegacyPin(_ snapshot: PinSnapshot, in day: URL, configURL: URL) throws -> String {
        let id = UUID()
        let baseName = "pin-\(id.uuidString)"
        let bitmap = NSBitmapImageRep(cgImage: snapshot.image)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: day.appendingPathComponent("\(baseName).png"))
        let text = try XCTUnwrap(snapshot.originalText)
        try text.write(to: day.appendingPathComponent("\(baseName).txt"), atomically: true, encoding: .utf8)

        let encoder = JSONEncoder()
        let manifest: [String: Any] = [
            "records": [[
                "files": [
                    "dayDirectory": try JSONSerialization.jsonObject(with: encoder.encode(day), options: .fragmentsAllowed),
                    "id": id.uuidString,
                    "hasOriginalText": true
                ],
                "displayState": try JSONSerialization.jsonObject(with: encoder.encode(snapshot.displayState))
            ]],
            "filesToRemove": []
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: ClosedPinHistory.manifestURL(for: configURL))
        return baseName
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
