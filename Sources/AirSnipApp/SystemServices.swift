import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import CoreText
import Darwin
import ImageIO
import QuartzCore
import ScreenCaptureKit
import ServiceManagement
import UniformTypeIdentifiers
import AirSnipCore

public struct CapturedWindowImage {
    public let image: CGImage
    public let scale: Double
}

extension NSScreen {
    var captureID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    static func containing(_ point: NSPoint?) -> NSScreen? {
        point.flatMap { p in screens.first { $0.frame.contains(p) } }
    }

    static func screen(for point: NSPoint?) -> NSScreen? {
        containing(point) ?? main ?? screens.first
    }
}

extension RunLoop {
    static func onMainCommon(_ work: @escaping @MainActor () -> Void) {
        main.perform(inModes: [.common]) { MainActor.assumeIsolated(work) }
    }
}

extension NSWindow {
    @MainActor func applyMagpieTheme(_ theme: ThemeSetting) {
        switch theme {
        case .follow:
            appearance = nil
            backgroundColor = .windowBackgroundColor
        case .light:
            appearance = NSAppearance(named: .aqua)
            backgroundColor = NSColor(srgbRed: 0.969, green: 0.969, blue: 0.973, alpha: 1.0)
        case .dark:
            appearance = NSAppearance(named: .darkAqua)
            backgroundColor = NSColor(srgbRed: 0.075, green: 0.075, blue: 0.086, alpha: 1.0)
        }
    }
}

extension NSImage {
    static func menuSymbol(_ name: String, pointSize: CGFloat = 13.0) -> NSImage? {
        let cfg = SymbolConfiguration(pointSize: pointSize, weight: .medium)
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        return img
    }
}

extension CATransaction {
    static func withoutActions<T>(_ body: () throws -> T) rethrows -> T {
        begin()
        setDisableActions(true)
        defer { commit() }
        return try body()
    }
}

struct CaptureDisplay: Equatable {
    let id: CGDirectDisplayID
    let screen: NSScreen
    let frame: CGRect
    let scale: Double

    let visibleFrame: CGRect

    init(id: CGDirectDisplayID, screen: NSScreen, frame: CGRect, scale: Double, visibleFrame: CGRect? = nil) {
        self.id = id
        self.screen = screen
        self.frame = frame
        self.scale = scale
        self.visibleFrame = visibleFrame ?? frame
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.frame == rhs.frame && lhs.scale == rhs.scale && lhs.visibleFrame == rhs.visibleFrame
    }

    @MainActor static func connected() -> [Self] {
        NSScreen.screens.compactMap { screen in
            screen.captureID.map { Self(id: $0, screen: screen, frame: screen.frame, scale: screen.backingScaleFactor, visibleFrame: screen.visibleFrame) }
        }
    }
}

public struct CapturedScreenSnapshot {
    let displayID: CGDirectDisplayID?
    init(screen: NSScreen, frameInGlobalAppKit: CGRect, frameTopDown: ASRect, cgImage: CGImage,
         backingScale: Double, windowsLocalTopDown: [WindowSnapCandidate], displayID: CGDirectDisplayID? = nil) {
        self.screen = screen
        self.frameInGlobalAppKit = frameInGlobalAppKit
        self.frameTopDown = frameTopDown
        self.cgImage = cgImage
        self.backingScale = backingScale
        self.windowsLocalTopDown = windowsLocalTopDown
        self.displayID = displayID ?? screen.captureID
    }

    public let screen: NSScreen
    public let frameInGlobalAppKit: CGRect
    /// Top-down frame where (0,0) is top-left of primary screen
    public let frameTopDown: ASRect
    public let cgImage: CGImage
    var pixels: ImagePixelSource { ImagePixelSource(cgImage) }
    public let backingScale: Double
    /// Visible windows in strict front-to-back Z-order localized to this screen's top-down point coordinates (0,0 = screen top-left)
    public let windowsLocalTopDown: [WindowSnapCandidate]
}

@MainActor
public enum ScreenCaptureService {
    public static func hasScreenCapturePermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public static func requestScreenCapturePermissionIfNeeded() -> Bool {
        if CGPreflightScreenCaptureAccess() {
            return true
        }
        return CGRequestScreenCaptureAccess()
    }

    public static func openScreenCaptureSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public static func relaunchApplication(extraArguments: [String] = []) {
        guard let delegate = NSApp.delegate as? AirSnipAppDelegate else { return }
        delegate.requestRestart(arguments: extraArguments)
    }

    private static var isShowingPermissionGuidance = false

