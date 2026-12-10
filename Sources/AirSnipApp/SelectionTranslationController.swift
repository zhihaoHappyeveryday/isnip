import AppKit
import ApplicationServices
import SwiftUI
import AirSnipCore

enum SelectedTextService {
    enum SelectionError: LocalizedError {
        case permissionRequired
        case slow
        case noSelection

        var errorDescription: String? {
            switch self {
            case .permissionRequired:
                return L10n.tr(
                    "请在「系统设置 → 隐私与安全性 → 辅助功能」中允许 iSnip 读取选中文字。",
                    "Please allow iSnip to read selected text in System Settings → Privacy & Security → Accessibility."
                )
            case .slow:
                return L10n.tr("目标软件响应慢，可改用截图翻译", "This app is slow to respond. Try Capture & Translate.")
            case .noSelection:
                return L10n.tr(
                    "未读取到选中文字；请先选中文字，或使用「截图翻译」。",
                    "No selected text found; select text first or use Capture & Translate."
                )
            }
        }
    }

    @discardableResult
    static func requestAccess() -> Bool {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    typealias Attribute = (CFTypeRef, String, CFTypeRef?, Float) throws -> CFTypeRef?

    static func readSelection(processID: pid_t, deadline: TimeInterval) throws -> String {
        guard AXIsProcessTrusted() else { throw SelectionError.permissionRequired }
        guard processID != ProcessInfo.processInfo.processIdentifier else { throw SelectionError.noSelection }
        let now = { ProcessInfo.processInfo.systemUptime }
        let remaining = Float(deadline - now())
        guard remaining > 0 else { throw SelectionError.slow }
        let app = AXUIElementCreateApplication(processID)
        let isElement = { CFGetTypeID($0 as CFTypeRef) == AXUIElementGetTypeID() }
        guard let focused = try attribute(app, kAXFocusedUIElementAttribute, nil, remaining),
              isElement(focused) else { throw SelectionError.noSelection }
        return try text(focused: focused, deadline: deadline, now: now, isElement: isElement, attribute: attribute)
    }

    private static func attribute(_ node: CFTypeRef, _ key: String, _ argument: CFTypeRef?,
                                  _ remaining: Float) throws -> CFTypeRef? {
        let element = unsafeBitCast(node, to: AXUIElement.self)
        // A zero AX timeout restores the system default; never issue that call.
        guard remaining > 0 else { throw SelectionError.slow }
        switch AXUIElementSetMessagingTimeout(element, remaining) {
        case .success: break
        case .apiDisabled: throw SelectionError.permissionRequired
        case .cannotComplete: throw SelectionError.slow
        default: throw SelectionError.noSelection
        }
        var value: CFTypeRef?
        let error: AXError
        if let argument {
            error = AXUIElementCopyParameterizedAttributeValue(element, key as CFString, argument, &value)
        } else {
            error = AXUIElementCopyAttributeValue(element, key as CFString, &value)
        }
        switch error {
        case .success: return value
        case .attributeUnsupported, .parameterizedAttributeUnsupported, .noValue: return nil
        case .apiDisabled: throw SelectionError.permissionRequired
        case .cannotComplete: throw SelectionError.slow
        default: throw SelectionError.noSelection
        }
    }

    static func text(focused: CFTypeRef, deadline: TimeInterval, now: () -> TimeInterval,
                     isElement: (CFTypeRef) -> Bool, attribute: Attribute) throws -> String {
        func get(_ node: CFTypeRef, _ key: String, _ argument: CFTypeRef? = nil) throws -> CFTypeRef? {
            let remaining = Float(deadline - now())
            guard remaining > 0 else { throw SelectionError.slow }
            return try attribute(node, key, argument, remaining)
        }
        func trimmed(_ text: String) -> String? {
            let selected = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return selected.isEmpty ? nil : selected
        }
        var node = focused
        var verified: [CFTypeRef] = []
        // A child may expose selected text for its owning secure input. Authenticate the
        // ancestry before touching either the plain selection or its range.
        for _ in 0..<6 {
            guard let role = try get(node, kAXRoleAttribute) as? String,
                  role != kAXSecureTextFieldSubrole else { throw SelectionError.noSelection }
            if let value = try get(node, kAXSubroleAttribute) {
                guard let subrole = value as? String, subrole != kAXSecureTextFieldSubrole else { throw SelectionError.noSelection }
            }
            verified.append(node)
            if [kAXTextFieldRole, kAXTextAreaRole, kAXWindowRole, kAXApplicationRole, "AXWebArea"].contains(role) { break }
            guard let parent = try get(node, kAXParentAttribute), isElement(parent), verified.count < 6 else {
                throw SelectionError.noSelection
            }
            node = parent
        }
        for element in verified {
            if let value = try get(element, kAXSelectedTextAttribute) {
                guard let text = value as? String else { throw SelectionError.noSelection }
                if let selected = trimmed(text) { return selected }
            }
            if let range = try get(element, kAXSelectedTextRangeAttribute) {
                guard CFGetTypeID(range) == AXValueGetTypeID() else { throw SelectionError.noSelection }
                let value = unsafeBitCast(range, to: AXValue.self)
                var selection = CFRange()
                guard AXValueGetType(value) == .cfRange, AXValueGetValue(value, .cfRange, &selection) else { throw SelectionError.noSelection }
                if selection.location >= 0, selection.length > 0,
                   let text = try get(element, kAXStringForRangeParameterizedAttribute, value) as? String,
                   let selected = trimmed(text) {
                    return selected
                }
            }
        }
        throw SelectionError.noSelection
    }
}

@MainActor
final class SelectionReadLane {
    var now = { ProcessInfo.processInfo.systemUptime }
    var schedule: FeedbackScheduler = scheduleFeedback
    var read: (pid_t, TimeInterval) async throws -> String = { pid, deadline in
        try await Task.detached { try SelectedTextService.readSelection(processID: pid, deadline: deadline) }.value
    }

