import AppKit
import Carbon
import Combine
import AirSnipCore

@MainActor
public final class PinManager: ObservableObject {
    let annotationCompressionQueue = DispatchQueue(label: "io.zzusec.isnip.pin-base-png", qos: .background)
    var encodeAnnotationBase = PinBaseImagePNG.encode
    var decodeAnnotationBase = PinBaseImagePNG.decode
    let coldStore: PinColdStore

    func compressAnnotationBase(_ job: PinBaseImageCompression, completion: @escaping @MainActor (Data?) -> Void) {
        let encode = encodeAnnotationBase
        annotationCompressionQueue.async {
            let data = autoreleasepool { job.encode(using: encode) }
            guard !job.isCancelled else { return }
            DispatchQueue.main.async { completion(data) }
        }
    }

    enum VisibilityAction {
        case hideAll
        case showAll
    }

    struct PinDisplay {
        let id: CGDirectDisplayID?
        let frame: CGRect
        let visibleFrame: CGRect
    }

    public struct HistoryRestoreRequest {
        fileprivate let hideAllGeneration: UUID
    }

    private struct HiddenPin {
        let id: ObjectIdentifier
        let frame: CGRect
        let displays: [PinDisplay]
    }

    private final class RevealBatch {
        let order: [HiddenPin]
        var remaining: ArraySlice<HiddenPin>
        var reading = 0
        var failed = false

        init(_ order: [HiddenPin]) {
            self.order = order
            remaining = order[...]
        }
    }

    private enum AdmissionLimit {
        case count
        case oversizedImage
    }

    @Published public private(set) var windows: [PinWindowController] = []
    // Front to back, independent of temporary window ordering or occlusion.
    private var hiddenPins: [HiddenPin] = []
    private var hideAllGeneration = UUID()
    private var revealBatch: RevealBatch?
    private(set) var pendingRevealReads = 0
    private var pendingRevealBytes = 0
    private var revealPressure: DispatchSourceMemoryPressure?
    private var revealUnderPressure = false
    // Keep the proven serial path unless this host's reveal gate admits more lanes.
    var coldRevealParallelism = 1
    var readColdPinForReveal: (PinColdStore.Original) -> PinAnnotationOutput? = { $0.loadPin() }
    struct VisibleSpill {
        let schedule: (DispatchTimeInterval, DispatchWorkItem) -> Void
        let publishCopy: (DeferredClipboard.Source, DeferredClipboard.Annotation?) -> OutputService.ClipboardPublication?
    }

    // Opt-in until both the window and clipboard gates admit visible spill.
    var visibleSpill: VisibleSpill?
    var isCaptureBlockingPinVisibility: () -> Bool = { false }
    var onHiddenPinCountChanged: (() -> Void)?
    var visibilityDisplays: () -> [PinDisplay] = {
        NSScreen.screens.map { PinDisplay(id: $0.captureID, frame: $0.frame, visibleFrame: $0.visibleFrame) }
    }
    let pasteboard: NSPasteboard
    var copyAnnotationOutput: ((PinAnnotationOutput, Double, CGDirectDisplayID?) -> Void)?
    var writeOriginalText: (String) -> Bool
    let history: ClosedPinHistory
    private let historyCloseTime: () -> Date
    private let historyRootURL: (AirSnipConfig) -> URL
    private var preparingOversizedRestore = false
    var cleanMountedWorkspaces: (() -> Void)?
    private var historyMountObserver: AnyCancellable?
    private var historyActions: [() -> Void] = []
    private var isSubmittingHistoryActions = false
    private var isUpdatingHistoryLimit = false
    private var pendingBorder: (id: UUID, shown: Bool)?
    private var pendingTransfers: [UUID: ClosedPinHistory.Transfer] = [:]
    private(set) var quitFailed = false
    private(set) var isQuitting = false
    let saves = SaveOperations()
    public var onRequestAnnotatePin: ((PinWindowController) -> Void)?
    public var onRequestOCRPin: ((PinWindowController) -> Void)?
    fileprivate var pinOCRRequest: UUID?
    var onWillCloseAll: (() -> Void)?
    public var getConfig: (() -> AirSnipConfig)?
    public var updateConfig: ((@escaping (inout AirSnipConfig) -> Void) -> Void)?

    public convenience init(pasteboard: NSPasteboard = .general) {
        let temporaryHistory = TemporaryPinHistoryDirectory()
        self.init(pasteboard: pasteboard, historyConfigURL: nil) { _ in temporaryHistory.url }
    }

