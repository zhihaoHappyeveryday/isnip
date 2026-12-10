import AppKit
import Carbon
import ServiceManagement
import SwiftUI
import AirSnipCore

@MainActor
final class ShortcutRecorder: ObservableObject {
    typealias EventHandler = (NSEvent) -> NSEvent?
    @Published private(set) var slot: String?
    private var generation: UUID?
    private var monitor: Any?
    private let install: (@escaping EventHandler) -> Any?
    private let remove: (Any) -> Void

    init(install: @escaping (@escaping EventHandler) -> Any? = {
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .otherMouseDown], handler: $0)
    }, remove: @escaping (Any) -> Void = NSEvent.removeMonitor) {
        self.install = install
        self.remove = remove
    }

    func start(_ slot: String, onUpdate: @escaping (HotkeyBinding) -> Void) {
        stop()
        let id = UUID()
        generation = id
        self.slot = slot
        monitor = install { [weak self] event in
            guard let self, self.slot == slot, generation == id else { return event }
            let binding: HotkeyBinding
            if event.type == .otherMouseDown, let button = MouseExtraButton(rawValue: event.buttonNumber) {
                binding = HotkeyBinding(keyCode: nil, modifiers: [], mouseButton: button)
            } else if event.type == .keyDown {
                if Int(event.keyCode) == kVK_Escape { stop(); return nil }
                let modifiers = HotkeyModifiers.fromNSEventFlags(event.modifierFlags.intersection(.deviceIndependentFlagsMask))
                binding = HotkeyBinding(keyCode: Int(event.keyCode), modifiers: modifiers, mouseButton: nil)
            } else {
                return event
            }
            stop()
            onUpdate(binding)
            return nil
        }
        if monitor == nil { stop() }
    }

    func stop() {
        guard generation != nil else { return }
        generation = nil
        if let monitor { remove(monitor) }
        monitor = nil
        slot = nil
    }
}

final class SettingsWindow: NSWindow {
    var recorder = ShortcutRecorder()
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let previous = firstResponder
        let accepted = super.makeFirstResponder(responder)
        if accepted, previous !== firstResponder { recorder.stop() }
        return accepted
    }
    override func resignKey() {
        recorder.stop()
        super.resignKey()
    }
    override func orderOut(_ sender: Any?) {
        recorder.stop()
        super.orderOut(sender)
    }
    override func close() {
        recorder.stop()
        super.close()
    }
}

@MainActor
public final class SettingsWindowController {
    private var window: NSWindow?
    private let appController: AirSnipAppController

    public init(appController: AirSnipAppController) {
        self.appController = appController
    }

    public func show() {
        NSApp.activate(ignoringOtherApps: true)
        if let win = window {
            applyTheme(appController.config.theme, to: win)
            win.orderFrontRegardless()
            win.makeKeyAndOrderFront(nil)
            return
        }

        let win = SettingsWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "iSnip"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.minSize = NSSize(width: 760, height: 500)

        let toolbar = NSToolbar(identifier: "io.zzusec.airsnip.settings.toolbar")
        toolbar.showsBaselineSeparator = false
        win.toolbar = toolbar
        win.toolbarStyle = .unified

        win.center()
        win.isReleasedWhenClosed = false
        applyTheme(appController.config.theme, to: win)
        let root = SettingsRootView(app: appController, recorder: win.recorder)
        win.contentView = NSHostingView(rootView: root)
        self.window = win
        win.orderFrontRegardless()
        win.makeKeyAndOrderFront(nil)
    }

    public func hide() {
        window?.orderOut(nil)
    }

    public func refreshTheme() {
        if let win = window {
            applyTheme(appController.config.theme, to: win)
        }
    }

    private func applyTheme(_ theme: ThemeSetting, to win: NSWindow) {
        switch theme {
        case .follow:
            win.appearance = nil
            win.backgroundColor = .windowBackgroundColor
        case .light:
            win.appearance = NSAppearance(named: .aqua)
            win.backgroundColor = NSColor(srgbRed: 0.969, green: 0.969, blue: 0.973, alpha: 1.0)
        case .dark:
            win.appearance = NSAppearance(named: .darkAqua)
            win.backgroundColor = NSColor(srgbRed: 0.075, green: 0.075, blue: 0.086, alpha: 1.0)
        }
    }
}

public enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case captureAndPin
    case toolbar
    case hotkeys
    case editor
    case ocr
    case about

    public var id: String { rawValue }

    func title(in lang: AppLanguage) -> String {
        switch self {
        case .general: return lang.isEnglish ? "General" : "通用"
        case .captureAndPin: return lang.isEnglish ? "Capture" : "截图"
        case .toolbar: return lang.isEnglish ? "Toolbar" : "工具栏"
        case .hotkeys: return lang.isEnglish ? "Shortcuts" : "快捷键"
        case .editor: return lang.isEnglish ? "Annotation" : "标注"
        case .ocr: return lang.isEnglish ? "OCR & Translate" : "OCR 与翻译"
        case .about: return lang.isEnglish ? "About" : "关于"
        }
    }
}

@MainActor
final class SettingsUpdateState: ObservableObject {
    @Published var isChecking = false
    @Published var statusKind: StatusKind = .idle
    @Published var latestRelease: UpdateReleaseInfo?

    enum StatusKind: Equatable {
        case idle
        case checking
        case available(String)
        case upToDate
        case noPublishedRelease
        case failed(String)
    }

    func statusText(in lang: AppLanguage) -> String {
        switch statusKind {
        case .idle:
            return ""
        case .checking:
            return lang.isEnglish ? "Checking for updates…" : "正在检查更新…"
        case .available(let ver):
            return lang.isEnglish ? "\(ver) available" : "\(ver) 可更新"
        case .upToDate:
            return lang.isEnglish ? "Up to date" : "已是最新版本"
        case .noPublishedRelease:
            return lang.isEnglish ? "No published releases" : "暂无已发布版本"
        case .failed(let msg):
            return lang.isEnglish ? "Update check failed: \(msg)" : "检查失败：\(msg)"
        }
    }

    func checkNow(lang: AppLanguage, showToast: Bool = false) {
        guard !isChecking else { return }
        isChecking = true
        statusKind = .checking
        latestRelease = nil
        Task { @MainActor in
            let res = await UpdateChecker.checkLatest()
            isChecking = false
            switch res {
            case .success(.available(let info)):
                latestRelease = info
                statusKind = .available(info.version)
                if showToast {
                    ToastHUD.show(
                        L10n.tr("发现新版本 v\(info.version)", "New version v\(info.version) available", in: lang),
                        kind: .information,
                        symbol: "arrow.down.circle"
                    )
                }
            case .success(.upToDate):
                statusKind = .upToDate
                if showToast {
                    ToastHUD.show(
                        L10n.tr("已是最新版本 v\(UpdateChecker.currentVersion)", "Up to date (v\(UpdateChecker.currentVersion))", in: lang),
                        kind: .information,
                        symbol: "checkmark.circle"
                    )
                }
            case .success(.noPublishedRelease):
                statusKind = .noPublishedRelease
                if showToast {
                    ToastHUD.show(statusText(in: lang), kind: .information)
                }
            case .failure(let err):
                statusKind = .failed(err.localizedDescription)
                if showToast {
                    ToastHUD.show(
                        L10n.tr("检查更新失败", "Update check failed", in: lang),
                        kind: .warning
                    )
                }
            }
        }
    }
}

