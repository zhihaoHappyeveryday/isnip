import AppKit
import Carbon
import CoreGraphics
import CoreText
import QuartzCore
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
private enum DirectionalResizeCursor {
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
            let p = CGMutablePath()
            let tip: CGFloat = 7.6
            let headBase: CGFloat = 3.4
            let wing: CGFloat = 3.5
            let shaftHalf: CGFloat = 1.05

            p.move(to: CGPoint(x: -tip, y: 0))
            p.addLine(to: CGPoint(x: -headBase, y: -wing))
            p.addLine(to: CGPoint(x: -headBase, y: -shaftHalf))
            p.addLine(to: CGPoint(x: headBase, y: -shaftHalf))
            p.addLine(to: CGPoint(x: headBase, y: -wing))
            p.addLine(to: CGPoint(x: tip, y: 0))
            p.addLine(to: CGPoint(x: headBase, y: wing))
            p.addLine(to: CGPoint(x: headBase, y: shaftHalf))
            p.addLine(to: CGPoint(x: -headBase, y: shaftHalf))
            p.addLine(to: CGPoint(x: -headBase, y: wing))
            p.closeSubpath()

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: 0.8), blur: 1.6, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35))
            ctx.addPath(p)
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.setLineWidth(2.2)
            ctx.setLineJoin(.round)
            ctx.strokePath()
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

fileprivate enum OverlayPresentation {
    case fullscreen
    case windowedPin(level: NSWindow.Level, opacity: CGFloat, toolbarScale: CGFloat)

    var windowedToolbarScale: CGFloat? {
        guard case .windowedPin(_, _, let scale) = self else { return nil }
        return scale
    }
}

fileprivate struct AnnotationImage {
    let pixels: ImagePixelSource
    var cgImage: CGImage { pixels.image }
    let pixelsPerPoint: CGSize
    let outputScale: Double
    let window: (ownerName: String, includeShadow: Bool)?
    var projectedRect: ASRect? = nil
    var pinProjection: AnnotationProjection? = nil
}

fileprivate struct PinAnnotationEntry {
    let assetID: UUID?
    let document: AnnotationDocument.Snapshot
}

