import AppKit
import Carbon
import SwiftUI
import AirSnipCore

private final class LongshotOverlayPanel: NSPanel {
    enum Kind { case border, preview, control, hint }
    private let kind: Kind

    init(_ kind: Kind, frame: NSRect, appearance: NSAppearance?) {
        self.kind = kind
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        ignoresMouseEvents = kind != .control
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        level = kind == .control || kind == .hint ? .init(rawValue: NSWindow.Level.statusBar.rawValue + 1) : .statusBar
        if kind == .border || kind == .hint { animationBehavior = .none }
        if kind == .border {
            setFrame(frame, display: false)
        } else {
            hasShadow = true
            self.appearance = appearance
        }
    }

    override var canBecomeKey: Bool { kind == .control || super.canBecomeKey }
    override var canBecomeMain: Bool { kind != .control && super.canBecomeMain }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        kind == .preview ? super.constrainFrameRect(frameRect, to: screen) : frameRect
    }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
public final class LongshotSessionController: ObservableObject {
    typealias FrameReader = @MainActor (_ measuringOffset: Bool) async throws -> LongshotCaptureSource.Frame
    typealias SourceFactory = @MainActor (NSScreen, ASRect, CGSize, WindowSnapCandidate?, Set<Int>) async throws -> LongshotFrameSource

    private typealias ScrollObservation = (result: LongshotStepResult, position: Double?, offset: Int?)

    private enum Lifecycle {
        case ready, running, finalizing, terminated
    }

    private enum SessionEnd {
        case copy, save(forceDialog: Bool), annotate, ocr, cancel, cleanup
    }

    @MainActor
    struct HotkeyBatch {
        enum Action {
            case toggleScroll, save, saveWithDialog, cancel, copy, undo, ocr
            var belongsToEditor: Bool { self == .copy || self == .undo }
        }

        private enum Rule {
            case plain, option, any, command, commandSave, noCommand

            func modifiers(for flags: NSEvent.ModifierFlags) -> HotkeyModifiers? {
                let commandOrControl = !flags.intersection([.command, .control]).isEmpty
                switch self {
                case .plain: return flags.intersection([.command, .control, .option, .shift]).isEmpty ? [] : nil
                case .option: return flags.contains(.option) ? .option : []
                case .any: return []
                case .command: return commandOrControl ? .command : nil
                case .noCommand: return commandOrControl ? nil : []
                case .commandSave:
                    guard commandOrControl else { return nil }
                    if flags.contains(.shift) { return [.command, .shift] }
                    return flags.contains(.option) ? [.command, .option] : .command
                }
            }
        }

        private typealias Key = (code: Int, carbon: HotkeyModifiers?, rule: Rule, action: Action)

        private static let keySpecs: [Key] = [
            (kVK_Space, [], .plain, .toggleScroll),
            (kVK_Return, [], .option, .save),
            (kVK_Return, .option, .option, .saveWithDialog),
            (kVK_ANSI_KeypadEnter, [], .option, .save),
            (kVK_ANSI_KeypadEnter, .option, .option, .saveWithDialog),
            (kVK_Escape, [], .any, .cancel),
            (kVK_ANSI_S, .command, .commandSave, .save),
            (kVK_ANSI_S, [.command, .shift], .commandSave, .saveWithDialog),
            (kVK_ANSI_S, [.command, .option], .commandSave, .saveWithDialog),
            (kVK_ANSI_C, .command, .command, .copy),
            (kVK_ANSI_Z, .command, .command, .undo),
            (kVK_ANSI_T, nil, .noCommand, .ocr),
        ]

        private static var nextID: UInt32 = 0
        private let keys: [(key: Key, id: UInt32?)]

        init() {
            // A queued Carbon event may reach the next session's handler.
            keys = Self.keySpecs.map { key in
                guard key.carbon != nil else { return (key, nil) }
                Self.nextID += 1
                return (key, Self.nextID)
            }
        }

        var registrations: [(id: UInt32, keyCode: Int, modifiers: HotkeyModifiers, action: Action)] {
            keys.compactMap { key, id in
                guard let id, let modifiers = key.carbon else { return nil }
                return (id, key.code, modifiers, key.action)
            }
        }

        func action(for id: UInt32) -> Action? {
            keys.first { $0.id == id }?.key.action
        }

        func action(for event: NSEvent, fromGlobal: Bool, editing: Bool, registered: Set<UInt32>) -> Action? {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard let (key, id) = keys.first(where: {
                $0.key.code == Int(event.keyCode) && $0.key.rule.modifiers(for: flags) == ($0.key.carbon ?? [])
            }) else { return nil }
            if editing, !fromGlobal, key.action.belongsToEditor,
               flags.intersection([.command, .control, .option]) == .command { return nil }
            if fromGlobal, let id, registered.contains(id),
               key.carbon?.contains(.command) != true || flags.contains(.command) { return nil }
            return key.action
        }
    }

    private struct TailRecovery {
        let endOffset: Int?
        let lastJoinedOffset: Int
        let lastJoinedPosition: Double?
    }

    @Published public private(set) var pixelWidth: Int = 0
    @Published public private(set) var pixelHeight: Int = 0
    @Published public private(set) var segmentCount: Int = 0
    @Published public private(set) var canUndo: Bool = false
    @Published public private(set) var statusHint: String = "" {
        didSet {
            if statusHint != oldValue { updateStatusHint() }
        }
    }
    static let previewCardPadding: CGFloat = 7

    struct PreviewSpec: Equatable {
        let frame: NSRect
        let thumbnailMaxWidth: Int
        let thumbnailMaxHeight: Int
    }

    private static func appKitViewportRect(screenFrame sFrame: NSRect, viewportTopDown: ASRect) -> NSRect {
        NSRect(
            x: sFrame.minX + CGFloat(viewportTopDown.minX),
            y: sFrame.maxY - CGFloat(viewportTopDown.maxY),
            width: CGFloat(viewportTopDown.width),
            height: CGFloat(viewportTopDown.height)
        )
    }

    static func previewSpec(
        screenFrame sFrame: NSRect, viewportTopDown: ASRect, backingScale: Double
    ) -> PreviewSpec? {
        let vpAppKit = appKitViewportRect(screenFrame: sFrame, viewportTopDown: viewportTopDown)
        let previewW: CGFloat = 156
        let previewH = min(max(200, vpAppKit.height), sFrame.height - 80)
        let previewX: CGFloat?
        if sFrame.maxX - vpAppKit.maxX >= previewW + 20 {
            previewX = vpAppKit.maxX + 12
        } else if vpAppKit.minX - sFrame.minX >= previewW + 20 {
            previewX = vpAppKit.minX - previewW - 12
        } else {
            previewX = nil
        }
        guard let previewX else { return nil }
        let effectiveScale = backingScale.isFinite && backingScale > 0 ? backingScale : 1.0
        let contentW = max(1, previewW - previewCardPadding * 2)
        let contentH = max(1, previewH - previewCardPadding * 2)
        let maxW = Int(min(426.0, max(1.0, ceil(Double(contentW) * effectiveScale))))
        let maxH = Int(min(2400.0, max(1.0, ceil(Double(contentH) * effectiveScale))))
        return PreviewSpec(
            frame: NSRect(x: previewX, y: vpAppKit.minY, width: previewW, height: previewH),
            thumbnailMaxWidth: maxW,
            thumbnailMaxHeight: maxH
        )
    }

    @Published public private(set) var thumbnailImage: CGImage?
    private var pendingThumbnail: Task<Void, Never>?
    private var lastThumbnailVersion: LongshotCanvas.ContentVersion?
    private let previewSpec: PreviewSpec?
    @Published public private(set) var isAutoScrolling: Bool = false
    @Published public private(set) var needsAccessibilityAuth: Bool = false
    @Published public private(set) var reachedBottom: Bool = false
    @Published public private(set) var scrollSpeed: LongshotScrollSpeed

    private let screen: NSScreen
    private let viewportTopDown: ASRect
    private let backingScale: Double
    private let frameSize: CGSize
    private let targetWindow: WindowSnapCandidate?
    private var config: AirSnipConfig
    private let autoStartRequested: Bool
    private var frameReader: FrameReader?

