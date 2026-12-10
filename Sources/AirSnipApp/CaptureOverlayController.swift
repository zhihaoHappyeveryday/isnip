import AppKit
import Carbon
import CoreGraphics
import CoreText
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

            ctx.addPath(p)
            ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1))
            ctx.fillPath()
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
        if phase == .editing, refocusDraft { draft?.focusWindow() }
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
            self.noticeCanvas?.needsDisplay = true
            self.noticeCanvas = nil
        }
        noticeCanvas = canvas
        canvas.needsDisplay = true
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

    func exportToolbarVerificationPreviews() {
        screenControllers.first?.canvasView.exportVerificationPreviews()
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
    }

    @objc private func menuTrackingChanged(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        let id = ObjectIdentifier(menu)
        if notification.name == NSMenu.didBeginTrackingNotification {
            trackingMenus.insert(id)
            spacePressed = false
        } else {
            trackingMenus.remove(id)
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
        let target: PointerTarget?
        let timestamp: TimeInterval
    }

    private func samplePointer() -> PointerSample {
        let timestamp = ProcessInfo.processInfo.systemUptime
        return PointerSample(target: overlay(at: pointerLocation()), timestamp: timestamp)
    }

    private func ownsPointer(_ target: PointerTarget) -> Bool {
        phase == .editing && NSApp.modalWindow == nil && trackingMenus.isEmpty
            && RunLoop.current.currentMode != .eventTracking && target.controller.panel.isVisible
            && target.controller.panel.attachedSheet == nil && target.controller.canvasView.ownsCursor(at: target.point)
    }

    private var draggingCanvas: OverlayCanvasView? {
        screenControllers.first { $0.panel.isVisible && $0.canvasView.dragCursor != nil }?.canvasView
    }

    /// The event has already been routed. Never sample the pointer or traverse screens here.
    private func applyCursor(to sample: PointerSample, at eventPoint: ASPoint? = nil,
                             flags: NSEvent.ModifierFlags, updateHover: Bool = true) {
        guard let target = sample.target, ownsPointer(target) else { setHoverTarget(nil); return }
        let canvas = target.controller.canvasView
        setHoverTarget(canvas, sampledAt: sample.timestamp)
        let point = eventPoint ?? target.point
        let drag = draggingCanvas?.dragCursor
        if updateHover, drag == nil { canvas.trackPointer(at: point) }
        if NSApp.isActive { (drag ?? canvas.hoverCursor(at: point, flags: flags)).set() }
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
    }

    func finishPrimaryAction(image: CGImage, scale: Double, source: CGDirectDisplayID? = nil) {
        finishPrimaryAction(PinAnnotationOutput(image: image, state: nil), scale: scale, source: source)
    }

    fileprivate func finishPrimaryAction(_ output: PinAnnotationOutput, scale: Double, source: CGDirectDisplayID?) {
        guard phase == .editing else { return }
        outputDisplayID = source ?? interactionCanvas?.ownerController?.sourceID
        let edited = pinBeingAnnotated
        closeAllWindows()
        if let pin = edited {
            applyAnnotation(output, to: pin)
        } else {
            copyOutput?(output, scale)
        }
        onSessionEnded?()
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
            closeAllWindows()
            if let pin = edited { applyAnnotation(PinAnnotationOutput(image: image, state: annotationState), to: pin) }
            didSave?(outcome)
            onSessionEnded?()
        } else {
            reconcileDisplays()
            phase = .editing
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
        closeAllWindows()
        if let reserved {
            reserved.show()
            reserved.scheduleBaseImageCompression()
        }
        if let pin = edited {
            applyAnnotation(output, to: pin)
        } else {
            onCompletePin?(output.image, scale, appKitOrigin)
        }
        onSessionEnded?()
    }

    private func applyAnnotation(_ output: PinAnnotationOutput, to pin: PinWindowController) {
        pin.finishAnnotation(output, preserveGeometry: presentation.windowedToolbarScale != nil)
    }

    func finishWithOCR(image: CGImage, anchorScreenPoint: NSPoint?, source: CGDirectDisplayID? = nil) {
        guard phase == .editing else { return }
        outputDisplayID = source ?? interactionCanvas?.ownerController?.sourceID
        let pin = pinBeingAnnotated
        closeAllWindows()
        pin?.finishAnnotation()
        onStartOCR?(image, anchorScreenPoint)
        onSessionEnded?()
    }

    func finishIntoLongshot(
        screen: NSScreen,
        viewportTopDown: ASRect,
        initialCrop: PixelBufferRGBA,
        targetWindow: WindowSnapCandidate?,
        forceAutoScroll: Bool = false
    ) {
        guard phase == .editing else { return }
        closeAllWindows()
        onStartLongshot?(screen, viewportTopDown, initialCrop, targetWindow, forceAutoScroll)
        onSessionEnded?()
    }

    public func cancelSession() {
        guard phase != .terminated else { return }
        let pin = pinBeingAnnotated
        closeAllWindows()
        pin?.finishAnnotation()
        onSessionEnded?()
    }

    func closeWithAllPins() {
        guard phase != .terminated, isPinAnnotation else { return }
        closeAllWindows()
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
        canvasView.needsDisplay = true
    }

    func show() {
        guard available else { return }
        panel.orderFrontRegardless()
        canvasView.displayCursorHitRegions()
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

@MainActor
final class OverlayCanvasView: NSView, NSTextFieldDelegate {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    weak var ownerController: OverlayScreenController?
    weak var coordinator: CaptureSessionCoordinator?
    private let presentation: OverlayPresentation
    private var isWindowedPinAnnotation: Bool {
        if case .windowedPin = presentation { return true }
        return false
    }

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
        didSet { if windowPickerMode != oldValue { resetWindowHits() } }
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
    private var effectiveDepth: Int {
        guard !windowHits.isEmpty else { return 0 }
        return (windowDepthIndex % windowHits.count + windowHits.count) % windowHits.count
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
    private var hoverPreviewDrawRect = CGRect.null
    fileprivate var showsColorCopyConfirmation = false {
        didSet { if showsColorCopyConfirmation != oldValue { needsDisplay = true } }
    }

    private let document: AnnotationDocument
    private var entryState: PinAnnotationEntry?
    private var firstBlurFrame: CGImage?
    private var activeTool: AnnotationTool? = nil
    private var activeColorIndex: Int
    private var fillEnabled: Bool = false
    private var currentLineWidth: Double
    private var currentBlurRadius: Double
    private var currentFontSize: Double
    private var currentNumberFontSize: Double = 20.0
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
        case adjustingCurveControl(id: UUID, controlIndex: Int)
        case adjustingColorSV(swatchIndex: Int)
        case adjustingColorHue(swatchIndex: Int)
        case pressingToolbarItem(id: String)
    }

    private var dragOp: DragOperation = .none
    private var spacePressed: Bool { coordinator?.spacePressed == true }

    // Toolbar hit regions (recomputed each draw)
    struct ToolbarHitItem {
        let id: String
        let rect: CGRect
        let tooltip: String
        let action: () -> Void
        let doubleClickAction: (() -> Void)?
    }
    private var toolbarHitItems: [ToolbarHitItem] = []
    private var mainToolbarRect: CGRect = .zero
    private var secondRowRect: CGRect = .zero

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
    private var tooltipDrawRect = CGRect.null
    private var activeTooltip: (text: String, anchorRect: CGRect)?
    private var tooltipTask: Task<Void, Never>?

    // Custom HSV Color Picker Popover (EDT-7: double-click swatch)
    private struct ColorPickerState {
        var swatchIndex: Int
        var hue: Double
        var sat: Double
        var val: Double
        var panelRect: CGRect = .zero
        var svRect: CGRect = .zero
        var hueRect: CGRect = .zero
        var quickRects: [(CGRect, RGBAColor)] = []
    }
    fileprivate var hasOpenColorPicker: Bool { colorPicker != nil }
    private var colorPicker: ColorPickerState?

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

    // Cached full-screen Gaussian-approximated backdrop for 120Hz Liquid Glass translucency
    private var blurredBackdropCGImage: CGImage?
    private func backdrop() -> CGImage? {
        if let blurredBackdropCGImage { return blurredBackdropCGImage }
        guard let snapshot = screenSnapshot else { return nil }
        let srcW = snapshot.cgImage.width
        let srcH = snapshot.cgImage.height
        let dsW = max(64, srcW / 4)
        let dsH = max(64, srcH / 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var buf = [UInt8](repeating: 0, count: dsW * dsH * 4)
        guard let ctx = CGContext(
            data: &buf,
            width: dsW,
            height: dsH,
            bitsPerComponent: 8,
            bytesPerRow: dsW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(snapshot.cgImage, in: CGRect(x: 0, y: 0, width: dsW, height: dsH))
        let downsampled = PixelBufferRGBA(width: dsW, height: dsH, rgba: buf)
        blurredBackdropCGImage = BoxBlurEngine.blur(downsampled, radius: 10).makeCGImage()
        return blurredBackdropCGImage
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
        self.activeTool = nil
        self.activeColorIndex = cfg.toolbar.settleColorIndex(cfg.activeColorIndex)
        self.fillEnabled = cfg.defaultFillEnabled
        self.currentLineWidth = cfg.defaultLineWidth
        self.currentBlurRadius = cfg.defaultBlurRadius
        self.currentFontSize = cfg.defaultFontSize
        self.currentNumberFontSize = cfg.defaultNumberFontSize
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
        coordinator?.refreshCursor(from: self)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        isWindowedPinAnnotation || super.acceptsFirstMouse(for: event)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if let textEdit, hit === textEdit.editor.textView {
            let local = convert(point, from: superview)
            if toolbarHitItems.contains(where: { $0.rect.contains(local) }) { return self }
        }
        return hit
    }

    fileprivate func ownsCursor(at point: ASPoint) -> Bool {
        let location = point.cgPoint
        if isWindowedPinAnnotation, selection?.contains(point) != true,
           !mainToolbarRect.contains(location), !secondRowRect.contains(location),
           colorPicker?.panelRect.contains(location) != true {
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
        if isProvisional { selection = nil; isProvisional = false; needsDisplay = true }
        clickCandidate = nil
        document.endGesture()
        dragOp = .none
        if pressedItemID != nil {
            pressedItemID = nil
            needsDisplay = true
        }
    }

    fileprivate func displayCursorHitRegions() {
        // Toolbar and color-picker hit regions are produced by the draw pass.
        // Finish it at interaction boundaries that can change their layout.
        guard selection != nil, let window, window.isVisible else { return }
        window.displayIfNeeded()
        // Layer-backed AppKit views can defer draw(_:) even after the window's display pass.
        layer?.displayIfNeeded()
    }

    fileprivate func releaseResources() {
        cancelInlineEditors()
        endDrag()
        clearTransientHover()
        foregroundImage = nil
        source = .released
        entryState = nil
        firstBlurFrame = nil
        document.clearAll()
        blurredBackdropCGImage = nil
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
        toolbarHitItems.removeAll()
        document.clearAll()
        colorPicker = nil
        needsDisplay = true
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
        toolbarHitItems.first { $0.id == id }?.rect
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
        self.activeTool = nil
        self.colorPicker = nil
        self.needsDisplay = true
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: rep)
        return ToolbarVerificationSample(
            buttons: toolbarHitItems.map { (id: $0.id, rect: $0.rect) },
            hasSecondaryBar: secondRowRect != .zero
        )
    }

    func exportVerificationPreviews() {
        guard let selection else { return }
        let environment = ProcessInfo.processInfo.environment
        func writePreview(to url: URL, computeRect: () -> CGRect) {
            guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return }
            cacheDisplay(in: bounds, to: rep)
            guard let fullCG = rep.cgImage else { return }
            let scale = CGFloat(fullCG.width) / max(1, bounds.width)
            let clamped = computeRect().intersection(bounds)
            let pxRect = CGRect(
                x: (clamped.minX * scale).rounded(),
                y: (clamped.minY * scale).rounded(),
                width: max(1, (clamped.width * scale).rounded()),
                height: max(1, (clamped.height * scale).rounded())
            )
            if let sub = fullCG.cropping(to: pxRect),
               let png = NSBitmapImageRep(cgImage: sub).representation(using: .png, properties: [:]) {
                try? png.write(to: url)
            }
        }
        if let path = environment["AIRSNIP_SMOKE_PREVIEW_PNG"], mainToolbarRect != .zero {
            writePreview(to: URL(fileURLWithPath: path)) {
                mainToolbarRect.insetBy(dx: -18, dy: -26)
            }
        }
        guard let dirPath = environment["AIRSNIP_SMOKE_PREVIEW_DIR"] else { return }
        let dirURL = URL(fileURLWithPath: dirPath)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        func dumpRegion(_ name: String, computeRect: () -> CGRect) {
            writePreview(to: dirURL.appendingPathComponent(name), computeRect: computeRect)
        }

        // 1. Selection corner + dimension pill + main bar
        dumpRegion("01_selection_and_toolbar_light.png") {
            selection.cgRect.union(mainToolbarRect).insetBy(dx: -24, dy: -32)
        }

        // 2. Rect tool active -> callout popover with stroke dots + fill + circular swatches
        selectTool(.rect)
        dumpRegion("02_rect_subbar_light.png") {
            mainToolbarRect.union(secondRowRect).insetBy(dx: -18, dy: -16)
        }

        // 3. Double-click swatch -> smooth HSV color picker popover
        openColorPicker(for: activeColorIndex, anchorRect: secondRowRect)
        dumpRegion("03_color_picker_light.png") {
            let pRect = colorPicker?.panelRect ?? .zero
            return mainToolbarRect.union(secondRowRect).union(pRect).insetBy(dx: -18, dy: -16)
        }
        colorPicker = nil

        // 4. Text tool active -> typography callout popover
        selectTool(.text)
        dumpRegion("04_text_subbar_light.png") {
            mainToolbarRect.union(secondRowRect).insetBy(dx: -18, dy: -16)
        }

        // 5. Dark mode toolbar
        let prevTheme = coordinator?.config.theme ?? .follow
        coordinator?.mutateConfig { $0.theme = .dark }
        activeTool = nil
        needsDisplay = true
        dumpRegion("05_toolbar_dark.png") {
            mainToolbarRect.insetBy(dx: -18, dy: -22)
        }
        coordinator?.mutateConfig { $0.theme = prevTheme }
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

    // MARK: - Pixel Snapping & Frosted Glass Material Helpers

    private func pixelSnap(_ value: CGFloat, lineWidth: CGFloat) -> CGFloat {
        let s = CGFloat(max(1.0, canvasBackingScale))
        let pxW = max(1, Int((lineWidth * s).rounded()))
        if pxW % 2 == 0 {
            return (value * s).rounded() / s
        } else {
            return (floor(value * s) + 0.5) / s
        }
    }

    private func pixelSnapRect(_ rect: CGRect, lineWidth: CGFloat) -> CGRect {
        let x0 = pixelSnap(rect.minX, lineWidth: lineWidth)
        let y0 = pixelSnap(rect.minY, lineWidth: lineWidth)
        let x1 = pixelSnap(rect.maxX, lineWidth: lineWidth)
        let y1 = pixelSnap(rect.maxY, lineWidth: lineWidth)
        return CGRect(x: x0, y: y0, width: max(1, x1 - x0), height: max(1, y1 - y0))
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

    private func drawFrostedMaterial(
        in ctx: CGContext,
        path: CGPath,
        sampleRect: CGRect,
        dark: Bool,
        shadowOffsetY: CGFloat = 3.5,
        shadowBlur: CGFloat = 16.0,
        shadowAlpha: CGFloat = 0.22
    ) {
        let _ = sampleRect
        let bbox = path.boundingBoxOfPath
        let solidShadowFill = dark
            ? CGColor(srgbRed: 0.11, green: 0.12, blue: 0.14, alpha: 1.0)
            : CGColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 1.0)

        // A shadow drawn into the pin panel would intercept clicks outside the toolbar.
        if !isWindowedPinAnnotation {
            // 1. Dual physical shadow (ambient + crisp contact shadow) clipped OUTSIDE the glass body
            ctx.saveGState()
            let outside = CGMutablePath()
            outside.addRect(bounds)
            outside.addPath(path)
            ctx.addPath(outside)
            ctx.clip(using: .evenOdd)

            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: shadowOffsetY),
                blur: shadowBlur,
                color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: shadowAlpha)
            )
            ctx.addPath(path)
            ctx.setFillColor(solidShadowFill)
            ctx.fillPath()
            ctx.restoreGState()

            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: 1.0),
                blur: 2.5,
                color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: dark ? 0.28 : 0.12)
            )
            ctx.addPath(path)
            ctx.setFillColor(solidShadowFill)
            ctx.fillPath()
            ctx.restoreGState()
            ctx.restoreGState()
        }

        // 2. Real underlying screen optical blur + vertical Liquid Glass tint wash
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()

        if let blurCG = backdrop() {
            ctx.saveGState()
            ctx.interpolationQuality = .high
            ctx.translateBy(x: 0, y: bounds.height)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(blurCG, in: CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height))
            ctx.restoreGState()
        }

        let glassFill = dark
            ? CGColor(srgbRed: 0.110, green: 0.110, blue: 0.125, alpha: 0.95)
            : CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)
        ctx.setFillColor(glassFill)
        ctx.fill(bbox)
        ctx.restoreGState()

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

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        if dirtyRect.contains(hoverPreviewDrawRect) { hoverPreviewDrawRect = .null }

        if let snapshot = screenSnapshot {
            // 1. Draw frozen full-screen background upright in flipped coordinates
            ctx.saveGState()
            ctx.translateBy(x: 0, y: bounds.height)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(snapshot.cgImage, in: CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height))
            ctx.restoreGState()
        } else {
            ctx.clear(dirtyRect)
        }

        if let sel = drawableSelection {
            let visibleObjects = if let textEdit, !textEdit.isNew {
                document.objects.filter { $0.id != textEdit.object.id }
            } else {
                document.objects
            }
            let preview = coordinator?.preview(for: self)
            let documentClip = documentProjection.documentRect(sel)
            preview?.beginFrame(selection: documentClip, objects: visibleObjects,
                                transform: documentProjection.transform.concatenating(ctx.ctm))
            defer { preview?.endFrame() }
            if let image = annotationImage {
                let projected = image.projectedRect ?? sel
                let firstFrame = pendingCommittedPreview(in: ctx, image: image, documentClip: documentClip, preview: preview)
                let r = projected.cgRect
                if isWindowedPinAnnotation {
                    // Transparent parts of the pin still need to receive drawing gestures.
                    ctx.setFillColor(CGColor(gray: 0, alpha: 0.02))
                    ctx.fill(sel.cgRect)
                } else if screenSnapshot == nil {
                    ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.13, blue: 0.15, alpha: 1))
                    ctx.fill(bounds)
                } else {
                    ctx.setFillColor(CGColor(srgbRed: 0.06, green: 0.07, blue: 0.09, alpha: 0.62))
                    ctx.fill(bounds)
                }
                ctx.saveGState()
                if projected != sel { ctx.clip(to: sel.cgRect) }
                if image.window?.includeShadow == true {
                    ctx.setShadow(
                        offset: CGSize(width: 0, height: 10.0),
                        blur: 26.0,
                        color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.42)
                    )
                }
                ctx.translateBy(x: r.minX, y: r.maxY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.interpolationQuality = .high
                (firstFrame ?? image.cgImage).drawVisibleRegion(
                    in: ctx,
                    projectedTo: CGRect(origin: .zero, size: r.size),
                    clippedTo: CGRect(x: sel.minX - r.minX, y: r.maxY - sel.maxY, width: sel.width, height: sel.height)
                )
                ctx.restoreGState()

                if firstFrame == nil {
                    ctx.saveGState()
                    ctx.concatenate(documentProjection.transform)
                    AnnotationRenderer.drawAnnotations(
                        in: ctx,
                        objects: visibleObjects,
                        source: image.pixels,
                        rawOrigin: image.pinProjection == nil ? ASPoint(projected.minX, projected.minY) : ASPoint(0, 0),
                        pixelsPerPoint: image.pixelsPerPoint,
                        clipBounds: documentClip, preview: preview
                    )
                    ctx.restoreGState()
                }

                drawSelectionFrameAndHandles(in: ctx, selection: sel)
                drawSelectedAnnotationFrame(in: ctx, selection: sel)

                if !isWindowedPinAnnotation {
                    let shadowTag = image.window?.includeShadow == false ? L10n.tr(" · 无阴影", " · No Shadow") : ""
                    let ownerName = image.window?.ownerName ?? ""
                    let dimensions = "\(image.cgImage.width) × \(image.cgImage.height)\(shadowTag)"
                    let pillText = ownerName.isEmpty ? dimensions : "\(ownerName) · \(dimensions)"
                    drawDimensionPill(in: ctx, selection: sel, text: pillText)
                }
            } else if let snapshot = screenSnapshot {
                // 2. Dim outside selection
                ctx.saveGState()
                let dimPath = CGMutablePath()
                dimPath.addRect(bounds)
                dimPath.addRect(sel.cgRect)
                ctx.addPath(dimPath)
                ctx.clip(using: .evenOdd)
                ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45))
                ctx.fill(bounds)
                ctx.restoreGState()

                // 3. Draw annotations clipped inside selection
                AnnotationRenderer.drawAnnotations(
                    in: ctx,
                    objects: visibleObjects,
                    source: visibleObjects.contains(where: { if case .blur = $0.kind { return true }; return false })
                        ? selectionPixels.map(ImagePixelSource.init) : nil,
                    rawOrigin: selectionPixelOrigin,
                    pixelScale: snapshot.backingScale,
                    clipBounds: sel, preview: preview
                )

                // 4. Precision 1px pixel-snapped selection border & 8 circular control knots
                drawSelectionFrameAndHandles(in: ctx, selection: sel)

                // 5. Selected annotation gizmos
                drawSelectedAnnotationFrame(in: ctx, selection: sel)

                // 6. Frosted pixel dimension pill at top-left of selection
                let pxW = max(1, Int((sel.width * snapshot.backingScale).rounded()))
                let pxH = max(1, Int((sel.height * snapshot.backingScale).rounded()))
                drawDimensionPill(in: ctx, selection: sel, text: "\(pxW) × \(pxH)")
            }

            // 7. Floating annotation toolbar + optional style sub-bar + color picker + tooltip
            if case .creatingSelection = dragOp {
                toolbarHitItems.removeAll()
                // Show precision pixel loupe while actively dragging/resizing selection!
                drawMagnifierHUD(in: ctx, at: cursorPoint)
            } else if case .resizingSelection = dragOp {
                toolbarHitItems.removeAll()
                drawMagnifierHUD(in: ctx, at: cursorPoint)
            } else {
                drawFloatingToolbar(in: ctx, selection: sel)
                if colorPicker != nil {
                    drawColorPickerPopover(in: ctx)
                }
                if let tip = activeTooltip {
                    drawTooltipBubble(in: ctx, text: tip.text, anchor: tip.anchorRect)
                }
            }
        } else if let snapshot = screenSnapshot {
            toolbarHitItems.removeAll()
            // Unselected state: keep frozen screen completely still at 100% original brightness;
            // only dim outside a hovered window when window-snap or windowPickerMode highlights one.
            if let cand = hoveredWindowCandidate, (windowPickerMode || coordinator?.config.windowSnap == true) {
                hoverPreviewDrawRect = bounds
                let winRect = cand.rect
                let radius: CGFloat = windowPickerMode ? 10.0 : 0.0
                let highlightPath = radius > 0
                    ? CGPath(roundedRect: winRect.cgRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
                    : CGPath(rect: winRect.cgRect, transform: nil)

                ctx.saveGState()
                let dimPath = CGMutablePath()
                dimPath.addRect(bounds)
                dimPath.addPath(highlightPath)
                ctx.addPath(dimPath)
                ctx.clip(using: .evenOdd)
                ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: windowPickerMode ? 0.36 : 0.26))
                ctx.fill(bounds)
                ctx.restoreGState()

                let snapped = pixelSnapRect(winRect.cgRect, lineWidth: windowPickerMode ? 2.0 : 1.5)
                let strokePath = radius > 0
                    ? CGPath(roundedRect: snapped, cornerWidth: radius, cornerHeight: radius, transform: nil)
                    : CGPath(rect: snapped, transform: nil)
                ctx.saveGState()
                ctx.addPath(strokePath)
                ctx.setFillColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: windowPickerMode ? 0.04 : 0.02))
                ctx.fillPath()
                ctx.addPath(strokePath)
                ctx.setStrokeColor(CGColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 0.55))
                ctx.setLineWidth(windowPickerMode ? 3.0 : 2.5)
                ctx.strokePath()
                ctx.addPath(strokePath)
                ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.96))
                ctx.setLineWidth(windowPickerMode ? 1.6 : 1.2)
                ctx.strokePath()
                ctx.restoreGState()

                let rawW = windowPickerMode ? cand.unclippedRect.width : winRect.width
                let rawH = windowPickerMode ? cand.unclippedRect.height : winRect.height
                let pxW = Int((rawW * snapshot.backingScale).rounded())
                let pxH = Int((rawH * snapshot.backingScale).rounded())
                let pillLabel: String
                if windowPickerMode {
                    let namePart = cand.ownerName.isEmpty ? "" : "\(cand.ownerName) · "
                    pillLabel = "\(windowLayerLabel)\(namePart)\(pxW) × \(pxH)"
                } else {
                    pillLabel = "\(pxW) × \(pxH)"
                }
                drawDimensionPill(in: ctx, selection: winRect, text: pillLabel)
            }

            if case .creatingSelection(_, true) = dragOp {
                // A purely horizontal or vertical drag can still have no drawable selection.
                drawMagnifierHUD(in: ctx, at: cursorPoint)
            } else if hasPointerHover && !windowPickerMode {
                let magnifierRect = drawMagnifierHUD(in: ctx, at: cursorPoint).intersection(bounds)
                hoverPreviewDrawRect = hoverPreviewDrawRect.union(magnifierRect)
            }

            guard coordinator?.noticeCanvas !== self else { return }
            if windowPickerMode {
                drawBanner(in: ctx, message: L10n.tr("点击窗口截图 · Space 切换框选", "Click a window to capture · Space for area"))
            } else if coordinator?.isDirectOCRCapture == true {
                drawBanner(in: ctx, message: L10n.tr("框选或点击窗口识字", "Select an area or click a window for OCR"))
            } else if coordinator?.isDirectLongshotCapture == true {
                drawBanner(in: ctx, message: L10n.tr("框选区域或点击窗口长截图", "Select an area or click a window for Longshot"))
            }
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
        if firstBlurFrame != nil, let selection {
            setNeedsDisplay(selection.cgRect)
        } else {
            setNeedsDisplay(rect.applying(documentProjection.transform))
        }
    }

    private func pendingCommittedPreview(in ctx: CGContext, image: AnnotationImage,
                                         documentClip: ASRect, preview: BlurPreview?) -> CGImage? {
        guard let firstBlurFrame else { return nil }
        if let entryState, document.objects != entryState.document.objects {
            self.firstBlurFrame = nil
            return nil
        }
        guard let preview else { return firstBlurFrame }
        ctx.saveGState()
        ctx.concatenate(documentProjection.transform)
        let ready = AnnotationRenderer.prepareBlurPreview(in: ctx, objects: document.objects, source: image.pixels,
                                                           rawOrigin: ASPoint(0, 0), pixelsPerPoint: image.pixelsPerPoint,
                                                           clipBounds: documentClip, preview: preview)
        ctx.restoreGState()
        guard ready else { return firstBlurFrame }
        self.firstBlurFrame = nil
        return nil
    }

    private func drawSelectedAnnotationFrame(in ctx: CGContext, selection: ASRect) {
        guard textEdit == nil, let selected = document.selectedObject else { return }
        ctx.saveGState()
        if case .text = selected.kind { ctx.clip(to: selection.cgRect) }
        AnnotationRenderer.drawSelectionGizmos(in: ctx, for: selected, projection: documentProjection)
        ctx.restoreGState()
    }

    private func drawSelectionFrameAndHandles(in ctx: CGContext, selection sel: ASRect) {
        // A pair of 1 pt rims would completely paint over a fractional fixed image.
        if case .fixedImage = source, !isWindowedPinAnnotation, min(sel.width, sel.height) < 1 { return }
        let charcoalRim = CGColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 0.88)
        let crispWhite = CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.98)
        let frameRect = pixelSnapRect(sel.cgRect, lineWidth: 1.0)

        ctx.saveGState()
        // Outer charcoal contrast hairline + inner crisp white hairline (high contrast on all backgrounds)
        ctx.setStrokeColor(charcoalRim)
        ctx.setLineWidth(1.0)
        ctx.stroke(frameRect.insetBy(dx: -1.0, dy: -1.0))

        ctx.setStrokeColor(crispWhite)
        ctx.setLineWidth(1.0)
        ctx.stroke(frameRect)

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
                ctx.setShadow(
                    offset: CGSize(width: 0, height: 1),
                    blur: 2.5,
                    color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.26)
                )
                ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
                ctx.fillEllipse(in: knotRect)
                ctx.restoreGState()

                ctx.setStrokeColor(charcoalRim)
                ctx.setLineWidth(isHovered ? 1.6 : 1.35)
                ctx.strokeEllipse(in: knotRect)
            }
        }
        ctx.restoreGState()
    }

    private func drawDimensionPill(in ctx: CGContext, selection: ASRect, text: String) {
        let scaleFactor = CGFloat(coordinator?.config.uiScale.factor ?? 1.0)
        let dark = isDarkTheme
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11.0 * scaleFactor, weight: .medium)
        let fg = dark
            ? NSColor(srgbRed: 0.957, green: 0.957, blue: 0.965, alpha: 1)
            : NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: fg,
            .kern: 0.2
        ]
        let sz = (text as NSString).size(withAttributes: attrs)
        let w = (sz.width + 14 * scaleFactor).rounded()
        let h = (sz.height + 6 * scaleFactor).rounded()
        let x = max(6, min(bounds.width - w - 6, CGFloat(selection.minX)))
        let y = selection.minY >= Double(h + 10)
            ? CGFloat(selection.minY) - h - 6
            : CGFloat(selection.minY) + 7
        let pillRect = CGRect(x: x, y: y, width: w, height: h)

        let path = CGPath(roundedRect: pillRect, cornerWidth: 5.5 * scaleFactor, cornerHeight: 5.5 * scaleFactor, transform: nil)
        drawFrostedMaterial(
            in: ctx,
            path: path,
            sampleRect: pillRect,
            dark: dark,
            shadowOffsetY: 1.5,
            shadowBlur: 6,
            shadowAlpha: dark ? 0.28 : 0.14
        )
        (text as NSString).draw(
            at: NSPoint(x: pillRect.minX + (w - sz.width) * 0.5, y: pillRect.minY + (h - sz.height) * 0.5),
            withAttributes: attrs
        )
    }

    private func magnifierPixel(at point: ASPoint, in snapshot: CapturedScreenSnapshot) -> (x: Int, y: Int) {
        let x = max(0, min(snapshot.cgImage.width - 1, Int((point.x * snapshot.backingScale).rounded())))
        let y = max(0, min(snapshot.cgImage.height - 1, Int((point.y * snapshot.backingScale).rounded())))
        return (x, y)
    }

    private static let colorCopyCheckmark = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [
                NSColor(cgColor: RGBAColor(hex: 0xB4F8CB).cgColor) ?? .white
            ])))

    @discardableResult
    private func drawMagnifierHUD(in ctx: CGContext, at point: ASPoint) -> CGRect {
        guard let snapshot = screenSnapshot else { return .null }
        let (pxX, pxY) = magnifierPixel(at: point, in: snapshot)
        let sample = coordinator?.colorSample(snapshot.cgImage, x: pxX, y: pxY)
        let centerColor = sample?(pxX, pxY)

        let gridCells = 11
        let cellSize: CGFloat = 10.5
        let gridSide = (CGFloat(gridCells) * cellSize).rounded()
        let pad: CGFloat = 8.5
        let cardW = gridSide + pad * 2
        let cardH = gridSide + pad + 54

        var ox = CGFloat(point.x) + 22
        var oy = CGFloat(point.y) + 22
        if ox + cardW > bounds.width - 8 { ox = CGFloat(point.x) - cardW - 22 }
        if oy + cardH > bounds.height - 8 { oy = CGFloat(point.y) - cardH - 22 }

        let cardRect = CGRect(x: ox.rounded(), y: oy.rounded(), width: cardW, height: cardH)
        let bgPath = CGPath(roundedRect: cardRect, cornerWidth: 11.0, cornerHeight: 11.0, transform: nil)
        let shadowOffsetY: CGFloat = 5
        let shadowBlur: CGFloat = 18
        drawFrostedMaterial(
            in: ctx,
            path: bgPath,
            sampleRect: cardRect,
            dark: true,
            shadowOffsetY: shadowOffsetY,
            shadowBlur: shadowBlur,
            shadowAlpha: 0.34
        )

        ctx.saveGState()
        let gx0 = cardRect.minX + pad
        let gy0 = cardRect.minY + pad
        let gridRect = CGRect(x: gx0, y: gy0, width: gridSide, height: gridSide)
        let gridClip = CGPath(roundedRect: gridRect, cornerWidth: 6.5, cornerHeight: 6.5, transform: nil)

        ctx.saveGState()
        ctx.addPath(gridClip)
        ctx.clip()
        let half = gridCells / 2
        for dy in -half...half {
            for dx in -half...half {
                let c = sample?(pxX + dx, pxY + dy)
                let r = CGRect(
                    x: gx0 + CGFloat(dx + half) * cellSize,
                    y: gy0 + CGFloat(dy + half) * cellSize,
                    width: cellSize,
                    height: cellSize
                )
                ctx.setFillColor(c?.cgColor ?? CGColor(gray: 0.35, alpha: 1))
                ctx.fill(r)
                ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.05))
                ctx.setLineWidth(0.5)
                ctx.stroke(r)
            }
        }
        // Subtle optical crosshair bands + crisp center pixel reticle
        let centerRect = CGRect(
            x: gx0 + CGFloat(half) * cellSize,
            y: gy0 + CGFloat(half) * cellSize,
            width: cellSize,
            height: cellSize
        )
        ctx.setFillColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.14))
        ctx.fill(CGRect(x: centerRect.minX, y: gy0, width: cellSize, height: gridSide))
        ctx.fill(CGRect(x: gx0, y: centerRect.minY, width: gridSide, height: cellSize))

        ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.62))
        ctx.setLineWidth(2.2)
        ctx.stroke(centerRect)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.98))
        ctx.setLineWidth(1.2)
        ctx.stroke(centerRect)
        ctx.restoreGState()

        ctx.addPath(gridClip)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18))
        ctx.setLineWidth(0.8)
        ctx.strokePath()

        // Color dot + HEX + mini [C] keycap + live size or pixel coordinate
        let infoY = gy0 + gridSide + 7
        let swatchRect = CGRect(x: gx0, y: infoY + 1.5, width: 12.5, height: 12.5)
        ctx.setFillColor(centerColor?.cgColor ?? CGColor(gray: 0.35, alpha: 1))
        ctx.fillEllipse(in: swatchRect)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.72))
        ctx.setLineWidth(1.0)
        ctx.strokeEllipse(in: swatchRect)

        let monoFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)
        let coordFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
        let keycapFont = NSFont.monospacedSystemFont(ofSize: 8.5, weight: .semibold)

        drawMagnifierLabel(
            centerColor?.hexString ?? "—", at: CGPoint(x: gx0 + 17.5, y: infoY),
            font: monoFont, color: CGColor(gray: 1, alpha: 1), in: ctx
        )

        // Mini [C] keycap pill on the right of HEX
        let capRect = CGRect(x: cardRect.maxX - pad - 18, y: infoY + 0.5, width: 18, height: 14)
        let capPath = CGPath(roundedRect: capRect, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
        ctx.addPath(capPath)
        let fill = showsColorCopyConfirmation
            ? RGBAColor(hex: 0x244938).cgColor : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12)
        ctx.setFillColor(fill)
        ctx.fillPath()
        ctx.addPath(capPath)
        let stroke = showsColorCopyConfirmation
            ? RGBAColor(hex: 0x579875).cgColor : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22)
        ctx.setStrokeColor(stroke)
        ctx.setLineWidth(0.6)
        ctx.strokePath()
        if showsColorCopyConfirmation, let mark = Self.colorCopyCheckmark {
            let markRect = CGRect(x: capRect.midX - mark.size.width / 2, y: capRect.midY - mark.size.height / 2,
                                  width: mark.size.width, height: mark.size.height)
            mark.draw(in: markRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        } else {
            drawMagnifierLabel(
                "C", at: CGPoint(x: capRect.minX + 5.5, y: capRect.minY + 1.5),
                font: keycapFont, color: CGColor(gray: 0.88, alpha: 1), in: ctx
            )
        }

        let secondLine: String
        if let sel = selection, sel.width >= 2 && sel.height >= 2 {
            let sw = max(1, Int((sel.width * snapshot.backingScale).rounded()))
            let sh = max(1, Int((sel.height * snapshot.backingScale).rounded()))
            secondLine = "\(sw) × \(sh) px"
        } else {
            secondLine = "(\(pxX), \(pxY))"
        }
        drawMagnifierLabel(
            secondLine, at: CGPoint(x: gx0, y: infoY + 19.5),
            font: coordFont, color: CGColor(gray: 0.74, alpha: 1), in: ctx
        )
        ctx.restoreGState()

        // Invalidate the card and its shadow together when hover ends.
        let shadowMargin = 3 * shadowBlur + shadowOffsetY
        return cardRect.insetBy(dx: -shadowMargin, dy: -shadowMargin)
    }

    /// The magnifier only shows fixed-format labels, so it can draw glyphs without a typesetter.
    private func drawMagnifierLabel(
        _ text: String, at point: CGPoint, font: NSFont, color: CGColor, in ctx: CGContext
    ) {
        let font = font as CTFont
        let characters = Array(text.utf16)
        guard !characters.isEmpty else { return }
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        guard CTFontGetGlyphsForCharacters(font, characters, &glyphs, characters.count) else { return }

        var advances = [CGSize](repeating: .zero, count: glyphs.count)
        CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, glyphs.count)
        var x: CGFloat = 0
        let positions = advances.map { advance in
            let position = CGPoint(x: x, y: 0)
            x += advance.width
            return position
        }

        let previousTextMatrix = ctx.textMatrix
        let previousTextPosition = ctx.textPosition
        ctx.saveGState()
        defer {
            ctx.restoreGState()
            ctx.textMatrix = previousTextMatrix
            ctx.textPosition = previousTextPosition
        }
        ctx.translateBy(x: point.x, y: point.y + CTFontGetAscent(font))
        ctx.scaleBy(x: 1, y: -1) // The overlay view is flipped.
        ctx.textMatrix = .identity
        ctx.textPosition = .zero
        ctx.setTextDrawingMode(.fill)
        ctx.setFillColor(color)
        CTFontDrawGlyphs(font, glyphs, positions, glyphs.count, ctx)
    }

    // MARK: - Floating Toolbar & HSV Color Picker

    private enum ToolbarGlyph {
        case rect
        case ellipse
        case line
        case arrow
        case pen
        case mosaic
        case text
        case number
        case spotlight
        case pin
        case undo
        case ocr
        case cancel
        case longshot
        case save
        case copy
        case highlight
    }

    private func glyph(for tool: AnnotationTool) -> ToolbarGlyph {
        switch tool {
        case .rect:      return .rect
        case .ellipse:   return .ellipse
        case .line:      return .line
        case .arrow:     return .arrow
        case .freehand:  return .pen
        case .blur:      return .mosaic
        case .text:      return .text
        case .number:    return .number
        case .glow:      return .spotlight
        case .highlight: return .highlight
        }
    }

    private func drawFloatingToolbar(in ctx: CGContext, selection: ASRect) {
        toolbarHitItems.removeAll()
        mainToolbarRect = .zero
        secondRowRect = .zero

        guard let cfg = coordinator?.config else { return }
        let vis = cfg.toolbar
        if vis.isEntireToolbarHidden { return }

        let uis = presentation.windowedToolbarScale ?? CGFloat(cfg.uiScale.factor)
        let btnSide: CGFloat = 28 * uis
        let padX: CGFloat = 9.5 * uis
        let padY: CGFloat = 4.5 * uis
        let gap: CGFloat = 3.5 * uis
        let groupDividerExtra: CGFloat = 8.0 * uis
        let barH = (btnSide + padY * 2).rounded()
        let cornerRadius: CGFloat = 8.5 * uis

        let dark = isDarkTheme
        let iconNormal = dark
            ? NSColor(srgbRed: 0.94, green: 0.94, blue: 0.95, alpha: 1)
            : NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1)
        let iconDisabled = dark
            ? NSColor(srgbRed: 0.40, green: 0.40, blue: 0.44, alpha: 1)
            : NSColor(srgbRed: 0.65, green: 0.65, blue: 0.69, alpha: 1)
        let badgeKnockout = dark
            ? NSColor(srgbRed: 0.11, green: 0.11, blue: 0.125, alpha: 1)
            : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1)
        let hoverBg = dark
            ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08)
            : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.05)
        let pressBg = dark
            ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14)
            : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.09)
        let cancelHoverBg = dark
            ? CGColor(srgbRed: 0.92, green: 0.28, blue: 0.28, alpha: 0.18)
            : CGColor(srgbRed: 0.90, green: 0.22, blue: 0.22, alpha: 0.10)
        let copyHoverBg = dark
            ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14)
            : CGColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 0.10)
        let activeBg = dark
            ? CGColor(srgbRed: 0.212, green: 0.212, blue: 0.243, alpha: 1.0)
            : CGColor(srgbRed: 0.925, green: 0.925, blue: 0.941, alpha: 1.0)
        let activeBorder = dark
            ? CGColor(srgbRed: 0.295, green: 0.295, blue: 0.335, alpha: 1.0)
            : CGColor(srgbRed: 0.835, green: 0.835, blue: 0.865, alpha: 1.0)
        let activeAccent = dark
            ? NSColor(srgbRed: 0.98, green: 0.98, blue: 0.99, alpha: 1)
            : NSColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 1)
        let cancelHoverTint = dark
            ? NSColor(srgbRed: 0.98, green: 0.44, blue: 0.44, alpha: 1)
            : NSColor(srgbRed: 0.82, green: 0.20, blue: 0.22, alpha: 1)
        let copyTint = dark
            ? NSColor(srgbRed: 0.98, green: 0.98, blue: 0.99, alpha: 1)
            : NSColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 1)
        let dividerStroke = dark
            ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.11)
            : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.085)

        struct BarButtonSpec {
            let defaultZone: Int // 0 = tools, 1 = pin/undo/ocr, 2 = cancel/longshot/save/copy
            let glyph: ToolbarGlyph
            let selected: Bool
            let enabled: Bool
            let tooltip: String
            let action: () -> Void
        }

        var buttonsBySlot: [ToolbarSlot: BarButtonSpec] = [:]
        let lang = cfg.language
        for case .tool(let tool) in ToolbarSlot.defaultMainOrder where vis.isVisible(.tool(tool)) {
            let keyText = cfg.toolKeys.binding(for: tool).isUnbound ? "" : " · \(cfg.toolKeys.binding(for: tool).displayString(in: lang))"
            buttonsBySlot[.tool(tool)] = BarButtonSpec(
                defaultZone: 0,
                glyph: glyph(for: tool),
                selected: activeTool == tool,
                enabled: true,
                tooltip: "\(tool.displayName(in: lang))\(keyText)",
                action: { [weak self] in self?.selectTool(tool) }
            )
        }

        if vis.isVisible(.pin), !(coordinator?.isPinAnnotation ?? false) {
            let pinKey = cfg.hotkeys.pin.isUnbound ? "" : " · \(cfg.hotkeys.pin.displayString(in: lang))"
            buttonsBySlot[.pin] = BarButtonSpec(
                defaultZone: 1,
                glyph: .pin,
                selected: false,
                enabled: true,
                tooltip: L10n.tr("贴图\(pinKey)", "Pin\(pinKey)", in: lang),
                action: { [weak self] in self?.triggerPinOutput() }
            )
        }

        if vis.isVisible(.undo) {
            buttonsBySlot[.undo] = BarButtonSpec(
                defaultZone: 1,
                glyph: .undo,
                selected: false,
                enabled: document.canUndo,
                tooltip: L10n.tr("撤销 · ⌘Z", "Undo · ⌘Z", in: lang),
                action: { [weak self] in self?.performUndo() }
            )
        }

        if vis.isVisible(.ocr) {
            let ocrKey = cfg.hotkeys.ocr.isUnbound ? "" : " · \(cfg.hotkeys.ocr.displayString(in: lang))"
            buttonsBySlot[.ocr] = BarButtonSpec(
                defaultZone: 1,
                glyph: .ocr,
                selected: false,
                enabled: true,
                tooltip: L10n.tr("识字\(ocrKey)", "OCR\(ocrKey)", in: lang),
                action: { [weak self] in self?.triggerOCR() }
            )
        }

        buttonsBySlot[.cancel] = BarButtonSpec(
            defaultZone: 2,
            glyph: .cancel,
            selected: false,
            enabled: true,
            tooltip: L10n.tr("取消 · Esc", "Cancel · Esc", in: lang),
            action: { [weak self] in self?.attemptCancel() }
        )

        if vis.isVisible(.longshot), !selectionLocked {
            let lsKey = cfg.hotkeys.longshot.isUnbound ? "" : " · \(cfg.hotkeys.longshot.displayString(in: lang))"
            buttonsBySlot[.longshot] = BarButtonSpec(
                defaultZone: 2,
                glyph: .longshot,
                selected: false,
                enabled: true,
                tooltip: L10n.tr("长截图\(lsKey)", "Longshot\(lsKey)", in: lang),
                action: { [weak self] in self?.triggerLongshot() }
            )
        }

        if vis.isVisible(.save) {
            buttonsBySlot[.save] = BarButtonSpec(
                defaultZone: 2,
                glyph: .save,
                selected: false,
                enabled: true,
                tooltip: L10n.tr("保存 · ⌘S", "Save · ⌘S", in: lang),
                action: { [weak self] in self?.triggerSaveOutput(forceDialog: NSEvent.modifierFlags.contains(.option)) }
            )
        }

        if vis.isVisible(.copy) {
            buttonsBySlot[.copy] = BarButtonSpec(
                defaultZone: 2,
                glyph: .copy,
                selected: false,
                enabled: true,
                tooltip: L10n.tr("完成 · Enter", "Done · Enter", in: lang),
                action: { [weak self] in self?.finishPrimaryAction() }
            )
        }

        let items = vis.mainOrder.compactMap { slot in
            buttonsBySlot[slot].map { (slot: slot, spec: $0) }
        }
        guard !items.isEmpty else { return }

        let dividerIndices = vis.hasCustomMainOrder ? [] : items.indices.dropFirst().filter { index in
            items[index].spec.defaultZone != items[index - 1].spec.defaultZone
        }
        let totalWidth = (padX * 2 + CGFloat(items.count) * btnSide + CGFloat(items.count - 1) * gap
            + CGFloat(dividerIndices.count) * groupDividerExtra).rounded()
        let area = toolbarBounds
        var barX = (CGFloat(selection.maxX) - totalWidth).rounded()
        barX = max(area.minX + 8, min(area.maxX - totalWidth - 8, barX))

        let subMode = currentStyleSubBarMode(vis: vis)
        let secondRowH: CGFloat = (subMode == .none) ? 0 : (33 * uis).rounded()
        let calloutGap: CGFloat = 7.5 * uis
        let totalStackH = barH + ((subMode == .none) ? 0 : (secondRowH + calloutGap))

        var barY = (CGFloat(selection.maxY) + 8.5).rounded()
        if barY + totalStackH > area.maxY - 8 {
            let aboveY = (CGFloat(selection.minY) - totalStackH - 8.5).rounded()
            if aboveY >= area.minY + 8 {
                barY = aboveY
            } else {
                barY = (CGFloat(selection.maxY) - totalStackH - 8.5).rounded()
            }
        }
        barY = max(area.minY + 8, min(area.maxY - barH - 8, barY))

        let barRect = CGRect(x: barX, y: barY, width: totalWidth, height: barH)
        mainToolbarRect = barRect

        let barPath = CGPath(roundedRect: barRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        drawFrostedMaterial(
            in: ctx,
            path: barPath,
            sampleRect: barRect,
            dark: dark,
            shadowOffsetY: 4.0,
            shadowBlur: 16,
            shadowAlpha: dark ? 0.36 : 0.18
        )

        let selectedObjectToolSlot: ToolbarSlot? = {
            guard let selObj = document.selectedObject else { return nil }
            switch selObj.kind {
            case .rect: return .tool(.rect)
            case .ellipse: return .tool(.ellipse)
            case .line: return .tool(.line)
            case .arrow: return .tool(.arrow)
            case .freehand: return .tool(.freehand)
            case .blur: return .tool(.blur)
            case .text: return .tool(.text)
            case .number: return .tool(.number)
            case .glow: return .tool(.glow)
            case .highlight: return .tool(.highlight)
            }
        }()

        var activeToolAnchorX: CGFloat?
        var curX = barRect.minX + padX
        let itemY = barRect.minY + padY

        for (index, (slot, item)) in items.enumerated() {
            if dividerIndices.contains(index) {
                let divX = pixelSnap(curX - gap * 0.5 + groupDividerExtra * 0.5, lineWidth: 1.0)
                let divH = 14.0 * uis
                let divY0 = (barRect.midY - divH * 0.5).rounded()
                ctx.saveGState()
                ctx.setStrokeColor(dividerStroke)
                ctx.setLineWidth(1.0)
                ctx.move(to: CGPoint(x: divX, y: divY0))
                ctx.addLine(to: CGPoint(x: divX, y: divY0 + divH))
                ctx.strokePath()
                ctx.restoreGState()
                curX += groupDividerExtra
            }

            let id = slot.key
            let itemRect = CGRect(x: curX, y: itemY, width: btnSide, height: btnSide)
            let isPressed = (pressedItemID == id && item.enabled)
            let isHovered = (hoveredItemID == id && item.enabled)
            let pillRect = itemRect.insetBy(dx: 0.8 * uis, dy: 0.8 * uis)

            if item.selected {
                activeToolAnchorX = itemRect.midX
                let p = CGPath(roundedRect: pillRect, cornerWidth: 6.0 * uis, cornerHeight: 6.0 * uis, transform: nil)
                ctx.addPath(p)
                ctx.setFillColor(activeBg)
                ctx.fillPath()
                ctx.addPath(p)
                ctx.setStrokeColor(activeBorder)
                ctx.setLineWidth(0.75)
                ctx.strokePath()
            } else if isPressed || isHovered {
                let background: CGColor
                switch slot {
                case .cancel: background = cancelHoverBg
                case .copy: background = copyHoverBg
                default: background = isPressed ? pressBg : hoverBg
                }
                let p = CGPath(roundedRect: pillRect, cornerWidth: 6.0 * uis, cornerHeight: 6.0 * uis, transform: nil)
                ctx.addPath(p)
                ctx.setFillColor(background)
                ctx.fillPath()
            }

            if activeToolAnchorX == nil, slot == selectedObjectToolSlot {
                activeToolAnchorX = itemRect.midX
            }

            let tint: NSColor
            if !item.enabled {
                tint = iconDisabled
            } else if item.selected {
                tint = activeAccent
            } else if slot == .cancel && (isHovered || isPressed) {
                tint = cancelHoverTint
            } else if slot == .copy {
                tint = copyTint
            } else {
                tint = iconNormal
            }

            if isPressed {
                ctx.saveGState()
                ctx.translateBy(x: itemRect.midX, y: itemRect.midY)
                ctx.scaleBy(x: 0.92, y: 0.92)
                ctx.translateBy(x: -itemRect.midX, y: -itemRect.midY)
                drawToolbarGlyph(item.glyph, in: ctx, rect: itemRect, uis: uis, color: tint, knockoutColor: badgeKnockout)
                ctx.restoreGState()
            } else {
                drawToolbarGlyph(item.glyph, in: ctx, rect: itemRect, uis: uis, color: tint, knockoutColor: badgeKnockout)
            }

            let action = item.action
            let enabled = item.enabled
            toolbarHitItems.append(ToolbarHitItem(
                id: id,
                rect: itemRect,
                tooltip: item.tooltip,
                action: { if enabled { action() } },
                doubleClickAction: nil
            ))
            curX += btnSide + gap
        }

        if subMode != .none {
            drawStyleSubBar(
                in: ctx,
                mode: subMode,
                mainBar: barRect,
                anchorX: activeToolAnchorX,
                height: secondRowH,
                uis: uis,
                dark: dark,
                textColor: iconNormal,
                cfg: cfg
            )
        }
    }

    private enum StyleSubBarMode: Equatable {
        case none
        case stroke(showFill: Bool)
        case blur
        case text
    }

    private func currentStyleSubBarMode(vis: ToolbarConfig) -> StyleSubBarMode {
        if let selObj = document.selectedObject {
            switch selObj.kind {
            case .text:
                return vis.isVisible(.textRow) ? .text : .none
            case .blur:
                return .blur
            case .glow:
                return .none
            case .rect, .ellipse:
                return .stroke(showFill: vis.isVisible(.fill))
            default:
                return .stroke(showFill: false)
            }
        }
        guard let tool = activeTool else { return .none }
        switch tool {
        case .glow:
            return .none
        case .blur:
            return .blur
        case .text:
            return vis.isVisible(.textRow) ? .text : .stroke(showFill: false)
        case .rect, .ellipse:
            return .stroke(showFill: vis.isVisible(.fill))
        case .line, .arrow, .freehand, .number, .highlight:
            return .stroke(showFill: false)
        }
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
        let backing = CGFloat(max(1.0, canvasBackingScale))
        // Snap stroke weight to exact integer physical pixels (2px on 2x Retina at 1.0x scale)
        let lw = max(1.0, (1.0 * uis * backing).rounded()) / backing

        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setFillColor(color.cgColor)
        ctx.setLineWidth(lw)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        switch glyph {
        case .rect:
            let s = 13.0 * uis
            let r = pixelSnapRect(CGRect(x: cx - s * 0.5, y: cy - s * 0.5, width: s, height: s), lineWidth: lw)
            ctx.setLineJoin(.miter)
            ctx.stroke(r)

        case .ellipse:
            let s = 13.6 * uis
            ctx.strokeEllipse(in: CGRect(x: cx - s * 0.5, y: cy - s * 0.5, width: s, height: s))

        case .line:
            let d = 5.8 * uis
            ctx.move(to: CGPoint(x: cx - d, y: cy + d))
            ctx.addLine(to: CGPoint(x: cx + d, y: cy - d))
            ctx.strokePath()

        case .arrow:
            let d = 5.9 * uis
            ctx.move(to: CGPoint(x: cx - d, y: cy + d))
            ctx.addLine(to: CGPoint(x: cx + 3.4 * uis, y: cy - 3.4 * uis))
            ctx.strokePath()
            // Crisp solid triangular arrowhead at top-right
            let tip = CGPoint(x: cx + 6.0 * uis, y: cy - 6.0 * uis)
            let leftWing = CGPoint(x: cx + 1.2 * uis, y: cy - 5.6 * uis)
            let rightWing = CGPoint(x: cx + 5.6 * uis, y: cy - 1.2 * uis)
            ctx.move(to: tip)
            ctx.addLine(to: leftWing)
            ctx.addLine(to: rightWing)
            ctx.closePath()
            ctx.fillPath()

        case .pen:
            // Slender 45° marker/pencil silhouette with crisp 1px stroke
            let pNib = CGPoint(x: cx - 6.0 * uis, y: cy + 6.0 * uis)
            let pLeft = CGPoint(x: cx - 5.6 * uis, y: cy + 2.8 * uis)
            let pTopLeft = CGPoint(x: cx + 3.1 * uis, y: cy - 5.9 * uis)
            let pTopRight = CGPoint(x: cx + 5.9 * uis, y: cy - 3.1 * uis)
            let pBottom = CGPoint(x: cx - 2.8 * uis, y: cy + 5.6 * uis)
            ctx.move(to: pNib)
            ctx.addLine(to: pLeft)
            ctx.addLine(to: pTopLeft)
            ctx.addLine(to: pTopRight)
            ctx.addLine(to: pBottom)
            ctx.closePath()
            ctx.strokePath()

        case .mosaic:
            // Pixel-snapped 2×2 checkerboard inside 1px square frame
            let s = 13.0 * uis
            let outer = pixelSnapRect(CGRect(x: cx - s * 0.5, y: cy - s * 0.5, width: s, height: s), lineWidth: lw)
            let xm = (outer.midX * backing).rounded() / backing
            let ym = (outer.midY * backing).rounded() / backing
            ctx.setLineJoin(.miter)
            ctx.stroke(outer)
            ctx.fill(CGRect(x: outer.minX, y: outer.minY, width: xm - outer.minX, height: ym - outer.minY))
            ctx.fill(CGRect(x: xm, y: ym, width: outer.maxX - xm, height: outer.maxY - ym))

        case .text:
            let top = CGPoint(x: cx, y: cy - 6.4 * uis)
            let bl = CGPoint(x: cx - 5.2 * uis, y: cy + 6.2 * uis)
            let br = CGPoint(x: cx + 5.2 * uis, y: cy + 6.2 * uis)
            ctx.move(to: bl)
            ctx.addLine(to: top)
            ctx.addLine(to: br)
            let barY = pixelSnap(cy + 1.9 * uis, lineWidth: lw)
            ctx.move(to: CGPoint(x: cx - 3.3 * uis, y: barY))
            ctx.addLine(to: CGPoint(x: cx + 3.3 * uis, y: barY))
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
            let outerS = 13.2 * uis
            let innerS = 5.8 * uis
            let outerR = pixelSnapRect(CGRect(x: cx - outerS * 0.5, y: cy - outerS * 0.5, width: outerS, height: outerS), lineWidth: lw)
            let innerR = pixelSnapRect(CGRect(x: cx - innerS * 0.5, y: cy - innerS * 0.5, width: innerS, height: innerS), lineWidth: lw)
            ctx.setLineJoin(.miter)
            ctx.stroke(outerR)
            ctx.stroke(innerR)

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
            ctx.move(to: CGPoint(x: ax - 2.2 * uis, y: ay - 0.6 * uis))
            ctx.addLine(to: CGPoint(x: ax + 2.2 * uis, y: ay - 0.6 * uis))
            ctx.addLine(to: CGPoint(x: ax, y: ay + 2.5 * uis))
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
            let d = 5.3 * uis
            ctx.move(to: CGPoint(x: cx - d, y: cy - d))
            ctx.addLine(to: CGPoint(x: cx + d, y: cy + d))
            ctx.move(to: CGPoint(x: cx + d, y: cy - d))
            ctx.addLine(to: CGPoint(x: cx - d, y: cy + d))
            ctx.strokePath()

        case .longshot:
            let bw = 6.8 * uis
            let bh = 8.2 * uis
            let box = pixelSnapRect(CGRect(x: cx - bw * 0.5, y: cy - bh * 0.5, width: bw, height: bh), lineWidth: lw)
            ctx.addPath(CGPath(roundedRect: box, cornerWidth: 1.0 * uis, cornerHeight: 1.0 * uis, transform: nil))
            ctx.strokePath()
            // Flatter, wider top & bottom chevrons
            ctx.move(to: CGPoint(x: cx - 2.7 * uis, y: cy - 6.0 * uis))
            ctx.addLine(to: CGPoint(x: cx, y: cy - 8.0 * uis))
            ctx.addLine(to: CGPoint(x: cx + 2.7 * uis, y: cy - 6.0 * uis))
            ctx.move(to: CGPoint(x: cx - 2.7 * uis, y: cy + 6.0 * uis))
            ctx.addLine(to: CGPoint(x: cx, y: cy + 8.0 * uis))
            ctx.addLine(to: CGPoint(x: cx + 2.7 * uis, y: cy + 6.0 * uis))
            ctx.strokePath()

        case .save:
            // Shallow pixel-snapped tray [ _ ]
            let xL = pixelSnap(cx - 6.2 * uis, lineWidth: lw)
            let xR = pixelSnap(cx + 6.2 * uis, lineWidth: lw)
            let yBot = pixelSnap(cy + 6.0 * uis, lineWidth: lw)
            let yLip = pixelSnap(cy + 3.4 * uis, lineWidth: lw)
            let xMid = pixelSnap(cx, lineWidth: lw)
            ctx.setLineJoin(.miter)
            ctx.move(to: CGPoint(x: xL, y: yLip))
            ctx.addLine(to: CGPoint(x: xL, y: yBot))
            ctx.addLine(to: CGPoint(x: xR, y: yBot))
            ctx.addLine(to: CGPoint(x: xR, y: yLip))
            ctx.strokePath()

            // Vertical arrow stem + compact solid triangle head
            ctx.setLineJoin(.round)
            ctx.move(to: CGPoint(x: xMid, y: cy - 6.2 * uis))
            ctx.addLine(to: CGPoint(x: xMid, y: cy + 1.4 * uis))
            ctx.strokePath()

            ctx.move(to: CGPoint(x: xMid - 2.9 * uis, y: cy + 0.5 * uis))
            ctx.addLine(to: CGPoint(x: xMid + 2.9 * uis, y: cy + 0.5 * uis))
            ctx.addLine(to: CGPoint(x: xMid, y: cy + 3.9 * uis))
            ctx.closePath()
            ctx.fillPath()

        case .copy:
            let checkLW = max(1.0, (1.15 * uis * backing).rounded()) / backing
            ctx.setLineWidth(checkLW)
            ctx.move(to: CGPoint(x: cx - 6.0 * uis, y: cy + 0.6 * uis))
            ctx.addLine(to: CGPoint(x: cx - 1.8 * uis, y: cy + 5.2 * uis))
            ctx.addLine(to: CGPoint(x: cx + 6.4 * uis, y: cy - 5.0 * uis))
            ctx.strokePath()

        case .highlight:
            drawSymbol("highlighter", in: rect, pointSize: 13.0 * uis, color: color)
        }

        ctx.restoreGState()
    }

    private var isTextObjectSelected: Bool {
        if let obj = document.selectedObject, case .text = obj.kind { return true }
        return false
    }

    private func drawStyleSubBar(
        in ctx: CGContext,
        mode: StyleSubBarMode,
        mainBar: CGRect,
        anchorX: CGFloat?,
        height: CGFloat,
        uis: CGFloat,
        dark: Bool,
        textColor: NSColor,
        cfg: AirSnipConfig
    ) {
        let vis = cfg.toolbar
        let visibleSwatchIndices = (0..<ColorPalette.swatchCount).filter { vis.isVisible(.color($0)) }
        let swatchSlot: CGFloat = 23 * uis
        let swatchGap: CGFloat = 2.5 * uis
        let swatchesW: CGFloat = visibleSwatchIndices.isEmpty
            ? 0
            : (CGFloat(visibleSwatchIndices.count) * swatchSlot + CGFloat(visibleSwatchIndices.count - 1) * swatchGap)

        let rowW: CGFloat
        switch mode {
        case .none:
            return
        case .blur:
            rowW = (104 * uis).rounded()
        case .stroke(let showFill):
            let leftW: CGFloat = (3 * 24 + 2 * 3 + (showFill ? 29 : 0)) * uis
            rowW = (14 * uis + leftW + (swatchesW > 0 ? (13 * uis + swatchesW) : 0)).rounded()
        case .text:
            rowW = (swatchesW > 0 ? (273 * uis + swatchesW) : (261 * uis)).rounded()
        }

        let targetCenter = anchorX ?? (mainBar.minX + min(mainBar.width * 0.5, rowW * 0.5))
        var rowX = (targetCenter - rowW * 0.5).rounded()
        // Keep sub-bar comfortably within horizontal bounds and visually connected to mainBar
        let area = toolbarBounds
        let minConnectedX = max(area.minX + 8, mainBar.minX - 24 * uis)
        let maxConnectedX = min(area.maxX - rowW - 8, max(minConnectedX, mainBar.maxX - rowW + 24 * uis))
        rowX = max(minConnectedX, min(maxConnectedX, rowX))
        rowX = max(area.minX + 8, min(area.maxX - rowW - 8, rowX))

        let calloutGap: CGFloat = 7 * uis
        let placedBelow = (mainBar.maxY + height + calloutGap <= area.maxY - 6)
        let rowY = (placedBelow ? (mainBar.maxY + calloutGap) : (mainBar.minY - height - calloutGap)).rounded()
        let rect = CGRect(x: rowX, y: rowY, width: rowW, height: height)
        secondRowRect = rect

        let bubblePath = makeCalloutBubblePath(
            rect: rect,
            cornerRadius: 6.5 * uis,
            arrowX: anchorX,
            arrowOnTop: placedBelow,
            arrowWidth: 10.5 * uis,
            arrowHeight: 5.0 * uis
        )
        drawFrostedMaterial(
            in: ctx,
            path: bubblePath,
            sampleRect: rect,
            dark: dark,
            shadowOffsetY: 3.0,
            shadowBlur: 12,
            shadowAlpha: dark ? 0.32 : 0.18
        )

        let dividerColor = dark
            ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.13)
            : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.10)
        let hoverCircle = dark
            ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.09)
            : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.06)
        let activeHalo = dark
            ? CGColor(srgbRed: 0.212, green: 0.212, blue: 0.243, alpha: 1.0)
            : CGColor(srgbRed: 0.918, green: 0.918, blue: 0.937, alpha: 1.0)
        let activeDot = dark
            ? CGColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1.0)
            : CGColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 1.0)
        var curX = rect.minX + 7 * uis

        switch mode {
        case .none:
            break

        case .blur:
            let presets: [(Double, CGFloat, String)] = [
                (8, 2.6, L10n.tr("轻", "Light", in: cfg.language)),
                (16, 4.1, L10n.tr("中", "Medium", in: cfg.language)),
                (28, 5.7, L10n.tr("强", "Strong", in: cfg.language)),
            ]
            let activeBlur: Double = {
                if let obj = document.selectedObject, case .blur(_, _, let br, _) = obj.kind { return br }
                return currentBlurRadius
            }()
            for (idx, preset) in presets.enumerated() {
                let itemID = "blur.preset.\(idx)"
                let bRect = CGRect(x: curX, y: rect.minY + 4 * uis, width: 28 * uis, height: height - 8 * uis)
                let isSel = abs(activeBlur - preset.0) < 3.5
                if isSel || hoveredItemID == itemID {
                    let hr: CGFloat = 10.0 * uis
                    ctx.setFillColor(isSel ? activeHalo : hoverCircle)
                    ctx.fillEllipse(in: CGRect(x: bRect.midX - hr, y: bRect.midY - hr, width: hr * 2, height: hr * 2))
                }
                let r = preset.1 * uis
                ctx.setFillColor(isSel ? activeDot : textColor.cgColor)
                ctx.fillEllipse(in: CGRect(x: bRect.midX - r, y: bRect.midY - r, width: r * 2, height: r * 2))
                let val = preset.0
                toolbarHitItems.append(ToolbarHitItem(
                    id: itemID,
                    rect: bRect,
                    tooltip: preset.2,
                    action: { [weak self] in self?.selectBlurRadiusPreset(val) },
                    doubleClickAction: nil
                ))
                curX += 31 * uis
            }

        case .stroke(let showFill):
            let presets: [(Double, CGFloat, String)] = [
                (2, 2.0, L10n.tr("细", "Thin", in: cfg.language)),
                (4, 3.4, L10n.tr("中", "Medium", in: cfg.language)),
                (8, 5.0, L10n.tr("粗", "Thick", in: cfg.language)),
            ]
            let activeWidth: Double = document.selectedObject?.style.lineWidth ?? currentLineWidth
            for (idx, preset) in presets.enumerated() {
                let itemID = "stroke.preset.\(idx)"
                let bRect = CGRect(x: curX, y: rect.minY + 4 * uis, width: 24 * uis, height: height - 8 * uis)
                let isSel = abs(activeWidth - preset.0) < 1.2
                if isSel || hoveredItemID == itemID {
                    let hr: CGFloat = 9.5 * uis
                    ctx.setFillColor(isSel ? activeHalo : hoverCircle)
                    ctx.fillEllipse(in: CGRect(x: bRect.midX - hr, y: bRect.midY - hr, width: hr * 2, height: hr * 2))
                }
                let r = preset.1 * uis
                ctx.setFillColor(isSel ? activeDot : textColor.cgColor)
                ctx.fillEllipse(in: CGRect(x: bRect.midX - r, y: bRect.midY - r, width: r * 2, height: r * 2))
                let val = preset.0
                toolbarHitItems.append(ToolbarHitItem(
                    id: itemID,
                    rect: bRect,
                    tooltip: preset.2,
                    action: { [weak self] in self?.selectLineWidthPreset(val) },
                    doubleClickAction: nil
                ))
                curX += 27 * uis
            }

            if showFill {
                let isFilledNow: Bool = {
                    if let selObj = document.selectedObject {
                        switch selObj.kind {
                        case .rect(_, _, _, let f), .ellipse(_, _, let f): return f
                        default: break
                        }
                    }
                    return fillEnabled
                }()
                let fRect = CGRect(x: curX + 2 * uis, y: rect.minY + 4 * uis, width: 24 * uis, height: height - 8 * uis)
                if isFilledNow || hoveredItemID == "edit.fill" {
                    ctx.addPath(CGPath(roundedRect: fRect, cornerWidth: 5 * uis, cornerHeight: 5 * uis, transform: nil))
                    ctx.setFillColor(isFilledNow ? activeHalo : hoverCircle)
                    ctx.fillPath()
                }
                // Crisp custom 1px fill-toggle glyph
                let chipSide = 11.4 * uis
                let chipRect = pixelSnapRect(
                    CGRect(x: fRect.midX - chipSide * 0.5, y: fRect.midY - chipSide * 0.5, width: chipSide, height: chipSide),
                    lineWidth: 1.0
                )
                let chipPath = CGPath(roundedRect: chipRect, cornerWidth: 2.0 * uis, cornerHeight: 2.0 * uis, transform: nil)
                if isFilledNow {
                    ctx.addPath(chipPath)
                    ctx.setFillColor(activeDot)
                    ctx.fillPath()
                } else {
                    ctx.saveGState()
                    ctx.addPath(chipPath)
                    ctx.setStrokeColor(textColor.cgColor)
                    ctx.setLineWidth(1.0)
                    ctx.setLineDash(phase: 0, lengths: [2.2 * uis, 1.8 * uis])
                    ctx.strokePath()
                    ctx.restoreGState()
                }
                toolbarHitItems.append(ToolbarHitItem(
                    id: "edit.fill",
                    rect: fRect,
                    tooltip: L10n.tr("填充", "Fill", in: cfg.language),
                    action: { [weak self] in self?.toggleFill() },
                    doubleClickAction: nil
                ))
                curX = fRect.maxX + 3 * uis
            }

            if !visibleSwatchIndices.isEmpty {
                let sepX = pixelSnap(curX + 4 * uis, lineWidth: 1.0)
                ctx.setStrokeColor(dividerColor)
                ctx.setLineWidth(1.0)
                ctx.move(to: CGPoint(x: sepX, y: rect.minY + 7 * uis))
                ctx.addLine(to: CGPoint(x: sepX, y: rect.maxY - 7 * uis))
                ctx.strokePath()
                curX = sepX + 6 * uis
                drawInlineSwatches(
                    in: ctx,
                    indices: visibleSwatchIndices,
                    startX: curX,
                    rowRect: rect,
                    slotSide: swatchSlot,
                    gap: swatchGap,
                    uis: uis,
                    dark: dark,
                    cfg: cfg
                )
            }

        case .text:
            let effectiveState = currentEffectiveTextAttributes
            let capsuleFill = dark
                ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.07)
                : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.045)
            let capsuleBorder = dark
                ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12)
                : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.09)

            // 1. Font family selector capsule
            let fontBtnRect = CGRect(x: rect.minX + 7 * uis, y: rect.minY + 4 * uis, width: 112 * uis, height: height - 8 * uis)
            let fp = CGPath(roundedRect: fontBtnRect, cornerWidth: 5 * uis, cornerHeight: 5 * uis, transform: nil)
            ctx.addPath(fp)
            ctx.setFillColor(hoveredItemID == "text.family" ? hoverCircle : capsuleFill)
            ctx.fillPath()
            ctx.addPath(fp)
            ctx.setStrokeColor(capsuleBorder)
            ctx.setLineWidth(0.75)
            ctx.strokePath()

            let labelFont = NSFont.systemFont(ofSize: 11.0 * uis, weight: .medium)
            let attrs: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: textColor]
            let shortFam = effectiveState.family.count > 13 ? String(effectiveState.family.prefix(12)) + "…" : effectiveState.family
            let famSz = (shortFam as NSString).size(withAttributes: attrs)
            (shortFam as NSString).draw(
                at: NSPoint(x: fontBtnRect.minX + 7 * uis, y: fontBtnRect.midY - famSz.height * 0.5),
                withAttributes: attrs
            )
            // Crisp vector downward chevron
            let chevX = fontBtnRect.maxX - 9 * uis
            let chevY = fontBtnRect.midY
            ctx.setStrokeColor(textColor.withAlphaComponent(0.7).cgColor)
            ctx.setLineWidth(1.1 * uis)
            ctx.move(to: CGPoint(x: chevX - 2.6 * uis, y: chevY - 1.2 * uis))
            ctx.addLine(to: CGPoint(x: chevX, y: chevY + 1.6 * uis))
            ctx.addLine(to: CGPoint(x: chevX + 2.6 * uis, y: chevY - 1.2 * uis))
            ctx.strokePath()

            toolbarHitItems.append(ToolbarHitItem(
                id: "text.family",
                rect: fontBtnRect,
                tooltip: L10n.tr("字体", "Font", in: cfg.language),
                action: { [weak self] in self?.popFontMenu(from: fontBtnRect) },
                doubleClickAction: nil
            ))

            // 2. Bold & Italic toggles
            let bRect = CGRect(x: fontBtnRect.maxX + 4 * uis, y: rect.minY + 4 * uis, width: 24 * uis, height: height - 8 * uis)
            if effectiveState.bold || hoveredItemID == "text.bold" {
                ctx.setFillColor(effectiveState.bold ? activeHalo : hoverCircle)
                ctx.addPath(CGPath(roundedRect: bRect, cornerWidth: 5 * uis, cornerHeight: 5 * uis, transform: nil))
                ctx.fillPath()
            }
            drawSymbol("bold", in: bRect, pointSize: 11.0 * uis, color: effectiveState.bold ? (dark ? .white : NSColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 1)) : textColor)
            toolbarHitItems.append(ToolbarHitItem(id: "text.bold", rect: bRect, tooltip: L10n.tr("粗体", "Bold", in: cfg.language), action: { [weak self] in self?.toggleBold() }, doubleClickAction: nil))

            let iRect = CGRect(x: bRect.maxX + 2 * uis, y: rect.minY + 4 * uis, width: 24 * uis, height: height - 8 * uis)
            if effectiveState.italic || hoveredItemID == "text.italic" {
                ctx.setFillColor(effectiveState.italic ? activeHalo : hoverCircle)
                ctx.addPath(CGPath(roundedRect: iRect, cornerWidth: 5 * uis, cornerHeight: 5 * uis, transform: nil))
                ctx.fillPath()
            }
            drawSymbol("italic", in: iRect, pointSize: 11.0 * uis, color: effectiveState.italic ? (dark ? .white : NSColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 1)) : textColor)
            toolbarHitItems.append(ToolbarHitItem(id: "text.italic", rect: iRect, tooltip: L10n.tr("斜体", "Italic", in: cfg.language), action: { [weak self] in self?.toggleItalic() }, doubleClickAction: nil))

            // 3. Unified `- 24 +` stepper capsule
            let stepperRect = CGRect(x: iRect.maxX + 5 * uis, y: rect.minY + 4 * uis, width: 76 * uis, height: height - 8 * uis)
            let spPath = CGPath(roundedRect: stepperRect, cornerWidth: 5 * uis, cornerHeight: 5 * uis, transform: nil)
            ctx.addPath(spPath)
            ctx.setFillColor(capsuleFill)
            ctx.fillPath()
            ctx.addPath(spPath)
            ctx.setStrokeColor(capsuleBorder)
            ctx.setLineWidth(0.75)
            ctx.strokePath()

            let minusRect = CGRect(x: stepperRect.minX, y: stepperRect.minY, width: 22 * uis, height: stepperRect.height)
            let plusRect = CGRect(x: stepperRect.maxX - 22 * uis, y: stepperRect.minY, width: 22 * uis, height: stepperRect.height)
            let midRect = CGRect(x: minusRect.maxX, y: stepperRect.minY, width: stepperRect.width - 44 * uis, height: stepperRect.height)

            // Crisp vector minus / plus
            ctx.setStrokeColor(textColor.cgColor)
            ctx.setLineWidth(1.15 * uis)
            ctx.move(to: CGPoint(x: minusRect.midX - 3.6 * uis, y: minusRect.midY))
            ctx.addLine(to: CGPoint(x: minusRect.midX + 3.6 * uis, y: minusRect.midY))
            ctx.move(to: CGPoint(x: plusRect.midX - 3.6 * uis, y: plusRect.midY))
            ctx.addLine(to: CGPoint(x: plusRect.midX + 3.6 * uis, y: plusRect.midY))
            ctx.move(to: CGPoint(x: plusRect.midX, y: plusRect.midY - 3.6 * uis))
            ctx.addLine(to: CGPoint(x: plusRect.midX, y: plusRect.midY + 3.6 * uis))
            ctx.strokePath()

            let numFont = NSFont.monospacedDigitSystemFont(ofSize: 11.0 * uis, weight: .medium)
            let numAttrs: [NSAttributedString.Key: Any] = [.font: numFont, .foregroundColor: textColor]
            let sizeStr = "\(Int(effectiveState.size.rounded()))"
            let numSz = (sizeStr as NSString).size(withAttributes: numAttrs)
            (sizeStr as NSString).draw(
                at: NSPoint(x: midRect.midX - numSz.width * 0.5, y: midRect.midY - numSz.height * 0.5),
                withAttributes: numAttrs
            )

            toolbarHitItems.append(ToolbarHitItem(id: "text.size.down", rect: minusRect, tooltip: L10n.tr("减小字号", "Smaller Font", in: cfg.language), action: { [weak self] in self?.stepFontSize(-2) }, doubleClickAction: nil))
            toolbarHitItems.append(ToolbarHitItem(id: "text.size.up", rect: plusRect, tooltip: L10n.tr("增大字号", "Larger Font", in: cfg.language), action: { [weak self] in self?.stepFontSize(2) }, doubleClickAction: nil))

            if !visibleSwatchIndices.isEmpty {
                let sepX = pixelSnap(stepperRect.maxX + 6 * uis, lineWidth: 1.0)
                ctx.setStrokeColor(dividerColor)
                ctx.setLineWidth(1.0)
                ctx.move(to: CGPoint(x: sepX, y: rect.minY + 7 * uis))
                ctx.addLine(to: CGPoint(x: sepX, y: rect.maxY - 7 * uis))
                ctx.strokePath()
                drawInlineSwatches(
                    in: ctx,
                    indices: visibleSwatchIndices,
                    startX: sepX + 6 * uis,
                    rowRect: rect,
                    slotSide: swatchSlot,
                    gap: swatchGap,
                    uis: uis,
                    dark: dark,
                    cfg: cfg
                )
            }
        }
    }

    private func drawInlineSwatches(
        in ctx: CGContext,
        indices: [Int],
        startX: CGFloat,
        rowRect: CGRect,
        slotSide: CGFloat,
        gap: CGFloat,
        uis: CGFloat,
        dark: Bool,
        cfg: AirSnipConfig
    ) {
        var sx = startX
        let slotY = rowRect.midY - slotSide * 0.5
        for idx in indices {
            let itemID = "swatch.\(idx)"
            let itemRect = CGRect(x: sx, y: slotY, width: slotSide, height: slotSide)
            let isHovered = (hoveredItemID == itemID)
            let isActive = (activeColorIndex == idx)
            let swSide = (isHovered ? 16.6 : 15.2) * uis
            let swRect = CGRect(
                x: itemRect.midX - swSide * 0.5,
                y: itemRect.midY - swSide * 0.5,
                width: swSide,
                height: swSide
            )
            let col = cfg.swatchColors[idx]

            // Circular color dot
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: 1),
                blur: 2.0,
                color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.16)
            )
            ctx.setFillColor(col.cgColor)
            ctx.fillEllipse(in: swRect)
            ctx.restoreGState()

            // Crisp perimeter hairline so pure white / black swatches never vanish into glass
            let lum = (0.299 * Double(col.r) + 0.587 * Double(col.g) + 0.114 * Double(col.b)) / 255.0
            let rimColor = (dark && lum < 0.22)
                ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.28)
                : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.18)
            ctx.setStrokeColor(rimColor)
            ctx.setLineWidth(0.8)
            ctx.strokeEllipse(in: swRect)

            if isActive {
                let ring = swRect.insetBy(dx: -2.4 * uis, dy: -2.4 * uis)
                ctx.setStrokeColor(dark ? CGColor(srgbRed: 0.94, green: 0.94, blue: 0.96, alpha: 0.92) : CGColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 0.90))
                ctx.setLineWidth(1.4 * uis)
                ctx.strokeEllipse(in: ring)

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
                ctx.move(to: CGPoint(x: cx - 3.3 * uis, y: cy + 0.2 * uis))
                ctx.addLine(to: CGPoint(x: cx - 0.8 * uis, y: cy + 2.7 * uis))
                ctx.addLine(to: CGPoint(x: cx + 3.6 * uis, y: cy - 2.4 * uis))
                ctx.strokePath()
                ctx.restoreGState()
            }

            toolbarHitItems.append(ToolbarHitItem(
                id: itemID,
                rect: itemRect,
                tooltip: L10n.tr("双击自定义颜色", "Double-click to customize color", in: cfg.language),
                action: { [weak self] in self?.selectColorSwatch(idx) },
                doubleClickAction: { [weak self] in self?.openColorPicker(for: idx, anchorRect: itemRect) }
            ))
            sx += slotSide + gap
        }
    }

    private func drawColorPickerPopover(in ctx: CGContext) {
        guard var picker = colorPicker else { return }
        let pw: CGFloat = 220
        let ph: CGFloat = 202
        let anchorBar = (secondRowRect != .zero) ? secondRowRect : mainToolbarRect
        let swatchItem = toolbarHitItems.first(where: { $0.id == "swatch.\(picker.swatchIndex)" })?.rect ?? anchorBar
        let area = toolbarBounds
        var px = (swatchItem.midX - pw * 0.5).rounded()
        px = max(area.minX + 8, min(area.maxX - pw - 8, px))

        let stackBottom = max(mainToolbarRect.maxY, secondRowRect.maxY)
        let stackTop = (secondRowRect != .zero) ? min(mainToolbarRect.minY, secondRowRect.minY) : mainToolbarRect.minY
        let calloutGap: CGFloat = 8
        var placedBelow = true
        var py = (stackBottom + calloutGap).rounded()
        if py + ph > area.maxY - 8 {
            py = max(area.minY + 8, (stackTop - ph - calloutGap).rounded())
            placedBelow = false
        }

        let panelRect = CGRect(x: px, y: py, width: pw, height: ph)
        picker.panelRect = panelRect

        let dark = isDarkTheme
        let bubblePath = makeCalloutBubblePath(
            rect: panelRect,
            cornerRadius: 10.5,
            arrowX: swatchItem.midX,
            arrowOnTop: placedBelow,
            arrowWidth: 12.0,
            arrowHeight: 5.5
        )
        drawFrostedMaterial(
            in: ctx,
            path: bubblePath,
            sampleRect: panelRect,
            dark: dark,
            shadowOffsetY: 5,
            shadowBlur: 18,
            shadowAlpha: dark ? 0.38 : 0.24
        )

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let pureHue = ColorPalette.hsvToRGB(h: picker.hue, s: 1.0, v: 1.0)
        let liveColor = ColorPalette.hsvToRGB(h: picker.hue, s: picker.sat, v: picker.val)

        // 1. Smooth continuous 2D Saturation-Value gradient square
        let svRect = CGRect(x: panelRect.minX + 14, y: panelRect.minY + 14, width: pw - 28, height: 100)
        picker.svRect = svRect
        let svClip = CGPath(roundedRect: svRect, cornerWidth: 6.5, cornerHeight: 6.5, transform: nil)

        ctx.saveGState()
        ctx.addPath(svClip)
        ctx.clip()
        if let satGrad = CGGradient(
            colorsSpace: colorSpace,
            colors: [CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), pureHue.cgColor] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.drawLinearGradient(
                satGrad,
                start: CGPoint(x: svRect.minX, y: svRect.midY),
                end: CGPoint(x: svRect.maxX, y: svRect.midY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        if let valGrad = CGGradient(
            colorsSpace: colorSpace,
            colors: [CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0), CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.drawLinearGradient(
                valGrad,
                start: CGPoint(x: svRect.midX, y: svRect.minY),
                end: CGPoint(x: svRect.midX, y: svRect.maxY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        ctx.restoreGState()

        ctx.addPath(svClip)
        ctx.setStrokeColor(dark ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.16) : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14))
        ctx.setLineWidth(0.8)
        ctx.strokePath()

        // SV live-filled loupe ring (kept cleanly inside svRect even at 100% corner saturation/brightness)
        let rawKnobX = svRect.minX + CGFloat(picker.sat) * svRect.width
        let rawKnobY = svRect.minY + CGFloat(1.0 - picker.val) * svRect.height
        let knobX = max(svRect.minX + 5.5, min(svRect.maxX - 5.5, rawKnobX))
        let knobY = max(svRect.minY + 5.5, min(svRect.maxY - 5.5, rawKnobY))
        let svKnobRect = CGRect(x: knobX - 5.5, y: knobY - 5.5, width: 11, height: 11)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 1), blur: 3, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.42))
        ctx.setFillColor(liveColor.cgColor)
        ctx.fillEllipse(in: svKnobRect)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.setLineWidth(2.0)
        ctx.strokeEllipse(in: svKnobRect)
        ctx.restoreGState()

        // 2. Smooth 7-stop Rainbow Hue pill slider
        let hueRect = CGRect(x: svRect.minX, y: svRect.maxY + 11, width: svRect.width, height: 10)
        picker.hueRect = hueRect
        let hueClip = CGPath(roundedRect: hueRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
        ctx.saveGState()
        ctx.addPath(hueClip)
        ctx.clip()
        let hueStops: [CGColor] = [0.0, 60.0, 120.0, 180.0, 240.0, 300.0, 360.0].map {
            ColorPalette.hsvToRGB(h: $0, s: 1.0, v: 1.0).cgColor
        }
        let hueLocs: [CGFloat] = [0.0, 1.0 / 6.0, 2.0 / 6.0, 3.0 / 6.0, 4.0 / 6.0, 5.0 / 6.0, 1.0]
        if let hueGrad = CGGradient(colorsSpace: colorSpace, colors: hueStops as CFArray, locations: hueLocs) {
            ctx.drawLinearGradient(
                hueGrad,
                start: CGPoint(x: hueRect.minX, y: hueRect.midY),
                end: CGPoint(x: hueRect.maxX, y: hueRect.midY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        ctx.restoreGState()

        ctx.addPath(hueClip)
        ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14))
        ctx.setLineWidth(0.6)
        ctx.strokePath()

        let rawHueX = hueRect.minX + CGFloat(picker.hue / 360.0) * hueRect.width
        let hueKnobX = max(hueRect.minX + 5.0, min(hueRect.maxX - 5.0, rawHueX))
        let hueThumb = CGRect(x: hueKnobX - 6.5, y: hueRect.midY - 6.5, width: 13, height: 13)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 1), blur: 2.5, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.36))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fillEllipse(in: hueThumb)
        ctx.restoreGState()
        ctx.setFillColor(pureHue.cgColor)
        ctx.fillEllipse(in: hueThumb.insetBy(dx: 3.0, dy: 3.0))

        // 3. Circular quick swatches (2 rows x 6 cols)
        var quickRects: [(CGRect, RGBAColor)] = []
        let qTop = hueRect.maxY + 12
        let qSide: CGFloat = 18
        let qGapX = (svRect.width - qSide * 6) / 5.0
        for (idx, qc) in ColorPalette.quickColors.enumerated() {
            let r = idx / 6
            let c = idx % 6
            let qr = CGRect(
                x: svRect.minX + CGFloat(c) * (qSide + qGapX),
                y: qTop + CGFloat(r) * (qSide + 6),
                width: qSide,
                height: qSide
            )
            let qLum = (0.299 * Double(qc.r) + 0.587 * Double(qc.g) + 0.114 * Double(qc.b)) / 255.0
            ctx.setFillColor(qc.cgColor)
            ctx.fillEllipse(in: qr)
            ctx.setStrokeColor(
                (dark && qLum < 0.22)
                    ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.28)
                    : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.18)
            )
            ctx.setLineWidth(0.8)
            ctx.strokeEllipse(in: qr)
            if qc == liveColor {
                let ring = qr.insetBy(dx: -1.8, dy: -1.8)
                ctx.setStrokeColor(dark ? CGColor(srgbRed: 0.94, green: 0.94, blue: 0.96, alpha: 0.90) : CGColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 0.88))
                ctx.setLineWidth(1.3)
                ctx.strokeEllipse(in: ring)
            }
            quickRects.append((qr, qc))
        }
        picker.quickRects = quickRects
        self.colorPicker = picker
    }

    private func drawTooltipBubble(in ctx: CGContext, text: String, anchor: CGRect) {
        let dark = isDarkTheme
        let font = NSFont.systemFont(ofSize: 11.0, weight: .medium)
        let fg = dark
            ? NSColor(srgbRed: 0.957, green: 0.957, blue: 0.965, alpha: 1)
            : NSColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 1)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: fg]
        let sz = (text as NSString).size(withAttributes: attrs)
        let w = (sz.width + 14).rounded()
        let h = (sz.height + 8).rounded()
        let area = toolbarBounds
        let x = max(area.minX + 6, min(area.maxX - w - 6, (anchor.midX - w * 0.5).rounded()))
        var placedBelow = true
        var y = (anchor.maxY + 7).rounded()
        if y + h > area.maxY - 6 {
            y = (anchor.minY - h - 7).rounded()
            placedBelow = false
        }
        let rect = CGRect(x: x, y: y, width: w, height: h)
        tooltipDrawRect = rect
        let path = makeCalloutBubblePath(
            rect: rect,
            cornerRadius: 6.0,
            arrowX: anchor.midX,
            arrowOnTop: placedBelow,
            arrowWidth: 8.5,
            arrowHeight: 4.0
        )
        drawFrostedMaterial(
            in: ctx,
            path: path,
            sampleRect: rect,
            dark: dark,
            shadowOffsetY: 2.0,
            shadowBlur: 8.0,
            shadowAlpha: dark ? 0.30 : 0.14
        )
        (text as NSString).draw(
            at: NSPoint(x: rect.minX + (w - sz.width) * 0.5, y: rect.minY + (h - sz.height) * 0.5),
            withAttributes: attrs
        )
    }

    private func drawBanner(in ctx: CGContext, message: String) {
        let dark = isDarkTheme
        let font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let fg = dark
            ? NSColor(srgbRed: 0.957, green: 0.957, blue: 0.965, alpha: 1)
            : NSColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 1)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: fg]
        let sz = (message as NSString).size(withAttributes: attrs)
        let w = (sz.width + 28).rounded()
        let h = (sz.height + 14).rounded()
        let area = toolbarBounds
        let rect = CGRect(x: (area.midX - w * 0.5).rounded(), y: area.minY + 32, width: w, height: h)
        let path = CGPath(roundedRect: rect, cornerWidth: 8.5, cornerHeight: 8.5, transform: nil)
        drawFrostedMaterial(
            in: ctx,
            path: path,
            sampleRect: rect,
            dark: dark,
            shadowOffsetY: 3.0,
            shadowBlur: 12.0,
            shadowAlpha: dark ? 0.32 : 0.16
        )
        (message as NSString).draw(
            at: NSPoint(x: rect.minX + (w - sz.width) * 0.5, y: rect.minY + (h - sz.height) * 0.5),
            withAttributes: attrs
        )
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

    private func hitsAnnotationBorder(_ object: AnnotationObject, at point: ASPoint) -> Bool {
        object.hitTestFrameBorder(documentProjection.documentPoint(point), band: 6 / documentProjection.minimumScale)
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
        needsDisplay = true
    }

    private func updateWindowHits(at point: ASPoint, forClick: Bool = false) {
        let mode: HitMode
        if screenSnapshot?.windowsLocalTopDown.isEmpty != false || (!forClick && selection != nil) { mode = .disabled }
        else if windowPickerMode { mode = .picker }
        else if coordinator?.config.windowSnap == true { mode = .first(allowMaximized: coordinator?.isDirectLongshotCapture == true) }
        else { mode = .disabled }
        let key = HitKey(point: point, mode: mode, bounds: bounds)
        guard key != hitKey else { return }
        let previous = windowHits.first?.windowID
        switch mode {
        case .disabled: windowHits = []
        case .picker:
            windowHits = WindowSnapResolver.candidatesContaining(at: point, candidatesFrontToBack: windowCandidates,
                                                                allowMaximizedSnap: true)
        case .first(let allowMaximized):
            let front = WindowSnapResolver.resolveCandidate(at: point, candidatesFrontToBack: windowCandidates,
                                                           allowMaximizedSnap: allowMaximized)
            windowHits = front.map { [$0] } ?? []
        }
        if hitKey?.mode != mode || previous != windowHits.first?.windowID { windowDepthIndex = 0 }
        hitKey = key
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
                || count != windowHits.count || index != effectiveDepth { needsDisplay = true }
            return
        }

        // Toolbar hover & 400ms tooltip (EDT-10)
        var shouldRedraw = false
        if let hit = toolbarHitItems.first(where: { $0.rect.contains(pt.cgPoint) }) {
            if hoveredResizeHandle != nil {
                hoveredResizeHandle = nil
                shouldRedraw = true
            }
            if hoveredItemID != hit.id {
                hoveredItemID = hit.id
                activeTooltip = nil
                tooltipTask?.cancel()
                let tipText = hit.tooltip
                let anchor = hit.rect
                tooltipTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    guard !Task.isCancelled else { return }
                    self?.activeTooltip = (tipText, anchor)
                    self?.needsDisplay = true
                }
                shouldRedraw = true
            }
        } else {
            if let selObj = document.selectedObject,
               let cp = cornerHandleOnCanvas(for: selObj),
               pt.distance(to: cp) <= 8.0 {
                if hoveredItemID != "gizmo.corner" {
                    activeTooltip = nil
                    shouldRedraw = true
                    hoveredItemID = "gizmo.corner"
                    tooltipTask?.cancel()
                    let anchor = CGRect(x: cp.x - 5, y: cp.y - 5, width: 10, height: 10)
                    tooltipTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        guard !Task.isCancelled else { return }
                        self?.activeTooltip = (L10n.tr("圆角", "Corner Radius"), anchor)
                        self?.needsDisplay = true
                    }
                }
            } else if hoveredItemID != nil {
                hoveredItemID = nil
                activeTooltip = nil
                tooltipTask?.cancel()
                shouldRedraw = true
            }

            let nextKnot: ResizeHandle? = {
                guard !selectionLocked, !canPlaceText(at: pt, in: sel) else { return nil }
                for h in visibleSelectionHandles(for: sel) where pt.distance(to: h.position(in: sel)) <= 8.5 {
                    return h
                }
                return nil
            }()
            if hoveredResizeHandle != nextKnot {
                hoveredResizeHandle = nextKnot
                shouldRedraw = true
            }
        }

        if shouldRedraw {
            needsDisplay = true
        }
    }

    override func mouseMoved(with event: NSEvent) {
        coordinator?.mouseMoved(from: self, flags: event.modifierFlags)
    }

    override func mouseExited(with event: NSEvent) {
        coordinator?.mouseExited(from: self, at: event.timestamp)
    }

    fileprivate func clearTransientHover() {
        // A press can replace the hit stack before the pixels it produced have been repainted.
        var dirty = hoverPreviewDrawRect
        hoverPreviewDrawRect = .null
        // Keep the last hit stack for Tab depth and leave any in-flight click alone.
        hasPointerHover = false
        tooltipTask?.cancel()
        tooltipTask = nil
        if let id = hoveredItemID, let item = toolbarHitItems.first(where: { $0.id == id }) {
            dirty = dirty.union(item.rect)
        }
        if hoveredItemID == "gizmo.corner", let selected = document.selectedObject, let point = cornerHandleOnCanvas(for: selected) {
            dirty = dirty.union(CGRect(origin: point.cgPoint, size: .zero).insetBy(dx: -10, dy: -10))
        }
        if let handle = hoveredResizeHandle, let selection {
            dirty = dirty.union(CGRect(origin: handle.position(in: selection).cgPoint, size: .zero).insetBy(dx: -12, dy: -12))
        }
        if activeTooltip != nil { dirty = dirty.union(tooltipDrawRect) }
        activeTooltip = nil
        hoveredItemID = nil
        hoveredResizeHandle = nil
        if dirty.contains(bounds) { needsDisplay = true }
        else if !dirty.isNull { setNeedsDisplay(dirty.insetBy(dx: -8, dy: -8)) }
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
        case .creatingSelection, .drawingNewAnnotation, .adjustingColorSV, .adjustingColorHue:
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
        if selection != nil, toolbarHitItems.contains(where: { $0.rect.contains(pt.cgPoint) }) {
            return .pointingHand
        }
        if let picker = colorPicker, picker.panelRect.contains(pt.cgPoint) {
            return picker.quickRects.contains(where: { $0.0.contains(pt.cgPoint) }) ? .pointingHand : .crosshair
        }
        guard let sel = selection else {
            return windowPickerMode && hoveredWindowCandidate != nil ? .pointingHand : .crosshair
        }
        if spacePressed {
            return .openHand
        }
        if textEdit == nil, let selObj = document.selectedObject {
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
            if hitsAnnotationBorder(selObj, at: pt) {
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
        defer { coordinator?.refreshCursor(from: self) }

        var pt = ASPoint(convert(event.locationInWindow, from: nil))
        let editedTextID = textEdit?.object.id
        if entryState != nil, !toolbarHitItems.contains(where: { $0.id == ToolbarSlot.cancel.key && $0.rect.contains(pt.cgPoint) }) {
            coordinator?.draftInputChanged()
        }

        // 1. Color picker popover interaction
        if let picker = colorPicker {
            if picker.panelRect.contains(pt.cgPoint) {
                commitInlineEditorsIfNeeded()
                ownerController?.focusWindow()
                if picker.svRect.contains(pt.cgPoint) {
                    document.recordSnapshotForMutation()
                    dragOp = .adjustingColorSV(swatchIndex: picker.swatchIndex)
                    applyColorPickerSV(at: pt.cgPoint, swatchIndex: picker.swatchIndex)
                    return
                }
                if picker.hueRect.contains(pt.cgPoint) {
                    document.recordSnapshotForMutation()
                    dragOp = .adjustingColorHue(swatchIndex: picker.swatchIndex)
                    applyColorPickerHue(at: pt.cgPoint, swatchIndex: picker.swatchIndex)
                    return
                }
                for (qr, qc) in picker.quickRects where qr.contains(pt.cgPoint) {
                    document.recordSnapshotForMutation()
                    applySwatchColor(qc, at: picker.swatchIndex)
                    let hsv = ColorPalette.rgbToHSV(qc)
                    colorPicker?.hue = hsv.h
                    colorPicker?.sat = hsv.s
                    colorPicker?.val = hsv.v
                    needsDisplay = true
                    return
                }
                return
            } else {
                colorPicker = nil
                needsDisplay = true
            }
        }

        // 2. Toolbar hit check (with tactile press state & drag-out cancellation)
        if let hit = toolbarHitItems.first(where: { $0.rect.contains(pt.cgPoint) }) {
            if coordinator?.isScreenCapture != true { commitInlineEditorsIfNeeded() }
            ownerController?.focusWindow()
            if event.clickCount == 2, let dbl = hit.doubleClickAction {
                pressedItemID = nil
                dragOp = .none
                commitInlineEditorsIfNeeded()
                dbl()
            } else if hit.id == "text.family" {
                pressedItemID = nil
                dragOp = .none
                commitInlineEditorsIfNeeded()
                hit.action()
            } else {
                pressedItemID = hit.id
                dragOp = .pressingToolbarItem(id: hit.id)
                needsDisplay = true
            }
            return
        }

        if hasInlineEditor {
            commitInlineEditorsIfNeeded()
            needsDisplay = true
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
                needsDisplay = true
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

        // 4. Selected object handles & double-click actions (EDT-11 priority order)
        let visibleSelection = editedTextID == nil ? document.selectedObject : nil
        if let selObj = visibleSelection {
            // 4a. Double-click curve control handle -> reset straight arrow (EDT-3)
            if let curve = selObj.curveControlPoints {
                if pt.distance(to: documentProjection.canvasPoint(curve.c1)) <= 8.5 {
                    if event.clickCount == 2 {
                        document.updateObject(id: selObj.id, recordUndo: true) { _ = $0.resetCurveToStraight() }
                        needsDisplay = true
                        return
                    }
                    document.recordSnapshotForMutation()
                    dragOp = .adjustingCurveControl(id: selObj.id, controlIndex: 0)
                    return
                }
                if pt.distance(to: documentProjection.canvasPoint(curve.c2)) <= 8.5 {
                    if event.clickCount == 2 {
                        document.updateObject(id: selObj.id, recordUndo: true) { _ = $0.resetCurveToStraight() }
                        needsDisplay = true
                        return
                    }
                    document.recordSnapshotForMutation()
                    dragOp = .adjustingCurveControl(id: selObj.id, controlIndex: 1)
                    return
                }
            }
            // 4b. Corner radius circular handle
            if let cp = cornerHandleOnCanvas(for: selObj), pt.distance(to: cp) <= 8.0 {
                document.recordSnapshotForMutation()
                dragOp = .adjustingCornerRadius(id: selObj.id, box: selObj.boundingBox)
                return
            }
            // 4c. 8 object resize handles
            if let h = annotationResizeHandle(at: pt, for: selObj) {
                document.recordSnapshotForMutation()
                dragOp = .resizingObject(
                    id: selObj.id,
                    handle: h,
                    initialBox: selObj.boundingBox,
                    initialObject: selObj
                )
                return
            }
        }

        // 5. Selection 8 resize knots + 4 border edges
        if !selectionLocked, let h = hitSelectionResizeHandle(at: pt, in: sel) {
            dragOp = .resizingSelection(handle: h, initialRect: sel)
            needsDisplay = true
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
            document.recordSnapshotForMutation()
            dragOp = .movingObject(id: hitObj.id, lastPoint: pointInDocument)
            needsDisplay = true
            return
        }

        // 9. Selected object's 6pt frame border -> move object (EDT-11 channel 2)
        if let selObj = visibleSelection, hitsAnnotationBorder(selObj, at: pt) {
            document.recordSnapshotForMutation()
            dragOp = .movingObject(id: selObj.id, lastPoint: pointInDocument)
            return
        }

        // 10. Inside selection: move selection / select object when no tool active; Drawing-first when tool active!
        if sel.contains(pt) {
            guard let tool = activeTool else {
                if let hitObj = hitCandidate {
                    document.selectedID = hitObj.id
                    document.recordSnapshotForMutation()
                    dragOp = .movingObject(id: hitObj.id, lastPoint: pointInDocument)
                } else {
                    document.selectedID = nil
                    if !selectionLocked {
                        dragOp = .movingSelection(startMouse: pt, initialRect: sel)
                    }
                }
                needsDisplay = true
                return
            }

            if tool == .text {
                if let hc = hitCandidate, case .text = hc.kind {
                    document.selectedID = hc.id
                    needsDisplay = true
                } else {
                    beginInlineTextEdit(existingObject: nil, at: pointInDocument)
                }
                return
            }
            if tool == .number {
                // Place badge immediately on mouseDown, drag pulls out arrow tip!
                guard let n = document.nextMarkerNumber() else {
                    ToastHUD.show(L10n.tr("没有可用的下一号", "No next marker number available"), kind: .warning, above: window)
                    return
                }
                let obj = AnnotationObject(
                    style: AnnotationStyle(color: currentSwatchColor, lineWidth: currentLineWidth),
                    kind: .number(center: pointInDocument, tip: pointInDocument, number: n, fontSize: currentNumberFontSize)
                )
                document.add(obj, select: true)
                dragOp = .drawingNewAnnotation(origin: pointInDocument, draftObjectID: obj.id, hitCandidateID: nil)
                needsDisplay = true
                return
            }

            dragOp = .drawingNewAnnotation(origin: pointInDocument, draftObjectID: nil, hitCandidateID: hitCandidate?.id)
            return
        }

        // Outside selection: start a fresh selection if unlocked & unannotated
        if !selectionLocked {
            document.selectedID = nil
            if document.isEmpty {
                beginSelection(at: pt)
            }
            needsDisplay = true
        }
    }

    private func beginSelection(at point: ASPoint) {
        let start = SelectionStart(point: point, selection: selection, windowPickerMode: windowPickerMode)
        dragOp = .creatingSelection(start, moved: false)
        updateWindowHits(at: point, forClick: true)
        clickCandidate = resolvedWindowCandidate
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
        defer { coordinator?.refreshCursor(from: self, flags: event.modifierFlags) }
        let shift = event.modifierFlags.contains(.shift)
        let pointInDocument = documentProjection.documentPoint(clampedPt)

        switch dragOp {
        case .none:
            break

        case .pressingToolbarItem(let id):
            let inside = toolbarHitItems
                .first(where: { $0.id == id })?
                .rect
                .insetBy(dx: -8, dy: -8)
                .contains(rawPt.cgPoint) ?? false
            let nextPressed = inside ? id : nil
            if pressedItemID != nextPressed {
                pressedItemID = nextPressed
                needsDisplay = true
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
                needsDisplay = true
            }

        case .movingSelection(let startMouse, let initialRect):
            let dx = clampedPt.x - startMouse.x
            let dy = clampedPt.y - startMouse.y
            let nx = max(0, min(Double(bounds.width) - initialRect.width, initialRect.x + dx))
            let ny = max(0, min(Double(bounds.height) - initialRect.height, initialRect.y + dy))
            selection = ASRect(x: nx, y: ny, width: initialRect.width, height: initialRect.height)
            needsDisplay = true

        case .resizingSelection(let handle, let initialRect):
            cursorPoint = clampedPt
            selection = computeResizedRect(initial: initialRect, handle: handle, to: clampedPt, proportional: shift)
                .clampedToBounds(width: Double(bounds.width), height: Double(bounds.height))
            needsDisplay = true

        case .movingObject(let id, let lastPoint):
            var dx = pointInDocument.x - lastPoint.x
            var dy = pointInDocument.y - lastPoint.y
            if shift {
                if abs(dx) >= abs(dy) { dy = 0 } else { dx = 0 }
            }
            document.updateObject(id: id, recordUndo: false) { obj in
                obj.translate(dx: dx, dy: dy)
            }
            dragOp = .movingObject(id: id, lastPoint: ASPoint(lastPoint.x + dx, lastPoint.y + dy))
            needsDisplay = true

        case .resizingObject(let id, let handle, let initialBox, let initialObj):
            let newBox = computeResizedRect(initial: initialBox, handle: handle, to: pointInDocument, proportional: shift)
            guard newBox.width >= 4 && newBox.height >= 4 else { break }
            document.updateObject(id: id, recordUndo: false) { obj in
                obj = initialObj
                obj.applyResize(from: initialBox, to: newBox)
            }
            needsDisplay = true

        case .adjustingCornerRadius(let id, let box):
            let dx = max(0, box.maxX - pointInDocument.x)
            let dy = max(0, pointInDocument.y - box.minY)
            let dist = min(dx, dy)
            let newR = max(0, dist - 6.0)
            document.updateObject(id: id, recordUndo: false) { obj in
                obj.setCornerRadius(newR)
            }
            needsDisplay = true

        case .adjustingCurveControl(let id, let idx):
            document.updateObject(id: id, recordUndo: false) { obj in
                obj.setCurveControlPoint(index: idx, to: pointInDocument)
            }
            needsDisplay = true

        case .drawingNewAnnotation(let origin, let draftObjectID, let hitCandidateID):
            guard let sel = selection, let tool = activeTool else { break }
            let constrainedCanvasPoint = ASPoint(
                max(sel.minX, min(sel.maxX, clampedPt.x)),
                max(sel.minY, min(sel.maxY, clampedPt.y))
            )
            let constrainedPt = documentProjection.documentPoint(constrainedCanvasPoint)

            if tool == .number {
                if let draftID = draftObjectID {
                    let target = shift ? GeometrySnap.snapDirection(from: origin, to: constrainedPt) : constrainedPt
                    document.updateObject(id: draftID, recordUndo: false) { obj in
                        if case .number(let center, _, let n, let fs) = obj.kind {
                            obj.kind = .number(center: center, tip: target, number: n, fontSize: fs)
                        }
                    }
                    needsDisplay = true
                }
                return
            }

            let dist = documentProjection.canvasPoint(origin).distance(to: constrainedCanvasPoint)
            if draftObjectID == nil && dist < 3.0 {
                // Still within click hysteresis: don't spawn a tiny 1px shape (EDT-11)
                return
            }

            if tool == .freehand, let draftObjectID {
                document.updateObject(id: draftObjectID, recordUndo: false) { $0.appendFreehandSample(constrainedPt) }
                needsDisplay = true
                return
            }

            let kind = buildDraftKind(tool: tool, origin: origin, current: constrainedPt, shift: shift)
            if let draftID = draftObjectID {
                document.updateObject(id: draftID, recordUndo: false) { obj in
                    obj.kind = kind
                }
                dragOp = .drawingNewAnnotation(origin: origin, draftObjectID: draftID, hitCandidateID: hitCandidateID)
            } else {
                let newObj = AnnotationObject(
                    style: AnnotationStyle(color: currentSwatchColor, lineWidth: currentLineWidth),
                    kind: kind
                )
                document.add(newObj, select: true)
                dragOp = .drawingNewAnnotation(origin: origin, draftObjectID: newObj.id, hitCandidateID: nil)
            }
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer { coordinator?.endPreferenceGesture?() }
        guard ownerController != nil, coordinator?.phase == .editing else { return }
        let candidate = clickVersion == coordinator?.selectionVersion ? clickCandidate : nil
        clickCandidate = nil
        let finishedDrag = dragOp
        document.endGesture()
        dragOp = .none
        defer {
            displayCursorHitRegions()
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
            commitInlineEditorsIfNeeded()
            if wasActivePress, let hit = toolbarHitItems.first(where: { $0.id == id }) {
                hit.action()
            }
            needsDisplay = true

        case .creatingSelection(let start, let moved):
            if isProvisional {
                isProvisional = false
                let minimum: Double = coordinator?.isDirectLongshotCapture == true ? 24 : 4
                guard moved, let selection, selection.width >= minimum, selection.height >= minimum,
                      let owner = ownerController, coordinator?.protectsOtherSource(from: self) == false else {
                    self.selection = nil
                    needsDisplay = true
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
            } else if let sel = selection, (sel.width < 4 || sel.height < 4) {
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
            needsDisplay = true

        case .resizingSelection:
            needsDisplay = true

        case .drawingNewAnnotation(_, let draftObjectID, let hitCandidateID):
            if activeTool != .number && draftObjectID == nil {
                // Click without drag inside selection -> select hit object (or deselect if blank)! (EDT-11)
                document.selectedID = hitCandidateID
                needsDisplay = true
            }

        default:
            break
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let coordinator else { return }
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
            toolbarHitItems.removeAll()
            needsDisplay = true
            displayCursorHitRegions()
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
        needsDisplay = true
        return true
    }

    override func scrollWheel(with event: NSEvent) {
        defer {
            if event.phase == .ended || event.momentumPhase == .ended { coordinator?.endPreferenceGesture?() }
        }
        guard coordinator?.phase == .editing else { return }
        coordinator?.interact(with: self)
        guard selection != nil, textEdit == nil else { return }
        let delta = abs(event.scrollingDeltaY) > 0.01 ? event.scrollingDeltaY : event.deltaY
        guard abs(delta) > 0.01 else { return }
        if entryState != nil { coordinator?.draftInputChanged() }
        let step = delta > 0 ? 1.0 : -1.0

        // Adjust selected object or current tool defaults with mouse wheel!
        if let selObj = document.selectedObject {
            coordinator?.invalidateSelection()
            document.updateObject(id: selObj.id, recordUndo: true) { obj in
                switch obj.kind {
                case .blur(let a, let b, let br, let cr):
                    let nextR = max(4.0, min(64.0, br + step * 2.0))
                    currentBlurRadius = nextR
                    coordinator?.mutateConfig { $0.defaultBlurRadius = nextR }
                    obj.kind = .blur(a: a, b: b, blurRadius: nextR, cornerRadius: cr)
                case .text(let pos, let txt, let fs, let ff, let bold, let italic, _, _, let wrap):
                    let nextFS = max(10.0, min(96.0, fs + step * 2.0))
                    currentFontSize = nextFS
                    coordinator?.mutateConfig { $0.defaultFontSize = nextFS }
                    obj.kind = .text(pos: pos, text: txt, fontSize: nextFS, fontFamily: ff, bold: bold, italic: italic,
                                     wrappingWidth: wrap)
                case .number(let center, let tip, let n, let fs):
                    let nextFS = max(12.0, min(64.0, fs + step * 2.0))
                    currentNumberFontSize = nextFS
                    coordinator?.mutateConfig { $0.defaultNumberFontSize = nextFS }
                    obj.kind = .number(center: center, tip: tip, number: n, fontSize: nextFS)
                default:
                    let nextW = max(1.0, min(36.0, obj.style.lineWidth + step))
                    currentLineWidth = nextW
                    coordinator?.mutateConfig { $0.defaultLineWidth = nextW }
                    obj.style.lineWidth = nextW
                }
            }
            needsDisplay = true
            return
        }

        guard let tool = activeTool else { return }
        switch tool {
        case .blur:
            let nextR = max(4.0, min(64.0, currentBlurRadius + step * 2.0))
            currentBlurRadius = nextR
            coordinator?.mutateConfig { $0.defaultBlurRadius = nextR }
        case .text:
            let nextFS = max(10.0, min(96.0, currentFontSize + step * 2.0))
            currentFontSize = nextFS
            coordinator?.mutateConfig { $0.defaultFontSize = nextFS }
        case .number:
            let nextFS = max(12.0, min(64.0, currentNumberFontSize + step * 2.0))
            currentNumberFontSize = nextFS
            coordinator?.mutateConfig { $0.defaultNumberFontSize = nextFS }
        default:
            let nextW = max(1.0, min(36.0, currentLineWidth + step))
            currentLineWidth = nextW
            coordinator?.mutateConfig { $0.defaultLineWidth = nextW }
        }
        needsDisplay = true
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
            needsDisplay = true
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
        if entryState != nil, Int(event.keyCode) != kVK_Escape { coordinator?.draftInputChanged() }
        if textEdit != nil || activeNumberField != nil {
            if Int(event.keyCode) == kVK_Escape, textEdit?.editor.textView.hasMarkedText() != true {
                cancelInlineEditors()
                needsDisplay = true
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
            displayCursorHitRegions()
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
                needsDisplay = true
            } else {
                attemptCancel()
            }
        case kVK_Delete, kVK_ForwardDelete:
            if document.selectedID != nil { coordinator?.invalidateSelection() }
            if document.deleteSelected() {
                needsDisplay = true
            } else if foregroundImage?.window != nil, document.isEmpty {
                foregroundImage = nil
                selection = nil
                selectionLocked = false
                activeTool = nil
                windowPickerMode = true
                needsDisplay = true
            }
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
            let step = shift ? 5.0 : 1.0
            let dx = kc == kVK_LeftArrow ? -step : (kc == kVK_RightArrow ? step : 0)
            let dy = kc == kVK_UpArrow ? -step : (kc == kVK_DownArrow ? step : 0)
            if document.selectedID != nil {
                coordinator?.invalidateSelection()
                document.nudgeSelected(dx: dx, dy: dy, at: event.timestamp)
                needsDisplay = true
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
                needsDisplay = true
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

    private func selectTool(_ tool: AnnotationTool) {
        coordinator?.invalidateSelection()
        commitInlineEditorsIfNeeded()
        activeTool = (activeTool == tool) ? nil : tool
        document.selectedID = nil
        colorPicker = nil
        coordinator?.mutateConfig { $0.lastTool = tool }
        needsDisplay = true
    }

    private func selectLineWidthPreset(_ width: Double) {
        currentLineWidth = width
        coordinator?.mutateConfig { $0.defaultLineWidth = width }
        if let selID = document.selectedID {
            document.updateObject(id: selID, recordUndo: true) { $0.style.lineWidth = width }
        }
        needsDisplay = true
    }

    private func selectBlurRadiusPreset(_ radius: Double) {
        currentBlurRadius = radius
        coordinator?.mutateConfig { $0.defaultBlurRadius = radius }
        if let selID = document.selectedID {
            document.updateObject(id: selID, recordUndo: true) { obj in
                if case .blur(let a, let b, _, let cr) = obj.kind {
                    obj.kind = .blur(a: a, b: b, blurRadius: radius, cornerRadius: cr)
                }
            }
        }
        needsDisplay = true
    }

    private func selectColorSwatch(_ index: Int) {
        activeColorIndex = index
        coordinator?.mutateConfig { $0.activeColorIndex = index }
        let col = currentSwatchColor
        if let selID = document.selectedID {
            document.updateObject(id: selID, recordUndo: true) { $0.style.color = col }
        }
        needsDisplay = true
    }

    private func openColorPicker(for index: Int, anchorRect: CGRect) {
        selectColorSwatch(index)
        let col = currentSwatchColor
        let hsv = ColorPalette.rgbToHSV(col)
        colorPicker = ColorPickerState(swatchIndex: index, hue: hsv.h, sat: hsv.s, val: hsv.v)
        needsDisplay = true
    }

    private func applyColorPickerSV(at pt: CGPoint, swatchIndex: Int) {
        guard var picker = colorPicker else { return }
        let s = max(0.0, min(1.0, Double((pt.x - picker.svRect.minX) / max(1, picker.svRect.width))))
        let v = max(0.0, min(1.0, 1.0 - Double((pt.y - picker.svRect.minY) / max(1, picker.svRect.height))))
        picker.sat = s
        picker.val = v
        colorPicker = picker
        let rgb = ColorPalette.hsvToRGB(h: picker.hue, s: s, v: v)
        applySwatchColor(rgb, at: swatchIndex)
        needsDisplay = true
    }

    private func applyColorPickerHue(at pt: CGPoint, swatchIndex: Int) {
        guard var picker = colorPicker else { return }
        let h = max(0.0, min(359.9, Double((pt.x - picker.hueRect.minX) / max(1, picker.hueRect.width)) * 360.0))
        picker.hue = h
        colorPicker = picker
        let rgb = ColorPalette.hsvToRGB(h: h, s: picker.sat, v: picker.val)
        applySwatchColor(rgb, at: swatchIndex)
        needsDisplay = true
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
        needsDisplay = true
    }

    private func performUndo() {
        commitInlineEditorsIfNeeded()
        guard document.canUndo else { return }
        coordinator?.invalidateSelection()
        document.undo()
        endDrag()
        needsDisplay = true
    }

    private func performRedo() {
        commitInlineEditorsIfNeeded()
        guard document.canRedo else { return }
        coordinator?.invalidateSelection()
        document.redo()
        endDrag()
        needsDisplay = true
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
        needsDisplay = true
    }

    private func toggleBold() {
        let nextBold = !currentEffectiveTextAttributes.bold
        textBold = nextBold
        coordinator?.mutateConfig { $0.defaultFontBold = nextBold }
        updateSelectedTextTypography { $0.bold = nextBold }
        needsDisplay = true
    }

    private func toggleItalic() {
        let nextItalic = !currentEffectiveTextAttributes.italic
        textItalic = nextItalic
        coordinator?.mutateConfig { $0.defaultFontItalic = nextItalic }
        updateSelectedTextTypography { $0.italic = nextItalic }
        needsDisplay = true
    }

    private func stepFontSize(_ delta: Double) {
        let cur = currentEffectiveTextAttributes.size
        let next = max(10.0, min(96.0, cur + delta))
        currentFontSize = next
        coordinator?.mutateConfig { $0.defaultFontSize = next }
        updateSelectedTextTypography { $0.size = next }
        needsDisplay = true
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
        needsDisplay = true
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
        needsDisplay = true
        return true
    }

    func controlTextDidChange(_ notification: Notification) { coordinator?.draftInputChanged() }

    @objc private func onCommitNumberField(_ sender: NSTextField) {
        commitInlineEditorsIfNeeded()
        needsDisplay = true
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
        needsDisplay = true
    }

    private func cancelInlineEditors() {
        coordinator?.draftInputChanged()
        closeTextEditor()
        activeNumberField?.removeFromSuperview()
        activeNumberField = nil
        editingNumberObjectID = nil
        window?.makeFirstResponder(self)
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
        blurredBackdropCGImage = nil
        coordinator?.clearPixelCache()
        source = .screen(CapturedScreenSnapshot(
            screen: screen,
            frameInGlobalAppKit: frame,
            frameTopDown: screenSnapshot?.frameTopDown ?? ASRect(x: 0, y: 0, width: frame.width, height: frame.height),
            cgImage: cg,
            backingScale: Double(cg.width) / max(1.0, Double(bounds.width)),
            windowsLocalTopDown: []
        ))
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
        needsDisplay = true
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
            self.activeTool = nil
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
            self.needsDisplay = true
            self.displayCursorHitRegions()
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

    private enum SelectionOutput {
        case flatImage, clipboard
    }

    private func bakeCurrentSelectionOutput() -> CGImage? {
        prepareSelectionOutput(for: .flatImage)?.image
    }

    private func prepareSelectionOutput(for destination: SelectionOutput) -> PinAnnotationOutput? {
        document.endNudge()
        guard let coordinator, coordinator.phase == .editing else { return nil }
        commitInlineEditorsIfNeeded()
        guard let sel = drawableSelection else { return nil }
        let raw = cropRawSelectionImage()
        let image = annotationImage
        var state: PinAnnotationState?
        let output: CGImage
        if document.isEmpty, !coordinator.isPinAnnotation {
            guard let raw, let prepared = image == nil ? independentPinCrop(raw) : raw else {
                warnPixelPreparation()
                return nil
            }
            output = prepared
        } else {
            let rect = image?.projectedRect ?? sel
            let scale = image?.pixelsPerPoint ?? CGSize(width: canvasBackingScale, height: canvasBackingScale)
            let origin: ASPoint
            if image?.pinProjection != nil {
                origin = ASPoint(0, 0)
            } else {
                origin = image == nil ? selectionPixelOrigin : ASPoint(rect.minX, rect.minY)
            }
            guard let raw, let baked = bakeAnnotations(on: raw, objects: document.objects, origin: origin, pixelsPerPoint: scale) else { return nil }
            output = baked
            if destination == .clipboard, !document.isEmpty, image?.window?.includeShadow != true,
               let base = image == nil ? independentPinCrop(raw) : raw,
               base.width == baked.width, base.height == baked.height {
                state = PinAnnotationState(baseImage: base, pixelsPerPoint: scale, document: snapshot(relativeTo: origin))
            }
        }
        if let image, image.window?.includeShadow == true {
            return PinAnnotationOutput(image: coordinator.addWindowShadow(output, image.outputScale) ?? output, state: nil)
        }
        return PinAnnotationOutput(image: output, state: state)
    }

    private func snapshot(relativeTo origin: ASPoint) -> AnnotationDocument.Snapshot {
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

    private func preparePinOutput() -> PinAnnotationOutput? {
        document.endNudge()
        guard let coordinator, coordinator.phase == .editing else { return nil }
        commitInlineEditorsIfNeeded()
        guard let sel = drawableSelection else { return nil }
        let fixed = annotationImage
        guard let raw = cropRawSelectionImage() else {
            warnPixelPreparation()
            return nil
        }
        if !coordinator.isPinAnnotation, coordinator.onCompletePin == nil, let canPrepare = coordinator.canPrepareNewPin {
            let stride = document.isEmpty && fixed != nil ? raw.bytesPerRow : 0
            let bytes = PixelCost.bytes(width: raw.width, height: raw.height, stride: stride) ?? Int.max
            guard canPrepare(bytes) else { return nil }
        }
        guard let base = fixed == nil ? independentPinCrop(raw) : raw else {
            warnPixelPreparation()
            return nil
        }
        guard !document.isEmpty else { return PinAnnotationOutput(image: base, state: nil) }

        let pixelsPerPoint = fixed?.pixelsPerPoint ?? CGSize(width: canvasBackingScale, height: canvasBackingScale)
        let origin = fixed == nil ? selectionPixelOrigin : ASPoint(sel.minX, sel.minY)
        let snapshot = entryState == nil ? snapshot(relativeTo: origin) : document.snapshot
        let committed = coordinator.pinBeingAnnotated
        let image: CGImage
        if let committed, snapshot.objects == entryState?.document.objects {
            image = committed.cgImage
        } else {
            guard let baked = bakeAnnotations(on: base, objects: snapshot.objects, origin: ASPoint(0, 0),
                                              pixelsPerPoint: pixelsPerPoint) else { return nil }
            image = baked
        }
        if var state = committed?.pinAnnotationState, state.assetID == entryState?.assetID {
            state.document = snapshot
            return PinAnnotationOutput(image: image, state: state)
        }
        let state = PinAnnotationState(baseImage: base, pixelsPerPoint: pixelsPerPoint, document: snapshot)
        return PinAnnotationOutput(image: image, state: state)
    }

    private var outputBackingScale: Double {
        annotationImage?.outputScale ?? canvasBackingScale
    }

    private func finishPrimaryAction() {
        if coordinator?.isPinAnnotation == true {
            guard let output = preparePinOutput() else { return }
            coordinator?.finishPrimaryAction(output, scale: outputBackingScale, source: ownerController?.sourceID)
            return
        }
        guard let output = prepareSelectionOutput(for: .clipboard) else { return }
        coordinator?.finishPrimaryAction(output, scale: outputBackingScale, source: ownerController?.sourceID)
    }

    private func triggerSaveOutput(forceDialog: Bool = false) {
        if coordinator?.isPinAnnotation == true {
            guard let output = preparePinOutput() else { return }
            coordinator?.finishWithSave(output, scale: outputBackingScale, forceDialog: forceDialog, source: ownerController?.sourceID)
            return
        }
        guard let out = bakeCurrentSelectionOutput() else { return }
        coordinator?.finishWithSave(image: out, scale: outputBackingScale, forceDialog: forceDialog, source: ownerController?.sourceID)
    }

    func triggerPinOutput() {
        guard let sel = selection, let output = preparePinOutput() else { return }
        let appKitOrigin = window?.convertPoint(toScreen: convert(CGPoint(x: sel.minX, y: sel.maxY), to: nil))
        coordinator?.finishWithPin(output, scale: outputBackingScale, appKitOrigin: appKitOrigin)
    }

    private func triggerOCR() {
        document.endNudge()
        guard let coordinator, let sel = selection else { return }
        let image: CGImage?
        if coordinator.isPinAnnotation {
            image = bakeCurrentSelectionOutput()
        } else {
            // OCR-4: Ordinary captures still recognize the unannotated selection.
            image = cropRawSelectionImage().flatMap { annotationImage == nil ? independentPinCrop($0) : $0 }
        }
        guard let image else { return }
        let centerScreen = window?.convertPoint(toScreen: convert(CGPoint(x: sel.midX, y: sel.midY), to: nil))
        coordinator.finishWithOCR(image: image, anchorScreenPoint: centerScreen, source: ownerController?.sourceID)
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

    private func buildDraftKind(
        tool: AnnotationTool,
        origin: ASPoint,
        current: ASPoint,
        shift: Bool
    ) -> AnnotationKind {
        switch tool {
        case .rect:
            let end = shift ? GeometrySnap.squareCorner(from: origin, to: current) : current
            return .rect(a: origin, b: end, cornerRadius: 0, filled: fillEnabled)
        case .ellipse:
            let end = shift ? GeometrySnap.squareCorner(from: origin, to: current) : current
            return .ellipse(a: origin, b: end, filled: fillEnabled)
        case .highlight:
            let end = shift ? GeometrySnap.squareCorner(from: origin, to: current) : current
            return .highlight(a: origin, b: end, cornerRadius: 4)
        case .blur:
            let end = shift ? GeometrySnap.squareCorner(from: origin, to: current) : current
            return .blur(a: origin, b: end, blurRadius: currentBlurRadius, cornerRadius: 0)
        case .glow:
            let end = shift ? GeometrySnap.squareCorner(from: origin, to: current) : current
            return .glow(a: origin, b: end, cornerRadius: 6)
        case .arrow:
            let end = shift ? GeometrySnap.snapDirection(from: origin, to: current) : current
            return .straightArrow(from: origin, to: end)
        case .line:
            let end = shift ? GeometrySnap.snapDirection(from: origin, to: current) : current
            return .line(from: origin, to: end)
        case .freehand:
            return .freehand(points: [origin, current])
        case .number:
            let end = shift ? GeometrySnap.snapDirection(from: origin, to: current) : current
            return .number(center: origin, tip: end, number: 1, fontSize: currentNumberFontSize)
        case .text:
            return .text(pos: origin, text: "", fontSize: currentFontSize, fontFamily: currentFontFamily, bold: textBold, italic: textItalic, measuredWidth: 20, measuredHeight: 24)
        }
    }

    private func computeResizedRect(initial: ASRect, handle: ResizeHandle, to pt: ASPoint, proportional: Bool) -> ASRect {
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
            if w / max(1, h) > aspect {
                let targetH = w / aspect
                if handle == .topLeft || handle == .topRight || handle == .top {
                    y0 = y1 - (y1 >= y0 ? targetH : -targetH)
                } else {
                    y1 = y0 + (y1 >= y0 ? targetH : -targetH)
                }
            } else {
                let targetW = h * aspect
                if handle == .topLeft || handle == .bottomLeft || handle == .left {
                    x0 = x1 - (x1 >= x0 ? targetW : -targetW)
                } else {
                    x1 = x0 + (x1 >= x0 ? targetW : -targetW)
                }
            }
        }
        return ASRect.between(ASPoint(x0, y0), ASPoint(x1, y1))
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