public struct SettingsRootView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var app: AirSnipAppController
    @StateObject private var updateState = SettingsUpdateState()
    @State private var selectedTab: SettingsTab
    @State private var toolbarPage: ToolbarSettingsPage
    @State private var searchQuery: String
    @StateObject private var recorder: ShortcutRecorder
    @StateObject private var login: LoginItemSettings
    private let readPermissions: @MainActor () -> (screenCapture: Bool, accessibility: Bool)

    public init(
        app: AirSnipAppController,
        initialTab: SettingsTab = .general,
        initialSearchQuery: String = ""
    ) {
        self.init(app: app, initialTab: initialTab, initialSearchQuery: initialSearchQuery, recorder: ShortcutRecorder())
    }

    init(app: AirSnipAppController, initialTab: SettingsTab = .general, initialSearchQuery: String = "",
         initialToolbarPage: ToolbarSettingsPage = .visibility,
         recorder: ShortcutRecorder, login: LoginItemSettings = LoginItemSettings(),
         readPermissions: @escaping @MainActor () -> (screenCapture: Bool, accessibility: Bool) = {
             (ScreenCaptureService.hasScreenCapturePermission(), AccessibilityService.hasPermission())
         }) {
        _login = StateObject(wrappedValue: login)
        self.readPermissions = readPermissions
        _recorder = StateObject(wrappedValue: recorder)
        self.app = app
        self._selectedTab = State(initialValue: initialTab)
        self._toolbarPage = State(initialValue: initialToolbarPage)
        self._searchQuery = State(initialValue: initialSearchQuery)
    }

    private var lang: AppLanguage { app.config.language }

    private var trimmedSearch: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)

        VStack(spacing: 0) {
            // Row 1: Clean Unified Brand Header Bar (Traffic Lights + Brand + Refresh & Settings)
            HStack(spacing: 0) {
                HStack(spacing: 7) {
                    MagpieBrandMark(size: 17)
                    Text("iSnip")
                        .font(.system(size: 14.5, weight: .bold))
                        .foregroundStyle(p.inkPrimary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.leading, 78)

                Spacer(minLength: 12)

                HStack(spacing: 6) {
                    HeaderIconButton(
                        symbol: "arrow.clockwise",
                        isActive: false,
                        spinning: updateState.isChecking,
                        helpText: L10n.tr("检查更新", "Check for Updates", in: lang)
                    ) {
                        updateState.checkNow(lang: lang, showToast: selectedTab != .about || !trimmedSearch.isEmpty)
                    }

                    HeaderIconButton(
                        symbol: "gearshape",
                        isActive: true,
                        helpText: L10n.tr("设置", "Settings", in: lang)
                    ) {
                        if !searchQuery.isEmpty {
                            withAnimation(.easeOut(duration: 0.14)) {
                                searchQuery = ""
                            }
                        }
                    }
                }
                .padding(.trailing, 18)
            }
            .frame(height: 52)

            // Row 2: Secondary Category Pill Tabs + Search Input
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    ForEach(SettingsTab.allCases) { tab in
                        SubTabPillButton(
                            title: tab.title(in: lang),
                            isSelected: trimmedSearch.isEmpty && selectedTab == tab
                        ) {
                            withAnimation(.easeOut(duration: 0.14)) {
                                searchQuery = ""
                                selectedTab = tab
                            }
                        }
                    }
                }

                Spacer(minLength: 12)

                SettingsSearchField(text: $searchQuery, lang: lang)
                    .frame(width: 216)
            }
            .padding(.horizontal, 20)
            .frame(height: 38)

            // Row 3: Continuous White Card Content Area
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !trimmedSearch.isEmpty {
                        settings(.search(trimmedSearch))
                    } else {
                        switch selectedTab {
                        case .toolbar:
                            ToolbarSettingsPane(app: app, page: $toolbarPage)
                        case .hotkeys:
                            HotkeysSettingsPane(app: app)
                        case .editor:
                            EditorDefaultsPane(app: app)
                        default:
                            settings(.page(selectedTab)).id(selectedTab)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .environmentObject(recorder)
        .environmentObject(login)
        .onChange(of: selectedTab) {
            recorder.stop()
            if selectedTab != .toolbar { toolbarPage = .visibility }
        }
        .onChange(of: trimmedSearch) {
            recorder.stop()
            if !trimmedSearch.isEmpty { toolbarPage = .visibility }
        }
        .onDisappear { recorder.stop() }
        .environment(\.appLanguage, lang)
        .frame(minWidth: 760, idealWidth: 880, maxWidth: .infinity, minHeight: 500, idealHeight: 640, maxHeight: .infinity)
        .background(p.canvasBg)
        .ignoresSafeArea(.container, edges: .top)
    }

    private func settings(_ mode: SettingsRenderer.Mode) -> some View {
        SettingsRenderer(app: app, updateState: updateState, mode: mode, readPermissions: readPermissions) { destination in
            searchQuery = ""
            switch destination {
            case .tab(let tab):
                selectedTab = tab
            case .toolbar(let page):
                toolbarPage = page
                selectedTab = .toolbar
            }
        }
    }
}

// MARK: - Header & Sub-Navigation Controls

private struct SettingsPillButton<Label: View>: View {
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

private struct HeaderIconButton: View {
    let symbol: String
    let isActive: Bool
    var spinning: Bool = false
    let helpText: String
    let action: () -> Void

    var body: some View {
        SettingsPillButton(active: isActive, radius: 7, action: action) { ink in
            Image(systemName: symbol)
                .font(.system(size: 13.5, weight: isActive ? .semibold : .regular))
                .foregroundStyle(ink)
                .rotationEffect(.degrees(spinning ? 360 : 0))
                .animation(spinning ? .linear(duration: 0.85).repeatForever(autoreverses: false) : .default, value: spinning)
                .frame(width: 28, height: 28)
        }
        .help(helpText)
        .accessibilityLabel(helpText)
    }
}

private struct SubTabPillButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        SettingsPillButton(active: isSelected, radius: 6.5, action: action) { ink in
            Text(title)
                .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(ink)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
        }
    }
}

private struct SettingsSearchField: View {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var text: String
    let lang: AppLanguage
    @FocusState private var isFocused: Bool

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let placeholder = L10n.tr("查找设置", "Search settings", in: lang)
        HStack(spacing: 6) {
            TextField("", text: $text, prompt: Text(placeholder).foregroundStyle(p.inkTertiary))
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(p.inkPrimary)
                .focused($isFocused)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(p.inkTertiary)
                }
                .buttonStyle(.plain)
                .help(L10n.tr("清空搜索", "Clear search", in: lang))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(p.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isFocused ? p.focusBorder : p.cardBorder, lineWidth: 1)
        )
    }
}

// MARK: - 1. General (通用 / General)

private struct LoginItemRow: View {
    let title: String
    @Environment(\.appLanguage) private var lang
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var login: LoginItemSettings

    private static let loginItemsSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
    )!

    private var statusDescription: String {
        switch login.status {
        case .enabled: return L10n.tr("已开启", "Enabled", in: lang)
        case .requiresApproval: return L10n.tr("待用户批准", "Awaiting approval", in: lang)
        case .notRegistered, .notFound: return L10n.tr("未开启", "Off", in: lang)
        default: return L10n.tr("服务不可用", "Service unavailable", in: lang)
        }
    }

    private var detail: String {
        guard let failedChange = login.failedChange else { return statusDescription }
        let failureDescription: String
        switch failedChange.change {
        case .register:
            failureDescription = L10n.tr("添加登录项请求失败", "Could not complete the add request", in: lang)
        case .unregister:
            failureDescription = L10n.tr("移除登录项请求失败", "Could not complete the remove request", in: lang)
        }
        return "\(statusDescription) · \(failureDescription)"
    }

    var body: some View {
        MagpieSettingRow(
            title: title,
            subtitle: detail,
            infoTip: login.failedChange?.error?.localizedDescription
        ) {
            HStack {
                if login.status == .requiresApproval || login.failedChange != nil {
                    MagpieTextAction(L10n.tr("打开登录项设置", "Open Login Items Settings", in: lang)) {
                        openURL(Self.loginItemsSettingsURL)
                    }
                }
                MagpieBooleanSwitch(isOn: Binding(
                    get: { login.isRegistered },
                    set: { login.setEnabled($0) }
                ))
            }
        }
        .onAppear { login.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if note.object is SettingsWindow { login.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in login.refresh() }
    }
}

// MARK: - 3. Toolbar (工具栏 / Toolbar)

enum ToolbarSettingsPage: CaseIterable {
    case visibility
    case order

    fileprivate var label: BilingualText {
        switch self {
        case .visibility: return ("显示与隐藏", "Visibility")
        case .order: return ("按钮顺序", "Button Order")
        }
    }

    func title(in lang: AppLanguage) -> String { localized(label, in: lang) }
}

private struct ToolbarSettingsPane: View {
    @Environment(\.appLanguage) private var lang
    @ObservedObject var app: AirSnipAppController
    @Binding var page: ToolbarSettingsPage

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            MagpieSegmentedPicker(
                options: ToolbarSettingsPage.allCases.map { ($0, $0.title(in: lang)) },
                selection: $page
            )

            switch page {
            case .visibility:
                ToolbarVisibilityPane(app: app)
            case .order:
                ToolbarOrderPane(app: app)
            }
        }
    }
}

private struct ToolbarOrderPane: View {
    private enum RowStyle {
        case movable
        case fixed
        case hidden
    }

    private struct RowDrag {
        let slot: ToolbarSlot
        let translation: CGFloat
    }

    private static let rowStride = MagpieSettingRowStyle.compactHeight + MagpieRowDivider.height

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    @ObservedObject var app: AirSnipAppController
    @State private var drag: RowDrag?

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let toolbar = app.config.toolbar
        let order = toolbar.mainOrder
        let visible = order.filter(toolbar.isVisible)
        let hidden = order.filter { !toolbar.isVisible($0) }
        let hasCustomOrder = toolbar.hasCustomMainOrder

        VStack(alignment: .leading, spacing: 14) {
            MagpieCard {
                MagpieSettingRow(
                    title: L10n.tr("拖动调整顺序", "Drag to Reorder", in: lang),
                    subtitle: L10n.tr("列表从上到下对应工具栏从左到右", "List order (top to bottom) becomes toolbar order (left to right)", in: lang)
                ) {
                    MagpieTextAction(L10n.tr("恢复默认顺序", "Restore Default Order", in: lang), prominent: hasCustomOrder) {
                        app.updateConfig { $0.toolbar.resetMainOrder() }
                    }
                    .disabled(!hasCustomOrder)
                }
                if toolbar.isEntireToolbarHidden {
                    MagpieRowDivider()
                    Text(L10n.tr(
                        "当前已隐藏全部工具栏项目，截图时不会显示工具栏",
                        "All toolbar items are hidden. The floating toolbar will not appear during capture.",
                        in: lang
                    ))
                    .font(.system(size: 12))
                    .foregroundStyle(p.inkSecondary)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12.5)
                }
                rows(visible, style: visible.count > 1 ? .movable : .fixed)
            }

