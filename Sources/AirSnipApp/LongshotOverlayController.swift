import AppKit
import Carbon
import SwiftUI
import AirSnipCore

private final class ControlBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class FullScreenBorderPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor
public final class LongshotSessionController: ObservableObject {
    typealias FrameReader = @MainActor (_ measuringOffset: Bool) async throws -> LongshotCaptureSource.Frame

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
    @Published public private(set) var statusHint: String = ""
    @Published public private(set) var thumbnailImage: CGImage?
    @Published public private(set) var isAutoScrolling: Bool = false
    @Published public private(set) var needsAccessibilityAuth: Bool = false
    @Published public private(set) var reachedBottom: Bool = false
    @Published public private(set) var scrollSpeed: LongshotScrollSpeed

    private let screen: NSScreen
    private let viewportTopDown: ASRect
    private let backingScale: Double
    private let initialFallbackCrop: PixelBufferRGBA
    private let targetWindow: WindowSnapCandidate?
    private var config: AirSnipConfig
    private let autoStartRequested: Bool
    private let frameReader: FrameReader?

    private var canvas: LongshotCanvas?
    private var borderWindow: NSPanel?
    private var previewWindow: NSPanel?
    private var controlWindow: ControlBarPanel?
    private(set) var captureLoopTask: Task<Void, Never>?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var globalScrollMonitor: Any?
    private var lifecycle = Lifecycle.ready
    private static var hotkeyOwners: [ObjectIdentifier: ObjectIdentifier] = [:]
    private var installedHotkeyManager: GlobalHotkeyManager?

    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }
    var hasRecordingPermission = ScreenCaptureService.hasScreenCapturePermission
    var hasAccessibilityPermission = AccessibilityService.hasPermission
    var requestAccessibility = AccessibilityService.requestPermissionPrompt
    var openAccessibilitySettings = AccessibilityService.openSystemSettings
    var makeSource: @MainActor (NSScreen, ASRect, PixelBufferRGBA, WindowSnapCandidate?, Set<Int>) async throws -> LongshotFrameSource =
        LongshotCaptureSource.init
    var exportBuffer: (LongshotCanvas) -> PixelBufferRGBA? = { $0.exportBuffer() }
    var makeExportImage: (PixelBufferRGBA) -> CGImage? = { $0.makeCGImage() }

    private var frameSource: LongshotFrameSource?
    @TaskLocal private static var captureGeneration: UUID?
    private var generation = UUID()
    private var needsSourceRebuild = true
    private var requiresExplicitResume = false
    @Published private(set) var exportOnly = false
    private var hasConfirmedFrame = false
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
        self.initialFallbackCrop = initialCrop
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

    public func start() {
        guard lifecycle == .ready else { return }
        lifecycle = .running
        setupWindows()
        installKeyMonitors()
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
        if let s = globalScrollMonitor { NSEvent.removeMonitor(s); globalScrollMonitor = nil }
        let panels = [borderWindow, previewWindow, controlWindow].compactMap { $0 }
        borderWindow = nil
        previewWindow = nil
        controlWindow = nil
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
        reachedBottom = false
        isAutoScrolling = true
        statusHint = ""
        startSessionLoop(initialDelayMs: initialDelayMs)
    }

    public func pauseAutoScrolling(customHint: String? = nil) {
        guard lifecycle == .running, !exportOnly else { return }
        invalidateCapture()
        isAutoScrolling = false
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
        guard lifecycle == .running, !exportOnly else { return }
        _ = requestAccessibility()
        openAccessibilitySettings()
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
        let bWin = FullScreenBorderPanel(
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
        let isEn = config.language.isEnglish
        let barW = min(max(isEn ? 536 : 496, vis.width - 24), isEn ? 584 : 544)
        let barH: CGFloat = 42
        let barX = max(vis.minX + 12, min(vis.maxX - barW - 12, vpAppKit.midX - barW * 0.5))
        let barY: CGFloat
        if vpAppKit.minY - barH - 10 >= vis.minY + 6 {
            barY = vpAppKit.minY - barH - 10
        } else if vpAppKit.maxY + 10 + barH <= vis.maxY - 6 {
            barY = vpAppKit.maxY + 10
        } else {
            barY = max(vis.minY + 14, vpAppKit.minY + 14)
        }

        let cWin = ControlBarPanel(
            contentRect: NSRect(x: barX, y: barY, width: barW, height: barH),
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
        cWin.contentView = FirstMouseHostingView(rootView: LongshotControlBarView(controller: self))
        cWin.orderFrontRegardless()
        self.controlWindow = cWin
    }

    var appLanguage: AppLanguage { config.language }

    private func applyWindowTheme(to win: NSWindow) {
        switch config.theme {
        case .follow: win.appearance = nil
        case .light: win.appearance = NSAppearance(named: .aqua)
        case .dark: win.appearance = NSAppearance(named: .darkAqua)
        }
    }

    private func installKeyMonitors() {
        // 1. Register Carbon session hotkeys so `Space`, `Enter`, `Esc`, `⌘S`, `⌘C`, `⌘Z` are reliably intercepted
        //    and consumed even when Chrome/Safari is focused (preventing browser PageDown / link click / Save Page As).
        let batch = HotkeyBatch()
        let carbonSpecs = batch.registrations.map { (id: $0.id, keyCode: $0.keyCode, modifiers: $0.modifiers.carbonFlags) }
        let hotkeyManager = GlobalHotkeyManager.shared
        if let hotkeyManager {
            installedHotkeyManager = hotkeyManager
            Self.hotkeyOwners[ObjectIdentifier(hotkeyManager)] = ObjectIdentifier(self)
        }
        let registeredIDs = hotkeyManager?.registerTransientHotKeys(carbonSpecs) { [weak self] id in
            guard let self, self.lifecycle == .running, let action = batch.action(for: id) else { return }
            switch action {
            case .toggleScroll: self.toggleAutoScroll()
            case .save: self.finishAndSave()
            case .saveWithDialog: self.finishAndSave(forceDialog: true)
            case .cancel: self.cancel()
            case .copy: self.finishAndCopy()
            case .undo: self.undoLastSegment()
            }
        } ?? []
        let registeredKeys = batch.registrations.filter { registeredIDs.contains($0.id) }

        let handleKey: (NSEvent, Bool) -> Bool = { [weak self] ev, fromGlobalMonitor in
            guard let self, self.lifecycle == .running else { return false }
            let flags = ev.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let keyCode = Int(ev.keyCode)

            func handledByCarbon(_ modifiers: HotkeyModifiers = []) -> Bool {
                fromGlobalMonitor && registeredKeys.contains { $0.keyCode == keyCode && $0.modifiers == modifiers }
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

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { ev in
            Task { @MainActor in
                _ = handleKey(ev, true)
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { ev in
            handleKey(ev, false) ? nil : ev
        }

        // 2. Automatically yield auto-scrolling if the user physically touches the trackpad or rolls a mouse wheel
        globalScrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] ev in
            let isSynthetic = (ev.cgEvent?.getIntegerValueField(.eventSourceUserData) == AccessibilityService.syntheticScrollEventTag)
            guard !isSynthetic else { return }
            let userTouchedTrackpad = (ev.phase != [] || ev.momentumPhase != []) && abs(ev.scrollingDeltaY) > 0
            let userRolledDiscreteWheel = (ev.phase == [] && ev.momentumPhase == [] && abs(ev.scrollingDeltaY) > 0.5)
            guard userTouchedTrackpad || userRolledDiscreteWheel else { return }
            // AppKit dispatches event monitors on the main thread. Do not enqueue an
            // unversioned task that could restart capture after undo or failed export.
            MainActor.assumeIsolated { self?.receivedManualScroll() }
        }
    }

    func receivedManualScroll() {
        guard lifecycle == .running, !exportOnly, !requiresExplicitResume else { return }
        if isAutoScrolling || pendingScroll != nil { pauseAutoScrolling() }
        manualScrollUntil = ProcessInfo.processInfo.systemUptime + 0.85
        if captureLoopTask == nil { startSessionLoop() }
    }

    private func recordingUnavailable() {
        guard hasConfirmedFrame else { cancel(); return }
        exportOnly = true
        invalidateCapture()
        isAutoScrolling = false
        needsAccessibilityAuth = false
        statusHint = L10n.tr("仅可导出", "Export only", in: config.language)
        ToastHUD.show(L10n.tr("录屏权限不可用，仍可保存或复制已确认结果",
                              "Screen Recording unavailable. You can still save or copy confirmed content.", in: config.language),
                      kind: .warning, above: controlWindow)
    }

    private var acceptsCaptureResult: Bool {
        lifecycle == .running && !exportOnly && !Task.isCancelled && Self.captureGeneration == generation
    }

    private func checkCaptureTask() throws {
        guard acceptsCaptureResult else { throw CancellationError() }
    }

    private func startSessionLoop(initialDelayMs: UInt64 = 0) {
        guard lifecycle == .running, !exportOnly else { return }
        captureLoopTask?.cancel()
        generation = UUID()
        let token = generation
        let automatically = isAutoScrolling
        captureLoopTask = Task { @MainActor [weak self] in
            await Self.$captureGeneration.withValue(token) {
                await self?.runCaptureLoop(automatically: automatically, initialDelayMs: initialDelayMs)
            }
        }
    }

    private func runCaptureLoop(automatically: Bool, initialDelayMs: UInt64) async {
        do {
            try await Task.sleep(nanoseconds: initialDelayMs * 1_000_000)
            try checkCaptureTask()
            guard hasRecordingPermission() else { recordingUnavailable(); return }
            let source = frameReader == nil ? try await prepareFrameSource() : nil
            try checkCaptureTask()
            if automatically, let source {
                source.positionCursor()
                try await Task.sleep(nanoseconds: 55_000_000)
                try checkCaptureTask()
            }
            if !hasConfirmedFrame {
                let frame = try await readInitialFrame(from: source)
                try checkCaptureTask()
                canvas?.seed(frame.image, context: frame.context)
                confirmedPosition = frame.position
                originalPosition = frame.position
                hasConfirmedFrame = true
                refreshPreview()
                if pixelHeight >= config.longshotMaxHeight {
                    stopAtHeightLimit()
                    return
                }
            } else if automatically || requiresExplicitResume {
                guard try await resumeAtVerifiedPosition(source) else { return }
            }
            try checkCaptureTask()
            requiresExplicitResume = false
            if automatically, let source {
                try await runAutomaticScroll(source)
            } else {
                try await followManualScroll(source)
            }
        } catch is CancellationError {
            return
        } catch {
            guard acceptsCaptureResult else { return }
            guard hasRecordingPermission() else { recordingUnavailable(); return }
            if case LongshotCaptureSource.Failure.targetChanged = error {
                pauseAutoScrolling(customHint: L10n.tr("目标窗口已变化，请重新框选", "Window changed. Select it again.", in: config.language))
            } else {
                pauseAutoScrolling(customHint: L10n.tr("暂时无法读取画面", "Could not read the selected area", in: config.language))
            }
        }
    }

    private func prepareFrameSource() async throws -> LongshotFrameSource {
        try checkCaptureTask()
        if !needsSourceRebuild, let frameSource { return frameSource }
        let source = try await makeSource(screen, viewportTopDown, initialFallbackCrop, targetWindow, currentOwnWindowIDs())
        try checkCaptureTask()
        frameSource = source
        needsSourceRebuild = false
        return source
    }

    private func readInitialFrame(
        from source: LongshotFrameSource?, delays: [UInt64] = [0, 90, 180, 320],
        matching: (LongshotCaptureSource.Frame) -> Bool = { _ in true }
    ) async throws -> LongshotCaptureSource.Frame {
        for delay in delays {
            try await Task.sleep(nanoseconds: delay * 1_000_000)
            let frame = try await captureLiveFrame(from: source)
            try checkCaptureTask()
            if let frame, matching(frame) { return frame }
        }
        throw LongshotCaptureSource.Failure.frameUnavailable
    }

    private func captureLiveFrame(
        from source: LongshotFrameSource?, measuringOffset: Bool = false
    ) async throws -> LongshotCaptureSource.Frame? {
        try checkCaptureTask()
        do {
            let frame: LongshotCaptureSource.Frame?
            if let frameReader {
                frame = try await frameReader(measuringOffset)
            } else {
                frame = try await source?.capture(measuringOffset: measuringOffset)
            }
            try checkCaptureTask()
            guard let frame, frame.image.width == initialFallbackCrop.width,
                  frame.image.height == initialFallbackCrop.height else {
                throw LongshotCaptureSource.Failure.frameUnavailable
            }
            return frame
        } catch {
            // Even a late error must not be classified as a failure of the current session.
            try checkCaptureTask()
            if error is CancellationError { throw error }
            guard hasRecordingPermission() else {
                recordingUnavailable()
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
        while isAutoScrolling && acceptsCaptureResult {
            if controlWindow?.frame.contains(pointerLocation()) == true {
                try await Task.sleep(nanoseconds: 90_000_000)
                continue
            }

            let points = pendingScroll ?? scrollStep(source)
            if pendingScroll == nil {
                try await source.rememberScrollAnchor(includeViewport: segmentCount == 0)
                try checkCaptureTask()
                guard isAutoScrolling else { return }
                guard source.postScroll(points) else { throw LongshotCaptureSource.Failure.targetChanged }
                pendingScroll = points
            }
            var observation = try await observeScroll(source, delays: [scrollSpeed.settleMilliseconds, 75, 150, 260])
            try checkCaptureTask()
            if isAutoScrolling, observation.result == .failed, source.isAtEnd(observation.position) {
                pendingScroll = nil
                if source.isAtEnd(confirmedPosition), canvas?.isAtCapturedEnd == true, observation.offset == 0 {
                    stopWhenStill(atEnd: true)
                    return
                }
                if tailRecovery == nil {
                    // Keep the same tail recovery active if the next frame needs a rollback.
                    rememberIncompleteTail(observation)
                    let tail = try await observeScroll(source, delays: [150])
                    try checkCaptureTask()
                    let capturedEnd = source.isAtEnd(tail.position) && canvas?.isAtCapturedEnd == true
                    if tail.result != .failed, tail.result != .still || capturedEnd || tailRecovery == nil {
                        observation = tail
                        if isAutoScrolling, tail.result != .limitReached, capturedEnd {
                            stopWhenStill(atEnd: true)
                            return
                        }
                    }
                }
            }
            if !isAutoScrolling {
                pendingScroll = nil
                captureLoopTask = nil
                if observation.result == .limitReached { stopAtHeightLimit() }
                return
            }
            let measuredEnd = source.isAtEnd(observation.position)
            switch observation.result {
            case .appended(let offset, _), .revisited(let offset):
                pendingScroll = nil
                stationarySince = nil
                stationaryCount = 0
                if (observation.position ?? 0) < 0.9999 {
                    let gain = Double(offset) / backingScale / Double(points)
                    scrollGain = max(0.5, min(4, gain))
                }
            case .still:
                pendingScroll = nil
                if measuredEnd {
                    stopWhenStill(atEnd: true)
                    return
                }
                let now = ProcessInfo.processInfo.systemUptime
                stationarySince = stationarySince ?? now
                stationaryCount += 1
                guard stationaryCount >= 3, now - (stationarySince ?? now) >= 1.1 else { continue }
                if tailRecovery != nil {
                    stopWithIncompleteTail()
                    return
                }
                if segmentCount == 0 && source.tryAnotherScrollPoint() {
                    source.positionCursor()
                    stationarySince = nil
                    stationaryCount = 0
                    continue
                }
                stopWhenStill(atEnd: false)
                return
            case .limitReached:
                stopAtHeightLimit()
                return
            case .failed:
                pendingScroll = nil
                var recovered = false
                if recoveredAtHeight != pixelHeight {
                    recoveredAtHeight = pixelHeight
                    let reverse = observation.offset.flatMap { $0 != 0 ? wheelPoints(for: -$0) : nil } ?? -points
                    recovered = try await recoverLastPosition(source, reverseScroll: reverse, preferWheel: tailRecovery != nil)
                    try checkCaptureTask()
                    if recovered {
                        stepScale = max(0.12, stepScale * 0.5)
                    }
                }
                guard isAutoScrolling else {
                    captureLoopTask = nil
                    return
                }
                if pixelHeight >= config.longshotMaxHeight {
                    stopAtHeightLimit()
                    return
                }
                if !recovered {
                    if tailRecovery != nil {
                        stopWithIncompleteTail()
                        return
                    }
                    let restarted = try await restartFromStart(source)
                    try checkCaptureTask()
                    guard restarted else {
                        stopAfterInterruption()
                        return
                    }
                }
                stationarySince = nil
                stationaryCount = 0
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

    private func observeScroll(
        _ source: LongshotFrameSource, delays: [UInt64], reconnectEarlier: Bool = false
    ) async throws -> ScrollObservation {
        var observation: ScrollObservation = (.failed, nil, nil)
        for (attempt, delay) in delays.enumerated() {
            try await Task.sleep(nanoseconds: delay * 1_000_000)
            let captured = try await captureLiveFrame(from: source, measuringOffset: true)
            try checkCaptureTask()
            guard let frame = captured else { continue }
            let finalAttempt = attempt == delays.count - 1
            if segmentCount == 0, source.hasInnerViewportAnchor, frame.measurement?.viewportRows == nil, !finalAttempt {
                continue
            }
            let previousPosition = confirmedPosition
            var result = processFrame(frame, automatic: true, verifyStationary: finalAttempt)
            if result == .failed, reconnectEarlier, finalAttempt, let step = reconnect(frame) {
                result = step
            }
            let movement = canvas?.unstitchedOffset ?? frame.measurement?.offset
            switch result {
            case .appended, .revisited, .limitReached:
                source.confirmViewport(from: frame, previousPosition: previousPosition)
                updateTailRecovery(position: frame.position, source: source)
                return (result, frame.position, movement)
            case .still:
                if frame.measurement?.offset == 0, updateTailRecovery(position: frame.position, source: source) {
                    confirmedPosition = frame.position
                } else if hasChangedPosition(frame.position) || (source.isAtEnd(frame.position) && canvas?.isAtCapturedEnd != true) {
                    result = .failed
                }
                observation = (result, frame.position, movement)
            case .failed:
                observation = (.failed, frame.position, movement)
            }
        }
        return observation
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

    private func recoverLastPosition(_ source: LongshotFrameSource, reverseScroll: Int, preferWheel: Bool) async throws -> Bool {
        var restored = false
        if !preferWheel, let confirmedPosition {
            restored = await source.restorePosition(confirmedPosition)
            try checkCaptureTask()
        }
        guard isAutoScrolling else { return false }
        if !restored, !source.postScroll(reverseScroll) { return false }
        let observation = try await observeScroll(source, delays: [100, 140, 260], reconnectEarlier: true)
        try checkCaptureTask()
        switch observation.result {
        case .still:
            return true
        case .appended, .revisited:
            return true
        case .limitReached:
            return false
        case .failed:
            if source.isAtEnd(observation.position) {
                rememberIncompleteTail(observation)
            }
            return false
        }
    }

    private func restartFromStart(_ source: LongshotFrameSource) async throws -> Bool {
        guard !triedRestart, let canvas else { return false }
        triedRestart = true
        let offset = canvas.viewportOffset + (canvas.unstitchedOffset ?? 0)
        if offset != 0, !source.postScroll(wheelPoints(for: -offset)) { return false }
        var firstFrame = try await readRestartFrame(from: source, checking: canvas)
        try checkCaptureTask()
        if firstFrame == nil, let originalPosition {
            let restored = await source.restorePosition(originalPosition)
            try checkCaptureTask()
            if restored {
                source.positionCursor()
                firstFrame = try await readRestartFrame(from: source, checking: canvas)
                try checkCaptureTask()
            }
        }
        if firstFrame == nil, let nearbyFrame = try await captureLiveFrame(from: source) {
            try checkCaptureTask()
            if matchesStart(nearbyFrame, in: source, checking: canvas) {
                firstFrame = nearbyFrame
            } else if let remainingOffset = canvas.offsetFromStart(in: nearbyFrame.context), remainingOffset != 0 {
                guard isAutoScrolling, source.postScroll(wheelPoints(for: -remainingOffset)) else { return false }
                firstFrame = try await readRestartFrame(from: source, checking: canvas)
            }
        }
        guard let frame = firstFrame else { return false }

        try checkCaptureTask()
        let newCanvas = LongshotCanvas(width: canvas.width, frameHeight: canvas.frameHeight,
                                       params: canvas.params, maxHeight: canvas.maxHeight)
        newCanvas.seed(frame.image, context: frame.context)
        self.canvas = newCanvas
        confirmedPosition = frame.position
        recoveredAtHeight = nil
        stepScale = min(stepScale, 0.5)
        source.resetScrollAnchor()
        statusHint = L10n.tr("正在从头重截", "Restarting from the original selection", in: config.language)
        refreshPreview()
        return true
    }

    private func readRestartFrame(from source: LongshotFrameSource, checking canvas: LongshotCanvas) async throws -> LongshotCaptureSource.Frame? {
        do {
            return try await readInitialFrame(from: source, delays: [scrollSpeed.settleMilliseconds, 90, 180, 320]) { frame in
                matchesStart(frame, in: source, checking: canvas)
            }
        } catch LongshotCaptureSource.Failure.frameUnavailable {
            return nil
        }
    }

    private func matchesStart(
        _ frame: LongshotCaptureSource.Frame, in source: LongshotFrameSource, checking canvas: LongshotCanvas
    ) -> Bool {
        let positionMatches = source.positionTracksViewport && originalPosition != nil && originalPosition == frame.position
        return canvas.isAtStart(frame.image, context: frame.context, positionMatches: positionMatches)
    }

    private func resumeAtVerifiedPosition(_ source: LongshotFrameSource?) async throws -> Bool {
        let current = try await readInitialFrame(from: source)
        try checkCaptureTask()
        if reconnect(current) != nil { return true }

        if let source, let confirmedPosition {
            let restored = await source.restorePosition(confirmedPosition)
            try checkCaptureTask()
            if restored {
                for delay: UInt64 in [130, 200, 300] {
                    try await Task.sleep(nanoseconds: delay * 1_000_000)
                    let frame = try await captureLiveFrame(from: source)
                    try checkCaptureTask()
                    if let frame, reconnect(frame) != nil { return true }
                }
            }
        }
        pauseAutoScrolling(customHint: L10n.tr("无法确认当前位置，请重新框选", "Could not confirm this position. Select again.", in: config.language))
        return false
    }

    private func reconnect(_ frame: LongshotCaptureSource.Frame) -> LongshotStepResult? {
        guard let canvas else { return nil }
        let step = canvas.reconnect(frame.image, context: frame.context, positionIsUnchanged: isConfirmedPosition(frame.position))
        guard step != .failed, step != .still || !hasChangedPosition(frame.position) else { return nil }
        accept(step, position: frame.position)
        if step == .limitReached { stopAtHeightLimit() }
        pendingScroll = nil
        return step
    }

    private func followManualScroll(_ source: LongshotFrameSource?) async throws {
        while acceptsCaptureResult {
            try await Task.sleep(nanoseconds: 100_000_000)
            try checkCaptureTask()
            if needsAccessibilityAuth, hasAccessibilityPermission() {
                needsAccessibilityAuth = false
                statusHint = ""
                if segmentCount == 0 {
                    needsSourceRebuild = true
                    beginAutoScrolling()
                    return
                }
            }
            guard ProcessInfo.processInfo.systemUptime < manualScrollUntil else { continue }
            let captured = try await captureLiveFrame(from: source)
            try checkCaptureTask()
            guard let frame = captured else { continue }
            switch processFrame(frame, automatic: false) {
            case .appended, .revisited:
                pendingScroll = nil
                statusHint = ""
            case .still:
                break
            case .failed:
                statusHint = L10n.tr("拼接中断，可继续或保留结果", "Stitching stopped. Resume or keep the result.", in: config.language)
            case .limitReached:
                stopAtHeightLimit()
                return
            }
        }
    }

    private func processFrame(
        _ frame: LongshotCaptureSource.Frame, automatic: Bool, verifyStationary: Bool = false
    ) -> LongshotStepResult {
        guard let canvas else { return .still }
        let measurement = frame.measurement.flatMap {
            $0.offset != 0 || (verifyStationary && frame.position == nil) ? $0 : nil
        } ?? (isConfirmedPosition(frame.position) ? LongshotScrollMeasurement(offset: 0) : nil)
        let preservingEnd = automatic && frameSource?.isAtEnd(confirmedPosition) == true
            && frameSource?.isAtEnd(frame.position) == true
        let step = canvas.push(frame.image, context: frame.context, downwardOnly: automatic,
                               refreshStationaryFrame: !hasChangedPosition(frame.position),
                               measurement: measurement, preserveVerifiedEnd: preservingEnd)
        accept(step, position: frame.position)
        return step
    }

    private func accept(_ step: LongshotStepResult, position: Double?) {
        switch step {
        case .appended, .limitReached:
            confirmedPosition = position
            reachedBottom = false
            refreshPreview()
        case .revisited:
            confirmedPosition = position
        case .still, .failed:
            break
        }
    }

    private func refreshPreview() {
        guard let canvas else { return }
        pixelHeight = canvas.totalHeight
        segmentCount = canvas.segmentCount
        canUndo = canvas.canUndo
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
        guard undoAvailable else { return }
        if pendingScroll != nil {
            requiresExplicitResume = true
            pauseAutoScrolling()
        } else if isAutoScrolling { pauseAutoScrolling() }
        guard let canvas, canvas.undoLast() else { return }
        reachedBottom = false
        refreshPreview()
        if !exportOnly { statusHint = "" }
    }

    private func currentOwnWindowIDs() -> Set<Int> {
        var ids = Set<Int>()
        if let id = borderWindow?.windowNumber, id > 0 { ids.insert(id) }
        if let id = previewWindow?.windowNumber, id > 0 { ids.insert(id) }
        if let id = controlWindow?.windowNumber, id > 0 { ids.insert(id) }
        return ids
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
        return L10n.tr("自动翻页", "Auto-Scroll", in: l)
    }

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let l = controller.appLanguage

        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor(palette: p))
                    .frame(width: 6.5, height: 6.5)
                Text("\(controller.pixelWidth) × \(controller.pixelHeight)")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(p.inkMono)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                if !controller.statusHint.isEmpty {
                    Text(controller.statusHint)
                        .font(.system(size: 11))
                        .foregroundStyle(p.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .layoutPriority(-1)

            Spacer(minLength: 2)

            if controller.needsAccessibilityAuth {
                Button(L10n.tr("授权", "Grant", in: l)) {
                    controller.openAccessibilityAuthorization()
                }
                .buttonStyle(LongshotBarPillStyle(role: .warning))
                .fixedSize(horizontal: true, vertical: false)
                .help(L10n.tr("打开辅助功能权限设置", "Open Accessibility Settings", in: l))
            }

            Button {
                controller.toggleAutoScroll()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: controller.isAutoScrolling ? "pause.fill" : "play.fill")
                        .font(.system(size: 9.5, weight: .bold))
                    Text(autoScrollButtonLabel)
                        .lineLimit(1)
                }
            }
            .buttonStyle(LongshotBarPillStyle(role: controller.isAutoScrolling ? .activeThumb : .secondary))
            .fixedSize(horizontal: true, vertical: false)
            .disabled(controller.exportOnly)
            .help(L10n.tr("自动翻页 / 暂停 (Space)", "Auto-Scroll / Pause (Space)", in: l))

            Button {
                controller.cycleScrollSpeed()
            } label: {
                Text(controller.scrollSpeed.title(in: l))
                    .lineLimit(1)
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
            .disabled(!controller.undoAvailable)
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
    }
}
