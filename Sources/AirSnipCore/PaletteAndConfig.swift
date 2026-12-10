import Foundation
import Carbon

public protocol LocalizedOption: CaseIterable, Hashable {
    var title: String { get }
    func title(in language: AppLanguage) -> String
}

public extension LocalizedOption {
    var title: String { title(in: L10n.current) }
}

public enum AppLanguage: String, Codable, LocalizedOption, Sendable {
    case system
    case zhHans = "zh-Hans"
    case en = "en"

    public var isEnglish: Bool {
        switch self {
        case .zhHans:
            return false
        case .en:
            return true
        case .system:
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? "zh-hans"
            return !preferred.hasPrefix("zh")
        }
    }

    public func title(in lang: AppLanguage) -> String {
        switch self {
        case .system:
            return lang.isEnglish ? "System" : "跟随系统"
        case .zhHans:
            return "简体中文"
        case .en:
            return "English"
        }
    }
}

public enum L10n {
    private static let lock = NSLock()
    private static var _current: AppLanguage = .system

    public static var current: AppLanguage {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _current
        }
        set {
            lock.lock()
            _current = newValue
            lock.unlock()
        }
    }

    @inline(__always)
    public static func tr(_ zh: String, _ en: String, in lang: AppLanguage? = nil) -> String {
        let resolved = lang ?? current
        return resolved.isEnglish ? en : zh
    }
}

public enum AnnotationTool: Int, Codable, CaseIterable, Sendable {
    case rect = 0
    case arrow = 1
    case text = 2
    case highlight = 3
    case blur = 4
    case glow = 5
    case number = 6
    case line = 7
    case ellipse = 8
    case freehand = 9

    public static let allOrdered = allCases

    private typealias Metadata = (zh: String, en: String, slot: String, symbol: String, keyCode: Int)
    private static let tools: [AnnotationTool: Metadata] = [
        .rect: ("矩形", "Rectangle", "rect", "rectangle", kVK_ANSI_1),
        .arrow: ("箭头", "Arrow", "arrow", "arrow.up.right", kVK_ANSI_2),
        .text: ("文本", "Text", "text", "textformat", kVK_ANSI_3),
        .highlight: ("荧光笔", "Highlighter", "highlight", "highlighter", kVK_ANSI_4),
        .blur: ("模糊", "Blur", "blur", "aqi.medium", kVK_ANSI_5),
        .glow: ("聚光灯", "Spotlight", "glow", "flashlight.on.fill", kVK_ANSI_6),
        .number: ("序号", "Counter", "number", "1.circle", kVK_ANSI_7),
        .line: ("直线", "Line", "line", "line.diagonal", kVK_ANSI_8),
        .ellipse: ("椭圆", "Ellipse", "ellipse", "circle", kVK_ANSI_9),
        .freehand: ("手绘", "Freehand", "freehand", "scribble", kVK_ANSI_0),
    ]
    private var metadata: Metadata { Self.tools[self]! }

    public var displayName: String { displayName(in: .zhHans) }
    public func displayName(in lang: AppLanguage) -> String {
        L10n.tr(metadata.zh, metadata.en, in: lang)
    }

    public var shortLabel: String { shortLabel(in: .zhHans) }
    public func shortLabel(in lang: AppLanguage) -> String { displayName(in: lang) }

    public var sfSymbolName: String { metadata.symbol }
    public var defaultShortcutDigit: String { KeyCodeLabels.name(for: defaultKeyCode) }
    fileprivate var defaultKeyCode: Int { metadata.keyCode }
    fileprivate var toolbarKey: String { "tool.\(metadata.slot)" }
}

public enum ColorPalette {
    public static let swatchCount = 5

    public static let defaultSwatches: [RGBAColor] = [
        RGBAColor(r: 255, g: 255, b: 255),
        RGBAColor(r: 255, g: 0, b: 0),
        RGBAColor(r: 251, g: 140, b: 0),
        RGBAColor(r: 67, g: 160, b: 71),
        RGBAColor(r: 30, g: 136, b: 229),
    ]

    public static let quickColors: [RGBAColor] = [
        RGBAColor(r: 255, g: 255, b: 255),
        RGBAColor(r: 0, g: 0, b: 0),
        RGBAColor(r: 158, g: 158, b: 158),
        RGBAColor(r: 255, g: 0, b: 0),
        RGBAColor(r: 251, g: 140, b: 0),
        RGBAColor(r: 253, g: 216, b: 53),
        RGBAColor(r: 67, g: 160, b: 71),
        RGBAColor(r: 0, g: 172, b: 193),
        RGBAColor(r: 30, g: 136, b: 229),
        RGBAColor(r: 142, g: 36, b: 170),
        RGBAColor(r: 216, g: 27, b: 96),
        RGBAColor(r: 109, g: 76, b: 65),
    ]

    public static func hsvToRGB(h: Double, s: Double, v: Double) -> RGBAColor {
        var hue = h.truncatingRemainder(dividingBy: 360.0)
        if hue < 0 { hue += 360.0 }
        let sector = hue / 60.0
        let sat = max(0.0, min(1.0, s))
        let val = max(0.0, min(1.0, v))
        let c = val * sat
        let x = c * (1.0 - abs(sector.truncatingRemainder(dividingBy: 2.0) - 1.0))
        let (r1, g1, b1): (Double, Double, Double)
        switch Int(sector) {
        case 0: (r1, g1, b1) = (c, x, 0)
        case 1: (r1, g1, b1) = (x, c, 0)
        case 2: (r1, g1, b1) = (0, c, x)
        case 3: (r1, g1, b1) = (0, x, c)
        case 4: (r1, g1, b1) = (x, 0, c)
        default: (r1, g1, b1) = (c, 0, x)
        }
        let m = val - c
        func byte(_ f: Double) -> UInt8 {
            UInt8(max(0, min(255, Int(((f + m) * 255.0).rounded()))))
        }
        return RGBAColor(r: byte(r1), g: byte(g1), b: byte(b1), a: 255)
    }

