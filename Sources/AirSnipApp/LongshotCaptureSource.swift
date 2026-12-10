import AppKit
import ApplicationServices
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import AirSnipCore

@MainActor
protocol LongshotFrameSource {
    var selectedBodyHeight: Int { get }
    var hasInnerViewportAnchor: Bool { get }
    var positionTracksViewport: Bool { get }
    func capture(measuringOffset: Bool) async throws -> LongshotCaptureSource.Frame
    func positionCursor()
    func rememberScrollAnchor(includeViewport: Bool) async throws
    func postScroll(_ points: Int) -> Bool
    func restorePosition(_ position: Double) async -> Bool
    func isAtEnd(_ position: Double?) -> Bool
    func tryAnotherScrollPoint() -> Bool
    func confirmViewport(from frame: LongshotCaptureSource.Frame, previousPosition: Double?)
    func resetScrollAnchor()
    func observeScrollChanges() -> LongshotScrollChanges?
    func probeScroll() async throws -> LongshotCaptureSource.Frame
}

extension LongshotFrameSource {
    func observeScrollChanges() -> LongshotScrollChanges? { nil }
    func probeScroll() async throws -> LongshotCaptureSource.Frame { try await capture(measuringOffset: true) }
}

/// A hint wakes one settling step. It never supplies pixels or asserts movement.
@MainActor
protocol LongshotScrollChanges: AnyObject {
    var isObserving: Bool { get }
    func arm()
    func wait(until deadline: ContinuousClock.Instant) async -> Bool
    func stop()
}

/// Keeps the target and pixel coordinates fixed while a longshot is in progress.
@MainActor
final class LongshotCaptureSource: LongshotFrameSource {
    struct Frame {
        let context: LongshotContext
        let position: Double?
        let measurement: LongshotScrollMeasurement?
        var hasNestedViewport = false

        var image: PixelBufferRGBA { context.image.cropped(to: context.selection)! }
    }

    enum Failure: Error {
        case targetChanged
        case frameUnavailable
    }

    private let filter: SCContentFilter
    private let configuration: SCStreamConfiguration
    private let scrollROI: CGRect
    private let displayScale: CGFloat
    private let target: SCWindow?
    private let excludedWindows: Set<Int>
    private let crop: LongshotCrop
    private var region: PixelRect { crop.region }
    private let captureTopOnScreen: CGFloat
    private let scrollArea: ScrollArea?
    private let scrollPoints: [CGPoint]
    private var scrollPointIndex = 0
    private var scrollAnchor: ScrollAnchor?
    private var confirmedViewport: Range<Int>?
    private var sawScrollbarMove = false
    private var usesNestedViewport = false

    init(
        screen: NSScreen, viewport: ASRect, size: CGSize,
        targetWindow: WindowSnapCandidate?, excludingWindowNumbers: Set<Int>
    ) async throws {
        try Task.checkCancellation()
        // For a display capture, the session's hidden hint panel must already be excluded
        // from the filter when it is ordered on screen later in the same session.
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: targetWindow != nil)
        try Task.checkCancellation()
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let display = content.displays.first(where: { $0.displayID == number }) else {
            throw Failure.targetChanged
        }
        let origin = AccessibilityService.globalCGPoint(on: screen, localTopDownPoint: ASPoint(0, 0))
        let target = content.windows.first { $0.windowID == targetWindow?.windowID }
        if let targetWindow {
            let expectedFrame = targetWindow.unclippedRect.cgRect.offsetBy(dx: origin.x, dy: origin.y)
            guard target?.frame == expectedFrame else { throw Failure.targetChanged }
        }
        let selectionOnScreen = viewport.cgRect.offsetBy(dx: origin.x, dy: origin.y)
        let points = [(0.5, 0.46), (0.5, 0.78), (0.5, 0.23), (0.25, 0.46), (0.75, 0.46)].map { column, row in
            CGPoint(x: selectionOnScreen.minX + selectionOnScreen.width * column,
                    y: selectionOnScreen.minY + selectionOnScreen.height * row)
        }
        let processID = target?.owningApplication?.processID
        let area: ScrollArea?
        if let processID, AccessibilityService.hasPermission() {
            area = await Task.detached {
                ScrollArea.find(in: selectionOnScreen, points: points, processID: processID)
            }.value
            try Task.checkCancellation()
        } else {
            area = nil
        }

