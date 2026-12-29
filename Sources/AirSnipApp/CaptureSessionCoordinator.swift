import AppKit
import Carbon
import CoreGraphics
import AirSnipCore

private final class OverlayPanel: NSPanel {
    var onBecomeKey: (() -> Void)?

    var permitsFocus: () -> Bool = { true }
    override var canBecomeKey: Bool { permitsFocus() }
    override var canBecomeMain: Bool { permitsFocus() }

    override func becomeKey() {
        // AppKit can reset the cursor after posting didBecomeKey.
        super.becomeKey()
        onBecomeKey?()
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
enum DirectionalResizeCursor {
    private static var cache: [Int: NSCursor] = [:]

    static func cursor(for handle: ResizeHandle) -> NSCursor {
        let angleSteps: Int
        switch handle {
        case .left, .right:
            angleSteps = 0      // 0°  (↔)
        case .topLeft, .bottomRight:
            angleSteps = 45     // 45° (↖↘)
        case .top, .bottom:
            angleSteps = 90     // 90° (↕)
        case .topRight, .bottomLeft:
            angleSteps = -45    // -45° (↙↗)
        }
        if let existing = cache[angleSteps] {
            return existing
        }
        let size = NSSize(width: 20, height: 20)
        let img = NSImage(size: size, flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.translateBy(x: 10, y: 10)
            ctx.rotate(by: CGFloat(angleSteps) * .pi / 180.0)

            // Build double-headed arrow silhouette centered at (0, 0) along X axis
            let tip: CGFloat = 7.6
            let headBase: CGFloat = 3.4
            let wing: CGFloat = 3.5
            let shaftHalf: CGFloat = 1.05
            let p = CGMutablePath()
            p.addLines(between: [
                CGPoint(x: -tip, y: 0), CGPoint(x: -headBase, y: -wing), CGPoint(x: -headBase, y: -shaftHalf),
                CGPoint(x: headBase, y: -shaftHalf), CGPoint(x: headBase, y: -wing), CGPoint(x: tip, y: 0),
                CGPoint(x: headBase, y: wing), CGPoint(x: headBase, y: shaftHalf),
                CGPoint(x: -headBase, y: shaftHalf), CGPoint(x: -headBase, y: wing),
            ])
            p.closeSubpath()

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: 0.8), blur: 1.6, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35))
            ctx.setLineJoin(.round)
            ctx.stroke(p, color: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), width: 2.2)
            ctx.restoreGState()

            ctx.fill(p, color: CGColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1))
            return true
        }
        let c = NSCursor(image: img, hotSpot: NSPoint(x: 10, y: 10))
        cache[angleSteps] = c
        return c
    }
}

struct ToolbarVerificationSample {
    let buttons: [(id: String, rect: CGRect)]
    let hasSecondaryBar: Bool

    var buttonIDs: [String] { buttons.map { $0.id } }
}

enum OverlayPresentation {
    case fullscreen
    case windowedPin(level: NSWindow.Level, opacity: CGFloat, toolbarScale: CGFloat)

    var windowedToolbarScale: CGFloat? {
        guard case .windowedPin(_, _, let scale) = self else { return nil }
        return scale
    }
}

struct AnnotationImage {
    let pixels: ImagePixelSource
    var cgImage: CGImage { pixels.image }
    let pixelsPerPoint: CGSize
    let outputScale: Double
    let window: (ownerName: String, includeShadow: Bool)?
    var projectedRect: ASRect? = nil
    var pinProjection: AnnotationProjection? = nil
}

struct PinAnnotationEntry {
    let assetID: UUID?
    let document: AnnotationDocument.Snapshot
}

enum OverlayCanvasSource {
    case released
    case screen(CapturedScreenSnapshot, lockedSelection: ASRect? = nil)
    case fixedImage(AnnotationImage, displayRect: ASRect)
}

// AppKit may send a menu action before the tracking loop has returned.
// The default-mode fence is still needed when didEndTracking precedes the action.
@MainActor
final class CaptureMenuGate: NSObject {
    private var tracking: Set<ObjectIdentifier> = []
    private var pending: [CheckedContinuation<Void, Never>] = []
    private var closingWindows: Set<Int> = []
    private(set) var excludedWindows: Set<Int> = []

    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(beginTracking(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(endTracking(_:)), name: NSMenu.didEndTrackingNotification, object: nil)
    }

    func prepareCapture(fromMenu: Bool) async {
        excludedWindows = []
        guard fromMenu else { return }
        let visible = Self.ownPopupWindows()
        await withCheckedContinuation { continuation in
            pending.append(continuation)
            scheduleReadyCaptures()
        }
        excludedWindows = closingWindows.union(visible).union(Self.ownPopupWindows())
        closingWindows.removeAll()
    }

    @objc private func beginTracking(_ notice: Notification) {
        guard let menu = notice.object as? NSMenu else { return }
        if tracking.isEmpty { closingWindows.removeAll() }
        tracking.insert(ObjectIdentifier(menu))
    }

    @objc private func endTracking(_ notice: Notification) {
        guard let menu = notice.object as? NSMenu, tracking.remove(ObjectIdentifier(menu)) != nil else { return }
        closingWindows.formUnion(Self.ownPopupWindows())
        scheduleReadyCaptures()
    }

    private func scheduleReadyCaptures() {
        guard tracking.isEmpty, !pending.isEmpty else { return }
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.tracking.isEmpty else { return }
                let ready = self.pending
                self.pending.removeAll()
                ready.forEach { $0.resume() }
            }
        }
    }

    private static func ownPopupWindows() -> Set<Int> {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [] }
        let pid = Int(ProcessInfo.processInfo.processIdentifier)
        let level = Int(CGWindowLevelForKey(.popUpMenuWindow))
        return Set(windows.compactMap { entry -> Int? in
            guard entry[kCGWindowOwnerPID as String] as? Int == pid,
                  let layer = entry[kCGWindowLayer as String] as? Int, layer >= level else { return nil }
            return entry[kCGWindowNumber as String] as? Int
        })
    }
}

@MainActor
public final class CaptureSessionCoordinator: NSObject {
    public enum SessionMode {
        case normalCapture
        case directWindowCapture
        case directOCRCapture
        case directLongshotCapture
        case pinAnnotation(PinWindowController)
        case standaloneImageEdit(CGImage, Double, NSScreen)
    }

    public var isDirectWindowCapture: Bool {
        if case .directWindowCapture = mode { return true }
        return false
    }

    public var isDirectOCRCapture: Bool {
        if case .directOCRCapture = mode { return true }
        return false
    }