    init(
        pasteboard: NSPasteboard,
        historyConfigURL: URL?,
        historyCloseTime: @escaping () -> Date = Date.init,
        historyLimit: Int = AirSnipConfig.defaultPinHistoryLimit,
        beforeLoad: @escaping () -> Void = {},
        readHistoryImage: @escaping (URL) -> CGImage? = ClosedPinHistory.readImageFile,
        historyRootURL: @escaping (AirSnipConfig) -> URL
    ) {
        self.pasteboard = pasteboard
        writeOriginalText = { OutputService.copyStringToClipboard($0, to: pasteboard) }
        self.historyCloseTime = historyCloseTime
        self.historyRootURL = historyRootURL
        let coldRoot = historyConfigURL?.deletingPathExtension().appendingPathExtension("pin-cold")
            ?? FileManager.default.temporaryDirectory
        coldStore = PinColdStore(root: coldRoot, writeQueue: annotationCompressionQueue)
        history = ClosedPinHistory(configURL: historyConfigURL, limit: historyLimit, beforeLoad: beforeLoad, readImage: readHistoryImage)
        history.onFailure = { [weak self] failure in
            guard let self else { return }
            if !self.isQuitting {
                self.showHistoryFailure(failure)
            }
        }
        historyMountObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.history.retryCleanup()
                self?.cleanMountedWorkspaces?()
            }
    }

    func didSave(_ outcome: OutputService.SaveOutcome, source: CGDirectDisplayID?) {
        if let changes = outcome.updatePreferences { updateConfig?(changes) }
        if getConfig?().showCompletionToast ?? true {
            ToastHUD.show(L10n.tr("已保存", "Saved"), kind: .success, sourceDisplayID: source)
        }
    }

    public var count: Int { windows.count }
    var hiddenCount: Int { hiddenPins.count }
    var visibleCount: Int { count - hiddenCount }
    var hiddenWindowNumbers: Set<Int> {
        Set(windows.filter { isUserHidden($0) }.map(\.window.windowNumber))
    }
    public var hasClickThroughPins: Bool { windows.contains { $0.isClickThrough } }

    var allowsVisibilityChanges: Bool { !isQuitting && !isCaptureBlockingPinVisibility() }

    var toggleVisibilityAction: VisibilityAction? {
        if visibleCount > 0 { return .hideAll }
        return hiddenCount > 0 ? .showAll : nil
    }

    fileprivate func isUserHidden(_ pin: PinWindowController) -> Bool {
        frameBeforeHiding(pin) != nil
    }

    fileprivate func frameBeforeHiding(_ pin: PinWindowController) -> CGRect? {
        hiddenPins.first { $0.id == ObjectIdentifier(pin) }?.frame
    }

    func toggleVisibility() {
        guard let action = toggleVisibilityAction else { return }
        changeVisibility(action)
    }

    func changeVisibility(_ action: VisibilityAction) {
        guard allowsVisibilityChanges else { return }
        switch action {
        case .hideAll: hideAllPins()
        case .showAll: showAllPins()
        }
    }

    private func orderedVisiblePins() -> [PinWindowController] {
        let visible = windows.filter { !isUserHidden($0) }
        let byNumber = Dictionary(uniqueKeysWithValues: visible.map { ($0.window.windowNumber, $0) })
        let windowNumbers = NSWindow.windowNumbers(options: [.allSpaces]) ?? []
        return windowNumbers.compactMap { byNumber[$0.intValue] }
    }

    func cancelShowingHiddenPins() { revealBatch = nil }

    private func hideAllPins() {
        cancelShowingHiddenPins()
        guard visibleCount > 0 else { return }
        let ordered = orderedVisiblePins()
        let orderedIDs = Set(ordered.map(ObjectIdentifier.init))
        // Unordered windows have no live Z-order. Keep them behind the ordered group.
        let unordered = windows.filter { !isUserHidden($0) && !orderedIDs.contains(ObjectIdentifier($0)) }
        let hiding = ordered + unordered
        let displays = visibilityDisplays()
        let batch = hiding.map { HiddenPin(id: ObjectIdentifier($0), frame: $0.window.frame, displays: displays) }
        hideAllGeneration = UUID()
        hiddenPins.insert(contentsOf: batch, at: 0)
        for pin in hiding { pin.hide() }
        onHiddenPinCountChanged?()
        for pin in hiding { pin.spillIfHidden() }
    }

    private func showAllPins() {
        guard hiddenCount > 0, revealBatch == nil else { return }
        let batch = RevealBatch(hiddenPins)
        revealBatch = batch
        let byID = Dictionary(uniqueKeysWithValues: windows.map { (ObjectIdentifier($0), $0) })
        let displays = visibilityDisplays()
        var windowAbove = orderedVisiblePins().last?.window.windowNumber
        for hidden in batch.order {
            guard let pin = byID[hidden.id], pin.residentImage != nil else { continue }
            pin.cancelColdWrite()
            reveal(pin, hidden: hidden, displays: displays, relativeTo: windowAbove)
            windowAbove = pin.window.windowNumber
        }
        onHiddenPinCountChanged?()
        revealCold()
    }

    private func revealCold() {
        guard let batch = revealBatch else { return }
        guard allowsVisibilityChanges else { cancelShowingHiddenPins(); return }
        let limit = revealReadLimit()
        while pendingRevealReads < limit, let hidden = batch.remaining.first {
            guard let pin = windows.first(where: { ObjectIdentifier($0) == hidden.id }),
                  isUserHidden(pin), let original = pin.originalLease else {
                batch.remaining.removeFirst()
                continue
            }
            // Oversized or unknown costs take the entire lane. Do not skip a
            // waiting large item to admit cheaper work behind it.
            let cost = min(original.revealCost, PixelCost.budget)
            guard cost <= PixelCost.budget - pendingRevealBytes else { break }
            batch.remaining.removeFirst()
            batch.reading += 1
            pendingRevealReads += 1
            pendingRevealBytes += cost
            let read = readColdPinForReveal
            coldStore.readForReveal(parallel: limit > 1, { read(original) }) { [weak self, weak pin] output in
                guard let self else { return }
                // Keep the reservation until this delivery no longer retains
                // an uninstalled output, even after the batch was cancelled.
                defer {
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        batch.reading -= 1
                        self.pendingRevealReads -= 1
                        self.pendingRevealBytes -= cost
                        self.revealCold()
                    }
                }
                guard self.revealBatch === batch else { return }
                guard self.allowsVisibilityChanges else { self.cancelShowingHiddenPins(); return }
                guard let pin, pin.originalLease?.raster === original.raster, self.isUserHidden(pin) else { return }
                guard let output else { batch.failed = true; return }
                pin.warm(output)
                self.revealDecoded(pin, hidden: hidden, order: batch.order)
                self.onHiddenPinCountChanged?()
            }
        }
        guard batch.remaining.isEmpty, batch.reading == 0 else { return }
        cancelShowingHiddenPins()
        if batch.failed {
            showHistoryWarning("部分隐藏贴图无法读取，可重试", "Some hidden pins could not be read. Try again.")
        }
    }

    private func revealReadLimit() -> Int {
        let limit = min(coldRevealParallelism, 4, max(1, ProcessInfo.processInfo.activeProcessorCount / 2))
        guard limit > 1 else { return 1 }
        if revealPressure == nil {
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
            revealPressure = source
            source.setEventHandler { [weak self] in
                guard let self, let pressure = self.revealPressure?.data else { return }
                self.revealUnderPressure = !pressure.intersection([.warning, .critical]).isEmpty
                self.revealCold()
            }
            source.resume()
        }
        return revealUnderPressure ? 1 : limit
    }

    private func revealDecoded(_ pin: PinWindowController, hidden: HiddenPin, order: [HiddenPin]) {
        // While this file was read, hot members or new pins may have become visible.
        let lowerIDs = Set(order.drop(while: { $0.id != hidden.id }).dropFirst().map(\.id))
        let visible = orderedVisiblePins()
        let below = visible.first { lowerIDs.contains(ObjectIdentifier($0)) }
        reveal(pin, hidden: hidden, displays: visibilityDisplays(),
               relativeTo: (below ?? visible.last)?.window.windowNumber, ordering: below == nil ? .below : .above)
    }

    private func reveal(_ pin: PinWindowController, hidden: HiddenPin, displays: [PinDisplay],
                        relativeTo reference: Int?, ordering: NSWindow.OrderingMode = .below) {
        guard let hiddenIndex = hiddenPins.firstIndex(where: { $0.id == hidden.id }) else { return }
        let layoutChanged = !displays.elementsEqual(hidden.displays) { $0.id == $1.id && $0.frame == $1.frame }
        pin.restoreFrameAfterHiding(hidden.frame, on: layoutChanged ? displays.map(\.visibleFrame) : [])
        if let reference {
            pin.window.order(ordering, relativeTo: reference)
        } else {
            pin.window.orderFrontRegardless()
        }
        hiddenPins.remove(at: hiddenIndex)
        pin.scheduleBaseImageCompression()
        pin.scheduleShrunkenPinSpill()
    }

    @discardableResult
    public func createPin(
        cgImage: CGImage,
        backingScale: Double,
        preferredScreenOriginAppKit: CGPoint?,
        config: AirSnipConfig,
        originalText: String? = nil
    ) -> Bool {
        guard let pin = reservePin(cgImage: cgImage, backingScale: backingScale, preferredScreenOriginAppKit: preferredScreenOriginAppKit,
                                   config: config, originalText: originalText) else { return false }
        pin.show()
        return true
    }

    func reservePin(cgImage: CGImage, backingScale: Double, preferredScreenOriginAppKit: CGPoint?,
                    config: AirSnipConfig, originalText: String? = nil, annotationState: PinAnnotationState? = nil) -> PinWindowController? {
        guard !isQuitting, canOpenPin(config: config, image: cgImage) else { return nil }
        let scale = ImageEncoder.effectiveScale(backingScale)
        let size = cgImage.pinSize(at: scale)

        let preferredOrigin = config.pinPosition == .original ? preferredScreenOriginAppKit : nil
        let screen = preferredOrigin.flatMap { point in NSScreen.screens.first { $0.frame.contains(point) } }
            ?? NSScreen.main ?? NSScreen.screens.first
        let vis = screen?.visibleFrame ?? PinWindowController.defaultVisibleFrame

        let origin: NSPoint
        if let pref = preferredOrigin {
            origin = pref
        } else {
            let cascade = CGFloat(windows.count % 6) * 18.0
            origin = NSPoint(
                x: vis.midX - size.width * 0.5 + cascade,
                y: vis.midY - size.height * 0.5 - cascade
            )
        }

        let controller = PinWindowController(
            cgImage: cgImage,
            baseSize: size,
            backingScale: scale,
            origin: origin,
            showBorder: pendingBorder?.shown ?? config.pinBorder,
            manager: self,
            originalText: originalText,
            visibleFrame: vis,
            annotationState: annotationState
        )
        windows.append(controller)
        return controller
    }

    public func remove(_ pin: PinWindowController) {
        guard !isQuitting, let index = windows.firstIndex(where: { $0 === pin }) else { return }
        close(at: index, date: historyCloseTime())
    }

    private func close(at index: Int, date: Date, alreadyClosing: Bool = false) {
        let pin = windows.remove(at: index)
        let id = UUID()
        let config = getConfig?() ?? AirSnipConfig()
        pendingTransfers[id] = pin.historyTransfer(ledger: history.ledger)
        pin.retire(alreadyClosing: alreadyClosing)
        if let hiddenIndex = hiddenPins.firstIndex(where: { $0.id == ObjectIdentifier(pin) }) {
            hiddenPins.remove(at: hiddenIndex)
            onHiddenPinCountChanged?()
        }
        performHistoryAction { [weak self] in
            guard let self, let transferred = self.pendingTransfers.removeValue(forKey: id) else { return }
            let resolveRoot = self.historyRootURL
            self.history.remember(transferred, root: { resolveRoot(config) }, closedAt: date)
        }
    }

    fileprivate func windowIsClosing(_ pin: PinWindowController) {
        guard !isQuitting, let index = windows.firstIndex(where: { $0 === pin }) else { return }
        close(at: index, date: historyCloseTime(), alreadyClosing: true)
    }

    // A settings change must be applied before submitting any later close or restore.
    func performHistoryAction(_ action: @escaping () -> Void) {
        historyActions.append(action)
        submitHistoryActions()
    }

    private func submitHistoryActions() {
        guard !isSubmittingHistoryActions else { return }
        isSubmittingHistoryActions = true
        defer { isSubmittingHistoryActions = false }
        while !isUpdatingHistoryLimit, !historyActions.isEmpty {
            historyActions.removeFirst()()
        }
    }

    func updateHistoryLimit(to limit: Int, completion: @escaping (Int) -> Void) {
        isUpdatingHistoryLimit = true
        history.updateLimit(to: limit) { [weak self] applied in
            completion(applied)
            self?.isUpdatingHistoryLimit = false
            self?.submitHistoryActions()
        }
    }

    func finishHistoryWrites(completion: @escaping () -> Void) {
        performHistoryAction { [history] in
            history.finishPendingWrites(completion: completion)
        }
    }

    func makeHistoryRestoreRequest() -> HistoryRestoreRequest {
        HistoryRestoreRequest(hideAllGeneration: hideAllGeneration)
    }

    public func restoreLastClosedPin(
        config: AirSnipConfig,
        historyRequest: HistoryRestoreRequest? = nil,
        canAcceptRestore: @escaping () -> Bool = { true },
        handleClipboard: @escaping () -> Bool = { false },
        completion: @escaping () -> Void = {}
    ) {
        restoreLastClosedPin(
            config: config, historyRequest: historyRequest, canAcceptRestore: canAcceptRestore,
            prepareClipboard: { handled in handled(handleClipboard()) }, completion: completion
        )
    }

    func restoreLastClosedPin(
        config: AirSnipConfig, historyRequest: HistoryRestoreRequest?, canAcceptRestore: @escaping () -> Bool,
        prepareClipboard: @escaping (@escaping (Bool) -> Void) -> Void, completion: @escaping () -> Void
    ) {
        let request = historyRequest ?? makeHistoryRestoreRequest()
        performHistoryAction { [weak self] in
            guard let self else { completion(); return }
            self.restoreAfterSettings(request, config: config, canAcceptRestore: canAcceptRestore,
                                      prepareClipboard: prepareClipboard, completion: completion)
        }
    }

    private func restoreAfterSettings(
        _ request: HistoryRestoreRequest,
        config: AirSnipConfig,
        canAcceptRestore: @escaping () -> Bool,
        prepareClipboard: @escaping (@escaping (Bool) -> Void) -> Void,
        completion: @escaping () -> Void
    ) {
        func acceptsHistory(in manager: PinManager) -> Bool {
            !manager.isQuitting && canAcceptRestore() && request.hideAllGeneration == manager.hideAllGeneration
        }

        history.restoreLast(whenReady: { [weak self] hasHistory, proceed in
            guard let self, canAcceptRestore(), !self.isQuitting else { proceed(false); return }
            // Only history expires. A queued clipboard copy still has priority.
            prepareClipboard { handled in
                proceed(!handled && hasHistory && request.hideAllGeneration == self.hideAllGeneration
                    && self.canOpenPin(config: self.getConfig?() ?? config))
            }
        }, reserveOversized: { [weak self] in
            guard let self, acceptsHistory(in: self),
                  self.canPreparePin(config: self.getConfig?() ?? config, oversized: true) else { return false }
            self.preparingOversizedRestore = true
            return true
        }, releaseOversized: { [weak self] in self?.preparingOversizedRestore = false }, accept: { [weak self] snapshot in
            guard let self, acceptsHistory(in: self) else { return false }
            guard let snapshot else { return true }
            guard self.canOpenPin(config: self.getConfig?() ?? config, image: snapshot.backup == nil ? snapshot.image : nil) else { return false }
            let pin = PinWindowController(restoring: snapshot, manager: self)
            self.windows.append(pin)
            pin.show()
            return true
        }, completion: { [weak self] _, skippedUnreadable in
            if skippedUnreadable, let self, request.hideAllGeneration == self.hideAllGeneration {
                self.showHistoryWarning("部分贴图历史文件无法读取", "Some closed pin files could not be read")
            }
            completion()
        })
    }

    private func showHistoryFailure(_ failure: ClosedPinHistory.Failure) {
        let language = getConfig?().language
        switch failure {
        case .savePin:
            showHistoryWarning("暂未写入历史目录，已保留可恢复副本", "Could not write the history directory. A recoverable copy was kept.")
        case .trim:
            ToastHUD.show(
                L10n.tr("无法更新可恢复贴图数", "Could not update the recoverable pin limit", in: language),
                kind: .warning,
                detail: L10n.tr("请再试一次", "Please try again", in: language)
            )
        case .saveLimit:
            ToastHUD.show(
                L10n.tr("无法保存可恢复贴图数", "Could not save the recoverable pin limit", in: language),
                kind: .warning,
                detail: L10n.tr("请再试一次", "Please try again", in: language)
            )
        }
    }

    private func showHistoryWarning(_ zh: String, _ en: String) {
        ToastHUD.show(L10n.tr(zh, en, in: getConfig?().language), kind: .warning)
    }

    private func canOpenPin(config: AirSnipConfig, image: CGImage? = nil) -> Bool {
        canPreparePin(config: config, oversized: image.map(Self.oversized) ?? false)
    }

    func canPreparePin(config: AirSnipConfig, oversized: Bool) -> Bool {
        if oversized, preparingOversizedRestore || windows.contains(where: { $0.backup == nil && $0.hasOversizedImage }) {
            showPinLimit(.oversizedImage, config: config)
            return false
        }
        guard count < config.pinMaxCount else {
            showPinLimit(.count, config: config)
            return false
        }
        return true
    }

    private func showPinLimit(_ limit: AdmissionLimit, config: AirSnipConfig) {
        let language = config.language
        let title = switch limit {
        case .count: L10n.tr("贴图已达上限", "Pin limit reached", in: language)
        case .oversizedImage: L10n.tr("请先关闭已有的超大贴图", "Close the existing oversized pin first", in: language)
        }
        let hiddenCount = self.hiddenCount
        if hiddenCount > 0 {
            let detail = L10n.tr(
                "当前已有 \(count) 张贴图（其中 \(hiddenCount) 张已隐藏）。可从菜单栏显示全部贴图后关闭部分贴图，或选择「关闭全部贴图」。",
                "There are \(count) pins (\(hiddenCount) hidden). Choose Show All Pins from the menu bar and close some, or choose Close All Pins.",
                in: language
            )
            ToastHUD.show(title, kind: .warning, detail: detail)
            return
        }
        switch limit {
        case .count:
            ToastHUD.show(
                title,
                kind: .warning,
                detail: L10n.tr("关闭贴图，腾出位置后再试", "Close pins to make room, then try again", in: language),
                countText: "\(count) / \(config.pinMaxCount)"
            )
        case .oversizedImage:
            ToastHUD.show(title, kind: .warning)
        }
    }

    static func oversized(_ image: CGImage) -> Bool {
        (PixelCost.bytes(width: image.width, height: image.height, stride: image.bytesPerRow) ?? Int.max) > PixelCost.budget
    }

    public func closeAll() {
        guard !isQuitting else { return }
        onWillCloseAll?()
        let date = historyCloseTime()
        while !windows.isEmpty { close(at: 0, date: date) }
    }

    func stopAdmission() {
        isQuitting = true
        cancelShowingHiddenPins()
        for pin in windows { pin.cancelPinWork() }
    }

    func saveOpenPinsOnQuit(completion: @escaping () -> Void) {
        let attempt = QuitAttempt()
        prepareQuit(attempt, ready: { true }) { saved in
            self.finishQuit(saved)
            completion()
        }
    }

    func prepareQuit(_ attempt: QuitAttempt, ready: @escaping @MainActor () -> Bool, completion: @escaping @MainActor (Bool) -> Void) {
        stopAdmission()
        quitFailed = false
        performHistoryAction {
            guard attempt.active else { return }
            let config = self.getConfig?() ?? AirSnipConfig()
            let resolveRoot = self.historyRootURL
            self.history.prepareQuit(count: self.count, attempt: attempt, preparedForCommit: ready, root: { resolveRoot(config) },
                                     date: self.historyCloseTime(), transfer: { index in
                self.windows.indices.contains(index) ? self.windows[index].historyTransfer() : nil
            }, completion: completion)
        }
    }

    func finishQuit(_ saved: Bool) {
        quitFailed = !saved
        if saved {
            while let pin = windows.popLast() { pin.retire() }
            if !hiddenPins.isEmpty {
                hiddenPins.removeAll()
                onHiddenPinCountChanged?()
            }
        } else {
            isQuitting = false
            for pin in windows { pin.scheduleShrunkenPinSpill() }
        }
    }

    public func restoreAllClickThrough() {
        for w in windows where w.isClickThrough {
            w.setClickThrough(false)
        }
        ToastHUD.show(L10n.tr("已恢复贴图交互", "Click-through disabled"), kind: .information, symbol: "cursorarrow")
    }

    public func toggleAllBorders() {
        let current = windows.first?.showBorder ?? pendingBorder?.shown ?? getConfig?().pinBorder ?? AirSnipConfig().pinBorder
        let target = !current
        for w in windows {
            w.setShowBorder(target)
        }
        // A history-limit change can delay the config mutation. Later toggles and
        // newly opened pins must already see this choice, but restored pins must not.
        let id = UUID()
        pendingBorder = (id, target)
        updateConfig? { [weak self] config in
            config.pinBorder = target
            if self?.pendingBorder?.id == id { self?.pendingBorder = nil }
        }
        let message: String
        if windows.isEmpty {
            message = target ? L10n.tr("新贴图将显示边框", "New pins will show borders") : L10n.tr("新贴图将隐藏边框", "New pins will hide borders")
        } else {
            message = target ? L10n.tr("边框已开启", "Pin borders shown") : L10n.tr("边框已隐藏", "Pin borders hidden")
        }
        ToastHUD.show(
            message,
            kind: .information,
            symbol: target ? "rectangle" : "rectangle.dashed"
        )
    }
}

