import AppKit
import Carbon
import SwiftUI
import AirSnipCore

// MARK: - SwiftUI AppLanguage Environment Key

private struct AppLanguageEnvironmentKey: EnvironmentKey {
    static let defaultValue: AppLanguage = .system
}

public extension EnvironmentValues {
    var appLanguage: AppLanguage {
        get { self[AppLanguageEnvironmentKey.self] }
        set { self[AppLanguageEnvironmentKey.self] = newValue }
    }
}

// MARK: - Magpie Neutral Minimalist Design Tokens

public struct MagpiePalette {
    public let isDark: Bool
    public let canvasBg: Color
    public let cardBg: Color
    public let subtleSurface: Color
    public let cardBorder: Color
    public let focusBorder: Color
    public let rowDivider: Color
    public let inkPrimary: Color
    public let inkSecondary: Color
    public let inkTertiary: Color
    public let inkMono: Color
    public let navActivePill: Color
    public let navHoverPill: Color
    public let segmentedTrack: Color
    public let segmentedThumb: Color
    public let segmentedThumbBorder: Color
    public let solidBtnBg: Color
    public let solidBtnFg: Color
    public let statusOk: Color
    public let statusWarn: Color

    private static let light = Self(
        isDark: false,
        canvasBg: rgb(0.969, 0.969, 0.973),
        cardBg: rgb(1.0, 1.0, 1.0),
        subtleSurface: rgb(0.965, 0.965, 0.972),
        cardBorder: rgb(0.902, 0.902, 0.918),
        focusBorder: rgb(0.62, 0.62, 0.66),
        rowDivider: rgb(0.937, 0.937, 0.949),
        inkPrimary: rgb(0.094, 0.094, 0.106),
        inkSecondary: rgb(0.443, 0.443, 0.478),
        inkTertiary: rgb(0.631, 0.631, 0.667),
        inkMono: rgb(0.247, 0.247, 0.275),
        navActivePill: rgb(0.918, 0.918, 0.937),
        navHoverPill: rgb(0.938, 0.938, 0.952),
        segmentedTrack: rgb(0.945, 0.945, 0.957),
        segmentedThumb: rgb(1.0, 1.0, 1.0),
        segmentedThumbBorder: rgb(0.886, 0.886, 0.906),
        solidBtnBg: rgb(0.102, 0.102, 0.118),
        solidBtnFg: rgb(1.0, 1.0, 1.0),
        statusOk: rgb(0.10, 0.56, 0.34),
        statusWarn: rgb(0.78, 0.44, 0.08)
    )

    private static let dark = Self(
        isDark: true,
        canvasBg: rgb(0.075, 0.075, 0.086),
        cardBg: rgb(0.110, 0.110, 0.125),
        subtleSurface: rgb(0.145, 0.145, 0.165),
        cardBorder: rgb(0.169, 0.169, 0.192),
        focusBorder: rgb(0.34, 0.34, 0.38),
        rowDivider: rgb(0.149, 0.149, 0.173),
        inkPrimary: rgb(0.957, 0.957, 0.965),
        inkSecondary: rgb(0.620, 0.620, 0.659),
        inkTertiary: rgb(0.431, 0.431, 0.467),
        inkMono: rgb(0.831, 0.831, 0.847),
        navActivePill: rgb(0.165, 0.165, 0.192),
        navHoverPill: rgb(0.135, 0.135, 0.157),
        segmentedTrack: rgb(0.145, 0.145, 0.169),
        segmentedThumb: rgb(0.212, 0.212, 0.243),
        segmentedThumbBorder: rgb(0.285, 0.285, 0.325),
        solidBtnBg: rgb(0.953, 0.953, 0.965),
        solidBtnFg: rgb(0.082, 0.082, 0.094),
        statusOk: rgb(0.28, 0.78, 0.52),
        statusWarn: rgb(0.94, 0.64, 0.24)
    )

    private static func rgb(_ red: Double, _ green: Double, _ blue: Double) -> Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: 1)
    }
}

public extension MagpiePalette {
    init(colorScheme: ColorScheme) {
        self = colorScheme == .dark ? Self.dark : Self.light
    }
}

// MARK: - Monochrome Brand Mark (Viewfinder Aperture Silhouette)

public struct MagpieBrandMark: View {
    @Environment(\.colorScheme) private var colorScheme
    var size: CGFloat = 17

    public init(size: CGFloat = 17) {
        self.size = size
    }