fileprivate enum OverlayCanvasSource {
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

    fileprivate var pinBeingAnnotated: PinWindowController? {
        guard case .pinAnnotation(let pin) = mode else { return nil }
        return pin
    }

    fileprivate var isScreenCapture: Bool {
        switch mode {
        case .pinAnnotation, .standaloneImageEdit: return false
        default: return true
        }
    }

    public var canToggleWindowPickerWithSpace: Bool {
        switch mode {
        case .normalCapture, .directWindowCapture:
            return true
        default:
            return false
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
    fileprivate private(set) var selectionVersion: UInt64 = 0
    private var windowRequest: UUID?
    private(set) var windowTask: Task<Void, Never>?

    private var protectedHost: OverlayScreenController? {
        screenControllers.first { $0.canvasView.protectsSource }
    }

    var hasProtectedSource: Bool { protectedHost != nil }

    fileprivate func protectsOtherSource(from canvas: OverlayCanvasView) -> Bool {
        screenControllers.contains { $0.canvasView !== canvas && $0.canvasView.protectsSource }
    }

    fileprivate func hasOtherSelection(than canvas: OverlayCanvasView) -> Bool {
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
    fileprivate private(set) weak var noticeCanvas: OverlayCanvasView?
    private var discardConfirmation: DiscardConfirmation?
    var discardClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    fileprivate func draftInputChanged(on canvas: OverlayCanvasView? = nil) {
        guard let discardConfirmation, canvas == nil || canvas === discardConfirmation.canvas else { return }
        dismissDraftNotice()
    }

    fileprivate func attemptDiscard(on canvas: OverlayCanvasView) {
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

    fileprivate func handleRightClick(on canvas: OverlayCanvasView) {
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

    fileprivate func interact(with canvas: OverlayCanvasView) {
        guard permitsFocus(canvas), interactionCanvas !== canvas,
              screenControllers.contains(where: { $0.canvasView === canvas }) else { return }
        invalidateSelection()
        interactionCanvas = canvas
    }

    fileprivate func invalidateSelection() {
        selectionVersion += 1
        windowRequest = nil
        windowTask?.cancel()
        windowTask = nil
        clearColorCopyConfirmation()
    }

    fileprivate func isCapturing(on canvas: OverlayCanvasView) -> Bool {
        windowRequest != nil && interactionCanvas === canvas
    }

    fileprivate func requestWindow(on canvas: OverlayCanvasView, windowID: UInt32, scale: Double,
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
    fileprivate var spacePressed = false
    private(set) var config: AirSnipConfig {
        didSet {
            if config.windowSnap != oldValue.windowSnap {
                for controller in screenControllers where !controller.canvasView.windowPickerMode {
                    controller.canvasView.resetWindowHits()
                }
            }
        }
    }
    fileprivate let presentation: OverlayPresentation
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
    fileprivate func preview(for canvas: OverlayCanvasView) -> BlurPreview {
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

    fileprivate func clearPreview() {
        previewCache?.changeSource { _ in }
        previewCanvas = nil
    }

    private var colorTile: (source: ObjectIdentifier, rect: PixelRect, pixels: PixelBufferRGBA)?

    fileprivate func clearPixelCache() { colorTile = nil }

    fileprivate func colorSample(_ image: CGImage, x: Int, y: Int) -> (Int, Int) -> RGBAColor? {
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

    fileprivate var showsCompletionToast: Bool {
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

    fileprivate func mouseMoved(from source: OverlayCanvasView, flags: NSEvent.ModifierFlags) {
        guard phase == .editing, isVisible(source) else { return }
        applyCursor(to: samplePointer(), flags: flags)
    }

    fileprivate func mouseExited(from source: OverlayCanvasView, at timestamp: TimeInterval) {
        // A queued exit must not undo a newer live pointer sample, even on the same canvas.
        guard hoverCanvas === source, timestamp == 0 || timestamp >= hoverSampleTime else { return }
        setHoverTarget(nil)
    }

    fileprivate func refreshCursor(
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

    fileprivate enum PointerKey {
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

    fileprivate func routePointerKey(_ event: NSEvent, from source: OverlayCanvasView, hasConfiguredShortcut: Bool) -> Bool {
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

    fileprivate func endDrags() {
        for controller in screenControllers { controller.canvasView.endDrag() }
    }

    fileprivate func confirmColorCopy(on canvas: OverlayCanvasView) {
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

    fileprivate func clearColorCopyConfirmation(on canvas: OverlayCanvasView? = nil) {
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

    fileprivate func finishPrimaryAction(_ output: PinAnnotationOutput, scale: Double, source: CGDirectDisplayID?) {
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

    fileprivate func finishWithSave(_ output: PinAnnotationOutput, scale: Double, forceDialog: Bool, source: CGDirectDisplayID?) {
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

    fileprivate func finishWithPin(_ output: PinAnnotationOutput, scale: Double, appKitOrigin: CGPoint?) {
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

// MARK: - Interactive Overlay Canvas (Top-Down Flipped Coordinates)

// Layout is independent of the responder and the drawing context. In particular,
// presenting a panel never needs to paint it before its controls can receive input.
enum ChromeAction: Equatable {
    case none, tool(AnnotationTool), pin, undo, ocr, cancel, longshot, save, copy
    case stroke(Double), blur(Double), fill, swatch(Int), openPicker(Int)
    case font, bold, italic, fontSize(Double)
    case saturationValue, hue, quickColor(RGBAColor)
}

enum ChromeCursor: Equatable {
    case pointingHand, crosshair

    @MainActor var appKitCursor: NSCursor {
        self == .pointingHand ? .pointingHand : .crosshair
    }
}

enum ToolbarGlyph {
    case rect, ellipse, line, arrow, pen, mosaic, text, number, spotlight, pin
    case undo, ocr, cancel, longshot, save, copy, highlight
}

private struct ToolDescriptor {
    enum Style { case stroke, fill, blur, type, none }
    enum Snap {
        case square, direction, free

        func end(from a: ASPoint, to b: ASPoint, constrained: Bool, in bounds: ASRect) -> ASPoint {
            guard constrained else { return b.clamped(to: bounds) }
            switch self {
            case .square: return GeometrySnap.squareCorner(from: a, to: b, in: bounds)
            case .direction: return GeometrySnap.snapDirection(from: a, to: b, in: bounds)
            case .free: return b.clamped(to: bounds)
            }
        }
    }

    enum Gesture {
        case shape(Snap, (ASPoint, ASPoint, DraftStyle) -> AnnotationKind)
        case freehand, text, number
    }

    struct DraftStyle {
        let filled: Bool
        let blurRadius: Double
    }

    let glyph: ToolbarGlyph
    let style: Style
    let gesture: Gesture
    var wheel = WheelParameter.line

    // The config owns slot order/visibility. This table owns what each tool does
    // in the editor, whether reached by a button, keyboard shortcut, or selection.
    static let tools: [AnnotationTool: Self] = [
        .rect: Self(glyph: .rect, style: .fill, gesture: .shape(.square) {
            .rect(a: $0, b: $1, cornerRadius: 0, filled: $2.filled)
        }),
        .ellipse: Self(glyph: .ellipse, style: .fill, gesture: .shape(.square) {
            .ellipse(a: $0, b: $1, filled: $2.filled)
        }),
        .line: Self(glyph: .line, style: .stroke, gesture: .shape(.direction) { a, b, _ in .line(from: a, to: b) }),
        .arrow: Self(glyph: .arrow, style: .stroke, gesture: .shape(.direction) { a, b, _ in .straightArrow(from: a, to: b) }),
        .freehand: Self(glyph: .pen, style: .stroke, gesture: .freehand),
        .highlight: Self(glyph: .highlight, style: .stroke, gesture: .shape(.square) { a, b, _ in
            .highlight(a: a, b: b, cornerRadius: 4)
        }),
        .blur: Self(glyph: .mosaic, style: .blur, gesture: .shape(.square) {
            .blur(a: $0, b: $1, blurRadius: $2.blurRadius, cornerRadius: 0)
        }, wheel: .blur),
        .glow: Self(glyph: .spotlight, style: .none, gesture: .shape(.square) { a, b, _ in
            .glow(a: a, b: b, cornerRadius: 6)
        }),
        .text: Self(glyph: .text, style: .type, gesture: .text, wheel: .type),
        .number: Self(glyph: .number, style: .stroke, gesture: .number, wheel: .number),
    ]
}

private extension AnnotationTool {
    var descriptor: ToolDescriptor { ToolDescriptor.tools[self]! }
}

private enum WheelParameter: CaseIterable {
    case line, blur, type, number

    func step(_ value: Double, by direction: Double) -> Double {
        let limits: ClosedRange<Double>
        switch self {
        case .line: limits = 1...36
        case .blur: limits = 4...64
        case .type: limits = 10...96
        case .number: limits = 12...64
        }
        return min(limits.upperBound, max(limits.lowerBound, value + direction * (self == .line ? 1 : 2)))
    }

    var preference: WritableKeyPath<AirSnipConfig, Double> {
        switch self {
        case .line: return \.defaultLineWidth
        case .blur: return \.defaultBlurRadius
        case .type: return \.defaultFontSize
        case .number: return \.defaultNumberFontSize
        }
    }
}

struct ChromeHitItem: Equatable {
    enum Paint: Equatable {
        case none
        case glyph(ToolbarGlyph, enabled: Bool, selected: Bool)
        case preset(radius: CGFloat, halo: CGFloat, selected: Bool)
        case fill(Bool)
        case swatch(RGBAColor, selected: Bool)
        case family(String)
        case trait(String, selected: Bool)
        case stepper(Int)
    }

    let id: String
    let rect: CGRect
    var tooltip = ""
    var cursor = ChromeCursor.pointingHand
    var action: ChromeAction? = nil
    var doubleClickAction: ChromeAction? = nil
    var paint = Paint.none
    var hovered = false
    var pressed = false
}

struct ChromeColorPicker: Equatable {
    let swatchIndex: Int
    var hue: Double
    var sat: Double
    var val: Double

    var color: RGBAColor { ColorPalette.hsvToRGB(h: hue, s: sat, v: val) }
}

struct ChromeLabel: Equatable {
    let text: String
    let anchor: CGRect
}

struct ChromeMagnifier: Equatable {
    let point: ASPoint
    let pixelX: Int
    let pixelY: Int
    let label: String
    let copied: Bool

    static let cells = 11
    static let cellSize: CGFloat = 10.5
    static let gridSide = (CGFloat(cells) * cellSize).rounded()
    static let padding: CGFloat = 8.5

    static func keycap(in frame: CGRect) -> CGRect {
        CGRect(x: frame.maxX - padding - 18, y: frame.minY + padding + gridSide + 7.5, width: 18, height: 14)
    }
}

struct OverlayChromeState: Equatable {
    var bounds: CGRect
    var toolbarArea: CGRect
    var config: AirSnipConfig? = AirSnipConfig()
    var backingScale: CGFloat = 1
    var windowedToolbarScale: CGFloat? = nil
    var dark = false
    var selection: ASRect? = nil
    var dimension: ChromeLabel? = nil
    var magnifier: ChromeMagnifier? = nil
    var banner: String? = nil
    var tooltip: ChromeLabel? = nil
    var picker: ChromeColorPicker? = nil
    var activeTool: AnnotationTool? = nil
    var selectedTool: AnnotationTool? = nil
    var selectedWidth: Double = 2
    var selectedBlur: Double = 16
    var selectedFill = false
    var swatchIndex = 1
    var fontFamily = ""
    var fontSize: Double = 24
    var bold = false
    var italic = false
    var canUndo = false
    var pinEditor = false
    var selectionLocked = false
    var hoveredID: String? = nil
    var pressedID: String? = nil
}

struct ChromeCard: Equatable {
    enum Kind: CaseIterable {
        case dimension, toolbar, style, picker, tooltip, magnifier, banner

        // Radius, arrow width/height, shadow offset/blur, light and dark opacity.
        var material: (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) {
            switch self {
            case .dimension: return (5.5, 0, 0, 1.5, 6, 0.14, 0.28)
            case .toolbar:   return (8.5, 0, 0, 4, 16, 0.18, 0.36)
            case .style:     return (6.5, 10.5, 5.0, 3, 12, 0.18, 0.32)
            case .picker:    return (10.5, 12, 5.5, 5, 18, 0.24, 0.38)
            case .tooltip:   return (6, 8.5, 4, 2, 8, 0.14, 0.30)
            case .magnifier: return (11, 0, 0, 5, 18, 0.34, 0.34)
            case .banner:    return (8.5, 0, 0, 3, 12, 0.16, 0.32)
            }
        }

        var ownsPointer: Bool { self == .toolbar || self == .style || self == .picker }
    }

    let kind: Kind
    let frame: CGRect
    var scale: CGFloat = 1
    var arrowX: CGFloat? = nil
    var arrowOnTop = false
    var items: [ChromeHitItem] = []
    var dividers: [CGRect] = []
    var label: String? = nil

    func dirtyFrame(windowed: Bool) -> CGRect {
        let (_, _, arrowHeight, offset, blur, _, _) = kind.material
        let margin = windowed ? 1 : 3 * blur + offset
        return frame.insetBy(dx: -margin, dy: -margin - arrowHeight * scale)
    }
}

struct ChromePickerGeometry: Equatable {
    let svRect: CGRect
    let hueRect: CGRect
    let quickRects: [CGRect]

    init(panel: CGRect) {
        svRect = CGRect(x: panel.minX + 14, y: panel.minY + 14, width: panel.width - 28, height: 100)
        hueRect = CGRect(x: svRect.minX, y: svRect.maxY + 11, width: svRect.width, height: 10)
        let start = CGPoint(x: svRect.minX, y: hueRect.maxY + 12)
        let pitch = 18 + (svRect.width - 18 * 6) / 5
        quickRects = ColorPalette.quickColors.indices.map { index in
            CGRect(x: start.x + CGFloat(index % 6) * pitch, y: start.y + CGFloat(index / 6) * 24,
                   width: 18, height: 18)
        }
    }

    func svThumb(_ picker: ChromeColorPicker) -> CGRect {
        let x = max(svRect.minX + 5.5, min(svRect.maxX - 5.5, svRect.minX + picker.sat * svRect.width))
        let y = max(svRect.minY + 5.5, min(svRect.maxY - 5.5, svRect.minY + (1 - picker.val) * svRect.height))
        return CGRect(x: x - 5.5, y: y - 5.5, width: 11, height: 11)
    }

    func hueThumb(_ picker: ChromeColorPicker) -> CGRect {
        let x = max(hueRect.minX + 5, min(hueRect.maxX - 5, hueRect.minX + picker.hue / 360 * hueRect.width))
        return CGRect(x: x - 6.5, y: hueRect.midY - 6.5, width: 13, height: 13)
    }

    func dirtyRect(from before: ChromeColorPicker, to after: ChromeColorPicker) -> CGRect {
        guard before != after else { return .null }
        var dirty = svThumb(before).union(svThumb(after)).insetBy(dx: -11, dy: -11)
        if before.hue != after.hue {
            dirty = dirty.union(svRect.insetBy(dx: -1, dy: -1))
                         .union(hueThumb(before).union(hueThumb(after)).insetBy(dx: -9, dy: -9))
        }
        let colors = [before.color, after.color]
        if colors[0] != colors[1] {
            for (rect, color) in zip(quickRects, ColorPalette.quickColors) where colors.contains(color) {
                dirty = dirty.union(rect.insetBy(dx: -3, dy: -3))
            }
        }
        return dirty
    }
}

struct OverlayChromeLayout: Equatable {
    let bounds: CGRect
    let backingScale: CGFloat
    let dark: Bool
    let windowed: Bool
    var cards: [ChromeCard] = []
    var magnifier: ChromeMagnifier? = nil
    var picker: ChromeColorPicker? = nil

    var toolbarItems: [ChromeHitItem] {
        cards.filter { $0.kind == .toolbar || $0.kind == .style }.flatMap(\.items).filter { $0.action != nil }
    }

    func frame(_ kind: ChromeCard.Kind) -> CGRect {
        cards.first { $0.kind == kind }?.frame ?? .zero
    }

    var colorPickerGeometry: ChromePickerGeometry? {
        picker.map { _ in ChromePickerGeometry(panel: frame(.picker)) }
    }

    func hitItem(at point: CGPoint) -> ChromeHitItem? {
        if frame(.picker).contains(point) {
            return cards.first { $0.kind == .picker }?.items.first { $0.rect.contains(point) }
        }
        return toolbarItems.first { $0.rect.contains(point) }
    }

    func item(id: String) -> ChromeHitItem? {
        toolbarItems.first { $0.id == id }
    }

    func itemRect(id: String) -> CGRect? { item(id: id)?.rect }

    func ownsPointer(at point: CGPoint) -> Bool {
        cards.contains { $0.kind.ownsPointer && $0.frame.contains(point) }
    }

    func cursor(at point: CGPoint) -> ChromeCursor? {
        hitItem(at: point)?.cursor ?? (frame(.picker).contains(point) ? .crosshair : nil)
    }

    func dirtyRect(diffFrom old: Self) -> CGRect {
        guard bounds == old.bounds, backingScale == old.backingScale else { return bounds }
        var dirty = CGRect.null
        for kind in ChromeCard.Kind.allCases {
            let before = old.cards.first { $0.kind == kind }
            let after = cards.first { $0.kind == kind }
            if let before, let after, kind == .toolbar || kind == .style,
               before.frame == after.frame, before.scale == after.scale,
               before.arrowX == after.arrowX, before.arrowOnTop == after.arrowOnTop,
               before.dividers == after.dividers, before.items.count == after.items.count,
               dark == old.dark, windowed == old.windowed {
                for (a, b) in zip(before.items, after.items) where a != b {
                    dirty = dirty.union(a.rect.union(b.rect).insetBy(dx: -4, dy: -4))
                }
            } else if kind == .picker, let before, before == after, dark == old.dark, windowed == old.windowed,
                      let geometry = colorPickerGeometry, let from = old.picker, let to = picker {
                dirty = dirty.union(geometry.dirtyRect(from: from, to: to))
            } else if kind == .magnifier, let before, before == after, dark == old.dark, windowed == old.windowed,
                      let from = old.magnifier, let to = magnifier, from.point == to.point, from.label == to.label,
                      from.pixelX == to.pixelX, from.pixelY == to.pixelY {
                if from.copied != to.copied {
                    dirty = dirty.union(ChromeMagnifier.keycap(in: before.frame).insetBy(dx: -1, dy: -1))
                }
            } else if before != after || dark != old.dark || windowed != old.windowed
                        || (kind == .magnifier && magnifier != old.magnifier)
                        || (kind == .picker && picker != old.picker) {
                dirty = dirty.union(before?.dirtyFrame(windowed: old.windowed) ?? .null)
                             .union(after?.dirtyFrame(windowed: windowed) ?? .null)
            }
        }
        if picker != old.picker {
            // A picker edit can touch both the panel and its style swatch. The
            // rectangle between them must not bisect an unchanged toolbar glyph.
            for card in cards where card.kind == .toolbar || card.kind == .style {
                if dirty.intersects(card.frame) { dirty = dirty.union(card.dirtyFrame(windowed: windowed)) }
            }
        }
        return dirty.intersection(bounds)
    }
}

private struct OverlayPixelGrid {
    let scale: CGFloat

    func snap(_ value: CGFloat, lineWidth: CGFloat) -> CGFloat {
        let s = max(1, scale)
        let pxW = max(1, Int((lineWidth * s).rounded()))
        return pxW % 2 == 0 ? (value * s).rounded() / s : (floor(value * s) + 0.5) / s
    }

    func snap(_ rect: CGRect, lineWidth: CGFloat) -> CGRect {
        let x = snap(rect.minX, lineWidth: lineWidth)
        let y = snap(rect.minY, lineWidth: lineWidth)
        return CGRect(x: x, y: y, width: max(1, snap(rect.maxX, lineWidth: lineWidth) - x),
                      height: max(1, snap(rect.maxY, lineWidth: lineWidth) - y))
    }
}

enum OverlayShadowSpace {
    case window, detachedBitmap

    // A detached view's bitmap has the opposite base-space offset from a
    // CALayer or a view cached through its window, even with the same CTM.
    var y: CGFloat { self == .window ? 1 : -1 }

    func set(in ctx: CGContext, offset: CGFloat, blur: CGFloat, color: CGColor) {
        ctx.setShadow(offset: CGSize(width: 0, height: y * offset), blur: blur, color: color)
    }
}

// Only the loupe's fixed shadow and a small neighborhood of its glass are cached.
// The foreground pixels and labels still follow the live pointer.
@MainActor
final class LoupeMaterialCache {
    struct Grid: Equatable {
        let scale: CGFloat
        let colorSpace: CGColorSpace

        init?(_ ctx: CGContext) {
            let transform = ctx.ctm
            guard transform.a > 0, transform.a == -transform.d,
                  transform.a == transform.a.rounded(), transform.b == 0, transform.c == 0,
                  transform.tx == transform.tx.rounded(), transform.ty == transform.ty.rounded(),
                  let colorSpace = ctx.colorSpace, colorSpace.model == .rgb else { return nil }
            self.scale = transform.a
            self.colorSpace = colorSpace
        }

        func isAligned(_ rect: CGRect) -> Bool {
            let pixels = rect.applying(CGAffineTransform(scaleX: scale, y: scale))
            return pixels == pixels.integral
        }
    }

    private struct Tile {
        static let shadowFormat = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        let image: CGImage
        let rect: CGRect

        init?(_ rect: CGRect, grid: Grid, format: UInt32 = Tile.shadowFormat,
              render: (CGContext, CGRect) -> Void) {
            let factor = CGAffineTransform(scaleX: grid.scale, y: grid.scale)
            let pixels = rect.applying(factor).integral
            guard let raster = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height),
                                         bitsPerComponent: 8, bytesPerRow: 0, space: grid.colorSpace,
                                         bitmapInfo: format) else { return nil }
            raster.translateBy(x: -pixels.minX, y: pixels.maxY)
            raster.scaleBy(x: grid.scale, y: -grid.scale)
            self.rect = pixels.applying(factor.inverted())
            render(raster, self.rect)
            guard let image = raster.makeImage() else { return nil }
            self.image = image
        }

        func draw(in ctx: CGContext, offset: CGPoint = .zero, copying: Bool = false) {
            ctx.saveGState()
            ctx.interpolationQuality = .none
            if copying { ctx.setBlendMode(.copy) }
            ctx.translateBy(x: rect.minX + offset.x, y: rect.maxY + offset.y)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(image, in: CGRect(origin: .zero, size: rect.size))
            ctx.restoreGState()
        }
    }

    private var shadow: (grid: Grid, size: CGSize, tile: Tile)?
    private var glass: (grid: Grid, format: UInt32, source: CGImage, projection: CGSize, tile: Tile)?
    fileprivate let gridRaster = LoupeGridRaster()

    func clearGlass() {
        glass = nil
        gridRaster.clear()
    }

    func drawShadow(in ctx: CGContext, grid: Grid, frame: CGRect, margin: CGFloat,
                    render: (CGContext, CGRect, CGPath) -> Void) -> Bool {
        if shadow?.grid != grid || shadow?.size != frame.size {
            let local = CGRect(origin: .zero, size: frame.size)
            let radius = ChromeCard.Kind.magnifier.material.0
            let shape = CGPath(roundedRect: local, cornerWidth: radius, cornerHeight: radius, transform: nil)
            shadow = Tile(local.insetBy(dx: -margin, dy: -margin), grid: grid) { raster, bounds in
                render(raster, bounds, shape)
            }.map { (grid, frame.size, $0) }
        }
        guard let shadow else { return false }
        shadow.tile.draw(in: ctx, offset: frame.origin, copying: grid.isAligned(frame))
        return true
    }

    func drawGlass(_ path: CGPath, in ctx: CGContext, grid: Grid, source: CGImage, projection: CGSize,
                   paint: (CGContext, CGPath, CGRect?) -> Void) -> Bool {
        let frame = path.boundingBoxOfPath
        let texelX = projection.width * grid.scale / CGFloat(source.width)
        let texelY = projection.height * grid.scale / CGFloat(source.height)
        guard grid.isAligned(frame), texelX == texelX.rounded(), texelY == texelY.rounded(),
              ctx.bitsPerComponent == 8,
              ctx.alphaInfo == .premultipliedFirst || ctx.alphaInfo == .premultipliedLast else { return false }

        let format = ctx.bitmapInfo.rawValue
        let clipRadius: CGFloat = 8
        if glass?.grid != grid || glass?.format != format || glass?.source !== source || glass?.projection != projection
            || glass?.tile.rect.insetBy(dx: clipRadius, dy: clipRadius).contains(frame) != true {
            let neighborhood = frame.insetBy(dx: -40, dy: -40)
            // Near the source edge there is no complete sampling neighborhood;
            // leave Quartz's original image-edge path in place there.
            guard CGRect(origin: .zero, size: projection).contains(neighborhood) else { return false }
            glass = Tile(neighborhood, grid: grid, format: format) { raster, rect in
                // A rectangular clip selects a different Quartz resampling/blending path
                // and can shift channels by one. Keep an AA clip beyond the usable tile.
                paint(raster, CGPath(roundedRect: rect, cornerWidth: clipRadius, cornerHeight: clipRadius, transform: nil), nil)
            }.map { (grid, format, source, projection, $0) }
        }
        guard let glass else { return false }

        // Copy only complete scanlines inside the shape. Drawing just the
        // corners in isolation can change Quartz's rounding within a scanline.
        let edgeHeight = ChromeCard.Kind.magnifier.material.0 + 1 / grid.scale
        let interior = frame.insetBy(dx: 0, dy: edgeHeight)
        ctx.saveGState()
        ctx.clip(to: interior)
        glass.tile.draw(in: ctx, copying: true)
        ctx.restoreGState()

        let dirty = ctx.boundingBoxOfClipPath
        for y in [frame.minY, interior.maxY] {
            let edge = CGRect(x: frame.minX, y: y, width: frame.width, height: edgeHeight)
            if dirty.intersects(edge) { paint(ctx, path, edge) }
        }
        return true
    }
}

/// Interior cells of a 2x, opaque sRGB grid cover whole device pixels. Their
/// final color depends only on their own fill and the strokes drawn after it.
@MainActor
private final class LoupeGridRaster {
    static let stroke = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.05)
    static let radius: CGFloat = 6.5
    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let format = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    private static let cell = Int(ChromeMagnifier.cellSize * 2)
    private var last: (colors: [RGBAColor], image: CGImage)?

    func clear() { last = nil }

    // Three columns (left, interior, right) and two rows (with/without a
    // following row) capture the ordered strokes, including their joins. Use
    // Quartz itself to tabulate byte rounding, not a second blend equation.
    private static let ramp: [UInt8]? = {
        let width = cell * 3, height = cell * 2
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space, bitmapInfo: format.rawValue),
              let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 2, y: -2)
        ctx.setStrokeColor(stroke)
        ctx.setLineWidth(0.5)
        let size = ChromeMagnifier.cellSize
        let positions = [0, 1, cell - 1]
        var table = [UInt8](repeating: 0, count: 6 * 9 * 256)
        for code in 0..<256 {
            let value = CGFloat(code) / 255
            ctx.setFillColor(CGColor(srgbRed: value, green: value, blue: value, alpha: 1))
            for y in 0..<2 {
                for x in 0..<3 {
                    let rect = CGRect(x: CGFloat(x) * size, y: CGFloat(y) * size, width: size, height: size)
                    ctx.fill(rect)
                    ctx.stroke(rect)
                }
            }
            for y in 0..<2 {
                for x in 0..<3 {
                    for (row, dy) in positions.enumerated() {
                        for (column, dx) in positions.enumerated() {
                            let offset = (y * cell + dy) * ctx.bytesPerRow + (x * cell + dx) * 4
                            table[((y * 3 + x) * 9 + row * 3 + column) * 256 + code] = data[offset]
                        }
                    }
                }
            }
        }
        return table
    }()

    func draw(in ctx: CGContext, rect: CGRect, x: Int, y: Int,
              sample: (Int, Int) -> RGBAColor?) -> [CGRect]? {
        guard let grid = LoupeMaterialCache.Grid(ctx), grid.scale == 2, grid.isAligned(rect),
              grid.colorSpace == Self.space, ctx.bitmapInfo == Self.format, ctx.bitsPerComponent == 8 else { return nil }
        let cells = ChromeMagnifier.cells
        let half = cells / 2
        var colors: [RGBAColor] = []
        colors.reserveCapacity(cells * cells)
        for row in -half...half {
            for column in -half...half {
                // Partial fills depend on both the glass and earlier cells.
                guard let color = sample(x + column, y + row), color.a == 255 else { return nil }
                colors.append(color)
            }
        }
        if last?.colors != colors { last = Self.image(colors: colors).map { (colors, $0) } }
        guard let image = last?.image else { return nil }

        // The rounded clip applies to every original fill/stroke. Keep those
        // four corners and the trailing half-point overhang on the old path.
        let corner = Self.radius + 0.5
        let span = CGFloat(cells) * ChromeMagnifier.cellSize
        let filled = CGRect(origin: rect.origin, size: CGSize(width: span, height: span))
        ctx.saveGState()
        ctx.clip(to: [filled.insetBy(dx: corner, dy: 0), filled.insetBy(dx: 0, dy: corner)])
        ctx.interpolationQuality = .none
        ctx.setBlendMode(.copy)
        ctx.translateBy(x: filled.minX, y: filled.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: filled.size))
        ctx.restoreGState()

        let corners = [filled.minY, filled.maxY - corner].flatMap { y in
            [filled.minX, filled.maxX - corner].map { x in CGRect(x: x, y: y, width: corner, height: corner) }
        }
        return corners + [CGRect(x: filled.maxX, y: rect.minY, width: rect.maxX - filled.maxX, height: rect.height),
                          CGRect(x: rect.minX, y: filled.maxY, width: filled.width, height: rect.maxY - filled.maxY)]
    }

    private static func image(colors: [RGBAColor]) -> CGImage? {
        guard let ramp else { return nil }
        let cells = ChromeMagnifier.cells
        let side = cells * cell
        let bytesPerRow = side * MemoryLayout<UInt32>.stride
        let positions = [0, 1, cell - 1]
        var data = Data(count: side * bytesPerRow)
        data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            let pixels = bytes.bindMemory(to: UInt32.self).baseAddress!
            for row in 0..<cells {
                let bottom = row == cells - 1 ? 3 : 0
                let band = pixels + row * cell * side
                for column in 0..<cells {
                    let color = colors[row * cells + column]
                    let edge = column == 0 ? 0 : column == cells - 1 ? 2 : 1
                    let stamp = (bottom + edge) * 9 * 256
                    func pixel(_ i: Int) -> UInt32 {
                        let at = stamp + i * 256
                        return 0xff_00_00_00 | UInt32(ramp[at + Int(color.r)]) << 16
                            | UInt32(ramp[at + Int(color.g)]) << 8 | UInt32(ramp[at + Int(color.b)])
                    }
                    for (i, dy) in positions.enumerated() {
                        let start = band + dy * side + column * cell
                        start[0] = pixel(i * 3)
                        (start + 1).update(repeating: pixel(i * 3 + 1), count: cell - 2)
                        start[cell - 1] = pixel(i * 3 + 2)
                    }
                }
                for line in 2..<(cell - 1) {
                    (band + line * side).update(from: band + side, count: side)
                }
            }
        }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                       space: space, bitmapInfo: format, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

@MainActor
struct OverlayChromeEngine {
    static func layout(_ state: OverlayChromeState) -> OverlayChromeLayout {
        var layout = OverlayChromeLayout(bounds: state.bounds, backingScale: state.backingScale,
                                         dark: state.dark, windowed: state.windowedToolbarScale != nil)
        if let label = state.dimension {
            layout.cards.append(labelCard(.dimension, label, state: state))
        }
        if let config = state.config, let selection = state.selection, !config.toolbar.isEntireToolbarHidden {
            layout.cards += toolbar(state, config, selection)
        }
        // A picker can outlive the style row (e.g. while the selected object changes).
        if let picker = state.picker {
            let card = pickerCard(picker, layout: layout, area: state.toolbarArea)
            layout.picker = picker
            layout.cards.append(card)
        }
        if let tooltip = state.tooltip {
            layout.cards.append(labelCard(.tooltip, tooltip, state: state))
        }
        if let mag = state.magnifier {
            let pad = ChromeMagnifier.padding
            let w = ChromeMagnifier.gridSide + pad * 2
            let h = ChromeMagnifier.gridSide + pad + 54
            let pt = mag.point
            let x = pt.x + 22 + w > state.bounds.width - 8 ? pt.x - w - 22 : pt.x + 22
            let y = pt.y + 22 + h > state.bounds.height - 8 ? pt.y - h - 22 : pt.y + 22
            layout.cards.append(ChromeCard(kind: .magnifier, frame: CGRect(x: x.rounded(), y: y.rounded(), width: w, height: h)))
            layout.magnifier = mag
        }
        if let banner = state.banner {
            layout.cards.append(labelCard(.banner, ChromeLabel(text: banner, anchor: .zero), state: state))
        }
        return layout
    }

    private static func labelFont(_ kind: ChromeCard.Kind, scale: CGFloat) -> NSFont {
        if kind == .dimension { return .monospacedDigitSystemFont(ofSize: 11 * scale, weight: .medium) }
        return .systemFont(ofSize: kind == .banner ? 12.5 : 11, weight: .medium)
    }

    private static func labelCard(_ kind: ChromeCard.Kind, _ label: ChromeLabel, state: OverlayChromeState) -> ChromeCard {
        let scale = kind == .dimension ? CGFloat(state.config?.uiScale.factor ?? 1) : 1
        var attrs: [NSAttributedString.Key: Any] = [.font: labelFont(kind, scale: scale)]
        if kind == .dimension { attrs[.kern] = 0.2 }
        let size = (label.text as NSString).size(withAttributes: attrs)
        let w = (size.width + (kind == .banner ? 28 : 14 * scale)).rounded()
        let h = (size.height + (kind == .banner ? 14 : kind == .tooltip ? 8 : 6 * scale)).rounded()
        let area = state.toolbarArea
        let anchor = label.anchor
        let origin: CGPoint
        var arrowOnTop = false
        switch kind {
        case .dimension:
            let x = max(6, min(state.bounds.width - w - 6, anchor.minX))
            let y = anchor.minY >= h + 10 ? anchor.minY - h - 6 : anchor.minY + 7
            origin = CGPoint(x: x, y: y)
        case .tooltip:
            let x = max(area.minX + 6, min(area.maxX - w - 6, (anchor.midX - w * 0.5).rounded()))
            let below = (anchor.maxY + 7).rounded()
            arrowOnTop = below + h <= area.maxY - 6
            origin = CGPoint(x: x, y: arrowOnTop ? below : (anchor.minY - h - 7).rounded())
        default:
            origin = CGPoint(x: (area.midX - w * 0.5).rounded(), y: area.minY + 32)
        }
        return ChromeCard(kind: kind, frame: CGRect(origin: origin, size: CGSize(width: w, height: h)),
                          scale: scale, arrowX: kind == .tooltip ? anchor.midX : nil,
                          arrowOnTop: arrowOnTop, label: label.text)
    }

    private struct MainButton {
        let slot: ToolbarSlot
        let zone: Int
        let glyph: ToolbarGlyph
        let tooltip: String
        let action: ChromeAction
        var enabled = true
        var selected = false
    }

    private static func mainButtons(_ state: OverlayChromeState, _ cfg: AirSnipConfig) -> [MainButton] {
        let lang = cfg.language
        func keyText(_ key: HotkeyBinding) -> String { key.isUnbound ? "" : " · \(key.displayString(in: lang))" }
        return cfg.toolbar.mainOrder.compactMap { slot in
            guard cfg.toolbar.isVisible(slot) else { return nil }
            switch slot {
            case .tool(let tool):
                return MainButton(slot: slot, zone: 0, glyph: tool.descriptor.glyph,
                                  tooltip: tool.displayName(in: lang) + keyText(cfg.toolKeys.binding(for: tool)),
                                  action: .tool(tool), selected: state.activeTool == tool)
            case .pin where !state.pinEditor:
                let key = keyText(cfg.hotkeys.pin)
                return MainButton(slot: slot, zone: 1, glyph: .pin, tooltip: L10n.tr("贴图\(key)", "Pin\(key)", in: lang), action: .pin)
            case .undo:
                return MainButton(slot: slot, zone: 1, glyph: .undo, tooltip: L10n.tr("撤销 · ⌘Z", "Undo · ⌘Z", in: lang),
                                  action: .undo, enabled: state.canUndo)
            case .ocr:
                let key = keyText(cfg.hotkeys.ocr)
                return MainButton(slot: slot, zone: 1, glyph: .ocr, tooltip: L10n.tr("识字\(key)", "OCR\(key)", in: lang), action: .ocr)
            case .cancel:
                return MainButton(slot: slot, zone: 2, glyph: .cancel, tooltip: L10n.tr("取消 · Esc", "Cancel · Esc", in: lang), action: .cancel)
            case .longshot where !state.selectionLocked:
                let key = keyText(cfg.hotkeys.longshot)
                return MainButton(slot: slot, zone: 2, glyph: .longshot, tooltip: L10n.tr("长截图\(key)", "Longshot\(key)", in: lang), action: .longshot)
            case .save:
                return MainButton(slot: slot, zone: 2, glyph: .save, tooltip: L10n.tr("保存 · ⌘S", "Save · ⌘S", in: lang), action: .save)
            case .copy:
                return MainButton(slot: slot, zone: 2, glyph: .copy, tooltip: L10n.tr("完成 · Enter", "Done · Enter", in: lang), action: .copy)
            default: return nil
            }
        }
    }

    private enum StyleMode: Equatable {
        case stroke(showFill: Bool), blur, text

        init?(_ state: OverlayChromeState, _ vis: ToolbarConfig) {
            guard let tool = state.selectedTool ?? state.activeTool else { return nil }
            switch tool.descriptor.style {
            case .none: return nil
            case .type where vis.isVisible(.textRow): self = .text
            case .type where state.selectedTool != nil: return nil
            case .blur: self = .blur
            case .fill: self = .stroke(showFill: vis.isVisible(.fill))
            case .type, .stroke: self = .stroke(showFill: false)
            }
        }
    }

    private static func toolbar(_ state: OverlayChromeState, _ cfg: AirSnipConfig, _ selection: ASRect) -> [ChromeCard] {
        let buttons = mainButtons(state, cfg)
        guard !buttons.isEmpty else { return [] }
        let uis = state.windowedToolbarScale ?? CGFloat(cfg.uiScale.factor)
        let side = 28 * uis, padX = 9.5 * uis, padY = 4.5 * uis, gap = 3.5 * uis, extra = 8 * uis
        let dividerIndices = cfg.toolbar.hasCustomMainOrder ? [] : buttons.indices.dropFirst().filter { i in
            buttons[i].zone != buttons[i - 1].zone
        }
        let w = (padX * 2 + CGFloat(buttons.count) * side + CGFloat(buttons.count - 1) * gap
            + CGFloat(dividerIndices.count) * extra).rounded()
        let h = (side + padY * 2).rounded()
        let area = state.toolbarArea
        let x = max(area.minX + 8, min(area.maxX - w - 8, (selection.maxX - w).rounded()))
        let mode = StyleMode(state, cfg.toolbar)
        let rowH = (33 * uis).rounded()
        let stackH = h + (mode == nil ? 0 : rowH + 7.5 * uis)
        var y = (selection.maxY + 8.5).rounded()
        if y + stackH > area.maxY - 8 {
            let above = (selection.minY - stackH - 8.5).rounded()
            y = above >= area.minY + 8 ? above : (selection.maxY - stackH - 8.5).rounded()
        }
        y = max(area.minY + 8, min(area.maxY - h - 8, y))

        let frame = CGRect(x: x, y: y, width: w, height: h)
        var card = ChromeCard(kind: .toolbar, frame: frame, scale: uis)
        let grid = OverlayPixelGrid(scale: state.backingScale)
        var curX = frame.minX + padX
        var anchorX: CGFloat?
        for (index, button) in buttons.enumerated() {
            if dividerIndices.contains(index) {
                let divX = grid.snap(curX - gap * 0.5 + extra * 0.5, lineWidth: 1)
                let height = 14 * uis
                card.dividers.append(CGRect(x: divX, y: (frame.midY - height * 0.5).rounded(), width: 0, height: height))
                curX += extra
            }
            let rect = CGRect(x: curX, y: y + padY, width: side, height: side)
            let id = button.slot.key
            card.items.append(ChromeHitItem(id: id, rect: rect, tooltip: button.tooltip,
                                            action: button.enabled ? button.action : ChromeAction.none,
                                            paint: .glyph(button.glyph, enabled: button.enabled, selected: button.selected),
                                            hovered: button.enabled && state.hoveredID == id,
                                            pressed: button.enabled && state.pressedID == id))
            if button.selected || (anchorX == nil && state.selectedTool.map(ToolbarSlot.tool) == button.slot) {
                anchorX = rect.midX
            }
            curX += side + gap
        }
        guard let mode else { return [card] }
        return [card, styleCard(mode, state, cfg, main: card, anchorX: anchorX, height: rowH)]
    }

    private static func styleCard(_ mode: StyleMode, _ state: OverlayChromeState, _ cfg: AirSnipConfig,
                                  main: ChromeCard, anchorX: CGFloat?, height: CGFloat) -> ChromeCard {
        let uis = main.scale
        let bar = main.frame
        let indices = (0..<ColorPalette.swatchCount).filter { cfg.toolbar.isVisible(.color($0)) }
        let slot = 23 * uis, gap = 2.5 * uis
        let swatchesW = indices.isEmpty ? 0 : CGFloat(indices.count) * slot + CGFloat(indices.count - 1) * gap
        let w: CGFloat
        switch mode {
        case .blur: w = (104 * uis).rounded()
        case .stroke(let fill):
            let leftW = (3 * 24 + 2 * 3 + (fill ? 29.0 : 0)) * uis
            w = (14 * uis + leftW + (swatchesW > 0 ? 13 * uis + swatchesW : 0)).rounded()
        case .text: w = (swatchesW > 0 ? 273 * uis + swatchesW : 261 * uis).rounded()
        }
        let target = anchorX ?? (bar.minX + min(bar.width * 0.5, w * 0.5))
        let area = state.toolbarArea
        let minConnected = max(area.minX + 8, bar.minX - 24 * uis)
        let maxConnected = min(area.maxX - w - 8, max(minConnected, bar.maxX - w + 24 * uis))
        let connected = max(minConnected, min(maxConnected, (target - w * 0.5).rounded()))
        let x = max(area.minX + 8, min(area.maxX - w - 8, connected))
        let below = bar.maxY + height + 7 * uis <= area.maxY - 6
        let y = (below ? bar.maxY + 7 * uis : bar.minY - height - 7 * uis).rounded()
        let row = CGRect(x: x, y: y, width: w, height: height)
        var card = ChromeCard(kind: .style, frame: row, scale: uis, arrowX: anchorX, arrowOnTop: below)
        let lang = cfg.language
        var curX = x + 7 * uis
        func lane(_ x: CGFloat, _ width: CGFloat) -> CGRect {
            CGRect(x: x, y: y + 4 * uis, width: width * uis, height: height - 8 * uis)
        }
        func add(_ id: String, _ rect: CGRect, _ tip: String, _ action: ChromeAction, _ paint: ChromeHitItem.Paint) {
            card.items.append(ChromeHitItem(id: id, rect: rect, tooltip: tip, action: action,
                                            paint: paint, hovered: state.hoveredID == id))
        }

        if mode == .text {
            let family = lane(curX, 112)
            add("text.family", family, L10n.tr("字体", "Font", in: lang), .font, .family(state.fontFamily))
            let bold = lane(family.maxX + 4 * uis, 24)
            add("text.bold", bold, L10n.tr("粗体", "Bold", in: lang), .bold, .trait("bold", selected: state.bold))
            let italic = lane(bold.maxX + 2 * uis, 24)
            add("text.italic", italic, L10n.tr("斜体", "Italic", in: lang), .italic, .trait("italic", selected: state.italic))
            let stepper = lane(italic.maxX + 5 * uis, 76)
            card.items.append(ChromeHitItem(id: "text.size", rect: stepper, paint: .stepper(Int(state.fontSize.rounded()))))
            add("text.size.down", lane(stepper.minX, 22), L10n.tr("减小字号", "Smaller Font", in: lang), .fontSize(-2), .none)
            add("text.size.up", lane(stepper.maxX - 22 * uis, 22), L10n.tr("增大字号", "Larger Font", in: lang), .fontSize(2), .none)
            curX = stepper.maxX + 6 * uis
        } else {
            let blur = mode == .blur
            let values: [Double] = blur ? [8, 16, 28] : [2, 4, 8]
            let radii: [CGFloat] = blur ? [2.6, 4.1, 5.7] : [2, 3.4, 5]
            let tips = blur ? [L10n.tr("轻", "Light", in: lang), L10n.tr("中", "Medium", in: lang), L10n.tr("强", "Strong", in: lang)]
                            : [L10n.tr("细", "Thin", in: lang), L10n.tr("中", "Medium", in: lang), L10n.tr("粗", "Thick", in: lang)]
            let value = blur ? state.selectedBlur : state.selectedWidth
            for i in values.indices {
                let id = "\(blur ? "blur" : "stroke").preset.\(i)"
                add(id, lane(curX, blur ? 28 : 24), tips[i], blur ? .blur(values[i]) : .stroke(values[i]),
                    .preset(radius: radii[i], halo: blur ? 10 : 9.5, selected: abs(value - values[i]) < (blur ? 3.5 : 1.2)))
                curX += (blur ? 31 : 27) * uis
            }
            if blur { return card }
            if mode == .stroke(showFill: true) {
                let rect = lane(curX + 2 * uis, 24)
                add("edit.fill", rect, L10n.tr("填充", "Fill", in: lang), .fill, .fill(state.selectedFill))
                curX = rect.maxX + 3 * uis
            }
            curX += 4 * uis
        }

        if !indices.isEmpty {
            let sepX = OverlayPixelGrid(scale: state.backingScale).snap(curX, lineWidth: 1)
            card.dividers.append(CGRect(x: sepX, y: row.minY + 7 * uis, width: 0, height: row.height - 14 * uis))
            var sx = sepX + 6 * uis
            let sy = row.midY - slot * 0.5
            for i in indices {
                let id = "swatch.\(i)"
                card.items.append(ChromeHitItem(id: id, rect: CGRect(x: sx, y: sy, width: slot, height: slot),
                                                tooltip: L10n.tr("双击自定义颜色", "Double-click to customize color", in: lang),
                                                action: .swatch(i), doubleClickAction: .openPicker(i),
                                                paint: .swatch(cfg.swatchColors[i], selected: state.swatchIndex == i),
                                                hovered: state.hoveredID == id))
                sx += slot + gap
            }
        }
        return card
    }

    private static func pickerCard(_ picker: ChromeColorPicker, layout: OverlayChromeLayout, area: CGRect) -> ChromeCard {
        let main = layout.frame(.toolbar), style = layout.frame(.style)
        let anchor = layout.itemRect(id: "swatch.\(picker.swatchIndex)") ?? (style != .zero ? style : main)
        let w: CGFloat = 220, h: CGFloat = 202
        let x = max(area.minX + 8, min(area.maxX - w - 8, (anchor.midX - w * 0.5).rounded()))
        let top = style != .zero ? min(main.minY, style.minY) : main.minY
        let below = (max(main.maxY, style.maxY) + 8).rounded()
        let arrowOnTop = below + h <= area.maxY - 8
        let y = arrowOnTop ? below : max(area.minY + 8, (top - h - 8).rounded())
        let frame = CGRect(x: x, y: y, width: w, height: h)
        let geometry = ChromePickerGeometry(panel: frame)
        var items = [
            ChromeHitItem(id: "picker.sv", rect: geometry.svRect, cursor: .crosshair, action: .saturationValue),
            ChromeHitItem(id: "picker.hue", rect: geometry.hueRect, cursor: .crosshair, action: .hue),
        ]
        for (i, rect) in geometry.quickRects.enumerated() {
            items.append(ChromeHitItem(id: "picker.quick.\(i)", rect: rect, action: .quickColor(ColorPalette.quickColors[i])))
        }
        return ChromeCard(kind: .picker, frame: frame, arrowX: anchor.midX, arrowOnTop: arrowOnTop, items: items)
    }

    static func draw(_ layout: OverlayChromeLayout, in ctx: CGContext, dirtyRect: CGRect,
                     shadows: OverlayShadowSpace, loupeCache: LoupeMaterialCache?, useRasterGrid: Bool = true,
                     backdrop: () -> CGImage?, sample: (Int, Int) -> RGBAColor?) {
        let engine = Self(layout: layout, shadows: shadows)
        var painted = CGRect.null
        for card in layout.cards {
            let frame = card.dirtyFrame(windowed: layout.windowed)
            guard frame.intersects(dirtyRect) else { continue }
            let (radius, arrowW, arrowH, offset, blur, lightAlpha, darkAlpha) = card.kind.material
            let dark = card.kind == .magnifier || layout.dark
            let path = engine.makeCalloutBubblePath(rect: card.frame, cornerRadius: radius * card.scale,
                                                   arrowX: card.arrowX, arrowOnTop: card.arrowOnTop,
                                                   arrowWidth: arrowW * card.scale, arrowHeight: arrowH * card.scale)
            let cache = card.kind == .magnifier && !painted.intersects(frame) ? loupeCache : nil
            engine.drawFrostedMaterial(in: ctx, path: path, dark: dark, backdrop: backdrop,
                                       shadowOffsetY: offset, shadowBlur: blur, shadowAlpha: dark ? darkAlpha : lightAlpha,
                                       loupeCache: cache)
            painted = painted.union(frame)
            switch card.kind {
            case .toolbar, .style:
                engine.drawControls(card, in: ctx, dirtyRect: dirtyRect)
            case .picker:
                if let picker = layout.picker, let geometry = layout.colorPickerGeometry {
                    engine.drawColorPicker(in: ctx, picker: picker, geometry: geometry)
                }
            case .magnifier:
                if let magnifier = layout.magnifier {
                    engine.drawMagnifierHUD(in: ctx, magnifier: magnifier, cardRect: card.frame,
                                            raster: useRasterGrid ? loupeCache?.gridRaster : nil, sample: sample)
                }
            case .dimension, .tooltip, .banner:
                if let label = card.label { engine.drawLabel(label, card: card) }
            }
        }
    }

    private let layout: OverlayChromeLayout
    private let shadows: OverlayShadowSpace
    private var bounds: CGRect { layout.bounds }
    private var isWindowedPinAnnotation: Bool { layout.windowed }
    private var grid: OverlayPixelGrid { OverlayPixelGrid(scale: layout.backingScale) }


    private func drawLabel(_ text: String, card: ChromeCard) {
        let dark = layout.dark
        let dimension = card.kind == .dimension
        let fg = dark
            ? NSColor(srgbRed: 0.957, green: 0.957, blue: 0.965, alpha: 1)
            : dimension ? NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1)
                        : NSColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 1)
        var attrs: [NSAttributedString.Key: Any] = [.font: Self.labelFont(card.kind, scale: card.scale), .foregroundColor: fg]
        if dimension { attrs[.kern] = 0.2 }
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: CGPoint(x: card.frame.midX - size.width * 0.5,
                                           y: card.frame.midY - size.height * 0.5), withAttributes: attrs)
    }

    private func drawControls(_ card: ChromeCard, in ctx: CGContext, dirtyRect: CGRect) {
        let dark = layout.dark
        let uis = card.scale
        let bar = card.kind == .toolbar
        let alpha = dark ? (bar ? 0.11 : 0.13) : (bar ? 0.085 : 0.10)
        ctx.setStrokeColor(CGColor(srgbRed: dark ? 1 : 0, green: dark ? 1 : 0, blue: dark ? 1 : 0, alpha: alpha))
        ctx.setLineWidth(1)
        for div in card.dividers {
            ctx.addLines(between: [CGPoint(x: div.minX, y: div.minY), CGPoint(x: div.minX, y: div.maxY)])
        }
        ctx.strokePath()

        let textColor = dark ? NSColor(srgbRed: 0.94, green: 0.94, blue: 0.95, alpha: 1)
                             : NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1)
        let hoverCircle = dark ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.09)
                               : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.06)
        let halo = dark ? CGColor(srgbRed: 0.212, green: 0.212, blue: 0.243, alpha: 1.0)
                        : CGColor(srgbRed: 0.918, green: 0.918, blue: 0.937, alpha: 1.0)
        let dot = dark ? CGColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1.0)
                       : CGColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 1.0)
        let capsuleFill = dark ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.07)
                                : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.045)
        let capsuleBorder = dark ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12)
                                  : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.09)
        for item in card.items where item.rect.insetBy(dx: -4, dy: -4).intersects(dirtyRect) {
            let r = item.rect
            func capsule(_ fill: CGColor, border: CGColor? = nil) {
                let p = CGPath(roundedRect: r, cornerWidth: 5 * uis, cornerHeight: 5 * uis, transform: nil)
                ctx.addPath(p)
                ctx.setFillColor(fill)
                if let border {
                    ctx.setStrokeColor(border)
                    ctx.setLineWidth(0.75)
                    ctx.fillPath()
                    ctx.addPath(p)
                    ctx.strokePath()
                } else {
                    ctx.fillPath()
                }
            }
            switch item.paint {
            case .none:
                break
            case .glyph(let glyph, let enabled, let selected):
                drawMainButton(item, glyph: glyph, enabled: enabled, selected: selected, in: ctx, uis: uis, normal: textColor)
            case .preset(let radius, let haloRadius, let selected):
                if selected || item.hovered {
                    ctx.fillEllipse(in: circle(r, radius: haloRadius * uis), color: selected ? halo : hoverCircle)
                }
                ctx.fillEllipse(in: circle(r, radius: radius * uis), color: selected ? dot : textColor.cgColor)
            case .fill(let filled):
                if filled || item.hovered { capsule(filled ? halo : hoverCircle) }
                let chip = grid.snap(circle(r, radius: 5.7 * uis), lineWidth: 1)
                let path = CGPath(roundedRect: chip, cornerWidth: 2 * uis, cornerHeight: 2 * uis, transform: nil)
                ctx.addPath(path)
                if filled {
                    ctx.setFillColor(dot)
                    ctx.fillPath()
                } else {
                    ctx.saveGState()
                    ctx.setStrokeColor(textColor.cgColor)
                    ctx.setLineWidth(1)
                    ctx.setLineDash(phase: 0, lengths: [2.2 * uis, 1.8 * uis])
                    ctx.strokePath()
                    ctx.restoreGState()
                }
            case .swatch(let c, let selected):
                drawSwatch(c, selected: selected, hovered: item.hovered, in: ctx, rect: r, uis: uis, dark: dark)
            case .family(let family):
                capsule(item.hovered ? hoverCircle : capsuleFill, border: capsuleBorder)
                let short = family.count > 13 ? String(family.prefix(12)) + "…" : family
                let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11 * uis, weight: .medium),
                                                           .foregroundColor: textColor]
                let size = (short as NSString).size(withAttributes: attrs)
                (short as NSString).draw(at: CGPoint(x: r.minX + 7 * uis, y: r.midY - size.height * 0.5), withAttributes: attrs)
                let x = r.maxX - 9 * uis, y = r.midY
                ctx.setStrokeColor(textColor.withAlphaComponent(0.7).cgColor)
                ctx.setLineWidth(1.1 * uis)
                ctx.addLines(between: [CGPoint(x: x - 2.6 * uis, y: y - 1.2 * uis), CGPoint(x: x, y: y + 1.6 * uis), CGPoint(x: x + 2.6 * uis, y: y - 1.2 * uis)])
                ctx.strokePath()
            case .trait(let symbol, let selected):
                if selected || item.hovered { capsule(selected ? halo : hoverCircle) }
                let color = selected ? (dark ? NSColor.white : NSColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 1)) : textColor
                drawSymbol(symbol, in: r, pointSize: 11 * uis, color: color)
            case .stepper(let value):
                capsule(capsuleFill, border: capsuleBorder)
                let inset = 3.6 * uis
                let y = r.midY, minus = r.minX + 11 * uis, plus = r.maxX - 11 * uis
                ctx.setStrokeColor(textColor.cgColor)
                ctx.setLineWidth(1.15 * uis)
                for x in [minus, plus] {
                    ctx.addLines(between: [CGPoint(x: x - inset, y: y), CGPoint(x: x + inset, y: y)])
                }
                ctx.addLines(between: [CGPoint(x: plus, y: y - inset), CGPoint(x: plus, y: y + inset)])
                ctx.strokePath()
                let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11 * uis, weight: .medium),
                                                           .foregroundColor: textColor]
                let label = "\(value)" as NSString
                let size = label.size(withAttributes: attrs)
                label.draw(at: CGPoint(x: r.midX - size.width * 0.5, y: y - size.height * 0.5), withAttributes: attrs)
            }
        }
    }

    private func circle(_ rect: CGRect, radius: CGFloat) -> CGRect {
        CGRect(x: rect.midX - radius, y: rect.midY - radius, width: 2 * radius, height: 2 * radius)
    }

    private func drawMainButton(_ item: ChromeHitItem, glyph: ToolbarGlyph, enabled: Bool, selected: Bool,
                                in ctx: CGContext, uis: CGFloat, normal: NSColor) {
        let dark = layout.dark
        let rect = item.rect
        let highlighted = item.hovered || item.pressed
        if selected || highlighted {
            let pill = rect.insetBy(dx: 0.8 * uis, dy: 0.8 * uis)
            let path = CGPath(roundedRect: pill, cornerWidth: 6 * uis, cornerHeight: 6 * uis, transform: nil)
            let background: CGColor
            if selected {
                background = dark ? CGColor(srgbRed: 0.212, green: 0.212, blue: 0.243, alpha: 1)
                                  : CGColor(srgbRed: 0.925, green: 0.925, blue: 0.941, alpha: 1)
            } else if glyph == .cancel {
                background = dark ? CGColor(srgbRed: 0.92, green: 0.28, blue: 0.28, alpha: 0.18)
                                  : CGColor(srgbRed: 0.90, green: 0.22, blue: 0.22, alpha: 0.10)
            } else if glyph == .copy {
                background = dark ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14)
                                  : CGColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 0.10)
            } else {
                let v: CGFloat = dark ? 1 : 0
                let alpha = dark ? (item.pressed ? 0.14 : 0.08) : (item.pressed ? 0.09 : 0.05)
                background = CGColor(srgbRed: v, green: v, blue: v, alpha: alpha)
            }
            ctx.fill(path, color: background)
            if selected {
                ctx.addPath(path)
                ctx.setStrokeColor(dark ? CGColor(srgbRed: 0.295, green: 0.295, blue: 0.335, alpha: 1)
                                        : CGColor(srgbRed: 0.835, green: 0.835, blue: 0.865, alpha: 1))
                ctx.setLineWidth(0.75)
                ctx.strokePath()
            }
        }

        let tint: NSColor
        if !enabled {
            tint = dark ? NSColor(srgbRed: 0.40, green: 0.40, blue: 0.44, alpha: 1)
                        : NSColor(srgbRed: 0.65, green: 0.65, blue: 0.69, alpha: 1)
        } else if selected || glyph == .copy {
            tint = dark ? NSColor(srgbRed: 0.98, green: 0.98, blue: 0.99, alpha: 1)
                        : NSColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 1)
        } else if glyph == .cancel && highlighted {
            tint = dark ? NSColor(srgbRed: 0.98, green: 0.44, blue: 0.44, alpha: 1)
                        : NSColor(srgbRed: 0.82, green: 0.20, blue: 0.22, alpha: 1)
        } else {
            tint = normal
        }
        let knockout = dark ? NSColor(srgbRed: 0.11, green: 0.11, blue: 0.125, alpha: 1)
                            : NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        ctx.saveGState()
        if item.pressed {
            ctx.translateBy(x: rect.midX, y: rect.midY)
            ctx.scaleBy(x: 0.92, y: 0.92)
            ctx.translateBy(x: -rect.midX, y: -rect.midY)
        }
        drawToolbarGlyph(glyph, in: ctx, rect: rect, uis: uis, color: tint, knockoutColor: knockout)
        ctx.restoreGState()
    }

    private func makeCalloutBubblePath(
        rect: CGRect,
        cornerRadius r0: CGFloat,
        arrowX: CGFloat?,
        arrowOnTop: Bool,
        arrowWidth: CGFloat = 11.0,
        arrowHeight: CGFloat = 5.5
    ) -> CGPath {
        let r = min(r0, min(rect.width, rect.height) * 0.5)
        guard let rawAX = arrowX else {
            return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        }
        let halfW = arrowWidth * 0.5
        let minAX = rect.minX + r + halfW + 2
        let maxAX = rect.maxX - r - halfW - 2
        guard maxAX >= minAX else {
            return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        }
        let cx = max(minAX, min(maxAX, rawAX))

        let p = CGMutablePath()
        p.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
        if arrowOnTop {
            p.addLine(to: CGPoint(x: cx - halfW, y: rect.minY))
            p.addLine(to: CGPoint(x: cx - 0.8, y: rect.minY - arrowHeight + 0.8))
            p.addQuadCurve(
                to: CGPoint(x: cx + 0.8, y: rect.minY - arrowHeight + 0.8),
                control: CGPoint(x: cx, y: rect.minY - arrowHeight)
            )
            p.addLine(to: CGPoint(x: cx + halfW, y: rect.minY))
        }
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.minY + r), radius: r)
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        p.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.maxX - r, y: rect.maxY), radius: r)
        if !arrowOnTop {
            p.addLine(to: CGPoint(x: cx + halfW, y: rect.maxY))
            p.addLine(to: CGPoint(x: cx + 0.8, y: rect.maxY + arrowHeight - 0.8))
            p.addQuadCurve(
                to: CGPoint(x: cx - 0.8, y: rect.maxY + arrowHeight - 0.8),
                control: CGPoint(x: cx, y: rect.maxY + arrowHeight)
            )
            p.addLine(to: CGPoint(x: cx - halfW, y: rect.maxY))
        }
        p.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        p.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY - r), radius: r)
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: rect.minX + r, y: rect.minY), radius: r)
        p.closeSubpath()
        return p
    }

    private func drawCardShadows(in ctx: CGContext, path: CGPath, bounds: CGRect, dark: Bool,
                                 offset: CGFloat, blur: CGFloat, alpha: CGFloat, space: OverlayShadowSpace,
                                 deviceScale: CGFloat = 1) {
        let fill = dark ? CGColor(srgbRed: 0.11, green: 0.12, blue: 0.14, alpha: 1)
            : CGColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 1)
        ctx.saveGState()
        let outside = CGMutablePath()
        outside.addRect(bounds)
        outside.addPath(path)
        ctx.addPath(outside)
        ctx.clip(using: .evenOdd)
        for (offset, blur, alpha) in [(offset, blur, alpha), (1.0, 2.5, dark ? 0.28 : 0.12)] {
            ctx.saveGState()
            space.set(in: ctx, offset: offset * deviceScale, blur: blur * deviceScale,
                      color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: alpha))
            ctx.fill(path, color: fill)
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }

    private func drawFrostedMaterial(in ctx: CGContext, path: CGPath, dark: Bool, backdrop: () -> CGImage?,
                                     shadowOffsetY: CGFloat, shadowBlur: CGFloat, shadowAlpha: CGFloat,
                                     loupeCache: LoupeMaterialCache?) {
        let bbox = path.boundingBoxOfPath
        let grid = loupeCache.flatMap { _ in LoupeMaterialCache.Grid(ctx) }
        // Shadows must not extend the hit region of a windowed pin editor.
        if !isWindowedPinAnnotation {
            // Only copy onto clear chrome. An overlapping earlier card
            // must see the original shadow passes and glass blending.
            let cached: Bool
            if let cache = loupeCache, let grid {
                cached = cache.drawShadow(in: ctx, grid: grid, frame: bbox, margin: 3 * shadowBlur + shadowOffsetY) { tile, rect, shape in
                    drawCardShadows(in: tile, path: shape, bounds: rect, dark: dark, offset: shadowOffsetY,
                                    blur: shadowBlur, alpha: shadowAlpha, space: .detachedBitmap, deviceScale: grid.scale)
                }
            } else { cached = false }
            if !cached {
                drawCardShadows(in: ctx, path: path, bounds: bounds, dark: dark, offset: shadowOffsetY,
                                blur: shadowBlur, alpha: shadowAlpha, space: shadows)
            }
        }

        let glassFill = dark
            ? CGColor(srgbRed: 0.110, green: 0.110, blue: 0.125, alpha: 0.95)
            : CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)
        let image = backdrop()
        func paintGlass(_ ctx: CGContext, _ shape: CGPath, _ rows: CGRect?) {
            ctx.saveGState()
            ctx.addPath(shape)
            ctx.clip()
            if let rows { ctx.clip(to: rows) }
            if let image {
                ctx.saveGState()
                ctx.interpolationQuality = .high
                ctx.translateBy(x: 0, y: bounds.height)
                ctx.scaleBy(x: 1, y: -1)
                ctx.draw(image, in: CGRect(origin: .zero, size: bounds.size))
                ctx.restoreGState()
            }
            ctx.fill(shape.boundingBoxOfPath, color: glassFill)
            ctx.restoreGState()
        }
        let cachedGlass = if let image, let loupeCache, let grid {
            loupeCache.drawGlass(path, in: ctx, grid: grid, source: image, projection: bounds.size, paint: paintGlass)
        } else { false }
        if !cachedGlass { paintGlass(ctx, path, nil) }

        // 3. Crisp Magpie 1px outer card hairline border
        let outerRim = dark
            ? CGColor(srgbRed: 0.185, green: 0.185, blue: 0.212, alpha: 1.0)
            : CGColor(srgbRed: 0.886, green: 0.886, blue: 0.906, alpha: 1.0)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setStrokeColor(outerRim)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawToolbarGlyph(
        _ glyph: ToolbarGlyph,
        in ctx: CGContext,
        rect: CGRect,
        uis: CGFloat,
        color: NSColor,
        knockoutColor: NSColor
    ) {
        let cx = rect.midX
        let cy = rect.midY
        let backing = max(1.0, layout.backingScale)
        // Snap stroke weight to exact integer physical pixels (2px on 2x Retina at 1.0x scale)
        let lw = max(1.0, (1.0 * uis * backing).rounded()) / backing

        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setFillColor(color.cgColor)
        ctx.setLineWidth(lw)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        func points(_ offsets: [(CGFloat, CGFloat)]) -> [CGPoint] {
            offsets.map { CGPoint(x: cx + $0.0 * uis, y: cy + $0.1 * uis) }
        }

        func stroke(_ offsets: [(CGFloat, CGFloat)], closed: Bool = false) {
            ctx.addLines(between: points(offsets))
            if closed { ctx.closePath() }
            ctx.strokePath()
        }

        func fill(_ offsets: [(CGFloat, CGFloat)]) {
            ctx.addLines(between: points(offsets))
            ctx.closePath()
            ctx.fillPath()
        }

        switch glyph {
        case .rect:
            let s = 13.0 * uis
            let r = grid.snap(CGRect(x: cx - s * 0.5, y: cy - s * 0.5, width: s, height: s), lineWidth: lw)
            ctx.setLineJoin(.miter)
            ctx.stroke(r)

        case .ellipse:
            let s = 13.6 * uis
            ctx.strokeEllipse(in: CGRect(x: cx - s * 0.5, y: cy - s * 0.5, width: s, height: s))

        case .line:
            stroke([(-5.8, 5.8), (5.8, -5.8)])

        case .arrow:
            stroke([(-5.9, 5.9), (3.4, -3.4)])
            fill([(6, -6), (1.2, -5.6), (5.6, -1.2)])

        case .pen:
            // Slender 45° marker/pencil silhouette with crisp 1px stroke
            stroke([(-6, 6), (-5.6, 2.8), (3.1, -5.9), (5.9, -3.1), (-2.8, 5.6)], closed: true)

        case .mosaic:
            // Pixel-snapped 2×2 checkerboard inside 1px square frame
            let s = 13.0 * uis
            let outer = grid.snap(CGRect(x: cx - s * 0.5, y: cy - s * 0.5, width: s, height: s), lineWidth: lw)
            let xm = (outer.midX * backing).rounded() / backing
            let ym = (outer.midY * backing).rounded() / backing
            ctx.setLineJoin(.miter)
            ctx.stroke(outer)
            ctx.fill(CGRect(x: outer.minX, y: outer.minY, width: xm - outer.minX, height: ym - outer.minY))
            ctx.fill(CGRect(x: xm, y: ym, width: outer.maxX - xm, height: outer.maxY - ym))

        case .text:
            ctx.addLines(between: points([(-5.2, 6.2), (0, -6.4), (5.2, 6.2)]))
            let barY = grid.snap(cy + 1.9 * uis, lineWidth: lw)
            ctx.addLines(between: [CGPoint(x: cx - 3.3 * uis, y: barY), CGPoint(x: cx + 3.3 * uis, y: barY)])
            ctx.strokePath()

        case .number:
            let s = 14.6 * uis
            ctx.strokeEllipse(in: CGRect(x: cx - s * 0.5, y: cy - s * 0.5, width: s, height: s))
            let font = NSFont(name: "TimesNewRomanPS-BoldMT", size: 10.6 * uis)
                ?? NSFont.systemFont(ofSize: 10.2 * uis, weight: .semibold)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let str: NSString = "1"
            let sz = str.size(withAttributes: attrs)
            str.draw(at: NSPoint(x: cx - sz.width * 0.5, y: cy - sz.height * 0.5), withAttributes: attrs)

        case .spotlight:
            ctx.setLineJoin(.miter)
            for side in [13.2, 5.8] {
                ctx.stroke(grid.snap(circle(rect, radius: side * uis * 0.5), lineWidth: lw))
            }

        case .pin:
            // Classic curved bell-collar thumbtack rotated +45° with tapered sharp needle
            ctx.translateBy(x: cx, y: cy)
            ctx.rotate(by: .pi / 4.0)
            let head = CGMutablePath()
            // Top cap rim
            head.move(to: CGPoint(x: -3.2 * uis, y: -6.3 * uis))
            head.addLine(to: CGPoint(x: 3.2 * uis, y: -6.3 * uis))
            head.addLine(to: CGPoint(x: 3.2 * uis, y: -4.9 * uis))
            // Concave waist flaring smoothly into bell collar
            head.addLine(to: CGPoint(x: 1.85 * uis, y: -4.5 * uis))
            head.addQuadCurve(
                to: CGPoint(x: 4.35 * uis, y: 0.95 * uis),
                control: CGPoint(x: 2.15 * uis, y: -1.1 * uis)
            )
            head.addLine(to: CGPoint(x: -4.35 * uis, y: 0.95 * uis))
            head.addQuadCurve(
                to: CGPoint(x: -1.85 * uis, y: -4.5 * uis),
                control: CGPoint(x: -2.15 * uis, y: -1.1 * uis)
            )
            head.addLine(to: CGPoint(x: -3.2 * uis, y: -4.9 * uis))
            head.closeSubpath()
            ctx.addPath(head)
            ctx.fillPath()

            // Sharp tapered filled needle
            let needle = CGMutablePath()
            needle.move(to: CGPoint(x: -0.72 * uis, y: 0.9 * uis))
            needle.addLine(to: CGPoint(x: 0.72 * uis, y: 0.9 * uis))
            needle.addLine(to: CGPoint(x: 0, y: 7.1 * uis))
            needle.closeSubpath()
            ctx.addPath(needle)
            ctx.fillPath()

        case .undo:
            // Crisp circular arc starting at 9 o'clock curving over top/right/bottom + solid downward triangle at 9 o'clock
            let r = 5.5 * uis
            let arcCenterX = cx + 0.5 * uis
            ctx.addArc(
                center: CGPoint(x: arcCenterX, y: cy),
                radius: r,
                startAngle: -.pi,
                endAngle: 0.52 * .pi,
                clockwise: false
            )
            ctx.strokePath()

            let ax = arcCenterX - r
            let ay = cy
            ctx.addLines(between: [CGPoint(x: ax - 2.2 * uis, y: ay - 0.6 * uis), CGPoint(x: ax + 2.2 * uis, y: ay - 0.6 * uis), CGPoint(x: ax, y: ay + 2.5 * uis)])
            ctx.closePath()
            ctx.fillPath()

        case .ocr:
            // Compact rounded-rect badge with bold slanted knocked-out "OCR"
            let bw = 19.6 * uis
            let bh = 13.0 * uis
            let rawBadge = CGRect(x: cx - bw * 0.5, y: cy - bh * 0.5, width: bw, height: bh)
            let badgeRect = CGRect(
                x: (rawBadge.minX * backing).rounded() / backing,
                y: (rawBadge.minY * backing).rounded() / backing,
                width: (rawBadge.width * backing).rounded() / backing,
                height: (rawBadge.height * backing).rounded() / backing
            )
            let bp = CGPath(roundedRect: badgeRect, cornerWidth: 2.5 * uis, cornerHeight: 2.5 * uis, transform: nil)
            ctx.addPath(bp)
            ctx.fillPath()
            let font = NSFont.systemFont(ofSize: 7.5 * uis, weight: .black)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: knockoutColor,
                .obliqueness: 0.14,
                .kern: -0.25 * uis
            ]
            let str: NSString = "OCR"
            let sz = str.size(withAttributes: attrs)
            str.draw(
                at: NSPoint(x: badgeRect.midX - sz.width * 0.5 - 0.25 * uis, y: badgeRect.midY - sz.height * 0.5),
                withAttributes: attrs
            )

        case .cancel:
            ctx.addLines(between: points([(-5.3, -5.3), (5.3, 5.3)]))
            ctx.addLines(between: points([(5.3, -5.3), (-5.3, 5.3)]))
            ctx.strokePath()

        case .longshot:
            let bw = 6.8 * uis
            let bh = 8.2 * uis
            let box = grid.snap(CGRect(x: cx - bw * 0.5, y: cy - bh * 0.5, width: bw, height: bh), lineWidth: lw)
            ctx.addPath(CGPath(roundedRect: box, cornerWidth: 1.0 * uis, cornerHeight: 1.0 * uis, transform: nil))
            ctx.strokePath()
            // Flatter, wider top & bottom chevrons
            let sides: [CGFloat] = [-1, 1]
            for side in sides {
                ctx.addLines(between: points([(-2.7, side * 6), (0, side * 8), (2.7, side * 6)]))
            }
            ctx.strokePath()

        case .save:
            // Shallow pixel-snapped tray [ _ ]
            let xL = grid.snap(cx - 6.2 * uis, lineWidth: lw)
            let xR = grid.snap(cx + 6.2 * uis, lineWidth: lw)
            let yBot = grid.snap(cy + 6.0 * uis, lineWidth: lw)
            let yLip = grid.snap(cy + 3.4 * uis, lineWidth: lw)
            let xMid = grid.snap(cx, lineWidth: lw)
            ctx.setLineJoin(.miter)
            ctx.move(to: CGPoint(x: xL, y: yLip))
            ctx.addLine(to: CGPoint(x: xL, y: yBot))
            ctx.addLine(to: CGPoint(x: xR, y: yBot))
            ctx.addLine(to: CGPoint(x: xR, y: yLip))
            ctx.strokePath()

            // Vertical arrow stem + compact solid triangle head
            ctx.setLineJoin(.round)
            ctx.addLines(between: [CGPoint(x: xMid, y: cy - 6.2 * uis), CGPoint(x: xMid, y: cy + 1.4 * uis)])
            ctx.strokePath()

            ctx.addLines(between: [CGPoint(x: xMid - 2.9 * uis, y: cy + 0.5 * uis), CGPoint(x: xMid + 2.9 * uis, y: cy + 0.5 * uis), CGPoint(x: xMid, y: cy + 3.9 * uis)])
            ctx.closePath()
            ctx.fillPath()

        case .copy:
            ctx.setLineWidth(max(1, (1.15 * uis * backing).rounded()) / backing)
            stroke([(-6, 0.6), (-1.8, 5.2), (6.4, -5)])

        case .highlight:
            drawSymbol("highlighter", in: rect, pointSize: 13.0 * uis, color: color)
        }

        ctx.restoreGState()
    }

    private func swatchLuminance(_ color: RGBAColor) -> Double {
        (0.299 * Double(color.r) + 0.587 * Double(color.g) + 0.114 * Double(color.b)) / 255
    }

    private func swatchRim(luminance: Double, dark: Bool) -> CGColor {
        dark && luminance < 0.22 ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.28)
            : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.18)
    }

    private func drawSwatch(_ col: RGBAColor, selected isActive: Bool, hovered isHovered: Bool,
                            in ctx: CGContext, rect: CGRect, uis: CGFloat, dark: Bool) {
        let swRect = circle(rect, radius: (isHovered ? 16.6 : 15.2) * uis * 0.5)
        // Circular color dot
        ctx.saveGState()
        shadows.set(
            in: ctx, offset: 1, blur: 2.0,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.16)
        )
        ctx.fillEllipse(in: swRect, color: col.cgColor)
        ctx.restoreGState()

        // Crisp perimeter hairline so pure white / black swatches never vanish into glass
        let lum = swatchLuminance(col)
        ctx.strokeEllipse(in: swRect, color: swatchRim(luminance: lum, dark: dark), width: 0.8)

        if isActive {
            let ring = swRect.insetBy(dx: -2.4 * uis, dy: -2.4 * uis)
            ctx.strokeEllipse(in: ring, color: dark ? CGColor(srgbRed: 0.94, green: 0.94, blue: 0.96, alpha: 0.92) : CGColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 0.90), width: 1.4 * uis)

            // Contrast-aware inner checkmark ✓
            let checkColor = lum > 0.68
                ? CGColor(srgbRed: 0.10, green: 0.12, blue: 0.15, alpha: 0.92)
                : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96)
            ctx.saveGState()
            ctx.setStrokeColor(checkColor)
            ctx.setLineWidth(1.35 * uis)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            let cx = swRect.midX
            let cy = swRect.midY
            ctx.addLines(between: [CGPoint(x: cx - 3.3 * uis, y: cy + 0.2 * uis), CGPoint(x: cx - 0.8 * uis, y: cy + 2.7 * uis), CGPoint(x: cx + 3.6 * uis, y: cy - 2.4 * uis)])
            ctx.strokePath()
            ctx.restoreGState()
        }

    }

    private func drawColorPicker(in ctx: CGContext, picker: ChromeColorPicker, geometry: ChromePickerGeometry) {
        let dark = layout.dark
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let pureHue = ColorPalette.hsvToRGB(h: picker.hue, s: 1.0, v: 1.0)
        let liveColor = ColorPalette.hsvToRGB(h: picker.hue, s: picker.sat, v: picker.val)

        func gradient(_ colors: [CGColor], from start: CGPoint, to end: CGPoint) {
            let stops = colors.indices.map { CGFloat($0) / CGFloat(colors.count - 1) }
            guard let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: stops) else { return }
            ctx.drawLinearGradient(gradient, start: start, end: end,
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }

        func track(_ rect: CGRect, radius: CGFloat, rim: CGColor, width: CGFloat, paint: () -> Void) {
            let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.saveGState()
            ctx.addPath(path)
            ctx.clip()
            paint()
            ctx.restoreGState()
            ctx.stroke(path, color: rim, width: width)
        }

        // The saturation wash is horizontal; the black value wash is vertical.
        let svRect = geometry.svRect
        let svRim = dark ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.16)
            : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14)
        track(svRect, radius: 6.5, rim: svRim, width: 0.8) {
            gradient([CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), pureHue.cgColor],
                     from: CGPoint(x: svRect.minX, y: svRect.midY), to: CGPoint(x: svRect.maxX, y: svRect.midY))
            gradient([CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0), CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)],
                     from: CGPoint(x: svRect.midX, y: svRect.minY), to: CGPoint(x: svRect.midX, y: svRect.maxY))
        }

        let svKnobRect = geometry.svThumb(picker)
        ctx.saveGState()
        shadows.set(in: ctx, offset: 1, blur: 3, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.42))
        ctx.fillEllipse(in: svKnobRect, color: liveColor.cgColor)
        ctx.strokeEllipse(in: svKnobRect, color: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), width: 2.0)
        ctx.restoreGState()

        let hueRect = geometry.hueRect
        let hueRim = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14)
        track(hueRect, radius: 5, rim: hueRim, width: 0.6) {
            let colors = stride(from: 0.0, through: 360, by: 60).map { ColorPalette.hsvToRGB(h: $0, s: 1, v: 1).cgColor }
            gradient(colors, from: CGPoint(x: hueRect.minX, y: hueRect.midY), to: CGPoint(x: hueRect.maxX, y: hueRect.midY))
        }

        let hueThumb = geometry.hueThumb(picker)
        ctx.saveGState()
        shadows.set(in: ctx, offset: 1, blur: 2.5, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.36))
        ctx.fillEllipse(in: hueThumb, color: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.restoreGState()
        ctx.fillEllipse(in: hueThumb.insetBy(dx: 3.0, dy: 3.0), color: pureHue.cgColor)

        // 3. Circular quick swatches (2 rows x 6 cols)
        for (qr, qc) in zip(geometry.quickRects, ColorPalette.quickColors) {
            ctx.fillEllipse(in: qr, color: qc.cgColor)
            ctx.strokeEllipse(in: qr, color: swatchRim(luminance: swatchLuminance(qc), dark: dark), width: 0.8)
            if qc == liveColor {
                let ring = qr.insetBy(dx: -1.8, dy: -1.8)
                ctx.strokeEllipse(in: ring, color: dark ? CGColor(srgbRed: 0.94, green: 0.94, blue: 0.96, alpha: 0.90) : CGColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 0.88), width: 1.3)
            }
        }
    }

    private struct MagnifierFont {
        let font: CTFont
        let ascent: CGFloat
        let metrics: [UInt16: (glyph: CGGlyph, advance: CGFloat)]

        init(_ font: NSFont, alphabet: String) {
            self.font = font as CTFont
            ascent = CTFontGetAscent(self.font)
            let characters = Array(alphabet.utf16)
            var glyphs = [CGGlyph](repeating: 0, count: characters.count)
            CTFontGetGlyphsForCharacters(self.font, characters, &glyphs, characters.count)
            var advances = [CGSize](repeating: .zero, count: characters.count)
            CTFontGetAdvancesForGlyphs(self.font, .horizontal, glyphs, &advances, glyphs.count)
            metrics = Dictionary(uniqueKeysWithValues: characters.indices.compactMap { i in
                glyphs[i] == 0 ? nil : (characters[i], (glyphs[i], advances[i].width))
            })
        }
    }

    private static let magnifierHexFont = MagnifierFont(.monospacedSystemFont(ofSize: 10.5, weight: .semibold), alphabet: "#0123456789ABCDEF—")
    private static let magnifierPositionFont = MagnifierFont(.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium), alphabet: "0123456789(), ×px")
    private static let magnifierKeycapFont = MagnifierFont(.monospacedSystemFont(ofSize: 8.5, weight: .semibold), alphabet: "C")
    private static let colorCopyCheckmark = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [
                NSColor(cgColor: RGBAColor(hex: 0xB4F8CB).cgColor) ?? .white
            ])))

    private func drawMagnifierHUD(in ctx: CGContext, magnifier: ChromeMagnifier, cardRect: CGRect, raster: LoupeGridRaster?,
                                  sample: (Int, Int) -> RGBAColor?) {
        let pxX = magnifier.pixelX, pxY = magnifier.pixelY
        let centerColor = sample(pxX, pxY)
        let gridCells = ChromeMagnifier.cells
        let cellSize = ChromeMagnifier.cellSize
        let gridSide = ChromeMagnifier.gridSide
        let pad = ChromeMagnifier.padding
        ctx.saveGState()
        let gx0 = cardRect.minX + pad
        let gy0 = cardRect.minY + pad
        let gridRect = CGRect(x: gx0, y: gy0, width: gridSide, height: gridSide)
        let radius = LoupeGridRaster.radius
        let gridClip = CGPath(roundedRect: gridRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        let edges = raster?.draw(in: ctx, rect: gridRect, x: pxX, y: pxY, sample: sample)
        ctx.addPath(gridClip)
        ctx.clip()
        let half = gridCells / 2
        if let edges {
            ctx.saveGState()
            ctx.clip(to: edges)
        }
        let missing = CGColor(gray: 0.35, alpha: 1)
        var previousColor: RGBAColor?
        ctx.setFillColor(missing)
        ctx.setStrokeColor(LoupeGridRaster.stroke)
        ctx.setLineWidth(0.5)
        for y in -half...half {
            for x in -half...half {
                if edges != nil, y != half, x != half, (x != -half || y != -half) { continue }
                let color = sample(pxX + x, pxY + y)
                if color != previousColor {
                    ctx.setFillColor(color?.cgColor ?? missing)
                    previousColor = color
                }
                let rect = CGRect(x: gx0 + CGFloat(x + half) * cellSize, y: gy0 + CGFloat(y + half) * cellSize,
                                  width: cellSize, height: cellSize)
                ctx.fill(rect)
                ctx.stroke(rect)
            }
        }
        if edges != nil { ctx.restoreGState() }
        // Subtle optical crosshair bands + crisp center pixel reticle
        let centerRect = CGRect(
            x: gx0 + CGFloat(half) * cellSize,
            y: gy0 + CGFloat(half) * cellSize,
            width: cellSize,
            height: cellSize
        )
        ctx.fill(CGRect(x: centerRect.minX, y: gy0, width: cellSize, height: gridSide), color: CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.14))
        ctx.fill(CGRect(x: gx0, y: centerRect.minY, width: gridSide, height: cellSize))

        ctx.stroke(centerRect, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.62), width: 2.2)
        ctx.stroke(centerRect, color: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.98), width: 1.2)
        ctx.restoreGState()

        ctx.addPath(gridClip)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18))
        ctx.setLineWidth(0.8)
        ctx.strokePath()

        // Color dot + HEX + mini [C] keycap + live size or pixel coordinate
        let infoY = gy0 + gridSide + 7
        let swatchRect = CGRect(x: gx0, y: infoY + 1.5, width: 12.5, height: 12.5)
        ctx.fillEllipse(in: swatchRect, color: centerColor?.cgColor ?? CGColor(gray: 0.35, alpha: 1))
        ctx.strokeEllipse(in: swatchRect, color: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.72), width: 1.0)

        drawMagnifierLabel(
            centerColor?.hexString ?? "—", at: CGPoint(x: gx0 + 17.5, y: infoY),
            font: Self.magnifierHexFont, color: CGColor(gray: 1, alpha: 1), in: ctx
        )

        // Mini [C] keycap pill on the right of HEX
        let capRect = ChromeMagnifier.keycap(in: cardRect)
        let capPath = CGPath(roundedRect: capRect, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
        ctx.addPath(capPath)
        let fill = magnifier.copied
            ? RGBAColor(hex: 0x244938).cgColor : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12)
        ctx.setFillColor(fill)
        ctx.fillPath()
        ctx.addPath(capPath)
        let stroke = magnifier.copied
            ? RGBAColor(hex: 0x579875).cgColor : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22)
        ctx.setStrokeColor(stroke)
        ctx.setLineWidth(0.6)
        ctx.strokePath()
        if magnifier.copied, let mark = Self.colorCopyCheckmark {
            let markRect = CGRect(x: capRect.midX - mark.size.width / 2, y: capRect.midY - mark.size.height / 2,
                                  width: mark.size.width, height: mark.size.height)
            mark.draw(in: markRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        } else {
            drawMagnifierLabel(
                "C", at: CGPoint(x: capRect.minX + 5.5, y: capRect.minY + 1.5),
                font: Self.magnifierKeycapFont, color: CGColor(gray: 0.88, alpha: 1), in: ctx
            )
        }

        drawMagnifierLabel(
            magnifier.label, at: CGPoint(x: gx0, y: infoY + 19.5),
            font: Self.magnifierPositionFont, color: CGColor(gray: 0.74, alpha: 1), in: ctx
        )
        ctx.restoreGState()

    }

    /// The magnifier only shows fixed-format labels, so it can draw glyphs without a typesetter.
    private func drawMagnifierLabel(
        _ text: String, at point: CGPoint, font: MagnifierFont, color: CGColor, in ctx: CGContext
    ) {
        let characters = text.utf16
        guard !characters.isEmpty else { return }
        var glyphs: [CGGlyph] = []
        var positions: [CGPoint] = []
        glyphs.reserveCapacity(characters.count)
        positions.reserveCapacity(characters.count)
        var x: CGFloat = 0
        for character in characters {
            guard let metric = font.metrics[character] else { break }
            glyphs.append(metric.glyph)
            positions.append(CGPoint(x: x, y: 0))
            x += metric.advance
        }
        if glyphs.count != characters.count {
            glyphs = [CGGlyph](repeating: 0, count: characters.count)
            guard CTFontGetGlyphsForCharacters(font.font, Array(characters), &glyphs, characters.count) else { return }
            var advances = [CGSize](repeating: .zero, count: glyphs.count)
            CTFontGetAdvancesForGlyphs(font.font, .horizontal, glyphs, &advances, glyphs.count)
            x = 0
            positions = advances.map { advance in
                defer { x += advance.width }
                return CGPoint(x: x, y: 0)
            }
        }

        let previousTextMatrix = ctx.textMatrix
        let previousTextPosition = ctx.textPosition
        ctx.saveGState()
        defer {
            ctx.restoreGState()
            ctx.textMatrix = previousTextMatrix
            ctx.textPosition = previousTextPosition
        }
        ctx.translateBy(x: point.x, y: point.y + font.ascent)
        ctx.scaleBy(x: 1, y: -1) // The overlay view is flipped.
        ctx.textMatrix = .identity
        ctx.textPosition = .zero
        ctx.setTextDrawingMode(.fill)
        ctx.setFillColor(color)
        CTFontDrawGlyphs(font.font, glyphs, positions, glyphs.count, ctx)
    }

    private func drawSymbol(_ name: String, in rect: CGRect, pointSize: CGFloat, color: NSColor) {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        guard let baseImg = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else {
            return
        }
        let img = (baseImg.copy() as? NSImage) ?? baseImg
        img.isTemplate = false
        let imgSize = img.size
        let drawRect = CGRect(
            x: rect.midX - imgSize.width * 0.5,
            y: rect.midY - imgSize.height * 0.5,
            width: imgSize.width,
            height: imgSize.height
        )
        // Tint symbol cleanly
        let tinted = NSImage(size: imgSize, flipped: false) { r in
            baseImg.draw(in: r)
            color.set()
            r.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: drawRect)
    }

}