    private var canvas: LongshotCanvas?
    private var borderWindow: NSPanel?
    private var previewWindow: NSPanel?
    private var controlWindow: NSPanel?
    private var hintWindow: NSPanel?
    private var windowObservers: [NSObjectProtocol] = []
    private(set) var captureLoopTask: Task<Void, Never>?
    private var inputMonitors: [Any] = []
    private var lifecycle = Lifecycle.ready
    private static var hotkeyOwners: [ObjectIdentifier: ObjectIdentifier] = [:]
    private var installedHotkeyManager: GlobalHotkeyManager?

    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }
    var hasRecordingPermission = ScreenCaptureService.hasScreenCapturePermission
    var hasAccessibilityPermission = AccessibilityService.hasPermission
    var requestAccessibility = AccessibilityService.requestPermissionPrompt
    var openAccessibilitySettings = AccessibilityService.openSystemSettings
    var makeSource: SourceFactory = LongshotCaptureSource.init
    var excludedPinWindowIDs: Set<Int> = []
    var exportBuffer: (LongshotCanvas) -> LongshotOutput? = { $0.makeOutput() }
    var makeExportImage: (LongshotOutput) -> CGImage? = { $0.makeCGImage() }

    private var frameSource: LongshotFrameSource?
    private var scrollChanges: LongshotScrollChanges?
    let matches = LongshotMatchLane()
    private(set) var matchApplications = 0
    private var generation = UUID()
    private var needsSourceRebuild = true
    private var requiresExplicitResume = false
    @Published private(set) var exportOnly = false
    private var hasConfirmedFrame = false
    private var activationObserver: NSObjectProtocol?
    var activationNotifications = NSWorkspace.shared.notificationCenter
    var activatedBundleID: (Notification) -> String? = {
        ($0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
    }
    var uptime = { ProcessInfo.processInfo.systemUptime }
    var manualDelay: () async throws -> Void = { try await Task.sleep(nanoseconds: 100_000_000) }
    private var manualScrollUntil: TimeInterval = 0
    private var confirmedPosition: Double?
    private var originalPosition: Double?
    private var triedRestart = false
    @Published private var pendingScroll: Int?
    var undoAvailable: Bool { canUndo || pendingScroll != nil }
    private var recoveredAtHeight: Int?
    private var tailRecovery: TailRecovery?
    private var scrollGain = 1.0
    private var stepScale = 1.0

    public var onSpeedChanged: ((LongshotScrollSpeed) -> Void)?
    public var onFinishCopy: ((CGImage, Double) -> Void)?
    public var onFinishSave: ((CGImage, Double, Bool) -> Void)?
    public var onFinishEdit: ((CGImage, Double, NSScreen) -> Void)?
    public var onFinishOCR: ((CGImage) -> Void)?
    public var onCancel: (() -> Void)?

    public convenience init(
        screen: NSScreen,
        viewportTopDown: ASRect,
        initialCrop: PixelBufferRGBA,
        targetWindow: WindowSnapCandidate? = nil,
        config: AirSnipConfig,
        autoStartScroll: Bool = false
    ) {
        self.init(screen: screen, viewportTopDown: viewportTopDown, initialCrop: initialCrop,
                  targetWindow: targetWindow, config: config, autoStartScroll: autoStartScroll, frameReader: nil)
    }

    init(
        screen: NSScreen,
        viewportTopDown: ASRect,
        initialCrop: PixelBufferRGBA,
        targetWindow: WindowSnapCandidate?,
        config: AirSnipConfig,
        autoStartScroll: Bool,
        frameReader: FrameReader?
    ) {
        self.screen = screen
        self.viewportTopDown = viewportTopDown
        let scale = Double(screen.backingScaleFactor)
        self.backingScale = scale
        self.previewSpec = Self.previewSpec(
            screenFrame: screen.frame,
            viewportTopDown: viewportTopDown,
            backingScale: scale
        )
        self.frameSize = CGSize(width: initialCrop.width, height: initialCrop.height)
        self.targetWindow = targetWindow
        self.config = config
        self.scrollSpeed = config.longshotScrollSpeed
        self.autoStartRequested = autoStartScroll
        self.frameReader = frameReader
        self.pixelWidth = initialCrop.width
        self.pixelHeight = min(initialCrop.height, config.longshotMaxHeight)

        let stitchCanvas = LongshotCanvas(
            width: initialCrop.width,
            frameHeight: initialCrop.height,
            params: LongshotParams(minRatio: 0.84, minFixedRows: 8),
            maxHeight: config.longshotMaxHeight
        )
        stitchCanvas.seed(initialCrop)
        self.canvas = stitchCanvas
        self.updateThumbnailIfNeeded()
    }

    public func start() { start(globalInput: true) }

    func start(globalInput: Bool) {
        guard lifecycle == .ready else { return }
        lifecycle = .running
        setupWindows()
        installKeyMonitors(globalInput: globalInput)
        if autoStartRequested {
            beginAutoScrolling(initialDelayMs: 180)
        } else {
            startSessionLoop()
        }
    }

    public func stopAndCleanup() {
        finalizeSession(.cleanup)
    }

    private func stopObservingScroll() {
        scrollChanges?.stop()
        scrollChanges = nil
    }

    private func invalidateCapture() {
        stopObservingScroll()
        generation = UUID()
        captureLoopTask?.cancel()
        captureLoopTask = nil
        pendingScroll = nil
        manualScrollUntil = 0
    }

    private func releaseSessionResources() {
        invalidateCapture()
        if let installedHotkeyManager {
            let managerID = ObjectIdentifier(installedHotkeyManager)
            if Self.hotkeyOwners[managerID] == ObjectIdentifier(self) {
                Self.hotkeyOwners.removeValue(forKey: managerID)
                installedHotkeyManager.unregisterTransientHotKeys()
            }
            self.installedHotkeyManager = nil
        }
        inputMonitors.forEach(NSEvent.removeMonitor)
        inputMonitors.removeAll()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers.removeAll()
        removeActivationObserver()
        canvas = nil
        frameSource = nil
        frameReader = nil
        pendingThumbnail?.cancel()
        pendingThumbnail = nil
        lastThumbnailVersion = nil
        thumbnailImage = nil
        let panels = sessionPanels
        borderWindow = nil
        previewWindow = nil
        controlWindow = nil
        hintWindow = nil
        for panel in panels {
            panel.ignoresMouseEvents = true
        }
        for panel in panels {
            panel.close()
            panel.contentView = nil
        }
        isAutoScrolling = false
    }

    public func toggleAutoScroll() {
        guard lifecycle == .running, !exportOnly else { return }
        if isAutoScrolling {
            if pendingScroll == nil {
                pauseAutoScrolling()
            } else {
                // Let the wheel event already sent settle before taking the next command.
                stopObservingScroll()
                isAutoScrolling = false
                statusHint = ""
            }
        } else if pendingScroll != nil, captureLoopTask != nil {
            isAutoScrolling = true
        } else {
            beginAutoScrolling(initialDelayMs: 90)
        }
    }

    public func beginAutoScrolling(initialDelayMs: UInt64 = 90) {
        guard lifecycle == .running, !exportOnly else { return }
        guard !hasConfirmedFrame || pixelHeight < config.longshotMaxHeight else {
            stopAtHeightLimit()
            return
        }
        guard hasRecordingPermission() else { recordingUnavailable(); return }
        guard hasAccessibilityPermission() else {
            needsAccessibilityAuth = true
            isAutoScrolling = false
            _ = requestAccessibility()
            statusHint = L10n.tr("需辅助功能权限", "Accessibility required", in: config.language)
            startSessionLoop()
            return
        }
        needsAccessibilityAuth = false
        removeActivationObserver()
        reachedBottom = false
        isAutoScrolling = true
        statusHint = ""
        startSessionLoop(initialDelayMs: initialDelayMs)
    }

    public func pauseAutoScrolling(customHint: String? = nil) {
        guard lifecycle == .running, !exportOnly else { return }
        invalidateCapture()
        isAutoScrolling = false
        needsAccessibilityAuth = false
        removeActivationObserver()
        statusHint = customHint ?? ""
    }

    public func setScrollSpeed(_ speed: LongshotScrollSpeed) {
        guard lifecycle == .running, scrollSpeed != speed else { return }
        scrollSpeed = speed
        config.longshotScrollSpeed = speed
        onSpeedChanged?(speed)
    }

    public func cycleScrollSpeed() {
        setScrollSpeed(scrollSpeed.next)
    }

    public func openAccessibilityAuthorization() {
        guard lifecycle == .running, !exportOnly, needsAccessibilityAuth else { return }
        removeActivationObserver()
        activationObserver = activationNotifications.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.activatedBundleID(note) != "com.apple.systempreferences" else { return }
                self.recheckAccessibility()
            }
        }
        _ = requestAccessibility()
        openAccessibilitySettings()
    }

    private func removeActivationObserver() {
        if let activationObserver { activationNotifications.removeObserver(activationObserver) }
        activationObserver = nil
    }

    private func recheckAccessibility() {
        removeActivationObserver()
        guard lifecycle == .running, needsAccessibilityAuth, !exportOnly, hasAccessibilityPermission() else { return }
        needsAccessibilityAuth = false
        statusHint = ""
        if segmentCount == 0, !requiresExplicitResume, pixelHeight < config.longshotMaxHeight {
            needsSourceRebuild = true
            beginAutoScrolling()
        }
    }

    private func setupWindows() {
        let sFrame = screen.frame
        // Convert local top-down viewport rect to AppKit global coordinates
        let vpAppKit = Self.appKitViewportRect(screenFrame: sFrame, viewportTopDown: viewportTopDown)

        let appearance = windowAppearance
        let border = LongshotOverlayPanel(.border, frame: sFrame, appearance: appearance)
        border.contentView = LongshotFrameOverlayView(
            frame: NSRect(origin: .zero, size: sFrame.size),
            viewportInView: vpAppKit.offsetBy(dx: -sFrame.minX, dy: -sFrame.minY)
        )
        border.orderFrontRegardless()
        borderWindow = border

        // Preview on the right if there is room, otherwise on the left.
        if let previewSpec {
            let preview = LongshotOverlayPanel(.preview, frame: previewSpec.frame, appearance: appearance)
            preview.contentView = NSHostingView(rootView: LongshotPreviewCard(controller: self))
            preview.orderFrontRegardless()
            previewWindow = preview
        }

        // 3. Control bar window below (or above / cleanly inside bottom of) viewport, always respecting Dock & menu bar
        let vis = screen.visibleFrame
        let controls = FirstMouseHostingView(rootView: LongshotControlBarView(controller: self))
        // The row reserves its widest labels, so one measurement is enough for the entire session.
        let measuredSize = controls.fittingSize
        let idealSize = CGSize(width: ceil(measuredSize.width), height: max(42, ceil(measuredSize.height)))
        let barW = min(idealSize.width, vis.width)
        let scale = barW / idealSize.width
        let barH = ceil(idealSize.height * scale)
        if scale < 1 {
            controls.rootView.constrainedLayout = (idealSize, scale)
        }
        let inset = min(12, (vis.width - barW) / 2)
        let barX = min(max(vpAppKit.midX - barW / 2, vis.minX + inset), vis.maxX - barW - inset)
        let barY: CGFloat
        if vpAppKit.minY - barH - 10 >= vis.minY + 6 {
            barY = vpAppKit.minY - barH - 10
        } else if vpAppKit.maxY + 10 + barH <= vis.maxY - 6 {
            barY = vpAppKit.maxY + 10
        } else {
            barY = max(vis.minY + 14, vpAppKit.minY + 14)
        }

        let controlRect = NSRect(x: barX, y: min(barY, vis.maxY - barH), width: barW, height: barH)
        let control = LongshotOverlayPanel(.control, frame: controlRect, appearance: appearance)
        controls.sizingOptions = []
        control.contentView = controls
        control.orderFrontRegardless()
        controlWindow = control

        // Exclude the companion's ID from capture even before the first hint appears.
        hintWindow = LongshotOverlayPanel(.hint, frame: control.frame, appearance: appearance)
        if !statusHint.isEmpty { updateStatusHint() }

        let placementChanges = [NSApplication.didChangeScreenParametersNotification, ToastHUD.presentedFrameDidChange]
        windowObservers += placementChanges.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if name == NSApplication.didChangeScreenParametersNotification { self.stopObservingScroll() }
                    if !self.statusHint.isEmpty { self.updateStatusHint() }
                }
            }
        }
    }

    private func updateStatusHint() {
        guard let hintWindow, let controlWindow else { return }
        guard !statusHint.isEmpty else {
            hintWindow.orderOut(nil)
            hintWindow.contentView = nil
            return
        }

        let visible = screen.visibleFrame
        let controls = controlWindow.frame
        let width = min(controls.width, visible.width)
        let host = NSHostingView(rootView: LongshotHintBarView(message: statusHint, width: width))
        let height = ceil(host.fittingSize.height)
        host.sizingOptions = []

        let gap: CGFloat = 4
        let aboveStart = max(controls.maxY, visible.minY)
        var aboveEnd = visible.maxY
        var belowEnd = min(controls.minY, visible.maxY)
        let x = min(max(controls.midX - width / 2, visible.minX), visible.maxX - width)
        if let toast = ToastHUD.presentedFrame, toast.minX < x + width, toast.maxX > x {
            if toast.maxY > aboveStart { aboveEnd = min(aboveEnd, toast.minY) }
            let preferredBelow = NSRect(x: x, y: max(visible.minY, belowEnd - gap - height), width: width, height: height)
            if toast.intersects(preferredBelow) { belowEnd = min(belowEnd, toast.minY) }
        }

        let aboveRoom = aboveEnd - aboveStart
        let belowRoom = belowEnd - visible.minY
        let useAbove = aboveRoom >= height || (belowRoom < height && aboveRoom > belowRoom)
        let room = useAbove ? aboveRoom : belowRoom
        guard width > 0, height > 0, room > 0 else {
            hintWindow.orderOut(nil)
            return
        }
        let scale = min(1, room / height)
        let fittedSize = CGSize(width: width * scale, height: height * scale)
        if scale < 1 { host.rootView.constrainedLayout = (CGSize(width: width, height: height), scale) }
        let fittedX = x + (width - fittedSize.width) / 2
        let y = useAbove
            ? min(aboveStart + gap, aboveEnd - fittedSize.height)
            : max(visible.minY, belowEnd - gap - fittedSize.height)
        hintWindow.contentView = host
        hintWindow.setFrame(NSRect(origin: NSPoint(x: fittedX, y: y), size: fittedSize), display: true)
        hintWindow.order(.below, relativeTo: controlWindow.windowNumber)
    }

    var appLanguage: AppLanguage { config.language }
    var maximumPixelHeight: Int { config.longshotMaxHeight }

    private var windowAppearance: NSAppearance? {
        switch config.theme {
        case .follow: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    private static func ownsEditShortcuts(_ window: NSWindow?) -> Bool {
        window is KeyableBubblePanel || window is SettingsWindow
    }

    private func installKeyMonitors(globalInput: Bool) {
        // 1. Register Carbon session hotkeys so `Space`, `Enter`, `Esc`, `⌘S`, `⌘C`, `⌘Z` are reliably intercepted
        //    and consumed even when Chrome/Safari is focused (preventing browser PageDown / link click / Save Page As).
        let batch = HotkeyBatch()
        var registeredIDs = Set<UInt32>()
        if globalInput, let hotkeyManager = GlobalHotkeyManager.shared {
            func carbonSpecs() -> [(id: UInt32, keyCode: Int, modifiers: UInt32)] {
                let editing = NSApp.isActive && Self.ownsEditShortcuts(NSApp.keyWindow)
                return batch.registrations.filter { !editing || !$0.action.belongsToEditor }
                    .map { ($0.id, $0.keyCode, $0.modifiers.carbonFlags) }
            }

            installedHotkeyManager = hotkeyManager
            Self.hotkeyOwners[ObjectIdentifier(hotkeyManager)] = ObjectIdentifier(self)
            registeredIDs = hotkeyManager.registerTransientHotKeys(carbonSpecs()) { [weak self] id in
                guard let self, self.lifecycle == .running, registeredIDs.contains(id),
                      let action = batch.action(for: id) else { return }
                self.perform(action)
            }
            // A registered Carbon hotkey consumes the key before the local monitor can yield it.
            let center = NotificationCenter.default
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                         NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
                windowObservers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self, weak hotkeyManager] _ in
                    MainActor.assumeIsolated {
                        guard let self, let hotkeyManager,
                              Self.hotkeyOwners[ObjectIdentifier(hotkeyManager)] == ObjectIdentifier(self) else { return }
                        registeredIDs = hotkeyManager.updateTransientHotKeys(carbonSpecs())
                    }
                })
            }
        }

        let handleKey: (NSEvent, Bool) -> Bool = { [weak self] event, fromGlobal in
            guard let self, self.lifecycle == .running,
                  let action = batch.action(for: event, fromGlobal: fromGlobal,
                                            editing: !fromGlobal && Self.ownsEditShortcuts(event.window ?? NSApp.keyWindow),
                                            registered: registeredIDs) else { return false }
            self.perform(action)
            return true
        }

        let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handleKey(event, false) ? nil : event
        }
        if let local { inputMonitors.append(local) }
        guard globalInput else { return }
        let key = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            Task { @MainActor in _ = handleKey(event, true) }
        }
        let wheel = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated {
                self?.receiveWheel(delta: event.scrollingDeltaY, phase: event.phase, momentum: event.momentumPhase,
                                   tag: event.cgEvent?.getIntegerValueField(.eventSourceUserData))
            }
        }
        inputMonitors += [key, wheel].compactMap { $0 }
    }

    private func perform(_ action: HotkeyBatch.Action) {
        switch action {
        case .toggleScroll: toggleAutoScroll()
        case .save: finishAndSave()
        case .saveWithDialog: finishAndSave(forceDialog: true)
        case .cancel: cancel()
        case .copy: finishAndCopy()
        case .undo: undoLastSegment()
        case .ocr: finishAndOCR()
        }
    }

    func receiveWheel(delta: CGFloat, phase: NSEvent.Phase, momentum: NSEvent.Phase, tag: Int64?) {
        guard tag != AccessibilityService.syntheticScrollEventTag else { return }
        let continuous = !phase.isEmpty || !momentum.isEmpty
        guard abs(delta) > (continuous ? 0 : 0.5) else { return }
        receivedManualScroll()
    }

    func receivedManualScroll() {
        guard lifecycle == .running, !exportOnly, !requiresExplicitResume, pixelHeight < config.longshotMaxHeight else { return }
        if !hasConfirmedFrame, captureLoopTask != nil {
            isAutoScrolling = false
            needsAccessibilityAuth = false
            removeActivationObserver()
        } else if isAutoScrolling || pendingScroll != nil {
            pauseAutoScrolling()
        }
        manualScrollUntil = uptime() + 0.85
        if captureLoopTask == nil { startSessionLoop() }
    }

    private func recordingUnavailable() {
        guard hasConfirmedFrame else { cancel(); return }
        exportOnly = true
        removeActivationObserver()
        invalidateCapture()
        isAutoScrolling = false
        needsAccessibilityAuth = false
        statusHint = L10n.tr("仅可导出", "Export only", in: config.language)
        ToastHUD.show(L10n.tr("录屏权限不可用，仍可保存或复制已确认结果",
                              "Screen Recording unavailable. You can still save or copy confirmed content.", in: config.language),
                      kind: .warning, above: controlWindow)
    }

    private func startSessionLoop(initialDelayMs: UInt64 = 0) {
        guard lifecycle == .running, !exportOnly else { return }
        stopObservingScroll()
        captureLoopTask?.cancel()
        generation = UUID()
        let run = CaptureRun(session: self, generation: generation)
        let automatically = isAutoScrolling
        captureLoopTask = Task { @MainActor in
            await run.runCaptureLoop(automatically: automatically, initialDelayMs: initialDelayMs)
        }
    }

    /// Borrow the session only for synchronous reads or commits, never across a system request.
    @MainActor
    private final class CaptureRun {
        private typealias Frame = LongshotCaptureSource.Frame
        private typealias Source = LongshotFrameSource

        weak var session: LongshotSessionController?
        let generation: UUID

        init(session: LongshotSessionController, generation: UUID) {
            self.session = session
            self.generation = generation
        }

        private var current: LongshotSessionController {
            get throws {
                guard !Task.isCancelled, let session, session.generation == generation,
                      session.lifecycle == .running, !session.exportOnly else { throw CancellationError() }
                return session
            }
        }

        private func withSession<Value>(_ use: (LongshotSessionController) -> Value) throws -> Value {
            use(try current)
        }

        private func recordingSession() throws -> LongshotSessionController {
            let session = try current
            guard session.hasRecordingPermission() else {
                session.recordingUnavailable()
                throw CancellationError()
            }
            return session
        }

        func runCaptureLoop(automatically: Bool, initialDelayMs: UInt64) async {
            defer {
                if let session, session.generation == generation {
                    session.captureLoopTask = nil
                    // A wheel can arrive after the last manual read but before its task retires.
                    if !session.isAutoScrolling, !session.requiresExplicitResume, session.hasConfirmedFrame,
                       session.pixelHeight < session.maximumPixelHeight, session.uptime() < session.manualScrollUntil {
                        session.startSessionLoop()
                    }
                }
            }
            do {
                try await Task.sleep(nanoseconds: initialDelayMs * 1_000_000)
                _ = try recordingSession()
                let source = try await prepareSource()
                if automatically, let source, try current.isAutoScrolling {
                    source.positionCursor()
                    try await Task.sleep(nanoseconds: 55_000_000)
                }
                if try !current.hasConfirmedFrame {
                    let frame = try await initialFrame(from: source)
                    let session = try current
                    session.canvas?.seed(context: frame.context)
                    session.confirmedPosition = frame.position
                    session.originalPosition = frame.position
                    session.hasConfirmedFrame = true
                    session.refreshPreview()
                    if session.pixelHeight >= session.maximumPixelHeight {
                        session.stopAtHeightLimit()
                        return
                    }
                } else if try automatically || current.requiresExplicitResume {
                    guard try await resumeAtVerifiedPosition(source) else { return }
                }
                try current.requiresExplicitResume = false
                if automatically, let source, try current.isAutoScrolling {
                    try await runAutomaticScroll(source)
                } else {
                    try await followManualScroll(source)
                }
            } catch is CancellationError {
                return
            } catch {
                guard let session = try? recordingSession() else { return }
                if case LongshotCaptureSource.Failure.targetChanged = error {
                    session.pause("目标窗口已变化，请重新框选", "Window changed. Select it again.")
                } else {
                    session.pause("暂时无法读取画面", "Could not read the selected area")
                }
            }
        }

        private func prepareSource() async throws -> Source? {
            let make: () async throws -> Source
            do {
                let session = try current
                if session.frameReader != nil { return nil }
                if !session.needsSourceRebuild, let source = session.frameSource { return source }
                let excluded = session.currentOwnWindowIDs().union(session.excludedPinWindowIDs)
                make = { [factory = session.makeSource, screen = session.screen, viewport = session.viewportTopDown,
                          size = session.frameSize, target = session.targetWindow] in
                    try await factory(screen, viewport, size, target, excluded)
                }
            }
            let source = try await make()
            let session = try current
            session.frameSource = source
            session.needsSourceRebuild = false
            return source
        }

        private func retryFrames(
            from source: Source?, delays: [UInt64], measuringOffset: Bool = false,
            firstDeadline: ContinuousClock.Instant? = nil, accepting inspect: (Frame, Bool) async throws -> Bool = { _, _ in true }
        ) async throws -> Frame? {
            for (attempt, delay) in delays.enumerated() {
                if attempt == 0, let firstDeadline { try await ContinuousClock().sleep(until: firstDeadline) }
                else { try await Task.sleep(nanoseconds: delay * 1_000_000) }
                if let frame = try await capture(from: source, measuringOffset: measuringOffset),
                   try await inspect(frame, attempt == delays.count - 1) { return frame }
            }
            return nil
        }

        private func initialFrame(from source: Source?) async throws -> Frame {
            guard let frame = try await retryFrames(from: source, delays: [0, 90, 180, 320])
            else { throw LongshotCaptureSource.Failure.frameUnavailable }
            return frame
        }

        private func capture(from source: Source?, measuringOffset: Bool = false, probing: Bool = false) async throws -> Frame? {
            let lane = try current.matches
            return try await lane.withSlot {
                let reader = try current.frameReader
                do {
                    let frame: Frame?
                    if let reader { frame = try await reader(measuringOffset) }
                    else if probing { frame = try await source?.probeScroll() }
                    else { frame = try await source?.capture(measuringOffset: measuringOffset) }
                    let size = try current.frameSize
                    guard let frame, frame.context.selection.width == Int(size.width),
                          frame.context.selection.height == Int(size.height) else {
                        throw LongshotCaptureSource.Failure.frameUnavailable
                    }
                    return frame
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // A late failure cannot pause or revoke the current session.
                    _ = try recordingSession()
                    if case LongshotCaptureSource.Failure.targetChanged = error { throw error }
                    return nil
                }
            }
        }

        private func runAutomaticScroll(_ source: Source) async throws {
            defer { if session?.generation == generation { session?.stopObservingScroll() } }
            var attemptedObservation = false
            var stationary: (since: TimeInterval, count: Int)?
            while try current.isAutoScrolling {
                if try withSession({ $0.controlWindow?.frame.contains($0.pointerLocation()) == true }) {
                    try current.stopObservingScroll()
                    attemptedObservation = false
                    try await Task.sleep(nanoseconds: 90_000_000)
                    continue
                }
                let pending = try current.pendingScroll
                let points = try pending ?? current.scrollStep(source)
                if pending == nil {
                    try await source.rememberScrollAnchor(includeViewport: current.segmentCount == 0)
                    let session = try current
                    guard session.isAutoScrolling else { return }
                    if !attemptedObservation {
                        session.scrollChanges = source.observeScrollChanges()
                        attemptedObservation = true
                    }
                    session.scrollChanges?.arm()
                    guard source.postScroll(points) else { throw LongshotCaptureSource.Failure.targetChanged }
                    session.pendingScroll = points
                }
                let delays = [try current.scrollSpeed.settleMilliseconds, 75, 150, 260]
                let deadline = ContinuousClock.now.advanced(by: .milliseconds(delays[0]))
                if let changes = try current.scrollChanges, await changes.wait(until: deadline),
                   try await !probeScrollMovement(source, points: points, before: deadline) {
                    try current.stopObservingScroll()
                }
                // Even after AX moves, newly exposed rows can still be placeholders.
                // A wake can validate the stream, but only a settled frame supplies pixels.
                let scanned = try await observeScroll(source, delays: delays, firstDeadline: deadline)
                guard let observation = try await settleTail(after: scanned, source: source) else { return }

                // Pausing lets an already-posted step confirm, but must not send another wheel event.
                if try !current.isAutoScrolling {
                    let session = try current
                    session.pendingScroll = nil
                    session.captureLoopTask = nil
                    if observation.result == .limitReached { session.stopAtHeightLimit() }
                    return
                }

                switch observation.result {
                case .appended(let offset, _), .revisited(let offset):
                    let session = try current
                    session.pendingScroll = nil
                    stationary = nil
                    if (observation.position ?? 0) < 0.9999 {
                        let gain = Double(offset) / session.backingScale / Double(points)
                        session.scrollGain = max(0.5, min(4, gain))
                    }
                case .still:
                    let session = try current
                    session.pendingScroll = nil
                    if source.isAtEnd(observation.position) {
                        session.stopWhenStill(atEnd: true)
                        return
                    }
                    let now = ProcessInfo.processInfo.systemUptime
                    let streak = (since: stationary?.since ?? now, count: (stationary?.count ?? 0) + 1)
                    stationary = streak
                    guard streak.count >= 3, now - streak.since >= 1.1 else { continue }
                    if session.tailRecovery != nil {
                        session.stopIncomplete(tail: true)
                        return
                    }
                    if session.segmentCount == 0 && source.tryAnotherScrollPoint() {
                        source.positionCursor()
                        stationary = nil
                        continue
                    }
                    session.stopWhenStill(atEnd: false)
                    return
                case .limitReached:
                    try current.stopAtHeightLimit()
                    return
                case .failed:
                    guard try await recoverScroll(source, after: observation, points: points) else { return }
                    stationary = nil
                }
            }
        }

        private func settleTail(after observation: ScrollObservation, source: Source) async throws -> ScrollObservation? {
            do {
                let session = try current
                guard session.isAutoScrolling, observation.result == .failed, source.isAtEnd(observation.position)
                else { return observation }
                session.pendingScroll = nil
                if source.isAtEnd(session.confirmedPosition), session.canvas?.isAtCapturedEnd == true, observation.offset == 0 {
                    session.stopWhenStill(atEnd: true)
                    return nil
                }
                guard session.tailRecovery == nil else { return observation }
                // Keep this recovery active across any rollback; the same tail gets only one extra frame.
                session.rememberIncompleteTail(observation)
            }
            let tail = try await observeScroll(source, delays: [150])
            let session = try current
            let capturedEnd = source.isAtEnd(tail.position) && session.canvas?.isAtCapturedEnd == true
            guard tail.result != .failed, tail.result != .still || capturedEnd || session.tailRecovery == nil
            else { return observation }
            if session.isAutoScrolling, tail.result != .limitReached, capturedEnd {
                session.stopWhenStill(atEnd: true)
                return nil
            }
            return tail
        }

        private func observeScroll(
            _ source: Source, delays: [UInt64], reconnectEarlier: Bool = false, firstDeadline: ContinuousClock.Instant? = nil
        ) async throws -> ScrollObservation {
            var last: ScrollObservation = (.failed, nil, nil)
            _ = try await retryFrames(from: source, delays: delays, measuringOffset: true, firstDeadline: firstDeadline) { frame, final in
                if try current.segmentCount == 0, source.hasInnerViewportAnchor, frame.measurement?.viewportRows == nil, !final {
                    return false
                }
                let position = try current.confirmedPosition
                var result = try await processFrame(frame, automatic: true, verifyStationary: final)
                if result == .failed, reconnectEarlier, final, let step = try await reconnect(frame) { result = step }
                let session = try current
                let movement = session.canvas?.unstitchedOffset ?? frame.measurement?.offset
                switch result {
                case .appended, .revisited, .limitReached:
                    source.confirmViewport(from: frame, previousPosition: position)
                    session.updateTailRecovery(position: frame.position, source: source)
                    last = (result, frame.position, movement)
                    return true
                case .still:
                    if frame.measurement?.offset == 0, session.updateTailRecovery(position: frame.position, source: source) {
                        session.confirmedPosition = frame.position
                    } else if session.hasChangedPosition(frame.position)
                        || (source.isAtEnd(frame.position) && session.canvas?.isAtCapturedEnd != true) {
                        result = .failed
                    }
                case .failed:
                    break
                }
                last = (result, frame.position, movement)
                return false
            }
            return last
        }

        private func probeScrollMovement(
            _ source: Source, points: Int, before deadline: ContinuousClock.Instant
        ) async throws -> Bool {
            let (expected, position) = try withSession {
                (Int((Double(points) * $0.backingScale * $0.scrollGain).rounded()), $0.confirmedPosition)
            }
            // A redraw or a partially animated wheel step isn't confirmed movement.
            guard ContinuousClock.now < deadline,
                  let frame = try await capture(from: source, measuringOffset: true, probing: true),
                  ContinuousClock.now < deadline, try current.scrollChanges?.isObserving == true,
                  let moved = frame.measurement, abs(moved.offset - expected) <= 1, moved.offset > 0,
                  let newPosition = frame.position, newPosition != position, !source.isAtEnd(newPosition)
            else { return false }
            return !source.hasInnerViewportAnchor || moved.viewportRows != nil
        }

        private func recoverScroll(_ source: Source, after observation: ScrollObservation, points: Int) async throws -> Bool {
            let rollback = try withSession { session -> (wheel: Int, preferWheel: Bool)? in
                session.pendingScroll = nil
                session.stopObservingScroll()
                guard session.recoveredAtHeight != session.pixelHeight else { return nil }
                session.recoveredAtHeight = session.pixelHeight
                let reverse = observation.offset.flatMap { $0 == 0 ? nil : session.wheelPoints(for: -$0) } ?? -points
                return (reverse, session.tailRecovery != nil)
            }
            var recovered = false
            if let rollback {
                recovered = try await recoverLastPosition(source, reverse: rollback.wheel, preferWheel: rollback.preferWheel)
                if recovered { try withSession { $0.stepScale = max(0.12, $0.stepScale * 0.5) } }
            }
            do {
                let session = try current
                if !session.isAutoScrolling {
                    session.captureLoopTask = nil
                    return false
                }
                if session.pixelHeight >= session.maximumPixelHeight {
                    session.stopAtHeightLimit()
                    return false
                }
                if recovered { return true }
                if session.tailRecovery != nil {
                    session.stopIncomplete(tail: true)
                    return false
                }
            }
            if try await restartFromStart(source) { return true }
            try current.stopIncomplete(tail: false)
            return false
        }

        private func restore(_ source: Source, to position: Double?) async throws -> Bool {
            guard let position else { return false }
            let restored = await source.restorePosition(position)
            _ = try current
            return restored
        }

        private func recoverLastPosition(_ source: Source, reverse: Int, preferWheel: Bool) async throws -> Bool {
            let restored = preferWheel ? false : try await restore(source, to: current.confirmedPosition)
            guard try current.isAutoScrolling, restored || source.postScroll(reverse) else { return false }
            let result = try await observeScroll(source, delays: [100, 140, 260], reconnectEarlier: true)
            switch result.result {
            case .still, .appended, .revisited: return true
            case .limitReached: return false
            case .failed:
                if source.isAtEnd(result.position) { try current.rememberIncompleteTail(result) }
                return false
            }
        }

        private func restartFromStart(_ source: Source) async throws -> Bool {
            let offset = try withSession { session -> Int? in
                guard !session.triedRestart, let canvas = session.canvas else { return nil }
                session.triedRestart = true
                return canvas.viewportOffset + (canvas.unstitchedOffset ?? 0)
            }
            guard let offset else { return false }
            if offset != 0, try !source.postScroll(current.wheelPoints(for: -offset)) { return false }
            var first = try await restartFrame(from: source)
            if first == nil, try await restore(source, to: current.originalPosition) {
                source.positionCursor()
                first = try await restartFrame(from: source)
            }
            if first == nil, let nearby = try await capture(from: source) {
                if try await matchesStart(nearby, in: source) {
                    first = nearby
                } else if let correction = try await match(commit: false, { $0.offsetFromStart(in: nearby.context) }), correction != 0 {
                    guard try current.isAutoScrolling, try source.postScroll(current.wheelPoints(for: -correction)) else { return false }
                    first = try await restartFrame(from: source)
                }
            }
            guard let first else { return false }

            let session = try current
            guard let previous = session.canvas else { return false }
            let canvas = LongshotCanvas(width: previous.width, frameHeight: previous.frameHeight,
                                        params: previous.params, maxHeight: previous.maxHeight)
            canvas.seed(context: first.context)
            session.canvas = canvas
            session.confirmedPosition = first.position
            session.recoveredAtHeight = nil
            session.stepScale = min(session.stepScale, 0.5)
            source.resetScrollAnchor()
            session.setHint("正在从头重截", "Restarting from the original selection")
            session.refreshPreview()
            return true
        }

        private func restartFrame(from source: Source) async throws -> Frame? {
            try await retryFrames(from: source, delays: [try current.scrollSpeed.settleMilliseconds, 90, 180, 320]) { frame, _ in
                try await self.matchesStart(frame, in: source)
            }
        }

        private func resumeAtVerifiedPosition(_ source: Source?) async throws -> Bool {
            let frame = try await initialFrame(from: source)
            if try await reconnect(frame) != nil { return true }
            if let source, try await restore(source, to: current.confirmedPosition),
               try await retryFrames(from: source, delays: [130, 200, 300], accepting: { frame, _ in
                   try await self.reconnect(frame) != nil
               }) != nil { return true }
            try current.pause("无法确认当前位置，请重新框选", "Could not confirm this position. Select again.")
            return false
        }

        private func computeMatch<Value>(_ compute: @escaping (LongshotCanvas) -> Value)
            async throws -> (LongshotCanvas, Value) {
            let (lane, snapshot) = try withSession { ($0.matches, $0.canvas?.matchSnapshot()) }
            guard let snapshot else { throw CancellationError() }
            let result = try await lane.run { compute(snapshot) }
            return (snapshot, result)
        }

        private func match<Value>(commit: Bool = true, _ compute: @escaping (LongshotCanvas) -> Value) async throws -> Value {
            let (snapshot, result) = try await computeMatch(compute)
            let session = try recordingSession()
            if commit {
                session.canvas = snapshot
                session.matchApplications += 1
            }
            return result
        }

        private func matchesStart(_ frame: Frame, in source: Source) async throws -> Bool {
            let position = try current.originalPosition
            let agrees = source.positionTracksViewport && position != nil && position == frame.position
            return try await match(commit: false) { $0.isAtStart(context: frame.context, positionMatches: agrees) }
        }

        private func reconnect(_ frame: Frame) async throws -> LongshotStepResult? {
            let unchanged = try current.isConfirmedPosition(frame.position)
            let step = try await match { $0.reconnect(context: frame.context, positionIsUnchanged: unchanged) }
            let session = try current
            guard step != .failed, step != .still || !session.hasChangedPosition(frame.position) else { return nil }
            session.accept(step, position: frame.position)
            if step == .limitReached { session.stopAtHeightLimit() }
            session.pendingScroll = nil
            return step
        }

        private func processFrame(
            _ frame: Frame, automatic: Bool, verifyStationary: Bool = false
        ) async throws -> LongshotStepResult {
            let (refresh, measure, preserveEnd) = try withSession { session in
                let measure = frame.measurement.flatMap {
                    $0.offset != 0 || (verifyStationary && frame.position == nil) ? $0 : nil
                } ?? (session.isConfirmedPosition(frame.position) ? LongshotScrollMeasurement(offset: 0) : nil)
                let preserveEnd = automatic && session.frameSource?.isAtEnd(session.confirmedPosition) == true
                    && session.frameSource?.isAtEnd(frame.position) == true
                return (!session.hasChangedPosition(frame.position), measure, preserveEnd)
            }
            let (snapshot, step) = try await computeMatch {
                $0.push(context: frame.context, downwardOnly: automatic, refreshStationaryFrame: refresh,
                        measurement: measure, preserveVerifiedEnd: preserveEnd)
            }
            let session = try recordingSession()
            session.canvas = snapshot
            session.matchApplications += 1
            session.accept(step, position: frame.position)
            return step
        }

        private func followManualScroll(_ source: Source?) async throws {
            while try withSession({ $0.uptime() < $0.manualScrollUntil }) {
                let delay = try current.manualDelay
                try await delay()
                guard try withSession({ $0.uptime() < $0.manualScrollUntil }) else { return }
                guard let frame = try await capture(from: source) else { continue }
                let step = try await processFrame(frame, automatic: false)
                let session = try current
                switch step {
                case .appended, .revisited:
                    session.pendingScroll = nil
                    session.statusHint = ""
                case .still:
                    break
                case .failed:
                    session.setHint("拼接中断，可继续或保留结果", "Stitching stopped. Resume or keep the result.")
                case .limitReached:
                    session.stopAtHeightLimit()
                    return
                }
            }
        }
    }

    private func scrollStep(_ source: LongshotFrameSource) -> Int {
        guard let canvas else { return 1 }
        let body = min(source.selectedBodyHeight, canvas.frameHeight - canvas.headerHeight - canvas.footerHeight)
        let points = Double(body) / backingScale
        if canvas.segmentCount == 0 {
            return max(1, Int(min(16, points * 0.20) * stepScale))
        }
        let step = min(220, points * scrollSpeed.viewportStepFraction * 0.75 / max(1, scrollGain))
        return max(1, Int(step * stepScale))
    }

    private func rememberIncompleteTail(_ observation: ScrollObservation) {
        guard tailRecovery == nil, let canvas else { return }
        let endOffset = observation.offset.flatMap { $0 > 0 ? canvas.viewportOffset + $0 : nil }
        tailRecovery = TailRecovery(endOffset: endOffset, lastJoinedOffset: canvas.viewportOffset,
                                    lastJoinedPosition: confirmedPosition)
    }

    @discardableResult
    private func updateTailRecovery(position: Double?, source: LongshotFrameSource) -> Bool {
        guard let tailRecovery, let canvas, let position, source.positionTracksViewport else { return false }
        let movedPastEnd = tailRecovery.endOffset.map { canvas.viewportOffset >= $0 && position < 1 } ?? false
        let extentGrew = tailRecovery.lastJoinedPosition.map { lastPosition in
            guard canvas.viewportOffset >= tailRecovery.lastJoinedOffset else { return false }
            if let originalPosition, originalPosition < lastPosition {
                return Double(canvas.viewportOffset - 1) * (lastPosition - originalPosition)
                    > Double(tailRecovery.lastJoinedOffset) * (position - originalPosition)
            }
            return position < lastPosition
        } ?? false
        guard movedPastEnd || extentGrew else { return false }
        self.tailRecovery = nil
        return true
    }

    private func hasChangedPosition(_ position: Double?) -> Bool {
        guard let confirmedPosition, let position else { return false }
        return abs(position - confirmedPosition) > 0.000_001
    }

    private func isConfirmedPosition(_ position: Double?) -> Bool {
        guard let confirmedPosition, let position else { return false }
        return position == confirmedPosition
    }

    private func wheelPoints(for pixelOffset: Int) -> Int {
        Int((Double(pixelOffset) / (backingScale * scrollGain)).rounded(.awayFromZero))
    }

    private func accept(_ step: LongshotStepResult, position: Double?) {
        switch step {
        case .appended, .limitReached:
            confirmedPosition = position
            reachedBottom = false
            refreshPreview()
        case .revisited:
            confirmedPosition = position
        case .still:
            invalidateThumbnail()
        case .failed:
            break
        }
    }

    private func updateThumbnailIfNeeded() {
        guard let previewSpec, let canvas else { return }
        let version = canvas.contentVersion
        guard version != lastThumbnailVersion else { return }
        lastThumbnailVersion = version
        thumbnailImage = canvas.makeThumbnail(
            maxWidth: previewSpec.thumbnailMaxWidth,
            maxHeight: previewSpec.thumbnailMaxHeight
        )
    }

    private func invalidateThumbnail() {
        guard previewSpec != nil, let canvas, canvas.contentVersion != lastThumbnailVersion else { return }
        guard pendingThumbnail == nil else { return }
        pendingThumbnail = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self else { return }
            self.pendingThumbnail = nil
            self.updateThumbnailIfNeeded()
        }
    }

    private func refreshPreview() {
        guard let canvas else { return }
        pixelHeight = canvas.totalHeight
        segmentCount = canvas.segmentCount
        canUndo = canvas.canUndo
        pendingThumbnail?.cancel()
        pendingThumbnail = nil
        updateThumbnailIfNeeded()
    }

    private func setHint(_ chinese: String, _ english: String) {
        statusHint = L10n.tr(chinese, english, in: config.language)
    }

    private func pause(_ chinese: String, _ english: String) {
        pauseAutoScrolling(customHint: L10n.tr(chinese, english, in: config.language))
    }

    private func stopAtHeightLimit() {
        pause("已达高度上限", "Height limit reached")
    }

    private func stopWhenStill(atEnd: Bool) {
        canvas?.includeVisibleTail(positionAtRegionEnd: atEnd)
        refreshPreview()
        if pixelHeight >= maximumPixelHeight {
            stopAtHeightLimit()
            return
        }
        reachedBottom = atEnd
        if atEnd { pause("已到末尾", "Reached the end") }
        else { pause("未检测到继续滚动", "The selected area did not scroll") }
    }

    private func stopIncomplete(tail: Bool) {
        if tail {
            pause("末尾未接上，已保留结果", "Could not capture the end. Captured result kept.")
        } else {
            pendingScroll = nil
            pause("长截图未完成，已保留结果", "Long screenshot incomplete. Captured result kept.")
        }
    }

    public func undoLastSegment() {
        guard lifecycle == .running else { return }
        removeActivationObserver()
        needsAccessibilityAuth = false
        guard undoAvailable else { return }
        if pendingScroll != nil {
            requiresExplicitResume = true
            pauseAutoScrolling()
        } else if isAutoScrolling || captureLoopTask != nil { pauseAutoScrolling() }
        guard let canvas, canvas.undoLast() else { return }
        reachedBottom = false
        refreshPreview()
        if !exportOnly { statusHint = "" }
    }

    private var sessionPanels: [NSPanel] {
        [borderWindow, previewWindow, controlWindow, hintWindow].compactMap { $0 }
    }

    private func currentOwnWindowIDs() -> Set<Int> {
        Set(sessionPanels.map(\.windowNumber).filter { $0 > 0 })
    }

    private func exportCurrentCanvasCGImage() -> CGImage? {
        // Before the first live frame the canvas holds the height-limited initial crop.
        // Once confirmed, the same path exports only the current stitched result.
        guard let canvas, let pixels = exportBuffer(canvas) else { return nil }
        return makeExportImage(pixels)
    }

    private func finalizeSession(_ end: SessionEnd) {
        guard lifecycle == .ready || lifecycle == .running else { return }
        let deliver: ((CGImage) -> Void)?
        switch end {
        case .copy:
            deliver = { [onFinishCopy, backingScale] in onFinishCopy?($0, backingScale) }
        case .save(let forceDialog):
            deliver = { [onFinishSave, backingScale] in onFinishSave?($0, backingScale, forceDialog) }
        case .annotate:
            deliver = { [onFinishEdit, backingScale, screen] in onFinishEdit?($0, backingScale, screen) }
        case .ocr:
            deliver = { [onFinishOCR] in onFinishOCR?($0) }
        case .cancel, .cleanup:
            deliver = nil
        }
        if deliver != nil, borderWindow != nil, targetWindow != nil, !hasConfirmedFrame {
            setHint("正在读取选区画面", "Reading the selected area")
            return
        }
        let previous = lifecycle
        lifecycle = .finalizing

        let image: CGImage?
        if deliver != nil {
            invalidateCapture()
            guard let output = exportCurrentCanvasCGImage() else {
                requiresExplicitResume = true
                isAutoScrolling = false
                if !exportOnly { statusHint = L10n.tr("可重试", "Retry", in: config.language) }
                lifecycle = previous
                ToastHUD.show(L10n.tr("长截图导出失败，结果已保留，可重试",
                                      "Long screenshot export failed. Result kept. Try again.", in: config.language),
                              kind: .warning, above: controlWindow)
                return
            }
            image = output
        } else { image = nil }
        let cancelCallback = onCancel
        onFinishCopy = nil
        onFinishSave = nil
        onFinishEdit = nil
        onFinishOCR = nil
        onCancel = nil
        onSpeedChanged = nil

        releaseSessionResources()
        lifecycle = .terminated
        if let deliver, let image {
            deliver(image)
        } else if case .cleanup = end {
            return
        } else {
            cancelCallback?()
        }
    }

    public func finishAndCopy() {
        finalizeSession(.copy)
    }

    public func finishAndSave(forceDialog: Bool = false) {
        finalizeSession(.save(forceDialog: forceDialog))
    }

    public func finishAndAnnotate() {
        finalizeSession(.annotate)
    }

    public func finishAndOCR() {
        finalizeSession(.ocr)
    }

    public func cancel() {
        finalizeSession(.cancel)
    }
}