    public static func showPermissionGuidanceAlert(error _: Error? = nil) {
        guard !isShowingPermissionGuidance else { return }
        isShowingPermissionGuidance = true
        defer { isShowingPermissionGuidance = false }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        if L10n.current.isEnglish {
            alert.messageText = "Screen Recording Permission Required"
            alert.informativeText = """
            Please enable iSnip in System Settings → Privacy & Security → Screen & System Audio Recording:
            • Just enabled: Click "Relaunch" to apply
            • Already enabled: Click "Reset Permission" to repair stale TCC authorization
            """
            alert.addButton(withTitle: "Relaunch")
            alert.addButton(withTitle: "Reset Permission")
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Cancel")
        } else {
            alert.messageText = "需要「屏幕录制」权限"
            alert.informativeText = """
            请在「系统设置 → 录屏与系统录音」中开启 iSnip：
            • 刚开启开关：点「重启应用」生效
            • 已开启仍提示：点「重置权限」修复旧授权记录
            """
            alert.addButton(withTitle: "重启应用")
            alert.addButton(withTitle: "重置权限")
            alert.addButton(withTitle: "打开系统设置")
            alert.addButton(withTitle: "取消")
        }

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            relaunchApplication()
        case .alertSecondButtonReturn:
            PermissionReset.screenRecordingAndAccessibility.resetAndRelaunch()
        case .alertThirdButtonReturn:
            openScreenCaptureSystemSettings()
        default:
            break
        }
    }

    public struct GlobalWindowDescriptor: Sendable {
        public let windowID: UInt32
        public let ownerName: String
        public let title: String
        public let globalRectTopDown: ASRect
    }

    /// Queries on-screen application windows via CoreGraphics (top-down global coordinates, front-to-back Z-order).
    public nonisolated static func queryOnScreenWindowsGlobalTopDown(excludingWindowNumbers: Set<Int> = []) -> [GlobalWindowDescriptor] {
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let ignoredOwners: Set<String> = [
            "Dock", "程序坞", "Window Server", "WindowManager", "Wallpaper", "墙纸",
            "SystemUIServer", "Control Center", "控制中心", "Notification Center", "通知中心", "Spotlight", "聚焦"
        ]
        var descriptors: [GlobalWindowDescriptor] = []
        for entry in infoList {
            let winID = (entry[kCGWindowNumber as String] as? UInt32)
                ?? UInt32((entry[kCGWindowNumber as String] as? Int) ?? 0)
            if winID == 0 || excludingWindowNumbers.contains(Int(winID)) {
                continue
            }
            let ownerName = (entry[kCGWindowOwnerName as String] as? String) ?? ""
            if ignoredOwners.contains(ownerName) {
                continue
            }
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            if layer != 0 { continue } // Normal app windows live at layer 0 (excludes overlays/HUDs/pins)
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha <= 0.05 { continue }
            guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict),
                  cgRect.width >= 24 && cgRect.height >= 24 else {
                continue
            }
            let title = (entry[kCGWindowName as String] as? String) ?? ""
            descriptors.append(GlobalWindowDescriptor(
                windowID: winID,
                ownerName: ownerName,
                title: title,
                globalRectTopDown: ASRect(x: cgRect.origin.x, y: cgRect.origin.y, width: cgRect.width, height: cgRect.height)
            ))
        }
        return descriptors
    }

    /// Captures a single independent application window at 1:1 native Retina resolution with transparent rounded corners
    /// and zero occlusion from overlapping windows or desktop wallpaper.
    public static func captureSingleWindow(windowID: UInt32, fallbackScale: Double) async -> CapturedWindowImage? {
        guard windowID != 0 else { return nil }
        do {
            let shareable = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let scWin = shareable.windows.first(where: { $0.windowID == windowID }) else {
                return nil
            }
            let filter = SCContentFilter(desktopIndependentWindow: scWin)
            let filterScale = Double(filter.pointPixelScale)
            let scale = ImageEncoder.effectiveScale(filterScale.isFinite && filterScale > 0 ? filterScale : fallbackScale)
            let rect = filter.contentRect.width > 1 && filter.contentRect.height > 1 ? filter.contentRect : scWin.frame
            let cfg = SCStreamConfiguration()
            cfg.width = max(1, Int((rect.width * scale).rounded()))
            cfg.height = max(1, Int((rect.height * scale).rounded()))
            cfg.showsCursor = false
            cfg.capturesAudio = false
            cfg.shouldBeOpaque = false
            cfg.ignoreShadowsSingleWindow = true
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            return CapturedWindowImage(image: image, scale: scale)
        } catch {
            return nil
        }
    }

    static func displayReaders(
        for displays: [CaptureDisplay],
        excludingWindowNumbers: Set<Int> = [],
        windowList: @escaping @Sendable () -> [GlobalWindowDescriptor] = { queryOnScreenWindowsGlobalTopDown() },
        shareableContent: () async throws -> SCShareableContent = {
            try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        }
    ) async throws -> [CGDirectDisplayID: FirstCapture.FrameRead] {
        guard let primaryHeight = displays.first?.frame.height else { return [:] }
        // Run CoreGraphics window enumeration concurrently with ScreenCaptureKit discovery.
        // Always await the detached window list before returning or throwing so the physical
        // enumeration slot stays occupied until WindowServer actually answers.
        let windowTask = Task.detached(priority: .userInitiated, operation: windowList)
        let shareable: SCShareableContent
        do {
            shareable = try await shareableContent()
        } catch {
            _ = await windowTask.value
            throw error
        }
        let globalWindows = await windowTask.value
        try Task.checkCancellation()
        let excluded = shareable.windows.filter { excludingWindowNumbers.contains(Int($0.windowID)) }
        var readers: [CGDirectDisplayID: FirstCapture.FrameRead] = [:]
        for display in displays {
            guard let scDisplay = shareable.displays.first(where: { $0.displayID == display.id }) else { continue }
            readers[display.id] = {
                let screen = display.screen
                let scale = display.scale
                let pixelW = max(1, Int((display.frame.width * scale).rounded()))
                let pixelH = max(1, Int((display.frame.height * scale).rounded()))
                let filter = SCContentFilter(display: scDisplay, excludingWindows: excluded)
                let cfg = SCStreamConfiguration()
                cfg.width = pixelW
                cfg.height = pixelH
                cfg.showsCursor = false
                cfg.capturesAudio = false

                guard let cgImg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { return nil }

                // Convert AppKit screen frame (bottom-left origin) to CG global top-down coordinates
                let topDownY = primaryHeight - display.frame.maxY
                let screenTopDown = ASRect(
                    x: Double(display.frame.minX),
                    y: Double(topDownY),
                    width: Double(display.frame.width),
                    height: Double(display.frame.height)
                )

                let localScreenSize = ASRect(x: 0, y: 0, width: screenTopDown.width, height: screenTopDown.height)
                let localWindows: [WindowSnapCandidate] = globalWindows.compactMap { desc in
                    guard !excludingWindowNumbers.contains(Int(desc.windowID)) else { return nil }
                    let wr = desc.globalRectTopDown
                    let ix0 = max(screenTopDown.minX, wr.minX)
                    let iy0 = max(screenTopDown.minY, wr.minY)
                    let ix1 = min(screenTopDown.maxX, wr.maxX)
                    let iy1 = min(screenTopDown.maxY, wr.maxY)
                    let w = ix1 - ix0
                    let h = iy1 - iy0
                    let localRect = ASRect(
                        x: ix0 - screenTopDown.minX,
                        y: iy0 - screenTopDown.minY,
                        width: w,
                        height: h
                    )
                    let unclippedLocal = ASRect(
                        x: wr.minX - screenTopDown.minX,
                        y: wr.minY - screenTopDown.minY,
                        width: wr.width,
                        height: wr.height
                    )
                    return WindowSnapCandidate.make(
                        windowID: desc.windowID,
                        localRect: localRect,
                        unclippedLocalRect: unclippedLocal,
                        ownerName: desc.ownerName,
                        title: desc.title,
                        screenSize: localScreenSize
                    )
                }

                return CapturedScreenSnapshot(
                    screen: screen,
                    frameInGlobalAppKit: display.frame,
                    frameTopDown: screenTopDown,
                    cgImage: cgImg,
                    backingScale: scale,
                    windowsLocalTopDown: localWindows, displayID: display.id
                )
            }
        }
        return readers
    }
}

@MainActor
enum PermissionReset {
    case screenRecordingAndAccessibility
    case accessibility

    static let requestScreenCaptureArgument = "--request-screen-capture"
    static let requestAccessibilityArgument = "--request-accessibility"

    private static var isResetting = false

