import AirSnipCore
import AppKit
import Vision
import XCTest
@testable import AirSnipApp

final class OCRStartupTests: XCTestCase {
    @MainActor
    func testVisionStartsOnlyOnAcceptedImages() async throws {
        // Keep bootstrap's orphan cleanup, menu and Vision interception in a private test process.
        let key = "ISNIP_TEST_OCR_STARTUP"
        guard ProcessInfo.processInfo.environment[key] != nil else {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = ["xctest", "-XCTest", "AirSnipAppTests.OCRStartupTests/testVisionStartsOnlyOnAcceptedImages",
                                 Bundle(for: Self.self).bundlePath]
            var environment = ProcessInfo.processInfo.environment
            environment[key] = root.lastPathComponent
            environment["HOME"] = root.path
            environment["CFFIXED_USER_HOME"] = root.path
            process.environment = environment
            let finished = expectation(description: "Startup and two OCR requests")
            process.terminationHandler = { _ in finished.fulfill() }
            try process.run()
            await fulfillment(of: [finished], timeout: 15)
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            return
        }

        let home = URL(fileURLWithPath: NSHomeDirectory())
        guard let token = ProcessInfo.processInfo.environment[key], UUID(uuidString: token) != nil,
              token == home.lastPathComponent else { return XCTFail("Startup test requires an isolated home") }
        _ = NSApplication.shared
        let lock = NSLock()
        var pids: [pid_t] = []
        let method = try XCTUnwrap(class_getInstanceMethod(VNImageRequestHandler.self, NSSelectorFromString("performRequests:error:")))
        let observe: @convention(block) (VNImageRequestHandler, NSArray, UnsafeMutableRawPointer?) -> Bool = { _, _, _ in
            lock.withLock { pids.append(getpid()) }
            return true
        }
        let replacement = imp_implementationWithBlock(observe)
        let original = method_setImplementation(method, replacement)
        defer { method_setImplementation(method, original); imp_removeBlock(replacement) }

        var config = AirSnipConfig()
        config.autoCheckUpdate = false
        config.ocr.detectBarcodes = false
        let url = home.appendingPathComponent("config.json")
        try config.save(to: url)
        let board = NSPasteboard.withUniqueName()
        let manager = OCRBubbleManager(recognizeImage: LocalVisionOCR.recognizeInBackground, writeText: { _ in XCTFail(); return false })
        let app = AirSnipAppController(configURL: url, pinPasteboard: board, pinHistoryCloseTime: Date.init, ocrManager: manager)
        app.hotkeyManager.keyboardRegistrationOverride = { _, _ in true }
        app.bootstrap()
        defer { app.beginQuit(); board.releaseGlobally() }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        manager.beginResult()
        manager.dismiss()
        manager.recognizeFile(nil, config: config)
        manager.presentSelectedText("Selected", anchorScreenPoint: nil, config: config)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(lock.withLock { pids.isEmpty })

        let image = try XCTUnwrap(PixelBufferRGBA(width: 8, height: 8, rgba: Array(repeating: 255, count: 256)).makeCGImage())
        for _ in 0..<2 {
            manager.recognizeAndPresent(rawSelectionImage: image, anchorScreenPoint: nil, config: config)
            while manager.isRecognizing { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertEqual(lock.withLock { pids }, [getpid(), getpid()])
    }
}
