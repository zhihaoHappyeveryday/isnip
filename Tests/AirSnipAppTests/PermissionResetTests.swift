import XCTest
@testable import AirSnipApp

final class PermissionResetTests: XCTestCase {
    @MainActor
    func testResetBothRelaunchesOnceForScreenRecording() async {
        XCTAssertEqual(recordActions(.screenRecordingAndAccessibility), [
            ["reset", "ScreenCapture"],
            ["reset", "Accessibility"],
            ["relaunch", "--request-screen-capture"],
        ])
    }

    @MainActor
    func testResetAccessibilityLeavesScreenRecordingAlone() async {
        XCTAssertEqual(recordActions(.accessibility), [
            ["reset", "Accessibility"],
            ["relaunch", "--request-accessibility"],
        ])
    }

    @MainActor
    func testPartialFailureRelaunchesForThePermissionThatWasReset() async {
        XCTAssertEqual(recordActions(.screenRecordingAndAccessibility, failing: ["ScreenCapture"]), [
            ["reset", "ScreenCapture"],
            ["reset", "Accessibility"],
            ["relaunch", "--request-accessibility"],
        ])
        XCTAssertEqual(recordActions(.screenRecordingAndAccessibility, failing: ["Accessibility"]), [
            ["reset", "ScreenCapture"],
            ["reset", "Accessibility"],
            ["relaunch", "--request-screen-capture"],
        ])
    }

    @MainActor
    func testFailedResetsDoNotRelaunch() async {
        XCTAssertEqual(recordActions(.screenRecordingAndAccessibility, failing: ["ScreenCapture", "Accessibility"]), [
            ["reset", "ScreenCapture"],
            ["reset", "Accessibility"],
        ])
    }

    @MainActor
    func testConcurrentResetIsIgnoredUntilFirstCompletes() async {
        var calls = 0
        var finishFirst: ((Bool) -> Void)?
        var relaunches = 0
        PermissionReset.accessibility.resetAndRelaunch(reset: { _, complete in
            calls += 1
            finishFirst = complete
        }, relaunch: { _ in
            relaunches += 1
        }, reportFailure: {})
        // Overlapping call while first reset is still in flight must be ignored.
        PermissionReset.accessibility.resetAndRelaunch(reset: { _, complete in
            calls += 1
            complete(true)
        }, relaunch: { _ in
            relaunches += 1
        }, reportFailure: {})
        XCTAssertEqual(calls, 1)
        finishFirst?(true)
        XCTAssertEqual(relaunches, 1)
        // Once completed, a subsequent reset is accepted again.
        XCTAssertEqual(recordActions(.accessibility), [
            ["reset", "Accessibility"],
            ["relaunch", "--request-accessibility"],
        ])
    }

    func testResetProcessReportsEarlyExitAndNonzeroStatus() throws {
        for code in [0, 7] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "exit \(code)"]
            XCTAssertEqual(try PermissionReset.runResetProcess(process), code == 0)
            XCTAssertFalse(process.isRunning)
            XCTAssertEqual(process.terminationStatus, Int32(code))
        }
    }

    func testPermissionTimeoutTerminatesAndReapsWithoutReportingSuccess() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; exec /bin/sleep 30"]
        XCTAssertFalse(try PermissionReset.runResetProcess(process, timeout: .seconds(1)))
        XCTAssertFalse(process.isRunning)
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(process.terminationStatus, SIGKILL)
    }

    func testWaiterNeedsPermissionAndActualExitAndNeverLaunchesTwice() {
        for scenario in ["EOF", "still alive", "launch failure", "started"] {
            var time = 0.0, launches = 0
            let result = RestartWaiter.waitForExit(receive: { scenario != "EOF" }, gone: { scenario != "still alive" && time >= 2 },
                now: { time }, pause: { time += 1 }, launch: { launches += 1; return scenario == "started" })
            XCTAssertEqual(result, scenario == "started")
            XCTAssertEqual(launches, ["started", "launch failure"].contains(scenario) ? 1 : 0)
        }
    }

    @MainActor
    private func recordActions(_ scope: PermissionReset, failing: Set<String> = []) -> [[String]] {
        var actions: [[String]] = []
        scope.resetAndRelaunch(reset: { permission, complete in
            actions.append(["reset", permission])
            complete(!failing.contains(permission))
        }, relaunch: { arguments in
            actions.append(["relaunch"] + arguments)
        }, reportFailure: {})
        return actions
    }
}