    func resetAndRelaunch(
        reset: @escaping @MainActor (String, @escaping @MainActor (Bool) -> Void) -> Void = { permission, reply in
            DispatchQueue.global(qos: .userInitiated).async {
                let success = resetPermission(permission)
                DispatchQueue.main.async { reply(success) }
            }
        },
        relaunch: @escaping @MainActor ([String]) -> Void = ScreenCaptureService.relaunchApplication,
        reportFailure: @escaping @MainActor () -> Void = {
            ToastHUD.show(L10n.tr("权限重置失败，可重试", "Could not reset permissions. Try again."), kind: .warning)
        }
    ) {
        guard !Self.isResetting else { return }
        Self.isResetting = true
        func finish(_ action: () -> Void) {
            Self.isResetting = false
            action()
        }
        func accessibility(afterScreenReset screen: Bool) {
            reset("Accessibility") { success in
                if screen { finish { relaunch([Self.requestScreenCaptureArgument]) } }
                else if success { finish { relaunch([Self.requestAccessibilityArgument]) } }
                else { finish { reportFailure() } }
            }
        }
        if self == .screenRecordingAndAccessibility { reset("ScreenCapture", accessibility) }
        else { accessibility(afterScreenReset: false) }
    }

    nonisolated static func runResetProcess(_ process: Process, timeout: DispatchTimeInterval = .seconds(5)) throws -> Bool {
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        _ = exited.wait(timeout: .now() + timeout)
        if process.isRunning {
            process.terminate()
            _ = exited.wait(timeout: .now() + .milliseconds(100))
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            return false
        }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    nonisolated private static func resetPermission(_ permission: String) -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else {
            NSLog("Could not reset iSnip %@ permission: missing bundle identifier", permission)
            return false
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", permission, bundleID]
        do {
            return try runResetProcess(process)
        } catch {
            NSLog("Could not reset iSnip %@ permission: %@", permission, error.localizedDescription)
            return false
        }
    }
}

@MainActor
public enum AccessibilityService {
    public static func hasPermission() -> Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    public static func requestPermissionPrompt() -> Bool {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let opts = [key: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    public static func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Converts a screen-local top-down point to Quartz global top-down coordinates (`(0,0)` = primary screen top-left).
    public static func globalCGPoint(on screen: NSScreen, localTopDownPoint: ASPoint) -> CGPoint {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let screenTopDownX = Double(screen.frame.minX)
        let screenTopDownY = Double(primaryHeight - screen.frame.maxY)
        return CGPoint(
            x: screenTopDownX + localTopDownPoint.x,
            y: screenTopDownY + localTopDownPoint.y
        )
    }

    public static let syntheticScrollEventTag: Int64 = 0x4953_4E50

    /// Posts a continuous pixel-accurate downward scroll tick without trackpad momentum tail.
    public static func postPixelScroll(at globalCGPoint: CGPoint, downwardPoints: Int) {
        guard downwardPoints != 0,
              let src = CGEventSource(stateID: .hidSystemState),
              let ev = CGEvent(
                  scrollWheelEvent2Source: src,
                  units: .pixel,
                  wheelCount: 1,
                  wheel1: Int32(-downwardPoints),
                  wheel2: 0,
                  wheel3: 0
              ) else {
            return
        }
        ev.setIntegerValueField(.eventSourceUserData, value: syntheticScrollEventTag)
        ev.location = globalCGPoint
        ev.post(tap: .cghidEventTap)
    }
}

final class SaveCommitPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true
    func isCurrent() -> Bool { lock.withLock { valid } }
    @MainActor var previousChoice: OutputService.SavePanelSelection?
    @MainActor var onInvalidate: (() -> Void)?
    @MainActor func invalidate() {
        lock.withLock { valid = false }
        onInvalidate?()
        onInvalidate = nil
    }
}

@MainActor
public enum OutputService {
    struct SaveOutcome {
        let url: URL
        let updatePreferences: ((inout AirSnipConfig) -> Void)?
    }

    enum SaveResult {
        case saved(SaveOutcome), cancelled, failed
    }

    typealias OriginalReply = @MainActor (Result<URL, Error>) -> Void
    typealias OptimizationReply = @MainActor @Sendable (URL, PNGOptimizationOutcome) -> Void

    struct ImageWriteRequest {
        let image: CGImage
        let target: SaveTarget
        let format: ExportImageFormat
        let scale: Double
        let smartPngCompression: Bool
        let quality: PngCompressionQualityPreset
        let permit: SaveCommitPermit
    }

    typealias ImageWriter = @MainActor (ImageWriteRequest, OptimizationReply?, @escaping OriginalReply) -> Void

    struct SavePanelSelection {
        let evidence: SaveTarget?
        let url: URL
        let format: ExportImageFormat
        let smartPngCompression: Bool
        let quality: PngCompressionQualityPreset
    }

    typealias ChooseSaveDestination = @MainActor (AirSnipConfig) -> SavePanelSelection?

    public struct ClipboardCopyID: Codable, Equatable, Sendable {
        let bootSessionID: UUID
        fileprivate let pasteboardName: String
        fileprivate let changeCount: Int
    }

    // Scope pasteboard change counts to the system boot that issued them.
    private static let clipboardBootSessionID: UUID = {
        var value = [CChar](repeating: 0, count: 37)
        var size = value.count
        guard sysctlbyname("kern.bootsessionuuid", &value, &size, nil, 0) == 0,
              let id = UUID(uuidString: String(cString: value)) else { return UUID() }
        return id
    }()

    struct ClipboardVersion: Equatable, Sendable {
        let pasteboardName: String
        let changeCount: Int

        init(_ board: NSPasteboard, changeCount: Int? = nil) {
            pasteboardName = board.name.rawValue
            self.changeCount = changeCount ?? board.changeCount
        }
    }

    public struct ClipboardPublication {
        let version: ClipboardVersion
        let token: UUID
        let allowsAnnotationHandoff: Bool
    }

    static let publicationBegan = Notification.Name("io.zzusec.isnip.clipboard-publication-began")

    // Clipboard publications are initiated on the main thread.
    private static var currentClipboardToken: UUID?

    static func isCurrentClipboardPublication(_ token: UUID) -> Bool { currentClipboardToken == token }

    @discardableResult
    static func beginClipboardPublication() -> UUID {
        let token = UUID()
        currentClipboardToken = token
        NotificationCenter.default.post(name: publicationBegan, object: token)
        return token
    }

    struct PreparedClipboardImage: @unchecked Sendable {
        enum Payload {
            case png(Data)
            case fallback(CGImage, NSSize)
        }

        let payload: Payload
        let allowsAnnotationHandoff: Bool
    }