private final class TemporaryPinHistoryDirectory {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("isnip-pin-history-\(UUID().uuidString)", isDirectory: true)

    deinit { try? FileManager.default.removeItem(at: url) }
}

final class PinPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

struct PinViewport {
    let size: NSSize
    private(set) var imageRect: NSRect

    init(baseSize: NSSize, zoom: CGFloat, limit: NSSize) {
        let projected = NSSize(width: baseSize.width * zoom, height: baseSize.height * zoom)
        size = NSSize(width: min(limit.width, max(32, projected.width)),
                      height: min(limit.height, max(32, projected.height)))
        imageRect = NSRect(origin: .zero, size: projected)
        pan(to: NSPoint(x: 0, y: size.height - projected.height))
    }

    // Multiplying back by a fitted scale can overshoot the limit by one ULP.
    // That is not scrollable image content; leave both projected axes unrounded.
    var isClipped: Bool { imageRect.width > size.width.nextUp || isClippedVertically }
    var isClippedVertically: Bool { imageRect.height > size.height.nextUp }

    mutating func pan(to origin: NSPoint) {
        func offset(_ requested: CGFloat, space: CGFloat) -> CGFloat {
            space >= 0 ? space / 2 : min(0, max(space, requested))
        }
        imageRect.origin = NSPoint(x: offset(origin.x, space: size.width - imageRect.width),
                                   y: offset(origin.y, space: size.height - imageRect.height))
    }
}