    public static func rgbToHSV(_ c: RGBAColor) -> (h: Double, s: Double, v: Double) {
        let r = Double(c.r) / 255.0
        let g = Double(c.g) / 255.0
        let b = Double(c.b) / 255.0
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let d = maxC - minC
        var h: Double
        if d < 1e-6 {
            h = 0
        } else if maxC == r {
            h = 60.0 * (((g - b) / d).truncatingRemainder(dividingBy: 6.0))
        } else if maxC == g {
            h = 60.0 * (((b - r) / d) + 2.0)
        } else {
            h = 60.0 * (((r - g) / d) + 4.0)
        }
        if h < 0 { h += 360.0 }
        let s = maxC < 1e-6 ? 0.0 : (d / maxC)
        return (h, s, maxC)
    }
}

public enum ToolbarGroup: String, LocalizedOption, Sendable {
    case tools
    case colors
    case edit
    case output
    case file

    public var title: String {
        title(in: .zhHans)
    }

    public func title(in lang: AppLanguage) -> String {
        switch self {
        case .tools: return lang.isEnglish ? "Tools" : "工具"
        case .colors: return lang.isEnglish ? "Colors" : "颜色"
        case .edit: return lang.isEnglish ? "Edit" : "编辑"
        case .output: return lang.isEnglish ? "Output" : "输出"
        case .file: return lang.isEnglish ? "File" : "文件"
        }
    }

    public var slots: [ToolbarSlot] {
        switch self {
        case .tools:
            return AnnotationTool.allOrdered.map { .tool($0) }
        case .colors:
            return (0..<ColorPalette.swatchCount).map { .color($0) }
        case .edit:
            return [.fill, .undo, .redo, .textRow]
        case .output:
            return [.pin, .longshot, .ocr]
        case .file:
            return [.copy, .save]
        }
    }
}

public enum ToolbarSlot: Equatable, Hashable, Sendable {
    case tool(AnnotationTool)
    case color(Int)
    case fill
    case undo
    case redo
    case textRow
    case pin
    case longshot
    case ocr
    case cancel
    case copy
    case save

    public static var hideableSlots: [ToolbarSlot] {
        ToolbarGroup.allCases.flatMap { $0.slots }
    }

    @available(*, deprecated, renamed: "hideableSlots")
    public static var allOrdered: [ToolbarSlot] { hideableSlots }

    public static let defaultMainOrder: [ToolbarSlot] = [
        .tool(.rect), .tool(.ellipse), .tool(.line), .tool(.arrow), .tool(.freehand),
        .tool(.blur), .tool(.text), .tool(.number), .tool(.glow),
        .pin, .undo, .ocr, .cancel, .longshot, .save, .copy
    ]

    public var key: String {
        switch self {
        case .tool(let tool): return tool.toolbarKey
        case .color(let idx) where (0..<ColorPalette.swatchCount).contains(idx):
            return "color.\(idx + 1)"
        case .color:
            return "color.unused"
        case .fill: return "edit.fill"
        case .undo: return "edit.undo"
        case .redo: return "edit.redo"
        case .textRow: return "edit.text_row"
        case .pin: return "output.pin"
        case .longshot: return "output.longshot"
        case .ocr: return "output.ocr"
        case .cancel: return "file.cancel"
        case .copy: return "file.copy"
        case .save: return "file.save"
        }
    }

    public var label: String {
        label(in: .zhHans)
    }

    public func label(in lang: AppLanguage) -> String {
        switch self {
        case .tool(let t): return t.shortLabel(in: lang)
        case .color(let idx) where (0..<ColorPalette.swatchCount).contains(idx):
            return lang.isEnglish ? "Color \(idx + 1)" : "颜色\(idx + 1)"
        case .color: return lang.isEnglish ? "Color" : "颜色"
        case .fill: return lang.isEnglish ? "Fill" : "填充"
        case .undo: return lang.isEnglish ? "Undo" : "撤销"
        case .redo: return lang.isEnglish ? "Redo" : "重做"
        case .textRow: return lang.isEnglish ? "Font Bar" : "字体行"
        case .pin: return lang.isEnglish ? "Pin" : "贴图"
        case .longshot: return lang.isEnglish ? "Longshot" : "长截图"
        case .ocr: return "OCR"
        case .cancel: return lang.isEnglish ? "Cancel" : "取消"
        case .copy: return lang.isEnglish ? "Copy" : "复制"
        case .save: return lang.isEnglish ? "Save" : "保存"
        }
    }

    public var group: ToolbarGroup {
        switch self {
        case .tool: return .tools
        case .color: return .colors
        case .fill, .undo, .redo, .textRow: return .edit
        case .pin, .longshot, .ocr: return .output
        case .cancel, .copy, .save: return .file
        }
    }
}

public enum ToolbarGroupState: Equatable, Sendable {
    case all
    case partial
    case none
}

public struct ToolbarConfig: Codable, Equatable, Sendable {
    public var hidden: [String]
    private var order: [String]?

    public init(hidden: [String] = []) {
        self.hidden = hidden
    }

    public var mainOrder: [ToolbarSlot] {
        get {
            let defaults = ToolbarSlot.defaultMainOrder
            guard let order else { return defaults }
            var remaining = Dictionary(uniqueKeysWithValues: defaults.map { ($0.key, $0) })
            let ordered = order.compactMap { remaining.removeValue(forKey: $0) }
            return ordered + defaults.filter { remaining[$0.key] != nil }
        }
        set {
            order = newValue == ToolbarSlot.defaultMainOrder ? nil : newValue.map(\.key)
        }
    }

    public var hasCustomMainOrder: Bool {
        mainOrder != ToolbarSlot.defaultMainOrder
    }