    private struct Request {
        let id = UUID()
        let pid: pid_t
        let deadline: TimeInterval
        let passive: Bool
        let complete: (Result<String, Error>) -> Void
    }
    private var current: Request?
    private var busy = false
    private var stopTimer: (@MainActor () -> Void)?

    func cancel(passiveOnly: Bool = false) {
        guard !passiveOnly || current?.passive == true else { return }
        stopTimer?()
        stopTimer = nil
        current = nil
    }

    func submit(_ pid: pid_t, passive: Bool, complete: @escaping (Result<String, Error>) -> Void) {
        if passive, current?.passive == false { return }
        cancel()
        let request = Request(pid: pid, deadline: now() + 0.5, passive: passive, complete: complete)
        current = request
        stopTimer = schedule(0.5) { [weak self, id = request.id] in
            self?.finish(id, .failure(SelectedTextService.SelectionError.slow))
        }
        pump()
    }

    private func finish(_ id: UUID, _ result: Result<String, Error>) {
        guard let request = current, request.id == id else { return }
        cancel()
        request.complete(now() >= request.deadline ? .failure(SelectedTextService.SelectionError.slow) : result)
    }

    private func pump() {
        guard !busy, let request = current else { return }
        guard now() < request.deadline else { finish(request.id, .failure(SelectedTextService.SelectionError.slow)); return }
        busy = true
        Task { [id = request.id, pid = request.pid, deadline = request.deadline] in
            let result: Result<String, Error>
            do { result = .success(try await read(pid, deadline)) } catch { result = .failure(error) }
            busy = false
            finish(id, result)
            pump()
        }
    }
}

@MainActor
final class SelectionTranslationController {
    let reads = SelectionReadLane()
    var frontPID = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    var onTranslate: ((String, NSPoint) -> Void)?
    var canShowButton: (() -> Bool)?
    private var monitor: Any?
    private var selectionTask: Task<Void, Never>?
    private var mouseDownPoint: NSPoint?
    private var panel: NSPanel?
    private(set) var selectedText = ""
    private(set) var selectedProcessID: pid_t?