        let scale = screen.backingScaleFactor
        displayScale = scale
        let localScreen = CGRect(origin: .zero, size: screen.frame.size)
        let targetOnScreen = target?.frame.offsetBy(dx: -origin.x, dy: -origin.y)
        let scrollOnScreen = area?.bounds.offsetBy(dx: -origin.x, dy: -origin.y)
        let available = localScreen.intersection(targetOnScreen ?? localScreen)
        // Keep the visible bottom of the same window available when a short selection reaches the end.
        let horizontalMargin = viewport.width < 160 ? max(32, viewport.width / 2) : 0
        let contextBounds = available.intersection(scrollOnScreen ?? available)
        var sampleOnScreen = viewport.cgRect.insetBy(
            dx: -horizontalMargin, dy: -min(240, max(100, viewport.height))
        )
        if target != nil, !contextBounds.isEmpty, contextBounds.maxY > sampleOnScreen.maxY {
            sampleOnScreen.size.height = contextBounds.maxY - sampleOnScreen.minY
        }
        let contextOnScreen = sampleOnScreen.intersection(contextBounds)
        let proposedROI = viewport.cgRect.intersection(contextBounds)
        // The filter is display-relative even when it includes a window. Don't
        // stream an ambiguous grid for windows straddling another display.
        if let targetOnScreen, localScreen.contains(targetOnScreen), !proposedROI.isEmpty {
            let left = ceil(proposedROI.minX), top = ceil(proposedROI.minY)
            let width = floor(proposedROI.maxX) - left, height = floor(proposedROI.maxY) - top
            scrollROI = width >= 24 && height >= 24 ? CGRect(x: left, y: top, width: width, height: height) : .zero
        } else {
            scrollROI = .zero
        }

        let crop = LongshotCrop(viewportOnScreen: selectionOnScreen, origin: origin, scale: scale,
                                contextOnDisplay: contextOnScreen, hasScrollArea: area != nil)
        guard crop.selection.width == Int(size.width), crop.selection.height == Int(size.height) else { throw Failure.targetChanged }
        self.crop = crop
        self.captureTopOnScreen = origin.y + crop.sourceRect.minY
        self.target = target
        self.excludedWindows = excludingWindowNumbers
        self.scrollArea = area
        self.scrollPoints = area.map { hit in
            [hit.point] + points.filter { $0 != hit.point && hit.bounds.contains($0) }
        } ?? points

        if let target {
            // Keep display-relative cropping while filtering out windows from other applications.
            filter = SCContentFilter(display: display, including: [target])
        } else {
            let excluded = content.windows.filter { excludingWindowNumbers.contains(Int($0.windowID)) }
            filter = SCContentFilter(display: display, excludingWindows: excluded)
        }