    public var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        Canvas { ctx, sz in
            let w = sz.width
            let h = sz.height
            let s = min(w, h) / 18.0
            let minX = 2.2 * s
            let maxX = w - 2.2 * s
            let minY = 2.5 * s
            let maxY = h - 2.5 * s
            let arm = 3.8 * s
            let r = 2.0 * s
            let strokeStyle = StrokeStyle(lineWidth: 1.65 * s, lineCap: .round, lineJoin: .round)

            var corners = Path()
            for (x, y, dx, dy) in [
                (minX, minY, arm, arm), (maxX, minY, -arm, arm),
                (minX, maxY, arm, -arm), (maxX, maxY, -arm, -arm),
            ] {
                let vertical = CGPoint(x: x, y: y + dy)
                let horizontal = CGPoint(x: x + dx, y: y)
                let (start, end) = dx > 0 ? (vertical, horizontal) : (horizontal, vertical)
                corners.move(to: start)
                corners.addArc(tangent1End: CGPoint(x: x, y: y), tangent2End: end, radius: r)
                corners.addLine(to: end)
            }

            ctx.stroke(corners, with: .color(p.inkPrimary), style: strokeStyle)

            let ringSide = 5.4 * s
            let ringRect = CGRect(x: (w - ringSide) * 0.5, y: (h - ringSide) * 0.5, width: ringSide, height: ringSide)
            ctx.stroke(Path(ellipseIn: ringRect), with: .color(p.inkPrimary), lineWidth: 1.4 * s)

            let dotSide = 1.9 * s
            let dotRect = CGRect(x: (w - dotSide) * 0.5, y: (h - dotSide) * 0.5, width: dotSide, height: dotSide)
            ctx.fill(Path(ellipseIn: dotRect), with: .color(p.inkPrimary))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - Continuous Elevated Card & Full-Bleed Divider

public struct MagpieCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat = 12
    @ViewBuilder var content: () -> Content

    public init(cornerRadius: CGFloat = 12, @ViewBuilder content: @escaping () -> Content) {
        self.cornerRadius = cornerRadius
        self.content = content
    }

    public var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(p.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(p.cardBorder, lineWidth: 1)
        )
    }
}

public struct MagpieRowDivider: View {
    static let height: CGFloat = 1

    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        Rectangle()
            .fill(p.rowDivider)
            .frame(height: Self.height)
    }
}

struct MagpieDividedRows<Item: Identifiable, Row: View>: View {
    let items: [Item]
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        let firstID = items.first?.id
        ForEach(items) { item in
            if item.id != firstID { MagpieRowDivider() }
            row(item)
        }
    }
}

public struct MagpieSectionGroupRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    var trailingText: String? = nil

    public var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        HStack {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(p.inkSecondary)
            Spacer()
            if let trailingText {
                Text(trailingText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(p.inkTertiary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8.5)
        .background(p.subtleSurface.opacity(0.65))
    }
}

// MARK: - Setting Row

enum MagpieSettingRowStyle {
    case standard
    case compact
    case mutedCompact

    static let compactHeight: CGFloat = 30
}

public struct MagpieSettingRow<Control: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    private var style: MagpieSettingRowStyle = .standard
    let title: String
    var subtitle: String? = nil
    var infoTip: String? = nil
    @ViewBuilder var control: () -> Control

    init(
        title: String,
        subtitle: String? = nil,
        infoTip: String? = nil,
        style: MagpieSettingRowStyle = .standard,
        @ViewBuilder control: @escaping () -> Control
    ) {
        self.style = style
        self.title = title
        self.subtitle = subtitle
        self.infoTip = infoTip
        self.control = control
    }

    public var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let isCompact = style != .standard
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(.system(size: 13.5, weight: isCompact ? .regular : .medium))
                        .foregroundStyle(style == .mutedCompact ? p.inkSecondary : p.inkPrimary)
                    if let infoTip, !infoTip.isEmpty {
                        Image(systemName: "info.circle")
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(p.inkTertiary)
                            .help(infoTip)
                    }
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(p.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 14)
            control()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, isCompact ? 0 : (subtitle == nil ? 13.5 : 12.5))
        .frame(height: isCompact ? MagpieSettingRowStyle.compactHeight : nil)
    }
}

// MARK: - Segmented Pill Controls (Boolean [关闭 | 开启] / [Off | On] & Multi-Option)

public struct MagpieBooleanSwitch: View {
    @Environment(\.appLanguage) private var appLanguage
    @Environment(\.isEnabled) private var isEnabled
    @Binding var isOn: Bool
    var customOffLabel: String?
    var customOnLabel: String?