private final class LongshotFrameOverlayView: NSView {
    let viewportInView: NSRect

    init(frame: NSRect, viewportInView: NSRect) {
        self.viewportInView = viewportInView
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // Subtle outside dim while leaving viewport 100% clear
        ctx.saveGState()
        let path = CGMutablePath()
        path.addRect(bounds)
        path.addRect(viewportInView)
        ctx.addPath(path)
        ctx.clip(using: .evenOdd)
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.28))
        ctx.fill(bounds)
        ctx.restoreGState()

        // Crisp dual-contrast neutral border outside viewport (legible on both dark & light pages)
        let outerRim = viewportInView.insetBy(dx: -2.0, dy: -2.0)
        ctx.setStrokeColor(CGColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 0.72))
        ctx.setLineWidth(2.0)
        ctx.stroke(outerRim)

        let innerRim = viewportInView.insetBy(dx: -0.75, dy: -0.75)
        ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.96))
        ctx.setLineWidth(1.5)
        ctx.stroke(innerRim)
    }
}

private struct LongshotPreviewCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var controller: LongshotSessionController

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        ZStack {
            if let cg = controller.thumbnailImage {
                Image(decorative: cg, scale: 1.0)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(p.cardBorder, lineWidth: 1)
                    )
            }
        }
        .padding(LongshotSessionController.previewCardPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(p.cardBg.opacity(0.97))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(p.cardBorder, lineWidth: 1)
        )
    }
}

