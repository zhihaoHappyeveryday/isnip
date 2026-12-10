import AppKit
import Carbon
import SwiftUI
import AirSnipCore

private class LongshotOverlayPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private final class ControlBarPanel: LongshotOverlayPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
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
            case toggleScroll, save, saveWithDialog, cancel, copy, undo
        }

        private static var nextID: UInt32 = 0
        let registrations: [(id: UInt32, keyCode: Int, modifiers: HotkeyModifiers, action: Action)]

        init() {
            let keys: [(Int, HotkeyModifiers, Action)] = [
                (kVK_Space, [], .toggleScroll),
                (kVK_Return, [], .save),
                (kVK_Return, .option, .saveWithDialog),
                (kVK_ANSI_KeypadEnter, [], .save),
                (kVK_ANSI_KeypadEnter, .option, .saveWithDialog),
                (kVK_Escape, [], .cancel),
                (kVK_ANSI_S, .command, .save),
                (kVK_ANSI_S, [.command, .shift], .saveWithDialog),
                (kVK_ANSI_S, [.command, .option], .saveWithDialog),
                (kVK_ANSI_C, .command, .copy),
                (kVK_ANSI_Z, .command, .undo),
            ]
            // Queued Carbon events look up the current handler only when they reach the main queue.
            registrations = keys.map { keyCode, modifiers, action in
                Self.nextID += 1
                return (Self.nextID, keyCode, modifiers, action)
            }
        }

        func action(for id: UInt32) -> Action? {
            registrations.first { $0.id == id }?.action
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
    @Published public private(set) var thumbnailImage: CGImage?
    private var pendingThumbnail: Task<Void, Never>?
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
    private var controlWindow: ControlBarPanel?
    private var hintWindow: NSPanel?
    private var hintPlacementObservers: [NSObjectProtocol] = []
    private(set) var captureLoopTask: Task<Void, Never>?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var keyFocusObservers: [NSObjectProtocol] = []
    private var globalScrollMonitor: Any?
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
        self.backingScale = Double(screen.backingScaleFactor)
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
        self.thumbnailImage = stitchCanvas.makeThumbnail(maxWidth: 160, maxHeight: 420)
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

    private func invalidateCapture() {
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
        if let g = globalKeyMonitor { NSEvent.removeMonitor(g); globalKeyMonitor = nil }
        if let l = localKeyMonitor { NSEvent.removeMonitor(l); localKeyMonitor = nil }
        keyFocusObservers.forEach(NotificationCenter.default.removeObserver)
        keyFocusObservers.removeAll()
        if let s = globalScrollMonitor { NSEvent.removeMonitor(s); globalScrollMonitor = nil }
        removeActivationObserver()
        for observer in hintPlacementObservers { NotificationCenter.default.removeObserver(observer) }
        hintPlacementObservers.removeAll()
        canvas = nil
        frameSource = nil
        frameReader = nil
        pendingThumbnail?.cancel()
        pendingThumbnail = nil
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
        let vpAppKit = NSRect(
            x: sFrame.minX + CGFloat(viewportTopDown.minX),
            y: sFrame.maxY - CGFloat(viewportTopDown.maxY),
            width: CGFloat(viewportTopDown.width),
            height: CGFloat(viewportTopDown.height)
        )

        // 1. Click-through viewport frame window covering `screen`
        let bWin = LongshotOverlayPanel(
            contentRect: sFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        bWin.isReleasedWhenClosed = false
        bWin.hidesOnDeactivate = false
        bWin.animationBehavior = .none
        bWin.setFrame(sFrame, display: false)
        bWin.isOpaque = false
        bWin.backgroundColor = .clear
        bWin.level = .statusBar
        bWin.ignoresMouseEvents = true
        bWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let borderView = LongshotFrameOverlayView(
            frame: NSRect(origin: .zero, size: sFrame.size),
            viewportInView: NSRect(
                x: vpAppKit.minX - sFrame.minX,
                y: vpAppKit.minY - sFrame.minY,
                width: vpAppKit.width,
                height: vpAppKit.height
            )
        )
        bWin.contentView = borderView
        bWin.orderFrontRegardless()
        self.borderWindow = bWin

        // 2. Side live thumbnail preview window (right side if >=176pt space, else left side)
        let rightSpace = sFrame.maxX - vpAppKit.maxX
        let leftSpace = vpAppKit.minX - sFrame.minX
        let previewW: CGFloat = 156
        let previewH = min(max(200, vpAppKit.height), sFrame.height - 80)
        var previewX: CGFloat?
        if rightSpace >= previewW + 20 {
            previewX = vpAppKit.maxX + 12
        } else if leftSpace >= previewW + 20 {
            previewX = vpAppKit.minX - previewW - 12
        }
        if let px = previewX {
            let pRect = NSRect(x: px, y: vpAppKit.minY, width: previewW, height: previewH)
            let pWin = NSPanel(
                contentRect: pRect,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            pWin.isReleasedWhenClosed = false
            pWin.hidesOnDeactivate = false
            pWin.isOpaque = false
            pWin.backgroundColor = .clear
            pWin.hasShadow = true
            pWin.level = .statusBar
            pWin.ignoresMouseEvents = true
            pWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            applyWindowTheme(to: pWin)
            pWin.contentView = NSHostingView(rootView: LongshotPreviewCard(controller: self))
            pWin.orderFrontRegardless()
            self.previewWindow = pWin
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

        let cWin = ControlBarPanel(
            contentRect: NSRect(x: barX, y: min(barY, vis.maxY - barH), width: barW, height: barH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        cWin.isReleasedWhenClosed = false
        cWin.hidesOnDeactivate = false
        cWin.isOpaque = false
        cWin.backgroundColor = .clear
        cWin.hasShadow = true
        cWin.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        cWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        applyWindowTheme(to: cWin)
        controls.sizingOptions = []
        cWin.contentView = controls
        cWin.orderFrontRegardless()
        self.controlWindow = cWin

        // Allocate the click-through companion up front so capture can exclude its window ID
        // even when the first hint arrives after the capture source has been created.
        let hWin = LongshotOverlayPanel(
            contentRect: cWin.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        hWin.isReleasedWhenClosed = false
        hWin.hidesOnDeactivate = false
        hWin.animationBehavior = .none
        hWin.isOpaque = false
        hWin.backgroundColor = .clear
        hWin.hasShadow = true
        hWin.level = cWin.level
        hWin.ignoresMouseEvents = true
        hWin.collectionBehavior = cWin.collectionBehavior
        applyWindowTheme(to: hWin)
        self.hintWindow = hWin
        if !statusHint.isEmpty { updateStatusHint() }

        let placementChanges = [NSApplication.didChangeScreenParametersNotification, ToastHUD.presentedFrameDidChange]
        hintPlacementObservers = placementChanges.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let self, !self.statusHint.isEmpty { self.updateStatusHint() }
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

    private func applyWindowTheme(to win: NSWindow) {
        switch config.theme {
        case .follow: win.appearance = nil
        case .light: win.appearance = NSAppearance(named: .aqua)
        case .dark: win.appearance = NSAppearance(named: .darkAqua)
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
                return batch.registrations.filter { !editing || ($0.action != .copy && $0.action != .undo) }
                    .map { ($0.id, $0.keyCode, $0.modifiers.carbonFlags) }
            }

            installedHotkeyManager = hotkeyManager
            Self.hotkeyOwners[ObjectIdentifier(hotkeyManager)] = ObjectIdentifier(self)
            registeredIDs = hotkeyManager.registerTransientHotKeys(carbonSpecs()) { [weak self] id in
                guard let self, self.lifecycle == .running, registeredIDs.contains(id),
                      let action = batch.action(for: id) else { return }
                switch action {
                case .toggleScroll: self.toggleAutoScroll()
                case .save: self.finishAndSave()
                case .saveWithDialog: self.finishAndSave(forceDialog: true)
                case .cancel: self.cancel()
                case .copy: self.finishAndCopy()
                case .undo: self.undoLastSegment()
                }
            }
            // A registered Carbon hotkey consumes the key before the local monitor can yield it.
            let center = NotificationCenter.default
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                         NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
                keyFocusObservers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self, weak hotkeyManager] _ in
                    MainActor.assumeIsolated {
                        guard let self, let hotkeyManager,
                              Self.hotkeyOwners[ObjectIdentifier(hotkeyManager)] == ObjectIdentifier(self) else { return }
                        registeredIDs = hotkeyManager.updateTransientHotKeys(carbonSpecs())
                    }
                })
            }
        }

        let handleKey: (NSEvent, Bool) -> Bool = { [weak self] ev, fromGlobalMonitor in
            guard let self, self.lifecycle == .running else { return false }
            let flags = ev.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let keyCode = Int(ev.keyCode)
            if !fromGlobalMonitor, Self.ownsEditShortcuts(ev.window ?? NSApp.keyWindow),
               keyCode == kVK_ANSI_C || keyCode == kVK_ANSI_Z,
               flags.intersection([.command, .control, .option]) == .command { return false }

            func handledByCarbon(_ modifiers: HotkeyModifiers = []) -> Bool {
                fromGlobalMonitor && batch.registrations.contains {
                    registeredIDs.contains($0.id) && $0.keyCode == keyCode && $0.modifiers == modifiers
                }
            }

            let cmdOrCtrl = flags.contains(.command) || flags.contains(.control)
            let option = flags.contains(.option)
            let shift = flags.contains(.shift)
            let anyMod = cmdOrCtrl || option || shift
            switch keyCode {
            case kVK_Space where !anyMod:
                if handledByCarbon() { return false }
                self.toggleAutoScroll()
                return true
            case kVK_Return, kVK_ANSI_KeypadEnter:
                if handledByCarbon(option ? .option : []) { return false }
                self.finishAndSave(forceDialog: option)
                return true
            case kVK_Escape:
                if handledByCarbon() { return false }
                self.cancel()
                return true
            case kVK_ANSI_Z where cmdOrCtrl:
                if flags.contains(.command) && handledByCarbon(.command) { return false }
                self.undoLastSegment()
                return true
            case kVK_ANSI_S where cmdOrCtrl:
                var modifiers: HotkeyModifiers = .command
                if shift { modifiers.insert(.shift) }
                else if option { modifiers.insert(.option) }
                if flags.contains(.command) && handledByCarbon(modifiers) { return false }
                self.finishAndSave(forceDialog: shift || option)
                return true
            case kVK_ANSI_C where cmdOrCtrl:
                if flags.contains(.command) && handledByCarbon(.command) { return false }
                self.finishAndCopy()
                return true
            case kVK_ANSI_T where !cmdOrCtrl:
                self.finishAndOCR()
                return true
            default:
                return false
            }
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { ev in
            handleKey(ev, false) ? nil : ev
        }

        guard globalInput else { return }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { ev in
            Task { @MainActor in
                _ = handleKey(ev, true)
            }
        }
        // 2. Automatically yield auto-scrolling if the user physically touches the trackpad or rolls a mouse wheel
        globalScrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] ev in
            MainActor.assumeIsolated {
                self?.receiveWheel(delta: ev.scrollingDeltaY, phase: ev.phase, momentum: ev.momentumPhase,
                                   tag: ev.cgEvent?.getIntegerValueField(.eventSourceUserData))
            }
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
        captureLoopTask?.cancel()
        generation = UUID()
        let run = CaptureRun(session: self, generation: generation)
        let automatically = isAutoScrolling
        captureLoopTask = Task { @MainActor in
            await run.runCaptureLoop(automatically: automatically, initialDelayMs: initialDelayMs)
        }
    }

    /// The request runner crosses suspension points. Only a synchronous commit may borrow its owner.
    @MainActor
    private final class CaptureRun {
        private struct SourceRequest {
            let makeSource: SourceFactory
            let screen: NSScreen
            let viewportTopDown: ASRect
            let frameSize: CGSize
            let targetWindow: WindowSnapCandidate?
            let excludedWindowIDs: Set<Int>
        }

        weak var session: LongshotSessionController?
        let generation: UUID

        init(session: LongshotSessionController, generation: UUID) {
            self.session = session
            self.generation = generation
        }

        private func owner() throws -> LongshotSessionController {
            guard !Task.isCancelled, let session, session.generation == generation,
                  session.lifecycle == .running, !session.exportOnly else { throw CancellationError() }
            return session
        }

        private func sourceRequest() throws -> SourceRequest {
            let session = try owner()
            return SourceRequest(
                makeSource: session.makeSource,
                screen: session.screen,
                viewportTopDown: session.viewportTopDown,
                frameSize: session.frameSize,
                targetWindow: session.targetWindow,
                excludedWindowIDs: session.currentOwnWindowIDs().union(session.excludedPinWindowIDs)
            )
        }

        func runCaptureLoop(automatically: Bool, initialDelayMs: UInt64) async {
            defer {
                if let session, session.generation == generation {
                    session.captureLoopTask = nil
                    // A wheel can arrive after the last manual read but before its task retires.
                    if !session.isAutoScrolling, !session.requiresExplicitResume, session.hasConfirmedFrame,
                       session.pixelHeight < session.config.longshotMaxHeight, session.uptime() < session.manualScrollUntil {
                        session.startSessionLoop()
                    }
                }
            }
            do {
                try await Task.sleep(nanoseconds: initialDelayMs * 1_000_000)
                _ = try owner()
                guard try owner().hasRecordingPermission() else { try owner().recordingUnavailable(); return }
                let source: LongshotFrameSource?
                if try owner().frameReader == nil { source = try await prepareFrameSource() } else { source = nil }
                _ = try owner()
                if try automatically && owner().isAutoScrolling, let source {
                    source.positionCursor()
                    try await Task.sleep(nanoseconds: 55_000_000)
                    _ = try owner()
                }
                if try !owner().hasConfirmedFrame {
                    let frame = try await readInitialFrame(from: source)
                    let current = try owner()
                    current.canvas?.seed(frame.image, context: frame.context)
                    current.confirmedPosition = frame.position
                    current.originalPosition = frame.position
                    current.hasConfirmedFrame = true
                    current.refreshPreview()
                    if current.pixelHeight >= current.config.longshotMaxHeight {
                        current.stopAtHeightLimit()
                        return
                    }
                } else if try automatically || owner().requiresExplicitResume {
                    guard try await resumeAtVerifiedPosition(source) else { return }
                }
                _ = try owner()
                try owner().requiresExplicitResume = false
                if try automatically && owner().isAutoScrolling, let source {
                    try await runAutomaticScroll(source)
                } else {
                    try await followManualScroll(source)
                }
            } catch is CancellationError {
                return
            } catch {
                guard let session = try? owner() else { return }
                guard session.hasRecordingPermission() else { session.recordingUnavailable(); return }
                if case LongshotCaptureSource.Failure.targetChanged = error {
                    session.pauseAutoScrolling(customHint: L10n.tr("目标窗口已变化，请重新框选", "Window changed. Select it again.", in: session.config.language))
                } else {
                    session.pauseAutoScrolling(customHint: L10n.tr("暂时无法读取画面", "Could not read the selected area", in: session.config.language))
                }
            }
        }

        private func prepareFrameSource() async throws -> LongshotFrameSource {
            _ = try owner()
            if try !owner().needsSourceRebuild, let existing = try owner().frameSource { return existing }
            let request = try sourceRequest()
            let source = try await request.makeSource(
                request.screen, request.viewportTopDown, request.frameSize, request.targetWindow, request.excludedWindowIDs
            )
            let current = try owner()
            current.frameSource = source
            current.needsSourceRebuild = false
            return source
        }

        private func readInitialFrame(
            from source: LongshotFrameSource?, delays: [UInt64] = [0, 90, 180, 320],
            matching: (LongshotCaptureSource.Frame) async throws -> Bool = { _ in true }
        ) async throws -> LongshotCaptureSource.Frame {
            for delay in delays {
                try await Task.sleep(nanoseconds: delay * 1_000_000)
                let frame = try await captureLiveFrame(from: source)
                _ = try owner()
                if let frame, try await matching(frame) { return frame }
            }
            throw LongshotCaptureSource.Failure.frameUnavailable
        }

        private func captureLiveFrame(
            from source: LongshotFrameSource?, measuringOffset: Bool = false
        ) async throws -> LongshotCaptureSource.Frame? {
            let lane = try owner().matches
            try await lane.acquire()
            defer { lane.release() }
            _ = try owner()
            do {
                let frame: LongshotCaptureSource.Frame?
                if let reader = try owner().frameReader {
                    frame = try await reader(measuringOffset)
                } else {
                    frame = try await source?.capture(measuringOffset: measuringOffset)
                }
                let current = try owner()
                guard let frame, frame.image.width == Int(current.frameSize.width),
                      frame.image.height == Int(current.frameSize.height) else {
                    throw LongshotCaptureSource.Failure.frameUnavailable
                }
                return frame
            } catch {
                // Even a late error must not be classified as a failure of the current session.
                let current = try owner()
                if error is CancellationError { throw error }
                guard current.hasRecordingPermission() else {
                    current.recordingUnavailable()
                    throw CancellationError()
                }
                switch error {
                case LongshotCaptureSource.Failure.targetChanged:
                    throw error
                case LongshotCaptureSource.Failure.frameUnavailable:
                    return nil
                default:
                    return nil
                }
            }
        }

        private func runAutomaticScroll(_ source: LongshotFrameSource) async throws {
            var stationarySince: TimeInterval?
            var stationaryCount = 0
            while try owner().isAutoScrolling {
                if try owner().controlWindow?.frame.contains(owner().pointerLocation()) == true {
                    try await Task.sleep(nanoseconds: 90_000_000)
                    continue
                }

                let points = try owner().pendingScroll ?? owner().scrollStep(source)
                if try owner().pendingScroll == nil {
                    try await source.rememberScrollAnchor(includeViewport: owner().segmentCount == 0)
                    let current = try owner()
                    guard current.isAutoScrolling else { return }
                    guard source.postScroll(points) else { throw LongshotCaptureSource.Failure.targetChanged }
                    current.pendingScroll = points
                }
                var observation = try await observeScroll(source, delays: [try owner().scrollSpeed.settleMilliseconds, 75, 150, 260])
                _ = try owner()
                if try owner().isAutoScrolling, observation.result == .failed, source.isAtEnd(observation.position) {
                    try owner().pendingScroll = nil
                    if try source.isAtEnd(owner().confirmedPosition), try owner().canvas?.isAtCapturedEnd == true, observation.offset == 0 {
                        try owner().stopWhenStill(atEnd: true)
                        return
                    }
                    if try owner().tailRecovery == nil {
                        // Keep the same tail recovery active if the next frame needs a rollback.
                        try owner().rememberIncompleteTail(observation)
                        let tail = try await observeScroll(source, delays: [150])
                        let current = try owner()
                        let capturedEnd = source.isAtEnd(tail.position) && current.canvas?.isAtCapturedEnd == true
                        if tail.result != .failed, tail.result != .still || capturedEnd || current.tailRecovery == nil {
                            observation = tail
                            if current.isAutoScrolling, tail.result != .limitReached, capturedEnd {
                                current.stopWhenStill(atEnd: true)
                                return
                            }
                        }
                    }
                }
                if try !owner().isAutoScrolling {
                    let current = try owner()
                    current.pendingScroll = nil
                    current.captureLoopTask = nil
                    if observation.result == .limitReached { current.stopAtHeightLimit() }
                    return
                }
                let measuredEnd = source.isAtEnd(observation.position)
                switch observation.result {
                case .appended(let offset, _), .revisited(let offset):
                    let current = try owner()
                    current.pendingScroll = nil
                    stationarySince = nil
                    stationaryCount = 0
                    if (observation.position ?? 0) < 0.9999 {
                        let gain = Double(offset) / current.backingScale / Double(points)
                        current.scrollGain = max(0.5, min(4, gain))
                    }
                case .still:
                    let current = try owner()
                    current.pendingScroll = nil
                    if measuredEnd {
                        current.stopWhenStill(atEnd: true)
                        return
                    }
                    let now = ProcessInfo.processInfo.systemUptime
                    stationarySince = stationarySince ?? now
                    stationaryCount += 1
                    guard stationaryCount >= 3, now - (stationarySince ?? now) >= 1.1 else { continue }
                    if current.tailRecovery != nil {
                        current.stopWithIncompleteTail()
                        return
                    }
                    if current.segmentCount == 0 && source.tryAnotherScrollPoint() {
                        source.positionCursor()
                        stationarySince = nil
                        stationaryCount = 0
                        continue
                    }
                    current.stopWhenStill(atEnd: false)
                    return
                case .limitReached:
                    try owner().stopAtHeightLimit()
                    return
                case .failed:
                    try owner().pendingScroll = nil
                    var recovered = false
                    if try owner().recoveredAtHeight != owner().pixelHeight {
                        try owner().recoveredAtHeight = owner().pixelHeight
                        let reverse = try observation.offset.flatMap { try $0 != 0 ? owner().wheelPoints(for: -$0) : nil } ?? -points
                        recovered = try await recoverLastPosition(source, reverseScroll: reverse, preferWheel: owner().tailRecovery != nil)
                        _ = try owner()
                        if recovered {
                            try owner().stepScale = max(0.12, owner().stepScale * 0.5)
                        }
                    }
                    guard try owner().isAutoScrolling else {
                        try owner().captureLoopTask = nil
                        return
                    }
                    if try owner().pixelHeight >= owner().config.longshotMaxHeight {
                        try owner().stopAtHeightLimit()
                        return
                    }
                    if !recovered {
                        if try owner().tailRecovery != nil {
                            try owner().stopWithIncompleteTail()
                            return
                        }
                        let restarted = try await restartFromStart(source)
                        _ = try owner()
                        guard restarted else {
                            try owner().stopAfterInterruption()
                            return
                        }
                    }
                    stationarySince = nil
                    stationaryCount = 0
                }
            }
        }

        private func observeScroll(
            _ source: LongshotFrameSource, delays: [UInt64], reconnectEarlier: Bool = false
        ) async throws -> ScrollObservation {
            var observation: ScrollObservation = (.failed, nil, nil)
            for (attempt, delay) in delays.enumerated() {
                try await Task.sleep(nanoseconds: delay * 1_000_000)
                let captured = try await captureLiveFrame(from: source, measuringOffset: true)
                _ = try owner()
                guard let frame = captured else { continue }
                let finalAttempt = attempt == delays.count - 1
                if try owner().segmentCount == 0, source.hasInnerViewportAnchor, frame.measurement?.viewportRows == nil, !finalAttempt {
                    continue
                }
                let previousPosition = try owner().confirmedPosition
                var result = try await processFrame(frame, automatic: true, verifyStationary: finalAttempt)
                if result == .failed, reconnectEarlier, finalAttempt, let step = try await reconnect(frame) {
                    result = step
                }
                let movement = try owner().canvas?.unstitchedOffset ?? frame.measurement?.offset
                switch result {
                case .appended, .revisited, .limitReached:
                    source.confirmViewport(from: frame, previousPosition: previousPosition)
                    try owner().updateTailRecovery(position: frame.position, source: source)
                    return (result, frame.position, movement)
                case .still:
                    if frame.measurement?.offset == 0, try owner().updateTailRecovery(position: frame.position, source: source) {
                        try owner().confirmedPosition = frame.position
                    } else if try owner().hasChangedPosition(frame.position) || (source.isAtEnd(frame.position) && owner().canvas?.isAtCapturedEnd != true) {
                        result = .failed
                    }
                    observation = (result, frame.position, movement)
                case .failed:
                    observation = (.failed, frame.position, movement)
                }
            }
            return observation
        }

        private func recoverLastPosition(_ source: LongshotFrameSource, reverseScroll: Int, preferWheel: Bool) async throws -> Bool {
            var restored = false
            if !preferWheel, let position = try owner().confirmedPosition {
                restored = await source.restorePosition(position)
                _ = try owner()
            }
            guard try owner().isAutoScrolling else { return false }
            if !restored, !source.postScroll(reverseScroll) { return false }
            let observation = try await observeScroll(source, delays: [100, 140, 260], reconnectEarlier: true)
            _ = try owner()
            switch observation.result {
            case .still:
                return true
            case .appended, .revisited:
                return true
            case .limitReached:
                return false
            case .failed:
                if source.isAtEnd(observation.position) {
                    try owner().rememberIncompleteTail(observation)
                }
                return false
            }
        }

        private func restartFromStart(_ source: LongshotFrameSource) async throws -> Bool {
            guard try !owner().triedRestart, try owner().canvas != nil else { return false }
            try owner().triedRestart = true
            let offset = try (owner().canvas?.viewportOffset ?? 0) + (owner().canvas?.unstitchedOffset ?? 0)
            if offset != 0, try !source.postScroll(owner().wheelPoints(for: -offset)) { return false }
            var firstFrame = try await readRestartFrame(from: source)
            _ = try owner()
            if firstFrame == nil, let position = try owner().originalPosition {
                let restored = await source.restorePosition(position)
                _ = try owner()
                if restored {
                    source.positionCursor()
                    firstFrame = try await readRestartFrame(from: source)
                    _ = try owner()
                }
            }
            var correction: Int?
            if firstFrame == nil, let nearbyFrame = try await captureLiveFrame(from: source) {
                _ = try owner()
                if try await matchesStart(nearbyFrame, in: source) {
                    firstFrame = nearbyFrame
                } else if let remainingOffset = try await match(commit: false, { $0.offsetFromStart(in: nearbyFrame.context) }), remainingOffset != 0 {
                    correction = remainingOffset
                }
            }
            if let correction {
                guard try owner().isAutoScrolling, try source.postScroll(owner().wheelPoints(for: -correction)) else { return false }
                firstFrame = try await readRestartFrame(from: source)
            }
            guard let frame = firstFrame else { return false }

            let current = try owner()
            guard let previousCanvas = current.canvas else { return false }
            let newCanvas = LongshotCanvas(width: previousCanvas.width, frameHeight: previousCanvas.frameHeight,
                                           params: previousCanvas.params, maxHeight: previousCanvas.maxHeight)
            newCanvas.seed(frame.image, context: frame.context)
            current.canvas = newCanvas
            current.confirmedPosition = frame.position
            current.recoveredAtHeight = nil
            current.stepScale = min(current.stepScale, 0.5)
            source.resetScrollAnchor()
            current.statusHint = L10n.tr("正在从头重截", "Restarting from the original selection", in: current.config.language)
            current.refreshPreview()
            return true
        }

        private func readRestartFrame(from source: LongshotFrameSource) async throws -> LongshotCaptureSource.Frame? {
            do {
                return try await readInitialFrame(from: source, delays: [try owner().scrollSpeed.settleMilliseconds, 90, 180, 320]) { frame in
                    try await self.matchesStart(frame, in: source)
                }
            } catch LongshotCaptureSource.Failure.frameUnavailable {
                return nil
            }
        }

        private func resumeAtVerifiedPosition(_ source: LongshotFrameSource?) async throws -> Bool {
            do {
                let current = try await readInitialFrame(from: source)
                _ = try owner()
                if try await reconnect(current) != nil { return true }
            }

            if let source, let position = try owner().confirmedPosition {
                let restored = await source.restorePosition(position)
                _ = try owner()
                if restored {
                    for delay: UInt64 in [130, 200, 300] {
                        try await Task.sleep(nanoseconds: delay * 1_000_000)
                        let frame = try await captureLiveFrame(from: source)
                        _ = try owner()
                        if let frame, try await reconnect(frame) != nil { return true }
                    }
                }
            }
            try owner().pauseAutoScrolling(customHint: L10n.tr("无法确认当前位置，请重新框选", "Could not confirm this position. Select again.", in: owner().config.language))
            return false
        }

        private func match<Value>(commit: Bool = true, _ compute: @escaping (LongshotCanvas) -> Value) async throws -> Value {
            let lane = try owner().matches
            guard let snapshot = try owner().canvas?.matchSnapshot() else { throw CancellationError() }
            let result = try await lane.run { compute(snapshot) }
            let current = try owner()
            guard current.hasRecordingPermission() else {
                current.recordingUnavailable()
                throw CancellationError()
            }
            if commit {
                current.canvas = snapshot
                current.matchApplications += 1
            }
            return result
        }

        private func matchesStart(_ frame: LongshotCaptureSource.Frame, in source: LongshotFrameSource) async throws -> Bool {
            let position = try owner().originalPosition
            let agrees = source.positionTracksViewport && position != nil && position == frame.position
            return try await match(commit: false) { $0.isAtStart(frame.image, context: frame.context, positionMatches: agrees) }
        }

        private func reconnect(_ frame: LongshotCaptureSource.Frame) async throws -> LongshotStepResult? {
            let unchanged = try owner().isConfirmedPosition(frame.position)
            let step = try await match { $0.reconnect(frame.image, context: frame.context, positionIsUnchanged: unchanged) }
            let current = try owner()
            guard step != .failed, step != .still || !current.hasChangedPosition(frame.position) else { return nil }
            current.accept(step, position: frame.position)
            if step == .limitReached { current.stopAtHeightLimit() }
            current.pendingScroll = nil
            return step
        }

        private func processFrame(_ frame: LongshotCaptureSource.Frame, automatic: Bool,
                                  verifyStationary: Bool = false) async throws -> LongshotStepResult {
            let measurement = try frame.measurement.flatMap {
                $0.offset != 0 || (verifyStationary && frame.position == nil) ? $0 : nil
            } ?? (owner().isConfirmedPosition(frame.position) ? LongshotScrollMeasurement(offset: 0) : nil)
            let preservingEnd = try automatic && owner().frameSource?.isAtEnd(owner().confirmedPosition) == true
                && owner().frameSource?.isAtEnd(frame.position) == true
            let refresh = try !owner().hasChangedPosition(frame.position)
            let step = try await match {
                $0.push(frame.image, context: frame.context, downwardOnly: automatic, refreshStationaryFrame: refresh,
                        measurement: measurement, preserveVerifiedEnd: preservingEnd)
            }
            try owner().accept(step, position: frame.position)
            return step
        }

        private func followManualScroll(_ source: LongshotFrameSource?) async throws {
            while try owner().uptime() < owner().manualScrollUntil {
                let delay = try owner().manualDelay
                try await delay()
                _ = try owner()
                guard try owner().uptime() < owner().manualScrollUntil else { return }
                let captured = try await captureLiveFrame(from: source)
                _ = try owner()
                guard let frame = captured else { continue }
                switch try await processFrame(frame, automatic: false) {
                case .appended, .revisited:
                    try owner().pendingScroll = nil
                    try owner().statusHint = ""
                case .still:
                    break
                case .failed:
                    try owner().statusHint = L10n.tr("拼接中断，可继续或保留结果", "Stitching stopped. Resume or keep the result.", in: owner().config.language)
                case .limitReached:
                    try owner().stopAtHeightLimit()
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

    private func invalidateThumbnail() {
        guard pendingThumbnail == nil else { return }
        pendingThumbnail = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self else { return }
            self.pendingThumbnail = nil
            self.thumbnailImage = self.canvas?.makeThumbnail(maxWidth: 160, maxHeight: 420)
        }
    }

    private func refreshPreview() {
        guard let canvas else { return }
        pixelHeight = canvas.totalHeight
        segmentCount = canvas.segmentCount
        canUndo = canvas.canUndo
        pendingThumbnail?.cancel()
        pendingThumbnail = nil
        thumbnailImage = canvas.makeThumbnail(maxWidth: 160, maxHeight: 420)
    }

    private func stopAtHeightLimit() {
        pauseAutoScrolling(customHint: L10n.tr("已达高度上限", "Height limit reached", in: config.language))
    }

    private func stopWhenStill(atEnd: Bool) {
        canvas?.includeVisibleTail(positionAtRegionEnd: atEnd)
        refreshPreview()
        if pixelHeight >= config.longshotMaxHeight {
            stopAtHeightLimit()
            return
        }
        reachedBottom = atEnd
        pauseAutoScrolling(customHint: atEnd
            ? L10n.tr("已到末尾", "Reached the end", in: config.language)
            : L10n.tr("未检测到继续滚动", "The selected area did not scroll", in: config.language))
    }

    private func stopAfterInterruption() {
        pendingScroll = nil
        pauseAutoScrolling(customHint: L10n.tr(
            "长截图未完成，已保留结果", "Long screenshot incomplete. Captured result kept.", in: config.language
        ))
    }

    private func stopWithIncompleteTail() {
        pauseAutoScrolling(customHint: L10n.tr(
            "末尾未接上，已保留结果", "Could not capture the end. Captured result kept.", in: config.language
        ))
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
        switch end {
        case .cancel, .cleanup:
            break
        default:
            if borderWindow != nil && targetWindow != nil && !hasConfirmedFrame {
                statusHint = L10n.tr("正在读取选区画面", "Reading the selected area", in: config.language)
                return
            }
        }
        let previous = lifecycle
        lifecycle = .finalizing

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
        .padding(7)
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

    enum Role {
        case secondary
        case activeThumb
        case warning
        case primary
    }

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
            let bg: Color = {
                switch role {
                case .primary:
                    return p.solidBtnBg.opacity(configuration.isPressed ? 0.82 : (isHovered ? 0.90 : 1.0))
                case .activeThumb:
                    return p.segmentedThumb
                case .warning:
                    return p.statusWarn.opacity(configuration.isPressed ? 0.24 : 0.14)
                case .secondary:
                    return isHovered ? p.navActivePill : p.segmentedTrack
                }
            }()
            let fg: Color = {
                switch role {
                case .primary:
                    return p.solidBtnFg
                case .activeThumb, .secondary:
                    return p.inkPrimary
                case .warning:
                    return p.statusWarn
                }
            }()

            configuration.label
                .font(.system(size: 11.5, weight: role == .primary || role == .activeThumb ? .semibold : .medium))
                .foregroundStyle(fg)
                .padding(.horizontal, 8.5)
                .frame(height: 25)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(bg)
                )
                .overlay {
                    if role == .activeThumb {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(p.segmentedThumbBorder, lineWidth: 0.85)
                    }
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

            Button(L10n.tr("授权", "Grant", in: l)) {
                controller.openAccessibilityAuthorization()
            }
            .buttonStyle(LongshotBarPillStyle(role: .warning))
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("打开辅助功能权限设置", "Open Accessibility Settings", in: l))
            .opacity(controller.needsAccessibilityAuth ? 1 : 0)
            .disabled(!controller.needsAccessibilityAuth)
            .allowsHitTesting(controller.needsAccessibilityAuth)
            .accessibilityHidden(!controller.needsAccessibilityAuth)

            Button {
                controller.toggleAutoScroll()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: controller.isAutoScrolling ? "pause.fill" : "play.fill")
                        .font(.system(size: 9.5, weight: .bold))
                        .frame(width: 11)
                    reservedLabel(autoScrollButtonLabel, sizingTo: startButtonLabel)
                        .font(.system(size: 11.5, weight: .semibold))
                }
            }
            .buttonStyle(LongshotBarPillStyle(role: controller.isAutoScrolling ? .activeThumb : .secondary))
            .fixedSize(horizontal: true, vertical: false)
            .disabled(controller.exportOnly)
            .help(L10n.tr("自动翻页 / 暂停 (Space)", "Auto-Scroll / Pause (Space)", in: l))

            Button {
                controller.cycleScrollSpeed()
            } label: {
                reservedLabel(controller.scrollSpeed.title(in: l), sizingTo: LongshotScrollSpeed.normal.title(in: l))
                    .frame(minWidth: 24)
            }
            .buttonStyle(LongshotBarPillStyle())
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr(
                "翻页速度：\(controller.scrollSpeed.title(in: l))（点击切换）",
                "Scroll speed: \(controller.scrollSpeed.title(in: l)) (click to cycle)",
                in: l
            ))

            Rectangle()
                .fill(p.cardBorder)
                .frame(width: 1, height: 15)
                .padding(.horizontal, 1)

            Button {
                controller.undoLastSegment()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(LongshotBarPillStyle())
            .fixedSize(horizontal: true, vertical: false)
            .disabled(!controller.undoAvailable)
            .accessibilityLabel(L10n.tr("撤销上一段", "Undo last segment", in: l))
            .help(L10n.tr("撤销上一段 (⌘Z)", "Undo last segment (⌘Z)", in: l))

            Button("OCR") {
                controller.finishAndOCR()
            }
            .buttonStyle(LongshotBarPillStyle())
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("识字 (T)", "Extract Text (T)", in: l))

            Button(L10n.tr("标注", "Annotate", in: l)) {
                controller.finishAndAnnotate()
            }
            .buttonStyle(LongshotBarPillStyle())
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("标注", "Annotate", in: l))

            Button(L10n.tr("复制", "Copy", in: l)) {
                controller.finishAndCopy()
            }
            .buttonStyle(LongshotBarPillStyle())
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("仅复制到剪贴板 (⌘C)", "Copy to Clipboard (⌘C)", in: l))

            Button {
                let forceDialog = NSEvent.modifierFlags.contains(.option)
                controller.finishAndSave(forceDialog: forceDialog)
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                    Text(L10n.tr("保存", "Save", in: l))
                        .lineLimit(1)
                }
            }
            .buttonStyle(LongshotBarPillStyle(role: .primary))
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr(
                "保存到默认位置并复制（Enter / ⌘S，按住 ⌥ 另存为）",
                "Save to default folder & copy (Enter / ⌘S, hold ⌥ for Save As)",
                in: l
            ))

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
