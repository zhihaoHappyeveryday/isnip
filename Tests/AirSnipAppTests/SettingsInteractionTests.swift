import AppKit
import AirSnipCore
import ServiceManagement
import SwiftUI
import Carbon
import XCTest
@testable import AirSnipApp

final class SettingsInteractionTests: XCTestCase {
    @MainActor
    func testPickerAndSliderExposeOneFocusableControlAndHonorDiscreteActions() async throws {
        // The cursor suite changes the process activation policy. AppKit may then
        // dismiss tracked menus without ever dispatching a key, even after reactivation.
        // Give this real keyboard/menu interaction its own AppKit event queue.
        let processKey = "ISNIP_TEST_SETTINGS_MENU"
        if ProcessInfo.processInfo.environment[processKey] == nil {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            child.arguments = ["xctest", "-XCTest",
                "AirSnipAppTests.SettingsInteractionTests/testPickerAndSliderExposeOneFocusableControlAndHonorDiscreteActions",
                Bundle(for: Self.self).bundlePath]
            var environment = ProcessInfo.processInfo.environment
            environment[processKey] = "1"
            child.environment = environment
            let finished = expectation(description: "Isolated native menu and slider checks")
            child.terminationHandler = { _ in finished.fulfill() }
            try child.run()
            await fulfillment(of: [finished], timeout: 15)
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
            XCTAssertEqual(child.terminationStatus, 0)
            return
        }
        let app = NSApplication.shared
        let oldPolicy = app.activationPolicy()
        let wasActive = app.isActive
        _ = app.setActivationPolicy(.accessory)
        app.activate(ignoringOtherApps: true)
        defer {
            if !wasActive && app.isActive { app.deactivate() }
            app.setActivationPolicy(oldPolicy)
        }
        var choice = 1, amount = 4.0, writes = 0
        let content = VStack {
            MagpieMenuPicker("Format", options: [(1, "PNG"), (2, "JPEG")], selection: Binding(get: { choice }, set: { choice = $0 }))
            MagpieSlider("Radius", unit: "px", value: Binding(get: { amount }, set: { amount = $0; writes += 1 }), in: 4...8, step: 2)
        }
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func controls(_ view: NSView) -> [NSControl] {
            (view as? NSControl).map { [$0] } ?? view.subviews.flatMap(controls)
        }
        let all = controls(host)
        let picker = try XCTUnwrap(all.compactMap { $0 as? NSPopUpButton }.only)
        let slider = try XCTUnwrap(all.compactMap { $0 as? NSSlider }.only)
        XCTAssertEqual(picker.accessibilityLabel(), "Format")
        XCTAssertEqual(picker.selectedItem?.title, "PNG")
        XCTAssertTrue(window.makeFirstResponder(picker))
        // Deliver keys only inside the native menu's tracking loop, after any window
        // activation events left by earlier AppKit tests have been dispatched.
        func openMenu(selectJPEG: Bool) {
            let navigation = Timer(timeInterval: 0.08, repeats: true) { timer in
                MainActor.assumeIsolated {
                    let key = !selectJPEG ? kVK_Escape : picker.menu?.highlightedItem?.title == "JPEG" ? kVK_Return : kVK_DownArrow
                    if key != kVK_DownArrow { timer.invalidate() }
                    for down in [true, false] {
                        if let cg = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: down),
                           let event = NSEvent(cgEvent: cg) {
                            app.postEvent(event, atStart: false)
                        }
                    }
                }
            }
            let timeout = Timer(timeInterval: 2, repeats: false) { _ in
                MainActor.assumeIsolated { picker.menu?.cancelTrackingWithoutAnimation() }
            }
            RunLoop.main.add(navigation, forMode: .eventTracking)
            RunLoop.main.add(timeout, forMode: .eventTracking)
            defer { navigation.invalidate(); timeout.invalidate() }
            XCTAssertTrue(picker.accessibilityPerformPress())
        }
        openMenu(selectJPEG: false)
        XCTAssertEqual(choice, 1)
        openMenu(selectJPEG: true)
        XCTAssertEqual(choice, 2)
        XCTAssertTrue(window.makeFirstResponder(slider))
        XCTAssertEqual(slider.accessibilityLabel(), "Radius")
        XCTAssertEqual(slider.accessibilityValueDescription(), "4 px")
        XCTAssertTrue(slider.accessibilityPerformIncrement())
        XCTAssertEqual(amount, 6)
        let right = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{f703}", charactersIgnoringModifiers: "\u{f703}",
            isARepeat: false, keyCode: UInt16(kVK_RightArrow)))
        window.sendEvent(right)
        XCTAssertEqual(amount, 8)
        _ = slider.accessibilityPerformIncrement()
        XCTAssertEqual(writes, 2)
        XCTAssertTrue(slider.accessibilityPerformDecrement())
        XCTAssertEqual(amount, 6)
        slider.isEnabled = false
        _ = slider.accessibilityPerformDecrement()
        slider.keyDown(with: right)
        XCTAssertEqual(writes, 3)
    }

    @MainActor
    func testVersionGatesBothTranslationBindingsBeforeEitherRegistrationBackend() {
        for available in [false, true] {
            var config = HotkeyConfig()
            for pass in 0..<3 {
                if pass == 1 {
                    config.translateSelection = HotkeyBinding(keyCode: nil, modifiers: [], mouseButton: .side1)
                    config.translateCapture = HotkeyBinding(keyCode: nil, modifiers: [], mouseButton: .middle)
                }
                var keys: [GlobalHotkeyManager.Action] = [], mice: [GlobalHotkeyManager.Action] = []
                let failures = GlobalHotkeyManager.registerBindings(config, lang: pass == 2 ? .en : .zhHans,
                    supportsTranslation: available, keyboard: { action, _ in keys.append(action); return true },
                    mouse: { action, _ in mice.append(action) })
                XCTAssertTrue(failures.isEmpty)
                XCTAssertTrue(keys.contains(.screenshot))
                for action in [GlobalHotkeyManager.Action.translateSelection, .translateCapture] {
                    XCTAssertEqual(keys.filter { $0 == action }.count, available && pass == 0 ? 1 : 0)
                    XCTAssertEqual(mice.filter { $0 == action }.count, available && pass != 0 ? 1 : 0)
                }
            }
        }
    }

    @MainActor
    func testLoginStatusTracksExternalApprovalAndRereadsFailedWithdrawal() {
        var systemStatus = SMAppService.Status.notRegistered
        var reads = 0, registrations = 0, withdrawals = 0
        let login = LoginItemSettings(read: { reads += 1; return systemStatus }, register: {
            registrations += 1
            systemStatus = .requiresApproval
        }, unregister: {
            withdrawals += 1
            if withdrawals == 1 { throw CocoaError(.fileWriteNoPermission) }
            systemStatus = .notRegistered
        })
        login.refresh()
        XCTAssertEqual(login.status, .notRegistered)
        XCTAssertTrue(login.setEnabled(true))
        XCTAssertEqual(login.status, .requiresApproval)
        systemStatus = .enabled
        login.refresh()
        XCTAssertEqual(login.status, .enabled)
        systemStatus = .requiresApproval
        login.refresh()
        XCTAssertFalse(login.setEnabled(false))
        XCTAssertEqual(login.status, .requiresApproval)
        XCTAssertTrue(login.setEnabled(false))
        XCTAssertEqual(login.status, .notRegistered)
        systemStatus = .notFound
        login.refresh()
        XCTAssertEqual(login.status, .notFound)
        XCTAssertEqual(registrations, 1)
        XCTAssertEqual(withdrawals, 2)
        XCTAssertGreaterThanOrEqual(reads, 7)
    }

    @MainActor
    func testSwitchingRecorderDisarmsOldCallbacksAndHiddenWindowsImmediately() throws {
        _ = NSApplication.shared
        var handlers: [(NSEvent) -> NSEvent?] = []
        var active = 0
        let recorder = ShortcutRecorder(install: { handler in
            XCTAssertEqual(active, 0)
            active += 1
            handlers.append(handler)
            return NSObject()
        }, remove: { _ in active -= 1 })
        let window = SettingsWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.recorder = recorder
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "b", charactersIgnoringModifiers: "b",
            isARepeat: false, keyCode: 11))
        var writes: [String] = []
        recorder.start("A") { _ in writes.append("A") }
        recorder.start("search.B") { _ in writes.append("B") }
        XCTAssertNotNil(handlers[0](key))
        XCTAssertNil(handlers[1](key))
        XCTAssertNotNil(handlers[1](key))
        XCTAssertEqual(writes, ["B"])
        XCTAssertEqual(active, 0)
        for end in [{ window.orderOut(nil) }, { window.resignKey() }, { recorder.stop() }, { window.close() }] {
            recorder.start("A") { _ in XCTFail("Ended recording updated a binding") }
            end()
            XCTAssertNil(recorder.slot)
            XCTAssertEqual(active, 0)
            XCTAssertNotNil(handlers.last?(key) ?? nil)
        }
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