    package mutating func moveVisibleMainButton(_ slot: ToolbarSlot, by steps: Int) {
        let order = mainOrder
        var visible = order.filter(isVisible)
        guard let source = visible.firstIndex(of: slot) else { return }
        let distance = min(max(steps, -source), visible.count - 1 - source)
        guard distance != 0 else { return }

        visible.remove(at: source)
        visible.insert(slot, at: source + distance)
        mainOrder = visible + order.filter { !isVisible($0) }
    }

    public mutating func resetMainOrder() {
        order = nil
    }

    public func isVisible(_ slot: ToolbarSlot) -> Bool {
        slot == .cancel || !hidden.contains(slot.key)
    }

    public mutating func setVisible(_ slot: ToolbarSlot, _ visible: Bool) {
        guard slot != .cancel else { return }
        if visible {
            restoreVisibility(for: [slot.key])
        } else if isVisible(slot) {
            hidden.append(slot.key)
        }
    }

    public func visibleCount(in group: ToolbarGroup) -> Int {
        group.slots.filter { isVisible($0) }.count
    }

    public func groupState(_ group: ToolbarGroup) -> ToolbarGroupState {
        let c = visibleCount(in: group)
        if c == 0 { return .none }
        if c == group.slots.count { return .all }
        return .partial
    }

    public mutating func setGroupVisible(_ group: ToolbarGroup, _ visible: Bool) {
        if visible {
            restoreVisibility(for: Set(group.slots.map(\.key)))
        } else {
            for slot in group.slots {
                setVisible(slot, false)
            }
        }
    }

    public mutating func showAll() {
        restoreVisibility(for: Set(hidden))
    }

    private mutating func restoreVisibility(for keys: Set<String>) {
        let previousOrder = mainOrder
        let previouslyVisible = previousOrder.filter(isVisible)
        hidden.removeAll { keys.contains($0) }
        guard previousOrder != ToolbarSlot.defaultMainOrder else { return }

        let restored = previousOrder.filter { isVisible($0) && !previouslyVisible.contains($0) }
        guard !restored.isEmpty else { return }
        let newOrder = previouslyVisible + restored + previousOrder.filter { !isVisible($0) }
        if newOrder != previousOrder { mainOrder = newOrder }
    }

    public var isEntireToolbarHidden: Bool {
        ToolbarSlot.hideableSlots.allSatisfy { !isVisible($0) }
    }

    public func settleTool(_ preferred: AnnotationTool) -> AnnotationTool {
        if isVisible(.tool(preferred)) { return preferred }
        return AnnotationTool.allOrdered.first(where: { isVisible(.tool($0)) }) ?? preferred
    }

    public func settleColorIndex(_ preferred: Int) -> Int {
        if isVisible(.color(preferred)) { return preferred }
        return (0..<ColorPalette.swatchCount).first(where: { isVisible(.color($0)) }) ?? preferred
    }
}

@available(*, deprecated, renamed: "ToolbarConfig")
public typealias ToolbarVisibilityConfig = ToolbarConfig

public enum MouseExtraButton: Int, Codable, Equatable, Hashable, Sendable {
    case middle = 2
    case side1 = 3
    case side2 = 4

    public var displayName: String {
        displayName(in: L10n.current)
    }

    public func displayName(in lang: AppLanguage) -> String {
        switch self {
        case .middle: return lang.isEnglish ? "Middle Click" : "鼠标中键"
        case .side1: return lang.isEnglish ? "Mouse Button 4" : "鼠标侧键 1"
        case .side2: return lang.isEnglish ? "Mouse Button 5" : "鼠标侧键 2"
        }
    }
}

public struct HotkeyModifiers: OptionSet, Codable, Equatable, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let command = HotkeyModifiers(rawValue: 1 << 0)
    public static let control = HotkeyModifiers(rawValue: 1 << 1)
    public static let option  = HotkeyModifiers(rawValue: 1 << 2)
    public static let shift   = HotkeyModifiers(rawValue: 1 << 3)

    public var isEmptyModifiers: Bool { rawValue == 0 }

    public var carbonFlags: UInt32 {
        var flags: UInt32 = 0
        if contains(.command) { flags |= UInt32(cmdKey) }
        if contains(.control) { flags |= UInt32(controlKey) }
        if contains(.option)  { flags |= UInt32(optionKey) }
        if contains(.shift)   { flags |= UInt32(shiftKey) }
        return flags
    }

    public var displayPrefix: String {
        var s = ""
        if contains(.control) { s += "⌃" }
        if contains(.option)  { s += "⌥" }
        if contains(.shift)   { s += "⇧" }
        if contains(.command) { s += "⌘" }
        return s
    }
}

public struct HotkeyBinding: Codable, Equatable, Hashable, Sendable {
    public var keyCode: Int? // Carbon virtual key code, nil if unbound or mouse button
    public var modifiers: HotkeyModifiers
    public var mouseButton: MouseExtraButton?

    public init(keyCode: Int? = nil, modifiers: HotkeyModifiers = [], mouseButton: MouseExtraButton? = nil) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.mouseButton = mouseButton
    }

    public static let unbound = HotkeyBinding(keyCode: nil, modifiers: [], mouseButton: nil)

    public var isUnbound: Bool {
        keyCode == nil && mouseButton == nil
    }

    public var hasNoModifierWarning: Bool {
        guard let kc = keyCode, mouseButton == nil else { return false }
        let _ = kc
        return modifiers.isEmptyModifiers
    }

    public var displayString: String {
        displayString(in: L10n.current)
    }

    public func displayString(in lang: AppLanguage) -> String {
        if let mb = mouseButton {
            return mb.displayName(in: lang)
        }
        guard let kc = keyCode else {
            return lang.isEnglish ? "Not Set" : "未设置"
        }
        return modifiers.displayPrefix + KeyCodeLabels.name(for: kc)
    }
}