    @discardableResult
    public static func copyImageToClipboard(
        _ image: CGImage, backingScale: Double = 2.0, config: AirSnipConfig? = nil,
        to pasteboard: NSPasteboard = .general, onPublished: (() -> Void)? = nil
    ) -> ClipboardPublication? {
        copyImageToClipboard(image, backingScale: backingScale, config: config, to: pasteboard,
                             encodePNG: { try ImageEncoder.encode($0, format: .png, scale: $1) },
                             write: { $0.writeObjects([$1]) }, onPublished: onPublished)
    }

    nonisolated static func allowsClipboardQuantization(width: Int, height: Int) -> Bool {
        width > 0 && height > 0 && width <= 6_000_000 / height
    }

    nonisolated static func prepareClipboardImage(
        _ image: CGImage,
        backingScale: Double,
        config: AirSnipConfig?,
        expectedClipboardGeneration: UInt64? = nil,
        encodePNG: (CGImage, Double) throws -> Data = { try ImageEncoder.encode($0, format: .png, scale: $1) },
        resolveQuantizer: () -> URL? = { PngSmartCompressor.resolveHelperBinary(named: "pngquant") },
        clipboardWorkspace: () throws -> ResourceWorkspace = PngSmartCompressor.makeClipboardWorkspace,
        readCandidate: (URL) throws -> Data = { try Data(contentsOf: $0) },
        validateCandidate: ((Data, Data) -> Bool)? = nil
    ) -> PreparedClipboardImage {
        let scale = ImageEncoder.effectiveScale(backingScale)
        if let raw = try? encodePNG(image, scale), !raw.isEmpty {
            let compress = (config?.smartPngCompression ?? true) && (config?.compressClipboardPng ?? true)
            let png: PngSmartCompressor.ClipboardPNG
            if compress, allowsClipboardQuantization(width: image.width, height: image.height),
               expectedClipboardGeneration == nil || HelperSupervisor.shared.currentClipboardGeneration() == expectedClipboardGeneration {
                let expectedWidth = image.width
                let expectedHeight = image.height
                let expectedDPI = ImageEncoder.dpiForBackingScale(scale)
                let validator: (Data, Data) -> Bool = validateCandidate ?? { candidate, _ in
                    PngSmartCompressor.isCompleteClipboardPNG(
                        candidate, width: expectedWidth, height: expectedHeight, dpi: expectedDPI
                    )
                }
                png = PngSmartCompressor.clipboardPNG(
                    raw, quality: config?.pngCompressionQuality ?? .visuallyLossless, pngquant: resolveQuantizer(),
                    workspace: clipboardWorkspace, readCandidate: readCandidate, validateCandidate: validator,
                    expectedClipboardGeneration: expectedClipboardGeneration
                )
            } else {
                png = .init(data: raw, source: .original)
            }
            return PreparedClipboardImage(
                payload: .png(png.data),
                allowsAnnotationHandoff: png.source != .externalQuantizer
            )
        }
        let size = NSSize(width: Double(image.width) / scale, height: Double(image.height) / scale)
        return PreparedClipboardImage(payload: .fallback(image, size), allowsAnnotationHandoff: true)
    }

    @discardableResult
    static func commitPreparedClipboardImage(
        _ prepared: PreparedClipboardImage,
        token: UUID,
        expectedChangeCount: Int?,
        to pasteboard: NSPasteboard,
        prepareItem: (NSPasteboardItem, Data) -> Bool = { $0.setData($1, forType: .png) },
        write: (NSPasteboard, NSPasteboardWriting) -> Bool = { $0.writeObjects([$1]) },
        onPublished: (() -> Void)? = nil
    ) -> ClipboardPublication? {
        guard isCurrentClipboardPublication(token) else { return nil }
        if let expectedChangeCount, pasteboard.changeCount != expectedChangeCount { return nil }
        let object: NSPasteboardWriting
        switch prepared.payload {
        case .png(let data):
            let item = NSPasteboardItem()
            guard prepareItem(item, data) else { return nil }
            object = item
        case .fallback(let image, let size):
            object = NSImage(cgImage: image, size: size)
        }
        guard isCurrentClipboardPublication(token) else { return nil }
        if let expectedChangeCount, pasteboard.changeCount != expectedChangeCount { return nil }
        let version = ClipboardVersion(pasteboard, changeCount: pasteboard.clearContents())
        guard write(pasteboard, object) else { return nil }
        onPublished?()
        guard pasteboard.changeCount == version.changeCount else { return nil }
        return ClipboardPublication(version: version, token: token, allowsAnnotationHandoff: prepared.allowsAnnotationHandoff)
    }

    @discardableResult
    static func copyImageToClipboard(
        _ image: CGImage, backingScale: Double, config: AirSnipConfig?, to pasteboard: NSPasteboard,
        encodePNG: (CGImage, Double) throws -> Data,
        resolveQuantizer: () -> URL? = { PngSmartCompressor.resolveHelperBinary(named: "pngquant") },
        clipboardWorkspace: () throws -> ResourceWorkspace = PngSmartCompressor.makeClipboardWorkspace,
        readCandidate: (URL) throws -> Data = { try Data(contentsOf: $0) },
        validateCandidate: ((Data, Data) -> Bool)? = nil,
        prepareItem: (NSPasteboardItem, Data) -> Bool = { $0.setData($1, forType: .png) },
        write: (NSPasteboard, NSPasteboardWriting) -> Bool, onPublished: (() -> Void)?
    ) -> ClipboardPublication? {
        let token = beginClipboardPublication()
        let prepared = prepareClipboardImage(
            image,
            backingScale: backingScale,
            config: config,
            encodePNG: encodePNG,
            resolveQuantizer: resolveQuantizer,
            clipboardWorkspace: clipboardWorkspace,
            readCandidate: readCandidate,
            validateCandidate: validateCandidate
        )
        return commitPreparedClipboardImage(
            prepared,
            token: token,
            expectedChangeCount: nil,
            to: pasteboard,
            prepareItem: prepareItem,
            write: write,
            onPublished: onPublished
        )
    }