private extension AnnotationKind {
    var toolbarTool: AnnotationTool {
        switch self {
        case .rect: return .rect
        case .ellipse: return .ellipse
        case .line: return .line
        case .arrow: return .arrow
        case .freehand: return .freehand
        case .blur: return .blur
        case .text: return .text
        case .number: return .number
        case .glow: return .glow
        case .highlight: return .highlight
        }
    }
}

enum CanvasPlane: String {
    case backing, mask, committed, active, chrome
}

private struct CanvasDamage {
    var reproject = false
    var backing = false
    var mask = false
    var committed = CGRect.null
    var active = CGRect.null
    var chrome = CGRect.null
}

// Manual sublayers under an NSView have no AppKit CALayerDelegate, so deferred
// display() during AppKit's outer implicit CATransaction would otherwise attach
// 0.25s CoreAnimation actions (stretching resized backing stores on `contents`).
private class OverlayLayer: CALayer {
    override func action(forKey event: String) -> (any CAAction)? { nil }
}

private final class OverlayShapeLayer: CAShapeLayer {
    override func action(forKey event: String) -> (any CAAction)? { nil }
}

private final class OverlayPaintLayer: OverlayLayer {
    var paint: ((CGContext, CGRect) -> Void)?

    override func draw(in ctx: CGContext) {
        let dirty = ctx.boundingBoxOfClipPath.intersection(bounds)
        guard !dirty.isEmpty else { return }
        ctx.clear(dirty)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        defer { NSGraphicsContext.restoreGraphicsState() }
        paint?(ctx, dirty)
    }
}

