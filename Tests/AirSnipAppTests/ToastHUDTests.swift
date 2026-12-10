import AppKit
import AirSnipCore
import XCTest
@testable import AirSnipApp

@MainActor
var visibleToastWindow: NSWindow? {
    NSApp.windows.first { $0.identifier?.rawValue == "iSnip.toast" && $0.isVisible }
}

@MainActor
func toastTextFields(in view: NSView?) -> [NSTextField] {
    guard let view else { return [] }
    if let label = view as? NSTextField { return [label] }
    return view.subviews.flatMap { toastTextFields(in: $0) }
}

final class ToastHUDTests: XCTestCase {
    @MainActor
    func testCopyAndStatusUseTheSameCompactCapsule() throws {
        _ = NSApplication.shared
        for (title, kind, symbol) in [
            ("已复制", ToastHUD.Kind.success, nil), ("已保存", .success, nil),
            ("Copied", .success, nil), ("Saved", .success, nil),
            ("贴图穿透已开启", .information, "cursorarrow"), ("已重新抓屏", .information, "arrow.clockwise"),
            ("Click-through enabled", .information, "cursorarrow"), ("Recaptured", .information, "arrow.clockwise")
        ] {
            let presentation = ToastHUD.show(title, kind: kind, symbol: symbol, duration: .infinity)
            defer { ToastHUD.dismiss(presentation) }
            let panel = try XCTUnwrap(visibleToast)
            let card = try XCTUnwrap(panel.contentView)
            let label = try XCTUnwrap(toastTextFields(in: card).first)

            XCTAssertEqual(panel.frame.height, 37, title)
            XCTAssertEqual(card.subviews.first?.layer?.cornerRadius, 18.5, title)
            XCTAssertEqual(label.stringValue, title)
            XCTAssertEqual(label.font?.pointSize, 14)
            XCTAssertLessThan(label.frame.height, 24, title)
            XCTAssertEqual(label.frame.minX + 2, 37, title) // NSTextField has a 2 pt text inset.
            XCTAssertEqual(panel.frame.width - label.frame.maxX + 2, 13, title)
            if title == "已复制" { XCTAssertEqual(panel.frame.width, 92, accuracy: 2) }
        }
    }

