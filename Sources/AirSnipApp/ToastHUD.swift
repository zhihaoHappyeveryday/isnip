import AppKit
import AirSnipCore

@MainActor
enum ToastHUD {
    enum Kind {
        case success
        case information
        case warning

        var symbol: String {
            switch self {
            case .success: "checkmark"
            case .information: "info.circle"
            case .warning: "exclamationmark.triangle"
            }
        }
    }

    private struct Content: Equatable {
        let title: String
        let kind: Kind
        let detail: String?
        let countText: String?
        let symbol: String

        var defaultDuration: TimeInterval {
            if detail != nil || kind == .warning { return 3 }
            return kind == .success ? 1 : 1.5
        }
    }

    private struct SurfaceStyle: Equatable {
        let dark: Bool
        let reduceTransparency: Bool
    }

    private struct Request {
        let content: Content
        let lifetime: TimeInterval
        weak var window: NSWindow?
        let sourceDisplayID: CGDirectDisplayID?
        let isConfirmation: Bool
        let onClick: (() -> Void)?
        let onEnd: ((Presentation) -> Void)?
        let presentation = Presentation()

        func end() { onEnd?(presentation) }
    }

    private struct ActiveToast {
        var request: Request
        let style: SurfaceStyle
        let panel: ToastPanel
        let card: CardView
        var isFadingOut = false
    }

    struct Presentation: Equatable, Sendable {
        private let id = UUID()
    }

    static var getTheme: () -> ThemeSetting = { .follow }
    static var resolveDisplay: (CGDirectDisplayID) -> (screen: NSScreen, visibleFrame: CGRect)? = { id in
        NSScreen.screens.first { $0.captureID == id }.map { ($0, $0.visibleFrame) }
    }
    static var scheduleDismissal: FeedbackScheduler = scheduleFeedback

    private static var deferred: Request?
    private static var active: ActiveToast?
    private static var cancelDismissal: (@MainActor () -> Void)?
    private static let entranceDuration: TimeInterval = 0.14
    private static let exitDuration: TimeInterval = 0.15
    private static let scaleInKey = "toastScaleIn"

    static var isShowing: Bool { active != nil }
    static var presentedFrame: CGRect? { active?.panel.frame }
    static let presentedFrameDidChange = Notification.Name("iSnip.toast.presentedFrameDidChange")

    @discardableResult
    static func show(
        _ title: String,
        kind: Kind,
        detail: String? = nil,
        countText: String? = nil,
        symbol: String? = nil,
        duration: TimeInterval? = nil,
        above window: NSWindow? = nil,
        sourceDisplayID: CGDirectDisplayID? = nil,
        onClick: (() -> Void)? = nil,
        isConfirmation: Bool = false,
        onEnd: ((Presentation) -> Void)? = nil
    ) -> Presentation {
        let content = Content(title: title, kind: kind, detail: detail == "" ? nil : detail,
                              countText: countText, symbol: symbol ?? kind.symbol)
        let request = Request(content: content, lifetime: duration ?? content.defaultDuration, window: window,
                              sourceDisplayID: sourceDisplayID, isConfirmation: isConfirmation, onClick: onClick, onEnd: onEnd)
        if active?.request.isConfirmation == true, !isConfirmation {
            let superseded = deferred
            deferred = request
            superseded?.end()
        } else {
            present(request)
        }
        return request.presentation
    }