private struct OverlayMask: Equatable {
    enum Mode { case selection, snap, picker }
    let rect: CGRect
    let mode: Mode

    private var isPicker: Bool { mode == .picker }
    private var isSelection: Bool { mode == .selection }

    func shapes(in bounds: CGRect, grid: OverlayPixelGrid) -> (dim: CGPath, rim: CGPath?, tint: CGColor, highlight: CGColor) {
        let radius: CGFloat = isPicker ? 10 : 0
        func path(_ rect: CGRect) -> CGPath {
            CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        let dim = CGMutablePath()
        dim.addRect(bounds)
        dim.addPath(path(rect))
        let rim = isSelection ? nil : path(grid.snap(rect, lineWidth: isPicker ? 2 : 1.5))
        let tint = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: isSelection ? 0.45 : isPicker ? 0.36 : 0.26)
        let highlight = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: isPicker ? 0.04 : 0.02)
        return (dim, rim, tint, highlight)
    }

    private static let outerColor = CGColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 0.55)
    private static let innerColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96)
    private var outerWidth: CGFloat { isPicker ? 3 : 2.5 }
    private var innerWidth: CGFloat { isPicker ? 1.6 : 1.2 }

    func update(dim: CAShapeLayer, outer: CAShapeLayer, inner: CAShapeLayer, grid: OverlayPixelGrid) {
        let shape = shapes(in: dim.bounds, grid: grid)
        dim.path = shape.dim
        dim.fillColor = shape.tint
        outer.path = shape.rim
        outer.fillColor = shape.highlight
        outer.strokeColor = Self.outerColor
        outer.lineWidth = outerWidth
        inner.path = shape.rim
        inner.fillColor = nil
        inner.strokeColor = Self.innerColor
        inner.lineWidth = innerWidth
    }

    func draw(in ctx: CGContext, bounds: CGRect, grid: OverlayPixelGrid) {
        let shape = shapes(in: bounds, grid: grid)
        ctx.saveGState()
        ctx.addPath(shape.dim)
        ctx.clip(using: .evenOdd)
        ctx.fill(bounds, color: shape.tint)
        ctx.restoreGState()
        guard let rim = shape.rim else { return }
        ctx.saveGState()
        ctx.fill(rim, color: shape.highlight)
        for (color, width) in [(Self.outerColor, outerWidth), (Self.innerColor, innerWidth)] {
            ctx.addPath(rim)
            ctx.setStrokeColor(color)
            ctx.setLineWidth(width)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }
}

@MainActor
private final class LayeredOverlaySurface {
    let root = OverlayLayer()
    let underpaint = OverlayLayer()
    let backing = OverlayLayer()
    let foreground = OverlayPaintLayer()
    let dim = OverlayShapeLayer()
    let outerRim = OverlayShapeLayer()
    let innerRim = OverlayShapeLayer()
    let committed = OverlayPaintLayer()
    let active = OverlayPaintLayer()
    let chrome = OverlayPaintLayer()
    private let windowedFootprint = OverlayShapeLayer()
    private let underpaintMask = OverlayShapeLayer()
    private let committedMask = OverlayShapeLayer()
    private var footprintRects: [CGRect] = []

    init() {
        // OverlayCanvasView isFlipped == true, so AppKit's host layer already sets
        // isGeometryFlipped = true; keeping sublayers unflipped lets every layer
        // inherit one consistent top-down coordinate space without XOR-inverting.
        root.masksToBounds = true
        backing.addSublayer(foreground)
        dim.fillRule = .evenOdd
        dim.addSublayer(outerRim)
        dim.addSublayer(innerRim)
        underpaint.addSublayer(backing)
        underpaint.addSublayer(dim)
        for layer in [underpaint, committed, active, chrome] { root.addSublayer(layer) }
    }

    func project(to bounds: CGRect, scale: CGFloat) {
        root.frame = bounds
        root.bounds = bounds
        for layer in [underpaint, backing, foreground, dim, outerRim, innerRim,
                      active, chrome, underpaintMask, windowedFootprint] {
            layer.frame = bounds
            layer.bounds = bounds
            layer.contentsScale = scale
        }
        committed.contentsScale = scale
        committedMask.contentsScale = scale
    }

    func setCommittedFootprint(_ footprint: CGRect) -> Bool {
        let frame = footprint.isEmpty ? CGRect.zero : footprint
        guard committed.bounds != frame else { return false }
        committed.frame = frame
        committed.bounds = frame
        committed.isHidden = frame.isEmpty
        committed.contents = nil
        committedMask.frame = frame
        committedMask.bounds = frame
        return true
    }

    func setMask(_ mask: OverlayMask?, grid: OverlayPixelGrid) {
        dim.isHidden = mask == nil
        mask?.update(dim: dim, outer: outerRim, inner: innerRim, grid: grid)
    }

    func restrictWindowedFootprint(to rects: [CGRect]) {
        guard rects != footprintRects else { return }
        footprintRects = rects
        // Native layer backing stores cover their entire bounds. Give the
        // WindowServer the actual visible footprint of the transparent panel.
        let path = CGMutablePath()
        path.addRects(rects)
        windowedFootprint.path = path
        root.mask = windowedFootprint
    }

    func replacePatches(committed committedPatch: CGRect, active activePatch: CGRect) {
        func mask(_ layer: CALayer, with shape: CAShapeLayer, removing holes: [CGRect]) {
            let cuts = holes.filter { !$0.isEmpty }
            guard !cuts.isEmpty else { layer.mask = nil; return }
            shape.path = cuts.reduce(CGPath(rect: layer.bounds, transform: nil)) { path, cut in
                path.subtracting(CGPath(rect: cut, transform: nil), using: .winding)
            }
            layer.mask = shape
        }
        mask(underpaint, with: underpaintMask, removing: [committedPatch, activePatch])
        mask(committed, with: committedMask, removing: [activePatch])
    }

    func invalidate(_ damage: CanvasDamage) {
        for (layer, rect) in [(committed, damage.committed), (active, damage.active), (chrome, damage.chrome)] {
            let visible = rect.intersection(layer.bounds)
            if !visible.isEmpty { layer.setNeedsDisplay(visible) }
        }
    }

    func displayPendingLayers() {
        for layer in [foreground, committed, active, chrome] { layer.displayIfNeeded() }
    }
}

// AppKit's bitmap cache does not replay a CAShapeLayer reliably. Replay the
// same scene into its requested bitmap without forcing this window to redraw.
@MainActor
private final class OverlaySnapshotView: NSView {
    var paint: ((CGContext, CGRect) -> Void)?
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        paint?(ctx, dirtyRect)
    }
}

@MainActor
final class OverlayCanvasView: NSView, NSTextFieldDelegate {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    // The root has no raster contents. Its children own the screen draw pass.
    override func updateLayer() {}

    weak var ownerController: OverlayScreenController?
    weak var coordinator: CaptureSessionCoordinator?
    private let presentation: OverlayPresentation
    private var isWindowedPinAnnotation: Bool { presentation.windowedToolbarScale != nil }

    fileprivate var screen: NSScreen
    private let frameInGlobalAppKit: CGRect
    private var source: OverlayCanvasSource {
        didSet { resetWindowHits() }
    }
    private var foregroundImage: AnnotationImage? { didSet { coordinator?.clearPreview() } }

    private var screenSnapshot: CapturedScreenSnapshot? {
        if case .screen(let snapshot, _) = source { return snapshot }
        return nil
    }

    private var annotationImage: AnnotationImage? {
        if case .fixedImage(let image, _) = source { return image }
        return foregroundImage
    }

    private var documentProjection: AnnotationProjection { annotationImage?.pinProjection ?? .identity }
    var documentSelection: ASRect? { selection.map(documentProjection.documentRect) }

    private var canvasBackingScale: Double {
        switch source {
        case .released: return 1
        case .screen(let snapshot, _): return snapshot.backingScale
        case .fixedImage(let image, _): return image.outputScale
        }
    }

    private var windowCandidates: [WindowSnapCandidate] {
        coordinator?.didScanWindows?()
        return screenSnapshot?.windowsLocalTopDown ?? []
    }
    private var drawableSelection: ASRect? {
        guard let rect = selection, rect.width.isFinite, rect.height.isFinite else { return nil }
        if annotationImage != nil { return rect.width > 0 && rect.height > 0 ? rect : nil }
        return rect.width >= 1 && rect.height >= 1 ? rect : nil
    }

    private(set) var selection: ASRect? {
        didSet {
            if oldValue != selection {
                coordinator?.invalidateSelection()
                if (oldValue == nil) != (selection == nil) { resetWindowHits() }
                if selection == nil { coordinator?.clearPreview() }
            }
        }
    }
    private var windowPickerBeforeSelection = false
    private var selectionLocked: Bool
    fileprivate private(set) var windowPickerMode: Bool {
        didSet {
            guard windowPickerMode != oldValue else { return }
            resetWindowHits()
            repaint()
        }
    }

    private enum HitMode: Equatable { case disabled, first(allowMaximized: Bool), picker }
    private struct HitKey: Equatable {
        let point: ASPoint
        let mode: HitMode
        let bounds: CGRect
    }
    private var hitKey: HitKey?
    private var windowHits: [WindowSnapCandidate] = []
    private var windowDepthIndex = 0
    private var effectiveDepth: Int { effectiveDepth(in: windowHits) }

    private func effectiveDepth(in hits: [WindowSnapCandidate]) -> Int {
        guard !hits.isEmpty else { return 0 }
        return (windowDepthIndex % hits.count + hits.count) % hits.count
    }
    private var resolvedWindowCandidate: WindowSnapCandidate? {
        windowHits.isEmpty ? nil : windowHits[effectiveDepth]
    }
    private var hoveredWindowCandidate: WindowSnapCandidate? {
        hasPointerHover ? resolvedWindowCandidate : nil
    }
    var windowLayerLabel: String {
        hasPointerHover && windowHits.count > 1 ? "\(effectiveDepth + 1)/\(windowHits.count) " : ""
    }
    private var clickCandidate: WindowSnapCandidate?
    private var clickVersion: UInt64?
    var isCapturingIsolatedWindow: Bool { coordinator?.isCapturing(on: self) == true }
    private var cursorPoint: ASPoint = ASPoint(200, 200)
    fileprivate private(set) var hasPointerHover = false
    fileprivate var showsColorCopyConfirmation = false {
        didSet { if showsColorCopyConfirmation != oldValue { repaint() } }
    }

    private let document: AnnotationDocument
    var documentObjects: [AnnotationObject] { document.objects }
    var selectedAnnotationObject: AnnotationObject? { document.selectedObject }
    var documentRevision: UInt64 { document.revision }
    private var entryState: PinAnnotationEntry?
    private var firstBlurFrame: CGImage?
    private var activeTool: AnnotationTool? = nil
    private var activeColorIndex: Int
    private var fillEnabled: Bool = false
    private var wheelDefaults: [WheelParameter: Double]
    private var currentLineWidth: Double { wheelDefaults[.line]! }
    private var currentBlurRadius: Double { wheelDefaults[.blur]! }
    private var currentFontSize: Double { wheelDefaults[.type]! }
    private var currentNumberFontSize: Double { wheelDefaults[.number]! }
    private var currentFontFamily: String
    private var textBold: Bool = false
    private var textItalic: Bool = false

    // Interaction state machine
    private struct SelectionStart {
        let point: ASPoint
        let selection: ASRect?
        let windowPickerMode: Bool
    }

    private enum DragOperation {
        case none
        case creatingSelection(SelectionStart, moved: Bool)
        case movingSelection(startMouse: ASPoint, initialRect: ASRect)
        case resizingSelection(handle: ResizeHandle, initialRect: ASRect)
        case drawingNewAnnotation(origin: ASPoint, draftObjectID: UUID?, hitCandidateID: UUID?)
        case movingObject(id: UUID, lastPoint: ASPoint)
        case resizingObject(id: UUID, handle: ResizeHandle, initialBox: ASRect, initialObject: AnnotationObject)
        case adjustingCornerRadius(id: UUID, box: ASRect)
        case draggingEndpoint(EndpointHandle, initial: AnnotationObject)
        case adjustingCurveControl(id: UUID, controlIndex: Int)
        case adjustingColorSV(swatchIndex: Int)
        case adjustingColorHue(swatchIndex: Int)
        case pressingToolbarItem(id: String)
    }

    private var dragOp: DragOperation = .none
    private var spacePressed: Bool { coordinator?.spacePressed == true }

    private var toolbarBounds: CGRect {
        guard isWindowedPinAnnotation else { return bounds }
        guard let window else { return bounds }
        let local = bounds.intersection(convert(window.convertFromScreen(screen.visibleFrame), from: nil))
        return local.isEmpty ? bounds : local
    }

    // Hover & press state + tooltip (EDT-10: 400ms delay)
    private var hoveredItemID: String?
    private var pressedItemID: String?
    private var hoveredResizeHandle: ResizeHandle?
    private var activeTooltip: ChromeLabel?
    private var tooltipTask: Task<Void, Never>?

    fileprivate var hasOpenColorPicker: Bool { colorPicker != nil }
    private var colorPicker: ChromeColorPicker?

    private struct TextEdit {
        let editor: InlineAnnotationTextEditor
        let object: AnnotationObject
        let isNew: Bool
    }
    private var textEdit: TextEdit?

    private var activeNumberField: NSTextField?
    private var editingNumberObjectID: UUID?
    fileprivate var hasInlineEditor: Bool { textEdit != nil || activeNumberField != nil }

    // Double-Esc cancel guard (ADR 0027)
    private var isProvisional = false
    fileprivate var hasCommittedSelection: Bool { selection != nil && !isProvisional }
    fileprivate var editRevision: UInt64 { document.revision }
    fileprivate var hasDraft: Bool { !document.isEmpty || hasInlineEditor || document.canUndo || document.canRedo }
    fileprivate var retentionMessage: String {
        hasInlineEditor || !document.isEmpty
            ? L10n.tr("已保留标注，按 Esc 可退出", "Annotations kept. Press Esc to exit")
            : L10n.tr("已保留编辑历史，按 Esc 可退出", "Edit history kept. Press Esc to exit")
    }
    fileprivate var requiresDiscardConfirmation: Bool {
        guard let entryState else { return hasDraft }
        return document.objects != entryState.document.objects || hasInlineEditor
    }
    fileprivate var protectsSource: Bool { selectionLocked || hasDraft }

    // Cached full-screen Gaussian-approximated backdrop for 120Hz Liquid Glass translucency.
    // Each overlay view owns its own serial queue so multi-display F1 prebuilds run in parallel
    // without head-of-line blocking across screens or cancelled sessions.
    private let backdropQueue = DispatchQueue(label: "io.zzusec.isnip.backdrop-blur", qos: .userInitiated)
    private final class BackdropPrebuildBox: @unchecked Sendable {
        private let lock = NSLock()
        private var image: CGImage?
        private var cancelled = false
        func set(_ image: CGImage?) { lock.withLock { self.image = image } }
        func get() -> CGImage? { lock.withLock { image } }
        func cancel() { lock.withLock { cancelled = true } }
        var isCancelled: Bool { lock.withLock { cancelled } }
    }
    private var blurredBackdropCGImage: CGImage?
    private var backdropGeneration: UInt64 = 0
    private var pendingBackdropWork: DispatchWorkItem?
    private var pendingBackdropBox: BackdropPrebuildBox?

    var hasPreparedBackdrop: Bool { blurredBackdropCGImage != nil }

    private nonisolated static func buildBlurredBackdrop(from sourceImage: CGImage, isCancelled: () -> Bool = { false }) -> CGImage? {
        guard !isCancelled() else { return nil }
        let srcW = sourceImage.width
        let srcH = sourceImage.height
        let dsW = max(64, srcW / 4)
        let dsH = max(64, srcH / 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var buf = [UInt8](repeating: 0, count: dsW * dsH * 4)
        let drew = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: dsW,
                      height: dsH,
                      bitsPerComponent: 8,
                      bytesPerRow: dsW * 4,
                      space: cs,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .medium
            ctx.draw(sourceImage, in: CGRect(x: 0, y: 0, width: dsW, height: dsH))
            return true
        }
        guard drew, !isCancelled() else { return nil }
        let downsampled = PixelBufferRGBA(width: dsW, height: dsH, rgba: buf)
        return BoxBlurEngine.blurAccelerated(downsampled, radius: 10).makeCGImage()
    }