public enum KeyCodeLabels {
    private static let names: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3",
        kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9",
        kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C",
        kVK_ANSI_D: "D", kVK_ANSI_E: "E", kVK_ANSI_F: "F",
        kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I",
        kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
        kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O",
        kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R",
        kVK_ANSI_S: "S", kVK_ANSI_T: "T", kVK_ANSI_U: "U",
        kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
        kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2",
        kVK_ANSI_3: "3", kVK_ANSI_4: "4", kVK_ANSI_5: "5",
        kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8",
        kVK_ANSI_9: "9",
        kVK_Space: "Space", kVK_Return: "Enter", kVK_Escape: "Esc",
        kVK_Tab: "Tab", kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=",
        kVK_ANSI_Grave: "`",
    ]

    public static func name(for keyCode: Int) -> String {
        names[keyCode] ?? "Key(\(keyCode))"
    }
}

private extension KeyedDecodingContainer {
    func decode<T: Decodable>(_ value: inout T, forKey key: Key) throws {
        if let decoded = try decodeIfPresent(T.self, forKey: key) { value = decoded }
    }
}

public struct HotkeyConfig: Codable, Equatable, Sendable {
    public var screenshot: HotkeyBinding = HotkeyBinding(keyCode: kVK_ANSI_A, modifiers: [.control])
    public var windowCapture: HotkeyBinding = HotkeyBinding(keyCode: kVK_ANSI_S, modifiers: [.control])
    public var longshotCapture: HotkeyBinding = HotkeyBinding(keyCode: kVK_ANSI_D, modifiers: [.control])
    public var ocrCapture: HotkeyBinding = HotkeyBinding(keyCode: kVK_ANSI_F, modifiers: [.control])
    public var translateSelection: HotkeyBinding = HotkeyBinding(keyCode: kVK_ANSI_D, modifiers: [.option])
    public var translateCapture: HotkeyBinding = HotkeyBinding(keyCode: kVK_ANSI_S, modifiers: [.option])
    public var pin: HotkeyBinding = HotkeyBinding(keyCode: kVK_F3, modifiers: [])
    public var togglePinsVisibility: HotkeyBinding = .unbound
    public var pinBorderToggle: HotkeyBinding = HotkeyBinding(keyCode: kVK_F3, modifiers: [.control])
    public var recapture: HotkeyBinding = HotkeyBinding(keyCode: kVK_F1, modifiers: [.shift])
    public var longshot: HotkeyBinding = HotkeyBinding(keyCode: kVK_ANSI_S, modifiers: [])
    public var ocr: HotkeyBinding = HotkeyBinding(keyCode: kVK_ANSI_T, modifiers: [])

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case screenshot, windowCapture, longshotCapture, ocrCapture, translateSelection, translateCapture
        case pin, togglePinsVisibility, pinBorderToggle, recapture, longshot, ocr
    }

    public static func pinVisibilityTitle(in language: AppLanguage) -> String {
        let title = HotkeyDescriptor.pinVisibility.settingsTitle
        return L10n.tr(title.zh, title.en, in: language)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try c.decode(&screenshot, forKey: .screenshot)
        try c.decode(&ocrCapture, forKey: .ocrCapture)
        try c.decode(&pin, forKey: .pin)
        try c.decode(&pinBorderToggle, forKey: .pinBorderToggle)
        try c.decode(&togglePinsVisibility, forKey: .togglePinsVisibility)

        func ifFree(_ proposed: HotkeyBinding, among reserved: [HotkeyBinding]) -> HotkeyBinding {
            reserved.contains(proposed) ? .unbound : proposed
        }

        // Use the original global slots when filling missing shortcuts in old files.
        var reserved = [screenshot, ocrCapture, pin, pinBorderToggle]
        longshotCapture = try c.decodeIfPresent(HotkeyBinding.self, forKey: .longshotCapture)
            ?? ifFree(longshotCapture, among: reserved)
        reserved.append(longshotCapture)
        windowCapture = try c.decodeIfPresent(HotkeyBinding.self, forKey: .windowCapture)
            ?? ifFree(windowCapture, among: reserved)
        reserved.append(windowCapture)
        let decodedCapture = try c.decodeIfPresent(HotkeyBinding.self, forKey: .translateCapture)
        translateSelection = try c.decodeIfPresent(HotkeyBinding.self, forKey: .translateSelection)
            ?? ifFree(translateSelection, among: reserved + [decodedCapture ?? .unbound])
        translateCapture = decodedCapture ?? ifFree(translateCapture, among: reserved + [translateSelection])
        try c.decode(&recapture, forKey: .recapture)
        try c.decode(&longshot, forKey: .longshot)
        try c.decode(&ocr, forKey: .ocr)
    }
}