extension CGImage {
    fileprivate func pinSize(at scale: CGFloat) -> NSSize {
        NSSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale)
    }

    func drawVisibleRegion(in context: CGContext, projectedTo imageRect: NSRect, clippedTo viewport: NSRect) {
        let visible = viewport.intersection(imageRect)
        guard !visible.isEmpty else { return }
        guard visible != imageRect else {
            context.draw(self, in: imageRect)
            return
        }
        // Core Graphics crops in top-down pixels. The drawing rectangles use bottom-up points.
        let scaleX = CGFloat(width) / imageRect.width
        let scaleY = CGFloat(height) / imageRect.height
        let source = NSRect(
            x: (visible.minX - imageRect.minX) * scaleX,
            y: (imageRect.maxY - visible.maxY) * scaleY,
            width: visible.width * scaleX,
            height: visible.height * scaleY
        ).integral.intersection(NSRect(x: 0, y: 0, width: width, height: height))
        guard let crop = cropping(to: source) else { return }
        let destination = NSRect(
            x: imageRect.minX + source.minX / scaleX,
            y: imageRect.maxY - source.maxY / scaleY,
            width: source.width / scaleX,
            height: source.height / scaleY
        )
        context.draw(crop, in: destination)
    }
}

@MainActor
public final class PinWindowController: NSObject, NSWindowDelegate {
    fileprivate static let defaultVisibleFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)
    private static let minimumZoom: CGFloat = 0.2

    private var fileSave: SaveCommitPermit?
    public let window: NSPanel
    public var cgImage: CGImage {
        precondition(originalLease == nil || visiblePreview != nil, "A hidden cold pin must be revealed first")
        return residentImage ?? visiblePreview?.originalImage ?? Self.retiredImage
    }
    fileprivate private(set) var residentImage: CGImage?
    private(set) var originalLease: PinColdStore.Original?
    fileprivate var drawableImage: CGImage? { residentImage ?? visiblePreview?.image }
    private var visiblePreview: PinColdStore.Preview?
    private var idleSpill: DispatchWorkItem?
    private struct OriginalRead {
        let id = UUID()
        var completions: [(PinAnnotationOutput?) -> Void] = []
    }
    private var originalRead: OriginalRead?
    private var pendingAnnotation: UUID?
    fileprivate private(set) var hasOversizedImage: Bool
    private var coldWrite: PinColdStore.Write?
    private(set) var pinAnnotationState: PinAnnotationState?
    private var baseImageCompression: PinBaseImageCompression?
    private weak var annotationSession: CaptureSessionCoordinator?
    public private(set) var baseSize: NSSize
    public let backingScale: Double
    private(set) var originalText: String?
    public private(set) var zoomScale: CGFloat = 1.0
    public private(set) var opacity: CGFloat = 1.0
    public private(set) var showBorder: Bool
    public private(set) var isClickThrough: Bool = false

    fileprivate weak var manager: PinManager?
    private var contentView: PinCanvasView
    fileprivate var backup: PinBackup?
    private var visibleFrame: NSRect
    private var isFitToWindow: Bool
    private var browsingHint: ToastHUD.Presentation?
    fileprivate private(set) var viewport: PinViewport

    var projectedImageFrame: NSRect {
        viewport.imageRect.offsetBy(dx: window.frame.minX, dy: window.frame.minY)
    }

    fileprivate var canDragImageHorizontally: Bool {
        baseSize.height <= visibleFrame.height && viewport.isClipped && !viewport.isClippedVertically
    }

    public convenience init(
        cgImage: CGImage,
        baseSize: NSSize,
        backingScale: Double,
        origin: NSPoint,
        showBorder: Bool,
        manager: PinManager,
        originalText: String? = nil
    ) {
        let screen = Self.screen(containing: NSRect(origin: origin, size: baseSize))
        self.init(cgImage: cgImage, baseSize: baseSize, backingScale: backingScale, origin: origin,
                  showBorder: showBorder, manager: manager, originalText: originalText,
                  visibleFrame: screen?.visibleFrame ?? Self.defaultVisibleFrame)
    }

    fileprivate convenience init(
        cgImage: CGImage, baseSize: NSSize, backingScale: Double, origin: NSPoint, showBorder: Bool,
        manager: PinManager, originalText: String?, visibleFrame: NSRect, annotationState: PinAnnotationState? = nil
    ) {
        let frame = NSRect(origin: origin, size: baseSize)
        let display = PinDisplayState(
            frame: frame, baseSize: baseSize, backingScale: backingScale, zoomScale: 1,
            preferredOpacity: 1, effectiveWindowOpacity: 1, showBorder: showBorder, isClickThrough: false
        )
        self.init(cgImage: cgImage, display: display, manager: manager, originalText: originalText, visibleFrame: visibleFrame,
                  annotationState: annotationState)
    }

    private init(
        cgImage: CGImage, display: PinDisplayState, manager: PinManager,
        originalText: String?, visibleFrame: NSRect, annotationState: PinAnnotationState? = nil
    ) {
        let backingScale = ImageEncoder.effectiveScale(display.backingScale)
        let baseSize = cgImage.pinSize(at: backingScale)
        let fit = Self.fitScale(for: baseSize, in: visibleFrame)
        let fitted = fit < 1
        let zoom = fitted ? fit : max(Self.minimumZoom, display.zoomScale)
        var viewport = PinViewport(baseSize: baseSize, zoom: zoom, limit: visibleFrame.size)
        if !fitted, let origin = display.imageOrigin {
            viewport.pan(to: origin)
        }
        let rect = Self.openingFrame(
            display.frame, size: viewport.size, in: visibleFrame,
            keepPosition: !fitted
        )
        self.residentImage = cgImage
        self.hasOversizedImage = PinManager.oversized(cgImage)
        self.pinAnnotationState = annotationState?.matching(cgImage)
        self.baseSize = baseSize
        self.backingScale = backingScale
        self.originalText = originalText
        self.zoomScale = zoom
        self.opacity = display.preferredOpacity
        self.showBorder = display.showBorder
        self.isClickThrough = display.isClickThrough
        self.manager = manager
        self.visibleFrame = visibleFrame
        self.isFitToWindow = fitted
        self.viewport = viewport

        let panel = PinPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = false
        panel.ignoresMouseEvents = display.isClickThrough
        panel.alphaValue = display.effectiveWindowOpacity

        self.contentView = PinCanvasView(frame: NSRect(origin: .zero, size: rect.size))
        self.window = panel
        super.init()

        contentView.owner = self
        panel.contentView = contentView
        // NSPanel rounds the initial content rect outward. Reapply the size at its current origin.
        setPinFrame(NSRect(origin: panel.frame.origin, size: rect.size))
        panel.delegate = self
    }

    fileprivate convenience init(restoring snapshot: PinSnapshot, manager: PinManager) {
        let display = snapshot.displayState
        self.init(
            cgImage: snapshot.image, display: display, manager: manager, originalText: snapshot.originalText,
            visibleFrame: Self.screen(containing: display.frame)?.visibleFrame ?? Self.defaultVisibleFrame
        )
        backup = snapshot.backup
    }

    private static func screen(containing frame: NSRect) -> NSScreen? {
        let screens = NSScreen.screens
        func overlap(_ screen: NSScreen) -> CGFloat {
            let intersection = frame.intersection(screen.frame)
            return intersection.isNull ? 0 : intersection.width * intersection.height
        }
        if let screen = screens.max(by: { overlap($0) < overlap($1) }), overlap(screen) > 0 {
            return screen
        }
        return screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? screens.first
    }

    private static func fitScale(for size: NSSize, in visible: NSRect) -> CGFloat {
        min(1, visible.width / size.width, visible.height / size.height)
    }

    private static func openingFrame(_ frame: NSRect, size: NSSize, in visible: NSRect, keepPosition: Bool) -> NSRect {
        let isOnScreen = frame.intersects(visible)
        if keepPosition, size == frame.size, isOnScreen { return frame }
        let center = isOnScreen ? NSPoint(x: frame.midX, y: frame.midY) : NSPoint(x: visible.midX, y: visible.midY)
        return frameInside(visible, size: size, origin: NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
    }

    private static func frameInside(_ visible: NSRect, size: NSSize, origin: NSPoint) -> NSRect {
        NSRect(
            x: min(max(visible.minX, origin.x), visible.maxX - size.width),
            y: min(max(visible.minY, origin.y), visible.maxY - size.height),
            width: size.width, height: size.height
        )
    }

    private func setPinFrame(_ frame: NSRect) {
        window.setFrame(frame, display: false)
        contentView.frame = NSRect(origin: .zero, size: frame.size)
        contentView.needsDisplay = true
    }

    private func applyZoom(_ scale: CGFloat, fitted: Bool, anchor: NSPoint, movingToScreen: Bool = false) {
        let oldFrame = window.frame
        let oldImage = viewport.imageRect
        let anchorOnScreen = NSPoint(x: oldFrame.minX + anchor.x, y: oldFrame.minY + anchor.y)
        var next = PinViewport(baseSize: baseSize, zoom: scale, limit: visibleFrame.size)
        let origin = NSPoint(
            x: anchorOnScreen.x - next.size.width * anchor.x / viewport.size.width,
            y: anchorOnScreen.y - next.size.height * anchor.y / viewport.size.height
        )
        // Keep the clipped image reachable while zooming.
        let keepOnScreen = fitted || movingToScreen || viewport.isClipped || next.isClipped
        let frame = keepOnScreen
            ? Self.frameInside(visibleFrame, size: next.size, origin: origin)
            : NSRect(origin: origin, size: next.size)
        let nextAnchor = movingToScreen
            ? NSPoint(x: next.size.width / 2, y: next.size.height / 2)
            : NSPoint(x: anchorOnScreen.x - frame.minX, y: anchorOnScreen.y - frame.minY)
        // Keep the same source point under the pointer as the window stops growing.
        next.pan(to: NSPoint(
            x: nextAnchor.x - next.imageRect.width * (anchor.x - oldImage.minX) / oldImage.width,
            y: nextAnchor.y - next.imageRect.height * (anchor.y - oldImage.minY) / oldImage.height
        ))
        zoomScale = scale
        isFitToWindow = fitted
        viewport = next
        setPinFrame(frame)
        pictureMappingChanged()
    }

    fileprivate func panImage(to origin: NSPoint) {
        let previousOrigin = viewport.imageRect.origin
        viewport.pan(to: origin)
        if viewport.imageRect.origin != previousOrigin {
            contentView.needsDisplay = true
            pictureMappingChanged()
        }
    }

    fileprivate func browseVertically(by distance: CGFloat) {
        guard viewport.isClippedVertically else { return }
        let origin = viewport.imageRect.origin
        panImage(to: NSPoint(x: origin.x, y: origin.y - distance))
        if origin.y != viewport.imageRect.minY, let browsingHint {
            ToastHUD.dismiss(browsingHint)
        }
    }

    public func windowDidChangeScreen(_ notification: Notification) {
        guard !contentView.isMovingWindow else { return }
        refreshDisplayBounds()
        pictureMappingChanged()
    }

    public func windowDidChangeScreenProfile(_ notification: Notification) { pictureMappingChanged() }

    public func windowDidChangeBackingProperties(_ notification: Notification) { pictureMappingChanged() }

    public func windowDidMove(_ notification: Notification) {
        cancelShrunkenPinSpill()
        scheduleShrunkenPinSpill()
    }

    fileprivate func refreshDisplayBounds(dropPoint: NSPoint? = nil) {
        guard manager?.isUserHidden(self) != true else { return }
        let dropScreen = dropPoint.flatMap { point in NSScreen.screens.first { $0.frame.contains(point) } }
        let screen = dropScreen ?? Self.screen(containing: window.frame)
        guard let visible = screen?.visibleFrame, visible != visibleFrame else { return }
        visibleFrame = visible
        let scale = isFitToWindow ? Self.fitScale(for: baseSize, in: visible) : zoomScale
        applyZoom(scale, fitted: isFitToWindow,
                  anchor: NSPoint(x: viewport.size.width / 2, y: viewport.size.height / 2), movingToScreen: true)
    }

    public func show() {
        guard let manager, !manager.isUserHidden(self), drawableImage != nil else { return }
        cancelShrunkenPinSpill()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(contentView)
        scheduleShrunkenPinSpill()
    }

    func hide() {
        cancelShrunkenPinSpill()
        cancelOriginalRead()
        contentView.endInteractions()
        if let browsingHint { ToastHUD.dismiss(browsingHint) }
        window.orderOut(nil)
        cancelUnconfirmedFileSave()
    }

    fileprivate func cancelShrunkenPinSpill() {
        idleSpill?.cancel()
        idleSpill = nil
        if coldWrite?.projection != nil { cancelColdWrite() }
    }

    fileprivate func scheduleShrunkenPinSpill() {
        guard let schedule = manager?.visibleSpill?.schedule, idleSpill == nil, coldWrite == nil,
              let projection = shrunkenProjection() else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.idleSpill = nil
            guard self.shrunkenProjection() == projection, let image = self.residentImage else { return }
            self.writeCold(image, projection: projection)
        }
        idleSpill = work
        schedule(.milliseconds(2_500), work)
    }

    private func shrunkenProjection() -> PinColdStore.PreviewProjection? {
        guard let manager, manager.visibleSpill != nil, manager.allowsVisibilityChanges,
              !manager.isUserHidden(self), window.isVisible, !viewport.isClipped, !contentView.isInteracting,
              annotationSession == nil, fileSave == nil, let image = residentImage,
              let space = (window.colorSpace ?? window.screen?.colorSpace)?.cgColorSpace else { return nil }
        return PinColdStore.PreviewProjection(pixels: contentView.convertToBacking(viewport.imageRect),
                                               colorSpace: space, image: image)
    }

    private func pictureMappingChanged() {
        cancelShrunkenPinSpill()
        if visiblePreview != nil { restoreOriginal() }
        scheduleShrunkenPinSpill()
    }

    fileprivate func spillIfHidden() {
        guard let manager, manager.isUserHidden(self), !manager.isQuitting, coldWrite == nil, annotationSession == nil,
              manager.saves.state(of: fileSave) == nil else { return }
        if visiblePreview != nil {
            visiblePreview = nil
            releaseHiddenBacking()
        } else if let image = residentImage {
            writeCold(image)
        }
    }

    private func writeCold(_ image: CGImage, projection: PinColdStore.PreviewProjection? = nil) {
        guard let manager else { return }
        baseImageCompression?.cancel()
        baseImageCompression = nil
        let job = PinColdStore.Write(raster: image, annotation: pinAnnotationState, projection: projection,
                                     clipboardScale: backingScale)
        coldWrite = job
        manager.coldStore.write(job, encodeBase: manager.encodeAnnotationBase) { [weak self] assets in
            guard let self, self.coldWrite === job else { return }
            self.coldWrite = nil
            guard let original = assets?.original else { return }
            if let projection {
                guard self.shrunkenProjection() == projection, let preview = assets?.preview else { return }
                self.visiblePreview = preview
            }
            self.originalLease = original
            self.residentImage = nil
            self.pinAnnotationState = nil
            if projection == nil {
                self.releaseHiddenBacking()
            } else {
                self.contentView.needsDisplay = true
            }
        }
    }

    private func releaseHiddenBacking() {
        let canvas = contentView
        window.contentView = nil
        canvas.layer?.contents = nil
        canvas.detach()
        contentView = PinCanvasView(frame: canvas.frame)
        contentView.owner = self

        // Resizing an ordered-out panel unmaps the old surface but keeps it charged
        // to the app. Flush a transparent 1×1 replacement without taking focus.
        // The manager already has the full frame and ordering for reveal.
        window.setFrame(NSRect(origin: window.frame.origin, size: NSSize(width: 1, height: 1)), display: false)
        let alpha = window.alphaValue
        let ignoresMouseEvents = window.ignoresMouseEvents
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        window.display()
        CATransaction.flush()
        window.orderOut(nil)
        window.alphaValue = alpha
        window.ignoresMouseEvents = ignoresMouseEvents
    }

    fileprivate func cancelColdWrite() {
        coldWrite?.cancel()
        coldWrite = nil
    }

    fileprivate func cancelPinWork() {
        cancelShrunkenPinSpill()
        cancelColdWrite()
        cancelOriginalRead()
        cancelUnconfirmedFileSave()
    }

    private var canUseOriginal: Bool {
        guard let manager else { return false }
        return !manager.isQuitting && !manager.isUserHidden(self) && window.isVisible
    }

    /// Coalesces zoom and callers needing this generation's full image and
    /// draft. A nil result means the action was invalidated or the read failed.
    func restoreOriginal(then completion: ((PinAnnotationOutput?) -> Void)? = nil) {
        guard let manager, canUseOriginal else {
            completion?(nil)
            return
        }
        cancelShrunkenPinSpill()
        if let image = residentImage {
            completion?(PinAnnotationOutput(image: image, state: pinAnnotationState))
            return
        }
        guard let originalLease, visiblePreview != nil else {
            completion?(nil)
            return
        }
        if originalRead != nil {
            if let completion { originalRead?.completions.append(completion) }
            return
        }
        let read = OriginalRead(completions: completion.map { [$0] } ?? [])
        originalRead = read
        let id = read.id
        manager.coldStore.read(originalLease.loadPin) { [weak self] output in
            guard let self, let pending = self.originalRead, pending.id == id else { return }
            guard self.originalLease?.raster === originalLease.raster, self.canUseOriginal else {
                self.cancelOriginalRead()
                return
            }
            guard let output else {
                self.cancelOriginalRead()
                ToastHUD.show(L10n.tr("无法读取贴图原件，可重试", "Could not read the original pin. Try again."), kind: .warning)
                return
            }
            self.originalRead?.completions.removeAll()
            self.warm(output)
            // An earlier callback can enter a modal loop, hide or replace this pin.
            for completion in pending.completions {
                completion(self.originalRead?.id == id && self.canUseOriginal ? output : nil)
            }
            if self.originalRead?.id == id { self.originalRead = nil }
            self.scheduleShrunkenPinSpill()
        }
    }

    private func cancelOriginalRead() {
        let pending = originalRead
        originalRead = nil
        pending?.completions.forEach { $0(nil) }
    }

    fileprivate func warm(_ output: PinAnnotationOutput) {
        residentImage = output.image
        if window.contentView == nil {
            window.contentView = contentView
            window.makeFirstResponder(contentView)
        }
        originalLease = nil
        visiblePreview = nil
        acceptAnnotationState(output.state)
        contentView.needsDisplay = true
    }

    fileprivate func restoreFrameAfterHiding(_ original: CGRect, on recoveryFrames: [CGRect]) {
        func overlap(_ available: CGRect) -> CGFloat {
            let intersection = available.intersection(original)
            return intersection.isNull ? 0 : intersection.width * intersection.height
        }

        var frame = original
        let grip = PinCanvasView.moveGrip(in: original)
        let dragPoint = CGPoint(x: grip.midX, y: grip.midY)
        if let reachable = recoveryFrames.first(where: { $0.contains(dragPoint) }) {
            visibleFrame = reachable
        } else {
            let fitting = recoveryFrames.filter { $0.width >= original.width && $0.height >= original.height }
            let candidates = fitting.isEmpty ? recoveryFrames : fitting
            if let bounds = candidates.max(by: { overlap($0) < overlap($1) }) {
                visibleFrame = bounds
                frame = Self.frameInside(bounds, size: original.size, origin: original.origin)
                // Keep the drag grip reachable when the original window cannot fully fit.
                if frame.width > bounds.width { frame.origin.x = bounds.midX - frame.width / 2 }
            }
        }
        if window.frame != frame { setPinFrame(frame) }
    }

    private static let retiredImage = PixelBufferRGBA(width: 1, height: 1, rgba: [0, 0, 0, 0]).makeCGImage()!

    fileprivate func retire(alreadyClosing: Bool = false) {
        annotationSession?.closeWithAllPins()
        annotationSession = nil
        acceptAnnotationState(nil)
        cancelPinWork()
        hide()
        contentView.detach()
        window.delegate = nil
        window.contentView = nil
        if !alreadyClosing { window.close() }
        residentImage = nil
        originalLease = nil
        visiblePreview = nil
        backup = nil
        originalText = nil
        manager = nil
    }

    public func windowWillClose(_ notification: Notification) { manager?.windowIsClosing(self) }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        closeSelf()
        return false
    }

    fileprivate func historyTransfer(ledger: ClosedPinHistory.Ledger? = nil) -> ClosedPinHistory.Transfer {
        ClosedPinHistory.Transfer(
            image: residentImage, cold: originalLease?.raster, text: originalText,
            displayState: PinDisplayState(
                frame: manager?.frameBeforeHiding(self) ?? window.frame,
                baseSize: baseSize, backingScale: backingScale, zoomScale: zoomScale,
                preferredOpacity: opacity, effectiveWindowOpacity: window.alphaValue,
                showBorder: showBorder, isClickThrough: isClickThrough,
                imageOrigin: viewport.isClipped ? viewport.imageRect.origin : nil
            ),
            backup: backup, ledger: ledger
        )
    }

    func finishAnnotation(image: CGImage? = nil, preserveGeometry: Bool = false) {
        finishAnnotation(image.map { PinAnnotationOutput(image: $0, state: nil) }, preserveGeometry: preserveGeometry)
    }

    func finishAnnotation(_ output: PinAnnotationOutput?, preserveGeometry: Bool) {
        guard let manager, manager.windows.contains(where: { $0 === self }) else { return }
        annotationSession = nil
        guard !manager.isUserHidden(self) else { return }
        var changed = false
        if let output {
            let image = output.image
            let keepGeometry = image === cgImage || (preserveGeometry && image.width == cgImage.width && image.height == cgImage.height)
            changed = applyAnnotatedImage(output)
            if !keepGeometry { fitReplacementImage() }
        }
        if !window.isVisible { show() }
        if changed { scheduleBaseImageCompression() }
        scheduleShrunkenPinSpill()
    }

    @discardableResult
    private func applyAnnotatedImage(_ output: PinAnnotationOutput) -> Bool {
        if output.image === residentImage, output.state?.assetID == pinAnnotationState?.assetID,
           output.state?.document == pinAnnotationState?.document { return false }
        cancelPinWork()
        if output.image !== residentImage { backup = nil }
        warm(output)
        hasOversizedImage = PinManager.oversized(output.image)
        return true
    }

    public func updateImage(_ newImage: CGImage) {
        applyAnnotatedImage(PinAnnotationOutput(image: newImage, state: nil))
        fitReplacementImage()
        annotationSession?.cancelSession()
        spillIfHidden()
    }

    private func fitReplacementImage() {
        baseSize = cgImage.pinSize(at: backingScale)
        showWholeImage(anchor: NSPoint(x: viewport.size.width / 2, y: viewport.size.height / 2))
    }

    private func acceptAnnotationState(_ incoming: PinAnnotationState?) {
        var state = incoming?.matching(cgImage)
        if let current = pinAnnotationState, current.assetID == state?.assetID {
            // A save can finish after compression. Never restore the older raw backing.
            state?.baseImage = current.baseImage
        } else {
            baseImageCompression?.cancel()
            baseImageCompression = nil
        }
        pinAnnotationState = state
    }

    func scheduleBaseImageCompression() {
        guard baseImageCompression == nil, let manager, let state = pinAnnotationState,
              case .raw(let image) = state.baseImage else { return }
        let job = PinBaseImageCompression(assetID: state.assetID, image: image)
        baseImageCompression = job
        manager.compressAnnotationBase(job) { [weak self] data in
            self?.finishBaseImageCompression(job, data: data)
        }
    }

    private func finishBaseImageCompression(_ job: PinBaseImageCompression, data: Data?) {
        guard baseImageCompression === job else { return }
        baseImageCompression = nil
        guard manager != nil, pinAnnotationState?.assetID == job.assetID,
              case .raw? = pinAnnotationState?.baseImage, let data else { return }
        pinAnnotationState?.baseImage = .compressedPNG(data)
    }

    var annotationBaseDecoder: ((Data, Int, Int) -> CGImage?)? {
        guard let decode = manager?.decodeAnnotationBase else { return nil }
        guard let space = pinAnnotationState?.recipe.untaggedBaseSpace else { return decode }
        return { data, width, height in decode(data, width, height)?.copy(colorSpace: space) }
    }

    func canPresentAnnotation(_ session: CaptureSessionCoordinator, assetID: UUID) -> Bool {
        manager?.isQuitting == false && annotationSession === session && pinAnnotationState?.assetID == assetID
    }

    func attachAnnotation(_ session: CaptureSessionCoordinator) {
        cancelShrunkenPinSpill()
        annotationSession = session
    }

    func cancelOpeningAnnotation() -> Bool {
        if pendingAnnotation != nil {
            pendingAnnotation = nil
            return true
        }
        guard let annotationSession, annotationSession.phase == .openingPin else { return false }
        annotationSession.cancelSession()
        return true
    }

    public func setShowBorder(_ on: Bool) {
        showBorder = on
        contentView.needsDisplay = true
    }

    public func setClickThrough(_ on: Bool) {
        isClickThrough = on
        window.ignoresMouseEvents = on
        window.alphaValue = on ? min(opacity, 0.82) : opacity
        if on {
            ToastHUD.show(
                L10n.tr("贴图穿透已开启", "Click-through enabled"),
                kind: .information,
                symbol: "cursorarrow"
            )
        }
    }

    public func adjustZoom(delta: CGFloat, anchorInWindow: NSPoint) {
        let fit = Self.fitScale(for: baseSize, in: visibleFrame)
        let minimum = Self.minimumZoom
        if fit < minimum, delta < 0, zoomScale <= minimum {
            guard zoomScale != fit else { return }
            applyZoom(fit, fitted: true, anchor: anchorInWindow)
            contentView.showBadgeTemporarily(L10n.tr("适合窗口", "Fit to Window"))
            return
        }
        let step: CGFloat = 1.08
        let proposedScale = if zoomScale < minimum {
            minimum
        } else {
            delta > 0 ? zoomScale * step : zoomScale / step
        }
        let boundedScale = max(minimum, min(4.0, proposedScale))
        let boundedPercent = Int((boundedScale * 100).rounded())
        let crossesOriginalSize = (zoomScale < 1.0 && boundedScale > 1.0)
            || (zoomScale > 1.0 && boundedScale < 1.0)
        let returnsToOriginalSize = crossesOriginalSize || boundedPercent == 100
        let newScale = returnsToOriginalSize ? 1.0 : boundedScale
        guard newScale != zoomScale else { return }

        applyZoom(newScale, fitted: false, anchor: anchorInWindow)
        contentView.showBadgeTemporarily("\(returnsToOriginalSize ? 100 : boundedPercent)%")
        if delta > 0, viewport.isClippedVertically, browsingHint == nil, !ToastHUD.isShowing {
            browsingHint = ToastHUD.show(
                L10n.tr("上下浏览长图", "Scroll Through the Image"),
                kind: .information,
                detail: L10n.tr("按住 ⇧ Shift 并滚动滚轮", "Hold ⇧ Shift and scroll"),
                duration: 15,
                above: window
            )
        }
    }

    public func adjustOpacity(delta: CGFloat) {
        cancelShrunkenPinSpill()
        defer { scheduleShrunkenPinSpill() }
        let step: CGFloat = delta > 0 ? 0.06 : -0.06
        opacity = max(0.15, min(1.0, opacity + step))
        window.alphaValue = opacity
        let pct = Int((opacity * 100).rounded())
        contentView.showBadgeTemporarily(L10n.tr("透明度 \(pct)%", "Opacity \(pct)%"))
    }

    public func resetTransform() {
        opacity = 1.0
        window.alphaValue = 1.0
        showWholeImage(anchor: .zero)
    }

    private func showWholeImage(anchor: NSPoint) {
        let scale = Self.fitScale(for: baseSize, in: visibleFrame)
        applyZoom(scale, fitted: scale < 1, anchor: anchor)
    }

    public func requestAnnotation() {
        guard let manager, canUseOriginal, manager.allowsVisibilityChanges, !manager.saves.blocksNewEditor,
              annotationSession == nil, pendingAnnotation == nil, manager.onRequestAnnotatePin != nil else { return }
        let request = UUID()
        pendingAnnotation = request
        restoreOriginal { [weak self] output in
            guard let self, self.pendingAnnotation == request else { return }
            self.pendingAnnotation = nil
            guard output != nil, self.canStartAnnotation, let manager = self.manager,
                  manager.allowsVisibilityChanges, !manager.saves.blocksNewEditor else { return }
            manager.onRequestAnnotatePin?(self)
        }
        scheduleShrunkenPinSpill()
    }

    var canStartAnnotation: Bool {
        canUseOriginal && annotationSession == nil && residentImage != nil
    }

    public func requestOCR() {
        guard let manager, canUseOriginal, manager.allowsVisibilityChanges,
              annotationSession == nil, manager.onRequestOCRPin != nil else { return }
        let request = UUID()
        manager.pinOCRRequest = request
        restoreOriginal { [weak self, weak manager] output in
            guard let manager, manager.pinOCRRequest == request else { return }
            manager.pinOCRRequest = nil
            guard output != nil, let self, self.canUseOriginal, manager.allowsVisibilityChanges,
                  self.annotationSession == nil else { return }
            manager.onRequestOCRPin?(self)
        }
        scheduleShrunkenPinSpill()
    }

    public func copyToClipboard() {
        let source = window.screen?.captureID
        if let preview = visiblePreview, let originalLease, canUseOriginal, let manager {
            // Both were installed together by the cold writer. The key only
            // hands off the already-validated lease, even during a warmup.
            let annotation = originalLease.draft.map(DeferredClipboard.Annotation.cold)
            guard manager.visibleSpill?.publishCopy(preview.clipboardSource, annotation) != nil else {
                ToastHUD.show(L10n.tr("复制失败，可重试", "Could not copy. Try again."), kind: .warning, sourceDisplayID: source)
                return
            }
            if manager.getConfig?().showCompletionToast ?? true {
                ToastHUD.show(L10n.tr("已复制", "Copied"), kind: .success, sourceDisplayID: source)
            }
            return
        }
        guard let image = residentImage else { return }
        if let copy = manager?.copyAnnotationOutput {
            copy(PinAnnotationOutput(image: image, state: pinAnnotationState), backingScale, source)
            return
        }
        let cfg = manager?.getConfig?()
        OutputService.copyImageToClipboard(
            image, backingScale: backingScale, config: cfg, to: manager?.pasteboard ?? .general
        ) {
            guard cfg?.showCompletionToast ?? true else { return }
            ToastHUD.show(L10n.tr("已复制", "Copied"), kind: .success, sourceDisplayID: source)
        }
    }

    func copyOriginalText() {
        let source = window.screen?.captureID
        guard let originalText, let manager else { return }
        guard manager.writeOriginalText(originalText) else {
            ToastHUD.show(L10n.tr("复制失败，可重试", "Could not copy. Try again."), kind: .warning)
            return
        }
        if manager.getConfig?().showCompletionToast ?? true {
            ToastHUD.show(L10n.tr("已复制原文", "Original Text Copied"), kind: .success, sourceDisplayID: source)
        }
    }

    public func savePin(forceDialog: Bool = false) {
        guard let manager, canUseOriginal, annotationSession == nil, !manager.saves.quitting,
              manager.getConfig != nil, !manager.saves.resumeIfPending(fileSave), fileSave == nil else { return }
        let permit = SaveCommitPermit()
        fileSave = permit
        restoreOriginal { [weak self] output in
            guard let self, self.fileSave === permit else { return }
            guard let output, self.canUseOriginal, self.annotationSession == nil,
                  let manager = self.manager, let config = manager.getConfig?() else {
                self.fileSave = nil
                return
            }
            let source = self.window.screen?.captureID
            manager.saves.save(image: output.image, scale: self.backingScale, config: config,
                               forceDialog: forceDialog, permit: permit) { [weak self] result in
                guard let self else { return }
                if case .failed = result { return }
                self.fileSave = nil
                if case .saved(let outcome) = result { self.manager?.didSave(outcome, source: source) }
                self.spillIfHidden()
                self.scheduleShrunkenPinSpill()
            }
        }
    }

    private func cancelUnconfirmedFileSave() {
        if manager?.saves.state(of: fileSave) == .choosing { fileSave?.invalidate() }
    }

    public func closeSelf() {
        manager?.remove(self)
    }

    public func closeAllPins() {
        manager?.closeAll()
    }
}

