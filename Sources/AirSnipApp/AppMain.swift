import AppKit
import Carbon
import CoreText
import Darwin
import SwiftUI
import AirSnipCore

@MainActor
public final class AirSnipAppController: NSObject, ObservableObject, NSMenuDelegate, NSMenuItemValidation {
    enum CaptureNotice: Equatable {
        case partial
        case failure(FirstCapture.Failure)
    }

    @Published public private(set) var config: AirSnipConfig
    @Published public private(set) var hotkeyRegistrationErrors: [String] = []

    public let hotkeyManager = GlobalHotkeyManager()
    public let pinManager: PinManager
    public let ocrBubbleManager: OCRBubbleManager
    public var settingsController: SettingsWindowController?

    private var statusItem: NSStatusItem?
    private let statusMenu = NSMenu(title: "iSnip")
    private(set) var activeCaptureSession: CaptureSessionCoordinator?
    private var activeLongshotSession: LongshotSessionController?
    private let lastPinnedClipboardCopyURL: URL
    private var lastPinnedClipboardCopy: OutputService.ClipboardCopyID?
    private var pendingClipboardReaders = 0
    let deferredClipboard = DeferredClipboard()
    // Explicit experiment only; normal launches continue to use ADR 0004.
    var clipboardDeliveryMode = ProcessInfo.processInfo.environment["ISNIP_CLIPBOARD_DELIVERY"].flatMap(DeferredClipboard.Mode.init(rawValue:))
    var readClipboardOffer = OutputService.clipboardOffer(from:version:excluding:)
    var writeClipboardImage = OutputService.copyImageToClipboard(_:backingScale:config:to:onPublished:)
    private var preparedClipboardPin: OutputService.ClipboardOffer?
    private struct ClipboardDraft {
        let token: UUID
        let board: NSPasteboard
        let version: OutputService.ClipboardVersion
        let copyID: OutputService.ClipboardCopyID
        var backing: DeferredClipboard.Annotation
        var write: PinColdStore.Write?
    }

    private var publicationToken: UUID?
    private var clipboardDraft: ClipboardDraft?
    private var snapshotAttempt: UUID?
    private(set) var snapshotTask: Task<Void, Never>?
    var isCapturingSnapshots: Bool { snapshotAttempt != nil }
    var hasRecordingPermission = ScreenCaptureService.hasScreenCapturePermission
    let firstCapture = FirstCapture()
    let captureMenuGate = CaptureMenuGate()
    var captureDisplays: (() async throws -> [CapturedScreenSnapshot])?
    var reportCaptureNotice: (CaptureNotice) -> Void = { notice in
        let message: String = switch notice {
        case .partial: L10n.tr("部分屏幕未能获取", "Some screens could not be captured.")
        case .failure(.busy): L10n.tr("系统抓屏仍未响应，请稍后再试", "Screen capture is still busy. Try again shortly.")
        case .failure(.timeout): L10n.tr("抓屏超时，请重试", "Screen capture timed out. Try again.")
        }
        ToastHUD.show(message, kind: .warning)
    }
    var showRecordingGuidance = { ScreenCaptureService.showPermissionGuidanceAlert() }
    var reportCaptureFailure: () -> Void = {
        ToastHUD.show(L10n.tr("无法获取屏幕画面，请重试", "Could not capture the screen. Try again."), kind: .warning)
    }
    let selectionTranslation = SelectionTranslationController()
    private var selectionSourceApplication: NSRunningApplication?
    var saves: SaveOperations { pinManager.saves }
    let preferences = PreferenceWrites()
    private var requestedLimit: (value: Int, id: UUID)?
    public let configURL: URL

    private static let singleInstanceActivateNotification = Notification.Name("io.zzusec.airsnip.activateSettings")

    public convenience init(configURL: URL = AirSnipConfig.defaultConfigFileURL(), pinPasteboard: NSPasteboard = .general) {
        self.init(configURL: configURL, pinPasteboard: pinPasteboard, pinHistoryCloseTime: Date.init)
    }

    init(
        configURL: URL, pinPasteboard: NSPasteboard, pinHistoryCloseTime: @escaping () -> Date,
        ocrManager: OCRBubbleManager? = nil, beforeHistoryLoad: @escaping () -> Void = {},
        readHistoryImage: @escaping (URL) -> CGImage? = ClosedPinHistory.readImageFile
    ) {
        self.ocrBubbleManager = ocrManager ?? OCRBubbleManager()
        self.configURL = configURL
        lastPinnedClipboardCopyURL = configURL.deletingPathExtension().appendingPathExtension("pinned-clipboard-copy.json")
        if let data = try? Data(contentsOf: lastPinnedClipboardCopyURL) {
            lastPinnedClipboardCopy = try? JSONDecoder().decode(OutputService.ClipboardCopyID.self, from: data)
        }
        let loadedConfig = AirSnipConfig.load(from: configURL)
        self.pinManager = PinManager(
            pasteboard: pinPasteboard,
            historyConfigURL: configURL,
            historyCloseTime: pinHistoryCloseTime,
            historyLimit: loadedConfig.pinHistoryLimit, beforeLoad: beforeHistoryLoad,
            readHistoryImage: readHistoryImage,
            historyRootURL: OutputService.pinHistoryRootURL(for:)
        )
        L10n.current = loadedConfig.language
        self.config = loadedConfig
        super.init()

        NotificationCenter.default.addObserver(self, selector: #selector(clipboardPublicationBegan),
                                               name: OutputService.publicationBegan, object: nil)
        ToastHUD.getTheme = { [weak self] in self?.config.theme ?? .follow }
        self.ocrBubbleManager.appLanguage = loadedConfig.language
        self.ocrBubbleManager.showCompletionToast = loadedConfig.showCompletionToast
        self.ocrBubbleManager.closeAfterCopy = loadedConfig.ocr.closeAfterCopy
        self.settingsController = SettingsWindowController(appController: self)

        pinManager.history.readEffectiveLimit { [weak self] limit in
            guard let self else { return }
            var next = self.config
            next.pinHistoryLimit = limit
            self.applyConfig(next)
        }
        pinManager.getConfig = { [weak self] in
            self?.config ?? AirSnipConfig()
        }
        pinManager.updateConfig = { [weak self] block in
            self?.updateConfig(block)
        }
        pinManager.copyAnnotationOutput = { [weak self] output, scale, source in
            self?.publishClipboardOutput(output, scale: scale, source: source)
        }
        pinManager.onRequestAnnotatePin = { [weak self] pin in
            self?.startPinAnnotation(pin: pin)
        }
        pinManager.onWillCloseAll = { [weak self] in
            self?.activeCaptureSession?.closeWithAllPins()
        }
        pinManager.isCaptureBlockingPinVisibility = { [weak self] in
            guard let self else { return true }
            return self.isCapturingSnapshots || self.activeCaptureSession != nil || self.activeLongshotSession != nil
        }
        pinManager.onHiddenPinCountChanged = { [weak self] in self?.refreshStatusBarIcon() }
        firstCapture.enumerate = { [weak pinManager, captureMenuGate] displays in
            let excluded = (pinManager?.hiddenWindowNumbers ?? []).union(captureMenuGate.excludedWindows)
            return try await ScreenCaptureService.displayReaders(for: displays, excludingWindowNumbers: excluded)
        }
        pinManager.onRequestOCRPin = { [weak self] pin in
            guard let self else { return }
            let f = pin.window.frame
            let anchor = NSPoint(x: f.midX, y: f.midY)
            self.ocrBubbleManager.recognizeAndPresent(
                rawSelectionImage: pin.cgImage,
                anchorScreenPoint: anchor,
                config: self.config, sourceDisplayID: pin.window.screen?.captureID
            )
        }

        ocrBubbleManager.onConfigChanged = { [weak self] lang, autoCopy, mergeBreaks in
            self?.updateConfig {
                $0.ocr.language = lang
                $0.ocr.autoCopy = autoCopy
                $0.ocr.mergeLineBreaks = mergeBreaks
            }
        }
        ocrBubbleManager.onTranslationTargetChanged = { [weak self] language in
            self?.updateConfig { $0.translation.targetLanguage = language }
        }
        selectionTranslation.canShowButton = { [weak self] in
            guard let self else { return false }
            return self.activeCaptureSession == nil && self.activeLongshotSession == nil && !self.isCapturingSnapshots
        }
        selectionTranslation.onTranslate = { [weak self] text, anchor in
            guard let self else { return }
            self.ocrBubbleManager.presentSelectedText(text, anchorScreenPoint: anchor, config: self.config)
        }

        hotkeyManager.onTrigger = { [weak self] action in
            guard let self else { return }
            switch action {
            case .screenshot:
                self.triggerCapture()
            case .windowCapture:
                self.triggerDirectWindowCapture()
            case .longshotCapture:
                self.triggerDirectLongshotCapture()
            case .ocrCapture:
                self.triggerDirectOCRCapture()
            case .translateSelection:
                self.triggerSelectionTranslation()
            case .translateCapture:
                self.triggerOCRTranslation()
            case .pin:
                self.triggerPinOrRestore()
            case .togglePinsVisibility:
                self.pinManager.toggleVisibility()
            case .pinBorderToggle:
                self.pinManager.toggleAllBorders()
            }
        }
    }

