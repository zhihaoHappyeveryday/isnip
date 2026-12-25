import AppKit
import AirSnipCore
import ServiceManagement
import SwiftUI
import Carbon
import XCTest
@testable import AirSnipApp

final class SettingsInteractionTests: XCTestCase {
    private let loginItemsSettingsURL = "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"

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
        window.orderFrontRegardless()
        defer { window.close() }

        @MainActor func prepareKeyboardWindow() async throws {
            app.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(2))
            repeat {
                // XCTest hasn't run NSApplication's event loop before sending the menu key.
                while let event = app.nextEvent(matching: .appKitDefined, until: .distantPast,
                                                inMode: .default, dequeue: true) {
                    app.sendEvent(event)
                }
                if app.isActive, window.isKeyWindow { return }
                try await Task.sleep(for: .milliseconds(15))
            } while clock.now < deadline
            XCTFail("The native menu test window did not become key")
        }

        try await prepareKeyboardWindow()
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
        func openMenu(select index: Int? = nil, withKeyboard: Bool = false) throws {
            var enteredTracking = false
            // Space and AX still open the real menu. Select via its native
            // target/action instead of racing AppKit's menu navigation queue.
            let action = Timer(timeInterval: 0.03, repeats: false) { _ in
                MainActor.assumeIsolated {
                    guard let menu = picker.menu else { return }
                    enteredTracking = true
                    if let index { menu.performActionForItem(at: index) }
                    menu.cancelTrackingWithoutAnimation()
                }
            }
            RunLoop.main.add(action, forMode: .eventTracking)
            defer { action.invalidate() }
            if withKeyboard {
                let space = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: UInt16(kVK_Space)))
                window.sendEvent(space)
            } else {
                XCTAssertTrue((menuAX as AnyObject).accessibilityPerformPress?() ?? false)
            }
            XCTAssertTrue(enteredTracking, "The popup did not open its native menu")
        }
        try openMenu()
        XCTAssertEqual(choice, 1)
        try await prepareKeyboardWindow()
        try openMenu(select: 1, withKeyboard: true)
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
    func testRegisterBindingsHandlesRemainingGlobalKeyboardMouseAndLocalizedConflicts() {
        var config = HotkeyConfig()
        config.longshotCapture = HotkeyBinding(keyCode: nil, modifiers: [], mouseButton: .side1)
        config.ocrCapture = HotkeyBinding(keyCode: nil, modifiers: [], mouseButton: .middle)
        config.togglePinsVisibility = HotkeyBinding(keyCode: kVK_ANSI_H, modifiers: [.control, .option])
        config.pinBorderToggle = .unbound

        var keys: [GlobalHotkeyManager.Action: HotkeyBinding] = [:]
        var mice: [GlobalHotkeyManager.Action: MouseExtraButton] = [:]
        let failures = GlobalHotkeyManager.registerBindings(
            config, lang: .zhHans,
            keyboard: { action, binding in keys[action] = binding; return true },
            mouse: { action, button in mice[action] = button }
        )
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(Set(keys.keys), [.screenshot, .windowCapture, .pin, .togglePinsVisibility])
        XCTAssertEqual(mice, [.longshotCapture: .side1, .ocrCapture: .middle])

        let zhConflicts = GlobalHotkeyManager.registerBindings(
            config, lang: .zhHans,
            keyboard: { action, _ in action != .screenshot && action != .togglePinsVisibility },
            mouse: { _, _ in }
        )
        XCTAssertEqual(zhConflicts, ["截图（⌃A）已被占用", "隐藏/显示全部贴图（⌃⌥H）已被占用"])

        let enConflicts = GlobalHotkeyManager.registerBindings(
            config, lang: .en,
            keyboard: { action, _ in action != .windowCapture && action != .pin },
            mouse: { _, _ in }
        )
        XCTAssertEqual(enConflicts, ["Capture Window (⌃S) is already in use", "Pin or Restore (F3) is already in use"])
    }

    @MainActor
    func testPinVisibilityShortcutCanBeRecordedClearedAndResetFromPageAndSearch() async throws {
        let key = HotkeyBinding(keyCode: kVK_ANSI_H, modifiers: [.control, .option])
        for language in [AppLanguage.zhHans, .en] {
            let title = language.isEnglish ? "Hide / Show All Pins" : "隐藏/显示全部贴图"
            for query in ["", title] {
                var receiveKey: ShortcutRecorder.EventHandler?
                let recorder = ShortcutRecorder(install: { handler in
                    receiveKey = handler
                    return NSObject()
                }, remove: { _ in receiveKey = nil })
                try await withSettingsWindow(language: language, tab: .hotkeys, query: query, recorder: recorder) { window, app in
                    var registered: [GlobalHotkeyManager.Action: HotkeyBinding] = [:]
                    app.hotkeyManager.keyboardRegistrationOverride = { action, binding in
                        registered[action] = binding
                        return true
                    }
                    func checkRegistration(_ visibilityBinding: HotkeyBinding?, file: StaticString = #filePath, line: UInt = #line) {
                        XCTAssertNotNil(registered[.screenshot], "The settings change must apply the bindings", file: file, line: line)
                        XCTAssertEqual(registered[.togglePinsVisibility], visibilityBinding, file: file, line: line)
                        registered.removeAll()
                    }

                    _ = try await waitForSetting(title, in: window)
                    app.hotkeyManager.apply(hotkeys: app.config.hotkeys, lang: language)
                    checkRegistration(nil)
                    try await pressSetting(HotkeyBinding.unbound.displayString(in: language), in: window)
                    XCTAssertNotNil(recorder.slot)
                    let event = try XCTUnwrap(NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [.control, .option], timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, characters: "h", charactersIgnoringModifiers: "h",
                        isARepeat: false, keyCode: UInt16(kVK_ANSI_H)
                    ))
                    XCTAssertNil(try XCTUnwrap(receiveKey)(event))
                    let boundAction = try XCTUnwrap(registered.first(where: { $0.value == key })?.key)
                    checkRegistration(key)
                    if language == .en, query.isEmpty {
                        let image = try XCTUnwrap(PixelBufferRGBA(
                            width: 80, height: 60, rgba: Array(repeating: 255, count: 80 * 60 * 4)
                        ).makeCGImage())
                        XCTAssertTrue(app.pinManager.createPin(
                            cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: app.config
                        ))
                        defer { app.pinManager.finishQuit(true) }
                        try deliverCarbonHotkey(boundAction)
                        XCTAssertEqual(app.pinManager.hiddenCount, 1)
                        try deliverCarbonHotkey(boundAction)
                        XCTAssertEqual(app.pinManager.hiddenCount, 0)
                    }
                    try await pressSetting(language.isEnglish ? "Clear shortcut for \(title)" : "清除「\(title)」快捷键", in: window)
                    checkRegistration(nil)

                    if query.isEmpty {
                        app.updateConfig { $0.hotkeys.togglePinsVisibility = key }
                        checkRegistration(key)
                        try await pressSetting(language.isEnglish ? "Reset Defaults" : "恢复默认", in: window)
                        checkRegistration(nil)
                    }
                    await withCheckedContinuation { done in app.flushPreferences { done.resume() } }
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

        try await withSettingsWindow(toolbar: toolbar) { window, app in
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
            try await withSettingsWindow(language: language, tab: .general, query: query) { window, _ in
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
        try await withSettingsWindow(toolbar: toolbar) { window, _ in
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
                // Top category tabs (e.g. "OCR") can share a name with a toolbar row; match below the order heading.
                _ = try await waitForSetting(name, in: window)
                let match = try XCTUnwrap(LocalAccessibility.matches(in: window) {
                    LocalAccessibility.value("accessibilityLabel", on: $0) as? String == name
                        || LocalAccessibility.value("accessibilityValue", on: $0) as? String == name
                }.first { (try? settingFrame($0).midY) ?? .infinity < top.midY },
                "Missing toolbar row below Drag to Reorder: \(name)")
                rows.append((slot, try settingFrame(match)))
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
        let stylesHidden = ToolbarConfig(hidden: [ToolbarSlot.fill.key])
        try await withSettingsWindow(toolbar: stylesHidden, page: .order) { window, _ in
            let restore = try settingFrame(await waitForSetting("Restore Default Order", in: window))
            let row = try settingFrame(await waitForSetting("Rectangle", in: window))
            XCTAssertTrue(try hasDragHandle(at: row, trailingEdge: restore.maxX, in: window))
            XCTAssertNil(setting("Show them again in Visibility", in: window))
            XCTAssertNil(setting(hint, in: window))
        }

        let onlyCancel = ToolbarSlot.defaultMainOrder.filter { $0 != .cancel }
        for hideEntireToolbar in [false, true] {
            let slots = hideEntireToolbar ? ToolbarSlot.hideableSlots : onlyCancel
            try await withSettingsWindow(toolbar: ToolbarConfig(hidden: slots.map(\.key)), page: .order) { window, _ in
                let restore = try settingFrame(await waitForSetting("Restore Default Order", in: window))
                let cancel = try settingFrame(await waitForSetting("Cancel", in: window))
                XCTAssertFalse(try hasDragHandle(at: cancel, trailingEdge: restore.maxX, in: window))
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
        try await withSettingsWindow(toolbar: toolbar) { window, app in
            try await pressSetting("Button Order", in: window)
            let rect = try settingFrame(await waitForSetting("Rectangle", in: window))
            let done = try settingFrame(await waitForSetting("Done", in: window))
            let ellipse = try settingFrame(await waitForSetting("Ellipse", in: window))

            let write = app.preferences.write
            app.preferences.write = { config, url in
                XCTFail("Hidden rows and no-op drags must not write preferences")
                try write(config, url)
            }
            try dragRow(from: ellipse, to: rect, in: window)
            try dragRow(from: rect, to: rect.offsetBy(dx: 20, dy: 0), in: window)
            XCTAssertEqual(app.config.toolbar, toolbar, "Hidden rows and no-op drags must not change the order")
            await withCheckedContinuation { done in app.flushPreferences { done.resume() } }
            app.preferences.write = write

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
    func testToolbarOrderDoesNotCommitAnInterruptedDrag() async throws {
        try await withSettingsWindow { window, app in
            try await pressSetting("Button Order", in: window)
            let first = try settingFrame(await waitForSetting("Rectangle", in: window))
            let fourth = try settingFrame(await waitForSetting("Arrow", in: window))
            let destination = NSPoint(x: first.midX, y: fourth.midY)
            try sendMouse(.leftMouseDown, at: NSPoint(x: first.midX, y: first.midY), in: window)
            try sendMouse(.leftMouseDragged, at: destination, in: window)
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            try sendMouse(.leftMouseUp, at: destination, in: window)

            XCTAssertEqual(app.config.toolbar, ToolbarConfig())
            await withCheckedContinuation { done in app.flushPreferences { done.resume() } }
        }
    }

    @MainActor
    func testToolbarOrderDragReachesOffscreenButtonsAtMinimumWindowHeight() async throws {
        try await withSettingsWindow { window, app in
            window.setContentSize(NSSize(width: 880, height: 500))
            try await pressSetting("Button Order", in: window)
            let first = try settingFrame(await waitForSetting("Rectangle", in: window))
            let viewportBottom = window.convertPoint(toScreen: .zero).y

            @MainActor func lastRowIsVisible() throws -> Bool {
                guard let done = setting("Done", in: window) else { return false }
                return try settingFrame(done).midY > viewportBottom + 30
            }
            XCTAssertFalse(try lastRowIsVisible(), "The last row must begin offscreen")
            let edge = NSPoint(x: first.midX, y: viewportBottom + 6)
            try sendMouse(.leftMouseDown, at: NSPoint(x: first.midX, y: first.midY), in: window)
            try sendMouse(.leftMouseDragged, at: edge, in: window)

            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(2))
            while try !lastRowIsVisible(), clock.now < deadline {
                try await Task.sleep(for: .milliseconds(15))
            }
            XCTAssertTrue(try lastRowIsVisible(), "Holding the drag at the edge should scroll the settings page")
            XCTAssertEqual(app.config.toolbar, ToolbarConfig(), "Do not write while the mouse is still down")
            try sendMouse(.leftMouseUp, at: edge, in: window)

            XCTAssertEqual(app.config.toolbar.mainOrder, Array(ToolbarSlot.defaultMainOrder.dropFirst()) + [.tool(.rect)])
            await withCheckedContinuation { done in app.flushPreferences { done.resume() } }
        }
    }

    @MainActor
    func testLoginItemCanBeEnabledFromNotFound() async throws {
        for (language, query) in [(AppLanguage.en, "autostart"), (.zhHans, "")] {
            var systemStatus = SMAppService.Status.notFound
            var registrations = 0
            let login = LoginItemSettings(read: { systemStatus }, register: {
                registrations += 1
                systemStatus = .enabled
            }, unregister: { XCTFail("Enabling must not unregister the login item") })

            try await withSettingsWindow(language: language, tab: .general, query: query, login: login) { window, app in
                _ = try await waitForSetting(language.isEnglish ? "Off" : "未开启", in: window)
                try await pressLoginItemChoice(language.isEnglish ? "On" : "开启", language: language, in: window)
                _ = try await waitForSetting(language.isEnglish ? "Enabled" : "已开启", in: window)
                XCTAssertEqual(registrations, 1)
                XCTAssertEqual(login.status, .enabled)
                XCTAssertFalse(app.config.autoStart, "The legacy preference must not be written")
            }
        }
    }

    @MainActor
    func testLoginItemAwaitingApprovalOffersSystemSettings() async throws {
        var systemStatus = SMAppService.Status.notFound
        var withdrawals = 0
        let login = LoginItemSettings(read: { systemStatus }, register: {
            systemStatus = .requiresApproval
        }, unregister: {
            withdrawals += 1
            systemStatus = .notRegistered
        })
        var openedURLs: [URL] = []

        try await withSettingsWindow(
            tab: .general, query: "autostart", login: login, openURL: { openedURLs.append($0) }
        ) { window, _ in
            try await pressSetting("On", in: window)
            _ = try await waitForSetting("Awaiting approval", in: window)
            XCTAssertEqual(login.status, .requiresApproval)
            XCTAssertNil(setting("Enabled", in: window))
            XCTAssertTrue(openedURLs.isEmpty, "Approval must not open System Settings automatically")

            try await pressSetting("Open Login Items Settings", in: window)
            XCTAssertEqual(openedURLs.map(\.absoluteString), [loginItemsSettingsURL])

            try await pressLoginItemChoice("Off", language: .en, in: window)
            XCTAssertEqual(withdrawals, 1, "Pending registration must be removable from the row")
            XCTAssertEqual(login.status, .notRegistered)
        }
    }

    @MainActor
    func testLoginItemUnconfirmedRegistrationStaysOffAndOffersSystemSettings() async throws {
        var systemStatus = SMAppService.Status.notFound
        var registrations = 0
        var openedURLs: [URL] = []
        let login = LoginItemSettings(read: { systemStatus }, register: {
            registrations += 1
        }, unregister: { XCTFail("Enabling must not unregister the login item") })

        try await withSettingsWindow(
            tab: .general, query: "autostart", login: login, openURL: { openedURLs.append($0) }
        ) { window, app in
            try await pressSetting("On", in: window)
            XCTAssertEqual(registrations, 1)
            XCTAssertEqual(login.status, .notFound)
            _ = try await waitForSetting("Off · Could not complete the add request", in: window)
            XCTAssertNil(setting("Enabled", in: window))
            XCTAssertFalse(app.config.autoStart)
            XCTAssertTrue(openedURLs.isEmpty, "A failure must not open System Settings automatically")

            try await pressSetting("On", in: window)
            XCTAssertEqual(registrations, 2, "An unconfirmed registration must leave On available to retry")
            try await pressSetting("Open Login Items Settings", in: window)
            XCTAssertEqual(openedURLs.map(\.absoluteString), [loginItemsSettingsURL])
            systemStatus = .enabled
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            _ = try await waitForSetting("Enabled", in: window)
            XCTAssertNil(setting("Open Login Items Settings", in: window))
        }
    }

    @MainActor
    func testLoginItemRegistrationErrorShowsRefreshedStatusAndOffersSystemSettings() async throws {
        var systemStatus = SMAppService.Status.notFound
        var openedURLs: [URL] = []
        let login = LoginItemSettings(read: { systemStatus }, register: {
            systemStatus = .notRegistered
            throw CocoaError(.fileWriteNoPermission)
        }, unregister: { XCTFail("Enabling must not unregister the login item") })

        try await withSettingsWindow(
            language: .zhHans, tab: .general, login: login, openURL: { openedURLs.append($0) }
        ) { window, app in
            try await pressLoginItemChoice("开启", language: .zhHans, in: window)
            _ = try await waitForSetting("未开启 · 添加登录项请求失败", in: window)
            XCTAssertEqual(login.status, .notRegistered, "Read the system state even when register throws")
            XCTAssertNil(setting("已开启", in: window))
            XCTAssertFalse(app.config.autoStart)

            try await pressSetting("打开登录项设置", in: window)
            XCTAssertEqual(openedURLs.map(\.absoluteString), [loginItemsSettingsURL])
        }
    }

    @MainActor
    func testLoginItemUnregistrationErrorKeepsEnabledAndOffersSystemSettings() async throws {
        var openedURLs: [URL] = []
        let login = LoginItemSettings(
            read: { .enabled },
            register: { XCTFail("Disabling must not register the login item") },
            unregister: { throw CocoaError(.fileWriteNoPermission) }
        )

        try await withSettingsWindow(
            tab: .general, query: "autostart", login: login, openURL: { openedURLs.append($0) }
        ) { window, _ in
            _ = try await waitForSetting("Enabled", in: window)
            try await pressLoginItemChoice("Off", language: .en, in: window)
            _ = try await waitForSetting("Enabled · Could not complete the remove request", in: window)
            XCTAssertEqual(login.status, .enabled)

            try await pressSetting("Open Login Items Settings", in: window)
            XCTAssertEqual(openedURLs.map(\.absoluteString), [loginItemsSettingsURL])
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
        config.lastSaveDirectory = root.path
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
                                      (.requiresApproval, "Awaiting approval"), (.notFound, "Off")] {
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
    func testResetPermissionDoesNotRunBeforeConfirmation() async throws {
        var resets: [PermissionReset] = []
        try await withSettingsWindow(tab: .general, resetPermission: { resets.append($0) }) { window, _ in
            try await pressSetting("Reset", in: window)
            XCTAssertTrue(resets.isEmpty, "Pressing Reset in Settings must not change OS permissions before confirmation")
        }
    }

    @MainActor
    func testCompressionOptionsCanBePreconfiguredInSearchButNotOnTheCapturePage() async throws {
        for query in ["", "compress"] {
            for enabled in [false, true] {
                try await withSettingsWindow(tab: .captureAndPin, query: query, configure: {
                    $0.smartPngCompression = enabled
                }) { window, app in
                    let balanced = try await waitForSetting("Balanced", in: window)
                    _ = (balanced as AnyObject).accessibilityPerformPress?()
                    let canChangeOptions = enabled || !query.isEmpty
                    XCTAssertEqual(app.config.pngCompressionQuality, canChangeOptions ? .balanced : .visuallyLossless)

                    let row = try settingFrame(await waitForSetting("Compress Clipboard Images", in: window))
                    let off = try XCTUnwrap(LocalAccessibility.matches(in: window) {
                        LocalAccessibility.value("accessibilityLabel", on: $0) as? String == "Off"
                    }.first { abs(try settingFrame($0).midY - row.midY) < 16 })
                    _ = (off as AnyObject).accessibilityPerformPress?()
                    XCTAssertEqual(app.config.compressClipboardPng, !canChangeOptions)
                }
            }
        }
    }

    @MainActor
    func testSaveLocationFollowsAskBeforeSaveOnTheCapturePage() async throws {
        try await withSettingsWindow(tab: .captureAndPin) { window, app in
            let askFrame = try settingFrame(await waitForSetting("Ask Where to Save Each Time", in: window))
            let saveFrame = try settingFrame(await waitForSetting("Save Location", in: window))
            XCTAssertGreaterThan(askFrame.midY, saveFrame.midY)
            let hasRowBetween = try LocalAccessibility.matches(in: window) {
                LocalAccessibility.value("accessibilityRole", on: $0) as? String == NSAccessibility.Role.staticText.rawValue
            }.contains { element in
                let frame = try settingFrame(element)
                // Titles share the same left edge; ignore path and control labels.
                return abs(frame.minX - askFrame.minX) < 1 && frame.midY < askFrame.midY && frame.midY > saveFrame.midY
            }
            XCTAssertFalse(hasRowBetween, "Save Location must immediately follow Ask Where to Save Each Time")

            @MainActor func button(_ label: String, inRow row: NSRect) throws -> NSObject {
                let buttons = LocalAccessibility.matches(in: window) {
                    LocalAccessibility.value("accessibilityRole", on: $0) as? String == NSAccessibility.Role.button.rawValue
                        && LocalAccessibility.value("accessibilityLabel", on: $0) as? String == label
                }
                return try XCTUnwrap(buttons.first { abs(try settingFrame($0).midY - row.midY) < 16 }, label)
            }

            let path = OutputService.displayPath(for: OutputService.defaultSaveDirectoryURL(for: app.config))
            @MainActor func saveLocationContrasts(enabled: Bool) throws -> [(label: String, contrast: CGFloat)] {
                let pathFrame = try settingFrame(XCTUnwrap(setting(path, in: window)))
                var contrasts = [("Path", try renderedContrast(at: pathFrame, in: window))]
                for label in ["Copy", "Open", "Change…"] {
                    let action = try button(label, inRow: saveFrame)
                    // Check interaction without invoking the clipboard, Finder or the folder picker.
                    XCTAssertEqual(LocalAccessibility.value("isAccessibilityEnabled", on: action) as? Bool, enabled, label)
                    contrasts.append((label, try renderedContrast(at: settingFrame(action), in: window)))
                }
                return contrasts
            }

            XCTAssertFalse(app.config.askBeforeSave)
            let enabledContrasts = try saveLocationContrasts(enabled: true)
            for ask in [true, false] {
                let choice = try button(ask ? "On" : "Off", inRow: askFrame)
                XCTAssertTrue((choice as AnyObject).accessibilityPerformPress?() ?? false)
                XCTAssertEqual(app.config.askBeforeSave, ask)
                // Let the segmented switch's 0.14 s animation finish before sampling pixels.
                try await Task.sleep(for: .milliseconds(200))
                for (initial, current) in zip(enabledContrasts, try saveLocationContrasts(enabled: !ask)) {
                    if ask {
                        XCTAssertLessThan(current.contrast, initial.contrast * 0.8, initial.label)
                    } else {
                        XCTAssertEqual(current.contrast, initial.contrast, accuracy: 0.03, initial.label)
                    }
                }
            }
        }
    }

    @MainActor
    func testSaveLocationCanBePreconfiguredInSearchWhileAskBeforeSaveIsOn() async throws {
        try await withSettingsWindow(tab: .captureAndPin, query: "save location", configure: {
            $0.askBeforeSave = true
        }) { window, _ in
            _ = try await waitForSetting("Save Location", in: window)
            let change = try await waitForSetting("Change…", in: window)
            XCTAssertEqual(LocalAccessibility.value("isAccessibilityEnabled", on: change) as? Bool, true)
            XCTAssertNil(setting("Copy", in: window))
            XCTAssertNil(setting("Open", in: window))
        }
    }

    @MainActor
    func testPinHistoryDirectoryIsEditableInCaptureAndReadOnlyInAbout() async throws {
        try await withSettingsWindow(language: .zhHans, tab: .captureAndPin) { window, app in
            let saveFrame = try settingFrame(await waitForSetting("保存位置", in: window))
            let historyFrame = try settingFrame(await waitForSetting("贴图历史目录", in: window))
            XCTAssertGreaterThan(saveFrame.midY, historyFrame.midY)

            @MainActor func rowButtons(titleFrame: NSRect) throws -> [String] {
                try LocalAccessibility.matches(in: window) {
                    LocalAccessibility.value("accessibilityRole", on: $0) as? String == NSAccessibility.Role.button.rawValue
                }.compactMap { element -> String? in
                    guard abs(try settingFrame(element).midY - titleFrame.midY) < 16 else { return nil }
                    return LocalAccessibility.value("accessibilityLabel", on: element) as? String
                }
            }

            let defaultButtons = try rowButtons(titleFrame: historyFrame)
            XCTAssertTrue(defaultButtons.contains("打开"))
            XCTAssertTrue(defaultButtons.contains("更改…"))
            XCTAssertFalse(defaultButtons.contains("恢复默认"))

            app.updateConfig { $0.pinHistoryDirectory = "/tmp/custom-pin-history" }
            _ = try await waitForSetting("恢复默认", in: window)
            try await pressSetting("恢复默认", in: window)
            XCTAssertNil(app.config.pinHistoryDirectory)
        }

        try await withSettingsWindow(language: .zhHans, tab: .about) { window, app in
            app.updateConfig { $0.pinHistoryDirectory = "/tmp/custom-pin-history" }
            let historyFrame = try settingFrame(await waitForSetting("贴图历史目录", in: window))
            let rowButtons = try LocalAccessibility.matches(in: window) {
                LocalAccessibility.value("accessibilityRole", on: $0) as? String == NSAccessibility.Role.button.rawValue
            }.compactMap { element -> String? in
                guard abs(try settingFrame(element).midY - historyFrame.midY) < 16 else { return nil }
                return LocalAccessibility.value("accessibilityLabel", on: element) as? String
            }
            XCTAssertTrue(rowButtons.contains("打开"))
            XCTAssertFalse(rowButtons.contains("更改…"))
            XCTAssertFalse(rowButtons.contains("恢复默认"))
            XCTAssertNil(setting("更改…", in: window))
            XCTAssertNil(setting("恢复默认", in: window))
        }

        try await withSettingsWindow(language: .zhHans, query: "贴图历史目录") { window, _ in
            _ = try await waitForSetting("贴图历史目录", in: window)
            _ = try await waitForSetting("更改…", in: window)
            let captureSubtitle = LocalAccessibility.matches(in: window) {
                LocalAccessibility.value("accessibilityRole", on: $0) as? String == NSAccessibility.Role.staticText.rawValue
                    && LocalAccessibility.value("accessibilityValue", on: $0) as? String == "截图"
            }
            XCTAssertFalse(captureSubtitle.isEmpty)
        }
    }

    @MainActor
    private func withSettingsWindow(
        toolbar: ToolbarConfig = ToolbarConfig(), language: AppLanguage = .en,
        tab: SettingsTab = .toolbar, query: String = "", page: ToolbarSettingsPage = .visibility,
        recorder: ShortcutRecorder? = nil, login: LoginItemSettings? = nil,
        openURL: @escaping (URL) -> Void = { XCTFail("Unexpected URL: \($0)") },
        resetPermission: @escaping @MainActor (PermissionReset) -> Void = { _ in XCTFail("Unexpected permission reset") },
        configure: (inout AirSnipConfig) -> Void = { _ in },
        _ check: (NSWindow, AirSnipAppController) async throws -> Void
    ) async throws {
        _ = NSApplication.shared
        let restoreAX = LocalAccessibility.enable()
        let board = NSPasteboard.withUniqueName()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previousLanguage = L10n.current
        let previousTheme = ToastHUD.getTheme
        defer {
            restoreAX()
            L10n.current = previousLanguage
            ToastHUD.getTheme = previousTheme
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
        let configURL = root.appendingPathComponent("config.json")
        var config = AirSnipConfig()
        config.language = language
        config.toolbar = toolbar
        config.lastSaveDirectory = root.path
        configure(&config)
        try config.save(to: configURL)
        let app = AirSnipAppController(configURL: configURL, pinPasteboard: board)
        let login = login ?? LoginItemSettings(read: { .notRegistered }, register: { XCTFail() }, unregister: { XCTFail() })
        let view = SettingsRootView(app: app, initialTab: tab, initialSearchQuery: query,
                                    initialToolbarPage: page,
                                    recorder: recorder ?? ShortcutRecorder(), login: login,
                                    readPermissions: { (false, false) }, resetPermission: resetPermission)
        let window = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 640),
                                    styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        let testOpenURL = OpenURLAction { url in
            openURL(url)
            return .handled
        }
        window.contentView = NSHostingView(rootView: view.environment(\.openURL, testOpenURL))
        window.orderFront(nil)
        defer {
            window.close()
            app.hotkeyManager.unregisterAll()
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
    private func hasDragHandle(at row: NSRect, trailingEdge: CGFloat, in window: NSWindow) throws -> Bool {
        // The handle is decorative and isn't in the AX tree. Sample the rendered
        // row's trailing edge (aligned with Restore Default Order), away from dividers.
        let area = NSRect(x: trailingEdge - 23, y: row.midY - 6, width: 23, height: 12)
        // At 1× the antialiased hairlines can be fainter than at 2×.
        return try renderedContrast(at: area, in: window) > 0.10
    }

    @MainActor
    private func renderedContrast(at area: NSRect, in window: NSWindow) throws -> CGFloat {
        window.displayIfNeeded()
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
        return lightest - darkest
    }

    @MainActor
    private func dragRow(from start: NSRect, to end: NSRect, in window: NSWindow) throws {
        func send(_ type: NSEvent.EventType, at fraction: CGFloat) throws {
            let point = NSPoint(x: start.midX + (end.midX - start.midX) * fraction,
                                y: start.midY + (end.midY - start.midY) * fraction)
            try sendMouse(type, at: point, in: window)
        }
        try send(.leftMouseDown, at: 0)
        for fraction in [0.2, 0.5, 0.8, 1.0] { try send(.leftMouseDragged, at: fraction) }
        try send(.leftMouseUp, at: 1)
    }

    @MainActor
    private func sendMouse(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) throws {
        window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: window.convertPoint(fromScreen: point), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )))
    }

    @MainActor
    private func pressSetting(_ text: String, in window: NSWindow) async throws {
        let element = try await waitForSetting(text, in: window)
        XCTAssertTrue((element as AnyObject).accessibilityPerformPress?() ?? false, "Could not click \(text)")
    }

    @MainActor
    private func pressLoginItemChoice(_ choice: String, language: AppLanguage, in window: NSWindow) async throws {
        let title = language.isEnglish ? "Launch at Login" : "开机自动启动"
        let titleFrame = try settingFrame(await waitForSetting(title, in: window))
        let buttons = LocalAccessibility.matches(in: window) {
            LocalAccessibility.value("accessibilityLabel", on: $0) as? String == choice
                && LocalAccessibility.value("accessibilityRole", on: $0) as? String == NSAccessibility.Role.button.rawValue
        }
        // General has other switches with the same button labels. Use the one beside the login item title.
        let closestButton = try buttons.min { first, second in
            let firstDistance = abs(try settingFrame(first).midY - titleFrame.midY)
            let secondDistance = abs(try settingFrame(second).midY - titleFrame.midY)
            return firstDistance < secondDistance
        }
        let button = try XCTUnwrap(closestButton, "Missing login item choice: \(choice)")
        XCTAssertTrue((button as AnyObject).accessibilityPerformPress?() ?? false, "Could not click \(choice) for \(title)")
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
