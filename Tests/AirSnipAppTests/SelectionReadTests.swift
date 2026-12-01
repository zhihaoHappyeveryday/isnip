import ApplicationServices
import XCTest
@testable import AirSnipApp

final class SelectionReadTests: XCTestCase {
    @MainActor
    func testExpiredReaderKeepsItsPhysicalSlotAndExpiredQueueNeverStarts() async throws {
        let clock = FeedbackTestClock()
        let reads = SelectionReadLane()
        reads.now = { clock.now }
        reads.schedule = clock.schedule
        var started: [pid_t] = []
        var release: CheckedContinuation<String, Error>?
        reads.read = { pid, _ in
            started.append(pid)
            return try await withCheckedThrowingContinuation { release = $0 }
        }
        var errors = 0
        func submit(_ pid: pid_t) {
            reads.submit(pid, passive: false) { result in
                if case .failure(SelectedTextService.SelectionError.slow) = result { errors += 1 }
                else { XCTFail("Expired selection delivered") }
            }
        }
        submit(11)
        while release == nil { await Task.yield() }
        clock.advance(to: 0.5)
        submit(22)
        clock.advance(to: 1)
        release?.resume(returning: "late")
        await Task.yield()
        XCTAssertEqual(started, [11])
        XCTAssertEqual(errors, 2)
    }

    func testSecurityMustBeKnownBeforeReadingTextRangeOrAncestor() throws {
        for (role, subrole, success) in [
            ("AXTextField", "unsupported", true), ("AXTextField", "AXSecureTextField", false),
            ("AXSecureTextField", "unsupported", false), ("AXTextField", "timeout", false),
            ("timeout", "unsupported", false), ("missing", "unsupported", false)
        ] {
            var reads: [String] = []
            let text = try? SelectedTextService.text(focused: "field" as CFString, deadline: 5, now: { 4 },
                isElement: { _ in true }, attribute: { _, key, _, remaining in
                    XCTAssertGreaterThan(remaining, 0)
                    reads.append(key)
                    let value = key == kAXRoleAttribute ? role : subrole
                    if key == kAXSelectedTextAttribute { return "본문" as CFString }
                    if value == "timeout" { throw SelectedTextService.SelectionError.slow }
                    if value == "missing" || value == "unsupported" { return nil }
                    return value as CFString
                })
            XCTAssertEqual(text, success ? "본문" : nil)
            if !success {
                XCTAssertTrue(Set(reads).isDisjoint(with: [kAXSelectedTextAttribute, kAXSelectedTextRangeAttribute, kAXParentAttribute]))
            }
        }
    }
}