    public init(isOn: Binding<Bool>, offLabel: String? = nil, onLabel: String? = nil) {
        self._isOn = isOn
        self.customOffLabel = offLabel
        self.customOnLabel = onLabel
    }

    public var body: some View {
        let offText = customOffLabel ?? (appLanguage.isEnglish ? "Off" : "关闭")
        let onText = customOnLabel ?? (appLanguage.isEnglish ? "On" : "开启")
        MagpieSegmentedPicker(
            options: [(false, offText), (true, onText)],
            selection: $isOn
        )
        .opacity(isEnabled ? 1.0 : 0.48)
    }
}

public struct MagpieSegmentedPicker<Value: Hashable>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    let options: [(value: Value, label: String)]
    @Binding var selection: Value
    var compact: Bool = false
    @State private var hoveredValue: Value?

    public init(
        options: [(value: Value, label: String)],
        selection: Binding<Value>,
        compact: Bool = false
    ) {
        self.options = options
        self._selection = selection
        self.compact = compact
    }

    public var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { index in
                let opt = options[index]
                let selected = (selection == opt.value)
                let hovered = (hoveredValue == opt.value && isEnabled)
                Button {
                    guard isEnabled, selection != opt.value else { return }
                    withAnimation(.easeOut(duration: 0.14)) {
                        selection = opt.value
                    }
                } label: {
                    Text(opt.label)
                        .font(.system(size: compact ? 11.5 : 12.5, weight: selected ? .medium : .regular))
                        .foregroundStyle(selected ? p.inkPrimary : (hovered ? p.inkPrimary.opacity(0.85) : p.inkSecondary))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, compact ? 8.5 : 11)
                        .frame(height: compact ? 21 : 24)
                        .background {
                            if selected {
                                let thumb = RoundedRectangle(cornerRadius: compact ? 5 : 5.5, style: .continuous)
                                thumb.fill(p.segmentedThumb)
                                    .shadow(color: .black.opacity(p.isDark ? 0.26 : 0.055), radius: 1.5, x: 0, y: 0.5)
                                    .overlay(thumb.strokeBorder(p.segmentedThumbBorder, lineWidth: 0.75))
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside {
                        hoveredValue = opt.value
                    } else if hoveredValue == opt.value {
                        hoveredValue = nil
                    }
                }
            }
        }
        .padding(2.5)
        .background(
            RoundedRectangle(cornerRadius: compact ? 6.5 : 7.5, style: .continuous)
                .fill(p.segmentedTrack)
        )
        .opacity(isEnabled ? 1.0 : 0.48)
    }
}

// MARK: - Minimal Menu Picker Pill (Custom Crisp Pill + Native NSMenu Popup)

public struct MagpieMenuPicker<Value: Hashable>: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let options: [(value: Value, label: String)]
    @Binding var selection: Value
    var minWidth: CGFloat = 104
    var compact: Bool = false
    @State private var isHovered = false

    public init(
        _ title: String = "",
        options: [(value: Value, label: String)],
        selection: Binding<Value>,
        minWidth: CGFloat = 104,
        compact: Bool = false
    ) {
        self.title = title
        self.options = options
        self._selection = selection
        self.minWidth = minWidth
        self.compact = compact
    }

    private var currentLabel: String {
        options.first(where: { $0.value == selection })?.label ?? ""
    }

    public var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let selectedIdx = options.firstIndex(where: { $0.value == selection }) ?? 0

        HStack(spacing: 7) {
            Text(currentLabel)
                .font(.system(size: compact ? 12 : 12.5, weight: .medium))
                .foregroundStyle(p.inkPrimary)
                .lineLimit(1)
            Spacer(minLength: 2)
            Image(systemName: "chevron.down")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(p.inkSecondary)
        }
        .padding(.horizontal, compact ? 10 : 11)
        .frame(minWidth: minWidth)
        .frame(height: compact ? 26 : 29)
        .background(
            RoundedRectangle(cornerRadius: compact ? 6.5 : 7.5, style: .continuous)
                .fill(isHovered ? p.segmentedTrack : p.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: compact ? 6.5 : 7.5, style: .continuous)
                .strokeBorder(isHovered ? p.focusBorder.opacity(0.6) : p.cardBorder, lineWidth: 1)
        )
        .accessibilityHidden(true)
        .overlay(
            NSMenuTriggerOverlay(
                labels: options.map(\.label),
                selectedIndex: selectedIdx,
                accessibilityTitle: title.isEmpty ? currentLabel : title,
                isHovered: $isHovered,
                onSelect: { idx in
                    guard options.indices.contains(idx) else { return }
                    selection = options[idx].value
                }
            )
        )
        .fixedSize(horizontal: true, vertical: false)
    }
}

