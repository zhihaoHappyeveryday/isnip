import AppKit
import Carbon
import CoreGraphics
import QuartzCore
import AirSnipCore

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

    var screen: NSScreen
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
    private(set) var windowPickerMode: Bool {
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
    private(set) var hasPointerHover = false
    var showsColorCopyConfirmation = false {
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

    var hasOpenColorPicker: Bool { colorPicker != nil }
    private var colorPicker: ChromeColorPicker?

    private struct TextEdit {
        let editor: InlineAnnotationTextEditor
        let object: AnnotationObject
        let isNew: Bool
    }
    private var textEdit: TextEdit?

    private var activeNumberField: NSTextField?
    private var editingNumberObjectID: UUID?
    var hasInlineEditor: Bool { textEdit != nil || activeNumberField != nil }

    // Double-Esc cancel guard (ADR 0027)
    private var isProvisional = false
    var hasCommittedSelection: Bool { selection != nil && !isProvisional }
    var editRevision: UInt64 { document.revision }
    var hasDraft: Bool { !document.isEmpty || hasInlineEditor || document.canUndo || document.canRedo }
    var retentionMessage: String {
        hasInlineEditor || !document.isEmpty
            ? L10n.tr("已保留标注，按 Esc 可退出", "Annotations kept. Press Esc to exit")
            : L10n.tr("已保留编辑历史，按 Esc 可退出", "Edit history kept. Press Esc to exit")
    }
    var requiresDiscardConfirmation: Bool {
        guard let entryState else { return hasDraft }
        return document.objects != entryState.document.objects || hasInlineEditor
    }
    var protectsSource: Bool { selectionLocked || hasDraft }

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

    init(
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

    func ownsCursor(at point: ASPoint) -> Bool {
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

    func endDrag() {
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

    func releaseResources() {
        surface.detach()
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

    func clearForReselection() {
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

    func prepareForPresentation() {
        // A view used only for hit testing or export has no live backing to retain.
        if !surface.isAttached { bindSurface() }
        repaint()
    }

    private func bindSurface() {
        wantsLayer = true
        surface.attach(
            to: layer,
            foreground: { [weak self] ctx, _ in self?.drawForeground(in: ctx) },
            committed: { [weak self] ctx, dirty in
                guard let self else { return }
                observeLayerDraw?(.committed, dirty)
                drawCommitted(in: ctx, dirty: dirty)
            },
            active: { [weak self] ctx, dirty in
                guard let self else { return }
                observeLayerDraw?(.active, dirty)
                drawActive(in: ctx, dirty: dirty)
            },
            chrome: { [weak self] ctx, dirty in
                guard let self, let displayedChrome else { return }
                observeLayerDraw?(.chrome, dirty)
                drawChrome(displayedChrome, in: ctx, dirty: dirty, loupeCache: loupeCache)
            }
        )
    }

    func repaint() {
        guard surface.isAttached else { return }
        let scale = layerScale
        let reproject = surface.needsProjection(bounds: bounds, scale: scale)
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
        CATransaction.withoutActions {
            var damage = CanvasDamage(reproject: reproject, backing: displayedBacking != backing || reproject,
                                      mask: displayedMask != mask || reproject)
            if damage.reproject { surface.project(to: bounds, scale: scale) }
            if damage.backing {
                if displayedBacking?.desktop !== backing.desktop {
                    surface.setDesktop(backing.desktop)
                    observeLayerDraw?(.backing, bounds)
                }
                displayedBacking = backing
                surface.setForegroundVisible(backing.image != nil, bounds: bounds)
                if backing.image != nil { observeLayerDraw?(.backing, bounds) }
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
            ctx.drawFlipped(image, in: visible)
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
        ctx.drawFlipped(snapshot.cgImage, in: CGRect(origin: .zero, size: bounds.size))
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

    var entryBlurIDs: Set<UUID> {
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

    func blurPreviewTileReady(in rect: CGRect) {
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

    func resetWindowHits() {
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

    func trackPointer(at pt: ASPoint) {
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

    func clearTransientHover() {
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

    var dragCursor: NSCursor? {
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

    func hoverCursor(at pt: ASPoint, flags: NSEvent.ModifierFlags) -> NSCursor {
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

    func handleRightClickDuringDrag() {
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

    func finishLocalRightClick() -> Bool {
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

    func acceptsPointerKey(_ key: CaptureSessionCoordinator.PointerKey) -> Bool {
        switch key {
        case .space: return selection != nil || coordinator?.canToggleWindowPickerWithSpace == true
        case .cycleWindow: return selection == nil && windowPickerMode
        case .copyColor: return selection == nil && screenSnapshot != nil
        }
    }

    func performPointerKey(_ key: CaptureSessionCoordinator.PointerKey, at point: ASPoint, shift: Bool) {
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

    private func updateColorPicker(swatchIndex: Int, mutate: (inout ChromeColorPicker) -> Void) {
        guard var picker = colorPicker else { return }
        mutate(&picker)
        colorPicker = picker
        applySwatchColor(ColorPalette.hsvToRGB(h: picker.hue, s: picker.sat, v: picker.val), at: swatchIndex)
    }

    private func applyColorPickerSV(at pt: CGPoint, swatchIndex: Int) {
        guard let rect = chromeLayout.colorPickerGeometry?.svRect else { return }
        updateColorPicker(swatchIndex: swatchIndex) { picker in
            picker.sat = max(0.0, min(1.0, Double((pt.x - rect.minX) / max(1, rect.width))))
            picker.val = max(0.0, min(1.0, 1.0 - Double((pt.y - rect.minY) / max(1, rect.height))))
        }
    }

    private func applyColorPickerHue(at pt: CGPoint, swatchIndex: Int) {
        guard let rect = chromeLayout.colorPickerGeometry?.hueRect else { return }
        updateColorPicker(swatchIndex: swatchIndex) { picker in
            picker.hue = max(0.0, min(359.9, Double((pt.x - rect.minX) / max(1, rect.width)) * 360.0))
        }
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

    private func performHistory(redo: Bool) {
        commitInlineEditorsIfNeeded()
        guard redo ? document.canRedo : document.canUndo else { return }
        coordinator?.invalidateSelection()
        if redo { document.redo() } else { document.undo() }
        endDrag()
    }

    private func performUndo() { performHistory(redo: false) }
    private func performRedo() { performHistory(redo: true) }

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

    private func toggleTextTrait(
        _ field: ReferenceWritableKeyPath<OverlayCanvasView, Bool>,
        configKey: WritableKeyPath<AirSnipConfig, Bool>,
        typographyKey: WritableKeyPath<TextTypography, Bool>
    ) {
        let next = !currentEffectiveTextAttributes[keyPath: typographyKey]
        self[keyPath: field] = next
        coordinator?.mutateConfig { $0[keyPath: configKey] = next }
        updateSelectedTextTypography { $0[keyPath: typographyKey] = next }
    }

    private func toggleBold() { toggleTextTrait(\.textBold, configKey: \.defaultFontBold, typographyKey: \.bold) }
    private func toggleItalic() { toggleTextTrait(\.textItalic, configKey: \.defaultFontItalic, typographyKey: \.italic) }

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

    static func copyCropPixels(_ crop: CGImage) -> CGImage? {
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