// The private table only uses non-capturing key paths to stored properties.
package struct HotkeyDescriptor: @unchecked Sendable {
    package enum Scope: Sendable { case global, overlay }

    package let slotID: String
    package let scope: Scope
    package let keyPath: WritableKeyPath<HotkeyConfig, HotkeyBinding>
    package let conflictTitle: (zh: String, en: String)
    package let settingsTitle: (zh: String, en: String)
    private let legacyKeyCode: Int?

    private init(
        _ slotID: String, _ scope: Scope, _ keyPath: WritableKeyPath<HotkeyConfig, HotkeyBinding>,
        _ settingsTitle: (zh: String, en: String), conflictTitle: (zh: String, en: String)? = nil,
        legacyKeyCode: Int? = nil
    ) {
        self.slotID = slotID
        self.scope = scope
        self.keyPath = keyPath
        self.settingsTitle = settingsTitle
        self.conflictTitle = conflictTitle ?? settingsTitle
        self.legacyKeyCode = legacyKeyCode
    }

    fileprivate static let pinVisibility = Self(
        "global.togglePinsVisibility", .global, \.togglePinsVisibility, ("隐藏/显示全部贴图", "Hide / Show All Pins")
    )

    package static let all: [Self] = [
        .init("global.screenshot", .global, \.screenshot, ("开始截图", "Capture Area"),
              conflictTitle: ("截图", "Capture Area"), legacyKeyCode: kVK_F1),
        .init("global.windowCapture", .global, \.windowCapture, ("独立窗体截图", "Capture Window"),
              conflictTitle: ("窗体截图", "Capture Window"), legacyKeyCode: kVK_F5),
        .init("global.longshotCapture", .global, \.longshotCapture, ("页面长截图", "Scrolling Capture"),
              legacyKeyCode: kVK_F4),
        .init("global.ocrCapture", .global, \.ocrCapture, ("截图识字", "Capture & OCR"), legacyKeyCode: kVK_F2),
        .init("global.translateSelection", .global, \.translateSelection, ("划词翻译", "Translate Selection")),
        .init("global.translateCapture", .global, \.translateCapture, ("截图翻译", "Capture & Translate")),
        .init("global.pin", .global, \.pin, ("贴图或恢复", "Pin or Restore")),
        pinVisibility,
        .init("global.pinBorder", .global, \.pinBorderToggle, ("切换贴图边框", "Toggle Pin Borders"),
              conflictTitle: ("贴图边框", "Pin Border")),
        .init("ov.recapture", .overlay, \.recapture, ("重新抓屏", "Recapture Screen"), conflictTitle: ("重新抓屏", "Recapture")),
        .init("ov.longshot", .overlay, \.longshot, ("进入长截图", "Enter Longshot"), conflictTitle: ("长截图", "Longshot")),
        .init("ov.ocr", .overlay, \.ocr, ("选区 OCR 识字", "Selection OCR"), conflictTitle: ("OCR", "OCR")),
    ]

    fileprivate static let globals = all.filter { $0.scope == .global }
    fileprivate static let overlay = all.filter { $0.scope == .overlay }

    fileprivate static func migrateV2(_ hotkeys: inout HotkeyConfig) {
        let defaults = HotkeyConfig()
        // Pin visibility was not part of the V2 migration's reservation check.
        let originalSlots = globals.filter { $0.keyPath != pinVisibility.keyPath }
        for slot in originalSlots {
            let key = slot.keyPath
            guard let legacyKeyCode = slot.legacyKeyCode,
                  hotkeys[keyPath: key] == HotkeyBinding(keyCode: legacyKeyCode) else { continue }
            let target = defaults[keyPath: key]
            if !originalSlots.contains(where: { $0.keyPath != key && hotkeys[keyPath: $0.keyPath] == target }) {
                hotkeys[keyPath: key] = target
            }
        }
    }
}

public enum LongshotScrollSpeed: String, Codable, LocalizedOption, Sendable {
    case slow = "slow"
    case normal = "normal"
    case fast = "fast"

    public func title(in lang: AppLanguage) -> String {
        switch self {
        case .slow: return lang.isEnglish ? "Slow" : "慢"
        case .normal: return lang.isEnglish ? "Standard" : "标准"
        case .fast: return lang.isEnglish ? "Fast" : "快"
        }
    }

    public var viewportStepFraction: Double {
        switch self {
        case .slow: return 0.62
        case .normal: return 0.78
        case .fast: return 0.85
        }
    }

    public var settleMilliseconds: UInt64 {
        switch self {
        case .slow: return 135
        case .normal: return 95
        case .fast: return 75
        }
    }

    public var next: LongshotScrollSpeed {
        switch self {
        case .slow: return .normal
        case .normal: return .fast
        case .fast: return .slow
        }
    }
}

public struct ToolKeysConfig: Codable, Equatable, Sendable {
    private static let defaultKeys = Dictionary(uniqueKeysWithValues: AnnotationTool.allOrdered.map {
        ($0.rawValue, HotkeyBinding(keyCode: $0.defaultKeyCode))
    })

    public var keys: [Int: HotkeyBinding]

    public init() { keys = Self.defaultKeys }

    public func binding(for tool: AnnotationTool) -> HotkeyBinding {
        keys[tool.rawValue] ?? .unbound
    }

    public mutating func setBinding(_ binding: HotkeyBinding, for tool: AnnotationTool) {
        keys[tool.rawValue] = binding
    }
}

public enum ThemeSetting: String, Codable, LocalizedOption, Sendable {
    case follow
    case light
    case dark

    public func title(in lang: AppLanguage) -> String {
        switch self {
        case .follow: return lang.isEnglish ? "System" : "跟随系统"
        case .light: return lang.isEnglish ? "Light" : "浅色"
        case .dark: return lang.isEnglish ? "Dark" : "深色"
        }
    }
}

public enum PinPosition: String, Codable, LocalizedOption, Sendable {
    case original
    case center

    public func title(in lang: AppLanguage) -> String {
        switch self {
        case .original: return lang.isEnglish ? "Original" : "原位置"
        case .center: return lang.isEnglish ? "Center" : "屏幕居中"
        }
    }
}

public enum NameStyle: String, Codable, LocalizedOption, Sendable {
    case datetime
    case timestamp
    case date

    public func title(in lang: AppLanguage) -> String {
        switch self {
        case .datetime: return lang.isEnglish ? "Date & Time" : "日期时间"
        case .timestamp: return lang.isEnglish ? "Timestamp" : "时间戳"
        case .date: return lang.isEnglish ? "Date Only" : "仅日期"
        }
    }

    public func formatBaseName(date: Date = Date()) -> String {
        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let y = comps.year ?? 2026
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        let hh = comps.hour ?? 0
        let mm = comps.minute ?? 0
        let ss = comps.second ?? 0
        switch self {
        case .datetime:
            return String(format: "isnip-%04d%02d%02d-%02d%02d%02d", y, m, d, hh, mm, ss)
        case .timestamp:
            return "\(Int64(date.timeIntervalSince1970 * 1000.0))"
        case .date:
            return String(format: "isnip-%04d%02d%02d", y, m, d)
        }
    }
}

