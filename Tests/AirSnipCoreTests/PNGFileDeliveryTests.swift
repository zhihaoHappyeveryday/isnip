import CoreGraphics
import Darwin
import XCTest
@testable import AirSnipCore

final class PNGFileDeliveryTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func png(noise: Bool) throws -> Data {
        var bytes = [UInt8](repeating: 255, count: 64 * 64 * 4)
        if noise {
            var state: UInt32 = 37
            for i in bytes.indices where i % 4 != 3 {
                state = state &* 1664525 &+ 1013904223
                bytes[i] = UInt8(state >> 24)
            }
        }
        let cg = try XCTUnwrap(PixelBufferRGBA(width: 64, height: 64, rgba: bytes).makeCGImage())
        return try ImageEncoder.encode(cg, format: .png, scale: 2)
    }

    private func script(_ name: String, _ code: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try ("#!/bin/sh\n" + code).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    func testOriginalPrecedesBothStagesAndOnlyFinalCandidateCanCommit() throws {
        for mode in ["missing", "rejected", "same", "corrupt", "fifo", "valid", "no-gain", "wrong-dpi", "expired", "combined-deadline"] {
            let original = try png(noise: true), compact = try png(noise: false)
            let src = root.appendingPathComponent("private.png"), target = root.appendingPathComponent("delivered.png")
            try original.write(to: src)
            let final = root.appendingPathComponent("small.png")
            try compact.write(to: final)
            let log = root.appendingPathComponent("input")
            let delivery = PNGFileDelivery(supervisor: HelperSupervisor())
            let quant = try script("quant", """
            for arg in "$@"; do
                if [ "$prev" = "--output" ]; then out="$arg"; fi
                prev="$arg"
            done
            case '\(mode)' in
            same) /bin/cp "$prev" "$out";;
            valid) /bin/cp '\(final.path)' "$out";;
            corrupt) /bin/echo broken > "$out";;
            fifo) /usr/bin/mkfifo "$out";;
            expired) /bin/sleep 1;;
            combined-deadline) /bin/sleep 0.5; exit 99;;
            *) exit 99;;
            esac
            """)
            let oxi = try script("oxi", """
            if [ '\(mode)' = 'combined-deadline' ]; then /bin/sleep 0.5; fi
            /usr/bin/basename "$7" > '\(log.path)'
            if [ '\(mode)' = 'no-gain' ]; then /bin/cp "$7" "$6"; else /bin/cp '\(final.path)' "$6"; fi
            """)
            if mode == "wrong-dpi" {
                let bytes = PixelBufferRGBA(width: 64, height: 64, rgba: Array(repeating: 255, count: 64 * 64 * 4))
                try ImageEncoder.encode(try XCTUnwrap(bytes.makeCGImage()), format: .png, scale: 1).write(to: final)
            }
            if mode == "expired" { delivery.deadline = { .now() + .milliseconds(100) } }
            if mode == "combined-deadline" { delivery.deadline = { .now() + .milliseconds(800) } }
            delivery.helper = { name in
                XCTAssertEqual(try? Data(contentsOf: target), original)
                return name == "oxipng" ? oxi : (mode == "missing" ? nil : quant)
            }
            let done = expectation(description: mode)
            delivery.save(.encoded(src, width: 64, height: 64, stride: 256, scale: 2), to: target, optimize: true, quality: .balanced,
                          original: { result in
                if case .failure(let error) = result { XCTFail("original: \(error)"); done.fulfill() }
            }, finished: { outcome in
                let replace = !["expired", "combined-deadline", "no-gain", "wrong-dpi"].contains(mode)
                XCTAssertEqual(outcome, replace ? .replaced(bytes: compact.count) : .keptOriginal, mode)
                XCTAssertEqual(try? Data(contentsOf: target), replace ? compact : original)
                if !["expired", "combined-deadline"].contains(mode) {
                    XCTAssertEqual(try? String(contentsOf: log).trimmingCharacters(in: .newlines),
                                   mode == "valid" ? "quant.png" : "original.png")
                }
                done.fulfill()
            })
            wait(for: [done], timeout: 18)
        }
    }

    func testFinalGateRejectsStaleAliasSaveExternalReplacementDeletionAndInPlaceWrite() throws {
        for mode in ["new version", "external rename", "unlink", "in place", "replace parent", "rename fallback"] {
            let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let alias = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
            let input = root.appendingPathComponent("private.png"), small = root.appendingPathComponent("small.png")
            let original = try png(noise: true), compact = try png(noise: false)
            try original.write(to: input)
            try compact.write(to: small)
            let target = folder.appendingPathComponent("result.png")
            let delivery = PNGFileDelivery(supervisor: HelperSupervisor())
            let oxi = try script("oxi", "/bin/cp '\(small.path)' \"$6\"")
            delivery.helper = { $0 == "oxipng" ? oxi : nil }
            if mode == "rename fallback" {
                try original.write(to: target)
                XCTAssertEqual(chmod(target.path, 0o640), 0)
                delivery.replace = { _, _ in throw CocoaError(.fileWriteUnknown) } }
            let ready = expectation(description: mode), done = expectation(description: "settled")
            let release = DispatchSemaphore(value: 0)
            delivery.beforeFinalCommit = { ready.fulfill(); _ = release.wait(timeout: .now() + 4) }
            let source = PNGSource.encoded(input, width: 64, height: 64, stride: 256, scale: 2)
            delivery.save(source, to: target, optimize: true, quality: .compact, original: { result in
                if case .failure(let error) = result { XCTFail("\(error)") }
            }, finished: { result in
                XCTAssertEqual(result, mode == "rename fallback" ? .replaced(bytes: compact.count) : .keptOriginal)
                done.fulfill()
            })
            wait(for: [ready], timeout: 4)
            switch mode {
            case "new version":
                let saved = expectation(description: "newer save does not wait for old job")
                delivery.save(source, to: alias.appendingPathComponent("result.png"), optimize: false, quality: .compact,
                              original: { result in if case .failure(let e) = result { XCTFail("\(e)") }; saved.fulfill() })
                wait(for: [saved], timeout: 2)
            case "external rename": try original.write(to: target, options: .atomic)
            case "unlink": try FileManager.default.removeItem(at: target)
            case "in place": try Data([42]).write(to: target)
            case "replace parent":
                try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent(UUID().uuidString))
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            default: break
            }
            release.signal()
            wait(for: [done], timeout: 18)
            if mode == "rename fallback" {
                XCTAssertEqual(FileFingerprint(at: target)?.permissions, 0o640)
            } else if !["unlink", "replace parent"].contains(mode) {
                XCTAssertEqual(try Data(contentsOf: target), mode == "in place" ? Data([42]) : original)
            } else { XCTAssertFalse(FileManager.default.fileExists(atPath: target.path)) }
        }
    }

    func testRasterValidationChecksPaletteIndicesAfterUnfiltering() throws {
        // Two-bit indexed PNGs with two palette entries. The second row uses PNG's Up filter.
        let valid = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACAgMAAAAP2OW3AAAABlBMVEUAAAD///+l2Z/dAAAADElEQVR4nGMQYDIAAABoAENr4RHmAAAAAElFTkSuQmCC"
        let invalid = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACAgMAAAAP2OW3AAAABlBMVEUAAAD///+l2Z/dAAAADElEQVR4nGMQYAoAAACIAGNi4Qq7AAAAAElFTkSuQmCC"
        let path = root.appendingPathComponent("indexed.png")
        try XCTUnwrap(Data(base64Encoded: valid)).write(to: path)
        let geometry = try XCTUnwrap(PNGGeometry(path))
        XCTAssertTrue(PNGFileValidation.accepts(path, smallerThan: 200, matching: geometry, valid: { true }))
        try XCTUnwrap(Data(base64Encoded: invalid)).write(to: path)
        XCTAssertFalse(PNGFileValidation.accepts(path, smallerThan: 200, matching: geometry, valid: { true }))
    }

    func testFileAdmissionAndQuitEpochDoNotDependOnClipboardOrHistory() throws {
        let supervisor = HelperSupervisor(), budget = PixelCost.budget
        func file(_ n: Int) -> HelperSupervisor.Ticket? { supervisor.admit(.file(n), deadline: .distantFuture) }
        var tickets = [try XCTUnwrap(file(1))]
        XCTAssertNil(file(budget))
        tickets.append(try XCTUnwrap(file(budget - 1)))
        XCTAssertNil(file(1))
        tickets.removeAll()
        tickets.append(try XCTUnwrap(file(budget + 1)))
        XCTAssertNil(file(1))
        tickets.append(try XCTUnwrap(supervisor.admit(.clipboard, deadline: .distantFuture)))
        supervisor.beginQuit()
        XCTAssertFalse(tickets.contains(where: { $0.valid }))
        XCTAssertNil(file(1))
        let drained = expectation(description: "quit does not wait indefinitely for optional work")
        supervisor.settleQuit(by: .now() + .milliseconds(75)) { drained.fulfill() }
        wait(for: [drained], timeout: 0.5)
        supervisor.cancelQuit()
        XCTAssertNil(file(1))
        XCTAssertFalse(tickets.contains(where: { $0.valid }))
        tickets.removeAll()
        XCTAssertNotNil(file(1))
        XCTAssertNil(PNGFileDelivery.weight(Int.max, 12))
        XCTAssertNil(PixelCost.bytes(width: 2, height: Int.max, stride: 8))
    }

    func testExitedLeaderCannotReleaseTheClipboardSlotWithALiveDescendant() throws {
        let supervisor = HelperSupervisor()
        let pidFile = root.appendingPathComponent("descendant")
        let script = try script("leader", """
        /bin/sleep 20 &
        echo $! > "$1"
        exit 0
        """)
        var ticket = supervisor.admit(.clipboard, deadline: .now() + .seconds(10))
        let ran = supervisor.run(URL(fileURLWithPath: "/bin/sh"), arguments: [script.path, pidFile.path],
                                 ticket: try XCTUnwrap(ticket), until: .now() + .seconds(6))
        XCTAssertFalse(ran)
        ticket = nil
        let idle = expectation(description: "no private process group remains")
        supervisor.whenClipboardIsIdle { idle.fulfill() }
        wait(for: [idle], timeout: 5)
        let child = try XCTUnwrap(Int32(try String(contentsOf: pidFile).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(child, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testModalWorkspaceUsesProcessBirthIdentityWithoutAnOpenMarker() throws {
        let registry = root.appendingPathComponent("registry")
        let live = try ResourceWorkspace(root: root, prefix: "isnip-longshot-png-", registry: registry, ownership: .processLifetime)
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.url.appendingPathComponent(".isnip-owner").path))
        let record = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: registry, includingPropertiesForKeys: nil).first)
        var entry = try JSONDecoder().decode(ResourceWorkspace.Registration.self, from: Data(contentsOf: record))
        let owner = try XCTUnwrap(entry.processOwner)
        ResourceWorkspace.cleanOrphans(in: registry)
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.url.path))

        // A PID reused for a later process cannot keep an orphaned original alive.
        entry.processOwner = .init(pid: owner.pid, seconds: owner.seconds - 1, microseconds: owner.microseconds)
        try JSONEncoder().encode(entry).write(to: record, options: .atomic)
        ResourceWorkspace.cleanOrphans(in: registry)
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
    }

    func testStartupCleanerRemovesOnlyRegisteredUnlockedIdentity() throws {
        let registry = root.appendingPathComponent("registry")
        let live = try ResourceWorkspace(root: root, prefix: "isnip-longshot-png-", registry: registry)
        let privateBackup = root.appendingPathComponent("isnip-longshot-png-unregistered")
        try FileManager.default.createDirectory(at: privateBackup, withIntermediateDirectories: false)
        let id = UUID(), dir = root.appendingPathComponent("isnip-longshot-png-" + id.uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try Data().write(to: dir.appendingPathComponent(".isnip-owner"))
        var st = stat()
        XCTAssertEqual(lstat(dir.path, &st), 0)
        let record = ResourceWorkspace.Registration(root: root, prefix: "isnip-longshot-png-", id: id, device: st.st_dev, inode: st.st_ino)
        try JSONEncoder().encode(record).write(to: registry.appendingPathComponent(id.uuidString + ".json"))
        ResourceWorkspace.cleanOrphans(in: registry)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: privateBackup.path))
    }
}

