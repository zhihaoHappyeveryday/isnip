import AppKit
import SwiftUI
import XCTest
import AirSnipCore
@testable import AirSnipApp

@MainActor
final class LongshotToolbarLayoutTests: XCTestCase {
    func testLocalizedStatusHintsFitInTheirOwnBarAboveTheControls() throws {
        _ = NSApplication.shared
        let restoreAX = LocalAccessibility.enable()
        defer { restoreAX() }
        let screen = try XCTUnwrap(NSScreen.main)
        let visible = screen.visibleFrame
        let viewport = middleViewport(on: screen)
        let localizedHints: [(AppLanguage, [String])] = [
            (.zhHans, ["未检测到继续滚动", "拼接中断，可继续或保留结果", "需辅助功能权限", "正在从头重截", "正在读取选区画面"]),
            (.en, ["The selected area did not scroll", "Stitching stopped. Resume or keep the result.",
                   "Accessibility required", "Restarting from the original selection", "Reading the selected area",
                   "Long screenshot incomplete. Captured result kept."]),
        ]

        for (language, hints) in localizedHints {
            let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
            let session = makeSession(screen: screen, viewport: viewport, language: language)
            defer { session.stopAndCleanup() }
            session.start(globalInput: false)
            let controls = try controlPanel(excluding: existing)
            for hint in hints {
                session.pauseAutoScrolling(customHint: hint)
                let (panel, text) = try hintBar(showing: hint, excluding: existing)
                XCTAssertNotIdentical(panel, controls)
                XCTAssertGreaterThanOrEqual(panel.frame.minY, controls.frame.maxY, hint)
                XCTAssertTrue(visible.contains(panel.frame), hint)
                let frame = try accessibilityFrame(of: text)
                let textWidth = (hint as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)]).width
                XCTAssertGreaterThanOrEqual(frame.width + 1, textWidth, hint)
                XCTAssertTrue(panel.frame.contains(frame), hint)
            }
        }
    }

    func testHintGoesBelowTheControlsWhenTheyAreNearTheTopOfTheVisibleFrame() throws {
        _ = NSApplication.shared
        let restoreAX = LocalAccessibility.enable()
        defer { restoreAX() }
        let screen = try XCTUnwrap(NSScreen.main)
        let visible = screen.visibleFrame
        // A tall selection near the bottom forces the controls into the narrow space above it.
        let viewport = ASRect(x: visible.midX - screen.frame.minX - 60,
                              y: screen.frame.maxY - visible.maxY + 60, width: 120, height: visible.height - 72)
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        let session = makeSession(screen: screen, viewport: viewport, language: .en)
        defer { session.stopAndCleanup() }
        session.start(globalInput: false)
        let controls = try controlPanel(excluding: existing)
        let hint = "Stitching stopped. Resume or keep the result."
        session.pauseAutoScrolling(customHint: hint)
        let (panel, text) = try hintBar(showing: hint, excluding: existing)

        XCTAssertLessThan(visible.maxY - controls.frame.maxY, panel.frame.height)
        XCTAssertLessThanOrEqual(panel.frame.maxY, controls.frame.minY)
        XCTAssertTrue(visible.contains(panel.frame))
        XCTAssertTrue(panel.frame.contains(try accessibilityFrame(of: text)))
    }

    func testShowingChangingAndHidingHintLeavesEveryButtonAtTheSameScreenFrame() throws {
        _ = NSApplication.shared
        let restoreAX = LocalAccessibility.enable()
        defer { restoreAX() }
        let screen = try XCTUnwrap(NSScreen.main)
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        let session = makeSession(screen: screen, viewport: middleViewport(on: screen), language: .en)
        defer { session.stopAndCleanup() }
        session.hasAccessibilityPermission = { true }
        session.start(globalInput: false)
        session.beginAutoScrolling(initialDelayMs: 0)
        XCTAssertTrue(session.isAutoScrolling)
        let controls = try controlPanel(excluding: existing)
        let originalFrame = controls.frame
        let originalButtons = try buttonFrames(in: controls)
        XCTAssertEqual(originalButtons.count, 8)
        let panelCount = visiblePanels(excluding: existing).count

        for hint in ["Retry", "Long screenshot incomplete. Captured result kept."] {
            session.pauseAutoScrolling(customHint: hint)
            let (panel, _) = try hintBar(showing: hint, excluding: existing)
            XCTAssertTrue(panel.ignoresMouseEvents)
            XCTAssertEqual(visiblePanels(excluding: existing).count, panelCount + 1)
            XCTAssertEqual(controls.frame, originalFrame)
            XCTAssertEqual(try buttonFrames(in: controls), originalButtons)
        }

        session.pauseAutoScrolling()
        XCTAssertEqual(visiblePanels(excluding: existing).count, panelCount)
        XCTAssertEqual(controls.frame, originalFrame)
        XCTAssertEqual(try buttonFrames(in: controls), originalButtons)
    }

    func testEndingSessionClosesHintPanelAndReleasesItAndItsContent() async throws {
        _ = NSApplication.shared
        let restoreAX = LocalAccessibility.enable()
        defer { restoreAX() }
        let screen = try XCTUnwrap(NSScreen.main)
        for cancel in [true, false] {
            weak var closedSession: LongshotSessionController?
            weak var closedPanel: NSPanel?
            weak var closedContent: NSView?
            try autoreleasepool {
                let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
                let session = makeSession(screen: screen, viewport: middleViewport(on: screen), language: .en)
                defer { session.stopAndCleanup() }
                session.start(globalInput: false)
                let hint = "Reading the selected area"
                session.pauseAutoScrolling(customHint: hint)
                let (panel, _) = try hintBar(showing: hint, excluding: existing)
                closedSession = session
                closedPanel = panel
                closedContent = try XCTUnwrap(panel.contentView)

                if cancel { session.cancel() } else { session.stopAndCleanup() }

                XCTAssertFalse(panel.isVisible)
                XCTAssertNil(panel.contentView)
                XCTAssertTrue(visiblePanels(excluding: existing).isEmpty)
            }
            XCTAssertNil(closedContent)
            XCTAssertNil(closedPanel)
            // AppKit can retire the detached SwiftUI hosting graph on a later run-loop turn.
            for _ in 0..<50 where closedSession != nil { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(closedSession)
        }
    }

    func testGrantAndLongestButtonLabelsFitBesideWideDimensionsInBothLanguages() throws {
        _ = NSApplication.shared
        let restoreAX = LocalAccessibility.enable()
        defer { restoreAX() }
        let screen = try XCTUnwrap(NSScreen.main)
        let image = PixelBufferRGBA(width: 2880, height: 30000,
                                    rgba: [UInt8](repeating: 255, count: 2880 * 30000 * 4))
        let labels: [(AppLanguage, String, String)] = [(.zhHans, "授权", "自动翻页"), (.en, "Grant", "Auto-Scroll")]
        for (language, grant, autoScroll) in labels {
            let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
            let session = makeSession(screen: screen, viewport: middleViewport(on: screen), language: language,
                                      initialCrop: image)
            defer { session.stopAndCleanup() }
            session.start(globalInput: false)
            let controls = try controlPanel(excluding: existing)
            let originalFrame = controls.frame
            let originalButtons = try buttonFrames(in: controls)

            session.beginAutoScrolling(initialDelayMs: 0)
            XCTAssertTrue(session.needsAccessibilityAuth)
            let frames = try buttonFrames(in: controls)
            let buttonLabels = buttons(in: controls).compactMap {
                LocalAccessibility.value("accessibilityLabel", on: $0) as? String
            }
            XCTAssertTrue(buttonLabels.contains(grant), "\(buttonLabels)")
            XCTAssertTrue(buttonLabels.contains { $0.contains(autoScroll) }, "\(buttonLabels)")
            XCTAssertEqual(frames.count, 9)
            XCTAssertEqual(controls.frame, originalFrame)
            XCTAssertEqual(Array(frames.dropFirst()), originalButtons)
            XCTAssertTrue(zip(frames, frames.dropFirst()).allSatisfy { $0.maxX <= $1.minX })
            XCTAssertTrue(frames.allSatisfy(controls.frame.contains))
            XCTAssertTrue(screen.visibleFrame.contains(controls.frame))

            let dimensions = try XCTUnwrap(LocalAccessibility.matches(in: controls) {
                guard let text = LocalAccessibility.value("accessibilityValue", on: $0) as? String else { return false }
                return text.contains("×") && text.filter(\.isNumber) == "288030000"
            }.first)
            let text = try XCTUnwrap(LocalAccessibility.value("accessibilityValue", on: dimensions) as? String)
            let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
            let textWidth = (text as NSString).size(withAttributes: [.font: font]).width
            let sizeFrame = try accessibilityFrame(of: dimensions)
            XCTAssertGreaterThanOrEqual(sizeFrame.width + 1, textWidth)
            XCTAssertTrue(controls.frame.contains(sizeFrame))
            XCTAssertLessThanOrEqual(sizeFrame.maxX, try XCTUnwrap(frames.first).minX)
        }
    }

    func testControlsFitInsideANarrowVisibleFrameWithoutLosingButtons() throws {
        _ = NSApplication.shared
        let restoreAX = LocalAccessibility.enable()
        defer { restoreAX() }
        let display = try XCTUnwrap(NSScreen.main)
        let screen = NarrowToolbarScreen()
        screen.testFrame = NSRect(x: display.visibleFrame.midX - 280, y: display.visibleFrame.minY,
                                  width: 560, height: display.visibleFrame.height)
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        let session = makeSession(screen: screen, viewport: middleViewport(on: screen), language: .en)
        defer { session.stopAndCleanup() }
        session.start(globalInput: false)
        let controls = try controlPanel(excluding: existing)
        let originalButtons = try buttonFrames(in: controls)
        session.beginAutoScrolling(initialDelayMs: 0)
        let frames = try buttonFrames(in: controls)

        XCTAssertEqual(frames.count, 9)
        XCTAssertEqual(Array(frames.dropFirst()), originalButtons)
        XCTAssertTrue(frames.allSatisfy(controls.frame.contains))
        XCTAssertTrue(screen.visibleFrame.contains(controls.frame))
    }

    func testFirstDisplayCaptureExcludesTheNotYetVisibleHintPanel() async throws {
        _ = NSApplication.shared
        let restoreAX = LocalAccessibility.enable()
        defer { restoreAX() }
        let screen = try XCTUnwrap(NSScreen.main)
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        let session = makeSession(screen: screen, viewport: middleViewport(on: screen), language: .en)
        defer { session.stopAndCleanup() }
        let requested = expectation(description: "Capture source receives its excluded window numbers")
        var excludedWindowNumbers: Set<Int> = []
        session.makeSource = { _, _, _, target, windowNumbers in
            XCTAssertNil(target)
            excludedWindowNumbers = windowNumbers
            requested.fulfill()
            throw CancellationError()
        }
        session.start(globalInput: false)
        await fulfillment(of: [requested], timeout: 3)
        XCTAssertTrue(session.statusHint.isEmpty)

        let hint = "Reading the selected area"
        session.pauseAutoScrolling(customHint: hint)
        let (panel, _) = try hintBar(showing: hint, excluding: existing)
        XCTAssertTrue(excludedWindowNumbers.contains(panel.windowNumber))
    }

    private func middleViewport(on screen: NSScreen) -> ASRect {
        ASRect(x: screen.visibleFrame.midX - screen.frame.minX - 60,
               y: screen.frame.maxY - screen.visibleFrame.midY - 60, width: 120, height: 96)
    }

    private func makeSession(screen: NSScreen, viewport: ASRect, language: AppLanguage,
                             initialCrop: PixelBufferRGBA? = nil) -> LongshotSessionController {
        var config = AirSnipConfig()
        config.language = language
        let image = initialCrop ?? PixelBufferRGBA(width: 120, height: 96, rgba: [UInt8](repeating: 255, count: 120 * 96 * 4))
        let session = LongshotSessionController(screen: screen, viewportTopDown: viewport, initialCrop: image,
                                               targetWindow: nil, config: config, autoStartScroll: false,
                                               frameReader: nil)
        session.hasRecordingPermission = { true }
        session.hasAccessibilityPermission = { false }
        session.requestAccessibility = { false }
        session.openAccessibilitySettings = { XCTFail("Must not open real settings") }
        session.makeSource = { _, _, _, _, _ in throw CancellationError() }
        return session
    }

    private func visiblePanels(excluding existing: Set<ObjectIdentifier>) -> [NSPanel] {
        NSApp.windows.compactMap { window in
            guard window.isVisible, !existing.contains(ObjectIdentifier(window)) else { return nil }
            window.contentView?.layoutSubtreeIfNeeded()
            return window as? NSPanel
        }
    }

    private func controlPanel(excluding existing: Set<ObjectIdentifier>) throws -> NSPanel {
        try XCTUnwrap(visiblePanels(excluding: existing).first { $0.contentView is NSHostingView<LongshotControlBarView> })
    }

    private func hintBar(showing hint: String, excluding existing: Set<ObjectIdentifier>) throws -> (NSPanel, NSObject) {
        let match = visiblePanels(excluding: existing).lazy.compactMap { panel -> (NSPanel, NSObject)? in
            let text = LocalAccessibility.matches(in: panel) {
                LocalAccessibility.value("accessibilityValue", on: $0) as? String == hint
                    || LocalAccessibility.value("accessibilityLabel", on: $0) as? String == hint
            }.first
            return text.map { (panel, $0) }
        }.first
        return try XCTUnwrap(match, "No visible hint: \(hint)")
    }

    private func accessibilityFrame(of element: NSObject) throws -> NSRect {
        try XCTUnwrap(LocalAccessibility.value("accessibilityFrame", on: element) as? NSValue).rectValue
    }

    private func buttons(in panel: NSPanel) -> [NSObject] {
        panel.contentView?.layoutSubtreeIfNeeded()
        return LocalAccessibility.matches(in: panel) {
            LocalAccessibility.value("accessibilityRole", on: $0) as? String == NSAccessibility.Role.button.rawValue
        }
    }

    private func buttonFrames(in panel: NSPanel) throws -> [NSRect] {
        try buttons(in: panel).map(accessibilityFrame).sorted { $0.minX < $1.minX }
    }
}

private final class NarrowToolbarScreen: NSScreen {
    var testFrame = NSRect.zero
    override var frame: NSRect { testFrame }
    override var visibleFrame: NSRect { testFrame.insetBy(dx: 12, dy: 0) }
    override var backingScaleFactor: CGFloat { 2 }
}