    private static func present(_ request: Request) {
        let previousFrame = presentedFrame
        let content = request.content
        let window = request.window
        let origin = request.sourceDisplayID.flatMap(resolveDisplay)
        let screen = origin?.screen ?? window?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let screenFrame = origin?.visibleFrame ?? screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let maxWidth = max(1, floor(screenFrame.width - 48))
        let backingScale = screen?.backingScaleFactor ?? 1
        let visibleLevel = NSApp.windows.lazy
            .filter { $0 !== active?.panel && $0.isVisible && $0.screen == screen }
            .map { $0.level.rawValue }
            .max() ?? 0
        let level = NSWindow.Level(rawValue: max(
            NSWindow.Level.statusBar.rawValue, max(visibleLevel, window?.level.rawValue ?? 0) + 1
        ))
        let theme = getTheme()
        let dark = theme == .dark || (theme == .follow && NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        let style = SurfaceStyle(dark: dark, reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)

        cancelDismissal?()
        cancelDismissal = nil
        let previous = active?.request
        if var current = active, current.request.content == content, current.style == style,
           current.panel.frame.width == min(maxWidth, current.card.preferredWidth) {
            let wasFadingOut = current.isFadingOut
            current.request = request
            current.panel.onClick = request.onClick
            current.isFadingOut = false
            active = current // Retire the previous presentation before stopping its animation.
            current.card.updateBackingScale(backingScale)
            position(current.panel, on: screenFrame)
            current.panel.level = level
            if wasFadingOut {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    current.panel.animator().alphaValue = 1
                }
            }
        } else {
            if let old = active {
                active = nil
                old.panel.orderOut(nil)
            }
            let card = CardView(content, maxWidth: maxWidth, style: style, backingScale: backingScale)
            let panel = ToastPanel(
                contentRect: card.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.identifier = NSUserInterfaceItemIdentifier("iSnip.toast")
            panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            panel.hidesOnDeactivate = false
            panel.animationBehavior = .none
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.level = level
            panel.onClick = request.onClick
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.contentView = card
            position(panel, on: screenFrame)
            active = ActiveToast(request: request, style: style, panel: panel, card: card)
            animateEntrance(panel, card: card)
        }

        if request.lifetime.isFinite {
            let presentation = request.presentation
            cancelDismissal = scheduleDismissal(request.lifetime) {
                // A confirmation must not remain readable after its input deadline.
                if request.isConfirmation { dismiss(presentation) }
                else { beginFadeOut(of: presentation) }
            }
        }
        previous?.end()
        if previousFrame != presentedFrame {
            NotificationCenter.default.post(name: presentedFrameDidChange, object: nil)
        }
    }

    static func dismiss(_ presentation: Presentation) {
        if let pending = deferred, pending.presentation == presentation {
            deferred = nil
            pending.end()
            return
        }
        guard let active, active.request.presentation == presentation else { return }
        Self.active = nil
        cancelDismissal?()
        cancelDismissal = nil
        active.panel.orderOut(nil)
        active.request.end()
        if let pending = deferred {
            deferred = nil
            present(pending)
        } else {
            NotificationCenter.default.post(name: presentedFrameDidChange, object: nil)
        }
    }

    private static func position(_ panel: NSPanel, on screen: NSRect) {
        let origin = NSPoint(
            x: round(screen.midX - panel.frame.width / 2),
            y: round(screen.maxY - 22 - panel.frame.height)
        )
        if panel.frame.origin != origin {
            panel.setFrameOrigin(origin)
        }
    }

    private static func animateEntrance(_ panel: NSPanel, card: NSView) {
        let timing = CAMediaTimingFunction(name: .easeOut)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        if let layer = card.layer {
            let startScale: CGFloat = 0.97
            // AppKit can anchor a view's backing layer at a corner. Scale around
            // the card center regardless of that anchor, without moving the panel.
            let centerX = layer.bounds.width * (0.5 - layer.anchorPoint.x)
            let centerY = layer.bounds.height * (0.5 - layer.anchorPoint.y)
            let start = CGAffineTransform(a: startScale, b: 0, c: 0, d: startScale,
                                          tx: centerX * (1 - startScale), ty: centerY * (1 - startScale))
            let scale = CABasicAnimation(keyPath: "transform")
            scale.fromValue = NSValue(caTransform3D: CATransform3DMakeAffineTransform(start))
            scale.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            scale.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil)
            scale.duration = entranceDuration
            scale.timingFunction = timing
            layer.add(scale, forKey: scaleInKey)
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = entranceDuration
            context.timingFunction = timing
            panel.animator().alphaValue = 1
        }
    }