public enum PngCompressionQualityPreset: String, Codable, LocalizedOption, Sendable {
    case visuallyLossless = "default"
    case balanced = "65-90"
    case compact = "45-75"

    public func title(in lang: AppLanguage) -> String {
        switch self {
        case .visuallyLossless: return lang.isEnglish ? "Lossless" : "视觉无损"
        case .balanced: return lang.isEnglish ? "Balanced" : "均衡"
        case .compact: return lang.isEnglish ? "Compact" : "高压缩"
        }
    }

    public var shortTitle: String {
        title
    }

    public var qualityArgument: String? {
        switch self {
        case .visuallyLossless: return nil
        case .balanced: return "65-90"
        case .compact: return "45-75"
        }
    }
}

public enum UiScaleSetting: String, Codable, LocalizedOption, Sendable {
    case auto = "auto"
    case p100 = "100"
    case p125 = "125"
    case p150 = "150"

    public func title(in lang: AppLanguage) -> String {
        switch self {
        case .auto: return lang.isEnglish ? "Auto" : "自动"
        case .p100: return "100%"
        case .p125: return "125%"
        case .p150: return "150%"
        }
    }

    public var factor: Double {
        switch self {
        case .auto, .p100: return 1.0
        case .p125: return 1.25
        case .p150: return 1.5
        }
    }
}

public struct OcrConfig: Codable, Equatable, Sendable {
    public var autoCopy: Bool = false
    public var closeAfterCopy: Bool = true
    public var language: String = "auto" // "auto", "zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"
    public var mergeLineBreaks: Bool = false
    public var detectBarcodes: Bool = true

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case autoCopy, closeAfterCopy, language, mergeLineBreaks, detectBarcodes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try c.decode(&autoCopy, forKey: .autoCopy)
        try c.decode(&closeAfterCopy, forKey: .closeAfterCopy)
        try c.decode(&language, forKey: .language)
        try c.decode(&mergeLineBreaks, forKey: .mergeLineBreaks)
        try c.decode(&detectBarcodes, forKey: .detectBarcodes)
    }

    private static let languages: [(tag: String, zh: String, en: String, compact: (zh: String, en: String)?)] = [
        ("auto", "自动", "Auto", nil),
        ("zh-Hans", "简体中文", "Simplified Chinese", ("简中", "ZH-Hans")),
        ("zh-Hant", "繁体中文", "Traditional Chinese", ("繁中", "ZH-Hant")),
        ("en-US", "English", "English", nil),
        ("ja-JP", "日本語", "日本語", nil),
        ("ko-KR", "한국어", "한국어", nil),
    ]

    public static let supportedOptions: [(tag: String, label: String)] = languages.map { ($0.tag, $0.zh) }
    private static let supportedEnglish: [(tag: String, label: String)] = languages.map { ($0.tag, $0.en) }

    public static func supportedOptions(in lang: AppLanguage) -> [(tag: String, label: String)] {
        lang.isEnglish ? supportedEnglish : supportedOptions
    }

    public static let compactOptions: [(tag: String, shortLabel: String)] = languages.map { ($0.tag, $0.compact?.zh ?? $0.zh) }
    private static let compactEnglish: [(tag: String, shortLabel: String)] = languages.map { ($0.tag, $0.compact?.en ?? $0.en) }

    public static func compactOptions(in lang: AppLanguage) -> [(tag: String, shortLabel: String)] {
        lang.isEnglish ? compactEnglish : compactOptions
    }
}

public struct TranslationConfig: Codable, Equatable, Sendable {
    public var targetLanguage: String
    public var showSelectionButton: Bool

    public static let languageOptions: [(tag: String, label: String)] = [
        ("zh-Hans", "简体中文"), ("en", "English"), ("ja", "日本語"),
        ("ko", "한국어"), ("fr", "Français"), ("de", "Deutsch"), ("es", "Español"),
    ]

    public init(targetLanguage: String = "zh-Hans", showSelectionButton: Bool = false) {
        self.targetLanguage = Self.languageOptions.contains { $0.tag == targetLanguage } ? targetLanguage : "zh-Hans"
        self.showSelectionButton = showSelectionButton
    }

    private enum CodingKeys: String, CodingKey { case targetLanguage, showSelectionButton }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            targetLanguage: try c.decodeIfPresent(String.self, forKey: .targetLanguage) ?? "zh-Hans",
            showSelectionButton: try c.decodeIfPresent(Bool.self, forKey: .showSelectionButton) ?? false
        )
    }
}

public struct AirSnipConfig: Codable, Equatable, Sendable {
    public static let defaultPinHistoryLimit = 20
    public static let pinHistoryLimitRange = 0...50
    public static let defaultPinHistoryDirectoryName = "iSnip Pin History"