private struct LongshotHintBarView: View {
    @Environment(\.colorScheme) private var colorScheme
    let message: String
    let width: CGFloat
    var constrainedLayout: (idealSize: CGSize, scale: CGFloat)? = nil

    var body: some View {
        MagpieCard(cornerRadius: 10.5) {
            Text(verbatim: message)
                .font(.system(size: 11))
                .foregroundStyle(MagpiePalette(colorScheme: colorScheme).inkSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
        }
        .frame(width: width)
        .scaledToFitPanel(constrainedLayout)
    }
}

private extension View {
    func scaledToFitPanel(_ layout: (idealSize: CGSize, scale: CGFloat)?) -> some View {
        frame(width: layout?.idealSize.width, height: layout?.idealSize.height)
            .scaleEffect(layout?.scale ?? 1)
            .frame(width: layout.map { $0.idealSize.width * $0.scale },
                   height: layout.map { $0.idealSize.height * $0.scale })
    }
}

private struct LongshotBarPillStyle: ButtonStyle {
    var role: Role = .secondary
    @Environment(\.isEnabled) private var isEnabled

    enum Role { case secondary, activeThumb, warning, primary }

    func makeBody(configuration: Configuration) -> some View {
        InnerBarPill(configuration: configuration, role: role, isEnabled: isEnabled)
    }