    @MainActor
    func testSameCompletionMovesToCurrentSourceFrameAndRetiresOldHandle() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let base = screen.visibleFrame.insetBy(dx: 100, dy: 80)
        var destination = base
        let resolve = ToastHUD.resolveDisplay
        defer { ToastHUD.resolveDisplay = resolve }
        ToastHUD.resolveDisplay = { id in id == 41 ? (screen, base) : (screen, destination) }
        let a = ToastHUD.show("Copied", kind: .success, sourceDisplayID: 41)
        let panel = try XCTUnwrap(visibleToast)
        destination = base.offsetBy(dx: 63, dy: -17)
        let b = ToastHUD.show("Copied", kind: .success, sourceDisplayID: 42)
        defer { ToastHUD.dismiss(b) }
        ToastHUD.dismiss(a)
        XCTAssertTrue(visibleToast === panel)
        XCTAssertEqual(panel.frame.midX, destination.midX, accuracy: 1)
        XCTAssertEqual(panel.frame.maxY, destination.maxY - 22, accuracy: 1)
        var lookups: [UInt32] = []
        ToastHUD.resolveDisplay = { id in lookups.append(id); return nil } // B was unplugged
        for source: UInt32? in [42, nil] {
            let fallback = ToastHUD.show("Copied", kind: .success, sourceDisplayID: source)
            ToastHUD.dismiss(b)
            let current = try XCTUnwrap(visibleToast)
            XCTAssertEqual(current.frame.midX, screen.visibleFrame.midX, accuracy: 1)
            XCTAssertEqual(current.frame.maxY, screen.visibleFrame.maxY - 22, accuracy: 1)
            ToastHUD.dismiss(fallback)
        }
        XCTAssertEqual(lookups, [42])
    }

    @MainActor
    func testAnOlderDismissRequestCannotHideARefreshedToast() async throws {
        _ = NSApplication.shared
        let original = ToastHUD.show("Recognizing Text", kind: .information, duration: .infinity)
        let panel = try XCTUnwrap(visibleToast)
        let refreshed = ToastHUD.show("Recognizing Text", kind: .information, duration: .infinity)
        defer { ToastHUD.dismiss(refreshed) }

        XCTAssertTrue(visibleToast === panel)
        ToastHUD.dismiss(original)
        XCTAssertTrue(visibleToast === panel)
    }

    @MainActor
    func testRepeatedToastKeepsItsWindowAndRestartsItsTimer() async throws {
        _ = NSApplication.shared
        let clock = FeedbackTestClock()
        clock.installForToastDismissal(in: self)
        func showLimit() -> ToastHUD.Presentation {
            ToastHUD.show("贴图已达上限", kind: .warning, detail: "关闭贴图，腾出位置后再试", countText: "4 / 4")
        }
        let original = showLimit()
        defer { ToastHUD.dismiss(original) }
        let panel = try XCTUnwrap(visibleToast)
        let level = panel.level
        let frame = panel.frame
        let cardLayer = try XCTUnwrap(panel.contentView?.layer)
        func entranceScale() -> CABasicAnimation? {
            cardLayer.animationKeys()?.compactMap { cardLayer.animation(forKey: $0) as? CABasicAnimation }
                .first { $0.keyPath == "transform" }
        }
        let scale = try XCTUnwrap(entranceScale())
        let start = CATransform3DGetAffineTransform(try XCTUnwrap((scale.fromValue as? NSValue)?.caTransform3DValue))
        let center = CGPoint(x: frame.width * (0.5 - cardLayer.anchorPoint.x), y: frame.height * (0.5 - cardLayer.anchorPoint.y))
        XCTAssertEqual(start.a, 0.97, accuracy: 0.001)
        XCTAssertEqual(start.d, 0.97, accuracy: 0.001)
        XCTAssertEqual(center.applying(start).x, center.x, accuracy: 0.001)
        XCTAssertEqual(center.applying(start).y, center.y, accuracy: 0.001)
        XCTAssertTrue(CATransform3DIsIdentity(try XCTUnwrap((scale.toValue as? NSValue)?.caTransform3DValue)))
        XCTAssertEqual(scale.duration, 0.14, accuracy: 0.001)

        try await Task.sleep(for: .milliseconds(330))
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.001)
        XCTAssertEqual(panel.frame, frame)
        clock.advance(to: 2)
        let existingEntrance = entranceScale()?.beginTime
        let refreshed = showLimit()
        defer { ToastHUD.dismiss(refreshed) }
        XCTAssertTrue(visibleToast === panel)
        XCTAssertEqual(panel.level, level)
        XCTAssertEqual(entranceScale()?.beginTime, existingEntrance, "Refreshing should not replay entrance")
        XCTAssertEqual(clock.pendingDeadlines, [5])
        clock.advance(to: 3, deliveringCancelled: true)
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.001)
        XCTAssertTrue(visibleToast === panel)

        clock.advance(to: 5)
        XCTAssertTrue(panel.isVisible, "The current toast fades before ordering out")
        XCTAssertNil(entranceScale(), "Exit must not scale the card")
        XCTAssertEqual(panel.frame, frame)
        try await Task.sleep(for: .milliseconds(360))
        XCTAssertNil(visibleToast)
        XCTAssertFalse(ToastHUD.isShowing)
    }

    @MainActor
    func testChangedCountReplacesTheToastAndSurvivesTheOldDeadline() async throws {
        _ = NSApplication.shared
        let clock = FeedbackTestClock()
        clock.installForToastDismissal(in: self)
        let original = ToastHUD.show("Pin limit reached", kind: .warning, detail: "", countText: "4 / 4", duration: 0.5)
        defer { ToastHUD.dismiss(original) }
        let previous = try XCTUnwrap(visibleToast)
        XCTAssertEqual(previous.frame.height, 37, "Empty guidance should not add a row")
        clock.advance(to: 0.5)
        let current = ToastHUD.show("Pin limit reached", kind: .warning, countText: "7 / 5", duration: .infinity)
        defer { ToastHUD.dismiss(current) }
        let replacement = try XCTUnwrap(visibleToast)

        XCTAssertFalse(previous.isVisible)
        XCTAssertFalse(previous === replacement)
        XCTAssertEqual(replacement.frame.height, 37, "A warning without guidance stays compact")
        XCTAssertEqual(toastTextFields(in: replacement.contentView).map(\.stringValue), ["Pin limit reached", "7 / 5"])
        ToastHUD.dismiss(original)
        try await Task.sleep(for: .milliseconds(360))
        XCTAssertTrue(visibleToast === replacement)
        XCTAssertEqual(replacement.alphaValue, 1, accuracy: 0.001)
    }

    @MainActor
    func testRefreshingDuringFadeRestoresTheSameToastWithoutMovingIt() async throws {
        _ = NSApplication.shared
        let clock = FeedbackTestClock()
        clock.installForToastDismissal(in: self)
        let original = ToastHUD.show("Recaptured", kind: .information, symbol: "arrow.clockwise")
        defer { ToastHUD.dismiss(original) }
        let toast = try XCTUnwrap(visibleToast)
        let frame = toast.frame
        try await Task.sleep(for: .milliseconds(260))

        clock.advance(to: 1.5)
        XCTAssertTrue(toast.isVisible)
        let refreshed = ToastHUD.show("Recaptured", kind: .information, symbol: "arrow.clockwise", duration: .infinity)
        defer { ToastHUD.dismiss(refreshed) }
        XCTAssertTrue(visibleToast === toast)
        XCTAssertEqual(toast.alphaValue, 1, accuracy: 0.001)
        XCTAssertEqual(toast.frame, frame)
        ToastHUD.dismiss(original)
        try await Task.sleep(for: .milliseconds(360))
        XCTAssertTrue(visibleToast === toast)
        XCTAssertEqual(toast.alphaValue, 1, accuracy: 0.001)
        XCTAssertEqual(toast.frame, frame)
    }

    @MainActor
    func testDeferredProgressCanBeWithdrawnBeforeOrAfterConfirmationEnds() throws {
        _ = NSApplication.shared
        let clock = FeedbackTestClock()
        clock.installForToastDismissal(in: self)
        for withdrawEarly in [true, false] {
            let confirmation = ToastHUD.show("Press Esc again", kind: .warning, duration: 1.8, isConfirmation: true)
            let panel = try XCTUnwrap(visibleToast)
            let progress = ToastHUD.show("Saving", kind: .information, duration: .infinity)
            if withdrawEarly { ToastHUD.dismiss(progress) }
            XCTAssertTrue(visibleToast === panel)
            ToastHUD.dismiss(confirmation)
            if !withdrawEarly {
                XCTAssertEqual(toastTextFields(in: visibleToast?.contentView).first?.stringValue, "Saving")
                clock.advance(to: clock.now + 2, deliveringCancelled: true)
                XCTAssertTrue(ToastHUD.isShowing)
                ToastHUD.dismiss(progress)
            }
            XCTAssertNil(visibleToast)
            XCTAssertTrue(clock.pendingDeadlines.isEmpty)
        }
    }

    @MainActor
    func testDwellDefaultsStartAtPresentationAndExplicitDurationsWin() {
        _ = NSApplication.shared
        let clock = FeedbackTestClock()
        clock.installForToastDismissal(in: self)

        for (kind, detail, duration, expected) in [
            (ToastHUD.Kind.success, nil, nil, [1.0]),
            (.information, nil, nil, [1.5]),
            (.warning, nil, nil, [3.0]),
            (.warning, "Try again", nil, [3.0]),
            (.information, "Hold ⇧ Shift and scroll", 15, [15.0]),
            (.information, nil, .infinity, [])
        ] as [(ToastHUD.Kind, String?, TimeInterval?, [TimeInterval])] {
            let presentation = ToastHUD.show("Feedback", kind: kind, detail: detail, duration: duration)
            XCTAssertEqual(clock.pendingDeadlines, expected)
            XCTAssertTrue(ToastHUD.isShowing)
            ToastHUD.dismiss(presentation)
            XCTAssertFalse(ToastHUD.isShowing)
            XCTAssertTrue(clock.pendingDeadlines.isEmpty)
        }
    }

    @MainActor
    func testLongGuidanceWrapsAboveTheCaptureWindowWithoutTakingInput() async throws {
        _ = NSApplication.shared
        let overlay = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        overlay.level = .screenSaver
        let guidance = "Click the window again to retry, or drag a new selection around the content you want to capture across the screen."
        let short = ToastHUD.show("Window capture failed", kind: .warning, detail: "Try again", duration: .infinity, above: overlay)
        defer { ToastHUD.dismiss(short) }
        let shortHeight = try XCTUnwrap(visibleToast).frame.height
        let long = ToastHUD.show("Window capture failed", kind: .warning, detail: guidance, duration: .infinity, above: overlay)
        defer { ToastHUD.dismiss(long) }
        let toast = try XCTUnwrap(visibleToast)
        let card = try XCTUnwrap(toast.contentView)
        let detail = try XCTUnwrap(toastTextFields(in: card).first { $0.stringValue == guidance })

        XCTAssertGreaterThan(toast.frame.height, shortHeight)
        XCTAssertTrue(card.bounds.contains(card.convert(detail.bounds, from: detail)))
        XCTAssertEqual(detail.maximumNumberOfLines, 0)
        XCTAssertEqual(detail.lineBreakMode, .byWordWrapping)
        XCTAssertGreaterThan(toast.level.rawValue, overlay.level.rawValue)
        XCTAssertFalse(toast.canBecomeKey)
        XCTAssertFalse(toast.canBecomeMain)
        XCTAssertTrue(toast.ignoresMouseEvents)
    }

    @MainActor
    func testGuidanceAdaptsFromShortChineseToLongEnglishAndNarrowScreens() throws {
        _ = NSApplication.shared
        let screen = ToastTestScreen()
        let anchor = ToastTestAnchor(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        anchor.targetScreen = screen
        let short = ToastHUD.show("贴图已达上限", kind: .warning, detail: "关闭贴图，腾出位置后再试",
                                  countText: "4 / 4", duration: .infinity, above: anchor)
        defer { ToastHUD.dismiss(short) }
        let shortCard = try XCTUnwrap(visibleToast?.contentView)
        XCTAssertEqual(shortCard.bounds.size, NSSize(width: 260, height: 60))
        try assertGuidedLayout(of: shortCard, count: "4 / 4")

        let title = "Pinned image limit reached"
        let medium = ToastHUD.show(title, kind: .warning, detail: "Close an existing pinned image before trying again.",
                                   countText: "4 / 4", duration: .infinity, above: anchor)
        defer { ToastHUD.dismiss(medium) }
        let mediumWidth = try XCTUnwrap(visibleToast).frame.width
        XCTAssertGreaterThan(mediumWidth, 260)
        XCTAssertLessThan(mediumWidth, 380)

        let guidance = "Close a pinned image to make room, then try pinning this image again."
        func showLong() -> ToastHUD.Presentation {
            ToastHUD.show(title, kind: .warning, detail: guidance, countText: "7 / 5", duration: .infinity, above: anchor)
        }
        let long = showLong()
        defer { ToastHUD.dismiss(long) }
        let wide = try XCTUnwrap(visibleToast)
        let wideCard = try XCTUnwrap(wide.contentView)
        XCTAssertEqual(wide.frame.width, 380)
        XCTAssertEqual(wide.frame.height, 74, accuracy: 3)
        try assertGuidedLayout(of: wideCard, count: "7 / 5")
        let wideDetail = try XCTUnwrap(toastTextFields(in: wideCard).first { $0.stringValue == guidance })
        XCTAssertGreaterThan(wideDetail.frame.height, 25)

        screen.testVisibleFrame.size.width = 244
        let narrowed = showLong()
        defer { ToastHUD.dismiss(narrowed) }
        let narrow = try XCTUnwrap(visibleToast)
        XCTAssertFalse(narrow === wide)
        XCTAssertEqual(narrow.frame.width, 196)
        XCTAssertGreaterThan(narrow.frame.height, wide.frame.height)
        XCTAssertEqual(narrow.frame.minX, round(screen.visibleFrame.midX - narrow.frame.width / 2))
        XCTAssertEqual(narrow.frame.maxY, round(screen.visibleFrame.maxY - 22))
        try assertGuidedLayout(of: XCTUnwrap(narrow.contentView), count: "7 / 5")

        screen.testVisibleFrame.size.width = 800
        let widened = showLong()
        defer { ToastHUD.dismiss(widened) }
        let expanded = try XCTUnwrap(visibleToast)
        XCTAssertFalse(expanded === narrow)
        XCTAssertEqual(expanded.frame.size, wide.frame.size)

        screen.testVisibleFrame.size.width = 244
        let status = ToastHUD.show("The screen has been recaptured with annotations", kind: .information,
                                   duration: .infinity, above: anchor)
        defer { ToastHUD.dismiss(status) }
        let compact = try XCTUnwrap(visibleToast)
        XCTAssertEqual(compact.frame.width, 196)
        XCTAssertGreaterThan(compact.frame.height, 37)
        XCTAssertEqual(toastTextFields(in: compact.contentView).first?.font?.pointSize, 14)
    }

    @MainActor
    func testStatusToastIsVisibleAboveAnActiveCaptureOverlay() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = NSPanel(
            contentRect: NSRect(x: screen.frame.midX, y: screen.frame.midY, width: 24, height: 24),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        overlay.orderFrontRegardless()
        defer { overlay.orderOut(nil) }

        for level in [NSWindow.Level.screenSaver, NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)] {
            overlay.level = level
            let presentation = ToastHUD.show("Pin borders hidden", kind: .information, symbol: "rectangle.dashed")
            defer { ToastHUD.dismiss(presentation) }
            let toast = try XCTUnwrap(visibleToast)
            XCTAssertGreaterThan(toast.level.rawValue, overlay.level.rawValue)
            XCTAssertFalse(toast.canBecomeKey)
            XCTAssertEqual(toast.frame.minX, round(screen.visibleFrame.midX - toast.frame.width / 2))
            XCTAssertEqual(toast.frame.maxY, round(screen.visibleFrame.maxY - 22))
        }
    }

    @MainActor
    func testPinLimitShowsActualCountEvenWhenCompletionToastsAreOff() async throws {
        _ = NSApplication.shared
        let clock = FeedbackTestClock()
        clock.installForToastDismissal(in: self)
        let board = NSPasteboard.withUniqueName()
        let previousLanguage = L10n.current
        let previousTheme = ToastHUD.getTheme
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let configURL = directory.appendingPathComponent("config.json")
        var config = AirSnipConfig()
        config.language = .zhHans
        config.showCompletionToast = false
        config.pinMaxCount = 4
        config.pinHistoryDirectory = directory.appendingPathComponent("pins").path
        try config.save(to: configURL)
        let app = AirSnipAppController(configURL: configURL, pinPasteboard: board)
        let pins = app.pinManager
        defer {
            pins.windows.forEach { $0.window.orderOut(nil) }
            app.settingsController = nil
            board.releaseGlobally()
            L10n.current = previousLanguage
            ToastHUD.getTheme = previousTheme
            ToastHUD.dismiss(ToastHUD.show("Reset test feedback", kind: .information))
            try? FileManager.default.removeItem(at: directory)
        }
        let image = try pinImage()
        func addPin() -> Bool {
            pins.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: app.config)
        }
        XCTAssertTrue(addPin())
        pins.remove(try XCTUnwrap(pins.windows.last)) // A recoverable pin for the restore path.
        for _ in 0..<4 { XCTAssertTrue(addPin()) }

        for (actual, maximum, triggerTime) in [(4, 4, 0.0), (7, 5, 3.0)] {
            if actual == 7 {
                app.updateConfig { $0.pinMaxCount = 7 }
                for _ in 0..<3 { XCTAssertTrue(addPin()) }
                app.updateConfig { $0.pinMaxCount = maximum }
            }
            XCTAssertFalse(addPin())
            let limit = try XCTUnwrap(visibleToast)
            let expected = ["贴图已达上限", "关闭贴图，腾出位置后再试", "\(actual) / \(maximum)"]
            XCTAssertEqual(toastTextFields(in: limit.contentView).map(\.stringValue), expected)
            XCTAssertEqual(clock.pendingDeadlines, [triggerTime + 3])
            clock.advance(to: triggerTime + 1)
            await withCheckedContinuation { done in
                app.triggerPinOrRestore(completion: { done.resume() }) // The F3 entry with no new clipboard content.
            }
            XCTAssertEqual(pins.count, actual)
            XCTAssertTrue(visibleToast === limit, "The same limit notice is reused on restore")
            XCTAssertEqual(toastTextFields(in: limit.contentView).map(\.stringValue), expected)
            XCTAssertEqual(clock.pendingDeadlines, [triggerTime + 4])
            clock.advance(to: triggerTime + 3, deliveringCancelled: true)
            XCTAssertTrue(visibleToast === limit)
        }
    }

    @MainActor
    func testCopyOriginalTextUsesTheCurrentCompletionSetting() async throws {
        _ = NSApplication.shared
        let pasteboard = NSPasteboard.withUniqueName()
        let pins = PinManager(pasteboard: pasteboard)
        defer {
            pins.closeAll()
            pasteboard.releaseGlobally()
            ToastHUD.dismiss(ToastHUD.show("Reset test feedback", kind: .information))
        }
        var config = AirSnipConfig()
        config.pinHistoryLimit = 0
        config.showCompletionToast = false
        pins.getConfig = { config }
        XCTAssertTrue(pins.createPin(cgImage: try pinImage(), backingScale: 1,
                                     preferredScreenOriginAppKit: nil, config: config, originalText: "A pin's text"))
        let pin = try XCTUnwrap(pins.windows.last)
        ToastHUD.show("Pin copy verification", kind: .warning)
        let previous = try XCTUnwrap(visibleToast)
        pin.copyOriginalText()

        XCTAssertEqual(pasteboard.string(forType: .string), "A pin's text")
        XCTAssertTrue(visibleToast === previous)

        config.showCompletionToast = true
        pin.copyOriginalText()
        let card = try XCTUnwrap(visibleToast?.contentView)
        XCTAssertTrue(labelTexts(in: card).contains(L10n.tr("已复制原文", "Original Text Copied")))
    }

    @MainActor
    func testPinClickThroughIsOneLocalizedStatusAndCanStillBeDisabledFromTheMenu() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let board = NSPasteboard.withUniqueName()
        let previousLanguage = L10n.current
        let previousTheme = ToastHUD.getTheme
        defer {
            board.releaseGlobally()
            L10n.current = previousLanguage
            ToastHUD.getTheme = previousTheme
            ToastHUD.dismiss(ToastHUD.show("Reset test feedback", kind: .information))
            try? FileManager.default.removeItem(at: directory)
        }
        for (language, title, restore) in [
            (AppLanguage.zhHans, "贴图穿透已开启", "取消贴图穿透"),
            (.en, "Click-through enabled", "Disable Click-Through")
        ] {
            var config = AirSnipConfig()
            config.pinHistoryLimit = 0
            config.showCompletionToast = false
            config.language = language
            let configURL = directory.appendingPathComponent("\(language.rawValue).json")
            try config.save(to: configURL)
            let app = AirSnipAppController(configURL: configURL, pinPasteboard: board)
            defer {
                app.pinManager.closeAll()
                app.settingsController = nil
            }
            XCTAssertTrue(app.pinManager.createPin(cgImage: try pinImage(), backingScale: 1,
                                                   preferredScreenOriginAppKit: nil, config: app.config))
            let pin = try XCTUnwrap(app.pinManager.windows.last)
            pin.setClickThrough(true)
            let toast = try XCTUnwrap(visibleToast)
            XCTAssertEqual(toast.frame.height, 37)
            XCTAssertEqual(toastTextFields(in: toast.contentView).map(\.stringValue), [title])
            XCTAssertTrue(pin.window.ignoresMouseEvents)

            let menu = NSMenu()
            app.menuNeedsUpdate(menu)
            let item = try XCTUnwrap(menu.items.first { $0.title == restore })
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
            XCTAssertFalse(pin.isClickThrough)
            XCTAssertFalse(pin.window.ignoresMouseEvents)
        }
    }

    @MainActor
    func testToastFollowsTheAppThemeAndItsSurfaceMeetsThePaletteContrast() throws {
        _ = NSApplication.shared
        let previousAppearance = NSApp.appearance
        let previousTheme = ToastHUD.getTheme
        let previousLanguage = L10n.current
        let board = NSPasteboard.withUniqueName()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let app = AirSnipAppController(configURL: directory.appendingPathComponent("config.json"), pinPasteboard: board)
        defer {
            NSApp.appearance = previousAppearance
            ToastHUD.getTheme = previousTheme
            L10n.current = previousLanguage
            app.settingsController = nil
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: directory)
        }
        let screen = ToastTestScreen()
        let anchor = ToastTestAnchor(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        anchor.targetScreen = screen
        func showPreview() -> ToastHUD.Presentation {
            ToastHUD.show("Pin limit reached", kind: .warning, detail: "Close a pin",
                          countText: "4 / 4", duration: .infinity, above: anchor)
        }

        NSApp.appearance = NSAppearance(named: .aqua)
        app.updateConfig { $0.theme = .dark }
        let dark = showPreview()
        defer { ToastHUD.dismiss(dark) }
        let darkPanel = try XCTUnwrap(visibleToast)
        let darkSurface = try assertSurface(of: darkPanel, dark: true)
        let darkLayer = try XCTUnwrap(darkSurface.layer)
        XCTAssertEqual(darkLayer.borderWidth, 0.5)
        XCTAssertEqual(darkLayer.borderColor?.alpha ?? 0, 0.40, accuracy: 0.001)
        let innerEdge = try XCTUnwrap(darkSurface.subviews.first { ($0.layer?.borderWidth ?? 0) > 0 })
        XCTAssertEqual(innerEdge.frame, darkSurface.bounds.insetBy(dx: 0.5, dy: 0.5))
        XCTAssertEqual(innerEdge.layer?.borderWidth, 0.5)
        XCTAssertEqual(innerEdge.layer?.borderColor?.alpha ?? 0, 0.12, accuracy: 0.001)

        screen.testScale = 1
        let moved = showPreview()
        defer { ToastHUD.dismiss(moved) }
        XCTAssertTrue(visibleToast === darkPanel)
        XCTAssertEqual(darkLayer.borderWidth, 1)
        XCTAssertEqual(innerEdge.layer?.borderWidth, 1)
        XCTAssertEqual(innerEdge.frame, darkSurface.bounds.insetBy(dx: 1, dy: 1))

        NSApp.appearance = NSAppearance(named: .darkAqua)
        app.updateConfig { $0.theme = .light }
        let light = showPreview()
        defer { ToastHUD.dismiss(light) }
        let lightPanel = try XCTUnwrap(visibleToast)
        XCTAssertFalse(lightPanel === darkPanel)
        XCTAssertFalse(darkPanel.isVisible)
        let lightSurface = try assertSurface(of: lightPanel, dark: false)
        XCTAssertEqual(lightSurface.layer?.borderWidth, 0.5)
        XCTAssertEqual(lightSurface.layer?.borderColor?.alpha ?? 0, 0.28, accuracy: 0.001)
    }

    @MainActor
    private var visibleToast: NSWindow? {
        visibleToastWindow
    }

    private func pinImage() throws -> CGImage {
        let pixels = PixelBufferRGBA(width: 16, height: 16, rgba: [UInt8](repeating: 255, count: 16 * 16 * 4))
        return try XCTUnwrap(pixels.makeCGImage())
    }

    @MainActor
    private func assertGuidedLayout(of card: NSView, count: String) throws {
        let labels = toastTextFields(in: card)
        XCTAssertEqual(labels.count, 3)
        let title = try XCTUnwrap(labels.first)
        let detail = try XCTUnwrap(labels.dropFirst().first)
        let number = try XCTUnwrap(labels.first { $0.stringValue == count })
        let badge = try XCTUnwrap(number.superview)
        let badgeBounds = card.convert(badge.bounds, from: badge)
        let titleBounds = card.convert(title.bounds, from: title)
        let detailBounds = card.convert(detail.bounds, from: detail)
        XCTAssertEqual(title.font?.pointSize, 15)
        XCTAssertEqual(detail.font?.pointSize, 12.5)
        XCTAssertEqual(number.font?.pointSize, 10.5)
        XCTAssertEqual(badgeBounds.height, 18)
        XCTAssertGreaterThanOrEqual(badgeBounds.width, 36)
        XCTAssertEqual(card.bounds.maxX - badgeBounds.maxX, 12)
        XCTAssertEqual(badgeBounds.maxY, titleBounds.maxY)
        XCTAssertGreaterThanOrEqual(badgeBounds.minX - (titleBounds.maxX - 2), 8)
        XCTAssertGreaterThan(detailBounds.maxX, badgeBounds.minX)
        XCTAssertLessThanOrEqual(detailBounds.maxY, titleBounds.minY - 3)
        XCTAssertGreaterThanOrEqual(detailBounds.minY, 9)
        for label in labels {
            XCTAssertTrue(card.bounds.contains(card.convert(label.bounds, from: label)))
        }
    }

    @MainActor
    private func assertSurface(of panel: NSWindow, dark: Bool) throws -> NSView {
        let card = try XCTUnwrap(panel.contentView)
        let surface = try XCTUnwrap(card.subviews.first)
        let clipped = try XCTUnwrap(surface.layer)
        XCTAssertTrue(clipped.masksToBounds)
        XCTAssertEqual(clipped.cornerCurve, .continuous)
        XCTAssertEqual(clipped.cornerRadius, 14)
        XCTAssertTrue(panel.hasShadow)
        XCTAssertEqual(panel.appearance?.name, dark ? .darkAqua : .aqua)

        let tintIndex = try XCTUnwrap(surface.subviews.firstIndex { $0.frame == surface.bounds && $0.layer?.backgroundColor != nil })
        let tintLayer = try XCTUnwrap(surface.subviews[tintIndex].layer)
        let tint = try srgbColor(tintLayer.backgroundColor)
        let reducedTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        XCTAssertEqual(tint.alphaComponent, reducedTransparency ? 1 : (dark ? 0.94 : 0.92), accuracy: 0.001)
        XCTAssertEqual(tint.redComponent, (dark ? 30.0 : 255.0) / 255, accuracy: 0.001)
        XCTAssertEqual(tint.greenComponent, (dark ? 41.0 : 252.0) / 255, accuracy: 0.001)
        XCTAssertEqual(tint.blueComponent, (dark ? 55.0 : 246.0) / 255, accuracy: 0.001)
        if !reducedTransparency {
            let effectIndex = try XCTUnwrap(surface.subviews.firstIndex { $0 is NSVisualEffectView })
            let effect = try XCTUnwrap(surface.subviews[effectIndex] as? NSVisualEffectView)
            XCTAssertLessThan(effectIndex, tintIndex)
            XCTAssertEqual(effect.frame, surface.bounds)
            XCTAssertEqual(effect.blendingMode, .behindWindow)
            XCTAssertEqual(effect.state, .active)
        }

        let alpha = tint.alphaComponent
        let worstBackdrop: CGFloat = dark ? 1 : 0
        let composite = [tint.redComponent, tint.greenComponent, tint.blueComponent].map { $0 * alpha + worstBackdrop * (1 - alpha) }
        for label in toastTextFields(in: card) {
            let ink = try srgbColor(label.textColor?.cgColor)
            XCTAssertEqual(ink.alphaComponent, 1)
            if label.stringValue == "4 / 4" {
                let badge = try srgbColor(label.superview?.layer?.backgroundColor)
                XCTAssertGreaterThanOrEqual(contrast(ink, against: [badge.redComponent, badge.greenComponent, badge.blueComponent]), 10)
            } else {
                XCTAssertGreaterThanOrEqual(contrast(ink, against: composite), 10)
            }
        }
        return surface
    }

    private func srgbColor(_ color: CGColor?) throws -> NSColor {
        try XCTUnwrap(NSColor(cgColor: XCTUnwrap(color))?.usingColorSpace(.sRGB))
    }

    private func contrast(_ ink: NSColor, against background: [CGFloat]) -> CGFloat {
        func luminance(_ channels: [CGFloat]) -> CGFloat {
            let linear = channels.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return linear[0] * 0.2126 + linear[1] * 0.7152 + linear[2] * 0.0722
        }
        let foreground = luminance([ink.redComponent, ink.greenComponent, ink.blueComponent])
        let backdrop = luminance(background)
        return (max(foreground, backdrop) + 0.05) / (min(foreground, backdrop) + 0.05)
    }

    @MainActor
    private func labelTexts(in view: NSView) -> [String] {
        toastTextFields(in: view).map(\.stringValue)
    }
}

private final class ToastTestScreen: NSScreen {
    var testVisibleFrame = NSRect(x: 64, y: 64, width: 800, height: 550)
    var testScale: CGFloat = 2
    override var visibleFrame: NSRect { testVisibleFrame }
    override var backingScaleFactor: CGFloat { testScale }
}

private final class ToastTestAnchor: NSWindow {
    var targetScreen: NSScreen?
    override var screen: NSScreen? { targetScreen ?? super.screen }
}