private struct NSMenuTriggerOverlay: NSViewRepresentable {
    let labels: [String]
    let selectedIndex: Int
    let accessibilityTitle: String
    @Binding var isHovered: Bool
    let onSelect: (Int) -> Void

    func makeNSView(context: Context) -> TriggerNSView {
        let view = TriggerNSView(frame: .zero, pullsDown: false)
        view.target = view
        view.action = #selector(TriggerNSView.pick)
        view.font = .systemFont(ofSize: 12.5)
        return view
    }

    func updateNSView(_ view: TriggerNSView, context: Context) {
        if view.itemTitles != labels {
            view.removeAllItems()
            view.addItems(withTitles: labels)
        }
        view.selectItem(at: selectedIndex)
        view.isEnabled = context.environment.isEnabled
        view.cell?.setAccessibilityLabel(accessibilityTitle)
        view.onSelect = onSelect
        view.onHoverChanged = { isHovered = $0 }
    }

    final class AccessibleCell: NSPopUpButtonCell {
        override func accessibilityPerformPress() -> Bool {
            guard let button = controlView as? NSPopUpButton, button.isEnabled else { return false }
            button.performClick(nil)
            return true
        }
    }

    final class TriggerNSView: NSPopUpButton {
        override var acceptsFirstResponder: Bool { isEnabled }
        override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor && window != nil }

        override class var cellClass: AnyClass? {
            get { AccessibleCell.self }
            set {}
        }

        var onSelect: ((Int) -> Void)?
        var onHoverChanged: ((Bool) -> Void)?
        private var trackingAreaRef: NSTrackingArea?

        @objc func pick() {
            guard isEnabled, indexOfSelectedItem >= 0 else { return }
            onSelect?(indexOfSelectedItem)
        }

        // SwiftUI paints the pill; AppKit owns its sole focus ring, menu and AX element.
        override func draw(_ dirtyRect: NSRect) {}
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingAreaRef {
                removeTrackingArea(existing)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingAreaRef = area
        }

        override func mouseEntered(with event: NSEvent) {
            onHoverChanged?(true)
        }

        override func mouseExited(with event: NSEvent) {
            onHoverChanged?(false)
        }
    }
}

// MARK: - Action Links, Copy Button & Pill Buttons

extension View {
    func magpieButtonSurface(_ color: Color, radius: CGFloat) -> some View {
        background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(color))
            .contentShape(Rectangle())
    }
}

struct MagpieHoverPillButton<Label: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false
    let active: Bool
    let radius: CGFloat
    let action: () -> Void
    @ViewBuilder let label: (Color) -> Label

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        Button(action: action) {
            label(active || isHovered ? p.inkPrimary : p.inkSecondary)
                .magpieButtonSurface(active ? p.navActivePill : (isHovered ? p.navHoverPill : .clear), radius: radius)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

public struct MagpieTextAction: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    let label: String
    var prominent: Bool = false
    let action: () -> Void
    @State private var isHovered = false

    public init(_ label: String, prominent: Bool = false, action: @escaping () -> Void) {
        self.label = label
        self.prominent = prominent
        self.action = action
    }

    public var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        Button(action: action) {
            Text(label)
                .font(.system(size: 12.5, weight: prominent ? .semibold : .regular))
                .foregroundStyle(isHovered || prominent ? p.inkPrimary : p.inkSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .magpieButtonSurface(isHovered ? p.segmentedTrack : .clear, radius: 5.5)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .opacity(isEnabled ? 1.0 : 0.45)
    }
}

public struct MagpieCopyButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var appLanguage
    let valueToCopy: String
    private let write: @MainActor (String) -> Bool
    @State private var reset: Task<Void, Never>?
    @State private var copied = false
    @State private var isHovered = false

    public init(value: String) {
        self.init(value: value) { OutputService.copyStringToClipboard($0) }
    }

    init(value: String, write: @escaping @MainActor (String) -> Bool) {
        self.valueToCopy = value
        self.write = write
    }

    public var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let tip = appLanguage.isEnglish ? "Copy" : "复制"
        let copiedTip = appLanguage.isEnglish ? "Copied" : "已复制"
        Button {
            reset?.cancel()
            copied = write(valueToCopy)
            guard copied else { return }
            reset = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                if !Task.isCancelled { copied = false }
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "square.on.square")
                .font(.system(size: 11, weight: copied ? .semibold : .regular))
                .foregroundStyle(copied ? p.statusOk : (isHovered ? p.inkPrimary : p.inkSecondary))
                .frame(width: 22, height: 22)
                .magpieButtonSurface(isHovered ? p.segmentedTrack : .clear, radius: 5)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(copied ? copiedTip : tip)
        .help(copied ? copiedTip : tip)
        .onDisappear { reset?.cancel(); copied = false }
    }
}