    public var autoStart: Bool = false
    public var language: AppLanguage = .system
    public var theme: ThemeSetting = .follow
    public var hotkeys: HotkeyConfig = HotkeyConfig()
    public var hotkeyDefaultsMigratedV2: Bool = true
    public var toolKeys: ToolKeysConfig = ToolKeysConfig()
    public var pinPosition: PinPosition = .original
    public var pinBorder: Bool = true
    public var pinMaxCount: Int = 20
    public var pinHistoryLimit: Int = Self.defaultPinHistoryLimit {
        didSet { pinHistoryLimit = Self.clampedPinHistoryLimit(pinHistoryLimit) }
    }
    public var pinHistoryDirectory: String? = nil
    public var pinAnnotationCoversDesktop: Bool = true
    public var uiScale: UiScaleSetting = .auto
    public var swatchColors: [RGBAColor] = ColorPalette.defaultSwatches
    public var activeColorIndex: Int = 1
    public var lastTool: AnnotationTool = .rect
    public var defaultLineWidth: Double = 2.0
    public var defaultFillEnabled: Bool = false
    public var defaultBlurRadius: Double = 16.0
    public var defaultFontSize: Double = 24.0
    public var defaultFontFamily: String = "PingFang SC"
    public var defaultFontBold: Bool = false
    public var defaultFontItalic: Bool = false
    public var defaultNumberFontSize: Double = 20.0
    public var styleDefaultsMigratedV2: Bool = true
    public var windowSnap: Bool = true
    public var windowCaptureShadow: Bool = true
    public var confirmCancel: Bool = true
    public var showCompletionToast: Bool = true
    public var toolbar: ToolbarConfig = ToolbarConfig()
    public var nameStyle: NameStyle = .datetime
    public var lastSaveFormat: ExportImageFormat = .png
    public var lastSaveDirectory: String? = nil
    public var askBeforeSave: Bool = false
    public var smartPngCompression: Bool = true
    public var pngCompressionQuality: PngCompressionQualityPreset = .visuallyLossless
    public var compressClipboardPng: Bool = true
    public var longshotMaxHeight: Int = 30000
    public var longshotAutoScroll: Bool = true
    public var longshotScrollSpeed: LongshotScrollSpeed = .normal
    public var autoCheckUpdate: Bool = true
    public var skippedVersion: String? = nil
    public var ocr: OcrConfig = OcrConfig()
    public var translation: TranslationConfig = TranslationConfig()

    public init(language: AppLanguage = .system) {
        self.language = language
    }

    private enum CodingKeys: String, CodingKey {
        case autoStart, language, theme, hotkeys, hotkeyDefaultsMigratedV2, toolKeys, uiScale
        case pinPosition, pinBorder, pinMaxCount, pinHistoryLimit, pinHistoryDirectory, pinAnnotationCoversDesktop
        case swatchColors, activeColorIndex, lastTool, defaultLineWidth, defaultFillEnabled
        case defaultBlurRadius, defaultFontSize, defaultFontFamily, defaultFontBold, defaultFontItalic, defaultNumberFontSize
        case styleDefaultsMigratedV2
        case windowSnap, windowCaptureShadow, confirmCancel, showCompletionToast
        case toolbar, nameStyle, lastSaveFormat, lastSaveDirectory, askBeforeSave
        case smartPngCompression, pngCompressionQuality, compressClipboardPng
        case longshotMaxHeight, longshotAutoScroll, longshotScrollSpeed
        case autoCheckUpdate, skippedVersion, ocr, translation
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case pinHistoryParentDirectory
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try c.decode(&autoStart, forKey: .autoStart)
        try c.decode(&language, forKey: .language)
        try c.decode(&theme, forKey: .theme)
        try c.decode(&hotkeys, forKey: .hotkeys)
        if try c.decodeIfPresent(Bool.self, forKey: .hotkeyDefaultsMigratedV2) != true {
            HotkeyDescriptor.migrateV2(&hotkeys)
        }
        try c.decode(&toolKeys, forKey: .toolKeys)
        try c.decode(&pinPosition, forKey: .pinPosition)
        try c.decode(&pinBorder, forKey: .pinBorder)
        try c.decode(&pinMaxCount, forKey: .pinMaxCount)
        try c.decode(&pinHistoryLimit, forKey: .pinHistoryLimit)
        pinHistoryLimit = Self.clampedPinHistoryLimit(pinHistoryLimit)
        if c.contains(.pinHistoryDirectory) {
            self.pinHistoryDirectory = try c.decodeIfPresent(String.self, forKey: .pinHistoryDirectory)
        } else {
            let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
            self.pinHistoryDirectory = try legacy.decodeIfPresent(String.self, forKey: .pinHistoryParentDirectory).flatMap { parent in
                guard !parent.isEmpty else { return nil }
                let path = (parent as NSString).expandingTildeInPath
                return URL(fileURLWithPath: path, isDirectory: true)
                    .appendingPathComponent(Self.defaultPinHistoryDirectoryName, isDirectory: true).path
            }
        }
        try c.decode(&pinAnnotationCoversDesktop, forKey: .pinAnnotationCoversDesktop)
        try c.decode(&uiScale, forKey: .uiScale)
        let alreadyMigratedV2 = try c.decodeIfPresent(Bool.self, forKey: .styleDefaultsMigratedV2) == true
        try c.decode(&swatchColors, forKey: .swatchColors)
        if swatchColors.count != ColorPalette.swatchCount {
            swatchColors = ColorPalette.defaultSwatches
        } else if !alreadyMigratedV2 && swatchColors[1] == RGBAColor(r: 229, g: 57, b: 53) {
            swatchColors[1] = RGBAColor(r: 255, g: 0, b: 0)
        }
        try c.decode(&activeColorIndex, forKey: .activeColorIndex)
        activeColorIndex = max(0, min(ColorPalette.swatchCount - 1, activeColorIndex))
        try c.decode(&lastTool, forKey: .lastTool)
        let decodedLineWidth = try c.decodeIfPresent(Double.self, forKey: .defaultLineWidth)
        if let decodedLineWidth, alreadyMigratedV2 || decodedLineWidth != 4.0 {
            defaultLineWidth = decodedLineWidth
        }
        try c.decode(&defaultFillEnabled, forKey: .defaultFillEnabled)
        try c.decode(&defaultBlurRadius, forKey: .defaultBlurRadius)
        try c.decode(&defaultFontSize, forKey: .defaultFontSize)
        try c.decode(&defaultFontFamily, forKey: .defaultFontFamily)
        try c.decode(&defaultFontBold, forKey: .defaultFontBold)
        try c.decode(&defaultFontItalic, forKey: .defaultFontItalic)
        try c.decode(&defaultNumberFontSize, forKey: .defaultNumberFontSize)
        try c.decode(&windowSnap, forKey: .windowSnap)
        try c.decode(&windowCaptureShadow, forKey: .windowCaptureShadow)
        try c.decode(&confirmCancel, forKey: .confirmCancel)
        try c.decode(&showCompletionToast, forKey: .showCompletionToast)
        try c.decode(&toolbar, forKey: .toolbar)
        try c.decode(&nameStyle, forKey: .nameStyle)
        try c.decode(&lastSaveFormat, forKey: .lastSaveFormat)
        lastSaveDirectory = try c.decodeIfPresent(String.self, forKey: .lastSaveDirectory)
        try c.decode(&askBeforeSave, forKey: .askBeforeSave)
        try c.decode(&smartPngCompression, forKey: .smartPngCompression)
        try c.decode(&pngCompressionQuality, forKey: .pngCompressionQuality)
        try c.decode(&compressClipboardPng, forKey: .compressClipboardPng)
        try c.decode(&longshotMaxHeight, forKey: .longshotMaxHeight)
        longshotMaxHeight = max(2000, min(100000, longshotMaxHeight))
        try c.decode(&longshotAutoScroll, forKey: .longshotAutoScroll)
        try c.decode(&longshotScrollSpeed, forKey: .longshotScrollSpeed)
        try c.decode(&autoCheckUpdate, forKey: .autoCheckUpdate)
        skippedVersion = try c.decodeIfPresent(String.self, forKey: .skippedVersion)
        try c.decode(&ocr, forKey: .ocr)
        try c.decode(&translation, forKey: .translation)
    }

