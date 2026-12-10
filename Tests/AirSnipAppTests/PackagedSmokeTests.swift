import AppKit
import XCTest
import AirSnipCore

final class PackagedSmokeTests: XCTestCase {
    override func setUpWithError() throws {
        guard let path = ProcessInfo.processInfo.environment["ISNIP_PACKAGED_APP"], !path.isEmpty else {
            throw XCTSkip("Run scripts/test-app-smoke.sh to test a packaged iSnip.app")
        }
        let helpers = URL(fileURLWithPath: path, isDirectory: true)
            .appendingPathComponent("Contents/Helpers", isDirectory: true)
        let previous = ProcessInfo.processInfo.environment["ISNIP_HELPERS_DIR"]
        setenv("ISNIP_HELPERS_DIR", helpers.path, 1)
        addTeardownBlock {
            if let previous { setenv("ISNIP_HELPERS_DIR", previous, 1) }
            else { unsetenv("ISNIP_HELPERS_DIR") }
        }
        for name in ["pngquant", "oxipng"] {
            XCTAssertEqual(PngSmartCompressor.resolveHelperBinary(named: name), helpers.appendingPathComponent(name))
        }
    }

    @MainActor
    func testPackagedApp() {
        XCTAssertTrue(SmokeTestRunner.run())
    }

    @MainActor
    func testTranslation() {
        XCTAssertTrue(SmokeTestRunner.runTranslationChecks())
    }

    @MainActor
    func testWindowCapture() throws {
        try XCTSkipUnless(CGPreflightScreenCaptureAccess(), "Real window capture requires Screen Recording permission")
        XCTAssertTrue(SmokeTestRunner.runWindowCaptureChecks())
    }
}