    private struct InnerBarPill: View {
        @Environment(\.colorScheme) private var colorScheme
        let configuration: Configuration
        let role: Role
        let isEnabled: Bool
        @State private var isHovered = false

        var body: some View {
            let p = MagpiePalette(colorScheme: colorScheme)
            let colors: (fg: Color, bg: Color) = {
                switch role {
                case .primary: return (p.solidBtnFg, p.solidBtnBg.opacity(configuration.isPressed ? 0.82 : (isHovered ? 0.90 : 1)))
                case .activeThumb: return (p.inkPrimary, p.segmentedThumb)
                case .warning: return (p.statusWarn, p.statusWarn.opacity(configuration.isPressed ? 0.24 : 0.14))
                case .secondary: return (p.inkPrimary, isHovered ? p.navActivePill : p.segmentedTrack)
                }
            }()
            let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

            configuration.label
                .font(.system(size: 11.5, weight: role == .primary || role == .activeThumb ? .semibold : .medium))
                .foregroundStyle(colors.fg)
                .padding(.horizontal, 8.5)
                .frame(height: 25)
                .background(shape.fill(colors.bg))
                .overlay {
                    if role == .activeThumb { shape.strokeBorder(p.segmentedThumbBorder, lineWidth: 0.85) }
                }
                .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
                .opacity(isEnabled ? 1.0 : 0.38)
                .onHover { isHovered = $0 }
        }
    }
}

struct LongshotControlBarView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var controller: LongshotSessionController
    var constrainedLayout: (idealSize: CGSize, scale: CGFloat)? = nil