            if !hidden.isEmpty {
                MagpieCard {
                    MagpieSettingRow(
                        title: L10n.tr("已隐藏的按钮（\(hidden.count)）", "Hidden Buttons (\(hidden.count))", in: lang),
                        subtitle: L10n.tr("可在「显示与隐藏」中恢复", "Show them again in Visibility", in: lang)
                    ) {
                        EmptyView()
                    }
                    rows(hidden, style: .hidden)
                }
            }
        }
    }

    private func rows(_ slots: [ToolbarSlot], style: RowStyle) -> some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        return VStack(spacing: 0) {
            ForEach(Array(slots.enumerated()), id: \.element) { index, slot in
                let cell = VStack(spacing: 0) {
                    MagpieRowDivider()
                    row(slot, style: style)
                }
                if style == .movable {
                    let isDragged = drag?.slot == slot
                    let offset = rowOffset(at: index, in: slots)
                    cell
                        .background(isDragged ? p.cardBg : Color.clear)
                        .overlay {
                            ToolbarOrderDragRegion(
                                onDrag: { translation in
                                    drag = translation.map { RowDrag(slot: slot, translation: $0) }
                                },
                                onDrop: { translation in
                                    drag = nil
                                    move(slot, by: rowSteps(for: translation))
                                }
                            )
                            .accessibilityHidden(true)
                        }
                        .offset(y: offset)
                        .zIndex(isDragged ? 1 : 0)
                        .animation(drag == nil || isDragged ? nil : .easeOut(duration: 0.12), value: offset)
                        .accessibilityElement(children: .combine)
                        .accessibilityActions {
                            if index > 0 {
                                Button(L10n.tr("上移", "Move Up", in: lang)) { move(slot, by: -1) }
                            }
                            if index + 1 < slots.count {
                                Button(L10n.tr("下移", "Move Down", in: lang)) { move(slot, by: 1) }
                            }
                        }
                } else {
                    cell
                }
            }
        }
    }

    private func row(_ slot: ToolbarSlot, style: RowStyle) -> some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        return MagpieSettingRow(title: label(for: slot), style: style == .hidden ? .mutedCompact : .compact) {
            switch style {
            case .movable:
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.inkTertiary)
                    .accessibilityHidden(true)
            case .hidden:
                Text(L10n.tr("已隐藏", "Hidden", in: lang))
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.inkSecondary)
            case .fixed:
                EmptyView()
            }
        }
    }

    private func label(for slot: ToolbarSlot) -> String {
        switch slot {
        case .tool(let tool): return tool.displayName(in: lang)
        case .copy: return L10n.tr("完成", "Done", in: lang)
        default: return slot.label(in: lang)
        }
    }

    private func rowOffset(at index: Int, in slots: [ToolbarSlot]) -> CGFloat {
        guard let drag, let source = slots.firstIndex(of: drag.slot) else { return 0 }
        if index == source {
            let top = -CGFloat(source) * Self.rowStride
            let bottom = CGFloat(slots.count - 1 - source) * Self.rowStride
            return min(max(drag.translation, top), bottom)
        }

        let destination = source + rowSteps(for: drag.translation)
        if index > source && index <= destination { return -Self.rowStride }
        if index < source && index >= destination { return Self.rowStride }
        return 0
    }

    private func rowSteps(for translation: CGFloat) -> Int {
        Int((translation / Self.rowStride).rounded())
    }

    private func move(_ slot: ToolbarSlot, by steps: Int) {
        app.updateConfig { $0.toolbar.moveVisibleMainButton(slot, by: steps) }
    }
}

private struct ToolbarOrderDragRegion: NSViewRepresentable {
    var onDrag: (CGFloat?) -> Void
    var onDrop: (CGFloat) -> Void

    func makeNSView(context: Context) -> DragView {
        DragView()
    }

    func updateNSView(_ view: DragView, context: Context) {
        view.onDrag = onDrag
        view.onDrop = onDrop
    }

    final class DragView: NSView {
        var onDrag: ((CGFloat?) -> Void)?
        var onDrop: ((CGFloat) -> Void)?
        private var startY: CGFloat?
        private var dragPoint: NSPoint?
        private var scrollTimer: Timer?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            resetTracking()
            guard let window else { return }
            startY = documentY(at: event.locationInWindow)
            onDrag?(nil)
            NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey(_:)),
                                                   name: NSWindow.didResignKeyNotification, object: window)
        }

        override func mouseDragged(with event: NSEvent) {
            let point = event.locationInWindow
            guard let startY else { return }
            let displacement = documentY(at: point) - startY
            guard dragPoint != nil || abs(displacement) >= 4 else { return }
            dragPoint = point
            onDrag?(displacement)
            startAutoscrollIfNeeded(at: point)
        }

        override func mouseUp(with event: NSEvent) {
            let displacement = dragPoint == nil ? nil : startY.map { documentY(at: event.locationInWindow) - $0 }
            resetTracking()
            if let displacement { onDrop?(displacement) }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window { resetTracking() }
            super.viewWillMove(toWindow: newWindow)
        }

        @objc private func windowResignedKey(_ notification: Notification) {
            let wasDragging = dragPoint != nil
            resetTracking()
            if wasDragging { onDrag?(nil) }
        }

        private func resetTracking() {
            if startY != nil, let window {
                NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            }
            stopAutoscroll()
            startY = nil
            dragPoint = nil
        }

        private func startAutoscrollIfNeeded(at point: NSPoint) {
            guard scrollTimer == nil, let clip = enclosingScrollView?.contentView,
                  autoscrollStep(at: point, in: clip) != 0 else { return }
            // Keep scrolling while the pointer is held at the edge, even if no new mouseDragged arrives.
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { timer.invalidate(); return }
                    self.autoscroll()
                }
            }
            scrollTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        private func stopAutoscroll() {
            scrollTimer?.invalidate()
            scrollTimer = nil
        }

        private func autoscroll() {
            guard let startY, let point = dragPoint, let scroll = enclosingScrollView else {
                stopAutoscroll()
                return
            }
            let clip = scroll.contentView
            let step = autoscrollStep(at: point, in: clip)
            let next = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: step)).origin
            guard next.y != clip.bounds.minY else {
                stopAutoscroll()
                return
            }
            clip.scroll(to: next)
            scroll.reflectScrolledClipView(clip)
            onDrag?(documentY(at: point) - startY)
        }

        private func autoscrollStep(at point: NSPoint, in clip: NSClipView) -> CGFloat {
            let y = clip.convert(point, from: nil).y
            let edgeZone: CGFloat = 24
            let fromMin = y - clip.bounds.minY
            let fromMax = clip.bounds.maxY - y
            if fromMin < edgeZone { return -min(edgeZone, edgeZone - fromMin) / 2 }
            if fromMax < edgeZone { return min(edgeZone, edgeZone - fromMax) / 2 }
            return 0
        }

        // Use the outer scroll view's document space, not the animated row's frame.
        private func documentY(at point: NSPoint) -> CGFloat {
            guard let document = enclosingScrollView?.documentView else { return -point.y }
            let y = document.convert(point, from: nil).y
            return document.isFlipped ? y : -y
        }
    }
}

