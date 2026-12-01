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

    func testPermissionTimeoutTerminatesAndReapsWithoutReportingSuccess() {
        var remaining = true, terminated = 0, killed = 0, reaped = 0, time = 0.0
        let ok = PermissionReset.waitForReset(running: { remaining }, status: { 0 }, terminate: { terminated += 1 },
                                               kill: { killed += 1; remaining = false }, reap: { reaped += 1 },
                                               now: { time }, pause: { time += 1 })
        XCTAssertFalse(ok)
        XCTAssertEqual([terminated, killed, reaped], [1, 1, 1])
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