    package static func clampedPinHistoryLimit(_ limit: Int) -> Int {
        max(pinHistoryLimitRange.lowerBound, min(pinHistoryLimitRange.upperBound, limit))
    }

    public static func defaultConfigFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("iSnip", isDirectory: true).appendingPathComponent("config.json")
    }

    public static func legacyConfigFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("AirSnip", isDirectory: true).appendingPathComponent("config.json")
    }

    public static func load(from url: URL = defaultConfigFileURL()) -> AirSnipConfig {
        let fm = FileManager.default
        if url == defaultConfigFileURL(), !fm.fileExists(atPath: url.path) {
            let legacy = legacyConfigFileURL()
            if fm.fileExists(atPath: legacy.path) {
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.copyItem(at: legacy, to: url)
            }
        }
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(AirSnipConfig.self, from: data) else {
            return AirSnipConfig()
        }
        var sanitized = decoded
        if sanitized.swatchColors.count != ColorPalette.swatchCount {
            sanitized.swatchColors = ColorPalette.defaultSwatches
        }
        sanitized.activeColorIndex = max(0, min(ColorPalette.swatchCount - 1, sanitized.activeColorIndex))
        sanitized.pinMaxCount = max(1, min(50, sanitized.pinMaxCount))
        sanitized.longshotMaxHeight = max(2000, min(100000, sanitized.longshotMaxHeight))
        if let rawObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           ((rawObj["styleDefaultsMigratedV2"] as? Bool) != true || (rawObj["hotkeyDefaultsMigratedV2"] as? Bool) != true) {
            try? sanitized.save(to: url)
        }
        L10n.current = sanitized.language
        return sanitized
    }

    public func save(to url: URL = Self.defaultConfigFileURL()) throws {
        L10n.current = self.language
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }

    /// Detects duplicate bindings within global scope or within overlay scope.
    public func hotkeyConflicts(in lang: AppLanguage? = nil) -> [String] {
        let language = lang ?? self.language
        func entries(_ slots: [HotkeyDescriptor]) -> [(String, HotkeyBinding)] {
            slots.map { slot in
                (L10n.tr(slot.conflictTitle.zh, slot.conflictTitle.en, in: language), hotkeys[keyPath: slot.keyPath])
            }
        }
        func conflicts(in entries: [(title: String, binding: HotkeyBinding)]) -> [String] {
            var messages: [String] = []
            for (index, entry) in entries.enumerated() where !entry.binding.isUnbound {
                for other in entries.dropFirst(index + 1) where entry.binding == other.binding {
                    let key = entry.binding.displayString(in: language)
                    messages.append(L10n.tr(
                        "\(entry.title) 与 \(other.title) 冲突（\(key)）",
                        "\(entry.title) conflicts with \(other.title) (\(key))", in: language
                    ))
                }
            }
            return messages
        }

        let tools = AnnotationTool.allOrdered.map { ($0.shortLabel(in: language), toolKeys.binding(for: $0)) }
        return conflicts(in: entries(HotkeyDescriptor.globals))
            + conflicts(in: entries(HotkeyDescriptor.overlay) + tools)
    }
}

public enum ReleaseAssetSelector {
    public static var currentArchTag: String {
        #if arch(x86_64)
        return "amd64"
        #else
        return "arm64"
        #endif
    }

    public static func selectDownloadURL(
        assets: [(name: String, url: String)],
        arch: String = currentArchTag
    ) -> URL? {
        let wantsIntel = ["amd64", "x86_64"].contains(arch.lowercased())
        let dmgs = assets.map { (name: $0.name.lowercased(), url: $0.url) }
            .filter { $0.name.hasSuffix(".dmg") }
        let isIntel: (String) -> Bool = { name in
            ["amd64", "x86_64", "x64", "intel"].contains(where: name.contains)
        }
        let isPreferred: (String) -> Bool = wantsIntel ? isIntel : { name in
            name.contains("arm64") || name.contains("aarch64")
        }
        func firstURL(matching predicate: (String) -> Bool) -> URL? {
            dmgs.first { predicate($0.name) }.flatMap { URL(string: $0.url) }
        }

        return firstURL(matching: isPreferred)
            ?? firstURL { $0.contains("universal") }
            ?? (wantsIntel ? nil : firstURL { !isIntel($0) })
    }
}