    public var isDirectLongshotCapture: Bool {
        if case .directLongshotCapture = mode { return true }
        return false
    }

    public var isPinAnnotation: Bool {
        pinBeingAnnotated != nil
    }

    var pinBeingAnnotated: PinWindowController? {
        if case .pinAnnotation(let pin) = mode { pin } else { nil }
    }

    var isScreenCapture: Bool {
        if case .pinAnnotation = mode { return false }
        if case .standaloneImageEdit = mode { return false }
        return true
    }

    public var canToggleWindowPickerWithSpace: Bool {
        switch mode {
        case .normalCapture, .directWindowCapture: true
        default: false
        }
    }

    private struct ColorCopyConfirmation {
        let id: UUID
        let canvas: OverlayCanvasView
        let cancel: @MainActor () -> Void
    }

    private(set) var screenControllers: [OverlayScreenController] = []
    private var trackingMenus: Set<ObjectIdentifier> = []
    enum Phase: Equatable {
        case openingPin, editing, saving(UUID), terminated
    }
    private(set) var phase: Phase = .editing
    var liveDisplays = CaptureDisplay.connected
    private var topology: [CGDirectDisplayID: CaptureDisplay] = [:]

    @objc func reconcileDisplays() {
        guard phase != .terminated else { return }
        let displays = liveDisplays()
        let next = Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0) })
        guard next != topology else { return }
        let previous = topology
        topology = next
        // If every original display disappeared before the first drag, keep a usable frozen canvas.
        let needsFallback = !screenControllers.contains { controller in controller.sourceID.flatMap { next[$0] } != nil }
        let draft = protectedHost ?? screenControllers.first { $0.canvasView.hasCommittedSelection }
            ?? (needsFallback ? screenControllers.first : nil)
        let host = draft.flatMap { $0.hostID.flatMap { next[$0] } ?? displays.first }
        var refocusDraft = false
        for controller in screenControllers {
            let target = controller === draft ? host : controller.sourceID.flatMap { next[$0] }
            // Leave the other frozen canvas intact beneath a relocated editor.
            let available = target != nil && (controller === draft || target?.id != host?.id)
            let previousHost = controller.hostID.flatMap { previous[$0] }
            guard controller.available != available || (available && previousHost != target) else { continue }
            if controller.canvasView === interactionCanvas { invalidateSelection() }
            if controller.canvasView === hoverCanvas { setHoverTarget(nil) }
            controller.canvasView.endDrag()
            controller.canvasView.resetWindowHits()
            clearPixelCache()
            clearPreview()
            controller.available = available
            guard available, let target else { controller.panel.orderOut(nil); continue }
            controller.project(on: target, fittingDraft: controller === draft)
            if phase == .editing { controller.show() }
            if controller === draft { refocusDraft = true }
        }
        if phase == .editing, refocusDraft {
            markCursorNeedsSync()
            draft?.focusWindow()
        }
        refreshCursor()
    }

    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }
    var didScanWindows: (() -> Void)?
    private weak var hoverCanvas: OverlayCanvasView?
    private var hoverSampleTime: TimeInterval = 0
    private weak var interactionCanvas: OverlayCanvasView?
    private(set) var selectionVersion: UInt64 = 0
    private var windowRequest: UUID?
    private(set) var windowTask: Task<Void, Never>?

    private var protectedHost: OverlayScreenController? {
        screenControllers.first { $0.canvasView.protectsSource }
    }

    var hasProtectedSource: Bool { protectedHost != nil }

    func protectsOtherSource(from canvas: OverlayCanvasView) -> Bool {
        screenControllers.contains { $0.canvasView !== canvas && $0.canvasView.protectsSource }
    }

    func hasOtherSelection(than canvas: OverlayCanvasView) -> Bool {
        screenControllers.contains { $0.canvasView !== canvas && $0.canvasView.hasCommittedSelection }
    }

    private weak var refocusTarget: OverlayCanvasView?

    fileprivate func permitsFocus(_ canvas: OverlayCanvasView) -> Bool {
        phase == .editing && !protectsOtherSource(from: canvas)
            && (refocusTarget === canvas || !hasOtherSelection(than: canvas))
    }

    private struct DiscardConfirmation {
        let canvas: OverlayCanvasView
        let revision: UInt64
        let deadline: TimeInterval

        @MainActor func isValid(for draft: OverlayCanvasView, at time: TimeInterval) -> Bool {
            canvas === draft && revision == draft.editRevision && time < deadline
        }
    }
    private static let draftNoticeDuration: TimeInterval = 1.8
    private var draftNotice: ToastHUD.Presentation?
    private(set) weak var noticeCanvas: OverlayCanvasView?
    private var discardConfirmation: DiscardConfirmation?
    var discardClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    func draftInputChanged(on canvas: OverlayCanvasView? = nil) {
        guard let discardConfirmation, canvas == nil || canvas === discardConfirmation.canvas else { return }
        dismissDraftNotice()
    }

    func attemptDiscard(on canvas: OverlayCanvasView) {
        guard config.confirmCancel,
              let draft = screenControllers.first(where: { $0.canvasView.requiresDiscardConfirmation })?.canvasView else {
            cancelSession()
            return
        }
        let now = discardClock()
        if discardConfirmation?.isValid(for: draft, at: now) == true {
            cancelSession()
        } else {
            showDraftNotice(L10n.tr("再按一次 Esc 退出", "Press Esc again to discard annotations"),
                            on: canvas, isConfirmation: true)
            discardConfirmation = DiscardConfirmation(canvas: draft, revision: draft.editRevision,
                                                       deadline: discardClock() + Self.draftNoticeDuration)
        }
    }

    private func showDraftNotice(_ message: String, on canvas: OverlayCanvasView, isConfirmation: Bool = false) {
        draftNotice = ToastHUD.show(message, kind: isConfirmation ? .warning : .information,
                                    duration: Self.draftNoticeDuration, above: canvas.window,
                                    sourceDisplayID: canvas.ownerController?.hostID, isConfirmation: isConfirmation) { [weak self] ended in
            guard let self, self.draftNotice == ended else { return }
            self.draftNotice = nil
            self.discardConfirmation = nil
            let canvas = self.noticeCanvas
            self.noticeCanvas = nil
            canvas?.repaint()
        }
        noticeCanvas = canvas
        canvas.repaint()
    }

    private func dismissDraftNotice() {
        if let draftNotice { ToastHUD.dismiss(draftNotice) }
    }

    func handleRightClick(on canvas: OverlayCanvasView) {
        guard phase == .editing, trackingMenus.isEmpty, NSApp.modalWindow == nil,
              canvas.window?.attachedSheet == nil else { return }
        guard isScreenCapture else {
            if !canvas.finishLocalRightClick() { attemptDiscard(on: canvas) }
            return
        }
        if let drag = draggingCanvas {
            drag.handleRightClickDuringDrag()
            return
        }
        if windowRequest != nil {
            invalidateSelection()
            return
        }
        if canvas.finishLocalRightClick() { return }
        let canvases = screenControllers.map(\.canvasView)
        if let draft = canvases.first(where: { $0.hasDraft }) {
            if discardConfirmation?.isValid(for: draft, at: discardClock()) == true { return }
            draftInputChanged()
            showDraftNotice(draft.retentionMessage, on: canvas)
            return
        }
        if let selected = canvases.first(where: { $0.hasCommittedSelection }) {
            // A different canvas cannot dismiss an open palette by clearing its frame.
            if selected.hasOpenColorPicker { return }
            selected.clearForReselection()
            return
        }
        attemptDiscard(on: canvas)
    }

    func interact(with canvas: OverlayCanvasView) {
        guard permitsFocus(canvas), interactionCanvas !== canvas,
              screenControllers.contains(where: { $0.canvasView === canvas }) else { return }
        invalidateSelection()
        interactionCanvas = canvas
    }

    func invalidateSelection() {
        selectionVersion += 1
        windowRequest = nil
        windowTask?.cancel()
        windowTask = nil
        clearColorCopyConfirmation()
    }

    func isCapturing(on canvas: OverlayCanvasView) -> Bool {
        windowRequest != nil && interactionCanvas === canvas
    }

    func requestWindow(on canvas: OverlayCanvasView, windowID: UInt32, scale: Double,
                                   accept: @escaping (CapturedWindowImage?) -> Void) {
        guard permitsFocus(canvas), windowRequest == nil, interactionCanvas === canvas,
              screenControllers.contains(where: { $0.canvasView === canvas }) else { return }
        guard !canvas.protectsSource else { return }
        guard hasWindowCapturePermission() else { cancelSession(); return }
        let request = UUID()
        let version = selectionVersion
        windowRequest = request
        let capture = captureIsolatedWindow
        windowTask = Task { @MainActor [weak self, weak canvas] in
            guard !Task.isCancelled else { return }
            let image = await capture(windowID, scale)
            guard let self, let canvas, self.phase == .editing, self.windowRequest == request,
                  self.selectionVersion == version, self.interactionCanvas === canvas,
                  canvas.ownerController?.coordinator === self else { return }
            self.windowRequest = nil
            self.windowTask = nil
            guard self.permitsFocus(canvas), !canvas.protectsSource else { return }
            self.clearColorCopyConfirmation()
            guard self.hasWindowCapturePermission() else { self.cancelSession(); return }
            accept(image)
        }
    }
    private var colorCopyConfirmation: ColorCopyConfirmation?
    var spacePressed = false
    private(set) var config: AirSnipConfig {
        didSet {
            if config.windowSnap != oldValue.windowSnap {
                for controller in screenControllers where !controller.canvasView.windowPickerMode {
                    controller.canvasView.resetWindowHits()
                }
            }
        }
    }
    let presentation: OverlayPresentation
    public private(set) var mode: SessionMode

    private(set) var outputDisplayID: CGDirectDisplayID?
    enum CopyStep {
        case preparing, committedEditors, cropped, baked, prepared, overlayClosed, publicationReturned
    }
    var observeCopyStep: ((CopyStep) -> Void)?
    var copyOutput: ((PinAnnotationOutput, Double) -> Void)?
    public var onCompleteCopy: ((CGImage, Double) -> Void)? {
        get {
            guard let copyOutput else { return nil }
            return { image, scale in copyOutput(PinAnnotationOutput(image: image, state: nil), scale) }
        }
        set {
            guard let copyImage = newValue else {
                copyOutput = nil
                return
            }
            copyOutput = { output, scale in copyImage(output.image, scale) }
        }
    }
    var saveImage: ((CGImage, Double, Bool, AirSnipConfig, SaveCommitPermit, @escaping (OutputService.SaveResult) -> Void) -> Void)?
    var canPrepareNewPin: ((_ pixelBytes: Int) -> Bool)?
    var reservePin: ((PinAnnotationOutput, Double, CGPoint?) -> PinWindowController?)?
    public var onCompletePin: ((CGImage, Double, CGPoint?) -> Void)?
    public var onStartOCR: ((CGImage, NSPoint?) -> Void)?
    public var onStartLongshot: ((NSScreen, ASRect, PixelBufferRGBA, WindowSnapCandidate?, Bool) -> Void)?
    var getShowCompletionToast: (() -> Bool)?
    var endPreferenceGesture: (() -> Void)?
    var onUpdatePreferences: ((@escaping (inout AirSnipConfig) -> Void) -> Void)?
    public var onSessionEnded: (() -> Void)?
    private var saveProgress: ToastHUD.Presentation?
    private var pendingPinState: PinAnnotationState?
    private var pinDecode: Task<CGImage?, Never>?
    private(set) var savePermit: SaveCommitPermit?
    var didSave: ((OutputService.SaveOutcome) -> Void)?
    var makePixelSource: (CGImage) -> ImagePixelSource? = ImagePixelSource.init
    var readPixels: (ImagePixelSource, PixelRect) -> PixelBufferRGBA? = { $0.pixels(in: $1) }
    private weak var previewCanvas: OverlayCanvasView?
    private var previewCache: BlurPreview?
    var blurPreviewQueue: DispatchQueue?
    func preview(for canvas: OverlayCanvasView) -> BlurPreview {
        if previewCanvas === canvas, let previewCache { return previewCache }
        let invalidate: (CGRect) -> Void = { [weak canvas] rect in canvas?.blurPreviewTileReady(in: rect) }
        previewCanvas = canvas
        if let previewCache { previewCache.changeSource(invalidate: invalidate); return previewCache }
        let cache = BlurPreview(workerQueue: blurPreviewQueue, missingTile: isPinAnnotation ? .coverSource : .showSource,
                                coveredObjectIDs: isPinAnnotation ? canvas.entryBlurIDs : nil,
                                invalidate: invalidate)
        previewCache = cache
        return cache
    }

    func clearPreview() {
        previewCache?.changeSource { _ in }
        previewCanvas = nil
    }

    private var colorTile: (source: ObjectIdentifier, rect: PixelRect, pixels: PixelBufferRGBA)?

    func clearPixelCache() { colorTile = nil }

    func colorSample(_ image: CGImage, x: Int, y: Int) -> (Int, Int) -> RGBAColor? {
        let request = PixelRect(x: x - 5, y: y - 5, width: 11, height: 11).clamped(toWidth: image.width, height: image.height)
        let id = ObjectIdentifier(image)
        if colorTile?.source != id || colorTile?.rect != request {
            colorTile = readPixels(ImagePixelSource(image), request).map { (id, request, $0) }
        }
        let pixels = colorTile?.pixels
        return { x, y in pixels?.pixel(x: x - request.x, y: y - request.y) }
    }
    var bakeAnnotations = AnnotationRenderer.bakeOutput(rawSelection:objects:selectionOrigin:pixelsPerPoint:)
    var copyCropPixels = OverlayCanvasView.copyCropPixels
    var addWindowShadow = AnnotationRenderer.applyWindowDropShadow(to:scale:)
    var hasWindowCapturePermission = ScreenCaptureService.hasScreenCapturePermission
    var captureIsolatedWindow = ScreenCaptureService.captureSingleWindow(windowID:fallbackScale:)
    var writeColorToClipboard: (String) -> Bool = { OutputService.copyStringToClipboard($0) }
    var scheduleColorCopyConfirmation: FeedbackScheduler = scheduleFeedback
    private static let cursorSyncFallbackIntervals: [TimeInterval] = [0.03, 0.05, 0.08, 0.14] // 30, 80, 160, 300 ms
    private struct CursorSyncState {
        var needsSync = true
        var attempt = 0
        var token: UInt64 = 0
        var cancel: (@MainActor () -> Void)?
    }
    var hasWindowServerCursorAuthority: (NSPoint, Int) -> Bool = { point, windowNumber in
        NSRunningApplication.current.isActive
            || NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == windowNumber
    }
    var scheduleCursorSync: FeedbackScheduler = scheduleFeedback
    private var cursorSync = CursorSyncState()

    var showsCompletionToast: Bool {
        getShowCompletionToast?() ?? config.showCompletionToast
    }

    public init(config: AirSnipConfig, mode: SessionMode = .normalCapture) {
        self.config = config
        self.mode = mode
        if case .pinAnnotation(let pin) = mode, !config.pinAnnotationCoversDesktop {
            // Keep panel geometry and toolbar scale in sync throughout the session.
            presentation = .windowedPin(
                level: pin.window.level,
                opacity: pin.opacity,
                toolbarScale: CGFloat(config.uiScale.factor)
            )
        } else {
            presentation = .fullscreen
        }
        super.init()
    }

    public var activeWindowNumbers: Set<Int> {
        Set(screenControllers.map { $0.panel.windowNumber })
    }

    public var hasVisibleWindows: Bool {
        screenControllers.contains { $0.panel.isVisible }
    }

    public var allPanelsPersistOnDeactivate: Bool {
        !screenControllers.isEmpty && screenControllers.allSatisfy { !$0.panel.hidesOnDeactivate }
    }

    public var allPanelsZeroAnimationAndExactFrame: Bool {
        !screenControllers.isEmpty && screenControllers.allSatisfy {
            $0.panel.animationBehavior == .none && $0.panel.frame == $0.expectedFrame
        }
    }

    func renderToolbarVerificationSample(selection: ASRect? = nil) -> ToolbarVerificationSample? {
        screenControllers.first?.canvasView.renderVerificationSample(selection: selection)
    }

    public func renderIsolatedWindowVerificationSample(windowImage: CGImage, rect: ASRect, includeShadow: Bool) -> CGImage? {
        guard let ctrl = screenControllers.first else { return nil }
        return ctrl.canvasView.renderIsolatedWindowVerificationSample(windowImage: windowImage, rect: rect, includeShadow: includeShadow)
    }

    public func renderStandaloneAnnotatedOutputSample() -> CGImage? {
        guard let ctrl = screenControllers.first else { return nil }
        return ctrl.canvasView.renderStandaloneAnnotatedOutputSample()
    }

    public func refocus() {
        guard phase == .editing else { return }
        let target = protectedHost ?? overlay(at: pointerLocation())?.controller ?? screenControllers.first { $0.panel.isVisible }
        if let target, target.available {
            refocusTarget = target.canvasView
            target.focusWindow()
            refocusTarget = nil
        }
        refreshCursor()
    }

    private func presentOverlays(_ controllers: [OverlayScreenController]) {
        clearColorCopyConfirmation()
        if screenControllers.isEmpty {
            topology = Dictionary(uniqueKeysWithValues: liveDisplays().map { ($0.id, $0) })
            let notifications = NotificationCenter.default
            notifications.addObserver(self, selector: #selector(reconcileDisplays), name: NSApplication.didChangeScreenParametersNotification, object: nil)
            notifications.addObserver(self, selector: #selector(appDidBecomeActive(_:)), name: NSApplication.didBecomeActiveNotification, object: NSApp)
            notifications.addObserver(self, selector: #selector(appDidResignActive(_:)), name: NSApplication.didResignActiveNotification, object: NSApp)
            notifications.addObserver(self, selector: #selector(menuTrackingChanged(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
            notifications.addObserver(self, selector: #selector(menuTrackingChanged(_:)), name: NSMenu.didEndTrackingNotification, object: nil)
        }
        screenControllers.append(contentsOf: controllers)
        for controller in controllers {
            if controller.canvasView.hasPointerHover { setHoverTarget(controller.canvasView) }
            controller.show()
        }
        refocus()
    }

    @objc private func appDidBecomeActive(_ notification: Notification) {
        refreshCursor()
    }

    @objc private func appDidResignActive(_ notification: Notification) {
        // The key-up may be delivered to a different application.
        spacePressed = false
        markCursorNeedsSync()
    }

    @objc private func menuTrackingChanged(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        let id = ObjectIdentifier(menu)
        if notification.name == NSMenu.didBeginTrackingNotification {
            trackingMenus.insert(id)
            spacePressed = false
            cancelCursorSync()
        } else if trackingMenus.remove(id) != nil, trackingMenus.isEmpty {
            markCursorNeedsSync()
            guard phase == .editing, NSApp.isActive else { return }
            refreshCursor()
            if phase == .editing, cursorSync.needsSync, NSApp.isActive {
                scheduleNextCursorSync()
            }
        }
    }

    private func overlay(at screenPoint: NSPoint) -> PointerTarget? {
        for controller in screenControllers.reversed() where controller.panel.isVisible {
            let point = controller.canvasView.convert(controller.panel.convertPoint(fromScreen: screenPoint), from: nil)
            if controller.canvasView.visibleRect.contains(point) { return (controller, ASPoint(point)) }
        }
        return nil
    }

    private func isVisible(_ canvas: OverlayCanvasView) -> Bool {
        screenControllers.contains { $0.canvasView === canvas && $0.panel.isVisible }
    }

    private func setHoverTarget(_ canvas: OverlayCanvasView?, sampledAt: TimeInterval? = nil) {
        if let sampledAt { hoverSampleTime = sampledAt }
        guard hoverCanvas !== canvas else { return }
        hoverCanvas?.clearTransientHover()
        hoverCanvas = canvas
    }

    private typealias PointerTarget = (controller: OverlayScreenController, point: ASPoint)

    private struct PointerSample {
        let screenPoint: NSPoint
        let target: PointerTarget?
        let timestamp: TimeInterval
    }

    private func samplePointer() -> PointerSample {
        let timestamp = ProcessInfo.processInfo.systemUptime
        let screenPoint = pointerLocation()
        return PointerSample(screenPoint: screenPoint, target: overlay(at: screenPoint), timestamp: timestamp)
    }

    private func ownsPointer(_ target: PointerTarget) -> Bool {
        phase == .editing && NSApp.modalWindow == nil && trackingMenus.isEmpty
            && RunLoop.current.currentMode != .eventTracking && target.controller.panel.isVisible
            && target.controller.panel.attachedSheet == nil && target.controller.canvasView.ownsCursor(at: target.point)
    }

    private var draggingCanvas: OverlayCanvasView? {
        screenControllers.first { $0.panel.isVisible && $0.canvasView.dragCursor != nil }?.canvasView
    }

    private func cancelCursorSync() {
        cursorSync.token &+= 1
        cursorSync.cancel?()
        cursorSync.cancel = nil
        cursorSync.attempt = 0
    }

    private func markCursorNeedsSync() {
        cancelCursorSync()
        cursorSync.needsSync = true
    }

    private func scheduleNextCursorSync() {
        guard cursorSync.cancel == nil, cursorSync.attempt < Self.cursorSyncFallbackIntervals.count else { return }
        let delay = Self.cursorSyncFallbackIntervals[cursorSync.attempt]
        cursorSync.attempt += 1
        cursorSync.token &+= 1
        let token = cursorSync.token
        cursorSync.cancel = scheduleCursorSync(delay) { [weak self] in
            self?.runCursorSyncFallback(token: token)
        }
    }

    private func runCursorSyncFallback(token: UInt64) {
        guard cursorSync.cancel != nil, cursorSync.token == token else { return }
        cursorSync.cancel = nil
        guard phase == .editing, cursorSync.needsSync, NSApp.isActive else { return }
        applyCursor(to: samplePointer(), flags: NSEvent.modifierFlags, updateHover: false)
        if phase == .editing, cursorSync.needsSync, NSApp.isActive {
            scheduleNextCursorSync()
        }
    }

    private func commitCursor(_ cursor: NSCursor, at screenPoint: NSPoint, windowNumber: Int) {
        if !cursorSync.needsSync {
            cursor.set()
            return
        }
        if hasWindowServerCursorAuthority(screenPoint, windowNumber) {
            cancelCursorSync()
            if cursor === NSCursor.current {
                (cursor === NSCursor.arrow ? NSCursor.crosshair : NSCursor.arrow).set()
            }
            cursor.set()
            cursorSync.needsSync = false
        } else {
            cursor.set()
            scheduleNextCursorSync()
        }
    }

    /// The event has already been routed. Never sample the pointer or traverse screens here.
    private func applyCursor(to sample: PointerSample, at eventPoint: ASPoint? = nil,
                             flags: NSEvent.ModifierFlags, updateHover: Bool = true) {
        guard let target = sample.target, ownsPointer(target) else {
            if updateHover { setHoverTarget(nil) }
            return
        }
        let canvas = target.controller.canvasView
        if updateHover { setHoverTarget(canvas, sampledAt: sample.timestamp) }
        let point = eventPoint ?? target.point
        let drag = draggingCanvas?.dragCursor
        if updateHover, drag == nil { canvas.trackPointer(at: point) }
        if NSApp.isActive {
            commitCursor(drag ?? canvas.hoverCursor(at: point, flags: flags),
                         at: sample.screenPoint, windowNumber: target.controller.panel.windowNumber)
        }
    }

    func mouseMoved(from source: OverlayCanvasView, flags: NSEvent.ModifierFlags) {
        guard phase == .editing, isVisible(source) else { return }
        applyCursor(to: samplePointer(), flags: flags)
    }

    func mouseExited(from source: OverlayCanvasView, at timestamp: TimeInterval) {
        // A queued exit must not undo a newer live pointer sample, even on the same canvas.
        guard hoverCanvas === source, timestamp == 0 || timestamp >= hoverSampleTime else { return }
        setHoverTarget(nil)
    }

    func refreshCursor(
        from source: OverlayCanvasView? = nil,
        at screenPoint: NSPoint? = nil,
        flags: NSEvent.ModifierFlags? = nil
    ) {
        guard phase == .editing, NSApp.isActive, source.map(isVisible) ?? true else { return }
        let sample = samplePointer()
        var eventPoint: ASPoint?
        if let screenPoint {
            guard let target = sample.target, let release = overlay(at: screenPoint), release.controller === target.controller,
                  ownsPointer(release) else { return }
            eventPoint = release.point
        }
        applyCursor(to: sample, at: eventPoint, flags: flags ?? NSEvent.modifierFlags)
    }

    enum PointerKey {
        case space, cycleWindow, copyColor

        init?(_ event: NSEvent) {
            switch Int(event.keyCode) {
            case kVK_Space: self = .space
            case kVK_Tab: self = .cycleWindow
            case kVK_ANSI_C where event.modifierFlags.intersection([.command, .control]).isEmpty: self = .copyColor
            default: return nil
            }
        }
    }

    func routePointerKey(_ event: NSEvent, from source: OverlayCanvasView, hasConfiguredShortcut: Bool) -> Bool {
        guard let key = PointerKey(event) else { return false }
        // A configured C chord still runs its keyboard command, rather than sampling a color.
        if hasConfiguredShortcut && key == .copyColor { return false }
        if event.isARepeat && key != .cycleWindow { return true }
        guard NSApp.isActive, isVisible(source) else { return true }
        let sample = samplePointer()
        guard let target = sample.target, ownsPointer(target) else { return true }
        let canvas = target.controller.canvasView
        let protectedElsewhere = protectsOtherSource(from: canvas)
        if protectedElsewhere && key != .copyColor { return true }
        guard !canvas.hasInlineEditor else { return true }
        if let drag = draggingCanvas, drag !== canvas || key != .cycleWindow { return true }
        guard canvas.acceptsPointerKey(key) else { return canvas !== source || !hasConfiguredShortcut || key == .space }
        if !protectedElsewhere { interact(with: canvas) }
        setHoverTarget(canvas, sampledAt: sample.timestamp)
        canvas.performPointerKey(key, at: target.point, shift: event.modifierFlags.contains(.shift))
        applyCursor(to: sample, flags: event.modifierFlags, updateHover: false)
        return true
    }

    func endDrags() {
        for controller in screenControllers { controller.canvasView.endDrag() }
    }

    func confirmColorCopy(on canvas: OverlayCanvasView) {
        clearColorCopyConfirmation()
        let id = UUID()
        canvas.showsColorCopyConfirmation = true
        let canEndSession = !protectsOtherSource(from: canvas)
        let cancel = scheduleColorCopyConfirmation(0.5) { [weak self] in
            guard let self, let current = self.colorCopyConfirmation, current.id == id, self.phase == .editing,
                  current.canvas.ownerController?.coordinator === self else { return }
            self.clearColorCopyConfirmation()
            guard self.screenControllers.contains(where: { $0.canvasView === current.canvas && $0.panel.isVisible }) else { return }
            if canEndSession && !self.protectsOtherSource(from: current.canvas) { self.cancelSession() }
        }
        colorCopyConfirmation = ColorCopyConfirmation(id: id, canvas: canvas, cancel: cancel)
    }

    func clearColorCopyConfirmation(on canvas: OverlayCanvasView? = nil) {
        if let canvas, colorCopyConfirmation?.canvas !== canvas { return }
        guard let current = colorCopyConfirmation else { return }
        colorCopyConfirmation = nil
        current.cancel()
        current.canvas.showsColorCopyConfirmation = false
    }

    private func failOpeningEditor() {
        let detail = isPinAnnotation ? L10n.tr("原贴图仍在，可以重试", "The original pin is unchanged. Try again.") : nil
        ToastHUD.show(L10n.tr("无法准备编辑图像", "Could not prepare the image for editing"), kind: .warning, detail: detail)
        cancelSession()
    }

    public func startWithSnapshots(_ snapshots: [CapturedScreenSnapshot]) {
        guard phase == .editing else { return }
        guard !snapshots.isEmpty else {
            failOpeningEditor()
            return
        }

        presentOverlays(snapshots.map { OverlayScreenController(snapshot: $0, coordinator: self) })
    }

    public func startPinAnnotation() {
        guard phase == .editing else { return }
        guard let pin = pinBeingAnnotated, pin.canStartAnnotation else {
            closeAllWindows()
            onSessionEnded?()
            return
        }
        pin.attachAnnotation(self)
        switch pin.pinAnnotationState?.baseImage {
        case .raw(let base):
            presentPinEditor(pin, base: base)
        case .compressedPNG(let data):
            decodePinBase(data, for: pin)
        case nil:
            presentPinEditor(pin, base: pin.cgImage)
        }
    }

    private func decodePinBase(_ data: Data, for pin: PinWindowController) {
        guard let state = pin.pinAnnotationState, let decode = pin.annotationBaseDecoder else {
            failOpeningEditor()
            return
        }
        let expectedAssetID = state.assetID
        let width = state.pixelWidth
        let height = state.pixelHeight
        phase = .openingPin
        let task = Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard !Task.isCancelled else { return nil }
            let image = autoreleasepool { decode(data, width, height) }
            return Task.isCancelled ? nil : image
        }
        pinDecode = task
        Task { @MainActor [weak self, weak pin] in
            let image = await task.value
            guard let self, let pin, self.phase == .openingPin, !task.isCancelled else { return }
            self.pinDecode = nil
            guard pin.canPresentAnnotation(self, assetID: expectedAssetID),
                  let image, image.width == width, image.height == height else {
                self.failOpeningEditor()
                return
            }
            self.phase = .editing
            self.presentPinEditor(pin, base: image)
        }
    }

    private func presentPinEditor(_ pin: PinWindowController, base: CGImage) {
        let state = pin.pinAnnotationState
        guard let screen = pin.window.screen ?? NSScreen.main ?? NSScreen.screens.first,
              let pixels = makePixelSource(base) else {
            failOpeningEditor()
            return
        }
        let pinFrame = pin.window.frame
        let frame: CGRect
        if case .windowedPin(_, _, let toolbarScale) = presentation {
            frame = windowedPinAnnotationFrame(pinFrame, visible: screen.visibleFrame, toolbarScale: toolbarScale)
        } else {
            frame = screen.frame
        }

        func topDown(_ rect: CGRect) -> ASRect {
            ASRect(x: rect.minX - frame.minX, y: frame.maxY - rect.maxY, width: rect.width, height: rect.height)
        }
        let projected = topDown(pin.projectedImageFrame)
        let displayPixelsPerPoint = CGSize(width: Double(pixels.width) / projected.width,
                                           height: Double(pixels.height) / projected.height)
        let pixelsPerPoint = state?.pixelsPerPoint ?? displayPixelsPerPoint
        let projection = AnnotationProjection(
            origin: ASPoint(projected.minX, projected.minY),
            scale: CGSize(width: pixelsPerPoint.width / displayPixelsPerPoint.width,
                          height: pixelsPerPoint.height / displayPixelsPerPoint.height)
        )
        let image = AnnotationImage(
            pixels: pixels,
            pixelsPerPoint: pixelsPerPoint,
            outputScale: pin.backingScale,
            window: nil,
            projectedRect: projected,
            pinProjection: projection
        )
        let ctrl = OverlayScreenController(
            screen: screen,
            frameInGlobalAppKit: frame,
            source: .fixedImage(image, displayRect: topDown(pinFrame.intersection(frame))),
            coordinator: self,
            entryState: PinAnnotationEntry(assetID: state?.assetID, document: state?.document ?? .init())
        )

        pin.hide()
        presentOverlays([ctrl])
    }

    private func windowedPinAnnotationFrame(_ pinFrame: CGRect, visible: CGRect, toolbarScale: CGFloat) -> CGRect {
        // Reserve room for the toolbar, its style row and the color picker.
        let width = min(visible.width, 520 * toolbarScale)
        let height = 110 * toolbarScale + 224
        let x = min(max(visible.minX, pinFrame.maxX - width), visible.maxX - width)
        let spaceBelow = pinFrame.minY - visible.minY
        let spaceAbove = visible.maxY - pinFrame.maxY
        let below = spaceBelow >= height || spaceBelow >= spaceAbove
        let extra = min(height, max(0, below ? spaceBelow : spaceAbove))
        let chrome = CGRect(
            x: x,
            y: pinFrame.minY - (below ? extra : 0),
            width: width,
            height: pinFrame.height + extra
        )
        return pinFrame.union(chrome)
    }

    public func startStandaloneImageEdit(cgImage: CGImage, backingScale: Double, screen: NSScreen, frame: CGRect? = nil) {
        guard phase == .editing else { return }
        let sFrame = frame ?? screen.frame
        let scale = ImageEncoder.effectiveScale(backingScale)
        let pointsPerPixel = min(1 / scale, sFrame.width * 0.88 / Double(cgImage.width),
                                 sFrame.height * 0.82 / Double(cgImage.height))
        guard pointsPerPixel.isFinite, pointsPerPixel > 0, let pixels = makePixelSource(cgImage) else {
            failOpeningEditor(); return
        }
        let dispW = Double(cgImage.width) * pointsPerPixel
        let dispH = Double(cgImage.height) * pointsPerPixel
        let effectivePixelScale = 1 / pointsPerPixel
        let selTopDown = ASRect(x: (sFrame.width - dispW) / 2, y: (sFrame.height - dispH) / 2,
                                width: dispW, height: dispH)
        let image = AnnotationImage(pixels: pixels, pixelsPerPoint: CGSize(width: effectivePixelScale, height: effectivePixelScale),
                                    outputScale: scale, window: nil)
        let ctrl = OverlayScreenController(screen: screen, frameInGlobalAppKit: sFrame,
                                           source: .fixedImage(image, displayRect: selTopDown), coordinator: self)
        presentOverlays([ctrl])
    }

    func clearSelectionOnOtherScreens(except active: OverlayScreenController) {
        for c in screenControllers where c !== active {
            c.clearSelection()
        }
    }

    func mutateConfig(_ change: @escaping (inout AirSnipConfig) -> Void) {
        // Keep the session snapshot in sync and apply the same preference change to the app's current config.
        change(&config)
        onUpdatePreferences?(change)
    }

    func refreshWindowedPinConfig(_ config: AirSnipConfig) {
        guard case .windowedPin = presentation else { return }
        self.config = config
        screenControllers.forEach { $0.canvasView.repaint() }
    }

    func finishPrimaryAction(image: CGImage, scale: Double, source: CGDirectDisplayID? = nil) {
        finishPrimaryAction(PinAnnotationOutput(image: image, state: nil), scale: scale, source: source)
    }

    func finishPrimaryAction(_ output: PinAnnotationOutput, scale: Double, source: CGDirectDisplayID?) {
        guard phase == .editing else { return }
        outputDisplayID = source ?? interactionCanvas?.ownerController?.sourceID
        let edited = pinBeingAnnotated
        finishSession {
            if let edited { applyAnnotation(output, to: edited) }
            else {
                CATransaction.flush()
                observeCopyStep?(.overlayClosed)
                copyOutput?(output, scale)
                observeCopyStep?(.publicationReturned)
            }
        }
    }

    func finishWithSave(image: CGImage, scale: Double, forceDialog: Bool = false, source: CGDirectDisplayID? = nil) {
        finishWithSave(PinAnnotationOutput(image: image, state: nil), scale: scale, forceDialog: forceDialog, source: source)
    }

    func finishWithSave(_ output: PinAnnotationOutput, scale: Double, forceDialog: Bool, source: CGDirectDisplayID?) {
        guard phase == .editing else { return }
        outputDisplayID = source ?? interactionCanvas?.ownerController?.sourceID
        let attempt = UUID()
        dismissDraftNotice()
        phase = .saving(attempt)
        pendingPinState = output.state
        let image = output.image
        invalidateSelection()
        cancelCursorSync()
        spacePressed = false
        endDrags()
        setHoverTarget(nil)
        let visible = screenControllers.filter { $0.panel.isVisible }
        for controller in visible { controller.panel.orderOut(nil) }
        let permit = SaveCommitPermit()
        permit.previousChoice = savePermit?.previousChoice
        savePermit?.invalidate()
        savePermit = permit
        let progress = ToastHUD.show(L10n.tr("正在保存", "Saving"), kind: .information, duration: .infinity)
        saveProgress = progress
        let complete: (OutputService.SaveResult) -> Void = { [weak self] result in
            ToastHUD.dismiss(progress)
            self?.finishSave(result, attempt: attempt, image: image)
        }
        if let saveImage { saveImage(image, scale, forceDialog || config.askBeforeSave, config, permit, complete) }
        else { complete(.cancelled) }
    }

    private func finishSave(_ result: OutputService.SaveResult, attempt: UUID, image: CGImage) {
        guard phase == .saving(attempt) else { return }
        saveProgress = nil
        let annotationState = pendingPinState
        pendingPinState = nil
        if case .saved(let outcome) = result {
            let edited = pinBeingAnnotated
            finishSession {
                if let edited { applyAnnotation(PinAnnotationOutput(image: image, state: annotationState), to: edited) }
                didSave?(outcome)
            }
        } else {
            reconcileDisplays()
            phase = .editing
            markCursorNeedsSync()
            for controller in screenControllers where controller.available { controller.show() }
            refocus()
        }
    }

    func finishWithPin(image: CGImage, scale: Double, appKitOrigin: CGPoint?) {
        finishWithPin(PinAnnotationOutput(image: image, state: nil), scale: scale, appKitOrigin: appKitOrigin)
    }

    func finishWithPin(_ output: PinAnnotationOutput, scale: Double, appKitOrigin: CGPoint?) {
        guard phase == .editing else { return }
        let edited = pinBeingAnnotated
        let reserved: PinWindowController?
        if edited == nil, onCompletePin == nil, let reservePin {
            guard let accepted = reservePin(output, scale, appKitOrigin) else {
                return
            }
            reserved = accepted
        } else { reserved = nil }
        finishSession {
            reserved?.show()
            reserved?.scheduleBaseImageCompression()
            if let edited { applyAnnotation(output, to: edited) }
            else { onCompletePin?(output.image, scale, appKitOrigin) }
        }
    }

    private func applyAnnotation(_ output: PinAnnotationOutput, to pin: PinWindowController) {
        pin.finishAnnotation(output, preserveGeometry: presentation.windowedToolbarScale != nil)
    }

    func finishWithOCR(image: CGImage, anchorScreenPoint: NSPoint?, source: CGDirectDisplayID? = nil) {
        guard phase == .editing else { return }
        outputDisplayID = source ?? interactionCanvas?.ownerController?.sourceID
        let pin = pinBeingAnnotated
        finishSession {
            pin?.finishAnnotation()
            onStartOCR?(image, anchorScreenPoint)
        }
    }

    func finishIntoLongshot(
        screen: NSScreen,
        viewportTopDown: ASRect,
        initialCrop: PixelBufferRGBA,
        targetWindow: WindowSnapCandidate?,
        forceAutoScroll: Bool = false
    ) {
        guard phase == .editing else { return }
        finishSession { onStartLongshot?(screen, viewportTopDown, initialCrop, targetWindow, forceAutoScroll) }
    }

    public func cancelSession() {
        guard phase != .terminated else { return }
        let pin = pinBeingAnnotated
        finishSession { pin?.finishAnnotation() }
    }

    func closeWithAllPins() {
        guard phase != .terminated, isPinAnnotation else { return }
        finishSession()
    }

    private func finishSession(_ complete: () -> Void = {}) {
        closeAllWindows()
        complete()
        onSessionEnded?()
    }

    private func closeAllWindows() {
        if let saveProgress { ToastHUD.dismiss(saveProgress); self.saveProgress = nil }
        dismissDraftNotice()
        phase = .terminated
        pinDecode?.cancel()
        pinDecode = nil
        pendingPinState = nil
        savePermit?.invalidate()
        savePermit = nil
        invalidateSelection()
        cancelCursorSync()
        let closing = screenControllers
        screenControllers.removeAll()
        NotificationCenter.default.removeObserver(self)
        trackingMenus.removeAll()
        spacePressed = false
        switch mode {
        case .pinAnnotation, .standaloneImageEdit: mode = .normalCapture
        default: break
        }
        clearPixelCache()
        previewCache?.stop()
        previewCache = nil
        for c in closing {
            c.canvasView.ownerController = nil
            c.canvasView.releaseResources()
            (c.panel as? OverlayPanel)?.onBecomeKey = nil
            c.panel.contentView = nil
            c.panel.close()
        }
    }
}

@MainActor
extension NSWindow {
    var captureCanvas: OverlayCanvasView? { contentView?.subviews.compactMap { $0 as? OverlayCanvasView }.first }
}

@MainActor
final class OverlayScreenController {
    let panel: NSPanel
    private(set) var expectedFrame: CGRect
    let sourceID: CGDirectDisplayID?
    private(set) var hostID: CGDirectDisplayID?
    var available = true
    private let sourceSize: CGSize
    let canvasView: OverlayCanvasView
    weak var coordinator: CaptureSessionCoordinator?

    convenience init(
        snapshot: CapturedScreenSnapshot,
        coordinator: CaptureSessionCoordinator,
        lockedInitialSelection: ASRect? = nil
    ) {
        self.init(
            screen: snapshot.screen,
            frameInGlobalAppKit: snapshot.frameInGlobalAppKit,
            source: .screen(snapshot, lockedSelection: lockedInitialSelection),
            coordinator: coordinator
        )
    }

    fileprivate init(
        screen: NSScreen,
        frameInGlobalAppKit: CGRect,
        source: OverlayCanvasSource,
        coordinator: CaptureSessionCoordinator,
        entryState: PinAnnotationEntry? = nil
    ) {
        self.coordinator = coordinator
        if case .screen(let snapshot, _) = source { sourceID = snapshot.displayID }
        else { sourceID = screen.captureID }
        hostID = sourceID
        sourceSize = frameInGlobalAppKit.size
        self.expectedFrame = frameInGlobalAppKit
        let p = OverlayPanel(
            contentRect: frameInGlobalAppKit,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.animationBehavior = .none
        p.hidesOnDeactivate = false
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = false
        switch coordinator.presentation {
        case .windowedPin(let level, let opacity, _):
            p.isOpaque = false
            p.backgroundColor = .clear
            p.level = level
            p.alphaValue = opacity
        case .fullscreen:
            p.isOpaque = true
            p.level = .screenSaver
        }
        p.hasShadow = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.acceptsMouseMovedEvents = true
        p.setFrame(frameInGlobalAppKit, display: false)

        let view = OverlayCanvasView(
            screen: screen,
            frameInGlobalAppKit: frameInGlobalAppKit,
            source: source,
            coordinator: coordinator,
            entryState: entryState
        )
        p.permitsFocus = { [weak coordinator, weak view] in
            guard let view else { return false }
            return coordinator?.permitsFocus(view) == true
        }
        let host = NSView(frame: CGRect(origin: .zero, size: frameInGlobalAppKit.size))
        host.addSubview(view)
        p.contentView = host
        p.onBecomeKey = { [weak coordinator, weak view] in
            guard let view else { return }
            coordinator?.interact(with: view)
            coordinator?.refreshCursor(from: view)
        }
        self.panel = p
        self.canvasView = view
        view.ownerController = self
    }

    func project(on display: CaptureDisplay, fittingDraft: Bool) {
        hostID = display.id
        let frame: CGRect
        if case .windowedPin = coordinator?.presentation {
            let bounds = display.visibleFrame
            let size = CGSize(width: min(expectedFrame.width, bounds.width), height: min(expectedFrame.height, bounds.height))
            frame = CGRect(x: min(max(expectedFrame.minX, bounds.minX), bounds.maxX - size.width),
                           y: min(max(expectedFrame.minY, bounds.minY), bounds.maxY - size.height), width: size.width, height: size.height)
        } else { frame = display.frame }
        expectedFrame = frame
        panel.setFrame(frame, display: false)
        let visible = fittingDraft ? frame.intersection(display.visibleFrame) : frame
        let area = visible.isEmpty ? frame : visible
        let ratio = min(area.width / sourceSize.width, area.height / sourceSize.height)
        let size = CGSize(width: sourceSize.width * ratio, height: sourceSize.height * ratio)
        canvasView.frame = CGRect(x: area.midX - frame.minX - size.width / 2, y: area.midY - frame.minY - size.height / 2,
                                  width: size.width, height: size.height)
        canvasView.setBoundsSize(sourceSize)
        canvasView.screen = display.screen
        canvasView.repaint()
    }

    func show() {
        guard available else { return }
        canvasView.prepareForPresentation()
        panel.orderFrontRegardless()
    }

    func focusWindow() {
        guard available, coordinator?.permitsFocus(canvasView) == true else { return }
        panel.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
        if !canvasView.hasInlineEditor { panel.makeFirstResponder(canvasView) }
    }

    func clearSelection() {
        canvasView.resetSelectionState()
    }
}
