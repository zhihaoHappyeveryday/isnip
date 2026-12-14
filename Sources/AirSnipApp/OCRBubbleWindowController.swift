import AppKit
import SwiftUI
import NaturalLanguage
import Translation
import AirSnipCore
import os

struct TextTranslationRequest: Equatable {
    let id = UUID()
    let text: String
    let sourceLanguage: String
    let targetLanguage: String

    var isIdentity: Bool { sourceLanguage == targetLanguage && sourceLanguage != "auto" && sourceLanguage != "zh" }

    init(text: String, sourceLanguage: String, targetLanguage: String) {
        self.text = text
        self.targetLanguage = targetLanguage
        if sourceLanguage == "auto" {
            let prose = String(text.unicodeScalars.prefix(2048)).replacingOccurrences(
                of: #"https?://[^\s<>()\[\]，。；！？、]+|(?:[A-Za-z0-9_.~:+-]*[/\\])+[A-Za-z0-9_.~:@%+?=&#!-]*"#,
                with: " ", options: .regularExpression
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            self.sourceLanguage = NLLanguageRecognizer.dominantLanguage(for: prose)?.rawValue ?? "auto"
        } else {
            self.sourceLanguage = sourceLanguage
        }
    }
}

final class KeyableBubblePanel: NSPanel {
    var onEscape: (() -> Void)?
    var copyFullResult: (() -> Bool)?
    var onSelectionCopied: (() -> Void)?
    private var selectionCopy: (item: NSMenuItem, selection: String, version: Int)?
    fileprivate var selectionCopyToast: ToastHUD.Presentation?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if key == "c" {
            if flags == [.command, .shift], copyFullResult?() == true { return true }
            if flags == .command, isKeyWindow {
                let target = NSApp.target(forAction: #selector(NSText.copy(_:)))
                if target == nil || (target as? NSTextView)?.selectedRange().length == 0 { return true }
            }
        }
        // The read-only translation can otherwise fall through to the window's source-text history.
        if key == "z", flags == .command || flags == [.command, .shift],
           let editor = firstResponder as? NSTextView, !editor.isEditable { return true }
        return super.performKeyEquivalent(with: event)
    }

    func observeSelectionCopies() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(willSendMenuAction), name: NSMenu.willSendActionNotification, object: nil)
        center.addObserver(self, selector: #selector(didSendMenuAction), name: NSMenu.didSendActionNotification, object: nil)
    }