    private static func beginFadeOut(of presentation: Presentation) {
        guard let current = active, current.request.presentation == presentation, !current.isFadingOut else { return }
        cancelDismissal = nil
        active?.isFadingOut = true
        current.card.layer?.removeAnimation(forKey: scaleInKey)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = exitDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            current.panel.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in dismiss(presentation) }
        })
    }

    private final class CardView: NSView {
        let preferredWidth: CGFloat
        private let surface: NSView
        private let innerEdge: NSView?

        init(_ content: Content, maxWidth: CGFloat, style: SurfaceStyle, backingScale: CGFloat) {
            let dark = style.dark
            let guided = content.detail != nil
            let title = label(content.title, font: .systemFont(ofSize: guided ? 15 : 14, weight: .semibold),
                              ink: color(dark ? 0xF3F7FB : 0x18242E))
            let detail = content.detail.map {
                label($0, font: .systemFont(ofSize: 12.5), ink: color(dark ? 0xE6EDF5 : 0x273541))
            }
            let badgeColors = accentColors(for: .warning, dark: dark)
            let count = content.countText.map {
                let label = NSTextField(labelWithString: $0)
                label.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
                label.textColor = badgeColors.ink
                label.alignment = .center
                return label
            }

            let leftInset: CGFloat = guided ? 11 : 9
            let rightInset: CGFloat = guided || count != nil ? 12 : 13
            let verticalInset: CGFloat = guided ? 11 : 8
            let iconSide: CGFloat = guided ? 32 : 21
            let iconGap: CGFloat = guided ? 10 : 7
            // A wrapping NSTextField reserves two points inside each horizontal edge.
            let fieldInset: CGFloat = 2
            let textX = leftInset + iconSide + iconGap - fieldInset
            let textRightInset = rightInset - fieldInset
            let badgeHeight: CGFloat = count == nil ? 0 : 18
            let badgeWidth = count.map { max(36, ceil($0.fittingSize.width) + 12) } ?? 0
            let badgeSpace = count == nil ? 0 : badgeWidth + 8
            let naturalTextWidth = max(ceil(title.fittingSize.width) + badgeSpace, ceil(detail?.fittingSize.width ?? 0))
            let naturalWidth = textX + naturalTextWidth + textRightInset
            preferredWidth = guided ? min(380, max(260, naturalWidth)) : naturalWidth

            // Fix the width first. The guide can use the whole column below the badge.
            let width = min(maxWidth, preferredWidth)
            let textWidth = max(1, width - textX - textRightInset)
            let titleWidth = max(1, textWidth - badgeSpace)
            let titleHeight = height(of: title, width: titleWidth)
            let titleRowHeight = max(titleHeight, badgeHeight)
            let detailGap: CGFloat = guided ? 3 : 0
            let detailHeight = detail.map { height(of: $0, width: textWidth) } ?? 0
            let textHeight = titleRowHeight + detailGap + detailHeight
            let height = max(guided ? 60 : 37, max(iconSide, textHeight) + 2 * verticalInset)
            let radius: CGFloat = guided ? 14 : height / 2
            let frame = NSRect(x: 0, y: 0, width: width, height: height)

            surface = roundedView(frame: frame, radius: radius, fill: .clear)
            innerEdge = dark ? roundedView(frame: .zero, radius: 0, fill: .clear) : nil
            super.init(frame: frame)
            wantsLayer = true
            surface.layer?.masksToBounds = true
            addSubview(surface)

            if !style.reduceTransparency {
                let frost = NSVisualEffectView(frame: bounds)
                frost.material = .popover
                frost.blendingMode = .behindWindow
                frost.state = .active
                surface.addSubview(frost)
            }
            let tint = NSView(frame: bounds)
            tint.wantsLayer = true
            tint.layer?.backgroundColor = color(dark ? 0x1E2937 : 0xFFFCF6)
                .withAlphaComponent(style.reduceTransparency ? 1 : (dark ? 0.94 : 0.92)).cgColor
            surface.addSubview(tint)

            surface.layer?.borderColor = (dark ? NSColor.black.withAlphaComponent(0.40)
                : color(0x515E6C).withAlphaComponent(0.28)).cgColor
            if let innerEdge {
                innerEdge.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
                surface.addSubview(innerEdge)
            }
            updateBackingScale(backingScale)

            let (accent, wash) = accentColors(for: content.kind, dark: dark)
            let icon = roundedView(
                frame: NSRect(x: leftInset, y: (height - iconSide) / 2, width: iconSide, height: iconSide),
                radius: guided ? 9 : iconSide / 2,
                fill: wash
            )
            let config = NSImage.SymbolConfiguration(pointSize: guided ? 17 : 12, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [accent]))
            let image = NSImage(systemSymbolName: content.symbol, accessibilityDescription: nil)
                ?? NSImage(systemSymbolName: content.kind.symbol, accessibilityDescription: nil)
            if let image = image?.withSymbolConfiguration(config) {
                let imageView = NSImageView(image: image)
                imageView.frame = icon.bounds
                imageView.imageScaling = .scaleProportionallyDown
                icon.addSubview(imageView)
            }
            surface.addSubview(icon)

            let titleTop = height - floor((height - textHeight) / 2)
            title.frame = NSRect(x: textX, y: titleTop - titleHeight, width: titleWidth, height: titleHeight)
            surface.addSubview(title)
            if let detail {
                let detailY = titleTop - titleRowHeight - detailGap - detailHeight
                detail.frame = NSRect(x: textX, y: detailY, width: textWidth, height: detailHeight)
                surface.addSubview(detail)
            }
            if let count {
                let badge = roundedView(
                    frame: NSRect(x: width - rightInset - badgeWidth, y: titleTop - badgeHeight,
                                  width: badgeWidth, height: badgeHeight),
                    radius: badgeHeight / 2,
                    fill: badgeColors.wash
                )
                let labelHeight = ceil(count.fittingSize.height)
                count.frame = NSRect(x: 0, y: (badgeHeight - labelHeight) / 2, width: badgeWidth, height: labelHeight)
                badge.addSubview(count)
                surface.addSubview(badge)
            }
        }

        required init?(coder: NSCoder) { nil }

        func updateBackingScale(_ scale: CGFloat) {
            let pixel = 1 / scale
            let outerWidth = innerEdge == nil ? 0.5 : pixel
            guard let layer = surface.layer, layer.borderWidth != outerWidth else { return }
            layer.borderWidth = outerWidth
            if let innerEdge {
                innerEdge.frame = bounds.insetBy(dx: pixel, dy: pixel)
                innerEdge.layer?.cornerRadius = max(0, layer.cornerRadius - pixel)
                innerEdge.layer?.borderWidth = pixel
            }
        }
    }

    private static func label(_ text: String, font: NSFont, ink: NSColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = font
        label.textColor = ink
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        return label
    }

    private static func height(of label: NSTextField, width: CGFloat) -> CGFloat {
        let bounds = NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)
        return ceil(label.cell?.cellSize(forBounds: bounds).height ?? label.fittingSize.height)
    }

    private static func roundedView(frame: NSRect, radius: CGFloat, fill: NSColor) -> NSView {
        let view = NSView(frame: frame)
        view.wantsLayer = true
        view.layer?.backgroundColor = fill.cgColor
        view.layer?.cornerRadius = radius
        view.layer?.cornerCurve = .continuous
        return view
    }

    private static func accentColors(for kind: Kind, dark: Bool) -> (ink: NSColor, wash: NSColor) {
        switch kind {
        case .success:
            (color(dark ? 0xA5E9C0 : 0x215B43), color(dark ? 0x284535 : 0xE1F1E6))
        case .information:
            (color(dark ? 0xBED2E3 : 0x3B566D), color(dark ? 0x2B4052 : 0xE7EEF4))
        case .warning:
            (color(dark ? 0xFFE8D0 : 0x4D2813), color(dark ? 0x412F25 : 0xF8EAD5))
        }
    }

    private static func color(_ rgb: Int) -> NSColor {
        NSColor(
            srgbRed: CGFloat(rgb >> 16 & 255) / 255,
            green: CGFloat(rgb >> 8 & 255) / 255,
            blue: CGFloat(rgb & 255) / 255,
            alpha: 1
        )
    }
}

private final class ToastPanel: NSPanel {
    var onClick: (() -> Void)? {
        didSet { ignoresMouseEvents = onClick == nil }
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, let onClick { onClick(); return }
        super.sendEvent(event)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