    public func bootstrap() {
        pinManager.cleanMountedWorkspaces = {
            DispatchQueue.global(qos: .utility).async { ResourceWorkspace.cleanOrphans() }
        }
        pinManager.cleanMountedWorkspaces?()
        setupStatusBarItem()
        hotkeyRegistrationErrors = hotkeyManager.apply(hotkeys: config.hotkeys)
        if #available(macOS 15.0, *) {
            selectionTranslation.setEnabled(config.translation.showSelectionButton)
        }
        ocrBubbleManager.prewarm(languagePreference: config.ocr.language)

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(onExternalShowSettings(_:)),
            name: Self.singleInstanceActivateNotification,
            object: nil
        )

        // One-shot silent update check 3 seconds after launch (no polling timer, 0% idle CPU)
        if config.autoCheckUpdate {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, let release = await self.automaticUpdate() else { return }
                ToastHUD.show(
                    L10n.tr("发现新版本 v\(release.version)", "New version v\(release.version) available", in: self.config.language),
                    kind: .information,
                    symbol: "arrow.down.circle",
                    duration: 3.0
                )
            }
        }
    }

    func automaticUpdate(
        checkLatest: () async -> Result<UpdateChecker.Status, Error> = { await UpdateChecker.checkLatest() }
    ) async -> UpdateReleaseInfo? {
        guard config.autoCheckUpdate,
              case .success(.available(let release)) = await checkLatest(),
              config.autoCheckUpdate,
              config.skippedVersion != release.version else {
            return nil
        }
        return release
    }

    @objc private func onExternalShowSettings(_ note: Notification) {
        openSettings()
    }

    public static func notifyExistingInstanceAndExitIfDuplicate() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { app in
                let pid = app.processIdentifier
                guard pid > 0, pid != currentPID, !app.isTerminated else { return false }
                // LaunchServices can still report the previous process just after it exits.
                return kill(pid, 0) == 0 || errno != ESRCH
            }
        if !others.isEmpty {
            DistributedNotificationCenter.default().postNotificationName(
                singleInstanceActivateNotification,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            exit(0)
        }
    }

    public func updateConfig(_ mutate: @escaping (inout AirSnipConfig) -> Void, completion: (() -> Void)? = nil) {
        var next = config
        let priorRequest = requestedLimit?.value ?? config.pinHistoryLimit
        next.pinHistoryLimit = priorRequest
        mutate(&next)
        let requested = next.pinHistoryLimit
        next.pinHistoryLimit = config.pinHistoryLimit
        applyConfig(next)
        guard requested != priorRequest else {
            if let completion { flushPreferences(completion) }
            return
        }
        let requestID = UUID()
        requestedLimit = (requested, requestID)
        pinManager.performHistoryAction {
            self.pinManager.updateHistoryLimit(to: requested) { applied in
                if self.requestedLimit?.id == requestID { self.requestedLimit = nil }
                var latest = self.config
                latest.pinHistoryLimit = applied
                self.applyConfig(latest)
                if let completion { self.flushPreferences(completion) }
            }
        }
    }

    func flushPreferences(_ onAttemptFinished: (() -> Void)? = nil) {
        preferences.flush(onAttemptFinished: onAttemptFinished)
    }

    private func applyConfig(_ next: AirSnipConfig) {
        guard next != config else { return }
        let oldHotkeys = config.hotkeys
        let oldLang = config.language
        let oldSelectionButton = config.translation.showSelectionButton
        config = next
        activeCaptureSession?.refreshWindowedPinConfig(config)
        L10n.current = config.language
        ocrBubbleManager.showCompletionToast = config.showCompletionToast
        ocrBubbleManager.closeAfterCopy = config.ocr.closeAfterCopy
        preferences.modified(config, at: configURL)
        if config.language != oldLang {
            ocrBubbleManager.appLanguage = config.language
            selectionTranslation.refreshLanguage()
            refreshStatusBarIcon()
        }
        if config.hotkeys != oldHotkeys || config.language != oldLang {
            hotkeyRegistrationErrors = hotkeyManager.apply(hotkeys: config.hotkeys, lang: config.language)
        }
        if config.translation.showSelectionButton != oldSelectionButton, #available(macOS 15.0, *) {
            if config.translation.showSelectionButton { SelectedTextService.requestAccess() }
            else { ocrBubbleManager.endSelectionResult() }
            selectionTranslation.setEnabled(config.translation.showSelectionButton)
        }
    }

    // MARK: - Menu Bar Status Item

    @discardableResult
    func setupStatusBarItem() -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.toolTip = "iSnip"
        statusItem = item
        refreshStatusBarIcon()
        statusMenu.delegate = self
        populateStatusMenu(statusMenu)
        item.menu = statusMenu
        return item
    }

    private func refreshStatusBarIcon() {
        guard let statusItem else { return }
        let count = pinManager.hiddenCount
        statusItem.button?.image = makeMenuBarTemplateIcon(hiddenCount: count)
        statusItem.length = count == 0 ? NSStatusItem.squareLength : NSStatusItem.variableLength
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        populateStatusMenu(menu)
    }

    public func menuWillOpen(_ menu: NSMenu) {
        selectionSourceApplication = NSWorkspace.shared.frontmostApplication
    }

    private func menuIcon(_ symbolName: String) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 13.0, weight: .medium)
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        return img
    }

    private func applyMenuShortcut(_ binding: HotkeyBinding, to item: NSMenuItem, baseTitle: String) {
        if binding.isUnbound {
            item.title = baseTitle
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
            return
        }
        if let mb = binding.mouseButton {
            item.title = "\(baseTitle)  (\(mb.displayName))"
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
            return
        }
        guard let kc = binding.keyCode, let keyEq = Self.menuKeyEquivalent(for: kc) else {
            item.title = "\(baseTitle)  (\(binding.displayString))"
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
            return
        }
        var mask: NSEvent.ModifierFlags = []
        if binding.modifiers.contains(.command) { mask.insert(.command) }
        if binding.modifiers.contains(.option)  { mask.insert(.option) }
        if binding.modifiers.contains(.control) { mask.insert(.control) }
        if binding.modifiers.contains(.shift)   { mask.insert(.shift) }
        item.title = baseTitle
        item.keyEquivalent = keyEq
        item.keyEquivalentModifierMask = mask
    }

    private static func menuKeyEquivalent(for keyCode: Int) -> String? {
        switch keyCode {
        case kVK_F1:  return String(UnicodeScalar(NSF1FunctionKey)!)
        case kVK_F2:  return String(UnicodeScalar(NSF2FunctionKey)!)
        case kVK_F3:  return String(UnicodeScalar(NSF3FunctionKey)!)
        case kVK_F4:  return String(UnicodeScalar(NSF4FunctionKey)!)
        case kVK_F5:  return String(UnicodeScalar(NSF5FunctionKey)!)
        case kVK_F6:  return String(UnicodeScalar(NSF6FunctionKey)!)
        case kVK_F7:  return String(UnicodeScalar(NSF7FunctionKey)!)
        case kVK_F8:  return String(UnicodeScalar(NSF8FunctionKey)!)
        case kVK_F9:  return String(UnicodeScalar(NSF9FunctionKey)!)
        case kVK_F10: return String(UnicodeScalar(NSF10FunctionKey)!)
        case kVK_F11: return String(UnicodeScalar(NSF11FunctionKey)!)
        case kVK_F12: return String(UnicodeScalar(NSF12FunctionKey)!)
        case kVK_Space:  return " "
        case kVK_Return: return "\r"
        case kVK_Escape: return "\u{1b}"
        case kVK_Tab:    return "\t"
        default:
            let label = KeyCodeLabels.name(for: keyCode)
            if label.count == 1 {
                return label.lowercased()
            }
            return nil
        }
    }

    private func populateStatusMenu(_ menu: NSMenu) {
        let l = config.language
        @discardableResult
        func add(_ title: String, _ action: Selector, _ symbol: String? = nil,
                 key: String = "", shortcut: HotkeyBinding? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            item.image = symbol.flatMap(menuIcon)
            if let shortcut { applyMenuShortcut(shortcut, to: item, baseTitle: title) }
            menu.addItem(item)
            return item
        }

        if isCapturingSnapshots {
            add(L10n.tr("取消抓屏", "Cancel Capture", in: l), #selector(cancelSnapshotAttempt))
            menu.addItem(.separator())
        }

        let keys = config.hotkeys
        let captureAndPin: [(String, String, Selector, String, HotkeyBinding)] = [
            ("截图", "Capture Area", #selector(menuCapture), "viewfinder", keys.screenshot),
            ("窗体截图", "Capture Window", #selector(menuDirectWindowCapture), "macwindow", keys.windowCapture),
            ("页面长截图", "Scrolling Capture", #selector(menuDirectLongshotCapture), "arrow.up.and.down.text.horizontal", keys.longshotCapture),
            ("截图识字", "Capture & OCR", #selector(menuDirectOCRCapture), "text.viewfinder", keys.ocrCapture),
            ("划词翻译", "Translate Selection", #selector(menuTranslateSelection), "character.bubble", keys.translateSelection),
            ("截图翻译", "Capture & Translate", #selector(menuTranslateCapture), "character.viewfinder", keys.translateCapture),
            ("贴图或恢复", "Pin or Restore", #selector(menuPinOrRestore), "pin", keys.pin)
        ]
        for (zh, en, action, symbol, shortcut) in captureAndPin {
            add(L10n.tr(zh, en, in: l), action, symbol, shortcut: shortcut)
        }

        let hidden = pinManager.hiddenCount
        let toggle = pinManager.toggleVisibilityAction
        let canChangeVisibility = pinManager.allowsVisibilityChanges
        if pinManager.visibleCount > 0 {
            add(L10n.tr("隐藏全部贴图", "Hide All Pins", in: l), #selector(menuHideAllPins), "eye.slash",
                shortcut: toggle == .hideAll ? keys.togglePinsVisibility : nil).isEnabled = canChangeVisibility
        }
        if hidden > 0 {
            add(L10n.tr("显示全部贴图（\(hidden) 张）", "Show All Pins (\(hidden))", in: l), #selector(menuShowAllPins), "eye",
                shortcut: toggle == .showAll ? keys.togglePinsVisibility : nil).isEnabled = canChangeVisibility
        }

        menu.addItem(.separator())
        add(L10n.tr("识别剪贴板文字", "OCR from Clipboard", in: l), #selector(menuOCRClipboard), "doc.text.viewfinder")
        add(L10n.tr("识别图片文字…", "OCR from Image File…", in: l), #selector(menuOCRFile), "photo.badge.magnifyingglass")

        if pinManager.count > 0 {
            menu.addItem(.separator())
            if pinManager.hasClickThroughPins {
                add(L10n.tr("取消贴图穿透", "Disable Click-Through", in: l), #selector(menuRestoreClickThrough), "cursorarrow.click.2")
            }
            let closeTitle = hidden > 0
                ? L10n.tr("关闭全部贴图（含 \(hidden) 张已隐藏）", "Close All Pins (including \(hidden) Hidden)", in: l)
                : L10n.tr("关闭全部贴图", "Close All Pins", in: l)
            add(closeTitle, #selector(menuCloseAllPins), "xmark.circle")
        }

        menu.addItem(.separator())
        add(L10n.tr("设置…", "Settings…", in: l), #selector(menuSettings), "gearshape", key: ",")

        for id in saves.failedIDs(excluding: activeCaptureSession?.savePermit) {
            add(L10n.tr("重新选择保存位置…", "Retry Save As…", in: l), #selector(retryFile(_:))).representedObject = id
            add(L10n.tr("放弃这次保存", "Discard Failed Save", in: l), #selector(discardFile(_:))).representedObject = id
        }
        add(L10n.tr("退出", "Quit iSnip", in: l), #selector(menuQuit), "power", key: "q")
    }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(menuHideAllPins), #selector(menuShowAllPins):
            return pinManager.allowsVisibilityChanges
        default:
            return true
        }
    }

    @objc private func menuCapture() {
        startScreenCaptureOverlay(mode: .normalCapture, fromMenu: true)
    }
    @objc private func menuDirectWindowCapture() {
        startScreenCaptureOverlay(mode: .directWindowCapture, fromMenu: true)
    }
    @objc private func menuDirectLongshotCapture() {
        startScreenCaptureOverlay(mode: .directLongshotCapture, fromMenu: true)
    }
    @objc private func menuDirectOCRCapture() {
        startScreenCaptureOverlay(mode: .directOCRCapture, fromMenu: true)
    }
    @objc private func menuTranslateSelection() {
        triggerSelectionTranslation(from: selectionSourceApplication)
    }
    @objc private func menuTranslateCapture() {
        triggerOCRTranslation(fromMenu: true)
    }
    @objc private func menuPinOrRestore() { triggerPinOrRestore() }
    @objc private func menuHideAllPins() { pinManager.changeVisibility(.hideAll) }
    @objc private func menuShowAllPins() { pinManager.changeVisibility(.showAll) }
    @objc private func menuOCRClipboard() { triggerOCRFromClipboard() }
    @objc private func menuOCRFile() { triggerOCRFromFile() }
    @objc private func menuRestoreClickThrough() { pinManager.restoreAllClickThrough() }
    @objc private func menuCloseAllPins() { pinManager.closeAll() }
    @objc private func menuSettings() { openSettings() }
    @objc private func retryFile(_ item: NSMenuItem) { if let id = item.representedObject as? UUID { saves.retry(id) } }
    @objc private func discardFile(_ item: NSMenuItem) { if let id = item.representedObject as? UUID { saves.abandon(id) } }

    @objc private func menuQuit() { NSApp.terminate(nil) }

    private func makeMenuBarTemplateIcon(hiddenCount: Int) -> NSImage {
        let number = String(hiddenCount)
        let width: CGFloat = hiddenCount == 0 ? 18 : 23 + 6 * CGFloat(number.count)
        let img = NSImage(size: NSSize(width: width, height: 18), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            if hiddenCount == 0 {
                Self.drawOpticalViewfinder(in: context)
            } else {
                Self.drawStackedPinStatus(number, width: width, in: context)
            }
            return true
        }
        img.isTemplate = true
        if hiddenCount > 0 {
            img.accessibilityDescription = L10n.tr(
                "iSnip，\(hiddenCount) 张贴图已隐藏", "iSnip, \(hiddenCount) hidden pins", in: config.language
            )
        }
        return img
    }

    private static func drawStackedPinStatus(_ number: String, width: CGFloat, in context: CGContext) {
        context.saveGState()
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.45).cgColor)
        context.setLineWidth(1.25)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.move(to: CGPoint(x: 5.4, y: 16.8))
        context.addArc(tangent1End: CGPoint(x: 17.6, y: 16.8), tangent2End: CGPoint(x: 17.6, y: 5.2), radius: 2)
        context.addLine(to: CGPoint(x: 17.6, y: 5.2))
        context.strokePath()
        context.restoreGState()

        context.saveGState()
        context.translateBy(x: -0.9, y: -0.9)
        context.scaleBy(x: 0.92, y: 0.92)
        drawOpticalViewfinder(in: context)
        context.restoreGState()

        let base = NSFont.monospacedDigitSystemFont(ofSize: 10.4, weight: .semibold)
        let rounded = base.fontDescriptor.withDesign(.rounded)?.addingAttributes([
            .featureSettings: [[NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                                .selectorIdentifier: kMonospacedNumbersSelector]]
        ])
        let font = rounded.flatMap { NSFont(descriptor: $0, size: base.pointSize) } ?? base
        let text = NSAttributedString(string: number, attributes: [.font: font, .foregroundColor: NSColor.black])
        let line = CTLineCreateWithAttributedString(text)
        let glyphs = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let lane = CGRect(x: 18.8, y: 2, width: width - 19.3, height: 14)
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: lane.midX - glyphs.midX, y: lane.midY - glyphs.midY)
        CTLineDraw(line, context)
    }

    private static func drawOpticalViewfinder(in context: CGContext) {
        context.setStrokeColor(NSColor.black.cgColor)
        context.setFillColor(NSColor.black.cgColor)
        context.setLineWidth(1.55)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        let minX: CGFloat = 2.5
        let maxX: CGFloat = 15.5
        let minY: CGFloat = 3.0
        let maxY: CGFloat = 15.0
        let arm: CGFloat = 3.6
        let radius: CGFloat = 2.0

        // Four optical viewfinder brackets matching the app icon.
        context.move(to: CGPoint(x: minX, y: maxY - arm))
        context.addArc(tangent1End: CGPoint(x: minX, y: maxY), tangent2End: CGPoint(x: minX + arm, y: maxY), radius: radius)
        context.addLine(to: CGPoint(x: minX + arm, y: maxY))
        context.move(to: CGPoint(x: maxX - arm, y: maxY))
        context.addArc(tangent1End: CGPoint(x: maxX, y: maxY), tangent2End: CGPoint(x: maxX, y: maxY - arm), radius: radius)
        context.addLine(to: CGPoint(x: maxX, y: maxY - arm))
        context.move(to: CGPoint(x: minX, y: minY + arm))
        context.addArc(tangent1End: CGPoint(x: minX, y: minY), tangent2End: CGPoint(x: minX + arm, y: minY), radius: radius)
        context.addLine(to: CGPoint(x: minX + arm, y: minY))
        context.move(to: CGPoint(x: maxX - arm, y: minY))
        context.addArc(tangent1End: CGPoint(x: maxX, y: minY), tangent2End: CGPoint(x: maxX, y: minY + arm), radius: radius)
        context.addLine(to: CGPoint(x: maxX, y: minY + arm))
        context.strokePath()

        // Aperture ring and focus dot.
        context.setLineWidth(1.35)
        context.strokeEllipse(in: CGRect(x: 6.3, y: 6.3, width: 5.4, height: 5.4))
        context.fillEllipse(in: CGRect(x: 8.2, y: 8.2, width: 1.6, height: 1.6))
    }

    // MARK: - Workflows

    public func openSettings() {
        settingsController?.show()
    }

    @objc private func clipboardPublicationBegan(_ notification: Notification) {
        deferredClipboard.prune()
        clearClipboardDraft()
        publicationToken = pinManager.isQuitting ? nil : notification.object as? UUID
    }

    private func discardChangedClipboardDraft() {
        guard let draft = clipboardDraft, draft.board.changeCount != draft.version.changeCount else { return }
        discardClipboardDraft(token: draft.token)
    }

    private func clearClipboardDraft() {
        clipboardDraft?.write?.cancel()
        clipboardDraft = nil
    }

    private func discardClipboardDraft(token: UUID) {
        guard clipboardDraft?.token == token else { return }
        clearClipboardDraft()
    }

    func beginQuit() {
        deferredClipboard.beginQuit()
        clearClipboardDraft()
        publicationToken = nil
        pinManager.stopAdmission()
        cancelSnapshotAttempt()
        // Keep precisely the editor whose authorized original could still fail or be retried.
        // A never-confirmed panel (including one nested in the native modal loop) is not an original.
        switch saves.state(of: activeCaptureSession?.savePermit) {
        case .inFlight, .failed: break
        case .choosing, nil: activeCaptureSession?.cancelSession()
        }
        activeLongshotSession?.stopAndCleanup()
        activeLongshotSession = nil
        selectionTranslation.clearButton()
        selectionTranslation.reads.cancel()
        ocrBubbleManager.dismiss()
    }

    @objc func cancelSnapshotAttempt() {
        firstCapture.cancel()
        snapshotAttempt = nil
        snapshotTask?.cancel()
        snapshotTask = nil
    }

    public func triggerCapture() {
        startScreenCaptureOverlay(mode: .normalCapture)
    }

    public func triggerDirectWindowCapture() {
        startScreenCaptureOverlay(mode: .directWindowCapture)
    }

    public func triggerDirectLongshotCapture() {
        startScreenCaptureOverlay(mode: .directLongshotCapture)
    }

    public func triggerDirectOCRCapture() {
        startScreenCaptureOverlay(mode: .directOCRCapture)
    }

    public func triggerSelectionTranslation(from application: NSRunningApplication? = nil) {
        guard !isCapturingSnapshots, activeCaptureSession == nil, activeLongshotSession == nil, translationAvailable() else { return }
        translateSelection(pid: application?.processIdentifier ?? selectionTranslation.frontPID())
    }

    func translateSelection(pid: pid_t?) {
        let request = ocrBubbleManager.beginResult(selection: true)
        selectionTranslation.clearButton()
        let anchor = NSEvent.mouseLocation
        guard let pid else { showSelectionError(SelectedTextService.SelectionError.noSelection); return }
        selectionTranslation.reads.submit(pid, passive: false) { [weak self] result in
            guard let self, self.ocrBubbleManager.resultID == request,
                  self.selectionTranslation.frontPID() == pid, !self.pinManager.isQuitting,
                  !self.isCapturingSnapshots, self.activeCaptureSession == nil, self.activeLongshotSession == nil else { return }
            switch result {
            case .success(let text):
                self.ocrBubbleManager.presentSelectedText(text, anchorScreenPoint: anchor, config: self.config, request: request)
            case .failure(let error): self.showSelectionError(error)
            }
        }
    }

    private func showSelectionError(_ error: Error) {
        if case SelectedTextService.SelectionError.permissionRequired = error { SelectedTextService.requestAccess() }
        ToastHUD.show(error.localizedDescription, kind: .warning)
    }

    public func triggerOCRTranslation(fromMenu: Bool = false) {
        guard !saves.blocksNewEditor, !isCapturingSnapshots, activeCaptureSession == nil || activeCaptureSession?.phase == .editing, translationAvailable() else { return }
        startScreenCaptureOverlay(mode: .directOCRCapture, fromMenu: fromMenu, translateOCR: true)
    }

    private func translationAvailable() -> Bool {
        if #available(macOS 15.0, *) { return true }
        ToastHUD.show(
            L10n.tr("系统翻译需要 macOS 15 或更新版本", "System Translation requires macOS 15 or later", in: config.language),
            kind: .warning
        )
        return false
    }

    func startScreenCaptureOverlay(mode: CaptureSessionCoordinator.SessionMode, fromMenu: Bool = false, translateOCR: Bool = false) {
        guard !saves.blocksNewEditor, !pinManager.isQuitting, activeLongshotSession == nil, !isCapturingSnapshots else { return }

        if let existing = activeCaptureSession {
            guard existing.phase == .editing else { return }
            guard fromMenu, !existing.hasProtectedSource else { existing.refocus(); return }
            existing.cancelSession()
        }

        let result: UUID?
        if case .directOCRCapture = mode { result = ocrBubbleManager.beginResult() } else { result = nil }
        let attempt = UUID()
        pinManager.cancelShowingHiddenPins()
        snapshotAttempt = attempt
        let screens = firstCapture.displays()
        let pointer = firstCapture.pointer()
        snapshotTask = Task { @MainActor [weak self] in
            guard let self else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && self.snapshotAttempt == attempt && (result == nil || result == self.ocrBubbleManager.resultID)
            }
            defer {
                // Queued hotkeys from a modal permission alert still belong to this attempt.
                DispatchQueue.main.async {
                    guard self.snapshotAttempt == attempt else { return }
                    self.snapshotAttempt = nil
                    self.snapshotTask = nil
                }
            }
            await self.captureMenuGate.prepareCapture(fromMenu: fromMenu)
            guard isCurrent() else { return }
            guard self.hasRecordingPermission() else {
                self.showRecordingGuidance()
                return
            }
            do {
                let outcome: FirstCapture.Outcome
                if let capture = self.captureDisplays {
                    outcome = FirstCapture.Outcome(snapshots: try await capture(), hasMissingDisplays: false)
                } else {
                    outcome = try await self.firstCapture.capture(screens, pointer: pointer)
                }
                guard isCurrent() else { return }
                if !outcome.snapshots.isEmpty {
                    let coordinator = self.makeSessionCoordinator(mode: mode, translateOCR: translateOCR, ocrRequest: result)
                    self.activeCaptureSession = coordinator
                    self.snapshotAttempt = nil
                    self.snapshotTask = nil
                    coordinator.startWithSnapshots(outcome.snapshots)
                    if outcome.hasMissingDisplays { self.reportCaptureNotice(.partial) }
                    return
                }
            } catch let failure as FirstCapture.Failure {
                if isCurrent() {
                    self.snapshotAttempt = nil
                    self.snapshotTask = nil
                    self.reportCaptureNotice(.failure(failure))
                }
                return
            } catch is CancellationError {
                return
            } catch { /* Empty snapshots and errors share permission classification below. */ }
            guard isCurrent() else { return }
            if self.hasRecordingPermission() { self.reportCaptureFailure() }
            else { self.showRecordingGuidance() }
        }
    }

    public func triggerOCRFromClipboard() {
        let request = ocrBubbleManager.beginResult()
        let clip = OutputService.readImageFromClipboard(from: pinManager.pasteboard)
        discardChangedClipboardDraft()
        guard let clip else {
            guard request == ocrBubbleManager.resultID else { return }
            ToastHUD.show(
                L10n.tr("剪贴板无图片", "No image in clipboard", in: config.language),
                kind: .warning,
                detail: L10n.tr("先复制一张图片，再进行识别", "Copy an image first, then try OCR again", in: config.language)
            )
            return
        }
        ocrBubbleManager.recognizeAndPresent(
            rawSelectionImage: clip.cgImage,
            anchorScreenPoint: nil,
            config: config, request: request
        )
    }

    public func triggerOCRFromFile() {
        ocrBubbleManager.recognizeFile(OutputService.selectOCRFile(), config: config)
    }

    private var canPinOrRestore: Bool {
        !saves.blocksNewEditor && !isCapturingSnapshots && activeCaptureSession == nil && !pinManager.isQuitting
    }

    public func triggerPinOrRestore(from pasteboard: NSPasteboard? = nil, completion: @escaping () -> Void = {}) {
        guard canPinOrRestore else { completion(); return }
        discardChangedClipboardDraft()
        let historyRequest = pinManager.makeHistoryRestoreRequest()
        let board = pasteboard ?? pinManager.pasteboard
        let version = OutputService.ClipboardVersion(board)
        let borrowed = deferredClipboard.borrow(from: board)?.receipt
        let local = borrowed?.version == version ? borrowed : nil
        let requestedCopyID = local?.copyID ?? OutputService.clipboardCopyID(for: board, currentRevision: version.changeCount)
        var wantsClipboard = requestedCopyID != lastPinnedClipboardCopy
        if wantsClipboard, local == nil, preparedClipboardPin == nil {
            preparedClipboardPin = readClipboardOffer(board, version, lastPinnedClipboardCopy)
            wantsClipboard = preparedClipboardPin != nil
        } else if wantsClipboard, local == nil, preparedClipboardPin?.version != version {
            wantsClipboard = board.availableType(from: NSImage.imageTypes.map(NSPasteboard.PasteboardType.init(rawValue:)) + [.string]) != nil
        }
        discardChangedClipboardDraft()
        if wantsClipboard { pendingClipboardReaders += 1 }
        pinManager.restoreLastClosedPin(config: config, historyRequest: historyRequest, canAcceptRestore: { [weak self] in
            self?.canPinOrRestore == true
        }, prepareClipboard: { [weak self] handled in
            guard let self, wantsClipboard, requestedCopyID != self.lastPinnedClipboardCopy else { handled(false); return }
            if let local {
                self.openDeferredClipboard(local, from: board) { handled(true) }
                return
            }
            // The copy ID deduplicates pins; the physical version freezes which bytes this request may read.
            if self.preparedClipboardPin?.version != version {
                self.preparedClipboardPin = self.readClipboardOffer(board, version, self.lastPinnedClipboardCopy)
            }
            self.discardChangedClipboardDraft()
            guard let offer = self.preparedClipboardPin, offer.version == version, offer.copyID == requestedCopyID else { handled(true); return }
            let oversized = (offer.estimatedBytes ?? 0) > PixelCost.budget
            guard self.pinManager.canPreparePin(config: self.config, oversized: oversized) else { handled(true); return }
            guard let clip = offer.prepare() else {
                self.discardChangedClipboardDraft()
                handled(false)
                return
            }
            self.openClipboardOffer(clip, from: board, version: version) { handled(true) }
        }, completion: { [weak self] in
            if wantsClipboard, let self {
                self.pendingClipboardReaders -= 1
                if self.pendingClipboardReaders == 0 { self.preparedClipboardPin = nil }
            }
            completion()
        })
    }

    private func openDeferredClipboard(_ receipt: DeferredClipboard.Receipt, from board: NSPasteboard,
                                       completion: @escaping () -> Void) {
        guard canPinOrRestore, let lease = deferredClipboard.borrow(from: board), lease.receipt == receipt,
              pinManager.canPreparePin(config: config, oversized: lease.source.estimatedBytes > PixelCost.budget) else {
            completion()
            return
        }
        let scale = lease.source.scale
        func open(_ output: PinAnnotationOutput?) {
            defer { completion() }
            guard canPinOrRestore, deferredClipboard.borrow(from: board)?.receipt == receipt,
                  lastPinnedClipboardCopy != receipt.copyID else { return }
            guard let output else {
                ToastHUD.show(L10n.tr("无法读取本次复制的图片，可重试", "Could not read the copied image. Try again.",
                                     in: config.language), kind: .warning)
                return
            }
            guard pinManager.canPreparePin(config: config, oversized: PinManager.oversized(output.image)) else { return }
            let size = NSSize(width: Double(output.image.width) / scale, height: Double(output.image.height) / scale)
            if pinFromClipboard((output.image, size, receipt.copyID, nil, false), annotation: output.state, backingScale: scale) {
                deferredClipboard.consumeAnnotation(receipt)
            }
        }
        if lease.source.isCold || lease.annotation?.isCold == true {
            pinManager.coldStore.read(lease.loadPin, completion: open)
        } else {
            open(lease.loadPin())
        }
    }

    private func openClipboardOffer(_ clip: OutputService.ClipboardPin, from board: NSPasteboard,
                                    version: OutputService.ClipboardVersion, completion: @escaping () -> Void) {
        discardChangedClipboardDraft()
        guard canPinOrRestore else { completion(); return }
        guard clip.originalText == nil, let draft = clipboardDraft, draft.version == version, draft.copyID == clip.copyID else {
            pinFromClipboard(clip)
            completion()
            return
        }
        guard draft.backing.recipe.matches(clip.cgImage) else {
            discardClipboardDraft(token: draft.token)
            pinFromClipboard(clip)
            completion()
            return
        }

        switch draft.backing {
        case .hot(let state):
            pinFromClipboard(clip, annotation: state, token: draft.token)
            completion()
        case .cold(let cold):
            guard pinManager.canPreparePin(config: config, oversized: PinManager.oversized(clip.cgImage)) else { completion(); return }
            let token = draft.token
            pinManager.coldStore.read(cold.load) { [weak self] state in
                defer { completion() }
                guard let self else { return }
                self.discardChangedClipboardDraft()
                guard self.canPinOrRestore, self.clipboardDraft?.token == token,
                      OutputService.ClipboardVersion(board) == version, self.lastPinnedClipboardCopy != clip.copyID,
                      OutputService.clipboardCopyID(for: board, currentRevision: version.changeCount) == clip.copyID else { return }
                guard let state else {
                    ToastHUD.show(L10n.tr("待接力的标注无法读取，可重试", "Could not read the copied annotation. Try again.",
                                         in: self.config.language), kind: .warning)
                    return
                }
                self.pinFromClipboard(clip, annotation: state, token: token)
            }
        }
    }

    @discardableResult
    private func pinFromClipboard(_ clip: OutputService.ClipboardPin, annotation: PinAnnotationState? = nil,
                                  token: UUID? = nil, backingScale: Double? = nil) -> Bool {
        let scale = backingScale ?? Double(clip.cgImage.width) / max(1.0, Double(clip.pointSize.width))
        var pinCfg = config
        pinCfg.pinPosition = .center
        guard let pin = pinManager.reservePin(
            cgImage: clip.cgImage,
            backingScale: ImageEncoder.effectiveScale(scale),
            preferredScreenOriginAppKit: nil,
            config: pinCfg,
            originalText: clip.originalText,
            annotationState: annotation
        ) else { return false }
        pin.show()
        if let token { discardClipboardDraft(token: token) }
        pin.scheduleBaseImageCompression()
        rememberPinnedClipboardCopy(clip.copyID)
        if clip.isTextPreviewClipped {
            ToastHUD.show(
                L10n.tr("仅显示部分文字", "Showing part of the text", in: config.language),
                kind: .warning,
                detail: L10n.tr("右键贴图，选择「复制原文」", "Right-click the pin and choose Copy Original Text", in: config.language)
            )
        }
        return true
    }

    private func rememberPinnedClipboardCopy(_ copyID: OutputService.ClipboardCopyID) {
        lastPinnedClipboardCopy = copyID
        try? FileManager.default.createDirectory(
            at: lastPinnedClipboardCopyURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? JSONEncoder().encode(copyID).write(to: lastPinnedClipboardCopyURL, options: .atomic)
    }

    func startPinAnnotation(pin: PinWindowController) {
        guard !saves.blocksNewEditor, !pinManager.isQuitting, !isCapturingSnapshots, activeCaptureSession == nil, activeLongshotSession == nil else { return }
        guard pin.canStartAnnotation else { return }
        pinManager.cancelShowingHiddenPins()
        let coordinator = makeSessionCoordinator(mode: .pinAnnotation(pin))
        activeCaptureSession = coordinator
        coordinator.startPinAnnotation()
    }

    func startStandaloneAnnotateSession(image: CGImage, scale: Double, screen: NSScreen) {
        guard !saves.blocksNewEditor, !pinManager.isQuitting, !isCapturingSnapshots, activeCaptureSession == nil, activeLongshotSession == nil else { return }
        pinManager.cancelShowingHiddenPins()
        let coordinator = makeSessionCoordinator(mode: .standaloneImageEdit(image, scale, screen))
        activeCaptureSession = coordinator
        coordinator.startStandaloneImageEdit(cgImage: image, backingScale: scale, screen: screen)
    }

    func makeSessionCoordinator(
        mode: CaptureSessionCoordinator.SessionMode,
        translateOCR: Bool = false,
        ocrRequest: UUID? = nil,
        chooseSaveDestination: OutputService.ChooseSaveDestination? = nil
    ) -> CaptureSessionCoordinator {
        let coordinator = CaptureSessionCoordinator(config: config, mode: mode)

        coordinator.writeColorToClipboard = { [pasteboard = pinManager.pasteboard] in
            OutputService.copyStringToClipboard($0, to: pasteboard)
        }
        coordinator.getShowCompletionToast = { [weak self] in
            self?.config.showCompletionToast ?? true
        }
        coordinator.endPreferenceGesture = { [weak self] in self?.flushPreferences() }
        coordinator.onUpdatePreferences = { [weak self] change in
            self?.updateConfig(change)
        }
        coordinator.copyOutput = { [weak self, weak coordinator] output, scale in
            self?.publishClipboardOutput(output, scale: scale, source: coordinator?.outputDisplayID)
        }
        coordinator.saveImage = { [weak self, weak coordinator] image, scale, forceDialog, sessionConfig, permit, complete in
            guard let self, let coordinator, self.activeCaptureSession == nil || self.activeCaptureSession === coordinator else {
                complete(.cancelled); return
            }
            var saveConfig = sessionConfig
            saveConfig.lastSaveDirectory = self.config.lastSaveDirectory
            self.saves.save(image: image, scale: scale, config: saveConfig, forceDialog: forceDialog, permit: permit,
                            choose: chooseSaveDestination, completion: complete)
        }
        coordinator.didSave = { [weak self, weak coordinator] outcome in self?.pinManager.didSave(outcome, source: coordinator?.outputDisplayID) }
        coordinator.canPrepareNewPin = { [weak self] pixelBytes in
            guard let self, !self.pinManager.isQuitting else { return false }
            return self.pinManager.canPreparePin(config: self.config, oversized: pixelBytes > PixelCost.budget)
        }
        coordinator.reservePin = { [weak self] output, scale, origin in
            guard let self else { return nil }
            return self.pinManager.reservePin(
                cgImage: output.image,
                backingScale: scale,
                preferredScreenOriginAppKit: origin,
                config: self.config,
                annotationState: output.state
            )
        }
        coordinator.onStartOCR = { [weak self, weak coordinator] rawImg, anchor in
            guard let self else { return }
            self.ocrBubbleManager.recognizeAndPresent(
                rawSelectionImage: rawImg,
                anchorScreenPoint: anchor,
                config: self.config,
                translateOnCompletion: translateOCR, sourceDisplayID: coordinator?.outputDisplayID, request: ocrRequest
            )
        }
        coordinator.onStartLongshot = { [weak self] screen, vpRect, initBuf, targetWindow, forceAutoScroll in
            guard let self else { return }
            let session = self.makeLongshotSession(
                screen: screen,
                viewportTopDown: vpRect,
                initialCrop: initBuf,
                targetWindow: targetWindow,
                forceAutoScroll: forceAutoScroll
            )
            self.registerLongshotSession(session)
            session.start()
        }
        coordinator.onSessionEnded = { [weak self, weak coordinator] in
            guard let self, self.activeCaptureSession === coordinator else { return }
            self.activeCaptureSession = nil
        }
        return coordinator
    }

    private func publishClipboardOutput(_ output: PinAnnotationOutput, scale: Double, source: CGDirectDisplayID?) {
        let board = pinManager.pasteboard
        func announceCopy() {
            guard config.showCompletionToast else { return }
            ToastHUD.show(L10n.tr("已复制", "Copied"), kind: .success, sourceDisplayID: source)
        }
        if let mode = clipboardDeliveryMode {
            let pixels = DeferredClipboard.Source(output.image, scale: scale)
            let annotation = output.state?.matching(output.image).map(DeferredClipboard.Annotation.hot)
            if deferredClipboard.publish(pixels, annotation: annotation, to: board, config: config, mode: mode) != nil {
                announceCopy()
            }
            return
        }
        let publication = writeClipboardImage(output.image, scale, config, board, announceCopy)
        guard let publication, publication.token == publicationToken, !pinManager.isQuitting,
              publication.version == OutputService.ClipboardVersion(board), publication.allowsAnnotationHandoff,
              let state = output.state?.matching(output.image) else { return }
        let token = publication.token
        let copyID = OutputService.clipboardCopyID(for: board, currentRevision: publication.version.changeCount)
        guard publication.version == OutputService.ClipboardVersion(board) else { return }
        let job = PinColdStore.Write(annotation: state)
        clipboardDraft = ClipboardDraft(token: token, board: board, version: publication.version, copyID: copyID,
                                         backing: .hot(state), write: job)
        pinManager.coldStore.write(job, encodeBase: pinManager.encodeAnnotationBase) { [weak self] assets in
            guard let self, self.clipboardDraft?.token == token else { return }
            self.discardChangedClipboardDraft()
            self.clipboardDraft?.write = nil
            if let draft = assets?.draft { self.clipboardDraft?.backing = .cold(draft) }
        }
    }

    var longshotSaveIO = LongshotSavePNG.IO()
    func makeLongshotSession(
        screen: NSScreen,
        viewportTopDown: ASRect,
        initialCrop: PixelBufferRGBA,
        targetWindow: WindowSnapCandidate?,
        forceAutoScroll: Bool,
        chooseSaveDestination: OutputService.ChooseSaveDestination? = nil
    ) -> LongshotSessionController {
        let ls = LongshotSessionController(
            screen: screen,
            viewportTopDown: viewportTopDown,
            initialCrop: initialCrop,
            targetWindow: targetWindow,
            config: config,
            autoStartScroll: forceAutoScroll || config.longshotAutoScroll
        )
        ls.excludedPinWindowIDs = pinManager.hiddenWindowNumbers
        ls.onSpeedChanged = { [weak self, weak ls] newSpeed in
            guard let self, let ls, self.activeLongshotSession === ls else { return }
            self.updateConfig { $0.longshotScrollSpeed = newSpeed }
        }
        let source = screen.captureID
        ls.onFinishCopy = { [weak self, weak ls] cgImg, scale in
            guard let self, self.takeLongshotSession(ls) else { return }
            self.publishClipboardOutput(PinAnnotationOutput(image: cgImg, state: nil), scale: scale, source: source)
        }
        ls.onFinishSave = { [weak self, weak ls] cgImg, scale, forceDialog in
            guard let self, self.takeLongshotSession(ls) else { return }
            let original = LongshotSavePNG(cgImg, scale: scale, files: self.longshotSaveIO)
            original.publish(config: self.config, to: self.pinManager.pasteboard,
                             using: self.deferredClipboard, mode: self.clipboardDeliveryMode)
            // Unwind the control-panel / hotkey action before entering a nested modal run loop.
            // Publication is already complete; only this operation's image and file cross the turn.
            let saveConfig = self.config
            self.saves.save(image: cgImg, scale: scale, config: saveConfig, forceDialog: forceDialog, deferred: true,
                            choose: chooseSaveDestination, write: original.write) { result in
                if case .saved(let outcome) = result { self.pinManager.didSave(outcome, source: source) }
            }
        }
        ls.onFinishEdit = { [weak self, weak ls] cgImg, scale, scr in
            guard let self, self.takeLongshotSession(ls) else { return }
            self.startStandaloneAnnotateSession(image: cgImg, scale: scale, screen: scr)
        }
        ls.onFinishOCR = { [weak self, weak ls] cgImg in
            guard let self, self.takeLongshotSession(ls) else { return }
            self.ocrBubbleManager.recognizeAndPresent(
                rawSelectionImage: cgImg,
                anchorScreenPoint: nil,
                config: self.config, sourceDisplayID: source
            )
        }
        ls.onCancel = { [weak self, weak ls] in _ = self?.takeLongshotSession(ls) }
        return ls
    }

    private func takeLongshotSession(_ session: LongshotSessionController?) -> Bool {
        guard let session, activeLongshotSession === session else { return false }
        activeLongshotSession = nil
        return true
    }

    func registerLongshotSession(_ session: LongshotSessionController) {
        activeLongshotSession?.stopAndCleanup()
        pinManager.cancelShowingHiddenPins()
        activeLongshotSession = session
    }
}

@MainActor
func installStandardEditMenu() {
    let mainMenu = EditMainMenu()
    let editMenu = NSMenu(title: "Edit")
    let editItem = NSMenuItem()
    editItem.submenu = editMenu
    mainMenu.addItem(editItem)

    let actions: [(String, Selector, String)] = [
        ("Undo", Selector(("undo:")), "z"),
        ("Redo", Selector(("redo:")), "Z"),
        ("Cut", #selector(NSText.cut(_:)), "x"),
        ("Copy", #selector(NSText.copy(_:)), "c"),
        ("Paste", #selector(NSText.paste(_:)), "v"),
        ("Select All", #selector(NSText.selectAll(_:)), "a"),
    ]
    for (title, action, key) in actions {
        editMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
    }
    NSApp.mainMenu = mainMenu
}

private final class EditMainMenu: NSMenu {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Canvases own their copy and history keys. A key-only pin must also
        // keep untargeted actions from falling back to the main window.
        let window = NSApp.keyWindow
        if window is PinPanel || window?.firstResponder is OverlayCanvasView { return false }
        return super.performKeyEquivalent(with: event)
    }
}

public final class AirSnipAppDelegate: NSObject, NSApplicationDelegate {
    private var supervisor = HelperSupervisor.shared
    var quitReply: (NSApplication, Bool) -> Void = { $0.reply(toApplicationShouldTerminate: $1) }
    private var controller: AirSnipAppController?
    private var currentQuit: QuitAttempt?
    var restartArguments: [String]?
    var startWaiter: ([String]) throws -> RestartWaiter = RestartWaiter.start
    var quitClock: FeedbackScheduler = { delay, action in
        let timer = Timer(timeInterval: delay, repeats: false) { _ in MainActor.assumeIsolated(action) }
        RunLoop.main.add(timer, forMode: .common)
        return { timer.invalidate() }
    }

    @MainActor func requestRestart(arguments: [String]) {
        guard currentQuit == nil else { return }
        restartArguments = arguments
        NSApp.terminate(nil)
    }

    public override init() {
        super.init()
    }

    init(controller: AirSnipAppController, supervisor: HelperSupervisor = .shared) {
        self.supervisor = supervisor
        self.controller = controller
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installStandardEditMenu()
        let ctrl = AirSnipAppController()
        self.controller = ctrl
        ctrl.bootstrap()

        if CommandLine.arguments.contains("--open-settings") {
            ctrl.openSettings()
        }
        if CommandLine.arguments.contains(PermissionReset.requestScreenCaptureArgument) {
            _ = ScreenCaptureService.requestScreenCapturePermissionIfNeeded()
        } else if CommandLine.arguments.contains(PermissionReset.requestAccessibilityArgument) {
            _ = AccessibilityService.requestPermissionPrompt()
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        controller?.openSettings()
        return true
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller else { return .terminateNow }
        guard currentQuit == nil else { return .terminateLater }
        let attempt = QuitAttempt()
        currentQuit = attempt
        let arguments = restartArguments
        restartArguments = nil
        var waiter: RestartWaiter?
        var cancelDeadline: (@MainActor () -> Void)?
        let helperDeadline = DispatchTime.now() + .milliseconds(500)
        supervisor.beginQuit()
        var presentation: ToastHUD.Presentation?
        let progress = scheduleQuitTimer(after: 1) {
            presentation = ToastHUD.show(L10n.tr("正在保存", "Saving", in: controller.config.language), kind: .information, duration: .infinity)
        }
        func finish(_ saved: Bool) {
            guard currentQuit === attempt, attempt.active else { return }
            attempt.cancel()
            if !saved { currentQuit = nil }
            cancelDeadline?()
            progress.invalidate()
            if let presentation { ToastHUD.dismiss(presentation) }
            if saved {
                if let waiter, !waiter.grant() {
                    ToastHUD.show(L10n.tr("请手动重新打开应用", "Please reopen the app manually."), kind: .warning)
                }
                controller.pinManager.finishQuit(true)
                supervisor.settleQuit(by: helperDeadline) { [quitReply] in quitReply(sender, true) }
            } else {
                waiter?.stop()
                controller.saves.cancelQuit()
                controller.deferredClipboard.cancelQuit()
                controller.pinManager.finishQuit(false)
                supervisor.cancelQuit()
                ToastHUD.show(L10n.tr("文件、贴图历史或剪贴板尚未保全，已取消退出",
                                     "Quit cancelled: a file, pin history or the clipboard is not yet safe."), kind: .warning)
                quitReply(sender, false)
            }
        }
        cancelDeadline = quitClock(10) { finish(false) }
        controller.beginQuit()
        controller.flushPreferences()
        controller.saves.beginQuit { success in
            guard attempt.active else { return }
            guard success else { finish(false); return }
            controller.deferredClipboard.fulfillBeforeQuit(attempt) { fulfilled in
                guard attempt.active else { return }
                guard fulfilled else { finish(false); return }
                controller.pinManager.prepareQuit(attempt, ready: {
                    guard let arguments else { return true }
                    do { waiter = try self.startWaiter(arguments); return true } catch { return false }
                }) { saved in
                    guard attempt.active else { return }
                    guard saved else { finish(false); return }
                    cancelDeadline?()
                    // A stuck preference copy cannot veto an already preserved original/history.
                    cancelDeadline = self.quitClock(0.25) { finish(true) }
                    controller.flushPreferences { finish(true) }
                }
            }
        }
        return .terminateLater
    }

    @discardableResult
    private func scheduleQuitTimer(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: delay, repeats: false) { _ in MainActor.assumeIsolated(action) }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

@main
public enum AirSnipMain {
    public static func main() {
        if CommandLine.arguments.dropFirst().first == RestartWaiter.argument {
            exit(RestartWaiter.runChild(Array(CommandLine.arguments.dropFirst(2))) ? 0 : 1)
        }
        if CommandLine.arguments.contains("--window-capture-self-test") {
            let ok = MainActor.assumeIsolated { SmokeTestRunner.runWindowCaptureChecks() }
            exit(ok ? 0 : 1)
        }
        if CommandLine.arguments.contains("--translation-self-test") {
            let ok = MainActor.assumeIsolated { SmokeTestRunner.runTranslationChecks() }
            exit(ok ? 0 : 1)
        }
        if CommandLine.arguments.contains("--smoke-test") {
            let ok = SmokeTestRunner.run()
            exit(ok ? 0 : 1)
        }

        AirSnipAppController.notifyExistingInstanceAndExitIfDuplicate()

        let app = NSApplication.shared
        let delegate = AirSnipAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