    @discardableResult
    public static func copyStringToClipboard(_ text: String, to pasteboard: NSPasteboard = .general) -> Bool {
        let token = beginClipboardPublication()
        guard isCurrentClipboardPublication(token) else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    public static func readImageFromClipboard(
        from pasteboard: NSPasteboard = .general
    ) -> (cgImage: CGImage, pointSize: NSSize)? {
        let changeCount = pasteboard.changeCount
        guard let image = readPasteboardImage(pasteboard), pasteboard.changeCount == changeCount else { return nil }
        return image
    }

    typealias ClipboardPin = (
        cgImage: CGImage, pointSize: NSSize, copyID: ClipboardCopyID, originalText: String?, isTextPreviewClipped: Bool
    )

    @MainActor struct ClipboardOffer {
        let copyID: ClipboardCopyID
        let version: ClipboardVersion
        let estimatedBytes: Int?
        let prepare: () -> ClipboardPin?
    }

    static func clipboardOffer(from board: NSPasteboard, version: ClipboardVersion, excluding previous: ClipboardCopyID?) -> ClipboardOffer? {
        let revision = board.changeCount
        guard ClipboardVersion(board, changeCount: revision) == version else { return nil }
        let id = clipboardCopyID(version)
        guard id != previous else { return nil }
        // Freeze the offered representation, not a display bitmap. Only the accepted F3
        // request renders it; another writer cannot change the pixels under its copy ID.
        let types = NSImage.imageTypes.map(NSPasteboard.PasteboardType.init(rawValue:))
        let data = board.availableType(from: types).flatMap { board.data(forType: $0) }
        let text = board.string(forType: .string)
        guard board.changeCount == revision, data != nil || text?.isEmpty == false else { return nil }
        let estimatedBytes = data.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }.flatMap(PixelCost.decodedEstimate)
        return ClipboardOffer(copyID: id, version: version, estimatedBytes: estimatedBytes) {
            if let data, let image = NSImage(data: data).flatMap(OutputService.pinImage) {
                return (image.cgImage, image.pointSize, id, nil, false)
            }
            guard let text, !text.isEmpty, let image = OutputService.renderPinText(text) else { return nil }
            return (image.cgImage, image.pointSize, id, text, image.isClipped)
        }
    }

    static func readPinFromClipboard(from pasteboard: NSPasteboard, excluding previousCopy: ClipboardCopyID?) -> ClipboardPin? {
        let version = ClipboardVersion(pasteboard)
        return clipboardOffer(from: pasteboard, version: version, excluding: previousCopy)?.prepare()
    }

    static func clipboardCopyID(_ version: ClipboardVersion) -> ClipboardCopyID {
        ClipboardCopyID(bootSessionID: clipboardBootSessionID, pasteboardName: version.pasteboardName,
                        changeCount: version.changeCount)
    }

    private static func readPasteboardImage(_ pasteboard: NSPasteboard) -> (cgImage: CGImage, pointSize: NSSize)? {
        guard let nsImage = NSImage(pasteboard: pasteboard) else { return nil }
        return pinImage(nsImage)
    }

    private static func pinImage(_ nsImage: NSImage) -> (cgImage: CGImage, pointSize: NSSize)? {
        var rect = NSRect(origin: .zero, size: nsImage.size)
        guard let cg = nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              cg.width > 0, cg.height > 0 else {
            return nil
        }
        let ptSize = nsImage.size.width > 1 && nsImage.size.height > 1
            ? nsImage.size
            : NSSize(width: CGFloat(cg.width) / 2.0, height: CGFloat(cg.height) / 2.0)
        return (cg, ptSize)
    }