public struct MagpiePillButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    public enum Role {
        case primary
        case bordered
    }

    var role: Role
    var compact: Bool

    public init(role: Role, compact: Bool = false) {
        self.role = role
        self.compact = compact
    }

    public func makeBody(configuration: Configuration) -> some View {
        InnerPillButton(configuration: configuration, role: role, compact: compact, isEnabled: isEnabled)
    }

    private struct InnerPillButton: View {
        @Environment(\.colorScheme) private var colorScheme
        let configuration: Configuration
        let role: Role
        let compact: Bool
        let isEnabled: Bool
        @State private var isHovered = false

        var body: some View {
            let p = MagpiePalette(colorScheme: colorScheme)
            let pressed = configuration.isPressed
            let shape = RoundedRectangle(cornerRadius: compact ? 6 : 7, style: .continuous)
            let (background, foreground): (Color, Color) = switch role {
            case .primary:
                (p.solidBtnBg.opacity(pressed ? 0.82 : (isHovered ? 0.90 : 1)), p.solidBtnFg)
            case .bordered:
                (isHovered ? p.segmentedTrack : p.cardBg, p.inkPrimary)
            }

            configuration.label
                .font(.system(size: compact ? 11.5 : 12.5, weight: role == .primary ? .semibold : .medium))
                .foregroundStyle(foreground)
                .padding(.horizontal, compact ? 9 : 12)
                .frame(height: compact ? 25 : 28)
                .background(shape.fill(background))
                .overlay {
                    if role == .bordered {
                        shape.strokeBorder(isHovered ? p.focusBorder.opacity(0.6) : p.cardBorder, lineWidth: 1)
                    }
                }
                .scaleEffect(pressed ? 0.98 : 1)
                .opacity(isEnabled ? 1.0 : 0.42)
                .onHover { isHovered = $0 }
        }
    }
}

// MARK: - Neutral Stepper Pill & Neutral Slider

public struct MagpieStepperPill: View {
    @Environment(\.colorScheme) private var colorScheme
    let displayValue: String
    let canDecrement: Bool
    let canIncrement: Bool
    let onDecrement: () -> Void
    let onIncrement: () -> Void
    @State private var hoverMinus = false
    @State private var hoverPlus = false

    public var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        HStack(spacing: 10) {
            Text(displayValue)
                .font(.system(size: 12.5, weight: .regular, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(p.inkMono)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            HStack(spacing: 1) {
                stepButton("minus", enabled: canDecrement, hover: $hoverMinus, palette: p, action: onDecrement)
                Rectangle()
                    .fill(p.cardBorder)
                    .frame(width: 1, height: 13)
                stepButton("plus", enabled: canIncrement, hover: $hoverPlus, palette: p, action: onIncrement)
            }
            .padding(2.5)
            .background(
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .fill(p.segmentedTrack)
            )
        }
    }

    private func stepButton(
        _ symbol: String, enabled: Bool, hover: Binding<Bool>, palette: MagpiePalette,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(enabled ? palette.inkPrimary : palette.inkTertiary)
                .frame(width: 26, height: 24)
                .magpieButtonSurface(hover.wrappedValue && enabled ? palette.segmentedThumb : .clear, radius: 5)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hover.wrappedValue = $0 }
    }
}

public struct MagpieSlider: View {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1.0

    var onEnd: () -> Void = {}
    let title: String
    let unit: String

    public init(_ title: String = "", unit: String = "", value: Binding<Double>, in range: ClosedRange<Double>, step: Double = 1.0, onEnd: @escaping () -> Void = {}) {
        self.onEnd = onEnd
        self.title = title
        self.unit = unit
        self._value = value
        self.range = range
        self.step = step
    }

