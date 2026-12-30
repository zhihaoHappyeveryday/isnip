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
    private var clipboardQuitGeneration = UUID()
    private static let clipboardPrepareQueue = DispatchQueue(
        label: "io.zzusec.isnip.clipboard-prepare", qos: .userInitiated, attributes: .concurrent
    )
    private struct PendingClipboardPublication {
        let token: UUID
        let board: NSPasteboard
        let expectedChangeCount: Int
        let showToast: Bool
        let source: CGDirectDisplayID?
        let state: PinAnnotationState?
    }

    private var pendingClipboardPublication: PendingClipboardPublication?
    private var pendingClipboardWaiters: [@MainActor () -> Void] = []
    private var quitClipboardWaiter: (@MainActor () -> Void)?
    private var isDrainingClipboardForQuit = false
    var readClipboardOffer = OutputService.clipboardOffer(from:version:excluding:)
    var prepareClipboardImage: @Sendable (CGImage, Double, AirSnipConfig, UInt64?) -> OutputService.PreparedClipboardImage = {
        OutputService.prepareClipboardImage($0, backingScale: $1, config: $2, expectedClipboardGeneration: $3)
    }
    var commitClipboardImage: @MainActor (
        OutputService.PreparedClipboardImage, UUID, Int?, NSPasteboard, (() -> Void)?
    ) -> OutputService.ClipboardPublication? = { prepared, token, expectedChangeCount, board, onPublished in
        OutputService.commitPreparedClipboardImage(
            prepared, token: token, expectedChangeCount: expectedChangeCount, to: board, onPublished: onPublished
        )
    }
    private var preparedClipboardPin: OutputService.ClipboardOffer?
    private struct ClipboardDraft {
        enum Backing {
            case hot(PinAnnotationState)
            case cold(PinColdStore.Draft)

            var recipe: PinAnnotationState.Recipe {
                switch self {
                case .hot(let state): state.recipe
                case .cold(let draft): draft.recipe
                }
            }
        }

        let token: UUID
        let board: NSPasteboard
        let version: OutputService.ClipboardVersion
        let copyID: OutputService.ClipboardCopyID
        var backing: Backing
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
        let candidates = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { !$0.isTerminated }.map(\.processIdentifier)
        exitIfDuplicate(candidates, notification: singleInstanceActivateNotification)
    }

    static func exitIfDuplicate(_ candidates: [pid_t], notification: Notification.Name) {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        // LaunchServices can still report the previous process just after it exits.
        for pid in candidates where pid > 0 && pid != currentPID {
            guard kill(pid, 0) == 0 || errno != ESRCH else { continue }
            DistributedNotificationCenter.default().postNotificationName(
                notification,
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
        config = next
        activeCaptureSession?.refreshWindowedPinConfig(config)
        L10n.current = config.language
        ocrBubbleManager.showCompletionToast = config.showCompletionToast
        ocrBubbleManager.closeAfterCopy = config.ocr.closeAfterCopy
        preferences.modified(config, at: configURL)
        if config.language != oldLang {
            ocrBubbleManager.appLanguage = config.language
            refreshStatusBarIcon()
        }
        if config.hotkeys != oldHotkeys || config.language != oldLang {
            hotkeyRegistrationErrors = hotkeyManager.apply(hotkeys: config.hotkeys, lang: config.language)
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

    private static let specialMenuKeyEquivalents: [Int: String] = [
        kVK_F1: String(UnicodeScalar(NSF1FunctionKey)!), kVK_F2: String(UnicodeScalar(NSF2FunctionKey)!),
        kVK_F3: String(UnicodeScalar(NSF3FunctionKey)!), kVK_F4: String(UnicodeScalar(NSF4FunctionKey)!),
        kVK_F5: String(UnicodeScalar(NSF5FunctionKey)!), kVK_F6: String(UnicodeScalar(NSF6FunctionKey)!),
        kVK_F7: String(UnicodeScalar(NSF7FunctionKey)!), kVK_F8: String(UnicodeScalar(NSF8FunctionKey)!),
        kVK_F9: String(UnicodeScalar(NSF9FunctionKey)!), kVK_F10: String(UnicodeScalar(NSF10FunctionKey)!),
        kVK_F11: String(UnicodeScalar(NSF11FunctionKey)!), kVK_F12: String(UnicodeScalar(NSF12FunctionKey)!),
        kVK_Space: " ", kVK_Return: "\r", kVK_Escape: "\u{1b}", kVK_Tab: "\t",
    ]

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
        if let special = specialMenuKeyEquivalents[keyCode] { return special }
        let label = KeyCodeLabels.name(for: keyCode)
        return label.count == 1 ? label.lowercased() : nil
    }

    private func populateStatusMenu(_ menu: NSMenu) {
        let l = config.language
        @discardableResult
        func add(_ title: String, _ action: Selector, _ symbol: String? = nil,
                 key: String = "", shortcut: HotkeyBinding? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            item.image = symbol.flatMap { NSImage.menuSymbol($0) }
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

    @objc private func menuQuit() {
        (NSApp.delegate as? AirSnipAppDelegate)?.clearPendingPowerOffFlag()
        NSApp.terminate(nil)
    }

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
        for (x, y, dx, dy) in [
            (minX, maxY, arm, -arm), (maxX, maxY, -arm, -arm),
            (minX, minY, arm, arm), (maxX, minY, -arm, arm),
        ] {
            let vertical = CGPoint(x: x, y: y + dy), horizontal = CGPoint(x: x + dx, y: y)
            let (start, end) = dx > 0 ? (vertical, horizontal) : (horizontal, vertical)
            context.move(to: start)
            context.addArc(tangent1End: CGPoint(x: x, y: y), tangent2End: end, radius: radius)
            context.addLine(to: end)
        }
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

    var hasPendingClipboardPublication: Bool { pendingClipboardPublication != nil }

    private func hasPendingClipboardPublication(for board: NSPasteboard) -> Bool {
        pendingClipboardPublication?.board === board
    }

    func waitForPendingClipboardPublication(_ completion: @escaping @MainActor () -> Void) {
        guard pendingClipboardPublication != nil else { completion(); return }
        pendingClipboardWaiters.append(completion)
    }

    func waitForPendingClipboardPublication() async {
        guard pendingClipboardPublication != nil else { return }
        await withCheckedContinuation { done in
            waitForPendingClipboardPublication { done.resume() }
        }
    }

    private func drainClipboardWaitersIfIdle() {
        guard pendingClipboardPublication == nil else { return }
        if !pendingClipboardWaiters.isEmpty {
            let waiters = pendingClipboardWaiters
            pendingClipboardWaiters.removeAll()
            waiters.forEach { $0() }
        }
        if let quitWaiter = quitClipboardWaiter {
            quitClipboardWaiter = nil
            quitWaiter()
        }
    }

    func drainPendingClipboardPublicationForQuit(_ completion: @escaping @MainActor () -> Void) {
        isDrainingClipboardForQuit = true
        guard pendingClipboardPublication != nil else { completion(); return }
        quitClipboardWaiter = completion
    }

    func cancelQuitClipboardDrain() {
        isDrainingClipboardForQuit = false
        quitClipboardWaiter = nil
    }

    @objc private func clipboardPublicationBegan(_ notification: Notification) {
        clearClipboardDraft()
        let newToken = notification.object as? UUID
        if let pending = pendingClipboardPublication, pending.token != newToken {
            pendingClipboardPublication = nil
            HelperSupervisor.shared.cancelClipboard()
            RunLoop.onMainCommon { [weak self] in self?.drainClipboardWaitersIfIdle() }
        }
        publicationToken = pinManager.isQuitting ? nil : newToken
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
        clipboardQuitGeneration = UUID()
        clearClipboardDraft()
        if pendingClipboardPublication != nil {
            pendingClipboardPublication = nil
            HelperSupervisor.shared.cancelClipboard()
        }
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
        ocrBubbleManager.dismiss()
        drainClipboardWaitersIfIdle()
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

    func startScreenCaptureOverlay(mode: CaptureSessionCoordinator.SessionMode, fromMenu: Bool = false) {
        guard !saves.blocksNewEditor, !pinManager.isQuitting, !isDrainingClipboardForQuit, activeLongshotSession == nil, !isCapturingSnapshots else { return }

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
                    let coordinator = self.makeSessionCoordinator(mode: mode, ocrRequest: result)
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
        guard !pinManager.isQuitting, !isDrainingClipboardForQuit else { return }
        let request = ocrBubbleManager.beginResult()
        runOCRFromClipboard(request: request)
    }

    private func runOCRFromClipboard(request: UUID) {
        guard !pinManager.isQuitting, !isDrainingClipboardForQuit, request == ocrBubbleManager.resultID else { return }
        if hasPendingClipboardPublication(for: pinManager.pasteboard) {
            waitForPendingClipboardPublication { [weak self] in
                self?.runOCRFromClipboard(request: request)
            }
            return
        }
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
        !saves.blocksNewEditor && !isCapturingSnapshots && activeCaptureSession == nil && !pinManager.isQuitting && !isDrainingClipboardForQuit
    }

    public func triggerPinOrRestore(from pasteboard: NSPasteboard? = nil, completion: @escaping () -> Void = {}) {
        guard canPinOrRestore else { completion(); return }
        let historyRequest = pinManager.makeHistoryRestoreRequest()
        let board = pasteboard ?? pinManager.pasteboard
        continuePinOrRestore(from: board, historyRequest: historyRequest, completion: completion)
    }

    private func continuePinOrRestore(
        from board: NSPasteboard,
        historyRequest: PinManager.HistoryRestoreRequest,
        completion: @escaping () -> Void
    ) {
        guard canPinOrRestore else { completion(); return }
        if hasPendingClipboardPublication(for: board) {
            waitForPendingClipboardPublication { [weak self] in
                guard let self else { completion(); return }
                self.continuePinOrRestore(from: board, historyRequest: historyRequest, completion: completion)
            }
            return
        }
        discardChangedClipboardDraft()
        let version = OutputService.ClipboardVersion(board)
        let requestedCopyID = OutputService.clipboardCopyID(version)
        var wantsClipboard = requestedCopyID != lastPinnedClipboardCopy
        if wantsClipboard, preparedClipboardPin == nil {
            preparedClipboardPin = readClipboardOffer(board, version, lastPinnedClipboardCopy)
            wantsClipboard = preparedClipboardPin != nil
        } else if wantsClipboard, preparedClipboardPin?.version != version {
            wantsClipboard = board.availableType(from: NSImage.imageTypes.map(NSPasteboard.PasteboardType.init(rawValue:)) + [.string]) != nil
        }
        discardChangedClipboardDraft()
        if wantsClipboard { pendingClipboardReaders += 1 }
        pinManager.restoreLastClosedPin(config: config, historyRequest: historyRequest, canAcceptRestore: { [weak self] in
            self?.canPinOrRestore == true
        }, prepareClipboard: { [weak self] handled in
            guard let self, wantsClipboard, requestedCopyID != self.lastPinnedClipboardCopy else { handled(false); return }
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
            self.openClipboardOffer(clip, version: version) { handled(true) }
        }, completion: { [weak self] in
            if wantsClipboard, let self {
                self.pendingClipboardReaders -= 1
                if self.pendingClipboardReaders == 0 { self.preparedClipboardPin = nil }
            }
            completion()
        })
    }

    private func openClipboardOffer(_ clip: OutputService.ClipboardPin, version: OutputService.ClipboardVersion,
                                    completion: @escaping () -> Void) {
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
            let quitGeneration = clipboardQuitGeneration
            pinManager.coldStore.read(cold.load) { [weak self] state in
                defer { completion() }
                guard let self else { return }
                self.discardChangedClipboardDraft()
                guard self.canPinOrRestore, self.clipboardQuitGeneration == quitGeneration,
                      self.lastPinnedClipboardCopy != clip.copyID else { return }
                // Another copy invalidates the recipe, not the pixels F3 already accepted.
                guard self.clipboardDraft?.token == token else {
                    self.pinFromClipboard(clip)
                    return
                }
                guard let state else {
                    ToastHUD.show(L10n.tr("待接力的标注无法读取，可重试", "Could not read the copied annotation. Try again.",
                                         in: self.config.language), kind: .warning)
                    return
                }
                self.pinFromClipboard(clip, annotation: state, token: token)
            }
        }
    }

    private func pinFromClipboard(_ clip: OutputService.ClipboardPin, annotation: PinAnnotationState? = nil,
                                  token: UUID? = nil) {
        let scale = Double(clip.cgImage.width) / max(1.0, Double(clip.pointSize.width))
        var pinCfg = config
        pinCfg.pinPosition = .center
        guard let pin = pinManager.reservePin(
            cgImage: clip.cgImage,
            backingScale: ImageEncoder.effectiveScale(scale),
            preferredScreenOriginAppKit: nil,
            config: pinCfg,
            originalText: clip.originalText,
            annotationState: annotation
        ) else { return }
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
    }

    private func rememberPinnedClipboardCopy(_ copyID: OutputService.ClipboardCopyID) {
        lastPinnedClipboardCopy = copyID
        try? FileManager.default.createDirectory(
            at: lastPinnedClipboardCopyURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? JSONEncoder().encode(copyID).write(to: lastPinnedClipboardCopyURL, options: .atomic)
    }

    func startPinAnnotation(pin: PinWindowController) {
        guard !saves.blocksNewEditor, !pinManager.isQuitting, !isDrainingClipboardForQuit, !isCapturingSnapshots, activeCaptureSession == nil, activeLongshotSession == nil else { return }
        guard pin.canStartAnnotation else { return }
        pinManager.cancelShowingHiddenPins()
        let coordinator = makeSessionCoordinator(mode: .pinAnnotation(pin))
        activeCaptureSession = coordinator
        coordinator.startPinAnnotation()
    }

    func startStandaloneAnnotateSession(image: CGImage, scale: Double, screen: NSScreen) {
        guard !saves.blocksNewEditor, !pinManager.isQuitting, !isDrainingClipboardForQuit, !isCapturingSnapshots, activeCaptureSession == nil, activeLongshotSession == nil else { return }
        pinManager.cancelShowingHiddenPins()
        let coordinator = makeSessionCoordinator(mode: .standaloneImageEdit(image, scale, screen))
        activeCaptureSession = coordinator
        coordinator.startStandaloneImageEdit(cgImage: image, backingScale: scale, screen: screen)
    }

    func makeSessionCoordinator(
        mode: CaptureSessionCoordinator.SessionMode,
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
                sourceDisplayID: coordinator?.outputDisplayID, request: ocrRequest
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
        guard !pinManager.isQuitting, !isDrainingClipboardForQuit else { return }
        let board = pinManager.pasteboard
        let frozenConfig = config
        let initialChangeCount = board.changeCount
        let token = OutputService.beginClipboardPublication()
        let clipboardGeneration = HelperSupervisor.shared.currentClipboardGeneration()
        let image = output.image
        let state = output.state?.matching(image)
        pendingClipboardPublication = PendingClipboardPublication(
            token: token,
            board: board,
            expectedChangeCount: initialChangeCount,
            showToast: frozenConfig.showCompletionToast,
            source: source,
            state: state
        )
        let prepare = prepareClipboardImage
        Self.clipboardPrepareQueue.async { [weak self] in
            let prepared = autoreleasepool { prepare(image, scale, frozenConfig, clipboardGeneration) }
            RunLoop.onMainCommon { [weak self] in self?.finishClipboardPublication(prepared, token: token) }
        }
    }

    private func finishClipboardPublication(_ prepared: OutputService.PreparedClipboardImage, token: UUID) {
        guard let pending = pendingClipboardPublication, pending.token == token else { return }
        pendingClipboardPublication = nil
        defer { drainClipboardWaitersIfIdle() }
        guard publicationToken == token, !pinManager.isQuitting else { return }
        let drainingForQuit = isDrainingClipboardForQuit
        let announceCopy: (() -> Void)? = drainingForQuit ? nil : {
            guard pending.showToast else { return }
            ToastHUD.show(L10n.tr("已复制", "Copied"), kind: .success, sourceDisplayID: pending.source)
        }
        let publication = commitClipboardImage(
            prepared, token, pending.expectedChangeCount, pending.board, announceCopy
        )
        guard let publication, publication.token == publicationToken, !drainingForQuit, !pinManager.isQuitting,
              publication.version == OutputService.ClipboardVersion(pending.board), publication.allowsAnnotationHandoff,
              let state = pending.state else { return }
        let copyID = OutputService.clipboardCopyID(publication.version)
        let job = PinColdStore.Write(annotation: state)
        clipboardDraft = ClipboardDraft(token: token, board: pending.board, version: publication.version, copyID: copyID,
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
            original.publish(config: self.config, to: self.pinManager.pasteboard)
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

struct QuitBlockerInventory: Equatable {
    let failedSaveCount: Int
    let inFlightSaveCount: Int
    let openPinCount: Int
    let unsavedClosedPinCount: Int
    let manifestUnreadable: Bool
    let hasPendingClipboardPublication: Bool
}

struct QuitBlockerPrompt: Equatable {
    let isRestart: Bool
    let inventory: QuitBlockerInventory
    let title: String
    let message: String
    let cancelButtonTitle: String
    let forceButtonTitle: String
}

public final class AirSnipAppDelegate: NSObject, NSApplicationDelegate {
    private struct ForceQuitRequest {
        let restartArguments: [String]?
    }

    private var supervisor = HelperSupervisor.shared
    var quitReply: (NSApplication, Bool) -> Void = { $0.reply(toApplicationShouldTerminate: $1) }
    private var controller: AirSnipAppController?
    private var currentQuit: QuitAttempt?
    var restartArguments: [String]?
    var startWaiter: ([String]) throws -> RestartWaiter = RestartWaiter.start
    var confirmForceQuit: @MainActor (QuitBlockerPrompt) -> Bool
    var triggerTerminate: @MainActor () -> Void
    private var isConfirmingForceQuit = false
    private var scheduledPromptGeneration: UInt64 = 0
    private var pendingForceQuit: ForceQuitRequest?
    private var powerOffObserver: NSObjectProtocol?
    private(set) var isSystemPoweringOff = false
    var quitClock: FeedbackScheduler = { delay, action in
        let timer = AirSnipAppDelegate.scheduleCommonTimer(after: delay, action)
        return { timer.invalidate() }
    }

    @MainActor func clearPendingPowerOffFlag() {
        isSystemPoweringOff = false
    }

    @MainActor func requestRestart(arguments: [String]) {
        guard currentQuit == nil, !isConfirmingForceQuit else { return }
        isSystemPoweringOff = false
        restartArguments = arguments
        defer { restartArguments = nil }
        triggerTerminate()
    }

    public override init() {
        confirmForceQuit = Self.presentForceQuitAlert
        triggerTerminate = { NSApp.terminate(nil) }
        super.init()
        installPowerOffObserver()
    }

    init(controller: AirSnipAppController, supervisor: HelperSupervisor = .shared) {
        self.supervisor = supervisor
        self.controller = controller
        confirmForceQuit = { _ in false }
        triggerTerminate = {}
        super.init()
        triggerTerminate = { [weak self] in
            guard let self else { return }
            _ = self.applicationShouldTerminate(NSApp)
        }
        installPowerOffObserver()
    }

    deinit {
        if let powerOffObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(powerOffObserver)
        }
    }

    private func installPowerOffObserver() {
        powerOffObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isSystemPoweringOff = true
            }
        }
    }

    private static func isSystemPowerOffAppleEvent() -> Bool {
        // kAEQuitReason ('why?') -> kAEShutDown ('shut') / kAERestart ('rest') / kAEReallyLogOut ('rlgo') / kAELogOut ('logo')
        let quitReasonKeyword: AEKeyword = 0x7768793f
        guard let reason = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: quitReasonKeyword)?.enumCodeValue else {
            return false
        }
        return reason == 0x73687574 || reason == 0x72657374 || reason == 0x726c676f || reason == 0x6c6f676f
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
        if let forceQuit = pendingForceQuit {
            pendingForceQuit = nil
            isSystemPoweringOff = false
            return executeForceQuit(sender, controller: controller, restartArguments: forceQuit.restartArguments)
        }
        guard currentQuit == nil else { return .terminateLater }
        guard !isConfirmingForceQuit else { return .terminateCancel }
        scheduledPromptGeneration &+= 1
        let poweringOff = isSystemPoweringOff || Self.isSystemPowerOffAppleEvent()
        isSystemPoweringOff = false
        let attempt = QuitAttempt()
        currentQuit = attempt
        let arguments = restartArguments
        restartArguments = nil
        var waiter: RestartWaiter?
        var cancelDeadline: (@MainActor () -> Void)?
        let helperDeadline = DispatchTime.now() + .milliseconds(500)
        supervisor.beginQuit()
        var presentation: ToastHUD.Presentation?
        let progress = Self.scheduleCommonTimer(after: 1) {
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
                    ToastHUD.show(L10n.tr("请手动重新打开应用", "Please reopen the app manually.", in: controller.config.language), kind: .warning)
                }
                controller.pinManager.finishQuit(true)
                supervisor.settleQuit(by: helperDeadline) { [quitReply] in quitReply(sender, true) }
            } else {
                let isPowerOff = poweringOff || self.isSystemPoweringOff
                self.isSystemPoweringOff = false
                let language = controller.config.language
                let inventory = Self.collectQuitBlockerInventory(for: controller)
                let prompt = Self.makeQuitBlockerPrompt(
                    inventory: inventory,
                    isRestart: arguments != nil,
                    language: language
                )
                waiter?.stop()
                controller.cancelQuitClipboardDrain()
                controller.saves.cancelQuit()
                controller.pinManager.finishQuit(false)
                supervisor.cancelQuit()
                ToastHUD.show(
                    L10n.tr("文件或贴图历史尚未保全，已取消退出",
                            "Quit cancelled: a file or pin history is not yet safe.",
                            in: language),
                    kind: .warning,
                    detail: isPowerOff ? Self.powerOffBlockerSummary(for: inventory, language: language) : nil
                )
                quitReply(sender, false)
                guard !isPowerOff, !self.isConfirmingForceQuit else { return }
                self.scheduledPromptGeneration &+= 1
                let promptGeneration = self.scheduledPromptGeneration
                RunLoop.onMainCommon { [weak self] in
                    guard let self,
                          self.scheduledPromptGeneration == promptGeneration,
                          self.currentQuit == nil,
                          !self.isConfirmingForceQuit,
                          !self.isSystemPoweringOff else { return }
                    self.isConfirmingForceQuit = true
                    let confirmed = self.confirmForceQuit(prompt)
                    self.isConfirmingForceQuit = false
                    guard confirmed else { return }
                    self.pendingForceQuit = ForceQuitRequest(restartArguments: arguments)
                    defer { self.pendingForceQuit = nil }
                    self.triggerTerminate()
                }
            }
        }
        cancelDeadline = quitClock(10) { finish(false) }
        controller.drainPendingClipboardPublicationForQuit {
            guard attempt.active else { return }
            controller.beginQuit()
            controller.flushPreferences()
            controller.saves.beginQuit { success in
                guard attempt.active else { return }
                guard success else { finish(false); return }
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

    @MainActor
    private func executeForceQuit(
        _ sender: NSApplication,
        controller: AirSnipAppController,
        restartArguments: [String]?
    ) -> NSApplication.TerminateReply {
        let attempt = QuitAttempt()
        currentQuit = attempt
        let helperDeadline = DispatchTime.now() + .milliseconds(500)
        supervisor.beginQuit()
        controller.cancelQuitClipboardDrain()
        controller.saves.abandonAllForForceQuit()
        controller.beginQuit()
        controller.pinManager.finishQuit(true)
        if let restartArguments, (try? startWaiter(restartArguments).grant()) != true {
            ToastHUD.show(L10n.tr("请手动重新打开应用", "Please reopen the app manually.", in: controller.config.language), kind: .warning)
        }
        attempt.cancel()
        supervisor.settleQuit(by: helperDeadline) { [quitReply] in
            quitReply(sender, true)
        }
        return .terminateLater
    }

    @MainActor
    private static func collectQuitBlockerInventory(for controller: AirSnipAppController) -> QuitBlockerInventory {
        let historySnapshot = controller.pinManager.history.unsavedSnapshot
        return QuitBlockerInventory(
            failedSaveCount: controller.saves.failedCount,
            inFlightSaveCount: controller.saves.inFlightCount,
            openPinCount: controller.pinManager.count,
            unsavedClosedPinCount: historySnapshot.unsavedClosedCount,
            manifestUnreadable: historySnapshot.manifestUnreadable,
            hasPendingClipboardPublication: controller.hasPendingClipboardPublication
        )
    }

    private static func blockerItems(for inventory: QuitBlockerInventory, language: AppLanguage?) -> [String] {
        var items: [String] = []
        if inventory.failedSaveCount > 0 {
            items.append(L10n.tr(
                "\(inventory.failedSaveCount) 项文件保存失败（可在菜单栏重选保存位置）",
                "\(inventory.failedSaveCount) failed file save(s) (retry from the menu bar)",
                in: language
            ))
        }
        if inventory.inFlightSaveCount > 0 {
            items.append(L10n.tr(
                "\(inventory.inFlightSaveCount) 项文件正在保存中",
                "\(inventory.inFlightSaveCount) file save(s) still in progress",
                in: language
            ))
        }
        if inventory.openPinCount > 0 {
            items.append(L10n.tr(
                "\(inventory.openPinCount) 张打开的贴图尚未写入历史",
                "\(inventory.openPinCount) open pin(s) not yet saved to history",
                in: language
            ))
        }
        if inventory.unsavedClosedPinCount > 0 {
            items.append(L10n.tr(
                "\(inventory.unsavedClosedPinCount) 张已关闭贴图尚未落盘",
                "\(inventory.unsavedClosedPinCount) closed pin(s) pending disk write",
                in: language
            ))
        }
        if inventory.manifestUnreadable && (inventory.openPinCount > 0 || inventory.unsavedClosedPinCount > 0) {
            items.append(L10n.tr(
                "贴图历史清单暂不可读（请检查目录权限或磁盘状态）",
                "Pin history manifest is temporarily unreadable (check directory permissions or disk status)",
                in: language
            ))
        }
        if inventory.hasPendingClipboardPublication {
            items.append(L10n.tr(
                "剪贴板图片仍在写入中",
                "Clipboard image publication is still in progress",
                in: language
            ))
        }
        if items.isEmpty {
            items.append(L10n.tr(
                "上次退出准备未能在时限内完成",
                "The previous quit preparation did not finish in time",
                in: language
            ))
        }
        return items
    }

    private static func powerOffBlockerSummary(for inventory: QuitBlockerInventory, language: AppLanguage?) -> String {
        blockerItems(for: inventory, language: language)
            .joined(separator: L10n.tr("；", "; ", in: language))
    }

    private static func makeQuitBlockerPrompt(
        inventory: QuitBlockerInventory,
        isRestart: Bool,
        language: AppLanguage?
    ) -> QuitBlockerPrompt {
        let title = isRestart
            ? L10n.tr("尚有未保存内容，仍要重启 iSnip 吗？", "Unsaved items remain. Restart iSnip anyway?", in: language)
            : L10n.tr("尚有未保存内容，仍要退出 iSnip 吗？", "Unsaved items remain. Quit iSnip anyway?", in: language)
        let footer = isRestart
            ? L10n.tr("强制重启将丢弃以上未保存内容。", "Forcing a restart will discard the unsaved items above.", in: language)
            : L10n.tr("强制退出将丢弃以上未保存内容。", "Forcing quit will discard the unsaved items above.", in: language)
        let lines = blockerItems(for: inventory, language: language).map { "• \($0)" }
        let message = (lines + ["", footer]).joined(separator: "\n")
        return QuitBlockerPrompt(
            isRestart: isRestart,
            inventory: inventory,
            title: title,
            message: message,
            cancelButtonTitle: L10n.tr("取消", "Cancel", in: language),
            forceButtonTitle: isRestart
                ? L10n.tr("仍要重启", "Restart Anyway", in: language)
                : L10n.tr("仍要退出", "Quit Anyway", in: language)
        )
    }

    @MainActor
    private static func presentForceQuitAlert(_ prompt: QuitBlockerPrompt) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = prompt.title
        alert.informativeText = prompt.message
        alert.addButton(withTitle: prompt.cancelButtonTitle)
        let forceButton = alert.addButton(withTitle: prompt.forceButtonTitle)
        forceButton.hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    @discardableResult
    private static func scheduleCommonTimer(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> Timer {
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
        if CommandLine.arguments.dropFirst().first == OCRWorker.argument {
            _exit(CommandLine.arguments.count == 2 ? OCRWorker.runChild() : 1)
        }
        AirSnipAppController.notifyExistingInstanceAndExitIfDuplicate()

        let app = NSApplication.shared
        let delegate = AirSnipAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