    private static func renderPinText(_ text: String) -> (cgImage: CGImage, pointSize: NSSize, isClipped: Bool)? {
        let font = NSFont.monospacedSystemFont(ofSize: 15, weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: CGColor(gray: 0, alpha: 1)
        ]
        let padding: CGFloat = 12
        let scale = max(1, NSScreen.main?.backingScaleFactor ?? 2)
        let maxSide = 8192
        let maxBitmapBytes = 32 * 1024 * 1024

        // Bound typesetting work before shaping the clipboard text.
        let scalars = text.unicodeScalars
        let preview = scalars.prefix(64 * 1024)
        let minimumLineHeight = ceil(font.ascender - font.descender + font.leading)
        let lineLimit = Int((CGFloat(maxSide) / scale - padding * 2) / minimumLineHeight)
        let sourceLines = String(preview).split(
            maxSplits: lineLimit, omittingEmptySubsequences: false, whereSeparator: \.isNewline
        )
        let lines = sourceLines.prefix(lineLimit).map { line in
            CTLineCreateWithAttributedString(NSAttributedString(string: String(line), attributes: attributes))
        }
        var width: CGFloat = 0
        var ascent = font.ascender
        var descent = -font.descender
        var leading = font.leading
        for line in lines {
            var lineAscent: CGFloat = 0
            var lineDescent: CGFloat = 0
            var lineLeading: CGFloat = 0
            let lineWidth = CTLineGetTypographicBounds(line, &lineAscent, &lineDescent, &lineLeading)
            width = max(width, CGFloat(lineWidth))
            ascent = max(ascent, lineAscent)
            descent = max(descent, lineDescent)
            leading = max(leading, lineLeading)
        }

        let lineHeight = ceil(ascent + descent + leading)
        let naturalWidth = max(32, ceil(width) + padding * 2)
        let pixelWidth = Int(min(ceil(naturalWidth * scale), CGFloat(maxSide)))
        // Align the stride explicitly so row padding is included in the budget.
        let bytesPerRow = (pixelWidth * 4 + 63) / 64 * 64
        let maxPixelHeight = min(maxSide, maxBitmapBytes / bytesPerRow)
        let visibleLineCount = min(lines.count, Int((CGFloat(maxPixelHeight) / scale - padding * 2) / lineHeight))
        guard visibleLineCount > 0 else { return nil }
        let pointSize = NSSize(
            width: min(naturalWidth, CGFloat(pixelWidth) / scale),
            height: lineHeight * CGFloat(visibleLineCount) + padding * 2
        )
        let pixelHeight = min(Int(ceil(pointSize.height * scale)), maxPixelHeight)
        guard let context = CGContext(
            data: nil, width: pixelWidth, height: pixelHeight,
            bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        context.scaleBy(x: scale, y: scale)
        let clipsWidth = pointSize.width < naturalWidth
        if clipsWidth {
            context.clip(to: CGRect(x: 0, y: 0, width: pointSize.width - padding, height: pointSize.height))
        }
        for (index, line) in lines.prefix(visibleLineCount).enumerated() {
            context.textPosition = CGPoint(x: padding, y: pointSize.height - padding - ascent - CGFloat(index) * lineHeight)
            CTLineDraw(line, context)
        }
        guard let cgImage = context.makeImage() else { return nil }
        let isClipped = clipsWidth || visibleLineCount < sourceLines.count || preview.endIndex != scalars.endIndex
        return (cgImage, pointSize, isClipped)
    }

    private static func chooseOpenPanelURL(configure: (NSOpenPanel) -> Void) -> URL? {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        configure(panel)
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func selectOCRFile() -> URL? {
        chooseOpenPanelURL { panel in
            panel.title = L10n.tr("选择图片", "Choose Image")
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowedContentTypes = [.image]
        }
    }

    nonisolated static func customSaveDirectory(for config: AirSnipConfig) -> URL? {
        guard let path = config.lastSaveDirectory, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    nonisolated public static func defaultSaveDirectoryURL(for config: AirSnipConfig) -> URL {
        if let custom = customSaveDirectory(for: config) { return custom }
        let fm = FileManager.default
        if let sysLoc = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"),
           !sysLoc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expanded = (sysLoc as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: expanded, isDirectory: true)
            }
        }
        if let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            return downloads
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Downloads", isDirectory: true)
    }

    public static func displayPath(for url: URL) -> String {
        (url.path as NSString).abbreviatingWithTildeInPath
    }

    nonisolated static func pinHistoryRootURL(for config: AirSnipConfig) -> URL {
        if let path = config.pinHistoryDirectory, !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        return defaultSaveDirectoryURL(for: config)
            .appendingPathComponent(AirSnipConfig.defaultPinHistoryDirectoryName, isDirectory: true)
    }

    public static func chooseSaveDirectory(initial: URL) -> URL? {
        chooseOpenPanelURL { panel in
            panel.title = L10n.tr("选择保存位置", "Choose Save Folder")
            panel.prompt = L10n.tr("选择", "Select")
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.directoryURL = initial
        }
    }

    static func writeEncodedImage(using delivery: PNGFileDelivery) -> ImageWriter {
        { request, optimized, original in
            let source: PNGSource = request.format == .png
                ? .image(request.image, scale: request.scale)
                : .formatted(request.image, request.format, scale: request.scale)
            deliverImage(
                source,
                target: request.target,
                optimizePNG: request.format == .png && request.smartPngCompression,
                quality: request.quality,
                permit: request.permit,
                delivery: delivery,
                onFinalCompressed: optimized,
                original: original
            )
        }
    }

    nonisolated static func deliverImage(
        _ source: PNGSource,
        target: SaveTarget,
        optimizePNG: Bool,
        quality: PngCompressionQualityPreset,
        permit: SaveCommitPermit,
        delivery: PNGFileDelivery = .shared,
        onFinalCompressed: OptimizationReply?,
        original: @escaping OriginalReply
    ) {
        // The original callback precedes optional optimization even in a termination modal loop.
        var deliveredURL: URL?
        delivery.save(source, target: target, optimize: optimizePNG, quality: quality, isCurrent: permit.isCurrent) { result in
            deliveredURL = try? result.get()
            RunLoop.onMainCommon { original(result) }
        } finished: { outcome in
            guard let url = deliveredURL, let onFinalCompressed else { return }
            RunLoop.onMainCommon { onFinalCompressed(url, outcome) }
        }
    }

    static func showSaveFailure(_ config: AirSnipConfig, error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.tr("保存失败", "Failed to Save", in: config.language)
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    private static var openSavePanels: [any SavePanelSurface] = []
    static func cancelUnconfirmedPanels() {
        for panel in openSavePanels.reversed() { panel.cancel(nil) }
    }

    static func chooseSaveDestination(config: AirSnipConfig, directory: URL, previous: SavePanelSelection?,
                                      makePanel: @MainActor () -> any SavePanelSurface = {
                                          NSApp.activate(ignoringOtherApps: true)
                                          return NSSavePanel()
                                      }, evidence injectedEvidence: PanelEvidence? = nil) -> SavePanelSelection? {
        let panel = makePanel()
        panel.panelTitle = L10n.tr("保存截图", "Save Screenshot")
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false

        var chosenFormat = previous?.format ?? config.lastSaveFormat
        var chosenSmartCompress = previous?.smartPngCompression ?? config.smartPngCompression
        var chosenQuality = previous?.quality ?? config.pngCompressionQuality

        let baseName = config.nameStyle.formatBaseName()
        panel.nameFieldStringValue = previous?.url.lastPathComponent ?? "\(baseName).\(chosenFormat.fileExtension)"

        let evidence = injectedEvidence ?? PanelEvidence()
        panel.delegate = evidence
        panel.allowsOtherFileTypes = false
        panel.allowedContentTypes = [chosenFormat.contentType]
        panel.directoryURL = previous?.url.deletingLastPathComponent() ?? directory
        func observeCandidate() {
            evidence.observe(evidence.candidate(directory: panel.directoryURL, filename: panel.nameFieldStringValue, format: chosenFormat), format: chosenFormat)
        }
        observeCandidate()

        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 386, height: 72))

        func label(_ title: String, y: CGFloat) -> NSTextField {
            let field = NSTextField(labelWithString: title)
            field.font = .systemFont(ofSize: 12.5, weight: .medium)
            field.alignment = .right
            field.lineBreakMode = .byClipping
            field.frame = NSRect(x: 10, y: y, width: 96, height: 20)
            return field
        }

        let fmtLabel = label(L10n.tr("格式：", "Format:"), y: 41)
        let fmtPopup = NSPopUpButton(frame: NSRect(x: 112, y: 37, width: 132, height: 28), pullsDown: false)
        fmtPopup.addItems(withTitles: ExportImageFormat.allCases.map(\.displayName))
        if let idx = ExportImageFormat.allCases.firstIndex(of: chosenFormat) {
            fmtPopup.selectItem(at: idx)
        }

        let compLabel = label(L10n.tr("无损压缩：", "Compress:"), y: 11)
        let compSwitch = NSSwitch(frame: NSRect(x: 114, y: 9, width: 42, height: 24))
        compSwitch.state = chosenSmartCompress ? .on : .off

        let qualityPopup = NSPopUpButton(frame: NSRect(x: 164, y: 7, width: 112, height: 28), pullsDown: false)
        qualityPopup.addItems(withTitles: PngCompressionQualityPreset.allCases.map { $0.title(in: config.language) })
        if let qIdx = PngCompressionQualityPreset.allCases.firstIndex(of: chosenQuality) {
            qualityPopup.selectItem(at: qIdx)
        }

        func syncAccessoryStates() {
            let isPng = (chosenFormat == .png)
            compSwitch.isEnabled = isPng
            compLabel.alphaValue = isPng ? 1.0 : 0.45
            qualityPopup.isEnabled = isPng && chosenSmartCompress
        }
        syncAccessoryStates()

        @MainActor
        final class SaveAccessoryTarget: NSObject {
            let handle: (AnyObject) -> Void
            init(_ handle: @escaping (AnyObject) -> Void) { self.handle = handle }
            @objc func changed(_ sender: AnyObject) { handle(sender) }
        }

        let helper = SaveAccessoryTarget { sender in
            if sender === fmtPopup {
                let fmt = ExportImageFormat.allCases[max(0, min(ExportImageFormat.allCases.count - 1, fmtPopup.indexOfSelectedItem))]
                chosenFormat = fmt
                panel.allowedContentTypes = [fmt.contentType]
                observeCandidate()
                syncAccessoryStates()
            } else if sender === compSwitch {
                chosenSmartCompress = compSwitch.state == .on
                syncAccessoryStates()
            } else if sender === qualityPopup {
                chosenQuality = PngCompressionQualityPreset.allCases[max(0, min(PngCompressionQualityPreset.allCases.count - 1, qualityPopup.indexOfSelectedItem))]
            }
        }
        for control in [fmtPopup, compSwitch, qualityPopup] as [NSControl] {
            control.target = helper
            control.action = #selector(SaveAccessoryTarget.changed(_:))
        }
        [fmtLabel, fmtPopup, compLabel, compSwitch, qualityPopup].forEach(accessory.addSubview)
        panel.accessoryView = accessory

        // Native panels can edit the name in a separate view service. Sample its public
        // fields in common modes; filesystem probes never run in the delegate.
        let timer = Timer(timeInterval: 0.075, repeats: true) { _ in MainActor.assumeIsolated { observeCandidate() } }
        RunLoop.main.add(timer, forMode: .common)
        openSavePanels.append(panel)
        defer { timer.invalidate(); openSavePanels.removeAll { $0 === panel } }
        let response = panel.runModal()
        _ = helper // keep alive during modal loop
        guard response == .OK, let url = panel.url else {
            return nil
        }
        return SavePanelSelection(
            evidence: evidence.authorized(url, format: chosenFormat), url: url, format: chosenFormat, smartPngCompression: chosenSmartCompress, quality: chosenQuality
        )
    }
}

@MainActor
public final class GlobalHotkeyManager {
    public enum Action: UInt32 {
        case screenshot = 1
        case pin = 2
        case pinBorderToggle = 3
        case ocrCapture = 4
        case longshotCapture = 5
        case windowCapture = 6
        case togglePinsVisibility = 9
    }