private struct ToolbarVisibilityPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    @ObservedObject var app: AirSnipAppController
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 5)

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let slots = ToolbarSlot.hideableSlots
        let totalSlots = slots.count
        let visibleSlots = slots.filter { app.config.toolbar.isVisible($0) }.count

        MagpieCard {
            MagpieSettingRow(
                title: L10n.tr("悬浮工具栏槽位", "Floating Toolbar Items", in: lang),
                subtitle: L10n.tr(
                    "当前显示 \(visibleSlots) / \(totalSlots) 项",
                    "Showing \(visibleSlots) of \(totalSlots) items",
                    in: lang
                )
            ) {
                MagpieTextAction(L10n.tr("全部显示", "Show All", in: lang), prominent: visibleSlots < totalSlots) {
                    app.updateConfig { $0.toolbar.showAll() }
                }
                .disabled(visibleSlots == totalSlots)
            }

            ForEach(ToolbarGroup.allCases, id: \.rawValue) { group in
                let state = app.config.toolbar.groupState(group)
                MagpieRowDivider()

                VStack(alignment: .leading, spacing: 11) {
                    HStack(alignment: .center) {
                        Text(group.title(in: lang))
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(p.inkPrimary)

                        Text("\(app.config.toolbar.visibleCount(in: group))/\(group.slots.count)")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(p.inkTertiary)

                        Spacer()

                        MagpieBooleanSwitch(
                            isOn: Binding(
                                get: { state != .none },
                                set: { turnOn in
                                    app.updateConfig { $0.toolbar.setGroupVisible(group, turnOn) }
                                }
                            ),
                            offLabel: L10n.tr("全隐", "Hide", in: lang),
                            onLabel: L10n.tr("显示", "Show", in: lang)
                        )
                    }

                    LazyVGrid(columns: columns, alignment: .leading, spacing: 7) {
                        ForEach(group.slots, id: \.key) { slot in
                            ToolbarSlotChip(
                                label: slot.label(in: lang),
                                isVisible: app.config.toolbar.isVisible(slot)
                            ) {
                                let cur = app.config.toolbar.isVisible(slot)
                                app.updateConfig { $0.toolbar.setVisible(slot, !cur) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
        }
    }
}

private struct ToolbarSlotChip: View {
    @Environment(\.colorScheme) private var colorScheme
    let label: String
    let isVisible: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: isVisible ? "checkmark" : "plus")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(isVisible ? p.inkPrimary : p.inkTertiary)
                Text(label)
                    .font(.system(size: 12, weight: isVisible ? .medium : .regular))
                    .foregroundStyle(isVisible ? p.inkPrimary : p.inkSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(isVisible ? p.segmentedThumb : p.segmentedTrack.opacity(isHovered ? 1.0 : 0.65))
                    .shadow(
                        color: .black.opacity(isVisible ? (p.isDark ? 0.22 : 0.04) : 0),
                        radius: 1.5,
                        x: 0,
                        y: 0.5
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .strokeBorder(
                        isVisible ? p.segmentedThumbBorder : (isHovered ? p.cardBorder : Color.clear),
                        lineWidth: 0.85
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - 4. Hotkeys (快捷键 / Shortcuts)

private struct HotkeysSettingsPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    @ObservedObject var app: AirSnipAppController
    @EnvironmentObject private var recorder: ShortcutRecorder

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let conflicts = app.config.hotkeyConflicts(in: lang) + app.hotkeyRegistrationErrors

        VStack(alignment: .leading, spacing: 12) {
            if !conflicts.isEmpty {
                MagpieCard(cornerRadius: 10) {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(conflicts, id: \.self) { msg in
                            HStack(spacing: 7) {
                                Image(systemName: "exclamationmark.triangle")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(p.statusWarn)
                                Text(msg)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(p.statusWarn)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                }
            }

            MagpieCard {
                MagpieSettingRow(
                    title: L10n.tr("快捷键绑定", "Keyboard Shortcuts", in: lang),
                    subtitle: L10n.tr(
                        "点击右侧键位录制新组合键或鼠标中键/侧键，按 Esc 取消录制",
                        "Click a shortcut pill to record a new key combination or extra mouse button; press Esc to cancel",
                        in: lang
                    )
                ) {
                    MagpieTextAction(L10n.tr("恢复默认", "Reset Defaults", in: lang)) {
                        recorder.stop()
                        app.updateConfig {
                            $0.hotkeys = HotkeyConfig()
                            $0.toolKeys = ToolKeysConfig()
                        }
                    }
                }

                MagpieRowDivider()
                MagpieSectionGroupRow(
                    title: L10n.tr("全局热键", "Global Shortcuts", in: lang),
                    trailingText: L10n.tr("系统级常驻响应", "Always active", in: lang)
                )

                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("开始截图", "Capture Area", in: lang), slotID: "global.screenshot", binding: app.config.hotkeys.screenshot) { b in
                    app.updateConfig { $0.hotkeys.screenshot = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("独立窗体截图", "Capture Window", in: lang), slotID: "global.windowCapture", binding: app.config.hotkeys.windowCapture) { b in
                    app.updateConfig { $0.hotkeys.windowCapture = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("页面长截图", "Scrolling Capture", in: lang), slotID: "global.longshotCapture", binding: app.config.hotkeys.longshotCapture) { b in
                    app.updateConfig { $0.hotkeys.longshotCapture = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("截图识字", "Capture & OCR", in: lang), slotID: "global.ocrCapture", binding: app.config.hotkeys.ocrCapture) { b in
                    app.updateConfig { $0.hotkeys.ocrCapture = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("划词翻译", "Translate Selection", in: lang), slotID: "global.translateSelection", binding: app.config.hotkeys.translateSelection) { b in
                    app.updateConfig { $0.hotkeys.translateSelection = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("截图翻译", "Capture & Translate", in: lang), slotID: "global.translateCapture", binding: app.config.hotkeys.translateCapture) { b in
                    app.updateConfig { $0.hotkeys.translateCapture = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("贴图或恢复", "Pin or Restore", in: lang), slotID: "global.pin", binding: app.config.hotkeys.pin) { b in
                    app.updateConfig { $0.hotkeys.pin = b }
                }
                MagpieRowDivider()
                PinVisibilityHotkeyRow(app: app)
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("切换贴图边框", "Toggle Pin Borders", in: lang), slotID: "global.pinBorder", binding: app.config.hotkeys.pinBorderToggle) { b in
                    app.updateConfig { $0.hotkeys.pinBorderToggle = b }
                }

                MagpieRowDivider()
                MagpieSectionGroupRow(
                    title: L10n.tr("截图会话内", "In-Capture", in: lang),
                    trailingText: L10n.tr("框选期间生效", "During selection", in: lang)
                )

                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("重新抓屏", "Recapture Screen", in: lang), slotID: "ov.recapture", binding: app.config.hotkeys.recapture) { b in
                    app.updateConfig { $0.hotkeys.recapture = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("进入长截图", "Enter Longshot", in: lang), slotID: "ov.longshot", binding: app.config.hotkeys.longshot) { b in
                    app.updateConfig { $0.hotkeys.longshot = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("选区 OCR 识字", "Selection OCR", in: lang), slotID: "ov.ocr", binding: app.config.hotkeys.ocr) { b in
                    app.updateConfig { $0.hotkeys.ocr = b }
                }

                MagpieRowDivider()
                MagpieSectionGroupRow(
                    title: L10n.tr("标注工具切换", "Annotation Tools", in: lang),
                    trailingText: L10n.tr("默认数字键 1–0", "Digits 1–0 by default", in: lang)
                )

                ForEach(AnnotationTool.allOrdered, id: \.rawValue) { tool in
                    MagpieRowDivider()
                    HotkeyRow(
                        title: tool.shortLabel(in: lang),
                        slotID: "tool.\(tool.rawValue)",
                        binding: app.config.toolKeys.binding(for: tool)
                    ) { b in
                        app.updateConfig { $0.toolKeys.setBinding(b, for: tool) }
                    }
                }
            }
        }
    }
}

private struct PinVisibilityHotkeyRow: View {
    @Environment(\.appLanguage) private var lang
    @ObservedObject var app: AirSnipAppController
    var subtitle: String?

    var body: some View {
        HotkeyRow(
            title: HotkeyConfig.pinVisibilityTitle(in: lang), subtitle: subtitle,
            slotID: "global.togglePinsVisibility", binding: app.config.hotkeys.togglePinsVisibility
        ) { binding in
            app.updateConfig { $0.hotkeys.togglePinsVisibility = binding }
        }
    }
}

private struct HotkeyRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    let title: String
    var subtitle: String? = nil
    let slotID: String
    let binding: HotkeyBinding
    @EnvironmentObject private var recorder: ShortcutRecorder
    let onUpdate: (HotkeyBinding) -> Void

    @State private var isHovered = false

    private var isRecording: Bool { recorder.slot == slotID }

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)

        MagpieSettingRow(title: title, subtitle: subtitle) {
            HStack(spacing: 8) {
                Button {
                    if isRecording {
                        recorder.stop()
                    } else {
                        recorder.start(slotID, onUpdate: onUpdate)
                    }
                } label: {
                    Text(isRecording ? L10n.tr("按下快捷键…", "Press shortcut…", in: lang) : binding.displayString(in: lang))
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(isRecording ? p.inkPrimary : (binding.isUnbound ? p.inkTertiary : p.inkMono))
                        .padding(.horizontal, 12)
                        .frame(minWidth: 112, minHeight: 27)
                        .background(
                            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                .fill(isRecording ? p.segmentedThumb : (isHovered ? p.segmentedThumb : p.segmentedTrack))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                .strokeBorder(
                                    isRecording ? p.inkPrimary : (isHovered ? p.segmentedThumbBorder : Color.clear),
                                    lineWidth: isRecording ? 1.2 : 0.85
                                )
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { isHovered = $0 }

                if !binding.isUnbound {
                    Button {
                        recorder.stop()
                        onUpdate(.unbound)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(p.inkTertiary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.tr("清除「\(title)」快捷键", "Clear shortcut for \(title)", in: lang))
                    .help(L10n.tr("清除快捷键", "Clear shortcut", in: lang))
                } else {
                    Spacer().frame(width: 20)
                }
            }
        }
        .onDisappear {
            if recorder.slot == slotID { recorder.stop() }
        }
    }
}

// MARK: - 5. Editor Defaults (标注 / Annotation)

private struct EditorDefaultsPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    @ObservedObject var app: AirSnipAppController

    private func swiftUIColor(_ c: RGBAColor) -> Color {
        Color(.sRGB, red: Double(c.r) / 255.0, green: Double(c.g) / 255.0, blue: Double(c.b) / 255.0, opacity: 1.0)
    }

    private func rgbaFromNSColor(_ ns: NSColor) -> RGBAColor {
        let conv = ns.usingColorSpace(.sRGB) ?? ns
        return RGBAColor(
            r: UInt8(max(0, min(255, Int((conv.redComponent * 255.0).rounded())))),
            g: UInt8(max(0, min(255, Int((conv.greenComponent * 255.0).rounded())))),
            b: UInt8(max(0, min(255, Int((conv.blueComponent * 255.0).rounded()))))
        )
    }

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let clampedActiveIdx = max(0, min(app.config.swatchColors.count - 1, app.config.activeColorIndex))
        let activeRGB = app.config.swatchColors[clampedActiveIdx]
        let activeLum = (0.299 * Double(activeRGB.r) + 0.587 * Double(activeRGB.g) + 0.114 * Double(activeRGB.b)) / 255.0
        let needsDarkPreview = activeLum > 0.80

        MagpieCard {
            MagpieSettingRow(title: L10n.tr("线宽", "Stroke Width", in: lang)) {
                HStack(spacing: 14) {
                    MagpieSlider(L10n.tr("线宽", "Stroke Width", in: lang), unit: "px",
                        value: Binding(
                            get: { app.config.defaultLineWidth },
                            set: { v in app.updateConfig { $0.defaultLineWidth = v.rounded() } }
                        ),
                        in: 1...20,
                        step: 1, onEnd: { app.flushPreferences() }
                    )
                    .frame(width: 210)

                    Text("\(Int(app.config.defaultLineWidth)) px")
                        .font(.system(size: 12.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(p.inkMono)
                        .frame(width: 52, alignment: .trailing)
                }
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("模糊强度", "Blur Radius", in: lang)) {
                HStack(spacing: 14) {
                    MagpieSlider(L10n.tr("模糊强度", "Blur Radius", in: lang), unit: "px",
                        value: Binding(
                            get: { app.config.defaultBlurRadius },
                            set: { v in app.updateConfig { $0.defaultBlurRadius = (v / 2.0).rounded() * 2.0 } }
                        ),
                        in: 4...48,
                        step: 2, onEnd: { app.flushPreferences() }
                    )
                    .frame(width: 210)

                    Text("\(Int(app.config.defaultBlurRadius)) px")
                        .font(.system(size: 12.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(p.inkMono)
                        .frame(width: 52, alignment: .trailing)
                }
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("默认字号", "Default Font Size", in: lang)) {
                HStack(spacing: 14) {
                    MagpieSlider(L10n.tr("默认字号", "Default Font Size", in: lang), unit: "pt",
                        value: Binding(
                            get: { app.config.defaultFontSize },
                            set: { v in app.updateConfig { $0.defaultFontSize = (v / 2.0).rounded() * 2.0 } }
                        ),
                        in: 12...72,
                        step: 2, onEnd: { app.flushPreferences() }
                    )
                    .frame(width: 210)

                    Text("\(Int(app.config.defaultFontSize)) pt")
                        .font(.system(size: 12.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(p.inkMono)
                        .frame(width: 52, alignment: .trailing)
                }
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("实心填充", "Solid Fill", in: lang)) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.defaultFillEnabled },
                        set: { v in app.updateConfig { $0.defaultFillEnabled = v } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(
                title: L10n.tr("预设调色板", "Color Presets", in: lang),
                subtitle: L10n.tr(
                    "选中色槽后可通过右侧取色器自定义对应预设色",
                    "Select a preset slot, then use the color well on the right to customize it",
                    in: lang
                )
            ) {
                HStack(spacing: 14) {
                    HStack(spacing: 11) {
                        ForEach(0..<ColorPalette.swatchCount, id: \.self) { idx in
                            let c = idx < app.config.swatchColors.count ? app.config.swatchColors[idx] : ColorPalette.defaultSwatches[idx]
                            let isActive = (clampedActiveIdx == idx)
                            let lum = (0.299 * Double(c.r) + 0.587 * Double(c.g) + 0.114 * Double(c.b)) / 255.0

                            Button {
                                app.updateConfig { $0.activeColorIndex = idx }
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(swiftUIColor(c))
                                        .frame(width: 24, height: 24)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(
                                                    Color.primary.opacity(lum > 0.80 ? 0.24 : 0.15),
                                                    lineWidth: 1
                                                )
                                        )
                                        .overlay(
                                            Circle()
                                                .strokeBorder(p.inkPrimary, lineWidth: isActive ? 1.8 : 0)
                                                .padding(-3.2)
                                        )

                                    if isActive {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 9.5, weight: .bold))
                                            .foregroundStyle(lum > 0.68 ? Color.black.opacity(0.82) : Color.white)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Rectangle()
                        .fill(p.cardBorder)
                        .frame(width: 1, height: 16)

                    HStack(spacing: 6) {
                        Text(activeRGB.hexString)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(p.inkMono)

                        ColorPicker("", selection: Binding(
                            get: { swiftUIColor(activeRGB) },
                            set: { newCol in
                                let ns = NSColor(newCol)
                                let rgba = rgbaFromNSColor(ns)
                                app.updateConfig {
                                    if clampedActiveIdx < $0.swatchColors.count {
                                        $0.swatchColors[clampedActiveIdx] = rgba
                                    }
                                }
                            }
                        ), supportsOpacity: false)
                        .labelsHidden()
                    }
                }
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("标注样式预览", "Style Preview", in: lang)) {
                HStack(spacing: 14) {
                    HStack(spacing: 14) {
                        Group {
                            if app.config.defaultFillEnabled {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(swiftUIColor(activeRGB))
                            } else {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(
                                        swiftUIColor(activeRGB),
                                        lineWidth: max(1.5, min(7, app.config.defaultLineWidth * 0.6))
                                    )
                            }
                        }
                        .frame(width: 44, height: 22)

                        Capsule()
                            .fill(swiftUIColor(activeRGB))
                            .frame(width: 60, height: max(2, min(14, app.config.defaultLineWidth)))

                        Text(L10n.tr("Aa 预览", "Aa Preview", in: lang))
                            .font(.system(size: max(12, min(20, app.config.defaultFontSize * 0.64)), weight: .semibold))
                            .foregroundStyle(swiftUIColor(activeRGB))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .background(
                        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            .fill(needsDarkPreview ? Color(white: 0.16) : p.subtleSurface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            .strokeBorder(p.cardBorder, lineWidth: 1)
                    )

                    MagpieTextAction(L10n.tr("恢复默认", "Reset Defaults", in: lang)) {
                        app.updateConfig {
                            $0.swatchColors = ColorPalette.defaultSwatches
                            $0.activeColorIndex = 1
                            $0.defaultLineWidth = 2.0
                            $0.defaultBlurRadius = 16.0
                            $0.defaultFontSize = 24.0
                            $0.defaultFillEnabled = false
                        }
                    }
                }
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("贴图标注时遮住桌面", "Cover Desktop When Annotating Pins", in: lang)) {
                MagpieBooleanSwitch(isOn: Binding(
                    get: { app.config.pinAnnotationCoversDesktop },
                    set: { enabled in app.updateConfig { $0.pinAnnotationCoversDesktop = enabled } }
                ))
            }
        }
    }
}

// MARK: - Version update state

private struct UpdateVersionRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    let title: String
    @ObservedObject var updateState: SettingsUpdateState
    var idleSubtitle: String?

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let status = updateState.statusText(in: lang)
        MagpieSettingRow(
            title: title,
            subtitle: status.isEmpty ? idleSubtitle : status
        ) {
            HStack(spacing: 12) {
                Text(UpdateChecker.currentVersion)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(p.inkMono)

                if let rel = updateState.latestRelease {
                    MagpieTextAction(L10n.tr("下载 v\(rel.version)", "Download v\(rel.version)", in: lang), prominent: true) {
                        NSWorkspace.shared.open(rel.downloadURL ?? rel.htmlURL)
                    }
                } else {
                    MagpieTextAction(
                        updateState.isChecking
                            ? L10n.tr("检查中…", "Checking…", in: lang)
                            : L10n.tr("检查更新", "Check for Updates", in: lang)
                    ) {
                        updateState.checkNow(lang: lang)
                    }
                    .disabled(updateState.isChecking)
                }
            }
        }
    }
}

// MARK: - Settings catalog

private typealias BilingualText = (zh: String, en: String)

private func localized(_ text: BilingualText, in language: AppLanguage) -> String {
    L10n.tr(text.zh, text.en, in: language)
}

private enum SettingsSearchDestination {
    case tab(SettingsTab)
    case toolbar(ToolbarSettingsPage)
}

private enum SettingSearchPresentation {
    case inline
    case keepSubtitle
    case keepInfoTip
    case replaceControl(SettingControl)
}

private enum SettingSegments {
    case language, theme, scale, compression, format, filename, longshotSpeed, pinPosition
}

private enum SettingMenu {
    case recognitionLanguage, translationLanguage
}

private enum SettingPermission {
    case screenRecording, accessibility
}

private enum SettingDirectory {
    case saveLocation, defaultSave, config, pinHistory(editable: Bool)
}

private enum SettingControl {
    case toggle(WritableKeyPath<AirSnipConfig, Bool>)
    case segmented(SettingSegments)
    case menu(SettingMenu)
    case stepper(WritableKeyPath<AirSnipConfig, Int>, range: ClosedRange<Int>, step: Int, unit: BilingualText)
    case directory(SettingDirectory)
    case permission(SettingPermission)
    case link(URL, action: BilingualText, value: String? = nil)
    case jump(SettingsSearchDestination, action: BilingualText, prominent: Bool = false)
    case hotkey(HotkeyDescriptor, searchSlotID: String?)
    case login, quickOCR, quickTranslation, version
}

private struct SettingEntry: Identifiable {
    let id: String
    let title: BilingualText
    let subtitle: BilingualText?
    let infoTip: BilingualText?
    let control: SettingControl
    let enabledWhen: KeyPath<AirSnipConfig, Bool>?
    let keywords: String?
    let searchPresentation: SettingSearchPresentation

    init(
        _ id: String, _ title: BilingualText, _ control: SettingControl,
        subtitle: BilingualText? = nil, infoTip: BilingualText? = nil,
        enabledWhen: KeyPath<AirSnipConfig, Bool>? = nil, keywords: String? = nil,
        search: SettingSearchPresentation = .inline
    ) {
        self.id = id
        self.title = title
        self.control = control
        self.subtitle = subtitle
        self.infoTip = infoTip
        self.enabledWhen = enabledWhen
        self.keywords = keywords?.lowercased()
        self.searchPresentation = search
    }
}

private enum SettingsCatalog {
    struct Match: Identifiable {
        let tab: SettingsTab
        let entry: SettingEntry
        var id: String { entry.id }
    }

    static func search(_ query: String) -> [Match] {
        let term = query.lowercased()
        return searchable.filter { $0.entry.keywords?.contains(term) == true }
    }

    static func entries(in tab: SettingsTab) -> [SettingEntry] {
        switch tab {
        case .general: return general
        case .captureAndPin: return capture
        case .toolbar: return toolbarSearch
        case .hotkeys: return hotkeySearch
        case .editor: return editorSearch
        case .ocr: return ocr
        case .about: return about
        }
    }

    private static let searchable = SettingsTab.allCases.flatMap { tab in
        entries(in: tab).filter { $0.keywords != nil }.map { Match(tab: tab, entry: $0) }
    }

    private static let open: BilingualText = ("打开", "Open")
    private static let openGeneral: SettingSearchPresentation =
        .replaceControl(.jump(.tab(.general), action: ("前往查看", "Open General")))
    private static let completionToast: BilingualText = ("操作完成提示", "Completion Toast")
    private static let pinHistoryDirectory: BilingualText = ("贴图历史目录", "Pin History Directory")
    static let toolbarItems: BilingualText = ("悬浮工具栏槽位", "Floating Toolbar Items")

    private static let general: [SettingEntry] = [
        .init("gen.autostart", ("开机自动启动", "Launch at Login"), .login,
              keywords: "通用 general 开机自动启动 登录启动 launch at login autostart", search: .keepSubtitle),
        .init("gen.lang", ("语言", "Language"), .segmented(.language),
              keywords: "通用 general 语言 英文 中文 language english chinese"),
        .init("gen.theme", ("外观", "Appearance"), .segmented(.theme),
              keywords: "通用 general 外观 主题 深色 浅色 跟随系统 appearance theme dark light"),
        .init("gen.scale", ("工具栏缩放", "Toolbar Scale"), .segmented(.scale),
              keywords: "通用 general 工具栏缩放 大小 比例 toolbar scale 100% 125% 150%"),
        .init("gen.esc", ("有标注时按两次 Esc 退出", "Press Esc Twice to Cancel"), .toggle(\.confirmCancel),
              infoTip: ("开启后，画布上已有标注对象时首次按 Esc 仅显示确认提示，防止误触丢失内容",
                        "When enabled, pressing Esc once shows a confirmation prompt if annotations exist, preventing accidental loss"),
              keywords: "通用 general 有标注时按两次 Esc 退出 取消 确认 cancel escape"),
        .init("gen.toast", completionToast, .toggle(\.showCompletionToast),
              infoTip: ("复制或保存完成后，在屏幕顶部短暂显示提示",
                        "Briefly show a toast at the top of the screen after copying or saving"),
              keywords: "通用 general 操作完成提示 toast notification 已复制 已保存"),
        .init("gen.perm.screen", ("屏幕录制权限", "Screen Recording"), .permission(.screenRecording),
              subtitle: ("截图、独立窗体捕获与页面长截图依赖此系统授权",
                         "Required for area capture, window capture, and scrolling longshot"),
              keywords: "通用 general 权限 屏幕录制 录屏 授权 screen recording permission", search: openGeneral),
        .init("gen.perm.ax", ("辅助功能权限", "Accessibility"), .permission(.accessibility),
              infoTip: ("仅用于页面长截图自动平滑滚轮与划词翻译读取公开选中文本",
                        "Used only for automatic scrolling longshot and reading selected text for translation"),
              keywords: "通用 general 权限 辅助功能 授权 accessibility permission", search: openGeneral),
    ]

    private static let capture: [SettingEntry] = [
        .init("cap.compress", ("智能无损压缩", "Smart Lossless Compression"), .toggle(\.smartPngCompression),
              infoTip: ("内置 pngquant + oxipng 双引擎管线，瞬时输出后后台原子精压，体积可缩减 60%–75%",
                        "Built-in pngquant + oxipng pipeline reduces PNG size by 60%–75% in the background without blocking output"),
              keywords: "截图 capture 智能无损压缩 pngquant oxipng png compression lossless"),
        .init("cap.quality", ("压缩档位", "Compression Level"), .segmented(.compression),
              enabledWhen: \.smartPngCompression,
              keywords: "截图 capture 压缩档位 视觉无损 均衡 高压缩 compression level quality"),
        .init("cap.clipcompress", ("压缩剪贴板图片", "Compress Clipboard Images"), .toggle(\.compressClipboardPng),
              enabledWhen: \.smartPngCompression,
              keywords: "截图 capture 压缩剪贴板图片 复制 clipboard compress"),
        .init("cap.savedir", ("保存位置", "Save Location"), .directory(.saveLocation),
              keywords: "截图 capture 保存位置 目录 路径 下载 save location directory downloads"),
        .init("cap.pin-history", pinHistoryDirectory, .directory(.pinHistory(editable: true)),
              infoTip: ("按关闭日期存放贴图。默认跟随截图保存目录。",
                        "Stores closed pins by date. By default, follows the screenshot save location."),
              keywords: "截图 capture 关于 about 贴图历史目录 存储路径 恢复缓存 pin history directory storage cache",
              search: .keepInfoTip),
        .init("cap.ask", ("每次询问保存位置", "Ask Where to Save Each Time"), .toggle(\.askBeforeSave)),
        .init("cap.format", ("默认格式", "Default Format"), .segmented(.format),
              keywords: "截图 capture 默认格式 PNG JPEG WebP导出 default format"),
        .init("cap.filename", ("文件命名", "Filename Format"), .segmented(.filename)),
        .init("cap.snap", ("自动识别窗口", "Snap to Windows"), .toggle(\.windowSnap)),
        .init("cap.shadow", ("窗体截图保留阴影", "Keep Window Shadow"), .toggle(\.windowCaptureShadow),
              infoTip: ("窗体截图模式下按住 Option 点击窗口可临时切换无阴影",
                        "Hold Option while clicking a window to temporarily toggle shadow"),
              keywords: "截图 capture 窗体截图保留阴影 窗口 自动识别窗口 window shadow snap"),
        .init("cap.longshot", ("页面长截图自动翻页", "Auto-Scroll Longshot"), .toggle(\.longshotAutoScroll),
              keywords: "截图 capture 页面长截图 自动翻页 翻页速度 高度上限 scrolling longshot auto-scroll"),
        .init("cap.speed", ("长截图翻页速度", "Longshot Scroll Speed"), .segmented(.longshotSpeed),
              enabledWhen: \.longshotAutoScroll),
        .init("cap.height", ("长截图高度上限", "Max Longshot Height"),
              .stepper(\.longshotMaxHeight, range: 5000...60000, step: 5000, unit: ("px", "px"))),
        .init("cap.pin-position", ("贴图初始位置", "Initial Pin Position"), .segmented(.pinPosition)),
        .init("cap.pin", ("贴图显示边框", "Show Pin Border"), .toggle(\.pinBorder),
              keywords: "截图 capture 贴图 边框 初始位置 数量上限 pin border"),
        .init("cap.pin-limit", ("贴图数量上限", "Max Active Pins"),
              .stepper(\.pinMaxCount, range: 5...50, step: 5, unit: ("张", "pins"))),
        .init("cap.pin-history-limit", ("可恢复贴图数", "Recoverable Pins"),
              .stepper(\.pinHistoryLimit, range: AirSnipConfig.pinHistoryLimitRange, step: 5, unit: ("张", "pins"))),
    ]

    private static let ocr: [SettingEntry] = [
        .init("ocr.lang", ("识别语言", "Recognition Language"), .menu(.recognitionLanguage),
              infoTip: ("基于端侧 Apple Vision 离线文字识别，全程不上传网络",
                        "Runs 100% offline on-device via Apple Vision; images never leave your Mac"),
              keywords: "OCR 与翻译 识别语言 中文 英文 日语 韩语 离线识字 recognition language"),
        .init("ocr.copy", ("自动复制识别结果", "Auto-Copy Result"), .toggle(\.ocr.autoCopy)),
        .init("ocr.copy-close", ("复制后关闭识别框", "Close OCR Window After Copying"), .toggle(\.ocr.closeAfterCopy),
              keywords: "OCR 与翻译 复制后关闭识别框 复制原文 关闭识别框 close ocr window after copying"),
        .init("ocr.breaks", ("合并段落换行", "Merge Line Breaks"), .toggle(\.ocr.mergeLineBreaks)),
        .init("ocr.qr", ("识别二维码与条码", "Detect QR & Barcodes"), .toggle(\.ocr.detectBarcodes),
              keywords: "OCR 与翻译 二维码 条码 自动复制 合并换行 qr barcode"),
        .init("ocr.quick", ("快捷文字识别", "Quick OCR"), .quickOCR),
        .init("ocr.target", ("翻译目标语言", "Target Language"), .menu(.translationLanguage),
              subtitle: ("使用 macOS 15+ 系统 Translation 框架，无需配置 API Key",
                         "Uses built-in macOS 15+ Translation framework; no API key required")),
        .init("ocr.selbtn", ("划词后显示翻译按钮", "Show Floating Translate Button"), .toggle(\.translation.showSelectionButton),
              subtitle: ("仅读取应用公开选中文字，不模拟复制或改写剪贴板；无法取词处请用截图翻译",
                         "Reads accessible selection without touching the clipboard; use Capture & Translate for unsupported apps"),
              infoTip: ("需要辅助功能权限", "Requires Accessibility permission"),
              keywords: "OCR 与翻译 划词后显示翻译按钮 目标语言 翻译 floating translate button"),
        .init("ocr.quick-translate", ("快捷翻译入口", "Translation Shortcuts"), .quickTranslation),
    ]

    private static let about: [SettingEntry] = [
        .init("ab.ver", ("版本", "Version"), .version, keywords: "关于 about 版本 更新 检查更新 自动更新 version update"),
        .init("ab.notes", ("更新内容", "Release Notes"),
              .link(UpdateChecker.repositoryURL.appendingPathComponent("releases"), action: open)),
        .init("ab.auto", ("自动更新检查", "Automatic Update Check"), .toggle(\.autoCheckUpdate),
              infoTip: ("应用启动 3 秒后静默检查一次最新版本，无后台轮询，常驻 0% CPU",
                        "Checks GitHub Releases once silently 3s after launch; no background polling, 0% idle CPU")),
        .init("ab.toast", completionToast, .toggle(\.showCompletionToast)),
        .init("ab.repo", ("下载源", "Repository"),
              .link(UpdateChecker.repositoryURL, action: open, value: "github.com/\(UpdateChecker.releaseRepo)")),
        .init("ab.cfg", ("配置目录", "Config Directory"), .directory(.config),
              keywords: "关于 about 配置目录 config.json 路径 协议 github directory license"),
        .init("ab.save", ("默认保存目录", "Default Save Directory"), .directory(.defaultSave)),
        .init("ab.pin-history", pinHistoryDirectory, .directory(.pinHistory(editable: false))),
        .init("ab.license", ("开源协议", "License"),
              .link(URL(string: "https://github.com/zzusec/isnip/blob/main/LICENSE")!,
                    action: ("查看", "View"), value: "GPL-3.0-only")),
        .init("ab.project", ("项目说明", "Project Info"),
              .link(URL(string: "https://github.com/zzusec/isnip")!, action: ("原项目", "Original Project")),
              subtitle: ("本项目基于 zzusec/isnip 二次开发而成，后续暂不持续维护。",
                         "This project is based on zzusec/isnip. Ongoing maintenance is currently not planned."),
              keywords: "关于 项目说明 原项目 二次开发 维护 about project info original project maintenance zzusec/isnip",
              search: .keepSubtitle),
    ]

    private static let toolbarSearch: [SettingEntry] = [
        .init("tb.slots", toolbarItems,
              .jump(.toolbar(.visibility), action: ("打开工具栏设置", "Open Toolbar"), prominent: true),
              keywords: "工具栏 toolbar 槽位 隐藏 显示 按钮 矩形 箭头 模糊 聚光灯 items"),
        .init("tb.order", ToolbarSettingsPage.order.label,
              .jump(.toolbar(.order), action: ("打开按钮顺序", "Open Button Order"), prominent: true),
              keywords: "工具栏 toolbar 按钮顺序 拖动调整顺序 排序 Button Order Drag to Reorder"),
    ]

    private static let hotkeySearch: [SettingEntry] = [
        shortcut("hk.shot", \.screenshot, "s.global.screenshot",
                 keywords: "快捷键 shortcuts 热键 开始截图 ^A ⌃A screenshot hotkey"),
        shortcut("hk.win", \.windowCapture, "s.global.window",
                 keywords: "快捷键 shortcuts 热键 窗体截图 ^S ⌃S window hotkey"),
        shortcut("hk.ls", \.longshotCapture, "s.global.ls",
                 keywords: "快捷键 shortcuts 热键 页面长截图 ^D ⌃D longshot hotkey"),
        shortcut("hk.ocr", \.ocrCapture, "s.global.ocr",
                 keywords: "快捷键 shortcuts 热键 截图识字 ^F ⌃F ocr hotkey"),
        shortcut("hk.trans", \.translateSelection, "s.global.trans",
                 keywords: "快捷键 shortcuts 热键 划词翻译 截图翻译 translate selection Option D S"),
        shortcut("hk.pinVisibility", \.togglePinsVisibility, nil,
                 keywords: "快捷键 shortcuts 热键 隐藏/显示全部贴图 隐藏全部贴图 显示全部贴图 Hide / Show All Pins Hide All Pins"),
    ]

    private static func shortcut(
        _ id: String, _ key: WritableKeyPath<HotkeyConfig, HotkeyBinding>, _ searchSlotID: String?, keywords: String
    ) -> SettingEntry {
        let descriptor = HotkeyDescriptor.all.first { $0.keyPath == key }!
        return SettingEntry(id, descriptor.settingsTitle, .hotkey(descriptor, searchSlotID: searchSlotID), keywords: keywords)
    }

    private static let editorSearch: [SettingEntry] = [
        .init("ed.style", ("标注默认样式与颜色", "Annotation Style & Colors"),
              .jump(.tab(.editor), action: ("打开标注设置", "Open Annotation"), prominent: true),
              keywords: "标注 annotation 线宽 模糊强度 字号 填充 调色板 颜色 stroke blur font color"),
    ]
}

// MARK: - Settings renderer

@MainActor
private extension AirSnipAppController {
    func editSetting<Value>(_ key: WritableKeyPath<AirSnipConfig, Value>, _ edit: @escaping (inout Value) -> Void) {
        updateConfig { edit(&$0[keyPath: key]) }
    }

    func settingBinding<Value>(
        _ key: WritableKeyPath<AirSnipConfig, Value>, transform: @escaping (Value) -> Value = { $0 },
        afterSet: (() -> Void)? = nil
    ) -> Binding<Value> {
        Binding(
            get: { self.config[keyPath: key] },
            set: { value in
                self.editSetting(key) { $0 = transform(value) }
                afterSet?()
            }
        )
    }
}

private struct SettingRowText {
    let title: String
    var subtitle: String?
    let infoTip: String?

    func row<Control: View>(@ViewBuilder _ control: @escaping () -> Control) -> MagpieSettingRow<Control> {
        MagpieSettingRow(title: title, subtitle: subtitle, infoTip: infoTip, control: control)
    }
}

private struct SettingsRenderer: View {
    enum Mode {
        case page(SettingsTab)
        case search(String)
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    @ObservedObject var app: AirSnipAppController
    @ObservedObject var updateState: SettingsUpdateState
    let mode: Mode
    let readPermissions: @MainActor () -> (screenCapture: Bool, accessibility: Bool)
    let onSelect: (SettingsSearchDestination) -> Void
    @State private var permissions = (screenCapture: false, accessibility: false)

    private var palette: MagpiePalette { MagpiePalette(colorScheme: colorScheme) }

    var body: some View {
        switch mode {
        case .page(.general):
            page(.general)
                .onAppear(perform: refreshPermissions)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    refreshPermissions()
                }
        case .page(let tab):
            page(tab)
        case .search(let query):
            let matches = SettingsCatalog.search(query)
            MagpieCard {
                if matches.isEmpty {
                    emptySearch(query)
                } else {
                    MagpieDividedRows(items: matches) { match in
                        render(match.entry, searchTab: match.tab)
                    }
                }
            }
        }
    }

    private func page(_ tab: SettingsTab) -> some View {
        MagpieCard {
            MagpieDividedRows(items: SettingsCatalog.entries(in: tab)) { entry in
                render(entry)
            }
        }
    }

    private func refreshPermissions() { permissions = readPermissions() }

    private func emptySearch(_ query: String) -> some View {
        VStack(spacing: 6) {
            Text(L10n.tr("未找到与「\(query)」匹配的设置项", "No settings matching \"\(query)\"", in: lang))
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(palette.inkPrimary)
            Text(L10n.tr(
                "请尝试输入关键词，如：压缩、阴影、长截图、翻译、快捷键、配置目录",
                "Try keywords like: compression, shadow, longshot, translate, shortcuts, config",
                in: lang
            ))
            .font(.system(size: 12))
            .foregroundStyle(palette.inkSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 42)
    }

    private typealias Presentation = (text: SettingRowText, control: SettingControl)

    private func presentation(_ entry: SettingEntry, searchTab: SettingsTab?) -> Presentation {
        let title = localized(entry.title, in: lang)
        let subtitle = entry.subtitle.map { localized($0, in: lang) }
        let infoTip = entry.infoTip.map { localized($0, in: lang) }
        guard let searchTab else {
            return (SettingRowText(title: title, subtitle: subtitle, infoTip: infoTip), entry.control)
        }

        let category = searchTab.title(in: lang)
        switch entry.searchPresentation {
        case .inline:
            return (SettingRowText(title: title, subtitle: category, infoTip: nil), entry.control)
        case .keepSubtitle:
            return (SettingRowText(title: title, subtitle: subtitle, infoTip: nil), entry.control)
        case .keepInfoTip:
            return (SettingRowText(title: title, subtitle: category, infoTip: infoTip), entry.control)
        case .replaceControl(let control):
            return (SettingRowText(title: title, subtitle: category, infoTip: nil), control)
        }
    }

    @ViewBuilder
    private func render(_ entry: SettingEntry, searchTab: SettingsTab? = nil) -> some View {
        let (text, control) = presentation(entry, searchTab: searchTab)
        let disabled = entry.enabledWhen.map { !app.config[keyPath: $0] } ?? false
        switch control {
        case .toggle(let key):
            text.row { MagpieBooleanSwitch(isOn: app.settingBinding(key)).disabled(disabled) }
        case .segmented(let option):
            text.row { segmented(option).disabled(disabled) }
        case .menu(let option):
            text.row { menu(option, title: text.title, searching: searchTab != nil) }
        case .stepper(let key, let range, let step, let unit):
            text.row { stepper(key, range: range, step: step, unit: unit) }
        case .directory(let directory):
            text.row { DirectorySettingControl(app: app, directory: directory, searching: searchTab != nil) }
        case .permission(let permission):
            permissionRow(text, permission)
        case .link(let url, let action, let value):
            text.row { link(url, action: action, value: value) }
        case .jump(let destination, let action, let prominent):
            text.row {
                MagpieTextAction(localized(action, in: lang), prominent: prominent) { onSelect(destination) }
            }
        case .hotkey(let descriptor, let searchSlotID):
            HotkeyRow(title: text.title, subtitle: text.subtitle, slotID: searchSlotID ?? descriptor.slotID,
                      binding: app.config.hotkeys[keyPath: descriptor.keyPath]) { value in
                app.editSetting(\.hotkeys) { $0[keyPath: descriptor.keyPath] = value }
            }
        case .login:
            LoginItemRow(title: text.title)
        case .quickOCR:
            text.row { quickOCR }
        case .quickTranslation:
            quickTranslation(text)
        case .version:
            UpdateVersionRow(title: text.title, updateState: updateState, idleSubtitle: text.subtitle)
        }
    }

    private func choices<Option: LocalizedOption>(
        _ key: WritableKeyPath<AirSnipConfig, Option>, afterSet: (() -> Void)? = nil
    ) -> MagpieSegmentedPicker<Option> {
        MagpieSegmentedPicker(
            options: Option.allCases.map { ($0, $0.title(in: lang)) },
            selection: app.settingBinding(key, afterSet: afterSet)
        )
    }

    @ViewBuilder
    private func segmented(_ option: SettingSegments) -> some View {
        switch option {
        case .language: choices(\.language)
        case .theme: choices(\.theme) { app.settingsController?.refreshTheme() }
        case .scale: choices(\.uiScale)
        case .compression: choices(\.pngCompressionQuality)
        case .filename: choices(\.nameStyle)
        case .longshotSpeed: choices(\.longshotScrollSpeed)
        case .pinPosition: choices(\.pinPosition)
        case .format:
            MagpieSegmentedPicker(
                options: ExportImageFormat.allCases.map { ($0, $0.displayName) },
                selection: app.settingBinding(\.lastSaveFormat)
            )
        }
    }

    private func menu(_ option: SettingMenu, title: String, searching: Bool) -> MagpieMenuPicker<String> {
        switch option {
        case .recognitionLanguage:
            return MagpieMenuPicker(
                title, options: OcrConfig.supportedOptions(in: lang).map { ($0.tag, $0.label) },
                selection: app.settingBinding(\.ocr.language), minWidth: searching ? 104 : 132
            )
        case .translationLanguage:
            return MagpieMenuPicker(
                L10n.tr("目标语言", "Target Language", in: lang),
                options: TranslationConfig.languageOptions.map { ($0.tag, $0.label) },
                selection: app.settingBinding(\.translation.targetLanguage), minWidth: 132
            )
        }
    }

    private func stepper(
        _ key: WritableKeyPath<AirSnipConfig, Int>, range: ClosedRange<Int>, step: Int, unit: BilingualText
    ) -> MagpieStepperPill {
        let value = app.config[keyPath: key]
        return MagpieStepperPill(
            displayValue: "\(value) \(localized(unit, in: lang))",
            canDecrement: value > range.lowerBound, canIncrement: value < range.upperBound,
            onDecrement: { app.editSetting(key) { $0 = max(range.lowerBound, $0 - step) } },
            onIncrement: { app.editSetting(key) { $0 = min(range.upperBound, $0 + step) } }
        )
    }

    private func permissionRow(_ copy: SettingRowText, _ permission: SettingPermission) -> some View {
        let screen = permission == .screenRecording
        let granted = screen ? permissions.screenCapture : permissions.accessibility
        let p = palette
        var text = copy
        if granted { text.subtitle = nil }
        return text.row {
            HStack(spacing: granted ? 10 : 6) {
                if granted {
                    HStack(spacing: 5) {
                        Circle().fill(p.statusOk).frame(width: 6, height: 6)
                        Text(L10n.tr("已授权", "Granted", in: lang))
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(p.inkMono)
                    }
                } else {
                    Text(L10n.tr("未授权", "Not Granted", in: lang))
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(screen ? p.statusWarn : p.inkSecondary)
                    if !screen {
                        MagpieTextAction(L10n.tr("授权", "Grant", in: lang), prominent: true) {
                            _ = AccessibilityService.requestPermissionPrompt()
                            permissions.accessibility = AccessibilityService.hasPermission()
                        }
                    }
                }
                MagpieTextAction(L10n.tr("打开设置", "Open Settings", in: lang), prominent: !granted && screen) {
                    if screen { ScreenCaptureService.openScreenCaptureSystemSettings() }
                    else { AccessibilityService.openSystemSettings() }
                }
                if !granted {
                    MagpieTextAction(L10n.tr("重置权限", "Reset", in: lang)) {
                        let reset: PermissionReset = screen ? .screenRecordingAndAccessibility : .accessibility
                        reset.resetAndRelaunch()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func link(_ url: URL, action: BilingualText, value: String?) -> some View {
        let openLink = MagpieTextAction(localized(action, in: lang)) { NSWorkspace.shared.open(url) }
        if let value {
            HStack(spacing: 10) {
                Text(value)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(palette.inkMono)
                openLink
            }
        } else {
            openLink
        }
    }

    private var quickOCR: some View {
        HStack(spacing: 6) {
            quickButton(("框选识字", "Capture Area")) {
                afterHidingSettings { app.triggerDirectOCRCapture() }
            }
            quickButton(("剪贴板识字", "From Clipboard")) { app.triggerOCRFromClipboard() }
            quickButton(("选择图片…", "Choose Image…")) { app.triggerOCRFromFile() }
        }
    }

    private func quickTranslation(_ label: SettingRowText) -> some View {
        let selection = app.config.hotkeys.translateSelection.displayString(in: lang)
        let capture = app.config.hotkeys.translateCapture.displayString(in: lang)
        var text = label
        text.subtitle = L10n.tr("划词翻译 \(selection)  ·  截图翻译 \(capture)", "Selection \(selection)  ·  Capture \(capture)", in: lang)
        return text.row {
            HStack(spacing: 10) {
                Text("\(selection) / \(capture)")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(palette.inkMono)

                quickButton(("截图翻译", "Capture & Translate")) {
                    afterHidingSettings { app.triggerOCRTranslation() }
                }
            }
        }
    }

    private func quickButton(_ label: BilingualText, action: @escaping () -> Void) -> some View {
        Button(localized(label, in: lang), action: action)
            .buttonStyle(MagpiePillButtonStyle(role: .bordered, compact: true))
    }

    private func afterHidingSettings(_ action: @escaping @MainActor () -> Void) {
        app.settingsController?.hide()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 180_000_000)
            action()
        }
    }
}

private struct DirectorySettingControl: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    @ObservedObject var app: AirSnipAppController
    let directory: SettingDirectory
    let searching: Bool

    private var url: URL {
        switch directory {
        case .saveLocation, .defaultSave: return OutputService.defaultSaveDirectoryURL(for: app.config)
        case .config: return app.configURL.deletingLastPathComponent()
        case .pinHistory: return OutputService.pinHistoryRootURL(for: app.config)
        }
    }

    private var pathWidth: CGFloat? {
        switch directory {
        case .saveLocation: return searching ? nil : 260
        case .config: return searching ? nil : 340
        case .defaultSave: return 340
        case .pinHistory(let editable): return editable ? 260 : 340
        }
    }

    private var editablePath: WritableKeyPath<AirSnipConfig, String?>? {
        switch directory {
        case .saveLocation: return \.lastSaveDirectory
        case .pinHistory(editable: true): return \.pinHistoryDirectory
        default: return nil
        }
    }

    var body: some View {
        let url = self.url
        let path = Text(OutputService.displayPath(for: url))
            .font(.system(size: 12.5, design: .monospaced))
            .foregroundStyle(MagpiePalette(colorScheme: colorScheme).inkMono)
        HStack(spacing: 6) {
            if let pathWidth {
                path.lineLimit(1).truncationMode(.middle).frame(maxWidth: pathWidth, alignment: .trailing)
            } else {
                path
            }
            if !searching || !isSaveLocation {
                MagpieCopyButton(value: url.path)
                MagpieTextAction(L10n.tr("打开", "Open", in: lang)) { open(url) }
            }
            if let editablePath {
                MagpieTextAction(L10n.tr("更改…", "Change…", in: lang)) {
                    let initial = isSaveLocation ? url : url.deletingLastPathComponent()
                    if let chosen = OutputService.chooseSaveDirectory(initial: initial) {
                        app.editSetting(editablePath) { $0 = chosen.path }
                    }
                }
                if !isSaveLocation && app.config[keyPath: editablePath] != nil {
                    MagpieTextAction(L10n.tr("恢复默认", "Restore Default", in: lang)) {
                        app.editSetting(editablePath) { $0 = nil }
                    }
                }
            }
        }
    }

    private var isSaveLocation: Bool {
        if case .saveLocation = directory { return true }
        return false
    }

    private func open(_ url: URL) {
        if case .pinHistory = directory {
            do {
                try ClosedPinHistory.ensureHistoryRootExists(url)
            } catch {
                ToastHUD.show(L10n.tr("无法打开贴图历史目录", "Could not open the pin history directory", in: lang), kind: .warning)
                return
            }
        } else if !searching {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        NSWorkspace.shared.open(url)
    }
}