@MainActor
private final class PinCanvasView: NSView, NSMenuItemValidation {
    private enum Drag {
        case window(mouse: NSPoint, origin: NSPoint)
        case image(mouse: NSPoint, origin: NSPoint)
    }

    weak var owner: PinWindowController?
    private var drag: Drag?
    private var isScrolling = false
    private var badgeText: String?
    private var badgeClearTask: Task<Void, Never>?

    func detach() {
        owner = nil
        badgeClearTask?.cancel()
        badgeClearTask = nil
        endInteractions()
    }

    func endInteractions() {
        drag = nil
        isScrolling = false
    }

    var isInteracting: Bool { drag != nil || isScrolling }

    var isMovingWindow: Bool {
        if case .window = drag { return true }
        return false
    }

    private var moveGrip: NSRect {
        Self.moveGrip(in: bounds)
    }

    static func moveGrip(in bounds: NSRect) -> NSRect {
        let width = min(48, bounds.width)
        let height = min(20, bounds.height)
        return NSRect(x: bounds.midX - width / 2, y: bounds.maxY - height, width: width, height: height)
    }

    override var acceptsFirstResponder: Bool { true }

    // Let mouseDown record the drag origin on the press that focuses the pin.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func showBadgeTemporarily(_ text: String) {
        badgeText = text
        needsDisplay = true
        badgeClearTask?.cancel()
        badgeClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 850_000_000)
            guard !Task.isCancelled else { return }
            self?.badgeText = nil
            self?.needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let owner, let image = owner.drawableImage, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let r: CGFloat = 6.5
        let clipPath = CGPath(roundedRect: bounds, cornerWidth: r, cornerHeight: r, transform: nil)

        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.clip()
        ctx.interpolationQuality = .high
        image.drawVisibleRegion(in: ctx, projectedTo: owner.viewport.imageRect, clippedTo: bounds)
        if owner.canDragImageHorizontally {
            let grip = moveGrip.insetBy(dx: min(4, moveGrip.width / 4), dy: min(4, moveGrip.height / 4))
            ctx.setFillColor(CGColor(gray: 0.1, alpha: 0.7))
            ctx.addPath(CGPath(roundedRect: grip, cornerWidth: 5, cornerHeight: 5, transform: nil))
            ctx.fillPath()
            let mark = NSRect(x: grip.midX - grip.width / 4, y: grip.midY - 1, width: grip.width / 2, height: 2)
            ctx.setFillColor(CGColor(gray: 1, alpha: 0.9))
            ctx.fill(mark)
        }
        ctx.restoreGState()

        if owner.showBorder {
            let outerRect = bounds.insetBy(dx: 0.65, dy: 0.65)
            let outerPath = CGPath(roundedRect: outerRect, cornerWidth: max(1, r - 0.65), cornerHeight: max(1, r - 0.65), transform: nil)
            ctx.addPath(outerPath)
            ctx.setStrokeColor(CGColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 0.72))
            ctx.setLineWidth(1.3)
            ctx.strokePath()

            let innerRect = bounds.insetBy(dx: 1.55, dy: 1.55)
            let innerPath = CGPath(roundedRect: innerRect, cornerWidth: max(1, r - 1.55), cornerHeight: max(1, r - 1.55), transform: nil)
            ctx.addPath(innerPath)
            ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.85))
            ctx.setLineWidth(0.8)
            ctx.strokePath()
        } else {
            // Subtle crisp hairline rim even when border is toggled off so light-on-light pins stay defined
            let insetRect = bounds.insetBy(dx: 0.5, dy: 0.5)
            let borderPath = CGPath(roundedRect: insetRect, cornerWidth: max(1, r - 0.5), cornerHeight: max(1, r - 0.5), transform: nil)
            ctx.addPath(borderPath)
            ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14))
            ctx.setLineWidth(0.8)
            ctx.strokePath()
        }

        if let badge = badgeText {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            let fg = isDark
                ? NSColor(srgbRed: 0.957, green: 0.957, blue: 0.965, alpha: 1)
                : NSColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 1)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: fg]
            let sz = (badge as NSString).size(withAttributes: attrs)
            let pill = NSRect(x: 9, y: bounds.height - sz.height - 15, width: sz.width + 16, height: sz.height + 7)
            guard bounds.contains(pill) else { return }
            let path = NSBezierPath(roundedRect: pill, xRadius: 6.0, yRadius: 6.0)
            (isDark ? NSColor(srgbRed: 0.11, green: 0.11, blue: 0.125, alpha: 0.96) : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)).setFill()
            path.fill()
            (isDark ? NSColor(srgbRed: 0.22, green: 0.22, blue: 0.26, alpha: 1) : NSColor(srgbRed: 0.86, green: 0.86, blue: 0.89, alpha: 1)).setStroke()
            path.lineWidth = 1.0
            path.stroke()
            (badge as NSString).draw(at: NSPoint(x: pill.minX + 8, y: pill.minY + 3.5), withAttributes: attrs)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let owner, let window else { return }
        owner.cancelShrunkenPinSpill()
        window.makeKey()
        window.makeFirstResponder(self)
        if event.clickCount == 2 {
            owner.closeSelf()
            return
        }
        let mouse = convert(event.locationInWindow, from: nil)
        if owner.canDragImageHorizontally, owner.viewport.imageRect.contains(mouse), !moveGrip.contains(mouse) {
            drag = .image(mouse: mouse, origin: owner.viewport.imageRect.origin)
        } else {
            drag = .window(mouse: NSEvent.mouseLocation, origin: window.frame.origin)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        switch drag {
        case .window(let mouse, let origin):
            let point = NSEvent.mouseLocation
            window?.setFrameOrigin(NSPoint(x: origin.x + point.x - mouse.x, y: origin.y + point.y - mouse.y))
        case .image(let mouse, let origin):
            let point = convert(event.locationInWindow, from: nil)
            owner?.panImage(to: NSPoint(x: origin.x + point.x - mouse.x, y: origin.y + point.y - mouse.y))
        }
    }

    override func mouseUp(with event: NSEvent) {
        let endedDrag = drag
        drag = nil
        if case .window(_, let origin) = endedDrag, let window, window.frame.origin != origin {
            owner?.refreshDisplayBounds(dropPoint: NSEvent.mouseLocation)
        }
        owner?.scheduleShrunkenPinSpill()
    }

    override func rightMouseDown(with event: NSEvent) {
        owner?.cancelShrunkenPinSpill()
        defer { owner?.scheduleShrunkenPinSpill() }
        super.rightMouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let owner else { return }
        let flags = event.modifierFlags
        let vertical = abs(event.scrollingDeltaY) > 0.01 ? event.scrollingDeltaY : event.deltaY
        // Some mice report Shift-wheel as horizontal scrolling.
        let delta = flags.contains(.shift) && abs(vertical) <= 0.01 ? event.scrollingDeltaX : vertical
        let phase = event.momentumPhase.isEmpty ? event.phase : event.momentumPhase
        guard abs(delta) > 0.01 || !phase.isEmpty else { return }
        isScrolling = !phase.isEmpty && phase.intersection([.ended, .cancelled]).isEmpty
        owner.cancelShrunkenPinSpill()
        defer { owner.scheduleShrunkenPinSpill() }
        guard abs(delta) > 0.01 else { return }
        if flags.contains(.control) || flags.contains(.command) {
            owner.adjustOpacity(delta: delta)
        } else if flags.contains(.shift) {
            let windowPoint = event.window == nil ? owner.window.convertPoint(fromScreen: event.locationInWindow) : event.locationInWindow
            guard owner.viewport.imageRect.contains(convert(windowPoint, from: nil)) else { return }
            let distance = event.hasPreciseScrollingDeltas ? delta : delta * 36
            owner.browseVertically(by: distance)
        } else {
            let loc = convert(event.locationInWindow, from: nil)
            owner.adjustZoom(delta: delta, anchorInWindow: loc)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let owner, let win = window else { return }
        owner.cancelShrunkenPinSpill()
        defer { owner.scheduleShrunkenPinSpill() }
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 5.0 : 1.0
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if (flags.contains(.command) || flags.contains(.control)), event.keyCode == UInt16(kVK_ANSI_C) {
            if flags.intersection([.command, .control, .option, .shift]) == [.command, .shift],
               owner.originalText != nil {
                owner.copyOriginalText()
            } else {
                owner.copyToClipboard()
            }
            return
        }
        if (flags.contains(.command) || flags.contains(.control)), event.keyCode == UInt16(kVK_ANSI_S) {
            owner.savePin(forceDialog: flags.contains(.shift))
            return
        }

        switch Int(event.keyCode) {
        case kVK_Escape:
            if !owner.cancelOpeningAnnotation() { owner.closeSelf() }
        case kVK_Space:
            owner.requestAnnotation()
        case kVK_ANSI_T:
            owner.requestOCR()
        case kVK_LeftArrow:
            win.setFrameOrigin(NSPoint(x: win.frame.origin.x - step, y: win.frame.origin.y))
        case kVK_RightArrow:
            win.setFrameOrigin(NSPoint(x: win.frame.origin.x + step, y: win.frame.origin.y))
        case kVK_UpArrow:
            win.setFrameOrigin(NSPoint(x: win.frame.origin.x, y: win.frame.origin.y + step))
        case kVK_DownArrow:
            win.setFrameOrigin(NSPoint(x: win.frame.origin.x, y: win.frame.origin.y - step))
        default:
            super.keyDown(with: event)
        }
    }

    private func pinMenuIcon(_ symbolName: String) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        return img
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let owner, let manager = owner.manager else { return nil }
        let menu = NSMenu(title: L10n.tr("贴图", "Pin"))
        func add(_ title: String, _ action: Selector, _ symbol: String, key: String = "",
                 modifiers: NSEvent.ModifierFlags = .command, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.image = pinMenuIcon(symbol)
            item.target = self
            item.isEnabled = enabled
            menu.addItem(item)
        }

        let editActions: [(String, String, Selector, String, String, NSEvent.ModifierFlags)] = [
            ("标注", "Annotate", #selector(onEdit), "paintbrush.pointed", " ", []),
            ("识字", "Extract Text (OCR)", #selector(onOCR), "text.viewfinder", "t", []),
            ("复制", "Copy", #selector(onCopy), "doc.on.doc", "c", .command)
        ]
        for (zh, en, action, symbol, key, modifiers) in editActions {
            add(L10n.tr(zh, en), action, symbol, key: key, modifiers: modifiers)
        }
        if owner.originalText != nil {
            add(L10n.tr("复制原文", "Copy Original Text"), #selector(onCopyOriginalText), "doc.plaintext",
                key: "c", modifiers: [.command, .shift])
        }
        add(L10n.tr("保存", "Save"), #selector(onSave), "square.and.arrow.down", key: "s")
        add(L10n.tr("另存为…", "Save As…"), #selector(onSaveAs), "folder", key: "s", modifiers: [.command, .shift])

        menu.addItem(.separator())
        let borderTitle = owner.showBorder ? L10n.tr("隐藏边框", "Hide Border") : L10n.tr("显示边框", "Show Border")
        add(borderTitle, #selector(onToggleBorder), "rectangle.inset.filled")
        add(L10n.tr("鼠标穿透", "Click-Through"), #selector(onClickThrough), "cursorarrow.rays")
        add(L10n.tr("重置大小与透明度", "Reset Size & Opacity"), #selector(onReset), "arrow.counterclockwise")

        menu.addItem(.separator())
        add(L10n.tr("关闭", "Close"), #selector(onClose), "xmark", key: "\u{1b}", modifiers: [])
        let hiddenCount = manager.hiddenCount
        let language = manager.getConfig?().language
        let canChangeVisibility = manager.allowsVisibilityChanges
        if hiddenCount > 0 {
            let title = L10n.tr("显示全部贴图（恢复 \(hiddenCount) 张）", "Show All Pins (\(hiddenCount) Hidden)", in: language)
            add(title, #selector(onShowAllPins), "eye", enabled: canChangeVisibility)
        }
        add(L10n.tr("隐藏全部贴图", "Hide All Pins", in: language), #selector(onHideAllPins), "eye.slash",
            enabled: canChangeVisibility)

        let closeTitle = hiddenCount > 0
            ? L10n.tr("关闭全部（含 \(hiddenCount) 张已隐藏）", "Close All (including \(hiddenCount) Hidden)", in: language)
            : L10n.tr("关闭全部", "Close All", in: language)
        add(closeTitle, #selector(onCloseAll), "xmark.circle")
        return menu
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(onHideAllPins), #selector(onShowAllPins):
            return owner?.manager?.allowsVisibilityChanges == true
        default:
            return true
        }
    }

    @objc private func onEdit() { owner?.requestAnnotation() }
    @objc private func onOCR() { owner?.requestOCR() }
    @objc private func onCopy() { owner?.copyToClipboard() }
    @objc private func onCopyOriginalText() { owner?.copyOriginalText() }
    @objc private func onSave() { owner?.savePin(forceDialog: false) }
    @objc private func onSaveAs() { owner?.savePin(forceDialog: true) }
    @objc private func onToggleBorder() {
        guard let owner else { return }
        owner.setShowBorder(!owner.showBorder)
    }
    @objc private func onClickThrough() { owner?.setClickThrough(true) }
    @objc private func onReset() { owner?.resetTransform() }
    @objc private func onClose() { owner?.closeSelf() }
    @objc private func onHideAllPins() { owner?.manager?.changeVisibility(.hideAll) }
    @objc private func onShowAllPins() { owner?.manager?.changeVisibility(.showAll) }
    @objc private func onCloseAll() { owner?.closeAllPins() }
}