    private static let globalSignature = OSType(0x4153_4E50)    // 'ASNP'
    private static let transientSignature = OSType(0x4C53_4854) // 'LSHT'

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var transientHotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var transientHandler: ((UInt32) -> Void)?
    private var mouseMonitor: Any?
    private var boundMouseActions: [MouseExtraButton: Action] = [:]
    var keyboardRegistrationOverride: ((Action, HotkeyBinding) -> Bool)?
    public var onTrigger: ((Action) -> Void)?

    nonisolated(unsafe) private static weak var sharedInstance: GlobalHotkeyManager?
    public static var shared: GlobalHotkeyManager? { sharedInstance }

    public init() {
        Self.sharedInstance = self
        installCarbonHandler()
    }

    private func installCarbonHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let callback: EventHandlerUPP = { _, event, _ -> OSStatus in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hkID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            if status == noErr {
                if hkID.signature == GlobalHotkeyManager.transientSignature {
                    let id = hkID.id
                    DispatchQueue.main.async {
                        GlobalHotkeyManager.sharedInstance?.transientHandler?(id)
                    }
                } else if hkID.signature == GlobalHotkeyManager.globalSignature,
                          let action = Action(rawValue: hkID.id) {
                    // Application-target Carbon events arrive on the main event loop. Check
                    // the current session now, not on a later turn after a modal save exits.
                    MainActor.assumeIsolated { GlobalHotkeyManager.sharedInstance?.onTrigger?(action) }
                }
            }
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &eventType, nil, &eventHandlerRef)
    }

    /// Registers temporary session-scoped Carbon hotkeys (e.g., `Enter`, `Space`, `Esc`, `⌘S` during Longshot)
    /// that reliably intercept and consume keystrokes even when a browser or other app owns focus.
    /// Returns the set of `id`s that were successfully registered via Carbon.
    @discardableResult
    public func registerTransientHotKeys(
        _ specs: [(id: UInt32, keyCode: Int, modifiers: UInt32)],
        onPress: @escaping (UInt32) -> Void
    ) -> Set<UInt32> {
        unregisterTransientHotKeys()
        transientHandler = onPress
        return updateTransientHotKeys(specs)
    }

    func updateTransientHotKeys(_ specs: [(id: UInt32, keyCode: Int, modifiers: UInt32)]) -> Set<UInt32> {
        let desired = Set(specs.map(\.id))
        for (id, ref) in transientHotKeyRefs where !desired.contains(id) {
            UnregisterEventHotKey(ref)
            transientHotKeyRefs.removeValue(forKey: id)
        }
        for spec in specs where transientHotKeyRefs[spec.id] == nil {
            let hkID = EventHotKeyID(signature: Self.transientSignature, id: spec.id)
            var ref: EventHotKeyRef?
            let st = RegisterEventHotKey(
                UInt32(spec.keyCode),
                spec.modifiers,
                hkID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if st == noErr, let ref {
                transientHotKeyRefs[spec.id] = ref
            }
        }
        return Set(transientHotKeyRefs.keys)
    }

    public func unregisterTransientHotKeys() {
        for ref in transientHotKeyRefs.values {
            UnregisterEventHotKey(ref)
        }
        transientHotKeyRefs.removeAll()
        transientHandler = nil
    }

    @discardableResult
    public func apply(hotkeys: HotkeyConfig, lang: AppLanguage = L10n.current) -> [String] {
        unregisterAll()
        let failures = Self.registerBindings(
            hotkeys, lang: lang,
            keyboard: keyboardRegistrationOverride ?? registerKeyboard,
            mouse: { action, button in self.boundMouseActions[button] = action }
        )
        if !boundMouseActions.isEmpty {
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .otherMouseDown) { [weak self] ev in
                guard let btn = MouseExtraButton(rawValue: ev.buttonNumber) else { return }
                MainActor.assumeIsolated {
                    if let act = self?.boundMouseActions[btn] {
                        self?.onTrigger?(act)
                    }
                }
            }
        }
        return failures
    }

    private func registerKeyboard(_ action: Action, binding: HotkeyBinding) -> Bool {
        guard let code = binding.keyCode else { return false }
        let id = EventHotKeyID(signature: Self.globalSignature, id: action.rawValue)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(code), binding.modifiers.carbonFlags, id, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return false }
        hotKeyRefs.append(ref)
        return true
    }