    @objc private func willSendMenuAction(_ note: Notification) {
        selectionCopy = nil
        guard isVisible, let item = note.userInfo?["MenuItem"] as? NSMenuItem,
              item.action == #selector(NSText.copy(_:)),
              let editor = NSApp.target(forAction: #selector(NSText.copy(_:)), to: item.target, from: item) as? NSTextView,
              editor.window === self, editor.selectedRange().length > 0 else { return }
        let selection = (editor.string as NSString).substring(with: editor.selectedRange())
        selectionCopy = (item, selection, NSPasteboard.general.changeCount)
    }

    @objc private func didSendMenuAction(_ note: Notification) {
        guard let copy = selectionCopy, note.userInfo?["MenuItem"] as? NSMenuItem === copy.item else { return }
        selectionCopy = nil
        let board = NSPasteboard.general
        guard board.changeCount != copy.version,
              board.string(forType: .string)?.utf16.elementsEqual(copy.selection.utf16) == true else { return }
        onSelectionCopied?()
    }

    fileprivate func retireSelectionCopyToast() {
        guard let toast = selectionCopyToast else { return }
        selectionCopyToast = nil
        ToastHUD.dismiss(toast)
    }

    override func resignKey() {
        super.resignKey()
        retireSelectionCopyToast()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func close() { onEscape?(); super.close() }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

@MainActor
public final class OCRBubbleManager: ObservableObject {
    @Published public var text: String = "" {
        didSet {
            if oldValue != text {
                copiedFeedback = false
                clearTranslation()
            }
        }
    }
    @Published public var barcodes: [String] = []
    @Published public var isRecognizing: Bool = false
    @Published public var errorMessage: String?
    @Published private(set) var recognitionPhase: OCRRecovery.Phase = .healthy
    @Published private(set) var storageAdvice: OCRStorageAdvice?
    @Published private(set) var feedbackID: UUID?
    private var diagnosticSummary: String?
    private var confirmingRestart = false
    var restart: () -> Void = { ScreenCaptureService.relaunchApplication(extraArguments: []) }
    var confirmRestart: (AppLanguage) -> Bool = { language in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.tr("重新启动 iSnip？", "Restart iSnip?", in: language)
        alert.informativeText = L10n.tr("未保存的截图可能丢失。请先保存，再重新启动。",
                                        "Unsaved screenshots may be lost. Save them before restarting.", in: language)
        alert.addButton(withTitle: L10n.tr("取消", "Cancel", in: language))
        alert.addButton(withTitle: L10n.tr("重新启动 iSnip", "Restart iSnip", in: language))
        return alert.runModal() == .alertSecondButtonReturn
    }
    @Published public var sourceImage: CGImage?
    @Published public var isPinnedOnTop: Bool = true {
        didSet {
            panel?.level = isPinnedOnTop ? .floating : .normal
        }
    }
    @Published public var autoCopy: Bool = false {
        didSet {
            guard !suppressCallback else { return }
            onConfigChanged?(selectedLanguage, autoCopy, mergeLineBreaks)
        }
    }
    @Published public var mergeLineBreaks: Bool = false {
        didSet {
            guard !suppressCallback else { return }
            applyLineBreakModeAfterToggle()
            onConfigChanged?(selectedLanguage, autoCopy, mergeLineBreaks)
        }
    }
    @Published public var selectedLanguage: String = "auto" {
        didSet {
            guard !suppressCallback, oldValue != selectedLanguage else { return }
            onConfigChanged?(selectedLanguage, autoCopy, mergeLineBreaks)
            rerunRecognitionIfPossible()
        }
    }
    @Published public var appLanguage: AppLanguage = .system
    @Published public var copiedFeedback: Bool = false
    @Published public private(set) var copiedTranslationFeedback = false
    @Published private(set) var translationRequest: TextTranslationRequest?
    @Published public private(set) var isTranslationVisible = false
    @Published public private(set) var isTranslating = false
    @Published public private(set) var translatedText = ""
    @Published public private(set) var translationError: String?
    @Published public var translationSourceLanguage = "auto" {
        didSet {
            if !suppressCallback, oldValue != translationSourceLanguage, isTranslationVisible { requestTranslation() }
        }
    }
    @Published public var translationTargetLanguage = "zh-Hans" {
        didSet {
            guard !suppressCallback, oldValue != translationTargetLanguage else { return }
            onTranslationTargetChanged?(translationTargetLanguage)
            if isTranslationVisible { requestTranslation() }
        }
    }

    private var rawRecognizedText: String = ""
    private var paragraphRecognizedText: String = ""
    private var detectBarcodesEnabled: Bool = true
    private var suppressCallback: Bool = false
    private var translateAfterRecognition = false
    private let recognizeImage: OCRRecovery.MainRecognition
    private let recovery: OCRRecovery
    private var attemptID: UUID?
    let usesSystemTranslation: Bool
    static let sourceLanguages = TranslationConfig.languageOptions + [(tag: "zh-Hant", label: "繁體中文")]
    private let writeText: (String) -> Bool

    private var recognitionDisplayID: CGDirectDisplayID?
    private var copyDisplayID: CGDirectDisplayID? {
        panel?.isVisible == true ? panel?.screen?.captureID : recognitionDisplayID
    }
    private var panel: KeyableBubblePanel?
    private static let timing = OSSignposter(subsystem: "io.zzusec.airsnip", category: "OCR")
    private var recognitionTask: Task<Void, Never>?
    private var recognitionProgressTask: Task<Void, Never>?
    private var recognitionProgressToast: ToastHUD.Presentation?
    private var storageToast: ToastHUD.Presentation?
    private var copyFeedbackTask: Task<Void, Never>?
    var showCompletionToast = true {
        didSet { if !showCompletionToast { panel?.retireSelectionCopyToast() } }
    }
    var closeAfterCopy = true
    public var onConfigChanged: ((_ language: String, _ autoCopy: Bool, _ mergeLineBreaks: Bool) -> Void)?
    public var onTranslationTargetChanged: ((String) -> Void)?

    public convenience init() {
        self.init(recognizeImage: LocalVisionOCR.recognizeInBackground, writeText: {
            OutputService.copyStringToClipboard($0)
        }, usesSystemTranslation: true)
    }

    init(
        recognizeImage: @escaping OCRRecovery.MainRecognition,
        writeText: @escaping (String) -> Bool, usesSystemTranslation: Bool = false, recovery: OCRRecovery? = nil
    ) {
        self.recovery = recovery ?? OCRRecovery(verification: OCRVerification()) { image, attempt in
            try await OCRWorker.run(image, attempt: attempt)
        }
        self.usesSystemTranslation = usesSystemTranslation
        self.recognizeImage = recognizeImage
        self.writeText = writeText
    }

    public func recognizeAndPresent(
        rawSelectionImage: CGImage,
        anchorScreenPoint: NSPoint?,
        config: AirSnipConfig,
        translateOnCompletion: Bool = false,
        sourceDisplayID: CGDirectDisplayID? = nil,
        request: UUID? = nil
    ) {
        guard adoptResult(request) else { return }
        recognitionDisplayID = sourceDisplayID ?? anchorScreenPoint.flatMap { point in
            NSScreen.screens.first { $0.frame.contains(point) }?.captureID
        }
        applyConfig(config, forOCR: true)
        self.translateAfterRecognition = translateOnCompletion
        self.isTranslationVisible = translateOnCompletion
        clearTranslation()

        self.sourceImage = rawSelectionImage
        self.text = ""
        self.copiedFeedback = false
        let showPanel: () -> Void = { [weak self, theme = config.theme] in
            self?.ensurePanel(near: anchorScreenPoint, theme: theme)
        }
        if autoCopy && shouldCloseAfterCopy {
            panel?.orderOut(nil)
            startRecognition(on: rawSelectionImage, showFallbackPanel: showPanel)
        } else {
            showPanel()
            startRecognition(on: rawSelectionImage)
        }
    }

    public func presentSelectedText(_ selectedText: String, anchorScreenPoint: NSPoint?, config: AirSnipConfig, request: UUID? = nil) {
        guard adoptResult(request, selection: true) else { return }
        recognitionDisplayID = nil
        cancelRecognition()
        applyConfig(config, forOCR: false)
        sourceImage = nil
        isRecognizing = false
        errorMessage = nil
        barcodes = []
        copiedFeedback = false
        copiedTranslationFeedback = false
        text = selectedText
        isTranslationVisible = true
        ensurePanel(near: anchorScreenPoint, theme: config.theme)
        requestTranslation()
    }

    private func adoptResult(_ request: UUID?, selection: Bool = false) -> Bool {
        if let request { return request == resultID }
        beginResult(selection: selection)
        return true
    }

    private func applyConfig(_ config: AirSnipConfig, forOCR: Bool) {
        suppressCallback = true
        appLanguage = config.language
        showCompletionToast = config.showCompletionToast
        if forOCR {
            autoCopy = config.ocr.autoCopy
            closeAfterCopy = config.ocr.closeAfterCopy
            mergeLineBreaks = config.ocr.mergeLineBreaks
            selectedLanguage = config.ocr.language
            detectBarcodesEnabled = config.ocr.detectBarcodes
        }
        translationTargetLanguage = config.translation.targetLanguage
        translationSourceLanguage = "auto"
        suppressCallback = false
    }

    public func rerunRecognitionIfPossible() {
        guard let img = sourceImage else { return }
        startRecognition(on: img)
    }

    var lowStorageNotice: String? {
        guard storageAdvice == .low, !isRecognizing, errorMessage == nil, sourceImage != nil else { return nil }
        return L10n.tr("存储空间偏低，建议释放空间，避免影响后续文字识别。",
                       "Storage is low. Free up space to keep text recognition working.", in: appLanguage)
    }

    var canCopyDiagnostics: Bool {
        diagnosticSummary != nil && !isRecognizing && (errorMessage != nil || storageAdvice != nil)
    }

    func copyDiagnostics(for action: UUID) {
        guard feedbackID == action, canCopyDiagnostics, let diagnosticSummary,
              writeResult(diagnosticSummary), feedbackID == action else { return }
        if showCompletionToast {
            ToastHUD.show(L10n.tr("已复制诊断信息", "Diagnostics copied", in: appLanguage), kind: .success, above: panel)
        }
    }

    var canRestartOCR: Bool {
        if isRecognizing { return recognitionPhase == .rescuing(slow: true) }
        return recognitionPhase == .unavailable && storageAdvice == nil && errorMessage != nil
    }

    func restartOCR(for action: UUID) {
        guard !confirmingRestart, feedbackID == action, canRestartOCR else { return }
        confirmingRestart = true
        defer { confirmingRestart = false }
        guard confirmRestart(appLanguage), feedbackID == action, canRestartOCR else { return }
        let pending = recognitionTask
        dismiss()
        let revoked = resultID
        Task { [weak self] in
            await pending?.value
            guard let self, resultID == revoked else { return }
            restart()
        }
    }

    func retryRecognition() {
        guard let sourceImage, !isRecognizing else { return }
        startRecognition(on: sourceImage, manual: true)
    }

    private func startRecognition(on image: CGImage, manual: Bool = false, showFallbackPanel: (() -> Void)? = nil) {
        panel?.retireSelectionCopyToast()
        let interval = Self.timing.beginInterval("OCR request to result", id: Self.timing.makeSignpostID())
        cancelRecognition()
        self.isRecognizing = true
        self.errorMessage = nil
        self.text = ""
        self.barcodes = []
        self.rawRecognizedText = ""
        self.paragraphRecognizedText = ""

        let profile = OCRProfile(language: selectedLanguage, detectBarcodes: detectBarcodesEnabled)
        let recognizeImage = recognizeImage
        let recovery = recovery
        let attempt = OCRAttempt(resultID: resultID, profile: profile, manual: manual)
        attemptID = attempt.id
        feedbackID = attempt.id
        let current = { [weak self] in
            !Task.isCancelled && self?.resultID == attempt.resultID && self?.attemptID == attempt.id
        }

        if showFallbackPanel != nil {
            recognitionProgressTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, current(), let self else { return }
                self.recognitionProgressToast = ToastHUD.show(
                    L10n.tr("正在识别", "Recognizing Text", in: self.appLanguage),
                    kind: .information, detail: L10n.tr("点击取消", "Click to cancel", in: self.appLanguage),
                    duration: .infinity, sourceDisplayID: self.recognitionDisplayID,
                    onClick: { [weak self] in if current() { self?.dismiss() } }
                )
            }
        }

        recognitionTask = Task { [weak self] in
            defer { Self.timing.endInterval("OCR request to result", interval) }
            let recognition: Result<OCRRecognitionResult, Error>
            // Delay route and cooldown changes until this window accepts the outcome.
            var commit: (() -> Void)?
            do {
                let result = try await recovery.recognize(image, attempt: attempt, main: recognizeImage, current: current,
                                                          settle: { commit = $0 }) { [weak self] phase in
                    guard current(), let self else { return }
                    self.recognitionPhase = phase
                    guard current() else { return }
                    if phase == .rescuing(slow: false) {
                        self.stopRecognitionProgress()
                        showFallbackPanel?()
                    }
                }
                recognition = .success(result)
            } catch { recognition = .failure(error) }
            guard current(), let self else { return }
            defer {
                if current() {
                    commit?()
                    self.attemptID = nil
                    self.recognitionTask = nil
                }
            }
            self.stopRecognitionProgress()
            self.diagnosticSummary = attempt.diagnostics.summary
            self.feedbackID = UUID()
            guard current() else { return }
            self.isRecognizing = false
            // Published changes and pasteboard callbacks can synchronously replace the result.
            guard current() else { return }
            switch recognition {
            case .success(let result):
                if attempt.diagnostics.volume?.isLow == true {
                    self.storageAdvice = .low
                    guard current() else { return }
                }
                self.barcodes = result.barcodes
                guard current() else { return }
                self.rawRecognizedText = result.rawText
                self.paragraphRecognizedText = result.paragraphText

                guard !result.isEmpty else {
                    self.errorMessage = L10n.tr("未识别到文字", "No text detected", in: self.appLanguage)
                    if current() { showFallbackPanel?() }
                    return
                }

                let chosen: String
                if !result.hasText {
                    chosen = result.barcodes.joined(separator: "\n")
                    self.rawRecognizedText = chosen
                    self.paragraphRecognizedText = chosen
                } else {
                    chosen = self.mergeLineBreaks ? result.paragraphText : result.rawText
                }
                self.text = chosen
                guard current() else { return }
                commit?()
                commit = nil
                let closePanel = showFallbackPanel != nil || self.shouldCloseAfterCopy
                let copied = self.autoCopy && self.copyOriginalText(chosen, closePanel: closePanel)
                guard current(), !(copied && closePanel) else { return }
                showFallbackPanel?()
                if current(), result.hasText, self.translateAfterRecognition { self.requestTranslation() }
            case .failure(let error):
                if error is CancellationError { return }
                if let fallback = error as? OCRRecovery.CodesOnly {
                    self.showRecognitionFailure(fallback.failure, current: current)
                    guard current() else { return }
                    self.barcodes = fallback.codes
                    guard current() else { return }
                    self.errorMessage = L10n.tr("文字识别服务异常，已仅识别二维码",
                                                "Text recognition unavailable. Only QR codes were detected.", in: self.appLanguage)
                    if current(), self.autoCopy {
                        self.copyOriginalText(fallback.codes.joined(separator: "\n"), closePanel: false)
                    }
                } else {
                    self.showRecognitionFailure(error, current: current)
                }
                if current() { showFallbackPanel?() }
            }
        }
    }

    private func showRecognitionFailure(_ error: Error, current: () -> Bool) {
        if let failure = error as? OCRRecovery.Failure {
            storageAdvice = failure.volume.advice(writeFailed: failure.reason == .outOfSpace)
            guard current() else { return }
            if let storageAdvice {
                errorMessage = storageAdvice.message(in: appLanguage)
            } else if failure.reason == .limit {
                errorMessage = L10n.tr("图片或识别结果过大，请缩小选区后重试。",
                                       "The image or result is too large. Try a smaller selection.", in: appLanguage)
            } else {
                errorMessage = L10n.tr("系统文字识别服务异常。请先保存未完成的截图，再重新启动 iSnip。",
                                       "Text recognition is unavailable. Save unfinished screenshots and restart iSnip.", in: appLanguage)
            }
        } else if OCRIssue.classify(error) == .image {
            errorMessage = L10n.tr("无法读取识别图片，请重新截图或选择其他图片。",
                                   "Cannot read the image. Capture again or select a different image.", in: appLanguage)
        } else {
            errorMessage = L10n.tr("识别失败，请重试或选择其他图片。", "OCR failed. Retry or choose a different image.", in: appLanguage)
        }
    }

    private func cancelRecognition() {
        attemptID = nil
        feedbackID = nil
        diagnosticSummary = nil
        recognitionPhase = .healthy
        storageAdvice = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        stopRecognitionProgress()
    }

    private func stopRecognitionProgress() {
        recognitionProgressTask?.cancel()
        recognitionProgressTask = nil
        if let recognitionProgressToast {
            ToastHUD.dismiss(recognitionProgressToast)
            self.recognitionProgressToast = nil
        }
    }

    private func applyLineBreakModeAfterToggle() {
        guard !rawRecognizedText.isEmpty else { return }
        if mergeLineBreaks {
            text = text == rawRecognizedText ? paragraphRecognizedText : OCRLinesJoiner.mergeWrappedParagraphs(text)
        } else if text == paragraphRecognizedText {
            text = rawRecognizedText
        }
    }

    public func copyCurrentText() {
        guard !text.isEmpty else { return }
        copyOriginalText(text, closePanel: shouldCloseAfterCopy)
    }

    fileprivate var hasSourceText: Bool {
        !isRecognizing && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    fileprivate var canCopyFullResult: Bool {
        isTranslationVisible ? !isTranslating && !translatedText.isEmpty : hasSourceText
    }

    @discardableResult
    fileprivate func copyFullResult() -> Bool {
        guard canCopyFullResult else { return false }
        if isTranslationVisible { copyTranslation() } else { copyCurrentText() }
        return true
    }

    private var shouldCloseAfterCopy: Bool {
        closeAfterCopy && !isTranslationVisible
    }

    @discardableResult
    private func copyOriginalText(_ text: String, closePanel: Bool) -> Bool {
        let source = copyDisplayID
        let request = resultID
        let attempt = attemptID
        let written = writeText(text)
        guard request == resultID, attempt == attemptID else { return written }
        guard written else {
            ToastHUD.show(L10n.tr("无法复制识别结果", "Could Not Copy OCR Result", in: appLanguage), kind: .warning)
            return false
        }
        if closePanel {
            let notice = lowStorageNotice
            let summary = diagnosticSummary
            dismiss()
            if let notice, let summary {
                showStorageNotice(notice, summary: summary, source: source)
            } else if showCompletionToast {
                ToastHUD.show(L10n.tr("已复制", "Copied", in: appLanguage), kind: .success, sourceDisplayID: source)
            }
        } else {
            triggerCopiedFeedback()
        }
        return true
    }

    // A hidden result closes normally. Only the redacted summary lives until the toast ends.
    private func showStorageNotice(_ notice: String, summary: String, source: CGDirectDisplayID?) {
        let request = resultID
        let title = showCompletionToast ? L10n.tr("已复制 · 存储空间偏低", "Copied · Low Storage", in: appLanguage) : notice
        let detail = L10n.tr("点击复制诊断信息", "Click to Copy Diagnostics", in: appLanguage)
        storageToast = ToastHUD.show(title, kind: .information, detail: detail, sourceDisplayID: source, onClick: { [weak self] in
            guard let self, resultID == request, let storageToast else { return }
            ToastHUD.dismiss(storageToast)
            guard resultID == request, writeResult(summary), resultID == request, showCompletionToast else { return }
            ToastHUD.show(L10n.tr("已复制诊断信息", "Diagnostics copied", in: appLanguage), kind: .success, sourceDisplayID: source)
        }, onEnd: { [weak self] presentation in
            if self?.storageToast == presentation { self?.storageToast = nil }
        })
    }

    @discardableResult
    public func copyBarcode(_ payload: String) -> Bool {
        let source = copyDisplayID
        guard writeResult(payload) else { return false }
        if showCompletionToast {
            ToastHUD.show(L10n.tr("已复制", "Copied", in: appLanguage), kind: .success, sourceDisplayID: source)
        }
        return true
    }

    private func writeResult(_ value: String) -> Bool {
        guard writeText(value) else {
            ToastHUD.show(L10n.tr("复制失败，可重试", "Could not copy. Try again.", in: appLanguage), kind: .warning)
            return false
        }
        return true
    }

    private func clearTranslation() {
        translationRequest = nil
        translatedText = ""
        copiedTranslationFeedback = false
        translationError = nil
        isTranslating = false
    }

    public func requestTranslation() {
        panel?.retireSelectionCopyToast()
        let wasVisible = isTranslationVisible
        clearTranslation()
        isTranslationVisible = true
        if sourceImage != nil { translateAfterRecognition = true }
        panel?.minSize = NSSize(width: 400, height: 350)
        if !wasVisible, let panel {
            var frame = panel.frame
            let bounds = (panel.screen ?? NSScreen.main)?.visibleFrame ?? frame
            frame.size.width = max(400, frame.width)
            frame.size.height = min(max(frame.height, preferredPanelHeight), bounds.height - 24)
            frame.origin.x = max(bounds.minX + 12, min(frame.origin.x, bounds.maxX - frame.width - 12))
            frame.origin.y = max(bounds.minY + 12, min(panel.frame.maxY - frame.height, bounds.maxY - frame.height - 12))
            panel.setFrame(frame, display: true)
        }
        guard #available(macOS 15.0, *) else {
            translationError = L10n.tr("系统翻译需要 macOS 15 或更新版本。", "System Translation requires macOS 15 or later.", in: appLanguage)
            return
        }
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !isRecognizing else { return }
        isTranslating = true
        let request = TextTranslationRequest(
            text: input,
            sourceLanguage: translationSourceLanguage,
            targetLanguage: translationTargetLanguage
        )
        translationRequest = request
        if request.isIdentity {
            translatedText = request.text
            isTranslating = false
        }
    }

    @available(macOS 15.0, *)
    func translate(_ request: TextTranslationRequest, using session: TranslationSession) async {
        await translate(request, available: { from, to in
            let availability = LanguageAvailability()
            return await availability.status(from: Locale.Language(identifier: from),
                                             to: Locale.Language(identifier: to)) != .unsupported
        }, perform: { try await session.translate($0).targetText })
    }

    @available(macOS 15.0, *)
    func translate(_ request: TextTranslationRequest,
                   available: (String, String) async -> Bool,
                   perform: (String) async throws -> String) async {
        guard !Task.isCancelled, translationRequest?.id == request.id else { return }
        do {
            let source = request.sourceLanguage
            let target = request.targetLanguage
            if request.isIdentity {
                translatedText = request.text
                isTranslating = false
                return
            }
            if source != "auto", !(await available(source, target)) {
                throw TranslationError.unsupportedLanguagePairing
            }
            guard !Task.isCancelled, translationRequest?.id == request.id else { return }
            let response = try await perform(request.text)
            guard !Task.isCancelled, translationRequest?.id == request.id else { return }
            translatedText = response
            isTranslating = false
        } catch {
            guard !Task.isCancelled, translationRequest?.id == request.id else { return }
            isTranslating = false
            switch error {
            case TranslationError.unableToIdentifyLanguage:
                translationError = L10n.tr(
                    "无法判断原文语言，请手动选择后重试。",
                    "Could not detect source language. Please select it manually and try again.",
                    in: appLanguage
                )
            case TranslationError.unsupportedLanguagePairing, TranslationError.unsupportedSourceLanguage, TranslationError.unsupportedTargetLanguage:
                translationError = L10n.tr(
                    "系统不支持这组语言，请更换原文语言或目标语言。",
                    "This language pair is not supported by macOS Translation.",
                    in: appLanguage
                )
            default:
                translationError = L10n.tr(
                    "翻译失败：\(error.localizedDescription)\n请检查网络或语言包后重试。",
                    "Translation failed: \(error.localizedDescription)\nPlease check your network or installed language packs.",
                    in: appLanguage
                )
            }
        }
    }

    public func copyTranslation() {
        guard !translatedText.isEmpty else { return }
        guard writeResult(translatedText) else { copiedTranslationFeedback = false; return }
        triggerCopiedFeedback(translation: true)
    }

    private func triggerCopiedFeedback(translation: Bool = false) {
        copyFeedbackTask?.cancel()
        copiedFeedback = !translation
        copiedTranslationFeedback = translation
        copyFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            self?.copiedFeedback = false
            self?.copiedTranslationFeedback = false
        }
    }

    private(set) var resultID = UUID()
    private var selectionResult = false
    private var fileTask: Task<Void, Never>?

    @discardableResult
    func beginResult(selection: Bool = false) -> UUID {
        dismiss()
        selectionResult = selection
        return resultID
    }

    func recognizeFile(_ url: URL?, config: AirSnipConfig,
                       decode: ((URL) async throws -> CGImage)? = nil) {
        guard let url else { return }
        let request = beginResult()
        // An open file can still be overwritten in place. Freeze its encoded bytes before yielding.
        let load: () async throws -> CGImage
        if let decode {
            load = { try await decode(url) }
        } else {
            let bytes = Result { try Data(contentsOf: url, options: .uncached) }
            load = { try await OCRFileImage.load(bytes.get()) }
        }
        fileTask = Task { [weak self] in
            defer { if self?.resultID == request { self?.fileTask = nil } }
            do {
                try Task.checkCancellation()
                let image = try await load()
                try Task.checkCancellation()
                self?.recognizeAndPresent(rawSelectionImage: image, anchorScreenPoint: nil, config: config, request: request)
            } catch {
                guard !Task.isCancelled, self?.resultID == request else { return }
                ToastHUD.show(L10n.tr("无法读取图片", "Unable to read image", in: config.language), kind: .warning)
            }
        }
    }

    func endSelectionResult() {
        if selectionResult { dismiss() }
    }

    public func dismiss() {
        resultID = UUID()
        if let storageToast { ToastHUD.dismiss(storageToast) }
        panel?.retireSelectionCopyToast()
        selectionResult = false
        fileTask?.cancel()
        fileTask = nil
        recognitionDisplayID = nil
        rawRecognizedText = ""
        paragraphRecognizedText = ""
        text = ""
        barcodes = []
        errorMessage = nil
        translateAfterRecognition = false
        isTranslationVisible = false
        cancelRecognition()
        isRecognizing = false
        copyFeedbackTask?.cancel()
        copyFeedbackTask = nil
        copiedFeedback = false
        clearTranslation()
        // Hidden TextEditor / translation views can still own a document and a session.
        // Retire their actions too: a late close from this panel cannot close its successor.
        panel?.onEscape = nil
        panel?.copyFullResult = nil
        panel?.onSelectionCopied = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        sourceImage = nil
    }

    var preferredPanelHeight: CGFloat {
        guard isTranslationVisible else { return 350 }
        let measured = (String(text.unicodeScalars.prefix(2048)) as NSString).boundingRect(
            with: NSSize(width: 392, height: 139),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: 15)]
        ).height
        return min(560, max(370, measured * 2 + 282))
    }

    // ponytail: 在鼠标旁放置并限制到可见屏幕；不引入独立的窗口布局系统。
    static func panelFrame(size: NSSize, near anchor: NSPoint?, visibleFrame: NSRect) -> NSRect {
        let bounds = visibleFrame.insetBy(dx: 12, dy: 12)
        let size = NSSize(width: min(size.width, bounds.width), height: min(size.height, bounds.height))
        var origin = NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2)
        if let anchor {
            origin.x = anchor.x + 16
            if origin.x + size.width > bounds.maxX { origin.x = anchor.x - size.width - 16 }
            origin.y = anchor.y - size.height - 16
            if origin.y < bounds.minY { origin.y = anchor.y + 16 }
        }
        origin.x = max(bounds.minX, min(origin.x, bounds.maxX - size.width))
        origin.y = max(bounds.minY, min(origin.y, bounds.maxY - size.height))
        return NSRect(origin: origin, size: size)
    }

    private func ensurePanel(near anchor: NSPoint?, theme: ThemeSetting) {
        let screen = anchor.flatMap { point in NSScreen.screens.first { $0.frame.contains(point) } }
            ?? NSScreen.main ?? NSScreen.screens.first
        let vis = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = Self.panelFrame(
            size: NSSize(width: isTranslationVisible ? 440 : 480, height: preferredPanelHeight),
            near: anchor, visibleFrame: vis
        )

        let minimum = isTranslationVisible ? NSSize(width: 400, height: 350) : NSSize(width: 380, height: 250)
        if let existing = panel {
            existing.minSize = minimum
            applyTheme(theme, to: existing)
            existing.setFrame(frame, display: true)
            revealPanel(existing)
            return
        }

        let newPanel = KeyableBubblePanel(
            contentRect: frame,
            styleMask: [.titled, .fullSizeContentView, .resizable],
            backing: .buffered,
            defer: false
        )
        newPanel.isReleasedWhenClosed = false
        newPanel.hidesOnDeactivate = false
        newPanel.isFloatingPanel = isPinnedOnTop
        newPanel.titleVisibility = .hidden
        newPanel.titlebarAppearsTransparent = true
        newPanel.standardWindowButton(.closeButton)?.isHidden = true
        newPanel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        newPanel.standardWindowButton(.zoomButton)?.isHidden = true
        newPanel.isMovableByWindowBackground = true
        newPanel.level = isPinnedOnTop ? .floating : .normal
        newPanel.minSize = minimum
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        newPanel.onEscape = { [weak self] in self?.dismiss() }
        newPanel.copyFullResult = { [weak self] in self?.copyFullResult() == true }
        newPanel.onSelectionCopied = { [weak self, weak newPanel] in
            guard let self, let newPanel, panel === newPanel, newPanel.isVisible, showCompletionToast else { return }
            newPanel.selectionCopyToast = ToastHUD.show(
                L10n.tr("已复制", "Copied", in: appLanguage), kind: .success,
                above: newPanel, sourceDisplayID: newPanel.screen?.captureID
            )
        }
        newPanel.observeSelectionCopies()
        applyTheme(theme, to: newPanel)

        newPanel.contentView = NSHostingView(rootView: OCRBubbleCardView(manager: self))
        newPanel.setFrame(frame, display: false)
        self.panel = newPanel

        revealPanel(newPanel)
    }

    private func revealPanel(_ window: KeyableBubblePanel) {
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        if isTranslationVisible { window.makeFirstResponder(nil) }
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

private struct OCRBubbleCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var manager: OCRBubbleManager
    @FocusState private var editorFocused: Bool
    @State private var hoverPin = false
    @State private var hoverClose = false

    private func webURL(from payload: String) -> URL? {
        guard let url = URL(string: payload),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let lang = manager.appLanguage
        let headerTitle: String = {
            if manager.sourceImage == nil {
                return L10n.tr("划词翻译", "Selection Translate", in: lang)
            }
            if manager.isTranslationVisible {
                return L10n.tr("截图翻译", "Capture & Translate", in: lang)
            }
            return L10n.tr("文字识别", "Text Recognition", in: lang)
        }()

        VStack(spacing: 10) {
            // Top Header Bar
            HStack(spacing: 8) {
                Image(systemName: manager.sourceImage == nil ? "character.bubble" : "text.viewfinder")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(p.inkPrimary)

                Text(headerTitle)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(p.inkPrimary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 4)

                if manager.sourceImage != nil {
                    MagpieMenuPicker(
                        L10n.tr("识别语言", "Recognition Language", in: lang),
                        options: OcrConfig.compactOptions(in: lang).map { ($0.tag, $0.shortLabel) },
                        selection: $manager.selectedLanguage,
                        minWidth: 78,
                        compact: true
                    )
                    .help(L10n.tr("识别语言", "Recognition Language", in: lang))
                }

                let pinLabel = manager.isPinnedOnTop
                    ? L10n.tr("取消置顶", "Unpin", in: lang)
                    : L10n.tr("置顶", "Pin on Top", in: lang)
                Button {
                    manager.isPinnedOnTop.toggle()
                } label: {
                    Image(systemName: manager.isPinnedOnTop ? "pin.fill" : "pin.slash")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(manager.isPinnedOnTop || hoverPin ? p.inkPrimary : p.inkSecondary)
                        .frame(width: 26, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                .fill(manager.isPinnedOnTop ? p.navActivePill : (hoverPin ? p.navHoverPill : Color.clear))
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hoverPin = $0 }
                .help(pinLabel)
                .accessibilityLabel(pinLabel)

                Button {
                    manager.dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(hoverClose ? p.inkPrimary : p.inkSecondary)
                        .frame(width: 26, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                .fill(hoverClose ? p.navHoverPill : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hoverClose = $0 }
                .help(L10n.tr("关闭 (Esc)", "Close (Esc)", in: lang))
                .accessibilityLabel(L10n.tr("关闭", "Close", in: lang))
            }

            if let notice = manager.lowStorageNotice, let action = manager.feedbackID {
                HStack {
                    Text(notice)
                        .font(.system(size: 12))
                        .foregroundStyle(p.inkSecondary)
                    diagnosticButton(action, lang: lang)
                }
            }

            // Detected QR / Barcodes Card
            if !manager.barcodes.isEmpty {
                MagpieCard(cornerRadius: 9) {
                    ScrollView {
                        ForEach(Array(manager.barcodes.enumerated()), id: \.offset) { idx, code in
                            if idx > 0 {
                                MagpieRowDivider()
                            }
                            HStack(spacing: 8) {
                                Image(systemName: "qrcode")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(p.inkPrimary)
                                Text(code)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(p.inkMono)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                MagpieCopyButton(value: code, write: manager.copyBarcode)
                                    .accessibilityIdentifier("barcode.copy.\(idx)")
                                if let url = webURL(from: code) {
                                    MagpieTextAction(L10n.tr("打开", "Open", in: lang)) {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                        }
                    }
                    .frame(height: min(96, CGFloat(manager.barcodes.count) * 34))
                }
            }

            if manager.isTranslationVisible {
                languageBar(palette: p, lang: lang)
            }

            // Main Unified Card (Source + Optional Divided Translation)
            MagpieCard(cornerRadius: 10) {
                if manager.isTranslationVisible {
                    VSplitView {
                        VStack(spacing: 0) {
                            sourceHeader(palette: p, lang: lang)
                            sourceEditorArea(palette: p, lang: lang)
                                .frame(minHeight: 52, maxHeight: .infinity)
                        }
                        .frame(minHeight: 88, idealHeight: 148, maxHeight: .infinity)
                        translationSection(palette: p, lang: lang)
                            .frame(minHeight: 96, maxHeight: .infinity)
                    }
                } else {
                    sourceEditorArea(palette: p, lang: lang)
                        .frame(minHeight: 84, maxHeight: .infinity)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(editorFocused && !manager.isTranslationVisible ? p.focusBorder : Color.clear, lineWidth: 1)
                    .allowsHitTesting(false)
            )

            // Footer Action Bar
            HStack(spacing: 8) {
                Button {
                    manager.copyFullResult()
                } label: {
                    let copied = manager.isTranslationVisible ? manager.copiedTranslationFeedback : manager.copiedFeedback
                    let labelStr: String = {
                        if copied { return L10n.tr("已复制", "Copied", in: lang) }
                        return manager.isTranslationVisible
                            ? L10n.tr("复制译文", "Copy Translation", in: lang)
                            : L10n.tr("复制原文", "Copy Text", in: lang)
                    }()
                    HStack(spacing: 5) {
                        Image(systemName: copied ? "checkmark" : "square.on.square")
                            .font(.system(size: 11, weight: .semibold))
                        Text(labelStr)
                    }
                }
                .buttonStyle(MagpiePillButtonStyle(role: .primary))
                .fixedSize(horizontal: true, vertical: false)
                .disabled(!manager.canCopyFullResult)
                .help(
                    manager.isTranslationVisible
                        ? L10n.tr("复制完整译文 (⇧⌘C)", "Copy Translation (⇧⌘C)", in: lang)
                        : L10n.tr("复制全部原文 (⇧⌘C)", "Copy All Text (⇧⌘C)", in: lang)
                )

                Spacer(minLength: 4)

                if manager.sourceImage != nil && !manager.isTranslationVisible {
                    MagpieSegmentedPicker(
                        options: [
                            (false, L10n.tr("逐行", "Lines", in: lang)),
                            (true, L10n.tr("合并换行", "Merge", in: lang))
                        ],
                        selection: $manager.mergeLineBreaks,
                        compact: true
                    )
                }

                Button(
                    manager.translatedText.isEmpty
                        ? L10n.tr("翻译", "Translate", in: lang)
                        : L10n.tr("重新翻译", "Retranslate", in: lang)
                ) {
                    editorFocused = false
                    manager.requestTranslation()
                }
                .buttonStyle(MagpiePillButtonStyle(role: .bordered))
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!manager.hasSourceText || manager.isTranslating)
                .help(L10n.tr("翻译原文 (⌘Enter)", "Translate (⌘Enter)", in: lang))
            }
        }
        .environment(\.appLanguage, lang)
        .padding(14)
        .background(p.canvasBg)
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: manager.isTranslationVisible) { _, visible in
            if visible { editorFocused = false }
        }
    }

    private func sourceHeader(palette p: MagpiePalette, lang: AppLanguage) -> some View {
        HStack(spacing: 8) {
            Text(L10n.tr("原文", "Source", in: lang))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(p.inkSecondary)
            Spacer()
            if manager.sourceImage != nil {
                MagpieSegmentedPicker(
                    options: [
                        (false, L10n.tr("逐行", "Lines", in: lang)),
                        (true, L10n.tr("合并换行", "Merge", in: lang))
                    ],
                    selection: $manager.mergeLineBreaks,
                    compact: true
                )
            }
            MagpieTextAction(
                manager.copiedFeedback
                    ? L10n.tr("已复制", "Copied", in: lang)
                    : L10n.tr("复制原文", "Copy Source", in: lang)
            ) {
                manager.copyCurrentText()
            }
            .disabled(manager.text.isEmpty || manager.isRecognizing)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private func diagnosticButton(_ action: UUID, lang: AppLanguage) -> some View {
        MagpieTextAction(L10n.tr("复制诊断信息", "Copy Diagnostics", in: lang)) {
            manager.copyDiagnostics(for: action)
        }
    }

    private func restartButton(_ action: UUID, lang: AppLanguage) -> some View {
        MagpieTextAction(L10n.tr("重新启动 iSnip", "Restart iSnip", in: lang)) {
            manager.restartOCR(for: action)
        }
    }

    @ViewBuilder
    private func sourceEditorArea(palette p: MagpiePalette, lang: AppLanguage) -> some View {
        ZStack {
            if manager.isRecognizing {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        if case .rescuing = manager.recognitionPhase {
                            Text(L10n.tr("正在恢复文字识别服务…", "Restoring text recognition…", in: lang))
                        } else {
                            Text(L10n.tr("识别中…", "Recognizing…", in: lang))
                                .foregroundStyle(p.inkSecondary)
                        }
                    }
                    .font(.system(size: 12.5))
                    if case .rescuing = manager.recognitionPhase, let action = manager.feedbackID {
                        HStack(spacing: 16) {
                            MagpieTextAction(L10n.tr("取消", "Cancel", in: lang)) {
                                if manager.feedbackID == action { manager.dismiss() }
                            }
                            if manager.canRestartOCR { restartButton(action, lang: lang) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = manager.errorMessage, let action = manager.feedbackID {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(err)
                            .font(.system(size: 13))
                            .foregroundStyle(p.inkPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if !manager.barcodes.isEmpty, let advice = manager.storageAdvice {
                            Text(advice.message(in: lang)).font(.system(size: 12))
                        }
                        HStack(spacing: 14) {
                            MagpieTextAction(L10n.tr("重试", "Retry", in: lang), prominent: true) {
                                if manager.feedbackID == action { manager.retryRecognition() }
                            }
                            if manager.storageAdvice != nil {
                                MagpieTextAction(L10n.tr("查看存储空间", "View Storage", in: lang)) {
                                    guard manager.feedbackID == action else { return }
                                    if let path = OCRStorageAdvice.openSettings(in: lang, open: NSWorkspace.shared.open) {
                                        ToastHUD.show(path, kind: .information)
                                    }
                                }
                            } else if manager.canRestartOCR {
                                restartButton(action, lang: lang)
                            }
                        }
                        if manager.canCopyDiagnostics { diagnosticButton(action, lang: lang) }
                    }
                    .padding(12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let prefix = manager.text.prefix(101)
                let needsScroller = prefix.count > 100 || prefix.lazy.filter({ $0 == "\n" }).prefix(3).count == 3
                TextEditor(text: $manager.text)
                    .font(.system(size: 14))
                    .foregroundStyle(p.inkPrimary)
                    .accessibilityLabel(L10n.tr("原文", "Source", in: lang))
                    .focused($editorFocused)
                    .scrollContentBackground(.hidden)
                    .scrollIndicators(needsScroller ? .automatic : .never)
                    .help(L10n.tr("可以编辑原文，按 ⌘Enter 重新翻译", "Edit source text and press ⌘Enter to retranslate", in: lang))
                    .padding(.horizontal, 8)
                    .padding(.vertical, manager.isTranslationVisible ? 4 : 8)
                    .onAppear {
                        editorFocused = !manager.isTranslationVisible
                    }
            }
        }
    }

    private func languageBar(palette p: MagpiePalette, lang: AppLanguage) -> some View {
        func picker(_ title: String, options: [(String, String)], selection: Binding<String>) -> some View {
            MagpieMenuPicker(title, options: options, selection: selection, minWidth: 112, compact: true)
                .help(title)
        }

        return HStack(spacing: 8) {
            picker(L10n.tr("原文语言", "Source Language", in: lang),
                   options: [("auto", L10n.tr("自动检测", "Auto Detect", in: lang))] + OCRBubbleManager.sourceLanguages.map { ($0.tag, $0.label) },
                   selection: $manager.translationSourceLanguage)

            Image(systemName: "arrow.right")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(p.inkTertiary)
                .accessibilityHidden(true)

            picker(L10n.tr("目标语言", "Target Language", in: lang),
                   options: TranslationConfig.languageOptions.map { ($0.tag, $0.label) },
                   selection: $manager.translationTargetLanguage)

            Spacer(minLength: 0)
        }
    }

    private func translationSection(palette p: MagpiePalette, lang: AppLanguage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(L10n.tr("译文", "Translation", in: lang))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(p.inkSecondary)
                Spacer()
                if manager.isTranslating {
                    ProgressView().controlSize(.mini)
                    Text(L10n.tr("翻译中…", "Translating…", in: lang))
                        .font(.system(size: 11.5))
                        .foregroundStyle(p.inkSecondary)
                }
            }

            ZStack(alignment: .topLeading) {
                ScrollView {
                    if let error = manager.translationError {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(p.statusWarn)
                                Text(L10n.tr("暂时无法翻译", "Unable to Translate", in: lang))
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(p.inkPrimary)
                            }
                            Text(error)
                                .font(.system(size: 12.5))
                                .foregroundStyle(p.inkSecondary)
                                .textSelection(.enabled)
                            MagpieTextAction(L10n.tr("重试", "Retry", in: lang), prominent: true) {
                                manager.requestTranslation()
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else if !manager.translatedText.isEmpty {
                        Text(manager.translatedText)
                            .font(.system(size: 15.5))
                            .foregroundStyle(p.inkPrimary)
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text(translationHint(in: lang))
                            .font(.system(size: 12.5))
                            .foregroundStyle(p.inkSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .scrollIndicators(.automatic)

                if #available(macOS 15.0, *), manager.usesSystemTranslation, let request = manager.translationRequest, !request.isIdentity {
                    AppleTranslationTaskView(manager: manager, request: request).id(request.id)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .frame(minHeight: 54)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .layoutPriority(1)
    }

    private func translationHint(in lang: AppLanguage) -> String {
        if manager.isTranslating {
            return L10n.tr("首次使用可能需要按系统提示下载语言包。", "First-time translation may prompt to download a language pack.", in: lang)
        }
        if manager.isRecognizing {
            return L10n.tr("识别完成后自动翻译", "Will translate automatically once OCR completes", in: lang)
        }
        if manager.errorMessage != nil {
            return L10n.tr("请先重试文字识别，再翻译。", "Retry text recognition first, then translate.", in: lang)
        }
        if manager.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return L10n.tr("输入或粘贴原文后，点击「翻译」。", "Enter or paste source text, then click Translate.", in: lang)
        }
        return L10n.tr("原文已修改，点击「翻译」或按 ⌘Enter 更新译文。", "Source modified — click Retranslate or press ⌘Enter.", in: lang)
    }
}

@available(macOS 15.0, *)
private struct AppleTranslationTaskView: View {
    let manager: OCRBubbleManager
    let request: TextTranslationRequest

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .translationTask(
                source: request.sourceLanguage == "auto" ? nil : Locale.Language(identifier: request.sourceLanguage),
                target: Locale.Language(identifier: request.targetLanguage)
            ) { session in
                await manager.translate(request, using: session)
            }
    }
}
