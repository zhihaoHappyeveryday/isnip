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
        let restoreAX = LocalAccessibility.enable()
        defer { restoreAX() }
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
        var accessible = [String: NSObject]()
        for (label, role) in [("Format", NSAccessibility.Role.popUpButton), ("Radius", .slider)] {
            let elements = LocalAccessibility.matches(in: window) {
                LocalAccessibility.value("accessibilityRole", on: $0) as? String == role.rawValue
            }
            accessible[label] = elements.first
            XCTAssertEqual(elements.count, 1, "Exactly one accessible control for \(label)")
            XCTAssertEqual(elements.first.flatMap { LocalAccessibility.value("accessibilityLabel", on: $0) as? String }, label)
        }
        let menuAX = try XCTUnwrap(accessible["Format"])
        let sliderAX = try XCTUnwrap(accessible["Radius"])
        XCTAssertEqual(picker.selectedItem?.title, "PNG")
        XCTAssertTrue(window.makeFirstResponder(picker))
        // Deliver keys only inside the native menu's tracking loop, after any window
        // activation events left by earlier AppKit tests have been dispatched.
        func openMenu(selectJPEG: Bool, withKeyboard: Bool = false) throws {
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
            if withKeyboard {
                let space = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: UInt16(kVK_Space)))
                window.sendEvent(space)
            } else {
                XCTAssertTrue((menuAX as AnyObject).accessibilityPerformPress?() ?? false)
            }
        }
        try openMenu(selectJPEG: false)
        XCTAssertEqual(choice, 1)
        try openMenu(selectJPEG: true, withKeyboard: true)
        XCTAssertEqual(choice, 2)
        XCTAssertFalse(picker.focusRingMaskBounds.isEmpty)
        XCTAssertTrue(window.makeFirstResponder(slider))
        XCTAssertFalse(slider.focusRingMaskBounds.isEmpty)
        XCTAssertEqual(LocalAccessibility.value("accessibilityValueDescription", on: sliderAX) as? String, "4 px")
        XCTAssertTrue((sliderAX as AnyObject).accessibilityPerformIncrement?() ?? false)
        XCTAssertEqual(amount, 6)
        let right = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{f703}", charactersIgnoringModifiers: "\u{f703}",
            isARepeat: false, keyCode: UInt16(kVK_RightArrow)))
        window.sendEvent(right)
        XCTAssertEqual(amount, 8)
        _ = (sliderAX as AnyObject).accessibilityPerformIncrement?()
        XCTAssertEqual(writes, 2)
        XCTAssertTrue((sliderAX as AnyObject).accessibilityPerformDecrement?() ?? false)
        XCTAssertEqual(amount, 6)
        XCTAssertTrue((sliderAX as AnyObject).accessibilityPerformDecrement?() ?? false)
        XCTAssertEqual(amount, 4)
        _ = (sliderAX as AnyObject).accessibilityPerformDecrement?()
        XCTAssertEqual(writes, 4)
        picker.isEnabled = false
        XCTAssertFalse((menuAX as AnyObject).accessibilityPerformPress?() ?? true)
        slider.isEnabled = false
        _ = (sliderAX as AnyObject).accessibilityPerformDecrement?()
        slider.keyDown(with: right)
        XCTAssertEqual(writes, 4)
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
    func testSettingsKeyViewLoopReachesEditorOCRAndSearchControls() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let configURL = root.appendingPathComponent("config.json")
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: root) }
        var config = AirSnipConfig()
        config.language = .en
        try config.save(to: configURL)
        let app = AirSnipAppController(configURL: configURL, pinPasteboard: board)
        defer { app.settingsController = nil }
        let login = LoginItemSettings(read: { .notRegistered }, register: { XCTFail() }, unregister: { XCTFail() })
        for (tab, query, label) in [(SettingsTab.editor, "", "Stroke Width"), (.ocr, "", "Recognition Language"),
                                    (.general, "recognition language", "Recognition Language")] {
            let view = SettingsRootView(app: app, initialTab: tab, initialSearchQuery: query,
                                        recorder: ShortcutRecorder(), login: login, readPermissions: { (false, false) })
            let window = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 640),
                                        styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: view)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            window.recalculateKeyViewLoop()
            func find(_ view: NSView) -> NSControl? {
                if let control = view as? NSControl, control.cell?.accessibilityLabel() == label { return control }
                return view.subviews.lazy.compactMap(find).first
            }
            let control = try XCTUnwrap(find(host))
            let preceding = try XCTUnwrap(control.previousValidKeyView)
            window.selectKeyView(following: preceding)
            XCTAssertTrue(window.firstResponder === control, "Key traversal skipped \(label) on \(tab) / \(query)")
        }
    }

    @MainActor
    func testToolbarShowAllAppendsRestoredButtonsInCustomOrder() async throws {
        var toolbar = ToolbarConfig()
        let first: [ToolbarSlot] = [.ocr, .save, .pin]
        let remaining = ToolbarSlot.defaultMainOrder.filter { !first.contains($0) }
        toolbar.mainOrder = first + remaining
        toolbar.setVisible(.pin, false)
        toolbar.setVisible(.ocr, false)
        toolbar.setVisible(.color(0), false)

        try await withToolbarSettings(toolbar: toolbar) { window, app in
            try await pressSetting("Show All", in: window)

            XCTAssertTrue(app.config.toolbar.hidden.isEmpty)
            XCTAssertEqual(app.config.toolbar.mainOrder, [.save] + remaining + [.ocr, .pin])
            await withCheckedContinuation { done in app.flushPreferences { done.resume() } }
        }
    }

    @MainActor
    func testToolbarOrderSearchOpensTheOrderSubpageDirectly() async throws {
        let queries: [(String, AppLanguage)] = [
            ("按钮顺序", .zhHans), ("拖动调整顺序", .zhHans), ("排序", .zhHans),
            ("Button Order", .en), ("Drag to Reorder", .en)
        ]
        for (query, language) in queries {
            try await withToolbarSettings(language: language, tab: .general, query: query) { window, _ in
                let title = language.isEnglish ? "Button Order" : "按钮顺序"
                let open = language.isEnglish ? "Open Button Order" : "打开按钮顺序"
                let orderHeading = language.isEnglish ? "Drag to Reorder" : "拖动调整顺序"
                let visibilityHeading = language.isEnglish ? "Floating Toolbar Items" : "悬浮工具栏槽位"
                _ = try await waitForSetting(title, in: window)
                try await pressSetting(open, in: window)

                _ = try await waitForSetting(orderHeading, in: window)
                XCTAssertNil(setting(visibilityHeading, in: window))
                XCTAssertNil(setting(open, in: window))
            }
        }
    }

    @MainActor
    func testToolbarOrderSeparatesVisibleRowsFromReadOnlyHiddenRows() async throws {
        let hiddenMain: [ToolbarSlot] = [.tool(.rect), .ocr]
        let toolbar = ToolbarConfig(hidden: (hiddenMain + [.color(0)]).map(\.key))
        try await withToolbarSettings(toolbar: toolbar) { window, _ in
            window.setContentSize(NSSize(width: 880, height: 820))
            try await pressSetting("Button Order", in: window)
            let top = try settingFrame(await waitForSetting("Drag to Reorder", in: window))
            let bottom = try settingFrame(await waitForSetting("Hidden Buttons (2)", in: window))
            _ = try await waitForSetting("Show them again in Visibility", in: window)
            XCTAssertGreaterThan(top.midY, bottom.midY)

            var rows: [(slot: ToolbarSlot, frame: NSRect)] = []
            for slot in ToolbarSlot.defaultMainOrder {
                let name = switch slot {
                case .tool(let tool): tool.displayName(in: .en)
                case .copy: "Done"
                default: slot.label(in: .en)
                }
                rows.append((slot, try settingFrame(await waitForSetting(name, in: window))))
            }
            rows.sort { $0.frame.midY > $1.frame.midY }
            XCTAssertEqual(rows.filter { $0.frame.midY > bottom.midY }.map(\.slot),
                           ToolbarSlot.defaultMainOrder.filter { !hiddenMain.contains($0) })
            XCTAssertEqual(rows.filter { $0.frame.midY < bottom.midY }.map(\.slot), hiddenMain)
            XCTAssertNil(setting("Color 1", in: window))

            let restore = try settingFrame(await waitForSetting("Restore Default Order", in: window))
            let hiddenTags = LocalAccessibility.matches(in: window) {
                LocalAccessibility.value("accessibilityValue", on: $0) as? String == "Hidden"
                    || LocalAccessibility.value("accessibilityLabel", on: $0) as? String == "Hidden"
            }
            XCTAssertEqual(hiddenTags.count, 2)
            for tag in hiddenTags {
                XCTAssertEqual(try settingFrame(tag).maxX, restore.maxX, accuracy: 1,
                               "The hidden tag occupies the trailing edge, with no drag handle after it")
            }
            let buttons = LocalAccessibility.matches(in: window) {
                LocalAccessibility.value("accessibilityRole", on: $0) as? String == NSAccessibility.Role.button.rawValue
            }
            XCTAssertTrue(try buttons.allSatisfy { try settingFrame($0).midY > bottom.midY })
            let scrollAreas = LocalAccessibility.matches(in: window) {
                LocalAccessibility.value("accessibilityRole", on: $0) as? String == NSAccessibility.Role.scrollArea.rawValue
            }
            XCTAssertEqual(scrollAreas.count, 1, "Both cards must scroll with the settings page")
        }
    }

    @MainActor
    func testToolbarOrderHandlesEmptyHiddenCardAndOneOrNoToolbarItems() async throws {
        let hint = "All toolbar items are hidden. The floating toolbar will not appear during capture."
        try await withToolbarSettings(toolbar: ToolbarConfig(hidden: [ToolbarSlot.fill.key])) { window, _ in
            try await pressSetting("Button Order", in: window)
            let trailingEdge = try await renderedOrderTrailingEdge(in: window)
            let row = try settingFrame(await waitForSetting("Rectangle", in: window))
            XCTAssertTrue(try hasDragHandle(at: row, trailingEdge: trailingEdge, in: window))
            XCTAssertNil(setting("Show them again in Visibility", in: window))
            XCTAssertNil(setting(hint, in: window))
        }

        let onlyCancel = ToolbarSlot.defaultMainOrder.filter { $0 != .cancel }
        for hideEntireToolbar in [false, true] {
            let slots = hideEntireToolbar ? ToolbarSlot.hideableSlots : onlyCancel
            try await withToolbarSettings(toolbar: ToolbarConfig(hidden: slots.map(\.key))) { window, _ in
                try await pressSetting("Button Order", in: window)
                let trailingEdge = try await renderedOrderTrailingEdge(in: window)
                let cancel = try settingFrame(await waitForSetting("Cancel", in: window))
                XCTAssertFalse(try hasDragHandle(at: cancel, trailingEdge: trailingEdge, in: window))
                if hideEntireToolbar {
                    _ = try await waitForSetting(hint, in: window)
                } else {
                    XCTAssertNil(setting(hint, in: window))
                }
            }
        }
    }

    @MainActor
    func testToolbarOrderDragPersistsOnlyAnActualVisibleMove() async throws {
        let visible: [ToolbarSlot] = [.tool(.rect), .tool(.line), .cancel, .copy]
        let hidden = ToolbarSlot.defaultMainOrder.filter { !visible.contains($0) }
        let toolbar = ToolbarConfig(hidden: (hidden + [.fill]).map(\.key))
        try await withToolbarSettings(toolbar: toolbar) { window, app in
            try await pressSetting("Button Order", in: window)
            let rect = try settingFrame(await waitForSetting("Rectangle", in: window))
            let done = try settingFrame(await waitForSetting("Done", in: window))
            let ellipse = try settingFrame(await waitForSetting("Ellipse", in: window))

            try dragRow(from: ellipse, to: rect, in: window)
            try dragRow(from: rect, to: rect.offsetBy(dx: 20, dy: 0), in: window)
            XCTAssertEqual(app.config.toolbar, toolbar, "Hidden rows and no-op drags must not change the order")

            try dragRow(from: rect, to: done, in: window)
            let expected: [ToolbarSlot] = [.tool(.line), .cancel, .copy, .tool(.rect)] + hidden
            XCTAssertEqual(app.config.toolbar.mainOrder, expected)
            XCTAssertEqual(app.config.toolbar.hidden, toolbar.hidden)

            await withCheckedContinuation { done in app.flushPreferences { done.resume() } }
            let saved = AirSnipConfig.load(from: app.configURL).toolbar
            XCTAssertEqual(saved.mainOrder, expected)
            XCTAssertEqual(saved.hidden, toolbar.hidden)
        }
    }

    @MainActor
    func testLoginRowReflectsWindowActivationInGeneralAndSearch() async throws {
        _ = NSApplication.shared
        let restoreAX = LocalAccessibility.enable()
        defer { restoreAX() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let configURL = root.appendingPathComponent("config.json")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: root) }
        var config = AirSnipConfig()
        config.language = .en
        config.autoStart = true // The saved bool must not override the external service.
        try config.save(to: configURL)
        let app = AirSnipAppController(configURL: configURL, pinPasteboard: board)
        defer { app.settingsController = nil }
        for query in ["", "autostart"] {
            var status = SMAppService.Status.notRegistered
            let login = LoginItemSettings(read: { status }, register: { XCTFail() }, unregister: { XCTFail() })
            let view = SettingsRootView(app: app, initialSearchQuery: query, recorder: ShortcutRecorder(),
                                        login: login, readPermissions: { (false, false) })
            let window = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 640),
                                        styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view)
            window.orderFront(nil)
            defer { window.close() }
            for (external, label) in [(SMAppService.Status.notRegistered, "Off"), (.enabled, "Enabled"),
                                      (.requiresApproval, "Awaiting approval"), (.notFound, "Service unavailable")] {
                status = external
                NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
                let clock = ContinuousClock()
                let deadline = clock.now.advanced(by: .seconds(2))
                func showsStatus() -> Bool {
                    login.status == external && !LocalAccessibility.matches(in: window) {
                        LocalAccessibility.value("accessibilityValue", on: $0) as? String == label
                    }.isEmpty
                }
                while !showsStatus(), clock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
                XCTAssertTrue(showsStatus(), "Missing status: \(label), query: '\(query)'")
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
        let search = NSSearchField(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
        window.contentView?.addSubview(search)
        window.makeKeyAndOrderFront(nil)
        _ = window.makeFirstResponder(nil)
        recorder.start("A") { _ in XCTFail("Typing into the focused search field must not record a shortcut") }
        XCTAssertTrue(window.makeFirstResponder(search))
        XCTAssertEqual(active, 0)
        XCTAssertNotNil(handlers.last?(key) ?? nil)
        for end in [{ window.orderOut(nil) }, { window.resignKey() }, { recorder.stop() }, { window.close() }] {
            recorder.start("A") { _ in XCTFail("Ended recording updated a binding") }
            end()
            XCTAssertNil(recorder.slot)
            XCTAssertEqual(active, 0)
            XCTAssertNotNil(handlers.last?(key) ?? nil)
        }
    }

    @MainActor
    private func withToolbarSettings(
        toolbar: ToolbarConfig = ToolbarConfig(), language: AppLanguage = .en,
        tab: SettingsTab = .toolbar, query: String = "",
        _ check: (NSWindow, AirSnipAppController) async throws -> Void
    ) async throws {
        _ = NSApplication.shared
        let restoreAX = LocalAccessibility.enable()
        let board = NSPasteboard.withUniqueName()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previousLanguage = L10n.current
        defer {
            restoreAX()
            L10n.current = previousLanguage
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
        let configURL = root.appendingPathComponent("config.json")
        var config = AirSnipConfig()
        config.language = language
        config.toolbar = toolbar
        try config.save(to: configURL)
        let app = AirSnipAppController(configURL: configURL, pinPasteboard: board)
        let login = LoginItemSettings(read: { .notRegistered }, register: { XCTFail() }, unregister: { XCTFail() })
        let view = SettingsRootView(app: app, initialTab: tab, initialSearchQuery: query,
                                    recorder: ShortcutRecorder(), login: login, readPermissions: { (false, false) })
        let window = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 640),
                                    styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
        defer {
            window.close()
            app.settingsController = nil
        }
        try await check(window, app)
    }

    @MainActor
    private func setting(_ text: String, in window: NSWindow) -> NSObject? {
        LocalAccessibility.matches(in: window) {
            LocalAccessibility.value("accessibilityLabel", on: $0) as? String == text
                || LocalAccessibility.value("accessibilityValue", on: $0) as? String == text
        }.first
    }

    @MainActor
    private func waitForSetting(_ text: String, in window: NSWindow) async throws -> NSObject {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if let element = setting(text, in: window) { return element }
            try await Task.sleep(for: .milliseconds(15))
        }
        return try XCTUnwrap(setting(text, in: window), "Missing setting: \(text)")
    }

    @MainActor
    private func settingFrame(_ element: NSObject) throws -> NSRect {
        try XCTUnwrap(LocalAccessibility.value("accessibilityFrame", on: element) as? NSValue).rectValue
    }

    @MainActor
    private func renderedOrderTrailingEdge(in window: NSWindow) async throws -> CGFloat {
        let subtitle = try await waitForSetting("List order (top to bottom) becomes toolbar order (left to right)", in: window)
        let restore = try await waitForSetting("Restore Default Order", in: window)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        repeat {
            let frame = try settingFrame(subtitle)
            // SwiftUI publishes its AX tree before the new page has been drawn.
            // This part of the subtitle extends past Visibility's short item count.
            let text = NSRect(x: frame.midX, y: frame.midY - 6, width: 45, height: 12)
            if try hasInk(in: text, window: window) { return try settingFrame(restore).maxX }
            try await Task.sleep(for: .milliseconds(15))
        } while clock.now < deadline
        XCTFail("The Button Order page was not drawn")
        return try settingFrame(restore).maxX
    }

    @MainActor
    private func hasDragHandle(at row: NSRect, trailingEdge: CGFloat, in window: NSWindow) throws -> Bool {
        // The handle is decorative and isn't in the AX tree. Sample the rendered
        // row's trailing edge (aligned with Restore Default Order), away from dividers.
        let area = NSRect(x: trailingEdge - 23, y: row.midY - 6, width: 23, height: 12)
        return try hasInk(in: area, window: window)
    }

    @MainActor
    private func hasInk(in area: NSRect, window: NSWindow) throws -> Bool {
        let view = try XCTUnwrap(window.contentView)
        let local = view.convert(window.convertFromScreen(area), from: nil)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: local))
        view.cacheDisplay(in: local, to: bitmap)
        var darkest: CGFloat = 1
        var lightest: CGFloat = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                darkest = min(darkest, color.redComponent)
                lightest = max(lightest, color.redComponent)
            }
        }
        return lightest - darkest > 0.14
    }

    @MainActor
    private func dragRow(from start: NSRect, to end: NSRect, in window: NSWindow) throws {
        let origin = window.convertPoint(fromScreen: NSPoint(x: start.midX, y: start.midY))
        let destination = window.convertPoint(fromScreen: NSPoint(x: end.midX, y: end.midY))
        func send(_ type: NSEvent.EventType, at fraction: CGFloat) throws {
            let location = NSPoint(x: origin.x + (destination.x - origin.x) * fraction,
                                   y: origin.y + (destination.y - origin.y) * fraction)
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
        }
        try send(.leftMouseDown, at: 0)
        for fraction in [0.2, 0.5, 0.8, 1.0] { try send(.leftMouseDragged, at: fraction) }
        try send(.leftMouseUp, at: 1)
    }

    @MainActor
    private func pressSetting(_ text: String, in window: NSWindow) async throws {
        let element = try await waitForSetting(text, in: window)
        XCTAssertTrue((element as AnyObject).accessibilityPerformPress?() ?? false, "Could not click \(text)")
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