    private static func action(for keyPath: WritableKeyPath<HotkeyConfig, HotkeyBinding>) -> Action {
        switch keyPath {
        case \.screenshot: return .screenshot
        case \.windowCapture: return .windowCapture
        case \.longshotCapture: return .longshotCapture
        case \.ocrCapture: return .ocrCapture
        case \.pin: return .pin
        case \.togglePinsVisibility: return .togglePinsVisibility
        case \.pinBorderToggle: return .pinBorderToggle
        default: preconditionFailure("Unmapped global hotkey keyPath: \(keyPath)")
        }
    }

    static func registerBindings(_ hotkeys: HotkeyConfig, lang: AppLanguage,
                                 keyboard: (Action, HotkeyBinding) -> Bool, mouse: (Action, MouseExtraButton) -> Void) -> [String] {
        var failures: [String] = []
        for descriptor in HotkeyDescriptor.globals {
            let action = action(for: descriptor.keyPath)
            let binding = hotkeys[keyPath: descriptor.keyPath]
            if binding.isUnbound { continue }
            if let button = binding.mouseButton {
                mouse(action, button)
            } else if binding.keyCode != nil, !keyboard(action, binding) {
                let title = L10n.tr(descriptor.conflictTitle.zh, descriptor.conflictTitle.en, in: lang)
                let keyStr = binding.displayString(in: lang)
                failures.append(lang.isEnglish ? "\(title) (\(keyStr)) is already in use" : "\(title)（\(keyStr)）已被占用")
            }
        }
        return failures
    }

    public func unregisterAll() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        boundMouseActions.removeAll()
        if let mon = mouseMonitor {
            NSEvent.removeMonitor(mon)
            mouseMonitor = nil
        }
    }
}

final class LoginItemSettings: ObservableObject {
    enum Change {
        case register
        case unregister

        func isConfirmed(by status: SMAppService.Status) -> Bool {
            switch (self, status) {
            case (.register, .enabled), (.register, .requiresApproval),
                 (.unregister, .notRegistered), (.unregister, .notFound):
                return true
            default:
                return false
            }
        }
    }

    struct FailedChange {
        let change: Change
        let error: Error?
    }

    @Published private(set) var status = SMAppService.Status.notFound
    @Published private(set) var failedChange: FailedChange?
    private let read: () -> SMAppService.Status
    private let register: () throws -> Void
    private let unregister: () throws -> Void

    init(read: @escaping () -> SMAppService.Status = { SMAppService.mainApp.status },
         register: @escaping () throws -> Void = { try SMAppService.mainApp.register() },
         unregister: @escaping () throws -> Void = { try SMAppService.mainApp.unregister() }) {
        self.read = read
        self.register = register
        self.unregister = unregister
    }

    var isRegistered: Bool { Change.register.isConfirmed(by: status) }

    func refresh() {
        let reportedStatus = read()
        guard status != reportedStatus else { return }
        status = reportedStatus
        if failedChange?.change.isConfirmed(by: reportedStatus) == true {
            failedChange = nil
        }
    }

    @discardableResult
    func setEnabled(_ shouldLaunchAtLogin: Bool) -> Bool {
        refresh()
        let change: Change = shouldLaunchAtLogin ? .register : .unregister
        let performChange: () throws -> Void
        switch (change, status) {
        case (.register, .notRegistered), (.register, .notFound):
            performChange = register
        case (.unregister, .enabled), (.unregister, .requiresApproval):
            performChange = unregister
        default:
            return change.isConfirmed(by: status)
        }

        let result = Result(catching: performChange)
        refresh()
        let error: Error?
        switch result {
        case .success where change.isConfirmed(by: status):
            failedChange = nil
            return true
        case .success:
            error = nil
        case .failure(let underlyingError):
            error = underlyingError
        }
        failedChange = FailedChange(change: change, error: error)
        return false
    }
}

public struct UpdateReleaseInfo: Sendable {
    public let version: String
    public let htmlURL: URL
    public let downloadURL: URL?
}

public enum UpdateChecker {
    public enum Status: Sendable {
        case available(UpdateReleaseInfo)
        case upToDate
        case noPublishedRelease
    }

    public static var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.4.0"
    }

    public static var releaseRepo: String {
        (Bundle.main.infoDictionary?["AirSnipUpdateRepository"] as? String) ?? "zhihaoHappyeveryday/isnip"
    }

    public static var repositoryURL: URL {
        URL(string: "https://github.com/\(releaseRepo)")!
    }

    public static func checkLatest(
        installedVersion: String = currentVersion,
        fetch: (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
    ) async -> Result<Status, Error> {
        guard let apiURL = URL(string: "https://api.github.com/repos/\(releaseRepo)/releases/latest") else {
            return .failure(URLError(.badURL))
        }
        var req = URLRequest(url: apiURL)
        req.timeoutInterval = 8
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

        do {
            let (data, resp) = try await fetch(req)
            guard let http = resp as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            if http.statusCode == 404 {
                return .success(.noPublishedRelease)
            }
            guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String,
                  let htmlStr = json["html_url"] as? String,
                  let htmlURL = releaseURL(htmlStr, under: "tag") else {
                throw URLError(.cannotParseResponse)
            }
            let remoteVer = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            guard remoteVer.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else {
                throw URLError(.cannotParseResponse)
            }
            guard isVersionNewer(remoteVer, than: installedVersion) else {
                return .success(.upToDate)
            }
            var dmgURL: URL?
            if let assets = json["assets"] as? [[String: Any]] {
                let parsed: [(name: String, url: String)] = assets.compactMap { asset in
                    guard let name = asset["name"] as? String,
                          let dl = asset["browser_download_url"] as? String,
                          let downloadURL = releaseURL(dl, under: "download") else {
                        return nil
                    }
                    return (name: name, url: downloadURL.absoluteString)
                }
                dmgURL = ReleaseAssetSelector.selectDownloadURL(assets: parsed)
            }
            return .success(.available(UpdateReleaseInfo(version: remoteVer, htmlURL: htmlURL, downloadURL: dmgURL)))
        } catch {
            return .failure(error)
        }
    }

    private static func releaseURL(_ value: String, under section: String) -> URL? {
        guard let url = URL(string: value),
              url.scheme == "https", url.host == "github.com",
              url.standardized.path.lowercased().hasPrefix("/\(releaseRepo.lowercased())/releases/\(section)/") else {
            return nil
        }
        return url
    }

    public static func isVersionNewer(_ candidate: String, than current: String) -> Bool {
        let a = candidate.split(separator: ".").compactMap { Int($0) }
        let b = current.split(separator: ".").compactMap { Int($0) }
        let n = max(a.count, b.count)
        for i in 0..<n {
            let va = i < a.count ? a[i] : 0
            let vb = i < b.count ? b[i] : 0
            if va != vb { return va > vb }
        }
        return false
    }
}