    private func cancelBackdropPrebuild() {
        backdropGeneration &+= 1
        pendingBackdropBox?.cancel()
        pendingBackdropWork?.cancel()
        pendingBackdropWork = nil
        pendingBackdropBox = nil
        blurredBackdropCGImage = nil
    }

    private func scheduleBackdropPrebuild(for sourceImage: CGImage) {
        cancelBackdropPrebuild()
        let generation = backdropGeneration
        let box = BackdropPrebuildBox()
        let item = DispatchWorkItem(qos: .userInitiated) { [weak self] in
            let image = autoreleasepool {
                Self.buildBlurredBackdrop(from: sourceImage) { box.isCancelled }
            }
            box.set(image)
            guard !box.isCancelled else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.backdropGeneration == generation else { return }
                self.blurredBackdropCGImage = image
                self.pendingBackdropWork = nil
                self.pendingBackdropBox = nil
            }
        }
        pendingBackdropWork = item
        pendingBackdropBox = box
        backdropQueue.async(execute: item)
    }

    func backdrop() -> CGImage? {
        if let blurredBackdropCGImage { return blurredBackdropCGImage }
        guard let snapshot = screenSnapshot else { return nil }
        if let work = pendingBackdropWork, let box = pendingBackdropBox {
            // DispatchWorkItem inherits QoS from the main thread while waiting for any
            // remaining milliseconds, avoiding duplicate blur work and priority inversion.
            work.wait()
            let image = box.get() ?? Self.buildBlurredBackdrop(from: snapshot.cgImage)
            blurredBackdropCGImage = image
            pendingBackdropWork = nil
            pendingBackdropBox = nil
            return image
        }
        let image = Self.buildBlurredBackdrop(from: snapshot.cgImage)
        blurredBackdropCGImage = image
        return image
    }

    fileprivate init(
        screen: NSScreen,
        frameInGlobalAppKit: CGRect,
        source: OverlayCanvasSource,
        coordinator: CaptureSessionCoordinator,
        entryState: PinAnnotationEntry?
    ) {
        self.screen = screen
        self.frameInGlobalAppKit = frameInGlobalAppKit
        self.source = source
        self.coordinator = coordinator
        self.presentation = coordinator.presentation
        self.entryState = entryState
        self.document = AnnotationDocument(snapshot: entryState?.document ?? .init())
        if entryState?.document.objects.contains(where: { if case .blur = $0.kind { return true }; return false }) == true {
            firstBlurFrame = coordinator.pinBeingAnnotated?.cgImage
        }
        let cfg = coordinator.config
        self.activeColorIndex = cfg.toolbar.settleColorIndex(cfg.activeColorIndex)
        self.fillEnabled = cfg.defaultFillEnabled
        self.wheelDefaults = Dictionary(uniqueKeysWithValues: WheelParameter.allCases.map { ($0, cfg[keyPath: $0.preference]) })
        self.currentFontFamily = cfg.defaultFontFamily
        self.textBold = cfg.defaultFontBold
        self.textItalic = cfg.defaultFontItalic
        let initialSelection: ASRect?
        switch source {
        case .released: initialSelection = nil
        case .screen(_, let lockedSelection): initialSelection = lockedSelection
        case .fixedImage(_, let displayRect): initialSelection = displayRect
        }
        self.selection = initialSelection
        self.selectionLocked = initialSelection != nil
        self.windowPickerMode = initialSelection == nil && coordinator.isDirectWindowCapture

        let globalMouse = coordinator.pointerLocation()
        let sf = frameInGlobalAppKit
        let localMouse = CGPoint(x: globalMouse.x - sf.minX, y: sf.maxY - globalMouse.y)
        let initX = max(0, min(Double(sf.width), Double(localMouse.x)))
        let initY = max(0, min(Double(sf.height), Double(localMouse.y)))
        let initPt = ASPoint(initX, initY)
        self.cursorPoint = initPt
        super.init(frame: NSRect(origin: .zero, size: frameInGlobalAppKit.size))
        if case .screen(let snapshot, _) = source {
            scheduleBackdropPrebuild(for: snapshot.cgImage)
        }
        document.onRevisionChange = { [weak self] in
            guard let self else { return }
            self.coordinator?.draftInputChanged(on: self)
        }
        hasPointerHover = bounds.contains(localMouse)
        if hasPointerHover { updateWindowHits(at: initPt) }

        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.cursorUpdate, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    required init?(coder: NSCoder) { nil }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        if oldSize != bounds.size { refreshPointerLayout() }
    }

    override func setBoundsOrigin(_ newOrigin: NSPoint) {
        let previous = bounds.origin
        super.setBoundsOrigin(newOrigin)
        if previous != bounds.origin { refreshPointerLayout() }
    }

    private func refreshPointerLayout() {
        guard ownerController != nil else { return }
        resetWindowHits()
        repaint()
        coordinator?.refreshCursor(from: self)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        isWindowedPinAnnotation || super.acceptsFirstMouse(for: event)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if let textEdit, hit === textEdit.editor.textView {
            let local = convert(point, from: superview)
            if chromeLayout.hitItem(at: local) != nil || chromeLayout.frame(.picker).contains(local) { return self }
        }
        return hit
    }

    fileprivate func ownsCursor(at point: ASPoint) -> Bool {
        let location = point.cgPoint
        if isWindowedPinAnnotation, selection?.contains(point) != true,
           !chromeLayout.ownsPointer(at: location) {
            // The margin around the pin image and its controls is transparent
            // and lets mouse input pass through to whatever is underneath.
            return false
        }
        // Use the same hit routing as mouse input, including toolbar buttons
        // that overlap the inline text view. The shared field editor can also
        // be installed outside the number field's own view hierarchy.
        guard hitTest(convert(location, to: superview)) === self else { return false }
        if let editor = activeNumberField?.currentEditor(),
           editor.visibleRect.contains(editor.convert(location, from: self)) { return false }
        return true
    }

    fileprivate func endDrag() {
        if isProvisional {
            selection = nil
            isProvisional = false
        }
        clickCandidate = nil
        document.endGesture()
        dragOp = .none
        pressedItemID = nil
        repaint()
    }

    fileprivate func releaseResources() {
        surface.root.removeFromSuperlayer()
        surface.backing.contents = nil
        displayedBacking = nil
        cancelInlineEditors()
        endDrag()
        clearTransientHover()
        foregroundImage = nil
        source = .released
        entryState = nil
        firstBlurFrame = nil
        document.clearAll()
        cancelBackdropPrebuild()
        loupeCache.clearGlass()
        coordinator = nil
    }

    fileprivate func clearForReselection() {
        clearTransientHover()
        selectionLocked = false
        windowPickerMode = windowPickerBeforeSelection
        resetSelectionState()
    }

    func resetSelectionState() {
        coordinator?.invalidateSelection()
        guard !selectionLocked else { return }
        commitInlineEditorsIfNeeded()
        foregroundImage = nil
        selection = nil
        activeTool = nil
        pressedItemID = nil
        hoveredResizeHandle = nil
        document.clearAll()
        colorPicker = nil
        repaint()
    }

    func renderStandaloneAnnotatedOutputSample() -> CGImage? {
        guard let sel = selection else { return nil }
        document.clearAll()
        document.add(
            AnnotationObject(
                style: AnnotationStyle(color: RGBAColor(r: 255, g: 0, b: 0), lineWidth: 2.0),
                kind: .rect(
                    a: documentProjection.documentPoint(ASPoint(sel.minX + 8, sel.minY + 8)),
                    b: documentProjection.documentPoint(ASPoint(min(sel.maxX - 8, sel.minX + 68), min(sel.maxY - 8, sel.minY + 48))),
                    cornerRadius: 4,
                    filled: false
                )
            ),
            select: false
        )
        return bakeCurrentSelectionOutput()
    }

    func toolbarItemRect(id: String) -> CGRect? {
        chromeLayout.itemRect(id: id)
    }

    func renderIsolatedWindowVerificationSample(windowImage: CGImage, rect: ASRect, includeShadow: Bool) -> CGImage? {
        let pxScale = Double(windowImage.width) / max(1.0, rect.width)
        foregroundImage = AnnotationImage(
            pixels: ImagePixelSource(windowImage),
            pixelsPerPoint: CGSize(width: pxScale, height: pxScale),
            outputScale: pxScale,
            window: (ownerName: "SampleApp", includeShadow: includeShadow)
        )
        selection = rect
        selectionLocked = true
        document.clearAll()
        document.add(
            AnnotationObject(
                style: AnnotationStyle(color: RGBAColor(r: 255, g: 0, b: 0), lineWidth: 2.0),
                kind: .rect(
                    a: ASPoint(rect.minX + 12, rect.minY + 12),
                    b: ASPoint(min(rect.maxX - 12, rect.minX + 92), min(rect.maxY - 12, rect.minY + 52)),
                    cornerRadius: 4,
                    filled: false
                )
            ),
            select: false
        )
        let out = bakeCurrentSelectionOutput()
        foregroundImage = nil
        selection = nil
        selectionLocked = false
        document.clearAll()
        return out
    }

    func renderVerificationSample(selection sampleSelection: ASRect?) -> ToolbarVerificationSample? {
        guard let sel = sampleSelection ?? selection else { return nil }
        self.selection = sel
        self.colorPicker = nil
        self.repaint()
        let layout = chromeLayout
        return ToolbarVerificationSample(buttons: layout.toolbarItems.map { ($0.id, $0.rect) },
                                         hasSecondaryBar: layout.frame(.style) != .zero)
    }

    func chromeFrame(_ kind: ChromeCard.Kind) -> CGRect {
        chromeLayout.frame(kind)
    }

    private var currentSwatchColor: RGBAColor {
        guard let cfg = coordinator?.config else { return ColorPalette.defaultSwatches[1] }
        let idx = max(0, min(cfg.swatchColors.count - 1, activeColorIndex))
        return cfg.swatchColors[idx]
    }

    private var isDarkTheme: Bool {
        guard let theme = coordinator?.config.theme else { return true }
        switch theme {
        case .dark: return true
        case .light: return false
        case .follow:
            let name = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
            return name == .darkAqua
        }
    }

    private var grid: OverlayPixelGrid { OverlayPixelGrid(scale: canvasBackingScale) }

    private var chromeLayout: OverlayChromeLayout {
        let state = chromeState
        if let (previous, layout) = chromeCache, previous == state { return layout }
        let layout = OverlayChromeEngine.layout(state)
        chromeCache = (state, layout)
        return layout
    }

    private var chromeState: OverlayChromeState {
        var state = OverlayChromeState(bounds: bounds, toolbarArea: toolbarBounds, config: coordinator?.config,
                                       backingScale: canvasBackingScale, windowedToolbarScale: presentation.windowedToolbarScale,
                                       dark: isDarkTheme)
        let snapshot = screenSnapshot
        let resizing: Bool
        let creating: Bool
        let moved: Bool
        if case .creatingSelection(_, let wasMoved) = dragOp { creating = true; moved = wasMoved }
        else { creating = false; moved = false }
        if case .resizingSelection = dragOp { resizing = true } else { resizing = false }

        if let sel = drawableSelection {
            if let image = annotationImage {
                if !isWindowedPinAnnotation {
                    let shadow = image.window?.includeShadow == false ? L10n.tr(" · 无阴影", " · No Shadow") : ""
                    let prefix = (image.window?.ownerName).flatMap { $0.isEmpty ? nil : "\($0) · " } ?? ""
                    state.dimension = ChromeLabel(text: "\(prefix)\(image.cgImage.width) × \(image.cgImage.height)\(shadow)",
                                                  anchor: sel.cgRect)
                }
            } else if let snapshot {
                state.dimension = ChromeLabel(text: selectionDimensions(sel, scale: snapshot.backingScale), anchor: sel.cgRect)
            }
            if !creating && !resizing {
                state.selection = sel
                state.picker = colorPicker
                state.tooltip = activeTooltip
            }
        } else if let snapshot {
            if let cand = highlightedWindow {
                let size = windowPickerMode ? cand.unclippedRect : cand.rect
                let w = Int((size.width * snapshot.backingScale).rounded())
                let h = Int((size.height * snapshot.backingScale).rounded())
                let name = cand.ownerName.isEmpty ? "" : "\(cand.ownerName) · "
                let prefix = windowPickerMode ? windowLayerLabel + name : ""
                state.dimension = ChromeLabel(text: "\(prefix)\(w) × \(h)", anchor: cand.rect.cgRect)
            }
            if coordinator?.noticeCanvas !== self {
                if windowPickerMode {
                    state.banner = L10n.tr("点击窗口截图 · Space 切换框选", "Click a window to capture · Space for area")
                } else if coordinator?.isDirectOCRCapture == true {
                    state.banner = L10n.tr("框选或点击窗口识字", "Select an area or click a window for OCR")
                } else if coordinator?.isDirectLongshotCapture == true {
                    state.banner = L10n.tr("框选区域或点击窗口长截图", "Select an area or click a window for Longshot")
                }
            }
        }

        if let snapshot, drawableSelection != nil ? (creating || resizing) : (moved || hasPointerHover && !windowPickerMode) {
            let (x, y) = magnifierPixel(at: cursorPoint, in: snapshot)
            let label = selection.flatMap { sel in
                sel.width >= 2 && sel.height >= 2 ? selectionDimensions(sel, scale: snapshot.backingScale) + " px" : nil
            } ?? "(\(x), \(y))"
            state.magnifier = ChromeMagnifier(point: cursorPoint, pixelX: x, pixelY: y, label: label,
                                              copied: showsColorCopyConfirmation)
        }

        if state.selection != nil {
            let selected = document.selectedObject
            let typography = currentEffectiveTextAttributes
            state.activeTool = activeTool
            state.selectedTool = selected?.kind.toolbarTool
            state.selectedWidth = selected?.style.lineWidth ?? currentLineWidth
            if case .blur(_, _, let radius, _) = selected?.kind { state.selectedBlur = radius }
            else { state.selectedBlur = currentBlurRadius }
            switch selected?.kind {
            case .rect(_, _, _, let filled), .ellipse(_, _, let filled): state.selectedFill = filled
            default: state.selectedFill = fillEnabled
            }
            state.swatchIndex = activeColorIndex
            state.fontFamily = typography.family
            state.fontSize = typography.size
            state.bold = typography.bold
            state.italic = typography.italic
            state.canUndo = document.canUndo
            state.pinEditor = coordinator?.isPinAnnotation == true
            state.selectionLocked = selectionLocked
            state.hoveredID = hoveredItemID
            state.pressedID = pressedItemID
        }
        return state
    }

    private var highlightedWindow: WindowSnapCandidate? {
        windowPickerMode || coordinator?.config.windowSnap == true ? hoveredWindowCandidate : nil
    }

    private func selectionDimensions(_ rect: ASRect, scale: Double) -> String {
        "\(max(1, Int((rect.width * scale).rounded()))) × \(max(1, Int((rect.height * scale).rounded())))"
    }

    private let surface = LayeredOverlaySurface()
    private let loupeCache = LoupeMaterialCache()
    private var displayedMask: OverlayMask?
    private var displayedBacking: BackingState?
    private var displayedChrome: OverlayChromeLayout?
    private var displayedSelection: ASRect?
    private var chromeCache: (OverlayChromeState, OverlayChromeLayout)?
    var observeLayerDraw: ((CanvasPlane, CGRect) -> Void)?

    private struct BackingState: Equatable {
        let desktop: CGImage?
        let image: CGImage?
        let projection: ASRect?
        let selection: ASRect?
        let shadow: Bool
    }

    private var layerScale: CGFloat {
        (window?.backingScaleFactor ?? screen.backingScaleFactor) * frame.width / max(1, bounds.width)
    }

    private var viewportTransform: CGAffineTransform {
        let scale = layerScale
        return CGAffineTransform(a: scale, b: 0, c: 0, d: -scale,
                                 tx: -bounds.minX * scale, ty: bounds.maxY * scale)
    }

    private var overlayMask: OverlayMask? {
        guard screenSnapshot != nil, annotationImage == nil else { return nil }
        if let sel = drawableSelection { return OverlayMask(rect: sel.cgRect, mode: .selection) }
        return highlightedWindow.map { OverlayMask(rect: $0.rect.cgRect, mode: windowPickerMode ? .picker : .snap) }
    }

    fileprivate func prepareForPresentation() {
        // A view used only for hit testing or export has no live backing to retain.
        if surface.root.superlayer == nil { bindSurface() }
        repaint()
    }

    private func bindSurface() {
        wantsLayer = true
        layer?.addSublayer(surface.root)
        surface.foreground.paint = { [weak self] ctx, _ in self?.drawForeground(in: ctx) }
        surface.committed.paint = { [weak self] ctx, dirty in
            guard let self else { return }
            observeLayerDraw?(.committed, dirty)
            drawCommitted(in: ctx, dirty: dirty)
        }
        surface.active.paint = { [weak self] ctx, dirty in
            guard let self else { return }
            observeLayerDraw?(.active, dirty)
            drawActive(in: ctx, dirty: dirty)
        }
        surface.chrome.paint = { [weak self] ctx, dirty in
            guard let self, let displayedChrome else { return }
            observeLayerDraw?(.chrome, dirty)
            drawChrome(displayedChrome, in: ctx, dirty: dirty, loupeCache: loupeCache)
        }
    }

    fileprivate func repaint() {
        guard surface.root.superlayer != nil else { return }
        let scale = layerScale
        let reproject = surface.root.bounds != bounds || surface.chrome.contentsScale != scale
        let mask = overlayMask
        let chrome = chromeLayout
        let currentSelection = drawableSelection
        // Resolve the retained first blur frame before publishing either layer,
        // so the base and the annotation layer never show different revisions.
        if firstBlurFrame != nil { resolveFirstBlurFrame() }
        let image = annotationImage
        let backing = BackingState(desktop: screenSnapshot?.cgImage, image: firstBlurFrame ?? image?.cgImage,
                                   projection: image == nil ? nil : image?.projectedRect ?? currentSelection,
                                   selection: image == nil ? nil : currentSelection, shadow: image?.window?.includeShadow == true)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        var damage = CanvasDamage(reproject: reproject, backing: displayedBacking != backing || reproject,
                                  mask: displayedMask != mask || reproject)
        if damage.reproject { surface.project(to: bounds, scale: scale) }
        if damage.backing {
            if displayedBacking?.desktop !== backing.desktop {
                surface.backing.contents = backing.desktop
                observeLayerDraw?(.backing, bounds)
            }
            displayedBacking = backing
            surface.foreground.isHidden = backing.image == nil
            if backing.image != nil {
                surface.foreground.setNeedsDisplay(bounds)
                observeLayerDraw?(.backing, bounds)
            }
        }
        if damage.mask {
            displayedMask = mask
            surface.setMask(mask, grid: grid)
            if mask != nil || !reproject { observeLayerDraw?(.mask, bounds) }
        }
        damage.chrome = reproject ? bounds : displayedChrome.map { chrome.dirtyRect(diffFrom: $0) } ?? bounds
        displayedChrome = chrome
        if isWindowedPinAnnotation {
            var footprint = chrome.cards.map { $0.dirtyFrame(windowed: true) }
            if let currentSelection { footprint.append(currentSelection.cgRect.insetBy(dx: -2, dy: -2)) }
            if let selected = displayedSelectedObject {
                footprint.append(AnnotationRenderer.gizmoBounds(for: selected, projection: documentProjection))
            }
            surface.restrictWindowedFootprint(to: footprint)
        }
        updateInk(in: currentSelection, replacingBacking: damage.backing, damage: &damage)
        surface.invalidate(damage)
    }

    func displayPendingCanvasLayers() { surface.displayPendingLayers() }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        repaint()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        repaint()
    }

    override func cacheDisplay(in rect: NSRect, to rep: NSBitmapImageRep) {
        repaint()
        displayPendingCanvasLayers()
        let snapshot = OverlaySnapshotView(frame: bounds)
        snapshot.bounds = bounds
        snapshot.appearance = effectiveAppearance
        snapshot.paint = { [self] ctx, dirty in
            drawSnapshot(in: ctx, dirty: dirty, shadows: .detachedBitmap)
            drawNativeEditors(in: ctx, dirty: dirty)
        }
        snapshot.cacheDisplay(in: rect, to: rep)
    }

    private func drawNativeEditors(in ctx: CGContext, dirty: CGRect) {
        // Capture the real text view/field editor over the same frozen scene,
        // including marked text, without re-rasterizing the scene in a second color space.
        for editor in subviews where !editor.isHidden {
            let visible = editor.frame.intersection(dirty)
            guard !visible.isEmpty else { continue }
            let local = editor.convert(visible, from: self)
            guard let bitmap = editor.bitmapImageRepForCachingDisplay(in: local) else { continue }
            editor.cacheDisplay(in: local, to: bitmap)
            guard let image = bitmap.cgImage else { continue }
            ctx.saveGState()
            ctx.translateBy(x: visible.minX, y: visible.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(image, in: CGRect(origin: .zero, size: visible.size))
            ctx.restoreGState()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        // AppKit's screen pass is entirely layer-backed. Offscreen callers can
        // also provide a bitmap context directly (e.g. at a different scale).
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        drawSnapshot(in: ctx, dirty: dirtyRect, shadows: .window)
    }

    private func drawSnapshot(in ctx: CGContext, dirty: CGRect, shadows: OverlayShadowSpace) {
        ctx.clear(dirty)
        drawCanvasBase(in: ctx, shadows: shadows)
        if let selection = drawableSelection {
            if firstBlurFrame == nil { drawAnnotations(selection: selection, in: ctx) }
            drawSelectionFrameAndHandles(in: ctx, selection: selection, shadows: shadows)
            drawSelectedAnnotationFrame(in: ctx, selection: selection, shadows: shadows)
        }
        drawChrome(chromeLayout, in: ctx, dirty: dirty, shadows: shadows)
    }

    private func drawChrome(_ layout: OverlayChromeLayout, in ctx: CGContext, dirty: CGRect,
                            shadows: OverlayShadowSpace = .window, loupeCache: LoupeMaterialCache? = nil) {
        let sample: ((Int, Int) -> RGBAColor?)?
        if let snapshot = screenSnapshot, let loupe = layout.magnifier, layout.frame(.magnifier).intersects(dirty) {
            sample = coordinator?.colorSample(snapshot.cgImage, x: loupe.pixelX, y: loupe.pixelY)
        } else {
            sample = nil
        }
        OverlayChromeEngine.draw(layout, in: ctx, dirtyRect: dirty, shadows: shadows, loupeCache: loupeCache,
                                 backdrop: backdrop, sample: { sample?($0, $1) })
    }

    private func drawDesktop(in ctx: CGContext) {
        guard let snapshot = screenSnapshot else { return }
        ctx.saveGState()
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(snapshot.cgImage, in: CGRect(origin: .zero, size: bounds.size))
        ctx.restoreGState()
    }

    private func drawForeground(in ctx: CGContext, shadows: OverlayShadowSpace = .window) {
        guard let sel = drawableSelection, let image = annotationImage else { return }
        if isWindowedPinAnnotation {
            // Transparent pixels within the pin still receive drawing gestures.
            ctx.fill(sel.cgRect, color: CGColor(gray: 0, alpha: 0.02))
        } else {
            let tint = screenSnapshot == nil
                ? CGColor(srgbRed: 0.12, green: 0.13, blue: 0.15, alpha: 1)
                : CGColor(srgbRed: 0.06, green: 0.07, blue: 0.09, alpha: 0.62)
            ctx.fill(bounds, color: tint)
        }
        ctx.saveGState()
        let projected = image.projectedRect ?? sel
        let rect = projected.cgRect
        if projected != sel { ctx.clip(to: sel.cgRect) }
        if image.window?.includeShadow == true {
            shadows.set(in: ctx, offset: 10, blur: 26,
                          color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.42))
        }
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high
        (firstBlurFrame ?? image.cgImage).drawVisibleRegion(
            in: ctx, projectedTo: CGRect(origin: .zero, size: rect.size),
            clippedTo: CGRect(x: sel.minX - rect.minX, y: rect.maxY - sel.maxY, width: sel.width, height: sel.height)
        )
        ctx.restoreGState()
    }

    private var visibleObjects: [AnnotationObject] {
        if let textEdit, !textEdit.isNew { return document.objects.filter { $0.id != textEdit.object.id } }
        return document.objects
    }

    var displayedSelectedObject: AnnotationObject? {
        guard textEdit == nil, let selected = document.selectedObject else { return nil }
        if case .drawingNewAnnotation = dragOp {
            switch activeTool {
            case .line, .arrow, .freehand, .number: return nil
            default: break
            }
        }
        return selected
    }

    private var activeObjectID: UUID? {
        switch dragOp {
        case .drawingNewAnnotation(_, let id, _):
            return id
        case .draggingEndpoint(_, let initial): return initial.id
        case .movingObject(let id, _), .resizingObject(let id, _, _, _),
             .adjustingCornerRadius(let id, _), .adjustingCurveControl(let id, _):
            return id
        default:
            return nil
        }
    }

    private var activeObject: AnnotationObject? {
        guard let activeObjectID else { return nil }
        return document.objects.first { $0.id == activeObjectID }
    }

    fileprivate var entryBlurIDs: Set<UUID> {
        Set((entryState?.document.objects ?? []).compactMap { $0.kind.toolbarTool == .blur ? $0.id : nil })
    }

    private var activeBlurID: UUID? {
        guard let activeObject, activeObject.kind.toolbarTool == .blur else { return nil }
        return activeObject.id
    }

    private struct InkStamp: Equatable {
        let id: UUID
        let bounds: CGRect
        let revision: UInt64
    }

    private var committedObjects: [AnnotationObject] = []
    private var activeInk: InkStamp?
    private var selectionGizmos: InkStamp?
    private var displayedHandle: ResizeHandle?
    private var displayedLock = false
    private var committedPatch = CGRect.null
    private var activePatch = CGRect.null

    private func inkBounds(_ object: AnnotationObject) -> CGRect {
        AnnotationRenderer.visualBounds(for: object, projection: documentProjection)
    }

    private func pixelAligned(_ rect: CGRect) -> CGRect {
        guard !rect.isEmpty else { return .null }
        let scale = CGAffineTransform(scaleX: layerScale, y: layerScale)
        return rect.applying(scale).integral.applying(scale.inverted()).intersection(bounds)
    }

    private func committedDamage(from old: [AnnotationObject], to new: [AnnotationObject], selection: CGRect) -> CGRect {
        guard old != new else { return .null }
        let oldGlows = old.contains { AnnotationRenderer.spotlightHole($0) != nil }
        let newGlows = new.contains { AnnotationRenderer.spotlightHole($0) != nil }
        if oldGlows != newGlows { return selection }
        let previous = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0) })
        let current = Dictionary(uniqueKeysWithValues: new.map { ($0.id, $0) })
        var dirty = CGRect.null
        for object in old where current[object.id] != object { dirty = dirty.union(inkBounds(object)) }
        for object in new where previous[object.id] != object { dirty = dirty.union(inkBounds(object)) }
        return dirty.intersection(selection)
    }

    private func updateInk(in selection: ASRect?, replacingBacking: Bool, damage: inout CanvasDamage) {
        let sel = selection?.cgRect ?? .null
        let oldSelection = displayedSelection?.cgRect ?? .null
        let drag = sel.isEmpty || firstBlurFrame != nil ? nil : activeObject
        let visible = sel.isEmpty || firstBlurFrame != nil ? [] : visibleObjects
        // Do not retain the live freehand stroke here: its storage must remain
        // unique between pointer samples, except for the real undo snapshot.
        let committed = drag.map { drag in visible.filter { $0.id != drag.id } } ?? visible
        let newCommittedPatch = pixelAligned(committed.reduce(CGRect.null) { rect, object in
            object.kind.toolbarTool == .highlight ? rect.union(inkBounds(object)) : rect
        }.intersection(sel))
        var newActivePatch = CGRect.null
        let activeBounds = drag.map { inkBounds($0).intersection(sel) } ?? .null
        if let drag {
            if AnnotationRenderer.spotlightHole(drag) != nil {
                let hasOtherHole = committed.contains { AnnotationRenderer.spotlightHole($0) != nil }
                newActivePatch = hasOtherHole ? activeBounds : sel
            } else if drag.kind.toolbarTool == .highlight || visible.drop(while: { $0.id != drag.id }).dropFirst().contains(where: {
                inkBounds($0).intersects(activeBounds)
            }) {
                newActivePatch = activeBounds
            }
        }
        newActivePatch = pixelAligned(newActivePatch)
        let footprint = committed.contains { AnnotationRenderer.spotlightHole($0) != nil } ? sel
            : committed.reduce(CGRect.null) { $0.union(inkBounds($1)) }.intersection(sel)
        let committedBounds = pixelAligned(footprint)
        // If CoreAnimation needs to rebuild its backing store, it only has to
        // allocate around the current ink, not an otherwise empty viewport.
        let resized = surface.setCommittedFootprint(committedBounds)
        if resized || newActivePatch != activePatch || newCommittedPatch != committedPatch || damage.reproject {
            surface.replacePatches(committed: newCommittedPatch, active: newActivePatch)
        }

        let newActive = drag.map { InkStamp(id: $0.id, bounds: activeBounds, revision: document.revision) }
        let newGizmos = (selection != nil ? displayedSelectedObject : nil).map {
            InkStamp(id: $0.id, bounds: AnnotationRenderer.gizmoBounds(for: $0, projection: documentProjection), revision: document.revision)
        }
        let selectionChanged = selection != displayedSelection || damage.reproject
        if resized || selectionChanged || replacingBacking {
            damage.committed = committedBounds
        } else {
            damage.committed = committedDamage(from: committedObjects, to: committed, selection: sel)
        }
        if newCommittedPatch != committedPatch {
            damage.committed = damage.committed.union(committedPatch).union(newCommittedPatch)
        }

        if newActive != activeInk || activePatch != newActivePatch || selectionChanged {
            damage.active = (activeInk?.bounds ?? .null).union(activeBounds).union(activePatch).union(newActivePatch)
        }
        if newGizmos != selectionGizmos || selectionChanged {
            damage.active = damage.active.union(selectionGizmos?.bounds ?? .null).union(newGizmos?.bounds ?? .null)
        }
        if selectionChanged || displayedLock != selectionLocked {
            damage.active = damage.active.union(oldSelection.union(sel).insetBy(dx: -14, dy: -14))
        } else if displayedHandle != hoveredResizeHandle, let selection {
            for handle in [displayedHandle, hoveredResizeHandle].compactMap({ $0 }) {
                let knot = CGRect(origin: handle.position(in: selection).cgPoint, size: .zero).insetBy(dx: -12, dy: -12)
                damage.active = damage.active.union(knot)
            }
        }
        displayedSelection = selection
        displayedLock = selectionLocked
        displayedHandle = hoveredResizeHandle
        committedObjects = committed
        committedPatch = newCommittedPatch
        activePatch = newActivePatch
        activeInk = newActive
        selectionGizmos = newGizmos
    }

    private func drawCommitted(in ctx: CGContext, dirty: CGRect) {
        guard let selection = drawableSelection, !committedObjects.isEmpty else { return }
        if committedPatch.isEmpty {
            drawAnnotations(committedObjects, selection: selection, in: ctx, live: true)
            return
        }
        // Multiplication samples the real underpaint. Replace just this region
        // of the lower layers, including when the underlying pin is transparent.
        ctx.saveGState()
        let outside = CGMutablePath()
        outside.addRect(bounds)
        outside.addRect(committedPatch)
        ctx.addPath(outside)
        ctx.clip(using: .evenOdd)
        drawAnnotations(committedObjects, selection: selection, in: ctx, live: true)
        ctx.restoreGState()

        if committedPatch.intersects(dirty) {
            ctx.saveGState()
            ctx.clip(to: committedPatch)
            drawCanvasBase(in: ctx)
            drawAnnotations(committedObjects, selection: selection, in: ctx, live: true)
            ctx.restoreGState()
        }
    }

    private func drawActive(in ctx: CGContext, dirty: CGRect) {
        guard let selection = drawableSelection else { return }
        if !activePatch.isEmpty {
            if activePatch.intersects(dirty) {
                // Restore original z-order locally, and let one spotlight pass
                // punch all the holes. No change to the committed backing store.
                ctx.saveGState()
                ctx.clip(to: activePatch)
                drawCanvasBase(in: ctx)
                drawAnnotations(selection: selection, in: ctx, live: true)
                ctx.restoreGState()
            }
        } else if firstBlurFrame == nil, let activeObject {
            // An empty paint pass still retires any pending tiles for the blur being edited.
            let objects = activeObject.kind.toolbarTool == .blur ? [] : [activeObject]
            drawAnnotations(objects, selection: selection, in: ctx, live: true)
        }
        drawSelectionFrameAndHandles(in: ctx, selection: selection)
        drawSelectedAnnotationFrame(in: ctx, selection: selection)
    }

    private func drawCanvasBase(in ctx: CGContext, shadows: OverlayShadowSpace = .window) {
        drawDesktop(in: ctx)
        drawForeground(in: ctx, shadows: shadows)
        overlayMask?.draw(in: ctx, bounds: bounds, grid: grid)
    }

    private func drawAnnotations(_ objects: [AnnotationObject]? = nil, selection sel: ASRect, in ctx: CGContext, live: Bool = false) {
        let visible = visibleObjects
        let scene = activeBlurID.map { id in visible.filter { $0.id != id } } ?? visible
        let objects = objects ?? scene
        let projection = documentProjection
        let clip = projection.documentRect(sel)
        let transform = projection.transform.concatenating(live ? viewportTransform : ctx.ctm)
        let preview = coordinator?.preview(for: self)
        preview?.beginFrame(selection: clip, objects: scene, transform: transform)
        defer { preview?.endFrame() }
        guard !objects.isEmpty else { return }
        let source: ImagePixelSource?
        let origin: ASPoint
        let scale: CGSize
        if let image = annotationImage {
            let projected = image.projectedRect ?? sel
            source = image.pixels
            origin = image.pinProjection == nil ? ASPoint(projected.minX, projected.minY) : ASPoint(0, 0)
            scale = image.pixelsPerPoint
        } else if let snapshot = screenSnapshot {
            source = objects.contains { $0.kind.toolbarTool == .blur } ? selectionPixels.map(ImagePixelSource.init) : nil
            origin = selectionPixelOrigin
            scale = CGSize(width: snapshot.backingScale, height: snapshot.backingScale)
        } else {
            return
        }
        ctx.saveGState()
        ctx.concatenate(projection.transform)
        AnnotationRenderer.drawAnnotations(in: ctx, objects: objects, source: source, rawOrigin: origin,
                                           pixelsPerPoint: scale, clipBounds: clip, preview: preview, viewportTransform: transform)
        ctx.restoreGState()
    }

    private func resolveFirstBlurFrame() {
        if activeBlurID != nil || document.objects != entryState?.document.objects {
            firstBlurFrame = nil
            return
        }
        guard let sel = drawableSelection, let image = annotationImage, let preview = coordinator?.preview(for: self),
              let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
        ctx.concatenate(documentProjection.transform.concatenating(viewportTransform))
        let clip = documentProjection.documentRect(sel)
        preview.beginFrame(selection: clip, objects: visibleObjects, transform: ctx.ctm)
        defer { preview.endFrame() }
        if AnnotationRenderer.prepareBlurPreview(in: ctx, objects: document.objects, source: image.pixels,
                                                  rawOrigin: ASPoint(0, 0), pixelsPerPoint: image.pixelsPerPoint,
                                                  clipBounds: clip, preview: preview) {
            firstBlurFrame = nil
        }
    }

    private func visibleSelectionHandles(for sel: ASRect) -> [ResizeHandle] {
        ResizeHandle.allCases.filter { h in
            if (h == .top || h == .bottom) && sel.width < 52 { return false }
            if (h == .left || h == .right) && sel.height < 52 { return false }
            return true
        }
    }

    fileprivate func blurPreviewTileReady(in rect: CGRect) {
        if firstBlurFrame != nil {
            repaint()
            return
        }
        let dirty = rect.applying(documentProjection.transform)
        guard committedObjects.contains(where: { $0.kind.toolbarTool == .blur && inkBounds($0).intersects(dirty) }) else { return }
        surface.invalidate(CanvasDamage(committed: dirty, active: activePatch.intersects(dirty) ? dirty : .null))
    }

    private func drawSelectedAnnotationFrame(in ctx: CGContext, selection: ASRect,
                                             shadows: OverlayShadowSpace = .window) {
        guard let selected = displayedSelectedObject else { return }
        ctx.saveGState()
        if case .text = selected.kind { ctx.clip(to: selection.cgRect) }
        AnnotationRenderer.drawSelectionGizmos(in: ctx, for: selected, projection: documentProjection, shadowOffset: shadows.y)
        ctx.restoreGState()
    }

    private func drawSelectionFrameAndHandles(in ctx: CGContext, selection sel: ASRect,
                                              shadows: OverlayShadowSpace = .window) {
        // A pair of 1 pt rims would completely paint over a fractional fixed image.
        if case .fixedImage = source, !isWindowedPinAnnotation, min(sel.width, sel.height) < 1 { return }
        let charcoalRim = CGColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 0.88)
        let crispWhite = CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.98)
        let frameRect = grid.snap(sel.cgRect, lineWidth: 1.0)

        ctx.saveGState()
        // Outer charcoal contrast hairline + inner crisp white hairline (high contrast on all backgrounds)
        ctx.stroke(frameRect.insetBy(dx: -1.0, dy: -1.0), color: charcoalRim, width: 1.0)

        ctx.stroke(frameRect, color: crispWhite, width: 1.0)

        // 8 precision circular control knots (white core + crisp charcoal rim + subtle drop shadow)
        if !selectionLocked {
            for h in visibleSelectionHandles(for: sel) {
                let p = h.position(in: sel)
                let isHovered = (hoveredResizeHandle == h)
                let diameter: CGFloat = isHovered ? 8.6 : 7.0
                let knotRect = CGRect(
                    x: CGFloat(p.x) - diameter * 0.5,
                    y: CGFloat(p.y) - diameter * 0.5,
                    width: diameter,
                    height: diameter
                )
                ctx.saveGState()
                shadows.set(
                    in: ctx, offset: 1, blur: 2.5,
                    color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.26)
                )
                ctx.fillEllipse(in: knotRect, color: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
                ctx.restoreGState()

                ctx.strokeEllipse(in: knotRect, color: charcoalRim, width: isHovered ? 1.6 : 1.35)
            }
        }
        ctx.restoreGState()
    }

    private func magnifierPixel(at point: ASPoint, in snapshot: CapturedScreenSnapshot) -> (x: Int, y: Int) {
        let x = max(0, min(snapshot.cgImage.width - 1, Int((point.x * snapshot.backingScale).rounded())))
        let y = max(0, min(snapshot.cgImage.height - 1, Int((point.y * snapshot.backingScale).rounded())))
        return (x, y)
    }

    // MARK: - Mouse Events & Direct Manipulation

    private func annotationHit(at point: ASPoint, excluding excludedID: UUID? = nil) -> AnnotationObject? {
        document.hitTopmostObject(at: documentProjection.documentPoint(point), excluding: excludedID,
                                  displayScale: documentProjection.minimumScale)
    }

    private func annotationResizeHandle(at point: ASPoint, for object: AnnotationObject) -> ResizeHandle? {
        let box = documentProjection.canvasRect(object.boundingBox)
        let handles = entryState == nil ? object.resizeHandles : object.visibleResizeHandles(in: box)
        return handles.first { point.distance(to: $0.position(in: box)) <= 8 }
    }

    private func cornerHandleOnCanvas(for object: AnnotationObject) -> ASPoint? {
        object.cornerHandlePoint.map(documentProjection.canvasPoint)
    }

    private func endpointHandle(at point: ASPoint, for object: AnnotationObject) -> EndpointHandle? {
        func distance(_ handle: EndpointHandle) -> Double {
            point.distance(to: documentProjection.canvasPoint(handle.position))
        }
        guard let nearest = object.endpointHandles.min(by: { distance($0) < distance($1) }) else { return nil }
        let radius = distance(nearest)
        guard radius <= 8 else { return nil }
        // On short arrows the endpoint and bend hit areas overlap. Keep the closer control reachable.
        if let curve = object.curveControlPoints,
           [curve.c1, curve.c2].contains(where: { point.distance(to: documentProjection.canvasPoint($0)) < radius }) {
            return nil
        }
        return nearest
    }

    private func hitsAnnotationMoveTarget(_ object: AnnotationObject, at point: ASPoint) -> Bool {
        let local = documentProjection.documentPoint(point)
        let scale = documentProjection.minimumScale
        return object.showsSelectionFrame ? object.hitTestFrameBorder(local, band: 6 / scale)
            : object.hitTestBody(local, tolerance: 6, displayScale: scale)
    }

    private func editablePoint(_ point: ASPoint, in selection: ASRect) -> ASPoint {
        guard case .fixedImage = source, !isWindowedPinAnnotation else { return point }
        // Integer mouse positions can miss a subpoint strip entirely. Only the input
        // target grows; the projected image, sampling rectangle and export never do.
        let dx = selection.width < 1 ? 0.5 : 0
        let dy = selection.height < 1 ? 0.5 : 0
        guard dx + dy > 0, selection.cgRect.insetBy(dx: -dx, dy: -dy).contains(point.cgPoint) else { return point }
        return ASPoint(min(max(point.x, selection.minX), selection.maxX.nextDown),
                       min(max(point.y, selection.minY), selection.maxY.nextDown))
    }

    private func canPlaceText(at point: ASPoint, in selection: ASRect) -> Bool {
        activeTool == .text && selection.contains(editablePoint(point, in: selection))
    }

    private func hitSelectionResizeHandle(at pt: ASPoint, in sel: ASRect) -> ResizeHandle? {
        if canPlaceText(at: pt, in: sel) { return nil }
        let corners: [ResizeHandle] = [.topLeft, .topRight, .bottomRight, .bottomLeft]
        for h in corners where pt.distance(to: h.position(in: sel)) <= 9.0 {
            return h
        }
        let visibleMids = visibleSelectionHandles(for: sel).filter { !corners.contains($0) }
        for h in visibleMids where pt.distance(to: h.position(in: sel)) <= 8.5 {
            return h
        }
        guard sel.width >= 20 && sel.height >= 20 else { return nil }
        let innerMargin = (activeTool == nil) ? 4.5 : 3.2
        let outerMargin = 5.0
        if pt.x >= sel.minX - outerMargin && pt.x <= sel.maxX + outerMargin {
            if pt.y >= sel.minY - outerMargin && pt.y <= sel.minY + innerMargin { return .top }
            if pt.y >= sel.maxY - innerMargin && pt.y <= sel.maxY + outerMargin { return .bottom }
        }
        if pt.y >= sel.minY - outerMargin && pt.y <= sel.maxY + outerMargin {
            if pt.x >= sel.minX - outerMargin && pt.x <= sel.minX + innerMargin { return .left }
            if pt.x >= sel.maxX - innerMargin && pt.x <= sel.maxX + outerMargin { return .right }
        }
        return nil
    }

    fileprivate func resetWindowHits() {
        hitKey = nil
        windowHits = []
        windowDepthIndex = 0
        clickCandidate = nil
        if hasPointerHover { updateWindowHits(at: cursorPoint) }
    }

    private func windowHitKey(at point: ASPoint, forClick: Bool = false) -> HitKey {
        let mode: HitMode
        if screenSnapshot?.windowsLocalTopDown.isEmpty != false || (!forClick && selection != nil) { mode = .disabled }
        else if windowPickerMode { mode = .picker }
        else if coordinator?.config.windowSnap == true { mode = .first(allowMaximized: coordinator?.isDirectLongshotCapture == true) }
        else { mode = .disabled }
        return HitKey(point: point, mode: mode, bounds: bounds)
    }

    private func resolveWindowHits(for key: HitKey) -> [WindowSnapCandidate] {
        switch key.mode {
        case .disabled: return []
        case .picker:
            return WindowSnapResolver.candidatesContaining(at: key.point, candidatesFrontToBack: windowCandidates,
                                                           allowMaximizedSnap: true)
        case .first(let allowMaximized):
            let front = WindowSnapResolver.resolveCandidate(at: key.point, candidatesFrontToBack: windowCandidates,
                                                           allowMaximizedSnap: allowMaximized)
            return front.map { [$0] } ?? []
        }
    }

    private func updateWindowHits(at point: ASPoint) {
        let key = windowHitKey(at: point)
        guard key != hitKey else { return }
        let previous = windowHits.first?.windowID
        windowHits = resolveWindowHits(for: key)
        if hitKey?.mode != key.mode || previous != windowHits.first?.windowID { windowDepthIndex = 0 }
        hitKey = key
    }

    private func windowCandidateForPress(at point: ASPoint) -> WindowSnapCandidate? {
        // A press resolves at its own position without replacing the painted hover.
        let key = windowHitKey(at: point, forClick: true)
        if key == hitKey { return resolvedWindowCandidate }
        let hits = resolveWindowHits(for: key)
        guard hitKey?.mode == key.mode, hits.first?.windowID == windowHits.first?.windowID, !hits.isEmpty else {
            return hits.first
        }
        return hits[effectiveDepth(in: hits)]
    }

    fileprivate func trackPointer(at pt: ASPoint) {
        let previous = hoveredWindowCandidate
        let count = windowHits.count, index = effectiveDepth
        let loupeMoved = !hasPointerHover || pt != cursorPoint
        hasPointerHover = true
        cursorPoint = pt
        updateWindowHits(at: pt)
        guard let sel = selection else {
            if (!windowPickerMode && loupeMoved) || previous != hoveredWindowCandidate
                || count != windowHits.count || index != effectiveDepth { repaint() }
            return
        }

        let previousItem = hoveredItemID
        let previousHandle = hoveredResizeHandle
        let layout = chromeLayout
        if let hit = layout.hitItem(at: pt.cgPoint), !hit.tooltip.isEmpty {
            hoveredResizeHandle = nil
            scheduleTooltip(id: hit.id, text: hit.tooltip, anchor: hit.rect)
        } else if layout.frame(.picker).contains(pt.cgPoint) {
            hoveredResizeHandle = nil
            scheduleTooltip()
        } else {
            if let selected = document.selectedObject, let cp = cornerHandleOnCanvas(for: selected), pt.distance(to: cp) <= 8 {
                let anchor = CGRect(x: cp.x - 5, y: cp.y - 5, width: 10, height: 10)
                scheduleTooltip(id: "gizmo.corner", text: L10n.tr("圆角", "Corner Radius"), anchor: anchor)
            } else {
                scheduleTooltip()
            }
            hoveredResizeHandle = !selectionLocked && !canPlaceText(at: pt, in: sel)
                ? visibleSelectionHandles(for: sel).first { pt.distance(to: $0.position(in: sel)) <= 8.5 } : nil
        }
        if previousItem != hoveredItemID || previousHandle != hoveredResizeHandle { repaint() }
    }

    private func scheduleTooltip(id: String? = nil, text: String = "", anchor: CGRect = .zero) {
        guard id != hoveredItemID else { return }
        hoveredItemID = id
        activeTooltip = nil
        tooltipTask?.cancel()
        tooltipTask = nil
        guard id != nil else { return }
        tooltipTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.activeTooltip = ChromeLabel(text: text, anchor: anchor)
            self?.repaint()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        coordinator?.mouseMoved(from: self, flags: event.modifierFlags)
    }

    override func mouseExited(with event: NSEvent) {
        coordinator?.mouseExited(from: self, at: event.timestamp)
    }

    fileprivate func clearTransientHover() {
        // Keep the last hit stack for Tab depth and leave any in-flight click alone.
        hasPointerHover = false
        scheduleTooltip()
        activeTooltip = nil
        hoveredResizeHandle = nil
        repaint()
    }

    override func cursorUpdate(with event: NSEvent) {
        coordinator?.refreshCursor(from: self, flags: event.modifierFlags)
    }

    private func refreshCursor(for event: NSEvent) {
        guard let window else { return }
        coordinator?.refreshCursor(from: self, at: window.convertPoint(toScreen: event.locationInWindow), flags: event.modifierFlags)
    }

    fileprivate var dragCursor: NSCursor? {
        switch dragOp {
        case .none:
            return nil
        case .creatingSelection, .drawingNewAnnotation, .draggingEndpoint, .adjustingColorSV, .adjustingColorHue:
            return .crosshair
        case .movingSelection, .movingObject:
            return .closedHand
        case .resizingSelection(let handle, _), .resizingObject(_, let handle, _, _):
            return DirectionalResizeCursor.cursor(for: handle)
        case .adjustingCornerRadius, .adjustingCurveControl, .pressingToolbarItem:
            return .pointingHand
        }
    }

    fileprivate func hoverCursor(at pt: ASPoint, flags: NSEvent.ModifierFlags) -> NSCursor {
        if let cursor = chromeLayout.cursor(at: pt.cgPoint) { return cursor.appKitCursor }
        guard let sel = selection else {
            return windowPickerMode && hoveredWindowCandidate != nil ? .pointingHand : .crosshair
        }
        if spacePressed {
            return .openHand
        }
        if textEdit == nil, let selObj = document.selectedObject {
            if endpointHandle(at: pt, for: selObj) != nil { return .crosshair }
            if let h = annotationResizeHandle(at: pt, for: selObj) {
                return DirectionalResizeCursor.cursor(for: h)
            }
            if let cp = cornerHandleOnCanvas(for: selObj), pt.distance(to: cp) <= 8.0 {
                return .pointingHand
            }
            if let curve = selObj.curveControlPoints,
               [curve.c1, curve.c2].contains(where: { pt.distance(to: documentProjection.canvasPoint($0)) <= 8 }) {
                return .pointingHand
            }
            if hitsAnnotationMoveTarget(selObj, at: pt) {
                return .openHand
            }
        }
        if (flags.contains(.control) || flags.contains(.command)), annotationHit(at: pt) != nil {
            return .openHand
        }
        if !selectionLocked, let h = hitSelectionResizeHandle(at: pt, in: sel) {
            return DirectionalResizeCursor.cursor(for: h)
        }
        if activeTool == nil, sel.contains(pt), !selectionLocked || annotationHit(at: pt) != nil {
            return .openHand
        }
        return canPlaceText(at: pt, in: sel) ? .iBeam : .crosshair
    }

    override func mouseDown(with event: NSEvent) {
        guard ownerController != nil, coordinator?.phase == .editing else { return }
        guard coordinator?.protectsOtherSource(from: self) == false else { return }
        let transferring = coordinator?.hasOtherSelection(than: self) == true
        if !transferring { coordinator?.interact(with: self) }
        coordinator?.invalidateSelection()
        tooltipTask?.cancel()
        activeTooltip = nil
        coordinator?.endDrags()
        defer {
            repaint()
            coordinator?.refreshCursor(from: self)
        }

        var pt = ASPoint(convert(event.locationInWindow, from: nil))
        let editedTextID = textEdit?.object.id
        let layout = chromeLayout
        if entryState != nil, layout.hitItem(at: pt.cgPoint)?.id != ToolbarSlot.cancel.key {
            coordinator?.draftInputChanged()
        }

        if let picker = colorPicker {
            if layout.frame(.picker).contains(pt.cgPoint) {
                commitInlineEditorsIfNeeded()
                ownerController?.focusWindow()
                switch layout.hitItem(at: pt.cgPoint)?.action {
                case .saturationValue:
                    document.recordSnapshotForMutation()
                    dragOp = .adjustingColorSV(swatchIndex: picker.swatchIndex)
                    applyColorPickerSV(at: pt.cgPoint, swatchIndex: picker.swatchIndex)
                case .hue:
                    document.recordSnapshotForMutation()
                    dragOp = .adjustingColorHue(swatchIndex: picker.swatchIndex)
                    applyColorPickerHue(at: pt.cgPoint, swatchIndex: picker.swatchIndex)
                case .quickColor(let color):
                    document.recordSnapshotForMutation()
                    applySwatchColor(color, at: picker.swatchIndex)
                    let hsv = ColorPalette.rgbToHSV(color)
                    colorPicker = ChromeColorPicker(swatchIndex: picker.swatchIndex, hue: hsv.h, sat: hsv.s, val: hsv.v)
                default:
                    break
                }
                return
            }
            colorPicker = nil
        }

        // Toolbar controls take precedence over annotation handles and the image.
        if let hit = layout.hitItem(at: pt.cgPoint) {
            if coordinator?.isScreenCapture != true { commitInlineEditorsIfNeeded() }
            ownerController?.focusWindow()
            let immediateAction = event.clickCount == 2 && hit.doubleClickAction != nil
                ? hit.doubleClickAction : (hit.action == .font ? hit.action : nil)
            if let immediateAction {
                pressedItemID = nil
                dragOp = .none
                commitInlineEditorsIfNeeded()
                performChromeAction(immediateAction, from: hit.rect)
            } else {
                pressedItemID = hit.id
                dragOp = .pressingToolbarItem(id: hit.id)
            }
            return
        }

        if hasInlineEditor {
            commitInlineEditorsIfNeeded()
        }

        // Becoming key may refresh hover on a different window. Bind a new selection first.
        defer { if !isProvisional && coordinator?.phase == .editing { ownerController?.focusWindow() } }

        // 3. Unselected mode: create selection (or double-click for full screen CAP-7)
        guard let sel = selection else {
            if event.clickCount == 2 {
                if let owner = ownerController { coordinator?.clearSelectionOnOtherScreens(except: owner) }
                coordinator?.interact(with: self)
                windowPickerBeforeSelection = windowPickerMode
                selection = ASRect(x: 0, y: 0, width: Double(bounds.width), height: Double(bounds.height))
                return
            }
            isProvisional = transferring
            beginSelection(at: pt)
            return
        }

        pt = editablePoint(pt, in: sel)
        let pointInDocument = documentProjection.documentPoint(pt)
        let placingText = canPlaceText(at: pt, in: sel)
        let hitCandidate = annotationHit(at: pt, excluding: placingText ? editedTextID : nil)
        if event.clickCount == 2, sel.contains(pt), let hitCandidate {
            switch hitCandidate.kind {
            case .text:
                beginInlineTextEdit(existingObject: hitCandidate, at: pointInDocument)
                return
            case .number where entryState != nil && document.selectedID == hitCandidate.id:
                // At small pin scales, a selected badge's handles can cover its center.
                beginInlineNumberEdit(for: hitCandidate)
                return
            default:
                break
            }
        }

        func edit(_ operation: DragOperation) {
            document.recordSnapshotForMutation()
            dragOp = operation
        }

        // 4. Selected object handles & double-click actions (EDT-11 priority order)
        let visibleSelection = editedTextID == nil ? document.selectedObject : nil
        if let selObj = visibleSelection {
            if event.clickCount != 2, let handle = endpointHandle(at: pt, for: selObj) {
                edit(.draggingEndpoint(handle, initial: selObj))
                return
            }
            // 4a. Double-click curve control handle -> reset straight arrow (EDT-3)
            if let curve = selObj.curveControlPoints,
               let index = [curve.c1, curve.c2].firstIndex(where: { pt.distance(to: documentProjection.canvasPoint($0)) <= 8.5 }) {
                if event.clickCount == 2 {
                    document.updateObject(id: selObj.id, recordUndo: true) { _ = $0.resetCurveToStraight() }
                } else {
                    edit(.adjustingCurveControl(id: selObj.id, controlIndex: index))
                }
                return
            }
            // 4b. Corner radius circular handle
            if let cp = cornerHandleOnCanvas(for: selObj), pt.distance(to: cp) <= 8.0 {
                edit(.adjustingCornerRadius(id: selObj.id, box: selObj.boundingBox))
                return
            }
            // 4c. 8 object resize handles
            if let h = annotationResizeHandle(at: pt, for: selObj) {
                edit(.resizingObject(id: selObj.id, handle: h, initialBox: selObj.boundingBox, initialObject: selObj))
                return
            }
        }

        // 5. Selection 8 resize knots + 4 border edges
        if !selectionLocked, let h = hitSelectionResizeHandle(at: pt, in: sel) {
            dragOp = .resizingSelection(handle: h, initialRect: sel)
            return
        }

        // 6. Space + drag -> move whole selection
        if spacePressed && !selectionLocked {
            dragOp = .movingSelection(startMouse: pt, initialRect: sel)
            return
        }

        // 7. Double-click a number to edit it or double-click a blank selection to copy.
        if event.clickCount == 2, sel.contains(pt) {
            if let hitCandidate, case .number = hitCandidate.kind {
                document.selectedID = hitCandidate.id
                beginInlineNumberEdit(for: hitCandidate)
                return
            }
            if hitCandidate == nil, !placingText || editedTextID == nil {
                finishPrimaryAction()
                return
            }
        }

        // 8. Ctrl / Cmd + drag object body -> move object (EDT-11 channel 1)
        let flags = event.modifierFlags
        if flags.contains(.control) || flags.contains(.command), let hitObj = hitCandidate {
            document.selectedID = hitObj.id
            edit(.movingObject(id: hitObj.id, lastPoint: pointInDocument))
            return
        }

        // 9. Selected frame border (or the line/arrow itself) -> move object (EDT-11 channel 2)
        if let selObj = visibleSelection, hitsAnnotationMoveTarget(selObj, at: pt) {
            edit(.movingObject(id: selObj.id, lastPoint: pointInDocument))
            return
        }

        // 10. Inside selection: move selection / select object when no tool active; Drawing-first when tool active!
        if sel.contains(pt) {
            guard let tool = activeTool else {
                if let hitObj = hitCandidate {
                    document.selectedID = hitObj.id
                    edit(.movingObject(id: hitObj.id, lastPoint: pointInDocument))
                } else {
                    document.selectedID = nil
                    if !selectionLocked {
                        dragOp = .movingSelection(startMouse: pt, initialRect: sel)
                    }
                }
                return
            }

            switch tool.descriptor.gesture {
            case .text:
                if let hc = hitCandidate, case .text = hc.kind {
                    document.selectedID = hc.id
                } else {
                    beginInlineTextEdit(existingObject: nil, at: pointInDocument)
                }
            case .number:
                // The badge is placed on mouse-down; dragging pulls out its leader.
                guard let n = document.nextMarkerNumber() else {
                    ToastHUD.show(L10n.tr("没有可用的下一号", "No next marker number available"), kind: .warning, above: window)
                    return
                }
                guard let docSel = documentSelection else { return }
                let radius = AnnotationKind.badgeRadius(fontSize: currentNumberFontSize, number: n)
                let cx = docSel.width >= radius * 2
                    ? max(docSel.minX + radius, min(docSel.maxX - radius, pointInDocument.x))
                    : docSel.midX
                let cy = docSel.height >= radius * 2
                    ? max(docSel.minY + radius, min(docSel.maxY - radius, pointInDocument.y))
                    : docSel.midY
                let center = ASPoint(cx, cy)
                addDraft(.number(center: center, tip: center, number: n, fontSize: currentNumberFontSize),
                         origin: center)
            case .shape, .freehand:
                dragOp = .drawingNewAnnotation(origin: pointInDocument, draftObjectID: nil, hitCandidateID: hitCandidate?.id)
            }
            return
        }

        // Outside selection: start a fresh selection if unlocked & unannotated
        if !selectionLocked {
            document.selectedID = nil
            if document.isEmpty {
                beginSelection(at: pt)
            }
        }
    }

    private func beginSelection(at point: ASPoint) {
        let start = SelectionStart(point: point, selection: selection, windowPickerMode: windowPickerMode)
        dragOp = .creatingSelection(start, moved: false)
        clickCandidate = windowCandidateForPress(at: point)
        clickVersion = coordinator?.selectionVersion
    }

    override func mouseDragged(with event: NSEvent) {
        guard ownerController != nil, coordinator?.phase == .editing else { return }
        let rawPt = ASPoint(convert(event.locationInWindow, from: nil))
        let clampedPt = ASPoint(
            max(0, min(Double(bounds.width), rawPt.x)),
            max(0, min(Double(bounds.height), rawPt.y))
        )
        if case .none = dragOp { return }
        defer {
            repaint()
            coordinator?.refreshCursor(from: self, flags: event.modifierFlags)
        }
        let shift = event.modifierFlags.contains(.shift)
        let pointInDocument = documentProjection.documentPoint(clampedPt)

        switch dragOp {
        case .none:
            break

        case .pressingToolbarItem(let id):
            let inside = chromeLayout.itemRect(id: id)?
                .insetBy(dx: -8, dy: -8)
                .contains(rawPt.cgPoint) ?? false
            let nextPressed = inside ? id : nil
            if pressedItemID != nextPressed {
                pressedItemID = nextPressed
            }

        case .adjustingColorSV(let idx):
            applyColorPickerSV(at: rawPt.cgPoint, swatchIndex: idx)

        case .adjustingColorHue(let idx):
            applyColorPickerHue(at: rawPt.cgPoint, swatchIndex: idx)

        case .creatingSelection(let start, let alreadyMoved):
            let origin = start.point
            let endPt = shift ? GeometrySnap.squareCorner(from: origin, to: clampedPt) : clampedPt
            let threshold = windowPickerMode ? 5.0 : 3.0
            let moved = alreadyMoved || origin.distance(to: clampedPt) >= threshold
            dragOp = .creatingSelection(start, moved: moved)
            if moved {
                cursorPoint = clampedPt
                clickCandidate = nil
                if windowPickerMode {
                    windowPickerMode = false
                }
                selection = ASRect.between(origin, endPt)
            }

        case .movingSelection(let startMouse, let initialRect):
            let dx = clampedPt.x - startMouse.x
            let dy = clampedPt.y - startMouse.y
            let nx = max(0, min(Double(bounds.width) - initialRect.width, initialRect.x + dx))
            let ny = max(0, min(Double(bounds.height) - initialRect.height, initialRect.y + dy))
            selection = ASRect(x: nx, y: ny, width: initialRect.width, height: initialRect.height)

        case .resizingSelection(let handle, let initialRect):
            cursorPoint = clampedPt
            selection = computeResizedRect(initial: initialRect, handle: handle, to: clampedPt, proportional: shift)
                .clampedToBounds(width: Double(bounds.width), height: Double(bounds.height))

        case .movingObject(let id, let lastPoint):
            guard let docSel = documentSelection, let obj = document.objects.first(where: { $0.id == id }) else { break }
            var dx = pointInDocument.x - lastPoint.x
            var dy = pointInDocument.y - lastPoint.y
            if shift {
                if abs(dx) >= abs(dy) { dy = 0 } else { dx = 0 }
            }
            let clamped = docSel.clampedTranslation(for: obj.controlBounds, dx: dx, dy: dy)
            guard clamped.dx != 0 || clamped.dy != 0 else { break }
            document.updateObject(id: id, recordUndo: false) { $0.translate(dx: clamped.dx, dy: clamped.dy) }
            dragOp = .movingObject(id: id, lastPoint: ASPoint(lastPoint.x + clamped.dx, lastPoint.y + clamped.dy))

        case .resizingObject(let id, let handle, let initialBox, let initialObj):
            guard let docSel = documentSelection else { break }
            let newBox = computeResizedRect(initial: initialBox, handle: handle, to: pointInDocument, proportional: shift, within: docSel)
            guard newBox.width >= 4 && newBox.height >= 4 else { break }
            document.updateObject(id: id, recordUndo: false) { obj in
                obj = initialObj
                obj.applyResize(from: initialBox, to: newBox)
            }

        case .adjustingCornerRadius(let id, let box):
            let dx = max(0, box.maxX - pointInDocument.x)
            let dy = max(0, pointInDocument.y - box.minY)
            let dist = min(dx, dy)
            let newR = max(0, dist - 6.0)
            document.updateObject(id: id, recordUndo: false) { obj in
                obj.setCornerRadius(newR)
            }

        case .draggingEndpoint(let handle, let initial):
            guard let docSel = documentSelection else { break }
            let end = ToolDescriptor.Snap.direction.end(from: handle.anchor, to: pointInDocument, constrained: shift, in: docSel)
            document.updateObject(id: initial.id, recordUndo: false) { $0.kind = initial.movingEndpoint(handle, to: end, within: docSel) }

        case .adjustingCurveControl(let id, let idx):
            guard let docSel = documentSelection else { break }
            let clamped = pointInDocument.clamped(to: docSel)
            document.updateObject(id: id, recordUndo: false) { obj in
                obj.setCurveControlPoint(index: idx, to: clamped)
            }

        case .drawingNewAnnotation(let origin, let id, _):
            guard let sel = selection, let docSel = documentSelection, let tool = activeTool else { return }
            let point = clampedPt.clamped(to: sel)
            guard id != nil || documentProjection.canvasPoint(origin).distance(to: point) >= 3 else { return }
            let end = documentProjection.documentPoint(point).clamped(to: docSel)
            switch tool.descriptor.gesture {
            case .number:
                guard let id else { return }
                let tip = ToolDescriptor.Snap.direction.end(from: origin, to: pointInDocument, constrained: shift, in: docSel)
                document.updateObject(id: id, recordUndo: false) {
                    if case .number(let center, _, let n, let size) = $0.kind {
                        $0.kind = .number(center: center, tip: tip, number: n, fontSize: size)
                    }
                }
            case .freehand:
                if let id { document.updateObject(id: id, recordUndo: false) { $0.appendFreehandSample(end) } }
                else { addDraft(.freehand(points: [origin, end]), origin: origin) }
            case .shape(let snap, let make):
                let style = ToolDescriptor.DraftStyle(filled: fillEnabled, blurRadius: currentBlurRadius)
                let kind = make(origin, snap.end(from: origin, to: pointInDocument, constrained: shift, in: docSel), style)
                if let id { document.updateObject(id: id, recordUndo: false) { $0.kind = kind } }
                else { addDraft(kind, origin: origin) }
            case .text:
                break
            }
        }
    }

    private func addDraft(_ kind: AnnotationKind, origin: ASPoint) {
        let object = AnnotationObject(style: AnnotationStyle(color: currentSwatchColor, lineWidth: currentLineWidth), kind: kind)
        document.add(object)
        dragOp = .drawingNewAnnotation(origin: origin, draftObjectID: object.id, hitCandidateID: nil)
    }

    override func mouseUp(with event: NSEvent) {
        defer { coordinator?.endPreferenceGesture?() }
        guard ownerController != nil, coordinator?.phase == .editing else { return }
        let candidate = clickVersion == coordinator?.selectionVersion ? clickCandidate : nil
        clickCandidate = nil
        let finishedDrag = dragOp
        if case .draggingEndpoint = finishedDrag,
           let selected = activeObject, case .number(let center, _, let n, let size) = selected.kind,
           selected.kind.numberLeaderTip == nil {
            document.updateObject(id: selected.id, recordUndo: false) {
                $0.kind = .number(center: center, tip: center, number: n, fontSize: size)
            }
        }
        document.endGesture()
        dragOp = .none
        defer {
            repaint()
            if case .pressingToolbarItem = finishedDrag {
                // An action can run a native menu or save dialog. The pointer
                // may have moved while that nested event loop was in control.
                coordinator?.refreshCursor(from: self)
            } else {
                refreshCursor(for: event)
            }
        }

        switch finishedDrag {
        case .pressingToolbarItem(let id):
            let wasActivePress = (pressedItemID == id)
            pressedItemID = nil
            if wasActivePress, id == ToolbarSlot.copy.key, chromeLayout.item(id: id)?.action == .copy {
                // Let output preparation own the inline commit, as it does
                // for the keyboard path. Nothing has been handed off yet.
                finishPrimaryAction()
                return
            }
            commitInlineEditorsIfNeeded()
            if wasActivePress, let hit = chromeLayout.item(id: id), let action = hit.action {
                performChromeAction(action, from: hit.rect)
            }

        case .creatingSelection(let start, let moved):
            if isProvisional {
                isProvisional = false
                let minimum: Double = coordinator?.isDirectLongshotCapture == true ? 24 : 4
                guard moved, let selection, selection.width >= minimum, selection.height >= minimum,
                      let owner = ownerController, coordinator?.protectsOtherSource(from: self) == false else {
                    self.selection = nil
                    return
                }
                coordinator?.clearSelectionOnOtherScreens(except: owner)
                coordinator?.interact(with: self)
                owner.focusWindow()
            }
            if !moved {
                guard let candidate else { return }
                if windowPickerMode || coordinator?.canToggleWindowPickerWithSpace == true {
                    let defaultShadow = coordinator?.config.windowCaptureShadow ?? true
                    let includeShadow = event.modifierFlags.contains(.option) ? !defaultShadow : defaultShadow
                    captureAndPresentIsolatedWindow(candidate: candidate, includeShadow: includeShadow, picker: start.windowPickerMode)
                    return
                }
                selection = candidate.rect
            } else if let sel = selection, sel.width < 4 || sel.height < 4 {
                selection = nil
            }
            windowPickerBeforeSelection = start.windowPickerMode
            if coordinator?.isDirectOCRCapture == true, let sel = selection, sel.width >= 4, sel.height >= 4 {
                triggerOCR()
                return
            }
            if coordinator?.isDirectLongshotCapture == true, let sel = selection {
                if LongshotCrop.accepts(sel) {
                    triggerLongshot(forceAutoScroll: true, clickedWindow: moved ? nil : candidate)
                    return
                } else {
                    selection = nil
                    ToastHUD.show(
                        L10n.tr("选区过小", "Selection too small"),
                        kind: .warning,
                        detail: L10n.tr("请框选页面滚动区域", "Select the scrollable area of the page"),
                        above: window
                    )
                }
            }

        case .drawingNewAnnotation(_, let draftObjectID, let hitCandidateID):
            if activeTool != .number && draftObjectID == nil {
                // Click without drag inside selection -> select hit object (or deselect if blank)! (EDT-11)
                document.selectedID = hitCandidateID
            }

        default:
            break
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let coordinator else { return }
        defer { repaint() }
        coordinator.handleRightClick(on: self)
        refreshCursor(for: event)
    }

    fileprivate func handleRightClickDuringDrag() {
        switch dragOp {
        case .pressingToolbarItem:
            endDrag()
        case .creatingSelection(let start, _):
            endDrag()
            selection = start.selection
            windowPickerMode = start.windowPickerMode
        default:
            break // The left button still owns the edit.
        }
    }

    fileprivate func finishLocalRightClick() -> Bool {
        if hasInlineEditor {
            commitInlineEditorsIfNeeded()
        } else if colorPicker != nil {
            colorPicker = nil
        } else {
            return false
        }
        return true
    }

    override func scrollWheel(with event: NSEvent) {
        defer {
            if event.phase == .ended || event.momentumPhase == .ended { coordinator?.endPreferenceGesture?() }
        }
        guard coordinator?.phase == .editing else { return }
        defer { repaint() }
        coordinator?.interact(with: self)
        guard selection != nil, textEdit == nil else { return }
        let delta = abs(event.scrollingDeltaY) > 0.01 ? event.scrollingDeltaY : event.deltaY
        guard abs(delta) > 0.01 else { return }
        if entryState != nil { coordinator?.draftInputChanged() }
        let selected = document.selectedObject
        guard let tool = selected?.kind.toolbarTool ?? activeTool else { return }
        let parameter = tool.descriptor.wheel
        let direction = delta > 0 ? 1.0 : -1.0
        guard let selected else {
            setWheelDefault(parameter.step(wheelDefaults[parameter]!, by: direction), for: parameter)
            return
        }

        coordinator?.invalidateSelection()
        document.updateObject(id: selected.id, recordUndo: true) { object in
            let step = { (value: Double) -> Double in
                let next = parameter.step(value, by: direction)
                self.setWheelDefault(next, for: parameter)
                return next
            }
            switch object.kind {
            case .blur(let a, let b, let radius, let corner):
                object.kind = .blur(a: a, b: b, blurRadius: step(radius), cornerRadius: corner)
            case .text(let pos, let text, let size, let family, let bold, let italic, _, _, let wrap):
                object.kind = .text(pos: pos, text: text, fontSize: step(size), fontFamily: family,
                                    bold: bold, italic: italic, wrappingWidth: wrap)
            case .number(let center, let tip, let n, let size):
                object.kind = .number(center: center, tip: tip, number: n, fontSize: step(size))
            default:
                object.style.lineWidth = step(object.style.lineWidth)
            }
        }
    }

    private func setWheelDefault(_ value: Double, for parameter: WheelParameter) {
        wheelDefaults[parameter] = value
        coordinator?.mutateConfig { $0[keyPath: parameter.preference] = value }
    }

    // MARK: - Keyboard Shortcuts

    override func flagsChanged(with event: NSEvent) {
        coordinator?.refreshCursor(from: self, flags: event.modifierFlags)
    }

    fileprivate func acceptsPointerKey(_ key: CaptureSessionCoordinator.PointerKey) -> Bool {
        switch key {
        case .space: return selection != nil || coordinator?.canToggleWindowPickerWithSpace == true
        case .cycleWindow: return selection == nil && windowPickerMode
        case .copyColor: return selection == nil && screenSnapshot != nil
        }
    }

    fileprivate func performPointerKey(_ key: CaptureSessionCoordinator.PointerKey, at point: ASPoint, shift: Bool) {
        guard let coordinator else { return }
        if key == .space, selection == nil {
            cursorPoint = point
            hasPointerHover = true
            coordinator.invalidateSelection()
            windowPickerMode.toggle() // Resolves the new mode, not the old one.
            return
        }
        trackPointer(at: point)
        switch key {
        case .space: coordinator.spacePressed = true
        case .cycleWindow:
            guard windowHits.count > 1 else { return }
            coordinator.invalidateSelection()
            clickCandidate = nil
            windowDepthIndex += shift ? -1 : 1
            repaint()
        case .copyColor:
            coordinator.clearColorCopyConfirmation(on: self)
            guard let snapshot = screenSnapshot else { return }
            let (x, y) = magnifierPixel(at: cursorPoint, in: snapshot)
            guard let color = coordinator.colorSample(snapshot.cgImage, x: x, y: y)(x, y) else {
                if (shift || windowPickerMode) && !coordinator.protectsOtherSource(from: self) { coordinator.cancelSession() }
                return
            }
            let copied = shift ? color.rgbString : color.hexString
            let didCopy = coordinator.writeColorToClipboard(copied)
            if didCopy, !shift, !windowPickerMode, window?.isVisible == true {
                coordinator.confirmColorCopy(on: self)
                return
            }
            if didCopy, shift, coordinator.showsCompletionToast {
                ToastHUD.show(L10n.tr("已复制 \(copied)", "Copied \(copied)"), kind: .success, above: window)
            }
            if !coordinator.protectsOtherSource(from: self) { coordinator.cancelSession() }
        }
    }

    private func configuredShortcut(for event: NSEvent) -> (() -> Void)? {
        guard let cfg = coordinator?.config else { return nil }
        let binding = HotkeyBinding(keyCode: Int(event.keyCode), modifiers: HotkeyModifiers.fromNSEventFlags(event.modifierFlags))
        if !isWindowedPinAnnotation, binding == cfg.hotkeys.recapture { return triggerRecaptureSelfUI }
        guard selection != nil else { return nil }
        if !selectionLocked, binding == cfg.hotkeys.longshot { return { self.triggerLongshot() } }
        if binding == cfg.hotkeys.ocr { return triggerOCR }
        if coordinator?.isPinAnnotation != true, binding == cfg.hotkeys.pin { return triggerPinOutput }
        if let tool = AnnotationTool.allOrdered.first(where: { binding == cfg.toolKeys.binding(for: $0) }) {
            return { self.selectTool(tool) }
        }
        return nil
    }

    override func keyDown(with event: NSEvent) {
        guard ownerController != nil, coordinator?.phase == .editing else { return }
        var needsRepaint = true
        defer { if needsRepaint { repaint() } }
        if entryState != nil, Int(event.keyCode) != kVK_Escape { coordinator?.draftInputChanged() }
        if textEdit != nil || activeNumberField != nil {
            if Int(event.keyCode) == kVK_Escape, textEdit?.editor.textView.hasMarkedText() != true {
                cancelInlineEditors()
            }
            return
        }

        let shortcut = configuredShortcut(for: event)
        if coordinator?.routePointerKey(event, from: self, hasConfiguredShortcut: shortcut != nil) == true { return }
        if coordinator?.protectsOtherSource(from: self) == true {
            if Int(event.keyCode) == kVK_Escape { attemptCancel() }
            return
        }
        coordinator?.interact(with: self)
        let kc = Int(event.keyCode)
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let cmdOrCtrl = flags.contains(.command) || flags.contains(.control)
        let shift = flags.contains(.shift)
        defer {
            coordinator?.refreshCursor(from: self, flags: flags)
        }

        if let shortcut {
            shortcut()
            return
        }

        // Standard shortcuts
        if cmdOrCtrl {
            switch kc {
            case kVK_ANSI_C where selection != nil:
                finishPrimaryAction()
                return
            case kVK_ANSI_S where selection != nil:
                triggerSaveOutput(forceDialog: shift)
                return
            case kVK_ANSI_Z:
                if shift { performRedo() } else { performUndo() }
                return
            case kVK_ANSI_Y:
                performRedo()
                return
            default:
                break
            }
        }

        switch kc {
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if selection != nil { finishPrimaryAction() }
        case kVK_Escape:
            if colorPicker != nil {
                colorPicker = nil
            } else {
                attemptCancel()
            }
        case kVK_Delete, kVK_ForwardDelete:
            if document.selectedID != nil { coordinator?.invalidateSelection() }
            if document.deleteSelected() {
            } else if foregroundImage?.window != nil, document.isEmpty {
                foregroundImage = nil
                selection = nil
                selectionLocked = false
                activeTool = nil
                windowPickerMode = true
            }
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
            let step = shift ? 5.0 : 1.0
            let dx = kc == kVK_LeftArrow ? -step : (kc == kVK_RightArrow ? step : 0)
            let dy = kc == kVK_UpArrow ? -step : (kc == kVK_DownArrow ? step : 0)
            if let selected = document.selectedObject {
                guard let docSel = documentSelection else { return }
                let clamped = docSel.clampedTranslation(for: selected.controlBounds, dx: dx, dy: dy)
                guard clamped.dx != 0 || clamped.dy != 0 else {
                    needsRepaint = false
                    return
                }
                coordinator?.invalidateSelection()
                document.nudgeSelected(dx: clamped.dx, dy: clamped.dy, at: event.timestamp)
            } else if var sel = selection, !selectionLocked {
                if flags.contains(.option) {
                    // Option + Arrow: 1pt / 5pt precision width/height micro-resize
                    sel.width = max(8, min(Double(bounds.width) - sel.x, sel.width + dx))
                    sel.height = max(8, min(Double(bounds.height) - sel.y, sel.height + dy))
                } else {
                    sel.x = max(0, min(Double(bounds.width) - sel.width, sel.x + dx))
                    sel.y = max(0, min(Double(bounds.height) - sel.height, sel.y + dy))
                }
                selection = sel
            }
        default:
            break
        }
    }

    override func keyUp(with event: NSEvent) {
        if ownerController != nil, Int(event.keyCode) == kVK_Space {
            coordinator?.spacePressed = false
            coordinator?.refreshCursor(from: self, flags: event.modifierFlags)
        }
    }

    // MARK: - Tool, Color, Inline Text/Number & Output Actions

    private func performChromeAction(_ action: ChromeAction, from rect: CGRect) {
        switch action {
        case .tool(let tool): selectTool(tool)
        case .pin: triggerPinOutput()
        case .undo: performUndo()
        case .ocr: triggerOCR()
        case .cancel: attemptCancel()
        case .longshot: triggerLongshot()
        case .save: triggerSaveOutput(forceDialog: NSEvent.modifierFlags.contains(.option))
        case .copy: finishPrimaryAction()
        case .stroke(let width): selectLineWidthPreset(width)
        case .blur(let radius): selectBlurRadiusPreset(radius)
        case .fill: toggleFill()
        case .swatch(let index): selectColorSwatch(index)
        case .openPicker(let index): openColorPicker(for: index)
        case .font: popFontMenu(from: rect)
        case .bold: toggleBold()
        case .italic: toggleItalic()
        case .fontSize(let delta): stepFontSize(delta)
        case .none, .saturationValue, .hue, .quickColor: break
        }
    }

    private func selectTool(_ tool: AnnotationTool) {
        coordinator?.invalidateSelection()
        commitInlineEditorsIfNeeded()
        activeTool = (activeTool == tool) ? nil : tool
        document.selectedID = nil
        colorPicker = nil
        coordinator?.mutateConfig { $0.lastTool = tool }
    }

    private func selectLineWidthPreset(_ width: Double) {
        setWheelDefault(width, for: .line)
        if let selID = document.selectedID {
            document.updateObject(id: selID, recordUndo: true) { $0.style.lineWidth = width }
        }
    }

    private func selectBlurRadiusPreset(_ radius: Double) {
        setWheelDefault(radius, for: .blur)
        if let selID = document.selectedID {
            document.updateObject(id: selID, recordUndo: true) { obj in
                if case .blur(let a, let b, _, let cr) = obj.kind {
                    obj.kind = .blur(a: a, b: b, blurRadius: radius, cornerRadius: cr)
                }
            }
        }
    }

    private func selectColorSwatch(_ index: Int) {
        activeColorIndex = index
        coordinator?.mutateConfig { $0.activeColorIndex = index }
        let col = currentSwatchColor
        if let selID = document.selectedID {
            document.updateObject(id: selID, recordUndo: true) { $0.style.color = col }
        }
    }

    private func openColorPicker(for index: Int) {
        selectColorSwatch(index)
        let col = currentSwatchColor
        let hsv = ColorPalette.rgbToHSV(col)
        colorPicker = ChromeColorPicker(swatchIndex: index, hue: hsv.h, sat: hsv.s, val: hsv.v)
    }

    private func applyColorPickerSV(at pt: CGPoint, swatchIndex: Int) {
        guard var picker = colorPicker, let rect = chromeLayout.colorPickerGeometry?.svRect else { return }
        let s = max(0.0, min(1.0, Double((pt.x - rect.minX) / max(1, rect.width))))
        let v = max(0.0, min(1.0, 1.0 - Double((pt.y - rect.minY) / max(1, rect.height))))
        picker.sat = s
        picker.val = v
        colorPicker = picker
        let rgb = ColorPalette.hsvToRGB(h: picker.hue, s: s, v: v)
        applySwatchColor(rgb, at: swatchIndex)
    }

    private func applyColorPickerHue(at pt: CGPoint, swatchIndex: Int) {
        guard var picker = colorPicker, let rect = chromeLayout.colorPickerGeometry?.hueRect else { return }
        let h = max(0.0, min(359.9, Double((pt.x - rect.minX) / max(1, rect.width)) * 360.0))
        picker.hue = h
        colorPicker = picker
        let rgb = ColorPalette.hsvToRGB(h: h, s: picker.sat, v: picker.val)
        applySwatchColor(rgb, at: swatchIndex)
    }

    private func applySwatchColor(_ color: RGBAColor, at index: Int) {
        coordinator?.mutateConfig { cfg in
            if (0..<cfg.swatchColors.count).contains(index) {
                cfg.swatchColors[index] = color
            }
            cfg.activeColorIndex = index
        }
        if let selID = document.selectedID {
            document.updateObject(id: selID, recordUndo: false) { $0.style.color = color }
        }
    }

    private func toggleFill() {
        let newFill: Bool
        if let selID = document.selectedID, let selObj = document.selectedObject {
            switch selObj.kind {
            case .rect(_, _, _, let f), .ellipse(_, _, let f):
                newFill = !f
            default:
                newFill = !fillEnabled
            }
            fillEnabled = newFill
            document.updateObject(id: selID, recordUndo: true) { obj in
                switch obj.kind {
                case .rect(let a, let b, let r, _):
                    obj.kind = .rect(a: a, b: b, cornerRadius: r, filled: newFill)
                case .ellipse(let a, let b, _):
                    obj.kind = .ellipse(a: a, b: b, filled: newFill)
                default:
                    break
                }
            }
        } else {
            fillEnabled.toggle()
            newFill = fillEnabled
        }
        coordinator?.mutateConfig { $0.defaultFillEnabled = newFill }
    }

    private func performUndo() {
        commitInlineEditorsIfNeeded()
        guard document.canUndo else { return }
        coordinator?.invalidateSelection()
        document.undo()
        endDrag()
    }

    private func performRedo() {
        commitInlineEditorsIfNeeded()
        guard document.canRedo else { return }
        coordinator?.invalidateSelection()
        document.redo()
        endDrag()
    }

    // Text styling helpers
    private typealias TextTypography = (family: String, bold: Bool, italic: Bool, size: Double)

    private var currentEffectiveTextAttributes: TextTypography {
        if let selObj = document.selectedObject,
           case .text(_, _, let fs, let ff, let b, let i, _, _, _) = selObj.kind {
            return (ff, b, i, fs)
        }
        return (currentFontFamily, textBold, textItalic, currentFontSize)
    }

    private func popFontMenu(from rect: CGRect) {
        let menu = NSMenu(title: L10n.tr("字体", "Font"))
        let preferred = ["PingFang SC", "Helvetica Neue", "Menlo", "SF Pro Display", "Songti SC", "Kaiti SC", "Heiti SC", "Arial"]
        let allInstalled = NSFontManager.shared.availableFontFamilies
        var listed = preferred.filter { allInstalled.contains($0) }
        for f in allInstalled.prefix(35) where !listed.contains(f) {
            listed.append(f)
        }
        for fam in listed {
            let item = NSMenuItem(title: fam, action: #selector(onSelectFontFamily(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = fam
            if fam == currentEffectiveTextAttributes.family { item.state = .on }
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.maxY + 4), in: self)
    }

    @objc private func onSelectFontFamily(_ sender: NSMenuItem) {
        guard ownerController != nil, coordinator?.phase == .editing, let fam = sender.representedObject as? String else { return }
        coordinator?.invalidateSelection()
        currentFontFamily = fam
        coordinator?.mutateConfig { $0.defaultFontFamily = fam }
        updateSelectedTextTypography { $0.family = fam }
        repaint()
    }

    private func toggleBold() {
        let nextBold = !currentEffectiveTextAttributes.bold
        textBold = nextBold
        coordinator?.mutateConfig { $0.defaultFontBold = nextBold }
        updateSelectedTextTypography { $0.bold = nextBold }
    }

    private func toggleItalic() {
        let nextItalic = !currentEffectiveTextAttributes.italic
        textItalic = nextItalic
        coordinator?.mutateConfig { $0.defaultFontItalic = nextItalic }
        updateSelectedTextTypography { $0.italic = nextItalic }
    }

    private func stepFontSize(_ delta: Double) {
        let cur = currentEffectiveTextAttributes.size
        let next = max(10.0, min(96.0, cur + delta))
        setWheelDefault(next, for: .type)
        updateSelectedTextTypography { $0.size = next }
    }

    private func updateSelectedTextTypography(_ update: (inout TextTypography) -> Void) {
        guard let selID = document.selectedID else { return }
        document.updateObject(id: selID, recordUndo: true) { obj in
            if case .text(let pos, let txt, let fs, let ff, let b, let i, _, _, let wrap) = obj.kind {
                var typography: TextTypography = (family: ff, bold: b, italic: i, size: fs)
                update(&typography)
                obj.kind = .text(pos: pos, text: txt, fontSize: typography.size, fontFamily: typography.family,
                                 bold: typography.bold, italic: typography.italic, wrappingWidth: wrap)
            }
        }
    }

    private func beginInlineTextEdit(existingObject: AnnotationObject?, at point: ASPoint) {
        coordinator?.invalidateSelection()
        guard let selection else { return }
        let projection = documentProjection
        let fullImage = annotationImage?.projectedRect ?? selection
        let wrappingWidth = projection.documentRect(fullImage).maxX - point.x
        var object = existingObject ?? AnnotationObject(
            style: AnnotationStyle(color: currentSwatchColor, lineWidth: currentLineWidth),
            kind: .text(pos: point, text: "", fontSize: currentFontSize, fontFamily: currentFontFamily,
                        bold: textBold, italic: textItalic, measuredWidth: 0, measuredHeight: 0,
                        wrappingWidth: wrappingWidth)
        )
        guard case .text(let origin, let text, let size, let family, let bold, let italic, _, _, let wrap) = object.kind else {
            return
        }
        let font = AnnotationRenderer.resolveNSFont(family: family, size: size, bold: bold, italic: italic)
        let layout = AnnotationTextLayout(wrappingWidth: wrap)
        let isNew = existingObject == nil
        let caretOffsetY = isNew ? -Double(layout.defaultLineHeight(for: font)) / 2 : 0
        if isNew {
            object.translate(dx: 0, dy: caretOffsetY)
        }
        let textOrigin = projection.canvasPoint(origin.offset(dx: 0, dy: caretOffsetY))
        let editor = InlineAnnotationTextEditor(
            origin: textOrigin.cgPoint, clip: selection.cgRect, displayScale: projection.scale, layout: layout, text: text,
            font: font, color: object.style.color.nsColor
        )
        coordinator?.draftInputChanged()
        editor.onChange = { [weak coordinator] in coordinator?.draftInputChanged() }
        editor.onCancel = { [weak self] in self?.cancelInlineEditors() }
        coordinator?.spacePressed = false
        textEdit = TextEdit(editor: editor, object: object, isNew: isNew)
        document.selectedID = existingObject?.id
        addSubview(editor)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeFirstResponder(editor.textView)
        if existingObject != nil {
            let local = editor.textView.convert(projection.canvasPoint(point).cgPoint, from: self)
            let index = editor.textView.characterIndexForInsertion(at: local)
            editor.textView.setSelectedRange(NSRange(location: index, length: 0))
        }
    }

    private func beginInlineNumberEdit(for object: AnnotationObject) {
        coordinator?.invalidateSelection()
        commitInlineEditorsIfNeeded()
        guard case .number(let center, _, let n, _) = object.kind else { return }
        editingNumberObjectID = object.id

        let frame = documentProjection.canvasRect(ASRect(x: center.x - 28, y: center.y - 13, width: 56, height: 26))
        let tf = NSTextField(frame: frame.cgRect)
        tf.stringValue = "\(n)"
        tf.alignment = .center
        tf.font = .monospacedDigitSystemFont(ofSize: 13 * documentProjection.scale.height, weight: .bold)
        coordinator?.draftInputChanged()
        tf.delegate = self
        tf.target = self
        tf.action = #selector(onCommitNumberField(_:))
        coordinator?.spacePressed = false
        activeNumberField = tf
        addSubview(tf)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeFirstResponder(tf)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard coordinator?.isScreenCapture == true, control === activeNumberField,
              commandSelector == #selector(cancelOperation(_:)), !textView.hasMarkedText() else { return false }
        cancelInlineEditors()
        repaint()
        return true
    }

    func controlTextDidChange(_ notification: Notification) { coordinator?.draftInputChanged() }

    @objc private func onCommitNumberField(_ sender: NSTextField) {
        commitInlineEditorsIfNeeded()
        repaint()
        coordinator?.refreshCursor(from: self)
    }

    private func commitInlineEditorsIfNeeded() {
        if let edit = textEdit {
            closeTextEditor()
            commitTextEdit(edit)
        }

        if let nf = activeNumberField {
            let input = nf.stringValue.trimmingCharacters(in: .whitespaces)
            let id = editingNumberObjectID
            nf.removeFromSuperview()
            activeNumberField = nil
            editingNumberObjectID = nil
            window?.makeFirstResponder(self)
            if let id, !input.hasPrefix("-"), let v = Int(input), v >= 0 {
                document.updateObject(id: id, recordUndo: true) { obj in
                    if case .number(let c, let tip, _, let fs) = obj.kind {
                        obj.kind = .number(center: c, tip: tip, number: v, fontSize: fs)
                    }
                }
            }
        }
    }

    private func commitTextEdit(_ edit: TextEdit) {
        let content = edit.editor.textView.string
        if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !edit.isNew { document.deleteSelected() }
            return
        }
        var object = edit.object
        guard case .text(let origin, let previous, let size, let family, let bold, let italic, _, _, let wrap) = object.kind,
              content != previous else { return }
        object.kind = .text(pos: origin, text: content, fontSize: size, fontFamily: family, bold: bold, italic: italic,
                            wrappingWidth: wrap)
        if edit.isNew {
            document.add(object)
        } else {
            document.updateObject(id: object.id, recordUndo: true) { $0 = object }
        }
    }

    private func closeTextEditor() {
        guard let edit = textEdit else { return }
        window?.makeFirstResponder(self)
        edit.editor.removeFromSuperview()
        textEdit = nil
    }

    private func cancelInlineEditors() {
        coordinator?.draftInputChanged()
        closeTextEditor()
        activeNumberField?.removeFromSuperview()
        activeNumberField = nil
        editingNumberObjectID = nil
        window?.makeFirstResponder(self)
        repaint()
        coordinator?.refreshCursor(from: self)
    }

    // MARK: - Recapture Self UI (Shift+F1, CAP-8 / ADR 0031)

    private func triggerRecaptureSelfUI() {
        coordinator?.invalidateSelection()
        commitInlineEditorsIfNeeded()
        guard let bitmapRep = bitmapImageRepForCachingDisplay(in: bounds) else { warnPixelPreparation(); return }
        cacheDisplay(in: bounds, to: bitmapRep)
        guard let cg = bitmapRep.cgImage,
              coordinator?.makePixelSource(cg) != nil else {
            warnPixelPreparation()
            return
        }
        let frame = frameInGlobalAppKit
        loupeCache.clearGlass()
        coordinator?.clearPixelCache()
        source = .screen(CapturedScreenSnapshot(
            screen: screen,
            frameInGlobalAppKit: frame,
            frameTopDown: screenSnapshot?.frameTopDown ?? ASRect(x: 0, y: 0, width: frame.width, height: frame.height),
            cgImage: cg,
            backingScale: Double(cg.width) / max(1.0, Double(bounds.width)),
            windowsLocalTopDown: []
        ))
        scheduleBackdropPrebuild(for: cg)
        foregroundImage = nil
        entryState = nil
        firstBlurFrame = nil
        selection = nil
        selectionLocked = false
        windowPickerMode = false
        activeTool = nil
        document.clearAll()
        colorPicker = nil
        ToastHUD.show(L10n.tr("已重新抓屏", "Recaptured"), kind: .information, symbol: "arrow.clockwise", above: window)
        repaint()
    }

    private func captureAndPresentIsolatedWindow(candidate: WindowSnapCandidate, includeShadow: Bool, picker: Bool) {
        guard let snapshot = screenSnapshot, let coordinator else { return }
        let fallbackScale = snapshot.backingScale
        let screenW = Double(bounds.width)
        let screenH = Double(bounds.height)
        coordinator.requestWindow(on: self, windowID: candidate.windowID, scale: fallbackScale) { [weak self, weak coordinator] captured in
            guard let self, let coordinator else { return }
            guard let captured, let pixels = coordinator.makePixelSource(captured.image) else {
                ToastHUD.show(
                    L10n.tr("窗口捕获失败", "Window capture failed"),
                    kind: .warning,
                    detail: L10n.tr("重新点选窗口，或拖动框选屏幕区域", "Click the window again, or drag to select a screen area"),
                    above: window
                )
                return
            }

            let capturedCG = captured.image
            let logicalW = Double(capturedCG.width) / captured.scale
            let logicalH = Double(capturedCG.height) / captured.scale
            let maxDispW = max(32.0, screenW * 0.92)
            let maxDispH = max(32.0, screenH * 0.86)
            let fitRatio = min(1.0, min(maxDispW / max(1.0, logicalW), maxDispH / max(1.0, logicalH)))
            let dispW = max(1, (logicalW * fitRatio).rounded())
            let dispH = max(1, (logicalH * fitRatio).rounded())

            let targetX: Double
            let targetY: Double
            if fitRatio >= 0.999
                && candidate.unclippedRect.minX >= 0
                && candidate.unclippedRect.minY >= 0
                && candidate.unclippedRect.maxX <= screenW
                && candidate.unclippedRect.maxY <= screenH {
                targetX = candidate.unclippedRect.minX
                targetY = candidate.unclippedRect.minY
            } else {
                targetX = max(8.0, min(screenW - dispW - 8.0, candidate.rect.midX - dispW * 0.5)).rounded()
                targetY = max(8.0, min(screenH - dispH - 52.0, candidate.rect.midY - dispH * 0.5)).rounded()
            }

            let displayRect = ASRect(x: targetX, y: targetY, width: dispW, height: dispH)

            if let owner = self.ownerController {
                self.coordinator?.clearSelectionOnOtherScreens(except: owner)
            }
            self.document.clearAll()
                self.colorPicker = nil
            self.foregroundImage = AnnotationImage(
                pixels: pixels,
                pixelsPerPoint: CGSize(width: Double(capturedCG.width) / dispW, height: Double(capturedCG.height) / dispH),
                outputScale: captured.scale,
                window: (ownerName: candidate.ownerName, includeShadow: includeShadow)
            )
            self.windowPickerBeforeSelection = picker
            self.selection = displayRect
            self.selectionLocked = true
            self.repaint()
            self.coordinator?.refreshCursor(from: self)
        }
    }

    // MARK: - Baking Raw vs Output & Finalizing

    private var selectionCrop: AnnotationCrop? {
        guard let snapshot = screenSnapshot, let selection else { return nil }
        return AnnotationCrop(selection: selection, scale: snapshot.backingScale,
                              imageWidth: snapshot.cgImage.width, imageHeight: snapshot.cgImage.height)
    }

    private var selectionPixelOrigin: ASPoint { selectionCrop?.origin ?? ASPoint(0, 0) }

    private var selectionPixels: CGImage? {
        guard let crop = selectionCrop else { return nil }
        return screenSnapshot?.cgImage.cropping(to: crop.pixelRect)
    }

    private func cropRawSelectionImage() -> CGImage? {
        annotationImage?.cgImage ?? selectionPixels
    }

    private func independentPinCrop(_ crop: CGImage) -> CGImage? {
        if let snapshot = screenSnapshot, crop.width == snapshot.cgImage.width && crop.height == snapshot.cgImage.height {
            return crop
        }
        return coordinator?.copyCropPixels(crop)
    }

    fileprivate static func copyCropPixels(_ crop: CGImage) -> CGImage? {
        // A cropped CGImage keeps the source screenshot alive. Draw just the crop into its own bitmap.
        let colorSpace = crop.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = crop.bitmapInfo.intersection(.floatComponents).rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: nil, width: crop.width, height: crop.height, bitsPerComponent: crop.bitsPerComponent,
            bytesPerRow: 0, space: colorSpace, bitmapInfo: bitmapInfo
        ) else { return nil }
        context.setBlendMode(.copy)
        context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        return context.makeImage()
    }

    private func warnPixelPreparation() {
        ToastHUD.show(L10n.tr("无法生成选区图像，可重试", "Could not prepare selection. Try again."), kind: .warning, above: window)
    }

    private enum OutputPurpose {
        case flatImage, clipboard, pin
    }

    private func bakeCurrentSelectionOutput() -> CGImage? { prepareOutput(.flatImage)?.image }

    private func prepareOutput(_ purpose: OutputPurpose) -> PinAnnotationOutput? {
        document.endNudge()
        guard let coordinator, coordinator.phase == .editing else { return nil }
        let observe = purpose == .clipboard ? coordinator.observeCopyStep : nil
        observe?(.preparing)
        commitInlineEditorsIfNeeded()
        observe?(.committedEditors)
        // Successful copy immediately tears down the canvas. Keep repainting
        // for save/pin (which can keep editing) and for rejected copies.
        defer { if purpose != .clipboard { repaint() } }
        guard let selection = drawableSelection else { return nil }
        let fixed = annotationImage
        guard let raw = cropRawSelectionImage() else {
            if purpose == .pin || document.isEmpty { warnPixelPreparation() }
            return nil
        }
        observe?(.cropped)
        let scale = fixed?.pixelsPerPoint ?? CGSize(width: canvasBackingScale, height: canvasBackingScale)
        let rect = fixed?.projectedRect ?? selection
        let origin = fixed == nil ? selectionPixelOrigin : fixed?.pinProjection == nil ? ASPoint(rect.minX, rect.minY) : ASPoint(0, 0)

        if purpose == .pin {
            // Admit the pin before duplicating pixels or running the synchronous bake.
            if !coordinator.isPinAnnotation, coordinator.onCompletePin == nil, let canPrepare = coordinator.canPrepareNewPin {
                let stride = document.isEmpty && fixed != nil ? raw.bytesPerRow : 0
                guard canPrepare(PixelCost.bytes(width: raw.width, height: raw.height, stride: stride) ?? Int.max) else { return nil }
            }
            guard let base = outputBase(raw) else { warnPixelPreparation(); return nil }
            guard !document.isEmpty else { return PinAnnotationOutput(image: base, state: nil) }
            let snapshot = entryState == nil ? relativeSnapshot(origin: origin) : document.snapshot
            let committed = coordinator.pinBeingAnnotated
            let output: CGImage? = if let committed, snapshot.objects == entryState?.document.objects {
                committed.cgImage
            } else {
                bakeAnnotations(on: base, objects: snapshot.objects, origin: ASPoint(0, 0), pixelsPerPoint: scale)
            }
            guard let output else { return nil }
            var state = committed?.pinAnnotationState
            if state?.assetID == entryState?.assetID { state?.document = snapshot }
            else { state = nil }
            return PinAnnotationOutput(image: output, state: state ?? PinAnnotationState(baseImage: base, pixelsPerPoint: scale, document: snapshot))
        }

        let output: CGImage
        if document.isEmpty, !coordinator.isPinAnnotation {
            guard let base = outputBase(raw) else { warnPixelPreparation(); return nil }
            output = base
        } else {
            guard let baked = bakeAnnotations(on: raw, objects: document.objects, origin: origin, pixelsPerPoint: scale) else { return nil }
            output = baked
            observe?(.baked)
        }
        if let fixed, fixed.window?.includeShadow == true {
            return PinAnnotationOutput(image: coordinator.addWindowShadow(output, fixed.outputScale) ?? output, state: nil)
        }
        let state: PinAnnotationState?
        if purpose == .clipboard, !document.isEmpty, let base = outputBase(raw),
           base.width == output.width, base.height == output.height {
            state = PinAnnotationState(baseImage: base, pixelsPerPoint: scale, document: relativeSnapshot(origin: origin))
        } else {
            state = nil
        }
        return PinAnnotationOutput(image: output, state: state)
    }

    private func outputBase(_ raw: CGImage) -> CGImage? {
        annotationImage == nil ? independentPinCrop(raw) : raw
    }

    private func relativeSnapshot(origin: ASPoint) -> AnnotationDocument.Snapshot {
        document.snapshot.translated(by: ASPoint(-origin.x, -origin.y))
    }

    private func bakeAnnotations(on raw: CGImage, objects: [AnnotationObject], origin: ASPoint, pixelsPerPoint: CGSize) -> CGImage? {
        guard let image = coordinator?.bakeAnnotations(raw, objects, origin, pixelsPerPoint) else {
            ToastHUD.show(L10n.tr("标注未完整生成，未输出，可重试", "Annotations incomplete. Nothing exported. Try again."),
                          kind: .warning, above: window)
            return nil
        }
        return image
    }

    private var outputBackingScale: Double { annotationImage?.outputScale ?? canvasBackingScale }

    private func finishPrimaryAction() {
        guard let coordinator else { return }
        let purpose: OutputPurpose = coordinator.isPinAnnotation ? .pin : .clipboard
        guard let output = prepareOutput(purpose) else {
            if purpose == .clipboard { repaint() }
            return
        }
        if purpose == .clipboard { coordinator.observeCopyStep?(.prepared) }
        coordinator.finishPrimaryAction(output, scale: outputBackingScale, source: ownerController?.sourceID)
    }

    private func triggerSaveOutput(forceDialog: Bool = false) {
        guard let coordinator, let output = prepareOutput(coordinator.isPinAnnotation ? .pin : .flatImage) else { return }
        coordinator.finishWithSave(output, scale: outputBackingScale, forceDialog: forceDialog, source: ownerController?.sourceID)
    }

    func triggerPinOutput() {
        guard let sel = selection, let output = prepareOutput(.pin) else { return }
        let origin = outputAnchor(ASPoint(sel.minX, sel.maxY))
        coordinator?.finishWithPin(output, scale: outputBackingScale, appKitOrigin: origin)
    }

    private func outputAnchor(_ point: ASPoint) -> CGPoint? {
        window?.convertPoint(toScreen: convert(point.cgPoint, to: nil))
    }

    private func triggerOCR() {
        document.endNudge()
        guard let coordinator, let sel = selection else { return }
        // OCR on ordinary captures still receives the unannotated selection.
        let image = coordinator.isPinAnnotation ? bakeCurrentSelectionOutput() : cropRawSelectionImage().flatMap(outputBase)
        guard let image else { return }
        coordinator.finishWithOCR(image: image, anchorScreenPoint: outputAnchor(ASPoint(sel.midX, sel.midY)), source: ownerController?.sourceID)
    }

    private func triggerLongshot(forceAutoScroll: Bool = false, clickedWindow: WindowSnapCandidate? = nil) {
        guard let snapshot = screenSnapshot else { return }
        guard let sel = selection, LongshotCrop.accepts(sel) else {
            ToastHUD.show(
                L10n.tr("选区过小", "Selection too small"),
                kind: .warning,
                detail: L10n.tr("放大选区后再试长截图", "Enlarge the selection, then try Longshot again"),
                above: window
            )
            return
        }
        let pxRect = LongshotCrop.pixels(sel.cgRect, scale: snapshot.backingScale)
        guard let initialCrop = coordinator?.readPixels(snapshot.pixels, pxRect) else { warnPixelPreparation(); return }
        let center = ASPoint(sel.midX, sel.midY)
        let window = clickedWindow ?? snapshot.windowsLocalTopDown.first { $0.rect.contains(center) }
        coordinator?.finishIntoLongshot(
            screen: snapshot.screen,
            viewportTopDown: sel,
            initialCrop: initialCrop,
            targetWindow: window,
            forceAutoScroll: forceAutoScroll
        )
    }

    private func attemptCancel() { coordinator?.attemptDiscard(on: self) }

    // MARK: - Geometry Helpers

    private func computeResizedRect(
        initial: ASRect,
        handle: ResizeHandle,
        to rawPt: ASPoint,
        proportional: Bool,
        within bounds: ASRect? = nil
    ) -> ASRect {
        let pt = bounds.map { rawPt.clamped(to: $0) } ?? rawPt
        var x0 = initial.minX
        var y0 = initial.minY
        var x1 = initial.maxX
        var y1 = initial.maxY

        switch handle {
        case .topLeft:     x0 = pt.x; y0 = pt.y
        case .top:         y0 = pt.y
        case .topRight:    x1 = pt.x; y0 = pt.y
        case .right:       x1 = pt.x
        case .bottomRight: x1 = pt.x; y1 = pt.y
        case .bottom:      y1 = pt.y
        case .bottomLeft:  x0 = pt.x; y1 = pt.y
        case .left:        x0 = pt.x
        }

        if proportional, initial.width > 1 && initial.height > 1 {
            let aspect = initial.width / initial.height
            let w = abs(x1 - x0)
            let h = abs(y1 - y0)
            let movesLeft = handle == .topLeft || handle == .bottomLeft || handle == .left
            let movesTop = handle == .topLeft || handle == .topRight || handle == .top
            let anchorX = movesLeft ? x1 : x0
            let anchorY = movesTop ? y1 : y0
            let signX: Double = movesLeft ? (x1 >= x0 ? -1 : 1) : (x1 >= x0 ? 1 : -1)
            let signY: Double = movesTop ? (y1 >= y0 ? -1 : 1) : (y1 >= y0 ? 1 : -1)
            var targetW: Double
            var targetH: Double
            if w / max(1, h) > aspect {
                targetW = w
                targetH = w / aspect
            } else {
                targetW = h * aspect
                targetH = h
            }
            if let bounds {
                let availW = max(0, signX > 0 ? bounds.maxX - anchorX : anchorX - bounds.minX)
                let availH = max(0, signY > 0 ? bounds.maxY - anchorY : anchorY - bounds.minY)
                let maxH = min(availH, availW / aspect)
                let maxW = min(availW, maxH * aspect)
                if targetW > maxW || targetH > maxH {
                    targetW = maxW
                    targetH = maxH
                }
            }
            let movedX = bounds.map { max($0.minX, min($0.maxX, anchorX + signX * targetW)) } ?? (anchorX + signX * targetW)
            let movedY = bounds.map { max($0.minY, min($0.maxY, anchorY + signY * targetH)) } ?? (anchorY + signY * targetH)
            if movesLeft { x0 = movedX } else { x1 = movedX }
            if movesTop { y0 = movedY } else { y1 = movedY }
        }
        return ASRect.between(ASPoint(x0, y0), ASPoint(x1, y1))
    }
}

