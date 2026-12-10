import AppKit
import AirSnipCore
import CryptoKit
import XCTest
@testable import AirSnipApp

@MainActor
final class OverlayChromeEngineTests: XCTestCase {
    func testDefaultAndCustomButtonSpacingAtEveryScale() throws {
        for scale: UiScaleSetting in [.p100, .p125, .p150] {
            var state = makeState()
            state.config?.uiScale = scale
            let initial = OverlayChromeEngine.layout(state)
            XCTAssertEqual(initial.toolbarItems.map(\.id), ToolbarSlot.defaultMainOrder.map(\.key))
            let rect = try XCTUnwrap(initial.itemRect(id: ToolbarSlot.tool(.rect).key))
            XCTAssertEqual(rect.width, 28 * scale.factor)
            let second = try XCTUnwrap(initial.itemRect(id: ToolbarSlot.tool(.ellipse).key))
            XCTAssertEqual(second.minX - rect.maxX, 3.5 * scale.factor, accuracy: 0.001)

            let order = Array(ToolbarSlot.defaultMainOrder.reversed())
            state.config?.toolbar.mainOrder = order
            state.config?.toolbar.setVisible(.tool(.ellipse), false)
            let custom = OverlayChromeEngine.layout(state)
            XCTAssertEqual(custom.toolbarItems.map(\.id), order.filter { $0 != .tool(.ellipse) }.map(\.key))
            for (a, b) in zip(custom.toolbarItems, custom.toolbarItems.dropFirst()) {
                XCTAssertEqual(b.rect.minX - a.rect.maxX, 3.5 * scale.factor, accuracy: 0.001)
            }
            state.config?.toolbar = ToolbarConfig(hidden: ToolbarSlot.hideableSlots.map(\.key))
            XCTAssertTrue(OverlayChromeEngine.layout(state).toolbarItems.isEmpty)
        }
    }

    func testStyleAndPickerUseCurrentLayoutForHitPriorityAndCursors() throws {
        var state = makeState()
        state.activeTool = .rect
        state.picker = ChromeColorPicker(swatchIndex: 0, hue: 42, sat: 0.5, val: 0.5)
        let layout = OverlayChromeEngine.layout(state)
        for name: ChromeCard.Kind in [.toolbar, .style, .picker] {
            XCTAssertTrue(state.toolbarArea.contains(layout.frame(name)), "\(name) must fit at the screen edge")
        }
        let geometry = try XCTUnwrap(layout.colorPickerGeometry)
        XCTAssertEqual(geometry.quickRects.count, 12)
        XCTAssertEqual(layout.hitItem(at: center(geometry.svRect))?.action, .saturationValue)
        XCTAssertEqual(layout.cursor(at: center(geometry.hueRect)), .crosshair)
        XCTAssertEqual(layout.cursor(at: center(geometry.quickRects[0])), .pointingHand)
        XCTAssertTrue(layout.ownsPointer(at: layout.frame(.picker).origin))
        let swatch = try XCTUnwrap(layout.item(id: "swatch.0"))
        XCTAssertEqual(swatch.doubleClickAction, .openPicker(0))

        state.activeTool = .text
        XCTAssertNotNil(OverlayChromeEngine.layout(state).item(id: "text.size.up"))
        state.activeTool = .blur
        XCTAssertNotNil(OverlayChromeEngine.layout(state).item(id: "blur.preset.2"))
        XCTAssertNil(OverlayChromeEngine.layout(state).item(id: "swatch.0"))

        // A panel constrained by the pin's on-screen viewport can overlap the bar.
        state.toolbarArea = CGRect(x: 100, y: 10, width: 1400, height: 164)
        state.selection = ASRect(x: 55, y: 10, width: 210, height: 65)
        state.activeTool = .rect
        let overlap = OverlayChromeEngine.layout(state)
        let intersection = overlap.frame(.picker).intersection(overlap.frame(.toolbar))
        XCTAssertFalse(intersection.isEmpty)
        XCTAssertFalse(overlap.hitItem(at: center(intersection))?.id.hasPrefix("tool.") == true)
    }

    func testDiffIncludesOnlyChangedButtonOrBothMagnifierShadows() throws {
        var state = makeState()
        let before = OverlayChromeEngine.layout(state)
        state.hoveredID = ToolbarSlot.cancel.key
        let hovering = OverlayChromeEngine.layout(state)
        let button = try XCTUnwrap(hovering.itemRect(id: ToolbarSlot.cancel.key))
        let dirty = hovering.dirtyRect(diffFrom: before)
        XCTAssertTrue(dirty.contains(button))
        XCTAssertLessThan(dirty.width, 2 * button.width)
        XCTAssertTrue(hovering.dirtyRect(diffFrom: hovering).isNull)

        state.selection = nil
        state.magnifier = ChromeMagnifier(point: ASPoint(500, 400), pixelX: 500, pixelY: 400,
                                          label: "(500, 400)", copied: false)
        let left = OverlayChromeEngine.layout(state)
        state.magnifier = ChromeMagnifier(point: ASPoint(515, 395), pixelX: 515, pixelY: 395,
                                          label: "(515, 395)", copied: false)
        let right = OverlayChromeEngine.layout(state)
        let dirtyMove = right.dirtyRect(diffFrom: left)
        XCTAssertTrue(dirtyMove.contains(left.frame(.magnifier).insetBy(dx: -50, dy: -50)))
        XCTAssertTrue(dirtyMove.contains(right.frame(.magnifier).insetBy(dx: -50, dy: -50)))
        XCTAssertLessThan(dirtyMove.width, 300)
    }

