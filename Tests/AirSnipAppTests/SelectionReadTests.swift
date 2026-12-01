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

    @MainActor
    func testDeliveryPastDeadlineCannotBeatTimerAndPassiveReadCannotReplaceManual() async throws {
        let reads = SelectionReadLane()
        var now = 0.0, calls = 0, slow = 0
        reads.now = { now }
        reads.schedule = { _, _ in {} } // Deliberately hold delivery of the expiry timer.
        reads.read = { _, _ in calls += 1; now = 0.501; return "late" }
        let delivered = expectation(description: "manual result checked on delivery")
        reads.submit(17, passive: false) { result in
            if case .failure(SelectedTextService.SelectionError.slow) = result { slow += 1 }
            delivered.fulfill()
        }
        reads.submit(19, passive: true) { _ in XCTFail("Passive read took the result slot") }
        reads.cancel(passiveOnly: true)
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(slow, 1)
    }

    func testAncestorMustBeAuthenticatedWithinTheSameDeadline() throws {
        for gate in ["secure", "timeout", "untrusted"] {
            var now = 2.0, contentReads = 0
            XCTAssertThrowsError(try SelectedTextService.text(focused: "child" as CFString, deadline: 2.5, now: { now },
                isElement: { _ in true }, attribute: { node, key, _, remaining in
                    XCTAssertGreaterThan(remaining, 0)
                    let parent = (node as? String) == "parent"
                    switch key {
                    case kAXRoleAttribute: return (parent ? "AXTextField" : "AXGroup") as CFString
                    case kAXSubroleAttribute:
                        if parent && gate == "untrusted" { throw SelectedTextService.SelectionError.permissionRequired }
                        return parent ? "AXSecureTextField" as CFString : nil
                    case kAXParentAttribute:
                        if gate == "timeout" { now = 2.5 }
                        return "parent" as CFString
                    default: contentReads += 1; return "never read this" as CFString
                    }
                })) { error in
                    switch (gate, error) {
                    case ("secure", SelectedTextService.SelectionError.noSelection),
                         ("timeout", SelectedTextService.SelectionError.slow),
                         ("untrusted", SelectedTextService.SelectionError.permissionRequired): break
                    default: XCTFail("Wrong error: \(error)")
                    }
                }
            XCTAssertEqual(contentReads, 0)
        }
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
