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
        for mode in ["missing", "rejected", "same", "corrupt", "fifo", "valid", "no-gain", "wrong-dpi", "expired"] {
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
            *) exit 99;;
            esac
            """)
            let oxi = try script("oxi", """
            /usr/bin/basename "$7" > '\(log.path)'
            if [ '\(mode)' = 'no-gain' ]; then /bin/cp "$7" "$6"; else /bin/cp '\(final.path)' "$6"; fi
            """)
            if mode == "wrong-dpi" {
                let bytes = PixelBufferRGBA(width: 64, height: 64, rgba: Array(repeating: 255, count: 64 * 64 * 4))
                try ImageEncoder.encode(try XCTUnwrap(bytes.makeCGImage()), format: .png, scale: 1).write(to: final)
            }
            if mode == "expired" { delivery.deadline = { .now() + .milliseconds(100) } }
            delivery.helper = { name in
                XCTAssertEqual(try? Data(contentsOf: target), original)
                return name == "oxipng" ? oxi : (mode == "missing" ? nil : quant)
            }
            let done = expectation(description: mode)
            delivery.save(.encoded(src, width: 64, height: 64, stride: 256, scale: 2), to: target, optimize: true, quality: .balanced,
                          original: { result in
                if case .failure(let error) = result { XCTFail("original: \(error)"); done.fulfill() }
            }, finished: { outcome in
                let replace = !["expired", "no-gain", "wrong-dpi"].contains(mode)
                XCTAssertEqual(outcome, replace ? .replaced(bytes: compact.count) : .keptOriginal, mode)
                XCTAssertEqual(try? Data(contentsOf: target), replace ? compact : original)
                if mode != "expired" {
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

    func testStartupCleanerRemovesOnlyRegisteredUnlockedIdentity() throws {
        let registry = root.appendingPathComponent("registry")
        let live = try ResourceWorkspace(root: root, prefix: "pending-", registry: registry)
        let privateBackup = root.appendingPathComponent("pending-unregistered")
        try FileManager.default.createDirectory(at: privateBackup, withIntermediateDirectories: false)
        let id = UUID(), dir = root.appendingPathComponent("pending-" + id.uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try Data().write(to: dir.appendingPathComponent(".isnip-owner"))
        var st = stat()
        XCTAssertEqual(lstat(dir.path, &st), 0)
        let record = ResourceWorkspace.Registration(root: root, prefix: "pending-", id: id, device: st.st_dev, inode: st.st_ino)
        try JSONEncoder().encode(record).write(to: registry.appendingPathComponent(id.uuidString + ".json"))
        ResourceWorkspace.cleanOrphans(in: registry)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: privateBackup.path))
    }
}
