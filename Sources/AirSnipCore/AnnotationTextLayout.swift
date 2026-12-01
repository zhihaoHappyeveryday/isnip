import AppKit

public extension RGBAColor {
    var nsColor: NSColor {
        NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255,
                blue: CGFloat(b) / 255, alpha: CGFloat(a) / 255)
    }
}

/// A shared TextKit container for inline editing and rendering committed text.
public final class AnnotationTextLayout {
    public let container: NSTextContainer
    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()

    public init(wrappingWidth: Double?) {
        container = NSTextContainer(size: NSSize(
            width: max(1, wrappingWidth ?? .greatestFiniteMagnitude),
            height: .greatestFiniteMagnitude
        ))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(container)
    }

    public func defaultLineHeight(for font: NSFont) -> CGFloat {
        layoutManager.defaultLineHeight(for: font)
    }

    func setText(_ text: String, font: NSFont, color: NSColor) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        storage.setAttributedString(NSAttributedString(
            string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
        ))
    }

    var size: NSSize {
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        return NSSize(width: max(1, used.maxX), height: used.maxY)
    }

    func draw(in context: CGContext, at origin: ASPoint) {
        let glyphs = layoutManager.glyphRange(for: container)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        layoutManager.drawGlyphs(forGlyphRange: glyphs, at: origin.cgPoint)
        NSGraphicsContext.restoreGraphicsState()
    }
}


/// One TextKit layout per visible object, accessed only by its overlay's drawing thread.
final class AnnotationTextLayoutCache {
    struct Key: Equatable {
        let text, family: String
        let size: Double
        let bold, italic: Bool
        let width: Double?
        let color: RGBAColor
    }
    private var entries: [UUID: (Key, AnnotationTextLayout)] = [:]
    private(set) var builds = 0

    func layout(id: UUID, key: Key, make: () -> AnnotationTextLayout) -> AnnotationTextLayout {
        if let (old, layout) = entries[id], old == key { return layout }
        let layout = make()
        entries[id] = (key, layout)
        builds += 1
        return layout
    }

    func retain(_ visible: Set<UUID>) {
        for id in entries.keys where !visible.contains(id) { entries[id] = nil }
    }

    func removeAll() { entries.removeAll() }
}