        let configuration = SCStreamConfiguration()
        configuration.sourceRect = crop.sourceRect
        configuration.width = crop.width
        configuration.height = crop.height
        configuration.captureResolution = .best
        configuration.ignoreShadowsDisplay = true
        configuration.scalesToFit = false
        configuration.showsCursor = false
        self.configuration = configuration
    }

    private var scrollPoint: CGPoint { scrollPoints[scrollPointIndex] }

    var selectedBodyHeight: Int {
        max(1, min(crop.selection.maxY, region.maxY) - max(crop.selection.y, region.y))
    }

    func positionCursor() {
        guard canScroll else { return }
        CGWarpMouseCursorPosition(scrollPoint)
        CGAssociateMouseAndMouseCursorPosition(1)
        // A toolbar click can leave mouse tracking in the Dock or a different window.
        CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: .mouseMoved,
                mouseCursorPosition: scrollPoint, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    func tryAnotherScrollPoint() -> Bool {
        guard scrollPointIndex + 1 < scrollPoints.count else { return false }
        scrollPointIndex += 1
        resetScrollAnchor()
        return true
    }

    func resetScrollAnchor() {
        scrollAnchor = nil
        confirmedViewport = nil
        sawScrollbarMove = false
        usesNestedViewport = false
    }

    var hasInnerViewportAnchor: Bool {
        guard let scrollArea else { return false }
        return scrollAnchor?.ancestors.contains { $0.frame.height < scrollArea.bounds.height } == true
    }

    func confirmViewport(from frame: Frame, previousPosition: Double?) {
        if frame.hasNestedViewport { usesNestedViewport = true }
        if let rows = frame.measurement?.viewportRows {
            confirmedViewport = rows
        }
        if let previousPosition, let position = frame.position, position != previousPosition {
            sawScrollbarMove = true
        }
    }

    func rememberScrollAnchor(includeViewport: Bool) async throws {
        try Task.checkCancellation()
        guard let scrollArea else { return }
        var point = scrollPoint
        if let confirmedViewport {
            // A reference lower in the live viewport stays visible across a normal downward step.
            let row = Double(confirmedViewport.lowerBound) + Double(confirmedViewport.count) * 0.75
            point.y = captureTopOnScreen + row / captureScale
        }
        let samplePoint = point
        let anchor = await Task.detached { scrollArea.anchor(at: samplePoint, includeViewport: includeViewport) }.value
        try Task.checkCancellation()
        scrollAnchor = anchor
    }

    func capture(measuringOffset: Bool = false) async throws -> Frame {
        try await readFrame(measuringOffset: measuringOffset, probing: false)
    }

    func probeScroll() async throws -> Frame {
        try await readFrame(measuringOffset: true, probing: true)
    }

    private func readFrame(measuringOffset: Bool, probing: Bool) async throws -> Frame {
        try Task.checkCancellation()
        guard targetIsInPlace else { throw Failure.targetChanged }
        let anchor = measuringOffset ? scrollAnchor : nil
        let before = await scrollPosition(anchor: anchor)
        try Task.checkCancellation()
        let screenshot = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        try Task.checkCancellation()
        let after = await scrollPosition(anchor: anchor)
        try Task.checkCancellation()
        guard targetIsInPlace else { throw Failure.targetChanged }
        guard before.position == after.position, screenshot.width == configuration.width, screenshot.height == configuration.height,
              let pixels = Self.raster(screenshot) else {
            throw Failure.frameUnavailable
        }
        let movement = before.movement == after.movement ? after.movement : nil
        let measurement = movement.flatMap(pixelMeasurement)
        guard var frame = crop.frame(pixels, position: after.position, measurement: measurement) else { throw Failure.frameUnavailable }
        if let viewport = movement?.viewport, let scrollArea, viewport.height + 1 < scrollArea.bounds.height {
            frame.hasNestedViewport = true
            if !probing { usesNestedViewport = true }
        }
        return frame
    }

    static func raster(_ image: CGImage) -> PixelBufferRGBA? {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            break
        default:
            return PixelBufferRGBA(cgImage: image)
        }
        // An opaque source fills every alpha byte with 255. There is nothing to unpremultiply.
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { pixels in
            guard let context = CGContext(
                data: pixels.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? PixelBufferRGBA(width: width, height: height, rgba: bytes) : nil
    }

    private var captureScale: CGFloat {
        CGFloat(configuration.height) / configuration.sourceRect.height
    }

    private func pixelMeasurement(_ movement: AnchorMovement) -> LongshotScrollMeasurement? {
        let scale = captureScale
        let offset = movement.points * scale
        guard abs(offset) <= CGFloat(region.height) else { return nil }
        let viewport = movement.viewport.flatMap { frame -> Range<Int>? in
            let top = max(region.y, Int(((frame.minY - captureTopOnScreen) * scale).rounded()))
            let bottom = min(region.maxY, Int(((frame.maxY - captureTopOnScreen) * scale).rounded()))
            return bottom > top ? top..<bottom : nil
        }
        return LongshotScrollMeasurement(offset: Int(offset.rounded()), viewportRows: viewport)
    }

    func observeScrollChanges() -> LongshotScrollChanges? {
        guard !scrollROI.isEmpty, CGFloat(filter.pointPixelScale) == displayScale, canScroll else { return nil }
        let config = SCStreamConfiguration()
        let pixels = LongshotCrop.pixels(scrollROI, scale: displayScale)
        config.sourceRect = scrollROI
        config.width = pixels.width
        config.height = pixels.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.captureResolution = .best
        config.ignoreShadowsDisplay = true
        config.scalesToFit = false
        config.capturesAudio = false
        config.showsCursor = false
        return LongshotROIStream.start(filter: filter, configuration: config, scale: displayScale)
    }

    func postScroll(_ points: Int) -> Bool {
        guard canScroll else { return false }
        AccessibilityService.postPixelScroll(at: scrollPoint, downwardPoints: points)
        return true
    }

    func restorePosition(_ position: Double) async -> Bool {
        guard !Task.isCancelled, canScroll, positionTracksViewport, let scrollArea else { return false }
        let operation = Task.detached { scrollArea.restore(position) }
        return await withTaskCancellationHandler {
            await operation.value
        } onCancel: {
            operation.cancel()
        }
    }

    var positionTracksViewport: Bool {
        sawScrollbarMove && !usesNestedViewport
    }

    func isAtEnd(_ position: Double?) -> Bool {
        positionTracksViewport && position == 1
    }

    private var canScroll: Bool {
        guard targetIsInPlace, let target else { return false }
        let point = ASPoint(scrollPoint.x, scrollPoint.y)
        let visible = ScreenCaptureService.queryOnScreenWindowsGlobalTopDown(excludingWindowNumbers: excludedWindows)
        return visible.first(where: { $0.globalRectTopDown.contains(point) })?.windowID == target.windowID
    }

    private var targetIsInPlace: Bool {
        guard let target else { return true }
        let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, target.windowID) as? [[String: Any]]
        guard let item = windows?.first,
              item[kCGWindowIsOnscreen as String] as? Bool != false,
              let bounds = item[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds) else { return false }
        return frame == target.frame
    }

    private func scrollPosition(anchor: ScrollAnchor?) async -> (position: Double?, movement: AnchorMovement?) {
        guard let scrollArea else { return (nil, nil) }
        return await Task.detached {
            (scrollArea.position, anchor.flatMap { scrollArea.verticalMovement(from: $0) })
        }.value
    }

    private struct ScrollAnchor: @unchecked Sendable {
        let element: AXUIElement
        let frame: CGRect
        let point: CGPoint
        let ancestors: [(element: AXUIElement, frame: CGRect)]
    }

    private struct AnchorMovement: Equatable, Sendable {
        let points: CGFloat
        let viewport: CGRect?
    }

    private struct ScrollArea: @unchecked Sendable {
        let element: AXUIElement
        let bounds: CGRect
        let bar: AXUIElement?
        let point: CGPoint
        let processID: pid_t

        var position: Double? {
            guard let bar, let value = Self.attribute(kAXValueAttribute, of: bar) as? NSNumber,
                  (0...1).contains(value.doubleValue) else { return nil }
            return value.doubleValue
        }

        func anchor(at point: CGPoint, includeViewport: Bool) -> ScrollAnchor? {
            guard let hit = Self.hit(at: point, in: Self.application(processID)),
                  let frame = Self.bounds(of: hit), frame.contains(point),
                  frame.height < bounds.height / 2 else { return nil }
            var ancestors: [(AXUIElement, CGRect)] = []
            if includeViewport {
                var child = hit
                for _ in 0..<4 {
                    guard let parent = Self.elementAttribute(kAXParentAttribute, of: child) else { break }
                    if CFEqual(parent, element) { break }
                    if let enclosing = Self.bounds(of: parent),
                       enclosing.contains(point), enclosing.height > frame.height, bounds.contains(enclosing) {
                        ancestors.append((parent, enclosing))
                    }
                    child = parent
                }
            }
            return ScrollAnchor(element: hit, frame: frame, point: point, ancestors: ancestors)
        }

        func verticalMovement(from anchor: ScrollAnchor) -> AnchorMovement? {
            // Refresh the hit test so the target app reports current element geometry.
            guard let hit = Self.hit(at: anchor.point, in: Self.application(processID)),
                  let current = Self.bounds(of: anchor.element),
                  current.size == anchor.frame.size, current.minX == anchor.frame.minX else { return nil }
            let movement = anchor.frame.minY - current.minY
            guard movement != 0 || CFEqual(hit, anchor.element) else { return nil }
            // The nearest ancestor that stayed in place bounds this moving content, including nested web panes.
            let viewport = movement == 0 ? nil : anchor.ancestors.first { Self.bounds(of: $0.element) == $0.frame }?.frame
            return AnchorMovement(points: movement, viewport: viewport)
        }

        private static func application(_ processID: pid_t) -> AXUIElement {
            let app = AXUIElementCreateApplication(processID)
            AXUIElementSetMessagingTimeout(app, 0.15)
            return app
        }

        private static func hit(at point: CGPoint, in app: AXUIElement) -> AXUIElement? {
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success else { return nil }
            return hit
        }

        func restore(_ position: Double) -> Bool {
            let app = Self.application(processID)
            guard let current = Self.at(point, in: app, processID: processID),
                  CFEqual(current.element, element), let bar, let currentBar = current.bar,
                  CFEqual(bar, currentBar), !Task.isCancelled else { return false }
            return AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: position)) == .success
        }

        static func find(in selection: CGRect, points: [CGPoint], processID: pid_t) -> ScrollArea? {
            let app = application(processID)
            var candidates: [(area: ScrollArea, hits: Int, overlap: CGFloat)] = []
            for point in points {
                guard let area = at(point, in: app, processID: processID) else { continue }
                let overlap = selection.intersection(area.bounds)
                guard !overlap.isEmpty else { continue }
                if let index = candidates.firstIndex(where: { CFEqual($0.area.element, area.element) }) {
                    candidates[index].hits += 1
                } else {
                    candidates.append((area, 1, overlap.width * overlap.height))
                }
            }
            return candidates.max {
                $0.hits == $1.hits ? $0.overlap < $1.overlap : $0.hits < $1.hits
            }?.area
        }

        private static func at(_ point: CGPoint, in app: AXUIElement, processID: pid_t) -> ScrollArea? {
            var current = hit(at: point, in: app)
            for _ in 0..<12 {
                guard let item = current else { return nil }
                if attribute(kAXRoleAttribute, of: item) as? String == kAXScrollAreaRole,
                   let bounds = bounds(of: item), bounds.contains(point) {
                    return ScrollArea(element: item, bounds: bounds,
                                      bar: elementAttribute(kAXVerticalScrollBarAttribute, of: item),
                                      point: point, processID: processID)
                }
                current = elementAttribute(kAXParentAttribute, of: item)
            }
            return nil
        }

        private static func bounds(of element: AXUIElement) -> CGRect? {
            guard let location = attribute(kAXPositionAttribute, of: element),
                  let dimensions = attribute(kAXSizeAttribute, of: element),
                  CFGetTypeID(location) == AXValueGetTypeID(),
                  CFGetTypeID(dimensions) == AXValueGetTypeID() else { return nil }
            var point = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(unsafeBitCast(location, to: AXValue.self), .cgPoint, &point),
                  AXValueGetValue(unsafeBitCast(dimensions, to: AXValue.self), .cgSize, &size) else { return nil }
            return CGRect(origin: point, size: size)
        }

        private static func elementAttribute(_ name: String, of element: AXUIElement) -> AXUIElement? {
            guard let value = attribute(name, of: element), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return unsafeBitCast(value, to: AXUIElement.self)
        }

        private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
            return value
        }
    }
}

