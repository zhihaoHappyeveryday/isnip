import AppKit
import AirSnipCore

@MainActor
final class InlineAnnotationTextEditor: NSView, NSTextViewDelegate {
    override var isFlipped: Bool { true }

    let textView: NSTextView
    var onChange: (() -> Void)?
    func textDidChange(_ notification: Notification) { onChange?() }
    var onCancel: (() -> Void)?
    private let layout: AnnotationTextLayout
    private let draftUndoManager = UndoManager()

    init(origin: NSPoint, clip: NSRect, displayScale: CGSize, layout: AnnotationTextLayout, text: String, font: NSFont, color: NSColor) {
        self.layout = layout
        let lineHeight = layout.defaultLineHeight(for: font)
        textView = AnnotationTextView(
            frame: NSRect(x: (origin.x - clip.minX) / displayScale.width, y: (origin.y - clip.minY) / displayScale.height,
                          width: 1, height: lineHeight),
            textContainer: layout.container
        )
        super.init(frame: clip)

        setBoundsSize(NSSize(width: clip.width / displayScale.width, height: clip.height / displayScale.height))
        clipsToBounds = true
        textView.delegate = self
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.textContainerInset = .zero
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.minSize = NSSize(width: 1, height: lineHeight)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.font = font
        textView.textColor = color
        textView.alignment = .left
        textView.insertionPointColor = .controlAccentColor
        textView.string = text
        textView.sizeToFit()
        addSubview(textView)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard frame.contains(point), let hit = super.hitTest(point), hit !== self else { return nil }
        return hit
    }

    func undoManager(for view: NSTextView) -> UndoManager? { draftUndoManager }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(cancelOperation(_:)), !textView.hasMarkedText() else { return false }
        onCancel?()
        return true
    }
}

private final class AnnotationTextView: NSTextView {
    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        let height = min(font?.pointSize ?? rect.height, rect.height)
        let caret = rect.insetBy(dx: 0, dy: (rect.height - height) / 2)
        super.drawInsertionPoint(in: caret, color: color, turnedOn: flag)
    }
}