    public var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        GeometryReader { geo in
            let thumbSize = SliderInput.thumbSize
            let usable = SliderInput.travel(in: geo.size.width)
            let span = max(0.0001, range.upperBound - range.lowerBound)
            let progress = max(0, min(1, (value - range.lowerBound) / span))
            let thumbX = CGFloat(progress) * usable

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(p.segmentedTrack)
                    .frame(height: 5)

                Capsule()
                    .fill(p.inkPrimary.opacity(p.isDark ? 0.80 : 0.78))
                    .frame(width: thumbX + thumbSize * 0.5, height: 5)

                Circle()
                    .fill(Color.white)
                    .frame(width: thumbSize, height: thumbSize)
                    .shadow(color: .black.opacity(p.isDark ? 0.35 : 0.14), radius: 2, x: 0, y: 1)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.black.opacity(0.14), lineWidth: 0.8)
                    )
                    .offset(x: thumbX)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .accessibilityHidden(true)
            .overlay(SliderInput(value: $value, range: range, step: step, title: title, unit: unit, onEnd: onEnd))
        }
        .frame(height: 22)
    }
}

private struct SliderInput: NSViewRepresentable {
    static let thumbSize: CGFloat = 15
    static func travel(in width: CGFloat) -> CGFloat { max(1, width - thumbSize) }

    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let title: String
    let unit: String
    var onEnd: () -> Void

    func makeNSView(context: Context) -> Input {
        let view = Input()
        view.focusRingType = .exterior
        return view
    }

    func updateNSView(_ view: Input, context: Context) {
        view.onEnd = onEnd
        view.minValue = range.lowerBound
        view.maxValue = range.upperBound
        view.doubleValue = value
        view.step = step
        view.unit = unit
        view.isEnabled = context.environment.isEnabled
        view.cell?.setAccessibilityLabel(title)
        view.onChange = { value = $0 }
    }

    // AppKit exposes the cell, not its enclosing NSControl, in the AX tree.
    final class AccessibleCell: NSSliderCell {
        private var input: Input? { controlView as? Input }
        override func accessibilityValueDescription() -> String? { input?.accessibilityValueDescription() }
        override func accessibilityPerformIncrement() -> Bool { input?.accessibilityPerformIncrement() ?? false }
        override func accessibilityPerformDecrement() -> Bool { input?.accessibilityPerformDecrement() ?? false }
    }

    final class Input: NSSlider {
        override var acceptsFirstResponder: Bool { isEnabled }
        override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor && window != nil }

        override class var cellClass: AnyClass? {
            get { AccessibleCell.self }
            set {}
        }

        var step = 1.0
        var unit = ""
        var onChange: ((Double) -> Void)?

        override func draw(_ dirtyRect: NSRect) {}
        override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 1, dy: 2) }
        override func drawFocusRingMask() {
            NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 8, yRadius: 8).fill()
        }
        override func accessibilityValueDescription() -> String? {
            unit.isEmpty ? doubleValue.formatted() : "\(doubleValue.formatted()) \(unit)"
        }

        private func adjust(to requested: Double) {
            guard isEnabled else { return }
            let tick = ((requested - minValue) / step).rounded()
            let next = min(maxValue, max(minValue, minValue + step * tick))
            guard next != doubleValue else { return }
            doubleValue = next
            onChange?(next)
            if let cell { NSAccessibility.post(element: cell, notification: .valueChanged) }
        }

        override func accessibilityPerformIncrement() -> Bool {
            guard isEnabled else { return false }
            adjust(to: doubleValue + step)
            return true
        }

        override func accessibilityPerformDecrement() -> Bool {
            guard isEnabled else { return false }
            adjust(to: doubleValue - step)
            return true
        }

        override func keyDown(with event: NSEvent) {
            switch Int(event.keyCode) {
            case kVK_LeftArrow, kVK_DownArrow: _ = accessibilityPerformDecrement()
            case kVK_RightArrow, kVK_UpArrow: _ = accessibilityPerformIncrement()
            default: super.keyDown(with: event)
            }
        }

        var onEnd: (() -> Void)?
        override func mouseUp(with event: NSEvent) { onEnd?() }

        override func mouseDown(with event: NSEvent) {
            guard isEnabled else { return }
            window?.makeFirstResponder(self)
            mouseDragged(with: event)
        }

        override func mouseDragged(with event: NSEvent) {
            let usable = SliderInput.travel(in: bounds.width)
            let x = convert(event.locationInWindow, from: nil).x
            let progress = max(0, min(usable, x - SliderInput.thumbSize / 2)) / usable
            adjust(to: minValue + progress * (maxValue - minValue))
        }
    }
}