    private func statusDotColor(palette p: MagpiePalette) -> Color {
        if controller.needsAccessibilityAuth {
            return p.statusWarn
        }
        if controller.isAutoScrolling {
            return p.statusOk
        }
        return p.inkSecondary
    }

    private var autoScrollButtonLabel: String {
        let l = controller.appLanguage
        if controller.isAutoScrolling {
            return L10n.tr("暂停", "Pause", in: l)
        }
        if controller.segmentCount > 0 && !controller.reachedBottom {
            return L10n.tr("继续", "Resume", in: l)
        }
        return startButtonLabel
    }

    private var startButtonLabel: String {
        L10n.tr("自动翻页", "Auto-Scroll", in: controller.appLanguage)
    }

    private func reservedLabel(_ title: String, sizingTo widestTitle: String) -> some View {
        ZStack {
            Text(verbatim: widestTitle).hidden().accessibilityHidden(true)
            Text(verbatim: title)
        }
        .lineLimit(1)
    }

    private func pill<Label: View>(
        _ role: LongshotBarPillStyle.Role = .secondary, action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Button(action: action, label: label)
            .buttonStyle(LongshotBarPillStyle(role: role))
            .fixedSize(horizontal: true, vertical: false)
    }

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let l = controller.appLanguage

        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor(palette: p))
                    .frame(width: 6.5, height: 6.5)
                ZStack(alignment: .leading) {
                    Text("\(controller.pixelWidth) × \(controller.maximumPixelHeight)").hidden().accessibilityHidden(true)
                    Text("\(controller.pixelWidth) × \(controller.pixelHeight)")
                }
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(p.inkMono)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            }

            Spacer(minLength: 2)

            pill(.warning, action: controller.openAccessibilityAuthorization) { Text(L10n.tr("授权", "Grant", in: l)) }
                .help(L10n.tr("打开辅助功能权限设置", "Open Accessibility Settings", in: l))
                .opacity(controller.needsAccessibilityAuth ? 1 : 0)
                .disabled(!controller.needsAccessibilityAuth)
                .allowsHitTesting(controller.needsAccessibilityAuth)
                .accessibilityHidden(!controller.needsAccessibilityAuth)

            pill(controller.isAutoScrolling ? .activeThumb : .secondary, action: controller.toggleAutoScroll) {
                HStack(spacing: 4) {
                    Image(systemName: controller.isAutoScrolling ? "pause.fill" : "play.fill")
                        .font(.system(size: 9.5, weight: .bold))
                        .frame(width: 11)
                    reservedLabel(autoScrollButtonLabel, sizingTo: startButtonLabel)
                        .font(.system(size: 11.5, weight: .semibold))
                }
            }
            .disabled(controller.exportOnly)
            .help(L10n.tr("自动翻页 / 暂停 (Space)", "Auto-Scroll / Pause (Space)", in: l))

            pill(action: controller.cycleScrollSpeed) {
                reservedLabel(controller.scrollSpeed.title(in: l), sizingTo: LongshotScrollSpeed.normal.title(in: l))
                    .frame(minWidth: 24)
            }
            .help(L10n.tr("翻页速度：\(controller.scrollSpeed.title(in: l))（点击切换）",
                          "Scroll speed: \(controller.scrollSpeed.title(in: l)) (click to cycle)", in: l))

            Rectangle()
                .fill(p.cardBorder)
                .frame(width: 1, height: 15)
                .padding(.horizontal, 1)

            pill(action: controller.undoLastSegment) {
                Image(systemName: "arrow.uturn.backward").font(.system(size: 11, weight: .medium))
            }
            .disabled(!controller.undoAvailable)
            .accessibilityLabel(L10n.tr("撤销上一段", "Undo last segment", in: l))
            .help(L10n.tr("撤销上一段 (⌘Z)", "Undo last segment (⌘Z)", in: l))

            pill(action: controller.finishAndOCR) { Text("OCR") }
                .help(L10n.tr("识字 (T)", "Extract Text (T)", in: l))
            pill(action: controller.finishAndAnnotate) { Text(L10n.tr("标注", "Annotate", in: l)) }
                .help(L10n.tr("标注", "Annotate", in: l))
            pill(action: controller.finishAndCopy) { Text(L10n.tr("复制", "Copy", in: l)) }
                .help(L10n.tr("仅复制到剪贴板 (⌘C)", "Copy to Clipboard (⌘C)", in: l))

            pill(.primary, action: { controller.finishAndSave(forceDialog: NSEvent.modifierFlags.contains(.option)) }) {
                HStack(spacing: 3.5) {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                    Text(L10n.tr("保存", "Save", in: l)).lineLimit(1)
                }
            }
            .help(L10n.tr("保存到默认位置并复制（Enter / ⌘S，按住 ⌥ 另存为）",
                          "Save to default folder & copy (Enter / ⌘S, hold ⌥ for Save As)", in: l))

            Button {
                controller.cancel()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(p.inkSecondary)
                    .frame(width: 22, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.tr("取消 (Esc)", "Cancel (Esc)", in: l))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                .fill(p.cardBg.opacity(0.98))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                .strokeBorder(p.cardBorder, lineWidth: 1)
        )
        .scaledToFitPanel(constrainedLayout)
    }
}