    func clearButton() {
        selectionTask?.cancel()
        selectionTask = nil
        reads.cancel(passiveOnly: true)
        selectedText = ""
        selectedProcessID = nil
        mouseDownPoint = nil
        panel?.orderOut(nil)
    }

    func setEnabled(_ enabled: Bool) {
        clearButton()
        if !enabled { reads.cancel() }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard enabled else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .keyDown, .scrollWheel]) { [weak self] event in
            MainActor.assumeIsolated { self?.handleMouse(event) }
        }
    }

    private func handleMouse(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            clearButton()
            mouseDownPoint = NSEvent.mouseLocation
            return
        case .leftMouseUp:
            break
        default:
            clearButton()
            return
        }
        guard let start = mouseDownPoint else { return }
        mouseDownPoint = nil
        let end = NSEvent.mouseLocation
        guard hypot(end.x - start.x, end.y - start.y) >= 4 || event.clickCount >= 2,
              AXIsProcessTrusted(), canShowButton?() != false,
              let app = NSWorkspace.shared.frontmostApplication else { return }
        let pid = app.processIdentifier
        selectionTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self, self.canPresentSelection(from: pid) else { return }
            self.offerSelection(pid: pid, near: end)
        }
    }

    func offerSelection(pid: pid_t, near point: NSPoint) {
        reads.submit(pid, passive: true) { [weak self] result in
            guard let self, self.canPresentSelection(from: pid),
                  case .success(let text) = result else { return }
            self.selectedText = text
            self.selectedProcessID = pid
            self.showButton(near: point)
        }
    }

    func refreshLanguage() {
        clearButton()
        panel = nil
    }

    private func showButton(near point: NSPoint) {
        let isEn = L10n.current.isEnglish
        let size = NSSize(width: isEn ? 88 : 74, height: 30)
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
        guard let bounds = screen?.visibleFrame else { return }
        let frame = NSRect(
            x: max(bounds.minX + 6, min(point.x + 10, bounds.maxX - size.width - 6)),
            y: max(bounds.minY + 6, min(point.y - size.height - 8, bounds.maxY - size.height - 6)),
            width: size.width, height: size.height
        )
        if panel == nil {
            let bubble = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            bubble.hidesOnDeactivate = false
            bubble.level = .floating
            bubble.isOpaque = false
            bubble.backgroundColor = .clear
            bubble.hasShadow = true
            bubble.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let root = SelectionTranslatePillView { [weak self] in
                self?.translateSelection()
            }
            let host = FirstMouseHostingView(rootView: root)
            host.frame = NSRect(origin: .zero, size: size)
            bubble.contentView = host
            panel = bubble
        }
        panel?.setFrame(frame, display: true)
        panel?.orderFrontRegardless()
    }

    func translateSelection() {
        defer { clearButton() }
        guard !selectedText.isEmpty, canPresentSelection(from: selectedProcessID) else { return }
        onTranslate?(selectedText, NSEvent.mouseLocation)
    }
    private func canPresentSelection(from pid: pid_t?) -> Bool {
        frontPID() == pid && canShowButton?() != false
    }

}

private struct SelectionTranslatePillView: View {
    @Environment(\.colorScheme) private var colorScheme
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "character.bubble")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(p.inkPrimary)
                Text(L10n.tr("翻译", "Translate"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(p.inkPrimary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isHovered ? p.segmentedTrack : p.cardBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(p.cardBorder, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(L10n.tr("翻译选中文字", "Translate Selected Text"))
        .accessibilityLabel(L10n.tr("翻译选中文字", "Translate Selected Text"))
    }
}