/// The physical slot outlives a cancelled session only until ScreenCaptureKit
/// retires start/stop. A new session can use one-shot reads in the meantime.
@MainActor
private final class LongshotROIStream: LongshotScrollChanges {
    private static var physical: LongshotROIStream?
    private static var canStart = true
    private let stream: SCStream
    private let output: Output
    private var started = false
    private var retired = false
    private var stoppedBySystem = false
    private var events: AsyncStream<Void>?
    private var activationObserver: NSObjectProtocol?

    private init(filter: SCContentFilter, configuration: SCStreamConfiguration, scale: CGFloat) {
        output = Output(width: configuration.width, height: configuration.height, scale: scale)
        stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        output.onFailure = { [weak self] in
            self?.stoppedBySystem = true
            self?.stop()
        }
    }

    static func start(filter: SCContentFilter, configuration: SCStreamConfiguration, scale: CGFloat) -> LongshotROIStream? {
        guard canStart, physical == nil else { return nil }
        let observer = LongshotROIStream(filter: filter, configuration: configuration, scale: scale)
        do {
            try observer.stream.addStreamOutput(observer.output, type: .screen, sampleHandlerQueue: observer.output.queue)
        } catch { return nil }
        physical = observer
        observer.activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak observer] _ in MainActor.assumeIsolated { observer?.stop() } }
        Task {
            guard !observer.retired else { physical = nil; return }
            do {
                try await observer.stream.startCapture()
                observer.started = true
                if observer.retired { await observer.stopCapture() }
            } catch {
                observer.stop()
                physical = nil
            }
        }
        return observer
    }

    var isObserving: Bool { started && !retired }

    func arm() {
        guard isObserving else { return }
        events = output.arm()
    }

    func wait(until deadline: ContinuousClock.Instant) async -> Bool {
        guard let events else { return false }
        self.events = nil
        defer { output.disarm() }
        let changed = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await events.first { _ in true } != nil }
            group.addTask {
                try? await ContinuousClock().sleep(until: deadline)
                return false
            }
            let changed = await group.next() ?? false
            group.cancelAll()
            return changed
        }
        if !changed { stop() }
        return changed
    }

    func stop() {
        guard !retired else { return }
        retired = true
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        events = nil
        output.disarm()
        try? stream.removeStreamOutput(output, type: .screen)
        if started { Task { await stopCapture() } }
    }

    private func stopCapture() async {
        if !stoppedBySystem {
            do { try await stream.stopCapture() }
            catch {
                // An unconfirmed native stop must never allow an overlapping stream.
                Self.canStart = stoppedBySystem
            }
        }
        Self.physical = nil
    }

    private final class Output: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
        let queue = DispatchQueue(label: "io.zzusec.isnip.longshot-roi", qos: .userInitiated)
        var onFailure: (@MainActor () -> Void)?
        private let width: Int, height: Int
        private let scale: CGFloat
        private let lock = NSLock()
        private var armed: (after: UInt64, signal: AsyncStream<Void>.Continuation)?

        init(width: Int, height: Int, scale: CGFloat) {
            self.width = width
            self.height = height
            self.scale = scale
        }

        func arm() -> AsyncStream<Void> {
            disarm()
            let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            lock.withLock { armed = (mach_absolute_time(), signal) }
            return events
        }

        func disarm() {
            let signal = lock.withLock {
                defer { armed = nil }
                return armed?.signal
            }
            signal?.finish()
        }

        func stream(_ stream: SCStream, didStopWithError error: Error) {
            disarm()
            Task { @MainActor [weak self] in self?.onFailure?() }
        }

        func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen, lock.withLock({ armed != nil }),
                  let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
                  let status = info[.status] as? Int, status == SCFrameStatus.complete.rawValue,
                  let time = info[.displayTime] as? UInt64,
                  let buffer = sample.imageBuffer,
                  CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height,
                  let nativeScale = info[.scaleFactor] as? Double, nativeScale == scale,
                  let contentScale = info[.contentScale] as? Double, abs(contentScale - 1) < 0.001,
                  let rect = (info[.contentRect] as? NSValue)?.rectValue, rect.origin == .zero,
                  abs(rect.width * scale - CGFloat(width)) < 1, abs(rect.height * scale - CGFloat(height)) < 1,
                  let dirty = info[.dirtyRects] as? [NSValue] else { return }
            let surface = CGRect(x: 0, y: 0, width: width, height: height)
            guard dirty.contains(where: { !$0.rectValue.isEmpty && surface.contains($0.rectValue) }) else { return }
            let signal = lock.withLock {
                guard let armed, time > armed.after else { return nil as AsyncStream<Void>.Continuation? }
                self.armed = nil
                return armed.signal
            }
            signal?.yield(())
            signal?.finish()
        }
    }
}