    func testMagnifierFramesMatchTheOrderedQuartzDraws() throws {
        let bounds = CGRect(x: 0, y: 0, width: 780, height: 620)
        let cache = LoupeMaterialCache()
        let repeats = ProcessInfo.processInfo.environment["ISNIP_RUN_BASELINE_BENCH"] == "1" ? 3 : 1
        for _ in 0..<repeats {
            for scale in [1, 2] {
                for i in 0..<32 {
                    let point = ASPoint(Double(40 + i * 127 % 700), Double(38 + i * 63 % 540))
                    var state = OverlayChromeState(bounds: bounds, toolbarArea: bounds, backingScale: CGFloat(scale), dark: i.isMultiple(of: 2))
                    state.magnifier = ChromeMagnifier(point: point, pixelX: Int(point.x), pixelY: Int(point.y),
                                                     label: "(\(Int(point.x)), \(Int(point.y)))", copied: i % 7 == 0)
                    try assertChromeParity(state, cache: cache, scale: scale)
                }
            }
        }

        // 5 preview cases: dark/light, clipped samples, alpha, ICC and pixel phase.
        for i in 0..<5 {
            let selection = ASRect(x: 20, y: 165, width: 235, height: 325)
            var state = OverlayChromeState(bounds: bounds, toolbarArea: bounds, backingScale: 2,
                                           dark: i.isMultiple(of: 2), selection: selection)
            if i == 3 { state.activeTool = .text }
            state.magnifier = ChromeMagnifier(point: ASPoint(730, 560), pixelX: i == 1 ? 0 : 730, pixelY: 5,
                                             label: "235 × 325 px", copied: i == 0)
            try assertChromeParity(state, cache: cache, scale: 2, wideGamut: i == 2,
                                   phase: i == 4 ? 0.25 : 0, transparent: i == 3, png: true)
        }
    }

    private func assertChromeParity(_ state: OverlayChromeState, cache: LoupeMaterialCache, scale: Int,
                                    wideGamut: Bool = false, phase: CGFloat = 0,
                                    transparent: Bool = false, png: Bool = false) throws {
        let layout = OverlayChromeEngine.layout(state)
        let name = wideGamut ? CGColorSpace.displayP3 : CGColorSpace.sRGB
        func render(useRasterGrid: Bool) throws -> CGImage {
            let bitmap = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            let ctx = try XCTUnwrap(CGContext(data: nil, width: Int(state.bounds.width) * scale,
                                             height: Int(state.bounds.height) * scale, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: XCTUnwrap(CGColorSpace(name: name)), bitmapInfo: bitmap))
            ctx.translateBy(x: phase, y: CGFloat(ctx.height))
            ctx.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            defer { NSGraphicsContext.restoreGraphicsState() }
            OverlayChromeEngine.draw(layout, in: ctx, dirtyRect: state.bounds, shadows: .detachedBitmap,
                                     loupeCache: cache, useRasterGrid: useRasterGrid, backdrop: { nil }) { x, y in
                guard x >= 0, y >= 0 else { return nil }
                return RGBAColor(r: UInt8(truncatingIfNeeded: 13 * x - 29 * y), g: UInt8(truncatingIfNeeded: x * y),
                                 b: UInt8(truncatingIfNeeded: 27 * x + 41 * y), a: transparent && x % 3 == 0 ? 93 : 255)
            }
            return try XCTUnwrap(ctx.makeImage())
        }
        let expected = try render(useRasterGrid: false), actual = try render(useRasterGrid: true)
        let before = try XCTUnwrap(expected.dataProvider?.data) as Data
        let after = try XCTUnwrap(actual.dataProvider?.data) as Data
        XCTAssertTrue(before == after, "\(scale)x \(state.magnifier?.label ?? "") at \(state.magnifier?.point ?? ASPoint(0, 0)); whole frame")
        if ProcessInfo.processInfo.environment["ISNIP_REPORT_LOUPE_PARITY"] == "1" {
            print("[3B-01 frame] \(SHA256.hash(data: after))")
        }
        if png {
            func decoded(_ image: CGImage) throws -> PixelBufferRGBA {
                let data = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                return try XCTUnwrap(NSBitmapImageRep(data: data)?.cgImage.flatMap(PixelBufferRGBA.init(cgImage:)))
            }
            XCTAssertTrue(try decoded(expected) == decoded(actual), "Decoded preview PNG")
        }
    }

    private func center(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

    private func makeState() -> OverlayChromeState {
        let frame = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        return OverlayChromeState(bounds: frame, toolbarArea: frame, selection: ASRect(x: 1150, y: 570, width: 440, height: 380))
    }
}