extension PNGFileDeliveryTests {
    func testPreparedOriginalCopiesOutsideCommitGateWithoutConsumingSourceOrLeakingPrivateMode() throws {
        let bytes = try png(noise: true), other = try png(noise: false)
        let src = root.appendingPathComponent("private.png"), target = root.appendingPathComponent("user.png")
        let ordinary = root.appendingPathComponent("ordinary.png")
        try bytes.write(to: src)
        try other.write(to: ordinary)
        XCTAssertEqual(chmod(src.path, 0o600), 0)
        let stamp = try XCTUnwrap(FileFingerprint(at: src))
        let original = PNGSource.encoded(src, width: 64, height: 64, stride: 256, scale: 2, original: stamp)
        let newer = PNGSource.encoded(ordinary, width: 64, height: 64, stride: 256, scale: 2)
        let delivery = PNGFileDelivery(supervisor: HelperSupervisor())
        let copying = expectation(description: "Uncloneable (cross-volume) input"), resume = DispatchSemaphore(value: 0)
        delivery.cloneOriginal = { source, _ in
            if source == src {
                copying.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 4), .success)
            }
            return false
        }
        let retired = expectation(description: "Old copy cannot replace new original")
        delivery.save(original, to: target, optimize: false, quality: .balanced, original: { result in
            if case .success = result { XCTFail("Stale version was delivered") }
            retired.fulfill()
        })
        wait(for: [copying], timeout: 4)
        func deliver(_ source: PNGSource) {
            let saved = expectation(description: "Atomic original delivered")
            delivery.save(source, to: target, optimize: false, quality: .balanced, original: { result in
                if case .failure(let error) = result { XCTFail("Delivery failed: \(error)") }
                saved.fulfill()
            })
            wait(for: [saved], timeout: 3)
        }
        deliver(newer)
        XCTAssertEqual(try Data(contentsOf: target), other)
        resume.signal()
        wait(for: [retired], timeout: 4)
        XCTAssertEqual(try Data(contentsOf: target), other)
        try FileManager.default.removeItem(at: target)
        delivery.cloneOriginal = { _, _ in false }
        deliver(original)
        XCTAssertEqual(FileFingerprint(at: target)?.permissions, FileFingerprint(at: ordinary)?.permissions)
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        XCTAssertEqual(chmod(target.path, 0o640), 0)
        deliver(original)
        XCTAssertEqual(FileFingerprint(at: target)?.permissions, 0o640)
        XCTAssertEqual(FileFingerprint(at: src), stamp)
        XCTAssertEqual(try Data(contentsOf: src), bytes)
    }
}