private extension CGContext {
    func stroke(_ path: CGPath, color: CGColor, width: CGFloat) {
        addPath(path)
        setStrokeColor(color)
        setLineWidth(width)
        strokePath()
    }

    func fill(_ path: CGPath, color: CGColor) {
        addPath(path)
        setFillColor(color)
        fillPath()
    }

    func fill(_ rect: CGRect, color: CGColor) {
        setFillColor(color)
        fill(rect)
    }

    func fillEllipse(in rect: CGRect, color: CGColor) {
        setFillColor(color)
        fillEllipse(in: rect)
    }

    func stroke(_ rect: CGRect, color: CGColor, width: CGFloat) {
        setStrokeColor(color)
        setLineWidth(width)
        stroke(rect)
    }

    func strokeEllipse(in rect: CGRect, color: CGColor, width: CGFloat) {
        setStrokeColor(color)
        setLineWidth(width)
        strokeEllipse(in: rect)
    }
}

private extension ASRect {
    func clampedToBounds(width: Double, height: Double) -> ASRect {
        let x0 = max(0, min(width, minX))
        let y0 = max(0, min(height, minY))
        let x1 = max(x0, min(width, maxX))
        let y1 = max(y0, min(height, maxY))
        return ASRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }
}

extension HotkeyModifiers {
    static func fromNSEventFlags(_ flags: NSEvent.ModifierFlags) -> HotkeyModifiers {
        var m: HotkeyModifiers = []
        if flags.contains(.command) { m.insert(.command) }
        if flags.contains(.control) { m.insert(.control) }
        if flags.contains(.option)  { m.insert(.option) }
        if flags.contains(.shift)   { m.insert(.shift) }
        return m
    }
}
