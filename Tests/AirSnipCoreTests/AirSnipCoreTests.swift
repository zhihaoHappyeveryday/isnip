import XCTest
import AppKit
import Carbon
import CoreGraphics
import ImageIO
@testable import AirSnipCore

final class AirSnipCoreTests: XCTestCase {

    func testSeedPreviewUsesThumbnailBoundsBeforeFirstScroll() throws {
        let canvas = LongshotCanvas(width: 320, frameHeight: 960)
        canvas.seed(PixelBufferRGBA(width: 320, height: 960, rgba: Array(repeating: 255, count: 320 * 960 * 4)))
        let thumb = try XCTUnwrap(canvas.makeThumbnail(maxWidth: 160, maxHeight: 420))
        XCTAssertEqual(thumb.width, 140)
        XCTAssertEqual(thumb.height, 420)
        XCTAssertEqual(canvas.totalHeight, 960)
    }

    func testBlurFailureOnlyAbortsWhenTheSampleCoversOutputPixels() throws {
        let image = try XCTUnwrap(PixelBufferRGBA(width: 10, height: 10, rgba: Array(repeating: 255, count: 400)).makeCGImage())
        let scale = CGSize(width: 1.3, height: 1.3)
        let origin = ASPoint(0, 0)
        func bake(_ a: ASPoint, _ b: ASPoint) -> CGImage? {
            let blur = AnnotationObject(style: .init(color: RGBAColor(hex: 0)),
                                        kind: .blur(a: a, b: b, blurRadius: 4, cornerRadius: 0))
            return AnnotationRenderer.bakeOutput(rawSelection: image, objects: [blur], selectionOrigin: origin,
                pixelsPerPoint: scale, blurImage: { _, _ in nil })
        }
        let empty = AnnotationObject(style: .init(color: RGBAColor(hex: 0)),
            kind: .text(pos: origin, text: "", fontSize: 12, fontFamily: "", bold: false, italic: false, wrappingWidth: nil))
        XCTAssertNotNil(AnnotationRenderer.bakeOutput(rawSelection: image, objects: [empty], selectionOrigin: origin, pixelsPerPoint: scale))
        let unit = 1 / scale.width
        XCTAssertNil(bake(ASPoint(-2.25 * unit, 0), ASPoint(0.75 * unit, 5)))
        XCTAssertNil(bake(ASPoint(0, -2.25 * unit), ASPoint(5, 0.75 * unit)))
        let edge = (10.0 / 1.3).nextDown
        XCTAssertNil(bake(ASPoint(edge, edge), ASPoint(edge + 3, edge + 3)))
        XCTAssertNotNil(bake(ASPoint(8, 8), ASPoint(11, 11)))
        XCTAssertNotNil(bake(ASPoint(2, 2), ASPoint(3, 3)))
    }

    func testHSVColorRoundtripAndPrimaries() {
        XCTAssertEqual(ColorPalette.hsvToRGB(h: 0, s: 1, v: 1), RGBAColor(r: 255, g: 0, b: 0))
        XCTAssertEqual(ColorPalette.hsvToRGB(h: 120, s: 1, v: 1), RGBAColor(r: 0, g: 255, b: 0))
        XCTAssertEqual(ColorPalette.hsvToRGB(h: 240, s: 1, v: 1), RGBAColor(r: 0, g: 0, b: 255))
        XCTAssertEqual(ColorPalette.hsvToRGB(h: 0, s: 0, v: 1), RGBAColor(r: 255, g: 255, b: 255))
        XCTAssertEqual(ColorPalette.hsvToRGB(h: 0, s: 1, v: 0), RGBAColor(r: 0, g: 0, b: 0))

        for swatch in ColorPalette.defaultSwatches {
            let hsv = ColorPalette.rgbToHSV(swatch)
            let back = ColorPalette.hsvToRGB(h: hsv.h, s: hsv.s, v: hsv.v)
            XCTAssertLessThanOrEqual(abs(Int(back.r) - Int(swatch.r)), 1)
            XCTAssertLessThanOrEqual(abs(Int(back.g) - Int(swatch.g)), 1)
            XCTAssertLessThanOrEqual(abs(Int(back.b) - Int(swatch.b)), 1)
        }
    }

    func testToolbar24SlotsVisibilityAndSettleFallback() {
        let all = ToolbarSlot.hideableSlots
        XCTAssertEqual(all.count, 24)
        XCTAssertEqual(Set(all.map(\.key)).count, 24)
        XCTAssertEqual(Set(all.map(\.label)).count, 24)

        var vis = ToolbarConfig()
        for g in ToolbarGroup.allCases {
            XCTAssertEqual(vis.groupState(g), .all)
        }

        vis.setVisible(.ocr, false)
        vis.setVisible(.ocr, false)
        XCTAssertEqual(vis.hidden.count, 1)
        XCTAssertEqual(vis.groupState(.output), .partial)

        vis.setVisible(.tool(.rect), false)
        vis.setVisible(.tool(.arrow), false)
        XCTAssertEqual(vis.settleTool(.rect), .text)

        vis.setGroupVisible(.tools, false)
        XCTAssertEqual(vis.groupState(.tools), .none)
        // When all tools are hidden, settle preserves requested tool so keyboard shortcuts still work
        XCTAssertEqual(vis.settleTool(.rect), .rect)

        vis.setVisible(.color(1), false)
        XCTAssertEqual(vis.settleColorIndex(1), 0)
    }

    func testMainToolbarOrderSurvivesConfigRoundTrip() throws {
        let legacy = Data(#"{"toolbar":{"hidden":["output.pin"]}}"#.utf8)
        var config = try JSONDecoder().decode(AirSnipConfig.self, from: legacy)
        XCTAssertEqual(config.toolbar.mainOrder.first?.key, "tool.rect")
        XCTAssertEqual(config.toolbar.mainOrder.count, 16)
        XCTAssertFalse(config.toolbar.hasCustomMainOrder)

        config.toolbar.mainOrder = [.ocr, .copy] + config.toolbar.mainOrder.filter { $0 != .ocr && $0 != .copy }
        let restored = try JSONDecoder().decode(AirSnipConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(restored.toolbar.mainOrder.prefix(3).map(\.key), ["output.ocr", "file.copy", "tool.rect"])
        XCTAssertTrue(restored.toolbar.hasCustomMainOrder)
        XCTAssertFalse(restored.toolbar.isVisible(.pin))
    }

    func testRestoringOneMainToolbarButtonWithCustomOrderAppendsAfterVisibleButtons() {
        var toolbar = ToolbarConfig()
        let remaining = ToolbarSlot.defaultMainOrder.filter { $0 != .ocr && $0 != .pin && $0 != .save }
        toolbar.mainOrder = [.ocr, .pin, .save] + remaining
        toolbar.setVisible(.pin, false)
        toolbar.setVisible(.ocr, false)
        XCTAssertEqual(toolbar.mainOrder, [.ocr, .pin, .save] + remaining)

        toolbar.setVisible(.ocr, true)

        XCTAssertEqual(toolbar.mainOrder, [.save] + remaining + [.ocr, .pin])
        XCTAssertEqual(toolbar.hidden, [ToolbarSlot.pin.key])
        XCTAssertTrue(toolbar.hasCustomMainOrder)
    }

    func testRestoringToolbarGroupAppendsOnlyNewlyVisibleButtonsInTheirCustomOrder() {
        var toolbar = ToolbarConfig()
        let first: [ToolbarSlot] = [.ocr, .longshot, .pin, .undo, .save]
        let remaining = ToolbarSlot.defaultMainOrder.filter { !first.contains($0) }
        toolbar.mainOrder = first + remaining
        toolbar.setVisible(.longshot, false)
        toolbar.setVisible(.ocr, false)
        toolbar.setVisible(.save, false)
        toolbar.setVisible(.undo, false)

        toolbar.setGroupVisible(.output, true)

        XCTAssertEqual(toolbar.mainOrder, [.pin] + remaining + [.ocr, .longshot, .undo, .save])
        XCTAssertEqual(toolbar.hidden, [ToolbarSlot.save.key, ToolbarSlot.undo.key])
        XCTAssertEqual(toolbar.groupState(.output), .all)
    }

    func testShowAllAppendsHiddenMainButtonsInCustomOrderAndClearsLegacyHiddenKeys() {
        var toolbar = ToolbarConfig(hidden: ["retired.button", ToolbarSlot.cancel.key])
        let first: [ToolbarSlot] = [.save, .ocr, .pin]
        let remaining = ToolbarSlot.defaultMainOrder.filter { !first.contains($0) }
        toolbar.mainOrder = first + remaining
        toolbar.setVisible(.pin, false)
        toolbar.setVisible(.ocr, false)
        toolbar.setVisible(.fill, false)

        toolbar.showAll()

        XCTAssertEqual(toolbar.mainOrder, [.save] + remaining + [.ocr, .pin])
        XCTAssertTrue(toolbar.hidden.isEmpty)
    }

    func testDefaultToolbarOrderRestoresSingleGroupAndAllButtonsToTheirOriginalPositions() {
        let defaults = ToolbarConfig()
        var toolbar = defaults

        toolbar.setVisible(.ocr, false)
        XCTAssertFalse(toolbar.isVisible(.ocr))
        toolbar.setVisible(.ocr, true)
        XCTAssertEqual(toolbar, defaults)

        toolbar.setGroupVisible(.tools, false)
        XCTAssertEqual(toolbar.groupState(.tools), .none)
        toolbar.setGroupVisible(.tools, true)
        XCTAssertEqual(toolbar, defaults)

        for group in ToolbarGroup.allCases { toolbar.setGroupVisible(group, false) }
        XCTAssertTrue(toolbar.isEntireToolbarHidden)
        toolbar.showAll()
        XCTAssertEqual(toolbar, defaults)
        XCTAssertEqual(toolbar.mainOrder.filter(toolbar.isVisible), ToolbarSlot.defaultMainOrder)
        XCTAssertFalse(toolbar.hasCustomMainOrder)
    }

    func testRestoringStyleSlotsOrAlreadyVisibleButtonsLeavesStoredCustomOrderUntouched() {
        var toolbar = ToolbarConfig()
        let first: [ToolbarSlot] = [.ocr, .save]
        toolbar.mainOrder = first + ToolbarSlot.defaultMainOrder.filter { !first.contains($0) }
        toolbar.setVisible(.ocr, false)
        let baseline = toolbar

        toolbar.setVisible(.fill, false)
        toolbar.setGroupVisible(.colors, false)
        toolbar.setVisible(.fill, true)
        toolbar.setGroupVisible(.colors, true)
        toolbar.setVisible(.save, true)

        XCTAssertEqual(toolbar, baseline)
    }

    func testRestoringDefaultToolbarOrderPreservesVisibility() {
        var toolbar = ToolbarConfig()
        toolbar.mainOrder = [.ocr] + toolbar.mainOrder.filter { $0 != .ocr }
        toolbar.setVisible(.ocr, false)
        var reorderedBackToDefault = toolbar
        reorderedBackToDefault.mainOrder = ToolbarSlot.defaultMainOrder
        XCTAssertFalse(reorderedBackToDefault.hasCustomMainOrder)
        XCTAssertFalse(reorderedBackToDefault.isVisible(.ocr))

        toolbar.resetMainOrder()
        XCTAssertEqual(toolbar.mainOrder, ToolbarSlot.defaultMainOrder)
        XCTAssertFalse(toolbar.hasCustomMainOrder)
        XCTAssertFalse(toolbar.isVisible(.ocr))

        toolbar.setVisible(.ocr, true)
        XCTAssertEqual(toolbar.mainOrder, ToolbarSlot.defaultMainOrder)
        XCTAssertFalse(toolbar.hasCustomMainOrder)
        XCTAssertTrue(toolbar.isVisible(.ocr))
    }

    func testMainToolbarOrderKeepsKnownPositionsWhenButtonsChange() throws {
        let saved = Data(#"{"toolbar":{"hidden":[],"order":["output.ocr","removed.button","file.copy","output.ocr","edit.fill"]}}"#.utf8)
        let config = try JSONDecoder().decode(AirSnipConfig.self, from: saved)
        let remaining = ToolbarSlot.defaultMainOrder.filter { $0 != .ocr && $0 != .copy }
        XCTAssertEqual(config.toolbar.mainOrder, [.ocr, .copy] + remaining)
        XCTAssertTrue(config.toolbar.hasCustomMainOrder)
    }

    func testHotkeyConflictDetectionAndUnbound() {
        var cfg = AirSnipConfig()
        XCTAssertTrue(cfg.hotkeyConflicts().isEmpty)

        // Duplicate global hotkeys trigger conflict
        cfg.hotkeys.pin = cfg.hotkeys.screenshot
        XCTAssertEqual(cfg.hotkeyConflicts().count, 1)

        // Unbound never conflicts
        cfg.hotkeys.pin = .unbound
        cfg.hotkeys.screenshot = .unbound
        XCTAssertTrue(cfg.hotkeyConflicts().isEmpty)
    }

    func testLegacyConfigWithRemovedTranslationFieldsDecodesLosslessly() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("config.json")

        let legacyJSON = """
        {
          "language": "en",
          "pinHistoryLimit": 35,
          "smartPngCompression": false,
          "styleDefaultsMigratedV2": true,
          "ocr": {
            "autoCopy": true,
            "closeAfterCopy": false,
            "language": "ja-JP",
            "mergeLineBreaks": true,
            "detectBarcodes": false
          },
          "translation": {
            "targetLanguage": "ja",
            "showSelectionButton": true
          },
          "hotkeys": {
            "screenshot": { "keyCode": \(kVK_F1), "modifiers": 0 },
            "windowCapture": { "keyCode": \(kVK_F5), "modifiers": 0 },
            "longshotCapture": { "keyCode": \(kVK_F4), "modifiers": 0 },
            "ocrCapture": { "keyCode": \(kVK_F2), "modifiers": 0 },
            "translateSelection": { "keyCode": \(kVK_ANSI_D), "modifiers": \(HotkeyModifiers.option.rawValue) },
            "translateCapture": { "keyCode": \(kVK_ANSI_S), "modifiers": \(HotkeyModifiers.option.rawValue) },
            "pin": { "keyCode": \(kVK_F6), "modifiers": 0 }
          }
        }
        """
        let data = Data(legacyJSON.utf8)
        try data.write(to: url)

        for decoded in [try JSONDecoder().decode(AirSnipConfig.self, from: data), AirSnipConfig.load(from: url)] {
            XCTAssertEqual(decoded.language, .en)
            XCTAssertEqual(decoded.pinHistoryLimit, 35)
            XCTAssertFalse(decoded.smartPngCompression)
            XCTAssertTrue(decoded.ocr.autoCopy)
            XCTAssertFalse(decoded.ocr.closeAfterCopy)
            XCTAssertEqual(decoded.ocr.language, "ja-JP")
            XCTAssertTrue(decoded.ocr.mergeLineBreaks)
            XCTAssertFalse(decoded.ocr.detectBarcodes)
            XCTAssertEqual(decoded.hotkeys.screenshot, HotkeyBinding(keyCode: kVK_F1))
            XCTAssertEqual(decoded.hotkeys.windowCapture, HotkeyBinding(keyCode: kVK_F5))
            XCTAssertEqual(decoded.hotkeys.longshotCapture, HotkeyBinding(keyCode: kVK_F4))
            XCTAssertEqual(decoded.hotkeys.ocrCapture, HotkeyBinding(keyCode: kVK_F2))
            XCTAssertEqual(decoded.hotkeys.pin, HotkeyBinding(keyCode: kVK_F6))
            XCTAssertTrue(decoded.hotkeyConflicts().isEmpty)
        }

        let resaved = try JSONEncoder().encode(try JSONDecoder().decode(AirSnipConfig.self, from: data))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: resaved) as? [String: Any])
        XCTAssertNil(object["translation"])
        let hotkeys = try XCTUnwrap(object["hotkeys"] as? [String: Any])
        XCTAssertNil(hotkeys["translateSelection"])
        XCTAssertNil(hotkeys["translateCapture"])
    }

    func testSpotlightUnionPreservesBaseAndOnlyDimsTheOutsideOnce() throws {
        let style = AnnotationStyle(color: ColorPalette.defaultSwatches[1], lineWidth: 2)
        func glow(_ x: Double, _ end: Double) -> AnnotationObject {
            AnnotationObject(style: style, kind: .glow(a: ASPoint(x, 2), b: ASPoint(end, 18), cornerRadius: 2))
        }
        let bounds = ASRect(x: 0, y: 0, width: 32, height: 20)
        let base = try XCTUnwrap(CGContext(data: nil, width: 32, height: 20, bitsPerComponent: 8, bytesPerRow: 128,
                                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        base.setFillColor(CGColor(srgbRed: 1, green: 0.4, blue: 0, alpha: 0.6))
        base.fill(bounds.cgRect)
        base.clear(CGRect(x: 12, y: 0, width: 1, height: 20))
        let image = try XCTUnwrap(base.makeImage())
        for preview in [true, false] {
            func render(_ objects: [AnnotationObject]) throws -> PixelBufferRGBA {
                if preview {
                    base.clear(bounds.cgRect)
                    base.draw(image, in: bounds.cgRect)
                    AnnotationRenderer.drawAnnotations(in: base, objects: objects, source: nil, rawOrigin: ASPoint(0, 0),
                                                       pixelScale: 1, clipBounds: bounds)
                    return try XCTUnwrap(PixelBufferRGBA(cgImage: XCTUnwrap(base.makeImage())))
                }
                return try XCTUnwrap(PixelBufferRGBA(cgImage: XCTUnwrap(AnnotationRenderer.bakeOutput(
                    rawSelection: image, objects: objects, selectionOrigin: ASPoint(0, 0), pixelScale: 1))))
            }
            func pixel(_ result: PixelBufferRGBA, _ x: Int) -> [UInt8] {
                let offset = (10 * 32 + x) * 4
                return Array(result.rgba[offset..<offset + 4])
            }
            let plain = try render([])
            XCTAssertEqual(try render([glow(2, 2)]).rgba, plain.rgba)
            let a = glow(2, 20)
            let single = try render([a])
            XCTAssertNotEqual(pixel(single, 30), pixel(plain, 30))
            for second in [a, glow(8, 24), glow(8, 16)] {
                let result = try render([a, second])
                for x in [5, 10, 12] { XCTAssertEqual(pixel(result, x), pixel(plain, x)) }
                XCTAssertEqual(pixel(result, 30), pixel(single, 30))
            }
            let box = AnnotationObject(style: style, kind: .rect(a: ASPoint(8, 7), b: ASPoint(16, 13), cornerRadius: 0, filled: true))
            XCTAssertEqual(pixel(try render([a, a, box]), 10), pixel(try render([box]), 10))
        }
    }

    func testMarkerSequenceExhaustionAndLegacyMinimumRendering() throws {
        let doc = AnnotationDocument()
        func marker(_ number: Int) -> AnnotationObject {
            AnnotationObject(style: AnnotationStyle(color: ColorPalette.defaultSwatches[0], lineWidth: 2),
                             kind: .number(center: ASPoint(40, 40), tip: ASPoint(40, 40), number: number, fontSize: 16))
        }
        doc.add(marker(Int.max - 1))
        guard let last = doc.nextMarkerNumber() else { return XCTFail("Missing final marker") }
        XCTAssertEqual(last, Int.max)
        doc.add(marker(last))
        XCTAssertNil(doc.nextMarkerNumber())
        XCTAssertEqual(AnnotationKind.badgeRadius(fontSize: 16, number: Int.min),
                       AnnotationKind.badgeRadius(fontSize: 16, number: Int.max))
        let base = try XCTUnwrap(PixelBufferRGBA(width: 80, height: 80, rgba: Array(repeating: 255, count: 25600)).makeCGImage())
        XCTAssertNotNil(AnnotationRenderer.bakeOutput(rawSelection: base, objects: [marker(Int.min)],
                                                       selectionOrigin: ASPoint(0, 0), pixelScale: 1))
    }

    func testAnnotationDocumentUndoRedoDeleteCurveAndCorner() {
        let doc = AnnotationDocument()
        let style = AnnotationStyle(color: ColorPalette.defaultSwatches[1], lineWidth: 4)

        let r1 = AnnotationObject(style: style, kind: .rect(a: ASPoint(10, 10), b: ASPoint(110, 90), cornerRadius: 0, filled: false))
        doc.add(r1)
        XCTAssertEqual(doc.objects.count, 1)
        XCTAssertEqual(doc.selectedID, r1.id)

        // Corner radius clamping
        doc.updateObject(id: r1.id, recordUndo: true) { obj in
            obj.setCornerRadius(999)
        }
        XCTAssertEqual(doc.selectedObject?.cornerRadius, 40.0) // min(100, 80) / 2 = 40

        // Arrow curve control point & double-click reset to straight
        let a1 = AnnotationObject(style: style, kind: .straightArrow(from: ASPoint(0, 0), to: ASPoint(90, 0)))
        doc.add(a1)
        doc.updateObject(id: a1.id, recordUndo: true) { obj in
            obj.setCurveControlPoint(index: 0, to: ASPoint(30, 45))
        }
        XCTAssertEqual(doc.selectedObject?.curveControlPoints?.c1, ASPoint(30, 45))
        doc.updateObject(id: a1.id, recordUndo: true) { obj in
            XCTAssertTrue(obj.resetCurveToStraight())
            XCTAssertFalse(obj.resetCurveToStraight())
        }

        // Delete selected only removes `a1`, keeping `r1`, and 1 undo restores `a1`!
        XCTAssertTrue(doc.deleteSelected())
        XCTAssertEqual(doc.objects.count, 1)
        XCTAssertEqual(doc.objects.first?.id, r1.id)

        XCTAssertTrue(doc.undo())
        XCTAssertEqual(doc.objects.count, 2)
        XCTAssertTrue(doc.redo())
        XCTAssertEqual(doc.objects.count, 1)

        // Number auto-increment uses max existing + 1
        doc.add(AnnotationObject(style: style, kind: .number(center: ASPoint(20, 20), tip: ASPoint(20, 20), number: 4, fontSize: 20)))
        XCTAssertEqual(doc.nextMarkerNumber(), 5)
    }

    func testLosslessWebPViaImageIORoundtripWithAlphaAndPatterns() throws {
        // Test 1: Solid color (1-symbol simple prefix code)
        let solid = PixelBufferRGBA(width: 48, height: 36, rgba: Array(repeating: 0, count: 48 * 36 * 4).enumerated().map { idx, _ in
            switch idx % 4 {
            case 0: return 30
            case 1: return 136
            case 2: return 229
            default: return 255
            }
        })
        try assertLosslessWebPRoundtrip(solid)

        // Test 2: Translucent gradient + sharp UI borders (Normal prefix codes + LZ77 + Alpha)
        let w = 180, h = 120
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let o = (y * w + x) * 4
                if y < 20 {
                    rgba[o] = 248; rgba[o+1] = 249; rgba[o+2] = 250; rgba[o+3] = 255
                } else {
                    rgba[o] = UInt8((x * 3 + y) & 0xFF)
                    rgba[o+1] = UInt8((y * 5) & 0xFF)
                    rgba[o+2] = UInt8(((x ^ y) * 7) & 0xFF)
                    rgba[o+3] = (x > 40 && x < 80) ? 180 : 255
                }
            }
        }
        try assertLosslessWebPRoundtrip(PixelBufferRGBA(width: w, height: h, rgba: rgba))
    }

    func testVP8LCompactStreamBoundariesMaxCopyLengthMaxDistanceHighEntropyAndOddDimensions() throws {
        // 1. Solid strip > 8192 pixels: exercises multiple max-length bestLen == 4096 copies (12-bit length-1 boundary).
        let maxRunCount = 9_001
        var solidRun = [UInt8](repeating: 0, count: maxRunCount * 4)
        for i in 0..<maxRunCount {
            solidRun[i * 4] = 17
            solidRun[i * 4 + 1] = 203
            solidRun[i * 4 + 2] = 94
            solidRun[i * 4 + 3] = 255
        }
        try assertLosslessWebPRoundtrip(PixelBufferRGBA(width: maxRunCount, height: 1, rgba: solidRun))

        // 2. Boundary distance code near max LZ77 window (65,536 -> distCode = 65,656, 17-bit boundary)
        //    combined with odd dimensions (333 x 217 = 72,261 pixels), high-entropy noise, and semi-transparent alpha.
        let w = 333, h = 217
        let total = w * h
        var rgba = [UInt8](repeating: 255, count: total * 4)
        var rng: UInt64 = 0xD1B54A32D192ED03
        for idx in 0..<total {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            rgba[idx * 4] = UInt8(truncatingIfNeeded: rng >> 32)
            rgba[idx * 4 + 1] = UInt8(truncatingIfNeeded: rng >> 40)
            rgba[idx * 4 + 2] = UInt8(truncatingIfNeeded: rng >> 48)
            rgba[idx * 4 + 3] = (idx % 19 == 0) ? UInt8(180 + Int((rng >> 56) % 75)) : 255
        }
        // Plant exact 6-pixel sequence at idx 100 and repeat it at exact max LZ77 distance 100 + 65536 = 65636
        // and at 100 + 65535 = 65635 to exercise distCode == 65656 and 65655.
        for offset in 0..<6 {
            let src = (100 + offset) * 4
            for dstIdx in [100 + 65536 + offset, 200 + 65535 + offset] where dstIdx < total {
                let dst = dstIdx * 4
                rgba[dst] = rgba[src]
                rgba[dst + 1] = rgba[src + 1]
                rgba[dst + 2] = rgba[src + 2]
                rgba[dst + 3] = 255
            }
            rgba[src + 3] = 255
        }
        // Plant an explicit 4096-pixel run in the middle of high-entropy data to force mixed literal + max-length copy Huffman trees.
        for i in 1000..<(1000 + 4096) {
            let o = i * 4
            rgba[o] = 42; rgba[o + 1] = 128; rgba[o + 2] = 211; rgba[o + 3] = 255
        }
        let complex = PixelBufferRGBA(width: w, height: h, rgba: rgba)
        try assertLosslessWebPRoundtrip(complex)

        // 3. Verify Retina 2x EXIF DPI metadata is still written and decoded cleanly.
        let webp2x = try VP8LLosslessEncoder.encode(complex, scale: 2.0)
        let src = try XCTUnwrap(CGImageSourceCreateWithData(webp2x as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyDPIWidth] as? Double ?? 0, 144.0, accuracy: 0.5)
        XCTAssertEqual(props[kCGImagePropertyDPIHeight] as? Double ?? 0, 144.0, accuracy: 0.5)
    }

    func testVP8LEncodingRespectsImageIOEdgeLimitOnBothAxes() throws {
        for (width, height) in [(16_383, 32), (32, 16_383)] {
            try assertLosslessWebPRoundtrip(PixelBufferRGBA(width: width, height: height,
                rgba: Array(repeating: 255, count: width * height * 4)))
        }
        for (width, height) in [(16_384, 32), (32, 16_384)] {
            let oversized = PixelBufferRGBA(width: width, height: height,
                rgba: Array(repeating: 255, count: width * height * 4))
            XCTAssertThrowsError(try VP8LLosslessEncoder.encode(oversized)) { error in
                guard case ImageEncodingError.webpDimensionsExceeded(let reportedWidth, let reportedHeight) = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
                XCTAssertEqual(reportedWidth, width)
                XCTAssertEqual(reportedHeight, height)
            }
        }
    }

    private func assertLosslessWebPRoundtrip(_ original: PixelBufferRGBA) throws {
        let webpData = try VP8LLosslessEncoder.encode(original)
        guard let src = CGImageSourceCreateWithData(webpData as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let decoded = PixelBufferRGBA(cgImage: cg) else {
            XCTFail("ImageIO failed to decode VP8L output")
            return
        }
        XCTAssertEqual(decoded.width, original.width)
        XCTAssertEqual(decoded.height, original.height)
        for i in 0..<original.rgba.count {
            // Allow <=1 quantization on unpremultiply only when alpha < 255; exact 0 diff when opaque
            let alpha = original.rgba[(i / 4) * 4 + 3]
            let tol = alpha == 255 ? 0 : 1
            if abs(Int(decoded.rgba[i]) - Int(original.rgba[i])) > tol {
                XCTFail("Byte mismatch at \(i): expected \(original.rgba[i]), got \(decoded.rgba[i]) (alpha=\(alpha))")
                return
            }
        }
    }

    private struct SmallSelectionLongshotFixture {
        let selection = PixelRect(x: 0, y: 0, width: 96, height: 60)
        let scrollRegion = PixelRect(x: 0, y: 36, width: 96, height: 144)
        let header: [UInt8]
        let page: [UInt8]
        var stride: Int { selection.width * 4 }

        init() {
            let width = selection.width
            let headerPixel: [UInt8] = [12, 34, 56, 255]
            header = Array(repeating: headerPixel, count: width * 36).flatMap { $0 }
            page = (0..<220).flatMap { row in
                (0..<width).flatMap { column in
                    let red = UInt8((row * 37 + column * 19) % 251)
                    let green = UInt8((row * 53 + column * 13) % 253)
                    let blue = UInt8((row * 17 + column * 31) % 247)
                    return [red, green, blue, UInt8(255)]
                }
            }
        }

        func frame(at offset: Int) throws -> (PixelBufferRGBA, LongshotContext) {
            let window = PixelBufferRGBA(
                width: selection.width, height: 180,
                rgba: header + page[(offset * stride)..<((offset + 144) * stride)]
            )
            return (try XCTUnwrap(window.cropped(to: selection)),
                    LongshotContext(image: window, selection: selection, scrollRegion: scrollRegion))
        }
    }

    func testReconnectMatchesActualRowsInTheMiddleNotJustTheirSignatures() throws {
        let fixture = SmallSelectionLongshotFixture()
        let (initial, context) = try fixture.frame(at: 0)
        let canvas = LongshotCanvas(width: initial.width, frameHeight: initial.height)
        canvas.seed(initial, context: context)
        for position in [12,24,36,48] {
            let (frame, ctx) = try fixture.frame(at: position)
            XCTAssertEqual(canvas.push(frame, context: ctx), .appended(offset: 12, rows: 12))
        }
        let (middle, ctx) = try fixture.frame(at: 19)
        let frozen = canvas.matchSnapshot()
        XCTAssertEqual(frozen.reconnect(middle, context: ctx), .revisited(offset: -29))
        var impostor = middle
        // Alpha is not part of the perceptual signature, but is part of each exact pixel.
        for i in stride(from: 3, to: impostor.rgba.count, by: 4) { impostor.rgba[i] = 254 }
        XCTAssertEqual(canvas.reconnect(impostor, context: ctx), .failed)
        let (checkpoint, checkpointContext) = try fixture.frame(at: 0) // The initial viewport is always a registered checkpoint.
        var wrongCheckpoint = checkpoint
        for i in stride(from: 3, to: wrongCheckpoint.rgba.count, by: 4) { wrongCheckpoint.rgba[i] = 254 }
        XCTAssertEqual(canvas.reconnect(wrongCheckpoint, context: checkpointContext), .failed)
        XCTAssertEqual(canvas.viewportOffset, 48)
    }

    func testLongshotUsesSurroundingContentToStitchSmallSelection() throws {
        let fixture = SmallSelectionLongshotFixture()
        let frame = fixture.frame(at:)
        let (header, page, stride) = (fixture.header, fixture.page, fixture.stride)
        let canvas = LongshotCanvas(width: fixture.selection.width, frameHeight: fixture.selection.height)
        let (first, firstContext) = try frame(0)
        canvas.seed(first, context: firstContext)
        for offset in [12, 24, 36] {
            let (image, context) = try frame(offset)
            XCTAssertEqual(canvas.push(image, context: context), .appended(offset: 12, rows: 12))
        }
        XCTAssertTrue(canvas.isAtStart(first, context: firstContext, positionMatches: true))
        XCTAssertEqual(canvas.offsetFromStart(in: firstContext), 0)
        let (later, laterContext) = try frame(36)
        XCTAssertFalse(canvas.isAtStart(later, context: laterContext, positionMatches: true))
        XCTAssertEqual(canvas.offsetFromStart(in: laterContext), 36)
        XCTAssertEqual(try XCTUnwrap(canvas.exportBuffer()).rgba,
                       header + page[..<((24 + 36) * stride)])

        let (beyondOverlap, distantContext) = try frame(66)
        XCTAssertEqual(canvas.push(beyondOverlap, context: distantContext, downwardOnly: true), .failed)
        XCTAssertEqual(try XCTUnwrap(canvas.exportBuffer()).rgba,
                       header + page[..<((24 + 36) * stride)])

        let (next, nextContext) = try frame(48)
        XCTAssertEqual(canvas.push(next, context: nextContext, downwardOnly: true), .appended(offset: 12, rows: 12))
        XCTAssertEqual(try XCTUnwrap(canvas.exportBuffer()).rgba,
                       header + page[..<((24 + 48) * stride)])

        for offset in [36, 48] {
            let (image, context) = try frame(offset)
            _ = canvas.push(image, context: context)
        }
        XCTAssertEqual(try XCTUnwrap(canvas.exportBuffer()).rgba,
                       header + page[..<((24 + 48) * stride)])

        XCTAssertEqual(canvas.reconnect(first, context: firstContext), .revisited(offset: -48))
        for offset in [12, 24, 36, 48] {
            let (image, context) = try frame(offset)
            XCTAssertEqual(canvas.push(image, context: context, downwardOnly: true), .revisited(offset: 12))
        }
        let (unseen, unseenContext) = try frame(60)
        XCTAssertEqual(canvas.push(unseen, context: unseenContext, downwardOnly: true), .appended(offset: 12, rows: 12))
        XCTAssertEqual(try XCTUnwrap(canvas.exportBuffer()).rgba,
                       header + page[..<((24 + 60) * stride)])

        XCTAssertTrue(canvas.undoLast())
        let (partiallyUndone, undoContext) = try frame(54)
        XCTAssertEqual(canvas.push(partiallyUndone, context: undoContext), .appended(offset: -6, rows: 6))
        XCTAssertEqual(try XCTUnwrap(canvas.exportBuffer()).rgba,
                       header + page[..<((24 + 54) * stride)])

        for offset in [66, 76] {
            let (image, context) = try frame(offset)
            _ = canvas.push(image, context: context, downwardOnly: true)
        }
        canvas.includeVisibleTail()
        canvas.includeVisibleTail()
        XCTAssertEqual(try XCTUnwrap(canvas.exportBuffer()).rgba, header + page)

        XCTAssertTrue(canvas.undoLast())
        XCTAssertEqual(try XCTUnwrap(canvas.exportBuffer()).rgba,
                       header + page[..<((24 + 76) * stride)])

        // The view can return between two previously observed positions.
        let (alreadyCaptured, earlierContext) = try frame(13)
        XCTAssertEqual(canvas.reconnect(alreadyCaptured, context: earlierContext), .revisited(offset: -63))
        XCTAssertEqual(try XCTUnwrap(canvas.exportBuffer()).rgba,
                       header + page[..<((24 + 76) * stride)])
    }

    func testLongshotReseedWithContextClearsStitchedRowsTailAndFailedOffset() throws {
        let fixture = SmallSelectionLongshotFixture()
        let (first, firstContext) = try fixture.frame(at: 24)
        let canvas = LongshotCanvas(width: first.width, frameHeight: first.height, maxHeight: 240)
        canvas.seed(first, context: firstContext)
        let (beforeFirst, earlierContext) = try fixture.frame(at: 12)
        XCTAssertEqual(canvas.push(beforeFirst, context: earlierContext), .appended(offset: -12, rows: 12))
        XCTAssertEqual(canvas.push(first, context: firstContext), .revisited(offset: 12))
        let (afterFirst, laterContext) = try fixture.frame(at: 36)
        XCTAssertEqual(canvas.push(afterFirst, context: laterContext), .appended(offset: 12, rows: 12))
        XCTAssertEqual(canvas.segmentCount, 2)
        let heightWithoutTail = canvas.totalHeight
        canvas.includeVisibleTail()
        XCTAssertGreaterThan(canvas.totalHeight, heightWithoutTail)
        let (tooFar, tooFarContext) = try fixture.frame(at: 66)
        XCTAssertEqual(canvas.push(tooFar, context: tooFarContext, downwardOnly: true,
                                   measurement: LongshotScrollMeasurement(offset: 30)), .failed)
        XCTAssertEqual(canvas.unstitchedOffset, 30)
        XCTAssertGreaterThan(canvas.totalHeight, heightWithoutTail)

        let (replacement, replacementContext) = try fixture.frame(at: 6)
        canvas.seed(replacement, context: replacementContext)
        try assertLongshotReseeded(canvas, with: replacement)
        XCTAssertTrue(canvas.isAtStart(replacement, context: replacementContext, positionMatches: true))

        let fresh = LongshotCanvas(width: canvas.width, frameHeight: canvas.frameHeight,
                                   params: canvas.params, maxHeight: canvas.maxHeight)
        fresh.seed(replacement, context: replacementContext)
        let (next, nextContext) = try fixture.frame(at: 18)
        let expected = fresh.push(next, context: nextContext)
        XCTAssertEqual(expected, .appended(offset: 12, rows: 12))
        XCTAssertEqual(canvas.push(next, context: nextContext), expected)
        XCTAssertEqual(canvas.totalHeight, fresh.totalHeight)
        XCTAssertTrue(canvas.exportBuffer() == fresh.exportBuffer())
    }

    func testLongshotStitchesAcrossLocalAppearanceChange() throws {
        let width = 192
        let height = 140
        let stride = width * 4
        let selection = PixelRect(x: 0, y: 0, width: width, height: height)
        var document = [UInt8](repeating: 255, count: stride * 240)
        for y in 0..<240 {
            for x in 0..<width {
                let index = y * stride + x * 4
                document[index] = UInt8((y * 37 + x * 19) % 251)
                document[index + 1] = UInt8((y * 53 + x * 13) % 253)
                document[index + 2] = UInt8((y * 17 + x * 31) % 247)
            }
        }

        func frame(at offset: Int) -> PixelBufferRGBA {
            PixelBufferRGBA(width: width, height: height,
                            rgba: Array(document[(offset * stride)..<((offset + height) * stride)]))
        }

        let canvas = LongshotCanvas(width: width, frameHeight: height, params: LongshotParams(minRatio: 0.84))
        let first = frame(at: 0)
        canvas.seed(first, context: LongshotContext(image: first, selection: selection))
        let previous = frame(at: 28)
        XCTAssertEqual(canvas.push(previous, context: LongshotContext(image: previous, selection: selection)),
                       .appended(offset: 28, rows: 28))

        var movedBody = frame(at: 72).rgba
        for row in 0..<height {
            let sidebar = (row * stride + 124 * 4)..<((row + 1) * stride)
            movedBody[sidebar] = first.rgba[sidebar]
        }
        let nearStart = PixelBufferRGBA(width: width, height: height, rgba: movedBody)
        let nearStartContext = LongshotContext(image: nearStart, selection: selection)
        XCTAssertEqual(canvas.offsetFromStart(in: nearStartContext), 72)
        XCTAssertFalse(canvas.isAtStart(nearStart, context: nearStartContext, positionMatches: true))

        var obscuredBody = frame(at: 100).rgba
        let independentlyScrollingSidebar = frame(at: 58).rgba
        for y in 0..<height {
            for x in 32..<124 {
                let index = y * stride + x * 4
                obscuredBody[index..<(index + 3)] = [220, 220, 220][...]
            }
            let sidebar = (y * stride + 124 * 4)..<((y + 1) * stride)
            obscuredBody[sidebar] = independentlyScrollingSidebar[sidebar]
        }
        let ambiguous = PixelBufferRGBA(width: width, height: height, rgba: obscuredBody)
        XCTAssertEqual(canvas.push(ambiguous, context: LongshotContext(image: ambiguous, selection: selection),
                                   downwardOnly: true), .failed)

        var changed = frame(at: 100).rgba
        for y in 8..<56 {
            for x in 48..<144 {
                let index = y * stride + x * 4
                changed[index] = 220
                changed[index + 1] = 220
                changed[index + 2] = 220
            }
        }
        let current = PixelBufferRGBA(width: width, height: height, rgba: changed)
        XCTAssertEqual(canvas.push(current, context: LongshotContext(image: current, selection: selection),
                                   downwardOnly: true), .appended(offset: 72, rows: 72))
        XCTAssertTrue(try XCTUnwrap(canvas.exportBuffer()).rgba == document)
    }

    func testLongshotKeepsFixedSidebarOnceAndUsesLastFooter() throws {
        let width = 80
        let height = 100
        let viewport = PixelRect(x: 0, y: 0, width: width, height: height)
        let body = PixelRect(x: 0, y: 20, width: 60, height: 64)
        let stride = width * 4

        func frame(at offset: Int) -> PixelBufferRGBA {
            var bytes = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                for x in 0..<width {
                    let index = y * stride + x * 4
                    if y < body.y {
                        bytes[index] = 22
                    } else if y >= body.maxY {
                        bytes[index] = UInt8(25 + offset)
                    } else if x < body.maxX {
                        let row = y - body.y + offset
                        bytes[index] = UInt8((row * 31 + x * 7) % 253)
                        bytes[index + 1] = UInt8((row * 53 + x * 17) % 251)
                    } else if (body.maxY - 11..<(body.maxY - 7)).contains(y), x < body.maxX + 6 {
                        bytes[index] = 0
                        bytes[index + 1] = 0
                        bytes[index + 2] = 0
                    }
                }
            }
            return PixelBufferRGBA(width: width, height: height, rgba: bytes)
        }

        let canvas = LongshotCanvas(width: width, frameHeight: height, maxHeight: 105)
        let first = frame(at: 0)
        canvas.seed(first, context: LongshotContext(image: first, selection: viewport, scrollRegion: body))
        let next = frame(at: 12)
        XCTAssertEqual(canvas.push(next, context: LongshotContext(image: next, selection: viewport, scrollRegion: body)),
                       .limitReached)
        let output = try XCTUnwrap(canvas.exportBuffer())
        XCTAssertEqual(output.height, 105)
        XCTAssertEqual(output.pixel(x: 61, y: body.maxY - 9).r, 0)
        XCTAssertEqual(output.pixel(x: 61, y: body.maxY + 2).r, 255)
        XCTAssertEqual(output.pixel(x: 13, y: output.height - 1).r, 37)

        let clippedFirstFrame = LongshotCanvas(width: width, frameHeight: height, maxHeight: 72)
        clippedFirstFrame.seed(first)
        XCTAssertEqual(clippedFirstFrame.totalHeight, 72)
        XCTAssertEqual(try XCTUnwrap(clippedFirstFrame.exportBuffer()).rgba, Array(first.rgba.prefix(72 * stride)))
    }

    func testLongshotPreservesVerifiedContentWhenRepeatedRowsMakeMotionAmbiguous() throws {
        let width = 96
        let height = 124
        let selection = PixelRect(x: 0, y: 0, width: width, height: height)
        let stride = width * 4
        let page: [UInt8] = (0..<320).flatMap { row in
            // The first few rows identify the starting position. The remaining rows repeat exactly.
            let stripe = row < 20 ? row + 60 : row % 60
            return (0..<width).flatMap { column in
                let red = UInt8((stripe * 17 + column * 11) % 251)
                let green = UInt8((stripe * 23 + column * 9) % 253)
                let blue = UInt8((stripe * 41 + column * 31) % 247)
                return [red, green, blue, UInt8(255)]
            }
        }

        func frame(at offset: Int) -> PixelBufferRGBA {
            PixelBufferRGBA(width: width, height: height,
                            rgba: Array(page[(offset * stride)..<((offset + height) * stride)]))
        }

        let canvas = LongshotCanvas(width: width, frameHeight: height, params: LongshotParams(minRatio: 0.84))
        let first = frame(at: 0)
        canvas.seed(first, context: LongshotContext(image: first, selection: selection))
        let verified = frame(at: 16)
        XCTAssertEqual(canvas.push(verified, context: LongshotContext(image: verified, selection: selection)),
                       .appended(offset: 16, rows: 16))
        let expected = Array(page[..<((height + 16) * stride)])

        for offset in [88, 76, 28] {
            let ambiguous = frame(at: offset)
            XCTAssertEqual(canvas.push(ambiguous, context: LongshotContext(image: ambiguous, selection: selection),
                                       downwardOnly: true), .failed)
            XCTAssertNil(canvas.unstitchedOffset)
            XCTAssertTrue(try XCTUnwrap(canvas.exportBuffer()).rgba == expected)
        }

        let jumped = frame(at: 88)
        let jumpedContext = LongshotContext(image: jumped, selection: selection)
        XCTAssertEqual(canvas.push(jumped, context: jumpedContext, downwardOnly: true,
                                   measurement: LongshotScrollMeasurement(offset: -48)), .failed)
        XCTAssertEqual(canvas.push(jumped, context: jumpedContext, downwardOnly: true,
                                   measurement: LongshotScrollMeasurement(offset: 72)),
                       .appended(offset: 72, rows: 72))
        XCTAssertTrue(try XCTUnwrap(canvas.exportBuffer()).rgba == Array(page[..<((height + 88) * stride)]))

        let periodic = frame(at: 120)
        let repeated = LongshotContext(image: periodic, selection: selection)
        let atRest = LongshotCanvas(width: width, frameHeight: height)
        atRest.seed(periodic, context: repeated)
        XCTAssertEqual(atRest.push(periodic, context: repeated), .failed)
        XCTAssertEqual(atRest.reconnect(periodic, context: repeated), .failed)
        XCTAssertEqual(atRest.reconnect(periodic, context: repeated, positionIsUnchanged: true), .still)
        XCTAssertEqual(atRest.push(periodic, context: repeated, downwardOnly: true,
                                   measurement: LongshotScrollMeasurement(offset: 60)),
                       .appended(offset: 60, rows: 60))

        // The window may surround the moving viewport with large, empty margins.
        let viewport = 60..<(60 + height)
        let innerSelection = PixelRect(x: 0, y: viewport.lowerBound + 1, width: width, height: 100)
        let nested = LongshotCanvas(width: width, frameHeight: innerSelection.height)
        let margin = [UInt8](repeating: 255, count: 60 * stride)
        func nestedFrame(at offset: Int) throws -> (PixelBufferRGBA, LongshotContext) {
            let capture = PixelBufferRGBA(width: width, height: height + 180,
                                          rgba: margin + frame(at: offset).rgba + margin + margin)
            return (try XCTUnwrap(capture.cropped(to: innerSelection)),
                    LongshotContext(image: capture, selection: innerSelection))
        }
        let (nestedFirst, nestedContext) = try nestedFrame(at: 0)
        nested.seed(nestedFirst, context: nestedContext)
        for (position, movement) in [(16, 16), (88, 72)] {
            let (visible, context) = try nestedFrame(at: position)
            XCTAssertEqual(nested.push(visible, context: context, downwardOnly: true,
                                       measurement: LongshotScrollMeasurement(offset: movement, viewportRows: viewport)),
                           .appended(offset: movement, rows: movement))
        }
        nested.includeVisibleTail()
        XCTAssertTrue(try XCTUnwrap(nested.exportBuffer()).rgba == Array(page[stride..<((height + 88) * stride)]))
    }

    func testLongshotUsesVisibleBodyAtConfirmedEndWithoutScrolling() throws {
        let width = 24
        let selection = PixelRect(x: 0, y: 3, width: width, height: 24)
        let body = PixelRect(x: 0, y: 0, width: width, height: 90)
        let window = PixelBufferRGBA(width: width, height: 100,
                                     rgba: (0..<(width * 100 * 4)).map { UInt8($0 % 251) })
        let crop = try XCTUnwrap(window.cropped(to: selection))
        let canvas = LongshotCanvas(width: width, frameHeight: selection.height)
        canvas.seed(crop, context: LongshotContext(image: window, selection: selection, scrollRegion: body))

        canvas.includeVisibleTail()
        XCTAssertEqual(canvas.exportBuffer(), crop)
        var loadedPixels = window.rgba
        loadedPixels[width * 40 * 4] = 255
        let loaded = PixelBufferRGBA(width: width, height: 100, rgba: loadedPixels)
        XCTAssertEqual(canvas.push(crop, context: LongshotContext(image: loaded, selection: selection, scrollRegion: body),
                                   measurement: LongshotScrollMeasurement(offset: 0)), .still)
        canvas.includeVisibleTail(positionAtRegionEnd: true)
        canvas.includeVisibleTail(positionAtRegionEnd: true)
        XCTAssertEqual(canvas.totalHeight, 87)
        XCTAssertEqual(canvas.exportBuffer(),
                       loaded.cropped(to: PixelRect(x: 0, y: 3, width: width, height: 87)))
        XCTAssertTrue(canvas.undoLast())
        XCTAssertEqual(canvas.exportBuffer(), crop)
    }

    func testLongshotKeepsMovingRowsAtTheBottomOfAnInnerViewport() throws {
        let width = 480
        let viewportHeight = 480
        let movement = 16
        let stride = width * 4
        let selection = PixelRect(x: 0, y: 0, width: width, height: 220)
        let colors: [UInt8] = (0..<(viewportHeight + movement)).flatMap { row in
            (0..<width).flatMap { column in
                let value: UInt8
                if column < 10 || column >= width - 10 {
                    value = row >= 416 ? 230 : 30
                } else {
                    value = UInt8((row * 29 + column * 13) % 251)
                }
                return [value, value, value, UInt8(255)]
            }
        }
        func context(at offset: Int) -> LongshotContext {
            let rows = (offset * stride)..<((offset + viewportHeight) * stride)
            return LongshotContext(
                image: PixelBufferRGBA(width: width, height: viewportHeight, rgba: Array(colors[rows])),
                selection: selection
            )
        }

        let canvas = LongshotCanvas(width: width, frameHeight: selection.height)
        let start = context(at: 0)
        canvas.seed(try XCTUnwrap(start.image.cropped(to: selection)), context: start)
        let end = context(at: movement)
        let measurement = LongshotScrollMeasurement(offset: movement, viewportRows: 0..<viewportHeight)
        XCTAssertEqual(canvas.push(try XCTUnwrap(end.image.cropped(to: selection)), context: end,
                                   downwardOnly: true, measurement: measurement),
                       .appended(offset: movement, rows: movement))
        canvas.includeVisibleTail()
        XCTAssertEqual(canvas.totalHeight, viewportHeight + movement)
        XCTAssertTrue(try XCTUnwrap(canvas.exportBuffer()).rgba == colors)
    }

    private func longshotFrameWithFixedBars(yOffset: Int) -> PixelBufferRGBA {
        let w = 64
        let fh = 60
        var buf = [UInt8](repeating: 255, count: w * fh * 4)
        for y in 0..<fh {
            for x in 0..<w {
                let d = (y * w + x) * 4
                if y < 10 {
                    buf[d] = 12; buf[d+1] = 34; buf[d+2] = UInt8(x * 2)
                } else if y >= 50 {
                    buf[d] = 56; buf[d+1] = 78; buf[d+2] = UInt8(x * 2)
                } else {
                    let sy = yOffset + (y - 10)
                    buf[d] = UInt8((sy * 3) & 0xFF)
                    buf[d+1] = UInt8((x * 7 + sy) & 0xFF)
                    buf[d+2] = UInt8((sy * 13) & 0xFF)
                }
            }
        }
        return PixelBufferRGBA(width: w, height: fh, rgba: buf)
    }

    func testUpwardPagesCopyOnlyNewRowsAndFooterRevisionsShareEqualRows() throws {
        let width = 64, height = 60, stride = width * 4
        let canvas = LongshotCanvas(width: width, frameHeight: height)
        canvas.seed(longshotFrameWithFixedBars(yOffset: 2000))
        var firstInterval = 0
        for step in 1...60 {
            XCTAssertEqual(canvas.push(longshotFrameWithFixedBars(yOffset: 2000 - step * 8)), .appended(offset: -8, rows: 8))
            if step == 30 { firstInterval = canvas.rowStorageWrites }
        }
        XCTAssertEqual(canvas.rowStorageWrites - firstInterval, 30 * 8 * stride)
        let output = try XCTUnwrap(canvas.exportBuffer())
        XCTAssertEqual(output.height, 60 + 60 * 8)
        for y in 10..<(output.height - 10) {
            XCTAssertEqual(output.pixel(x: 30, y: y).r, UInt8(truncatingIfNeeded: (1520 + y - 10) * 3))
        }
        for _ in 0..<60 { XCTAssertTrue(canvas.undoLast()) }
        canvas.seed(longshotFrameWithFixedBars(yOffset: 0))
        for step in 1...60 {
            XCTAssertEqual(canvas.push(longshotFrameWithFixedBars(yOffset: step * 8)), .appended(offset: 8, rows: 8))
        }
        XCTAssertEqual(canvas.footerStorageBytes, canvas.footerHeight * stride)
        for step in 61...70 {
            var next = longshotFrameWithFixedBars(yOffset: step * 8)
            next.rgba[(height - 1) * stride] = UInt8(step)
            XCTAssertEqual(canvas.push(next), .appended(offset: 8, rows: 8))
        }
        XCTAssertEqual(canvas.footerStorageBytes, (canvas.footerHeight + 10) * stride)
        for step in (61...70).reversed() {
            XCTAssertEqual(try XCTUnwrap(canvas.exportBuffer()).pixel(x: 0, y: canvas.totalHeight - 1).r, UInt8(step))
            XCTAssertTrue(canvas.undoLast())
        }
        XCTAssertEqual(canvas.footerStorageBytes, canvas.footerHeight * stride)
    }

    func testLongshotDownwardUpwardFixedHeaderFooterAndUndo() {
        let frameAt = longshotFrameWithFixedBars(yOffset:)
        // Downward scroll with fixed header (10) & footer (10)
        let downCanvas = LongshotCanvas(width: 64, frameHeight: 60)
        downCanvas.seed(frameAt(0))
        XCTAssertEqual(downCanvas.push(frameAt(0)), .still)
        XCTAssertEqual(downCanvas.push(frameAt(12)), .appended(offset: 12, rows: 12))
        XCTAssertEqual(downCanvas.push(frameAt(26)), .appended(offset: 14, rows: 14))
        XCTAssertEqual(downCanvas.headerHeight, 10)
        XCTAssertEqual(downCanvas.footerHeight, 10)
        XCTAssertEqual(downCanvas.totalHeight, 10 + (40 + 12 + 14) + 10)

        // Undo last segment removes 14 rows
        XCTAssertTrue(downCanvas.undoLast())
        XCTAssertEqual(downCanvas.totalHeight, 10 + (40 + 12) + 10)
        XCTAssertNotNil(downCanvas.makeThumbnail(maxWidth: 80, maxHeight: 200))

        // Upward scroll (e.g., scrolling chat history upwards)
        let upCanvas = LongshotCanvas(width: 64, frameHeight: 60)
        upCanvas.seed(frameAt(50))
        XCTAssertEqual(upCanvas.push(frameAt(36)), .appended(offset: -14, rows: 14))
        XCTAssertEqual(upCanvas.totalHeight, 10 + (40 + 14) + 10)
    }

    func testLongshotReseedWithoutContextClearsFixedBarsAndBothDirections() throws {
        let frameAt = longshotFrameWithFixedBars(yOffset:)
        let first = frameAt(50)
        let canvas = LongshotCanvas(width: first.width, frameHeight: first.height, maxHeight: 160)
        canvas.seed(first)
        XCTAssertEqual(canvas.push(frameAt(36)), .appended(offset: -14, rows: 14))
        XCTAssertEqual(canvas.push(first), .appended(offset: 14, rows: 14))
        XCTAssertEqual(canvas.segmentCount, 2)
        XCTAssertEqual(canvas.headerHeight, 10)
        XCTAssertEqual(canvas.footerHeight, 10)

        let replacement = frameAt(0)
        canvas.seed(replacement)
        try assertLongshotReseeded(canvas, with: replacement)

        let fresh = LongshotCanvas(width: canvas.width, frameHeight: canvas.frameHeight,
                                   params: canvas.params, maxHeight: canvas.maxHeight)
        fresh.seed(replacement)
        let next = frameAt(12)
        let expected = fresh.push(next)
        XCTAssertEqual(expected, .appended(offset: 12, rows: 12))
        XCTAssertEqual(canvas.push(next), expected)
        XCTAssertEqual(canvas.totalHeight, fresh.totalHeight)
        XCTAssertTrue(canvas.exportBuffer() == fresh.exportBuffer())
    }

    private func assertLongshotReseeded(
        _ canvas: LongshotCanvas, with replacement: PixelBufferRGBA, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        // Check caches first: the old exporter traps on stale bytes when its reported height is only the new seed.
        _ = try XCTUnwrap(canvas.contentHeight == 0 ? true : nil, "Reseed kept old body rows", file: file, line: line)
        XCTAssertTrue(canvas.exportBuffer() == replacement, file: file, line: line)
        XCTAssertNotNil(canvas.makeThumbnail(maxWidth: 80, maxHeight: 200), file: file, line: line)
        XCTAssertEqual(canvas.totalHeight, replacement.height, file: file, line: line)
        XCTAssertEqual(canvas.headerHeight, 0, file: file, line: line)
        XCTAssertEqual(canvas.footerHeight, 0, file: file, line: line)
        XCTAssertEqual(canvas.viewportOffset, 0, file: file, line: line)
        XCTAssertEqual(canvas.segmentCount, 0, file: file, line: line)
        XCTAssertNil(canvas.unstitchedOffset, file: file, line: line)
        XCTAssertFalse(canvas.canUndo, file: file, line: line)
        XCTAssertFalse(canvas.undoLast(), file: file, line: line)
    }

    func testOCRLinesJoinerCJKAndOutOfOrderSorting() {
        XCTAssertEqual(
            OCRLinesJoiner.joinSegments([OCRTextSegment(left: 0, top: 0, bottom: 16, words: ["你", "好", "世界"])]),
            "你好世界"
        )
        XCTAssertEqual(
            OCRLinesJoiner.joinSegments([OCRTextSegment(left: 0, top: 0, bottom: 16, words: ["Hello", "World"])]),
            "Hello World"
        )
        XCTAssertEqual(
            OCRLinesJoiner.joinSegments([OCRTextSegment(left: 0, top: 0, bottom: 16, words: ["使用", "macOS", "15", "系统"])]),
            "使用macOS 15系统"
        )
        // Out-of-order multi-segment visual row sorting
        let segs = [
            OCRTextSegment(left: 26, top: 58, bottom: 74, words: ["第一行"]),
            OCRTextSegment(left: 25, top: 82, bottom: 98, words: ["第二行"]),
            OCRTextSegment(left: 236, top: 58, bottom: 74, words: ["中段"]),
            OCRTextSegment(left: 640, top: 58, bottom: 74, words: ["尾段"]),
        ]
        XCTAssertEqual(OCRLinesJoiner.joinSegments(segs), "第一行中段尾段\n第二行")
        XCTAssertEqual(
            OCRLinesJoiner.joinSegments([OCRTextSegment(left: 0, top: 0, bottom: 16, words: ["讠 兑", "你 好"])]),
            "讠兑你好"
        )
    }

    func testOCRParagraphMergeAndLegacyConfigCompat() throws {
        let wrappedCJK = "这是一段被PDF强制\n折行的中文说明文字\n\n• 第一条特性\n• 第二条特性"
        XCTAssertEqual(
            OCRLinesJoiner.mergeWrappedParagraphs(wrappedCJK),
            "这是一段被PDF强制折行的中文说明文字\n\n• 第一条特性\n\n• 第二条特性"
        )

        let wrappedEnglish = "Offline Vision recog-\nnition runs locally on\nmacOS without cloud."
        XCTAssertEqual(
            OCRLinesJoiner.mergeWrappedParagraphs(wrappedEnglish),
            "Offline Vision recognition runs locally on macOS without cloud."
        )

        // Legacy v0.1.0 OcrConfig & HotkeyConfig without v0.2.0 keys must decode seamlessly
        let legacyOcrJSON = #"{"autoCopy":true,"language":"zh-Hans"}"#.data(using: .utf8)!
        let decodedOcr = try JSONDecoder().decode(OcrConfig.self, from: legacyOcrJSON)
        XCTAssertTrue(decodedOcr.autoCopy)
        XCTAssertEqual(decodedOcr.language, "zh-Hans")
        XCTAssertFalse(decodedOcr.mergeLineBreaks)
        XCTAssertTrue(decodedOcr.detectBarcodes)

        let legacyHotkeyJSON = #"{"screenshot":{"keyCode":122,"modifiers":0}}"#.data(using: .utf8)!
        let decodedHK = try JSONDecoder().decode(HotkeyConfig.self, from: legacyHotkeyJSON)
        XCTAssertEqual(decodedHK.ocrCapture.displayString(in: .zhHans), "⌃F")

        // Legacy v0.2.x AirSnipConfig JSON without smartPngCompression must upgrade with smartPngCompression == true!
        let legacyConfigJSON = #"{"autoStart":false,"theme":"follow","windowSnap":true}"#.data(using: .utf8)!
        let decodedCfg = try JSONDecoder().decode(AirSnipConfig.self, from: legacyConfigJSON)
        XCTAssertTrue(decodedCfg.smartPngCompression)
        XCTAssertTrue(decodedCfg.compressClipboardPng)
        XCTAssertEqual(decodedCfg.pngCompressionQuality, .visuallyLossless)
        XCTAssertTrue(decodedCfg.nameStyle.formatBaseName().hasPrefix("isnip-"))
    }

    func testOCRCopyCloseDefaultsOnAndPersistsAnExplicitOffSetting() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.json")

        func savedCloseAfterCopy(_ config: AirSnipConfig) throws -> Bool? {
            try config.save(to: url)
            let contents = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let ocr = try XCTUnwrap(contents["ocr"] as? [String: Any])
            return ocr["closeAfterCopy"] as? Bool
        }

        XCTAssertEqual(try savedCloseAfterCopy(AirSnipConfig()), true)
        try Data(#"{"ocr":{"language":"en-US"}}"#.utf8).write(to: url)
        XCTAssertEqual(try savedCloseAfterCopy(AirSnipConfig.load(from: url)), true)
        try Data(#"{"ocr":{"closeAfterCopy":false}}"#.utf8).write(to: url)
        XCTAssertEqual(try savedCloseAfterCopy(AirSnipConfig.load(from: url)), false)
    }

    func testPngSmartCompressorPipelineShrinksAndPreservesValidImage() throws {
        XCTAssertTrue(PngSmartCompressor.hasBundledOrSystemTools)
        let w = 520
        let h = 340
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            XCTFail("Failed to create CGContext")
            return
        }

        // Render a realistic multi-stop macOS wallpaper + anti-aliased translucent UI cards
        let bgColors = [
            CGColor(srgbRed: 0.07, green: 0.19, blue: 0.48, alpha: 1.0),
            CGColor(srgbRed: 0.16, green: 0.48, blue: 0.84, alpha: 1.0),
            CGColor(srgbRed: 0.92, green: 0.56, blue: 0.34, alpha: 1.0),
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 0.55, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: 0, y: CGFloat(h)),
                end: CGPoint(x: CGFloat(w), y: 0),
                options: []
            )
        }
        for i in 0..<6 {
            let fi = CGFloat(i)
            ctx.setFillColor(CGColor(srgbRed: 0.98, green: 0.99, blue: 1.0, alpha: 0.82 - fi * 0.08))
            let card = CGPath(
                roundedRect: CGRect(x: 36 + fi * 22, y: 28 + fi * 18, width: 260, height: 140),
                cornerWidth: 14,
                cornerHeight: 14,
                transform: nil
            )
            ctx.addPath(card)
            ctx.fillPath()
        }
        guard let cg = ctx.makeImage() else {
            XCTFail("Failed to build realistic screenshot CGImage")
            return
        }

        let rawPng = try ImageEncoder.encode(cg, format: .png, scale: 2.0)

        // Live clipboard path: fast pngquant quantization preserves geometry and shrinks payload
        let clipboard = PngSmartCompressor.clipboardPNG(rawPng, quality: .balanced)
        XCTAssertNotEqual(clipboard.source, .original)
        XCTAssertLessThan(clipboard.data.count, rawPng.count)
        let clipSrc = try XCTUnwrap(CGImageSourceCreateWithData(clipboard.data as CFData, nil))
        let clipDecoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(clipSrc, 0, nil))
        XCTAssertEqual(clipDecoded.width, w)
        XCTAssertEqual(clipDecoded.height, h)

        // Live disk delivery path: PNGFileDelivery invokes both pngquant and oxipng and replaces atomically
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("isnip-png-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("shot.png")
        let delivery = PNGFileDelivery(registry: dir.appendingPathComponent("owners"), supervisor: HelperSupervisor())
        let lock = NSLock()
        var invokedHelpers: [String] = []
        delivery.helper = { name in
            let resolved = PngSmartCompressor.resolveHelperBinary(named: name)
            if resolved != nil { lock.withLock { invokedHelpers.append(name) } }
            return resolved
        }
        let finished = expectation(description: "PNGFileDelivery optimization completed")
        var outcome: PNGOptimizationOutcome?
        delivery.save(.image(cg, scale: 2.0), target: try XCTUnwrap(SaveTarget.inspect(target)),
                      optimize: true, quality: .visuallyLossless,
                      original: { if case .failure(let error) = $0 { XCTFail("original write failed: \(error)"); finished.fulfill() } },
                      finished: { outcome = $0; finished.fulfill() })
        wait(for: [finished], timeout: 20)
        XCTAssertEqual(lock.withLock { invokedHelpers }, ["pngquant", "oxipng"])
        let diskData = try Data(contentsOf: target)
        XCTAssertEqual(outcome, .replaced(bytes: diskData.count))
        XCTAssertLessThan(diskData.count, (rawPng.count * 65) / 100)

        let src = try XCTUnwrap(CGImageSourceCreateWithData(diskData as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        XCTAssertEqual(try XCTUnwrap(props[kCGImagePropertyDPIWidth] as? Double), 144.0, accuracy: 0.5)
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        XCTAssertEqual(decoded.width, w)
        XCTAssertEqual(decoded.height, h)
    }

    func testDefaultSilentSaveConfigAndBackwardCompatibility() throws {
        var cfg = AirSnipConfig()
        XCTAssertFalse(cfg.askBeforeSave)
        XCTAssertNil(cfg.lastSaveDirectory)

        // Legacy JSON without askBeforeSave decodes to false (silent save by default)
        let legacyJSON = Data(#"{"lastSaveFormat":"png","smartPngCompression":true}"#.utf8)
        let fromLegacy = try JSONDecoder().decode(AirSnipConfig.self, from: legacyJSON)
        XCTAssertFalse(fromLegacy.askBeforeSave)

        // Explicit toggle persists cleanly
        cfg.askBeforeSave = true
        cfg.lastSaveDirectory = "/tmp/isnip-custom"
        let encoded = try JSONEncoder().encode(cfg)
        let roundtrip = try JSONDecoder().decode(AirSnipConfig.self, from: encoded)
        XCTAssertTrue(roundtrip.askBeforeSave)
        XCTAssertEqual(roundtrip.lastSaveDirectory, "/tmp/isnip-custom")
    }

    func testPinHistoryLimitDefaultsMigrationAndPersistence() throws {
        XCTAssertEqual(AirSnipConfig().pinHistoryLimit, 20)
        XCTAssertNil(AirSnipConfig().pinHistoryDirectory)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.json")
        try Data(#"{"pinMaxCount":35,"pinPosition":"center","pinBorder":false}"#.utf8).write(to: url)

        var config = AirSnipConfig.load(from: url)
        XCTAssertEqual(config.pinHistoryLimit, 20)
        XCTAssertEqual(config.pinMaxCount, 35)
        XCTAssertEqual(config.pinPosition, .center)
        XCTAssertFalse(config.pinBorder)

        for limit in [0, 50] {
            config.pinHistoryLimit = limit
            config.pinHistoryDirectory = limit == 0 ? nil : dir.path
            try config.save(to: url)
            XCTAssertEqual(AirSnipConfig.load(from: url), config)
        }

        for (stored, expected) in [(-1, 0), (51, 50)] {
            let data = Data("{\"pinHistoryLimit\":\(stored)}".utf8)
            let decoded = try JSONDecoder().decode(AirSnipConfig.self, from: data)
            XCTAssertEqual(decoded.pinHistoryLimit, expected)
        }
    }

    func testPureRedThinDefaultMigrationAndFullOptionPersistence() throws {
        let fresh = AirSnipConfig()
        XCTAssertEqual(fresh.swatchColors[1], RGBAColor(r: 255, g: 0, b: 0))
        XCTAssertEqual(fresh.activeColorIndex, 1)
        XCTAssertEqual(fresh.defaultLineWidth, 2.0)
        XCTAssertFalse(fresh.defaultFillEnabled)
        XCTAssertFalse(fresh.defaultFontBold)
        XCTAssertFalse(fresh.defaultFontItalic)
        XCTAssertEqual(fresh.defaultNumberFontSize, 20.0)

        // Legacy v0.3.4 config with old #E53935 (229,57,53) and 4px migrates once to #FF0000 and 2px
        let legacyJSON = Data(#"""
        {
          "defaultLineWidth": 4,
          "swatchColors": [
            {"r":255,"g":255,"b":255,"a":255},
            {"r":229,"g":57,"b":53,"a":255},
            {"r":251,"g":140,"b":0,"a":255},
            {"r":67,"g":160,"b":71,"a":255},
            {"r":30,"g":136,"b":229,"a":255}
          ]
        }
        """#.utf8)
        var migrated = try JSONDecoder().decode(AirSnipConfig.self, from: legacyJSON)
        XCTAssertEqual(migrated.swatchColors[1], RGBAColor(r: 255, g: 0, b: 0))
        XCTAssertEqual(migrated.defaultLineWidth, 2.0)
        XCTAssertTrue(migrated.styleDefaultsMigratedV2)

        // Subsequent user option changes (including choosing 4px medium or fill) persist faithfully
        migrated.defaultLineWidth = 4.0
        migrated.defaultFillEnabled = true
        migrated.defaultBlurRadius = 28.0
        migrated.defaultFontSize = 30.0
        migrated.defaultFontBold = true
        migrated.defaultFontItalic = true
        migrated.defaultNumberFontSize = 26.0
        migrated.activeColorIndex = 4
        let saved = try JSONEncoder().encode(migrated)
        let reloaded = try JSONDecoder().decode(AirSnipConfig.self, from: saved)
        XCTAssertEqual(reloaded.defaultLineWidth, 4.0)
        XCTAssertTrue(reloaded.defaultFillEnabled)
        XCTAssertEqual(reloaded.defaultBlurRadius, 28.0)
        XCTAssertEqual(reloaded.defaultFontSize, 30.0)
        XCTAssertTrue(reloaded.defaultFontBold)
        XCTAssertTrue(reloaded.defaultFontItalic)
        XCTAssertEqual(reloaded.defaultNumberFontSize, 26.0)
        XCTAssertEqual(reloaded.activeColorIndex, 4)
    }

    func testLongshotAutoPagingSparseWebpageScrollbarAndFixedSidebar() {
        // 1. Sparse 90%-white webpage with a moving right-edge macOS scrollbar thumb + bottom detection
        let w = 240
        let fh = 120
        let pageH = 320
        var page = [UInt8](repeating: 255, count: w * pageH * 4)
        // Render sparse dark text paragraphs (only ~12% of rows have text; 88% pure white)
        for block in stride(from: 18, to: pageH - 16, by: 38) {
            for row in 0..<5 {
                let y = block + row
                for x in 24..<(w - 32) {
                    if ((x + block * 7 + row * 13) % 5) != 0 {
                        let o = (y * w + x) * 4
                        page[o] = UInt8((30 + block) & 0xFF)
                        page[o + 1] = UInt8((40 + row * 25) & 0xFF)
                        page[o + 2] = UInt8((60 + (x % 90)) & 0xFF)
                        page[o + 3] = 255
                    }
                }
            }
        }

        func renderWebFrame(scrollY: Int) -> PixelBufferRGBA {
            let clampedY = max(0, min(pageH - fh, scrollY))
            var frame = Array(page[(clampedY * w * 4)..<((clampedY + fh) * w * 4)])
            // Overlay a moving scrollbar thumb on the rightmost 14px (moves opposite to content!)
            let thumbTop = (clampedY * (fh - 34)) / max(1, pageH - fh)
            for y in thumbTop..<(thumbTop + 34) {
                for x in (w - 14)..<(w - 3) {
                    let o = (y * w + x) * 4
                    frame[o] = 120; frame[o + 1] = 124; frame[o + 2] = 130; frame[o + 3] = 255
                }
            }
            return PixelBufferRGBA(width: w, height: fh, rgba: frame)
        }

        let canvas = LongshotCanvas(width: w, frameHeight: fh, params: LongshotParams(minRatio: 0.84, minFixedRows: 8))
        canvas.seed(renderWebFrame(scrollY: 0))
        XCTAssertEqual(canvas.push(renderWebFrame(scrollY: 36)), .appended(offset: 36, rows: 36))
        XCTAssertEqual(canvas.push(renderWebFrame(scrollY: 72)), .appended(offset: 36, rows: 36))
        XCTAssertEqual(canvas.push(renderWebFrame(scrollY: 108)), .appended(offset: 36, rows: 36))
        XCTAssertEqual(canvas.push(renderWebFrame(scrollY: 144)), .appended(offset: 36, rows: 36))
        XCTAssertEqual(canvas.push(renderWebFrame(scrollY: 180)), .appended(offset: 36, rows: 36))
        XCTAssertEqual(canvas.push(renderWebFrame(scrollY: 200)), .appended(offset: 20, rows: 20))
        // Bottom reached -> subsequent auto-scroll ticks yield `.still`
        XCTAssertEqual(canvas.push(renderWebFrame(scrollY: 200)), .still)
        XCTAssertEqual(canvas.push(renderWebFrame(scrollY: 200)), .still)
        XCTAssertEqual(canvas.headerHeight, 0)
        XCTAssertEqual(canvas.footerHeight, 0)
        XCTAssertEqual(canvas.totalHeight, pageH)

        // 2. Webpage with fixed left sidebar (0..<52 static) + scrolling article on right (52..<240)
        func renderSidebarFrame(scrollY: Int) -> PixelBufferRGBA {
            var buf = [UInt8](repeating: 255, count: w * 100 * 4)
            for y in 0..<100 {
                for x in 0..<w {
                    let dst = (y * w + x) * 4
                    if x < 52 {
                        // Static left navigation sidebar with distinct per-row items
                        buf[dst] = UInt8((y * 9) & 0xFF)
                        buf[dst + 1] = UInt8((40 + y * 5) & 0xFF)
                        buf[dst + 2] = 95
                        buf[dst + 3] = 255
                    } else {
                        let sy = scrollY + y
                        buf[dst] = UInt8((sy * 7) & 0xFF)
                        buf[dst + 1] = UInt8((x * 3 + sy * 11) & 0xFF)
                        buf[dst + 2] = UInt8((sy * 17) & 0xFF)
                        buf[dst + 3] = 255
                    }
                }
            }
            return PixelBufferRGBA(width: w, height: 100, rgba: buf)
        }

        let sidebarCanvas = LongshotCanvas(width: w, frameHeight: 100, params: LongshotParams(minRatio: 0.84, minFixedRows: 8))
        sidebarCanvas.seed(renderSidebarFrame(scrollY: 0))
        XCTAssertEqual(sidebarCanvas.push(renderSidebarFrame(scrollY: 28)), .appended(offset: 28, rows: 28))
        XCTAssertEqual(sidebarCanvas.push(renderSidebarFrame(scrollY: 58)), .appended(offset: 30, rows: 30))
        XCTAssertEqual(sidebarCanvas.totalHeight, 158)
    }

    func testLongshotAutoScrollConfigAndConflictFreeMigration() throws {
        let cfg = AirSnipConfig()
        XCTAssertTrue(cfg.longshotAutoScroll)
        XCTAssertEqual(cfg.longshotScrollSpeed, .normal)
        XCTAssertEqual(cfg.hotkeys.longshotCapture, HotkeyBinding(keyCode: kVK_ANSI_D, modifiers: [.control]))
        XCTAssertTrue(cfg.hotkeyConflicts().isEmpty)

        // Legacy config where user had already bound ⌃D (keyCode 2, modifiers 2) to `screenshot` -> `longshotCapture` falls back to `.unbound` cleanly
        let legacyConflictJSON = Data(#"""
        {
          "hotkeys": {
            "screenshot": { "keyCode": 2, "modifiers": 2 }
          }
        }
        """#.utf8)
        let migrated = try JSONDecoder().decode(AirSnipConfig.self, from: legacyConflictJSON)
        XCTAssertEqual(migrated.hotkeys.screenshot, HotkeyBinding(keyCode: kVK_ANSI_D, modifiers: [.control]))
        XCTAssertTrue(migrated.hotkeys.longshotCapture.isUnbound)
        XCTAssertTrue(migrated.hotkeyConflicts().isEmpty)

        // Persisting auto-scroll speed & toggle
        var custom = AirSnipConfig()
        custom.longshotAutoScroll = false
        custom.longshotScrollSpeed = .fast
        let data = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(AirSnipConfig.self, from: data)
        XCTAssertFalse(decoded.longshotAutoScroll)
        XCTAssertEqual(decoded.longshotScrollSpeed, .fast)
    }

    func testWindowSnapZOrderOcclusionPreventsBackgroundSplitThroughMaximizedBrowser() {
        let screen = ASRect(x: 0, y: 0, width: 1470, height: 956)
        // Exact real-world layout: maximized Chrome (1470x841) in front of two 735pt half-screen Terminal windows!
        let floatingWeChat = WindowSnapCandidate.make(
            localRect: ASRect(x: 594, y: 266, width: 280, height: 380),
            screenSize: screen
        )!
        let maximizedChrome = WindowSnapCandidate.make(
            localRect: ASRect(x: 0, y: 33, width: 1470, height: 841),
            screenSize: screen
        )!
        let hiddenLeftHalfTerminal = WindowSnapCandidate.make(
            localRect: ASRect(x: 0, y: 33, width: 735, height: 843),
            screenSize: screen
        )!
        let hiddenRightHalfTerminal = WindowSnapCandidate.make(
            localRect: ASRect(x: 735, y: 33, width: 735, height: 843),
            screenSize: screen
        )!

        XCTAssertFalse(floatingWeChat.isMaximizedLike)
        XCTAssertTrue(maximizedChrome.isMaximizedLike)
        XCTAssertFalse(hiddenLeftHalfTerminal.isMaximizedLike)
        XCTAssertFalse(hiddenRightHalfTerminal.isMaximizedLike)

        // Case 1: Chrome frontmost over two half-screen Terminals
        let chromeInFront = [maximizedChrome, hiddenLeftHalfTerminal, hiddenRightHalfTerminal]
        // In normal screenshot mode (`allowMaximizedSnap: false`), hovering Chrome returns `nil`
        // and NEVER pierces through Chrome to ghost-highlight the hidden 735pt half-screen Terminals!
        XCTAssertNil(WindowSnapResolver.resolve(at: ASPoint(350, 400), candidatesFrontToBack: chromeInFront, allowMaximizedSnap: false))
        XCTAssertNil(WindowSnapResolver.resolve(at: ASPoint(1100, 400), candidatesFrontToBack: chromeInFront, allowMaximizedSnap: false))

        // In Page Longshot mode (`allowMaximizedSnap: true`), hovering Chrome snaps cleanly to the FULL 1470x841 Chrome window!
        XCTAssertEqual(
            WindowSnapResolver.resolve(at: ASPoint(350, 400), candidatesFrontToBack: chromeInFront, allowMaximizedSnap: true),
            ASRect(x: 0, y: 33, width: 1470, height: 841)
        )
        XCTAssertEqual(
            WindowSnapResolver.resolve(at: ASPoint(1100, 400), candidatesFrontToBack: chromeInFront, allowMaximizedSnap: true),
            ASRect(x: 0, y: 33, width: 1470, height: 841)
        )

        // Case 2: Small floating window (WeChat) in front of maximized Chrome -> snaps to WeChat when hovered
        let weChatOverChrome = [floatingWeChat, maximizedChrome, hiddenLeftHalfTerminal, hiddenRightHalfTerminal]
        XCTAssertEqual(
            WindowSnapResolver.resolve(at: ASPoint(650, 350), candidatesFrontToBack: weChatOverChrome, allowMaximizedSnap: false),
            ASRect(x: 594, y: 266, width: 280, height: 380)
        )
        XCTAssertNil(WindowSnapResolver.resolve(at: ASPoint(200, 350), candidatesFrontToBack: weChatOverChrome, allowMaximizedSnap: false))
    }

    func testWindowCaptureOverlappingStackCycleAndDropShadowTransparency() throws {
        let screen = ASRect(x: 0, y: 0, width: 1470, height: 956)
        let topTerminal = WindowSnapCandidate.make(
            windowID: 101,
            localRect: ASRect(x: 0, y: 33, width: 735, height: 843),
            ownerName: "终端",
            title: "zsh",
            screenSize: screen
        )!
        let midCloudDesk = WindowSnapCandidate.make(
            windowID: 202,
            localRect: ASRect(x: 95, y: 53, width: 1280, height: 763),
            ownerName: "CloudDesk",
            title: "Workspace",
            screenSize: screen
        )!
        let backChrome = WindowSnapCandidate.make(
            windowID: 303,
            localRect: ASRect(x: 0, y: 33, width: 1470, height: 841),
            ownerName: "Google Chrome",
            title: "GitHub",
            screenSize: screen
        )!
        let stack = [topTerminal, midCloudDesk, backChrome]
        let pt = ASPoint(300, 300)

        let hits = WindowSnapResolver.candidatesContaining(at: pt, candidatesFrontToBack: stack, allowMaximizedSnap: true)
        XCTAssertEqual(hits.map(\.windowID), [101, 202, 303])
        XCTAssertEqual(WindowSnapResolver.resolveCandidate(at: pt, candidatesFrontToBack: stack, allowMaximizedSnap: true, depthIndex: 0)?.windowID, 101)
        XCTAssertEqual(WindowSnapResolver.resolveCandidate(at: pt, candidatesFrontToBack: stack, allowMaximizedSnap: true, depthIndex: 1)?.windowID, 202)
        XCTAssertEqual(WindowSnapResolver.resolveCandidate(at: pt, candidatesFrontToBack: stack, allowMaximizedSnap: true, depthIndex: 2)?.windowID, 303)
        XCTAssertEqual(WindowSnapResolver.resolveCandidate(at: pt, candidatesFrontToBack: stack, allowMaximizedSnap: true, depthIndex: 3)?.windowID, 101)

        // Verify HotkeyConfig ⌃S default + legacy conflict avoidance
        let defaultCfg = AirSnipConfig()
        XCTAssertEqual(defaultCfg.hotkeys.windowCapture, HotkeyBinding(keyCode: kVK_ANSI_S, modifiers: [.control]))
        XCTAssertTrue(defaultCfg.windowCaptureShadow)
        XCTAssertTrue(defaultCfg.hotkeyConflicts().isEmpty)

        let ctrlSOccupiedJSON = Data(#"""
        {
          "hotkeys": {
            "pin": { "keyCode": 1, "modifiers": 2 }
          }
        }
        """#.utf8)
        let migrated = try JSONDecoder().decode(AirSnipConfig.self, from: ctrlSOccupiedJSON)
        XCTAssertEqual(migrated.hotkeys.pin, HotkeyBinding(keyCode: kVK_ANSI_S, modifiers: [.control]))
        XCTAssertTrue(migrated.hotkeys.windowCapture.isUnbound)
        XCTAssertTrue(migrated.hotkeyConflicts().isEmpty)

        // Verify Window Drop Shadow preserves transparent rounded corners & 1:1 unscaled center pixels
        let w = 240, h = 160
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: w, height: h), cornerWidth: 20, cornerHeight: 20, transform: nil))
        ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.52, blue: 0.96, alpha: 1.0))
        ctx.fillPath()
        let winImg = try XCTUnwrap(ctx.makeImage())
        let shadowed = try XCTUnwrap(AnnotationRenderer.applyWindowDropShadow(to: winImg, scale: 2.0))
        XCTAssertEqual(shadowed.width, w + 136)
        XCTAssertEqual(shadowed.height, h + 136)
        let shadowedBuf = try XCTUnwrap(PixelBufferRGBA(cgImage: shadowed))
        XCTAssertEqual(shadowedBuf.pixel(x: 0, y: 0).a, 0)
        XCTAssertEqual(shadowedBuf.pixel(x: shadowed.width / 2, y: shadowed.height / 2).a, 255)
        let shadowSample = shadowedBuf.pixel(x: shadowed.width / 2, y: 44 + h + 12)
        XCTAssertGreaterThan(shadowSample.a, 0)
        XCTAssertLessThan(shadowSample.a, 255)
    }

    func testLongshotInfiniteScrollDynamicContentRefreshAndTransientFailureRecovery() throws {
        let width = 180
        let frameH = 120
        let totalDocH = 360

        // Build a richly textured synthetic document (`y = 0..<360`)
        var doc = [UInt8](repeating: 255, count: width * totalDocH * 4)
        for y in 0..<totalDocH {
            for x in 0..<width {
                let o = (y * width + x) * 4
                let band = (y / 7)
                doc[o] = UInt8((band * 37 + x * 3) & 0xFF)
                doc[o + 1] = UInt8((band * 73 + y * 5) & 0xFF)
                doc[o + 2] = UInt8((band * 19 + (x ^ y)) & 0xFF)
                doc[o + 3] = 255
            }
        }

        func sliceFrame(scrollY: Int, skeletonBottomRows: Int = 0) -> PixelBufferRGBA {
            var rgba = Array(doc[(scrollY * width * 4)..<((scrollY + frameH) * width * 4)])
            if skeletonBottomRows > 0 {
                // Simulate an infinite-scroll "Loading..." placeholder at the bottom of the viewport before new items appear
                let startY = max(0, frameH - skeletonBottomRows)
                for y in startY..<frameH {
                    for x in 0..<width {
                        let o = (y * width + x) * 4
                        rgba[o] = 230
                        rgba[o + 1] = 232
                        rgba[o + 2] = 236
                        rgba[o + 3] = 255
                    }
                }
            }
            return PixelBufferRGBA(width: width, height: frameH, rgba: rgba)
        }

        let canvas = LongshotCanvas(
            width: width,
            frameHeight: frameH,
            params: LongshotParams(minRatio: 0.84, minFixedRows: 8),
            maxHeight: 30000
        )

        // 1. Seed initial viewport (`scrollY = 0`), then scroll to `scrollY = 30` where bottom 34 rows still show a loading skeleton!
        canvas.seed(sliceFrame(scrollY: 0))
        let r1 = canvas.push(sliceFrame(scrollY: 30, skeletonBottomRows: 34))
        XCTAssertEqual(r1, .appended(offset: 30, rows: 30))
        XCTAssertEqual(canvas.totalHeight, 150)

        // 2. Transient mid-reflow frame (garbage noise) MUST NOT clobber `prevFrame`!
        let transientNoise = PixelBufferRGBA(width: width, height: frameH, rgba: [UInt8](repeating: 128, count: width * frameH * 4))
        XCTAssertEqual(canvas.push(transientNoise), .failed)

        // 3. Next frame settles at `scrollY = 66` WITH the newly loaded real content replacing the 34-row skeleton!
        //    Upper anchored band locks exact `offset = 36`, refreshes the skeleton rows in-place, and appends the new 36 rows!
        let r2 = canvas.push(sliceFrame(scrollY: 66, skeletonBottomRows: 0))
        XCTAssertEqual(r2, .appended(offset: 36, rows: 36))
        XCTAssertEqual(canvas.totalHeight, 186)

        let exported = try XCTUnwrap(canvas.exportBuffer())
        XCTAssertEqual(exported.height, 186)
        // Verify that row 130 (which used to be grey `230,232,236` skeleton at `scrollY=30`) was refreshed to true document pixels!
        let refreshedPx = exported.pixel(x: 90, y: 130)
        let expectedDocOffset = (130 * width + 90) * 4
        XCTAssertEqual(refreshedPx.r, doc[expectedDocOffset])
        XCTAssertEqual(refreshedPx.g, doc[expectedDocOffset + 1])
        XCTAssertEqual(refreshedPx.b, doc[expectedDocOffset + 2])

        let selected = PixelRect(x: 0, y: 0, width: width, height: frameH)
        let visibleCanvas = LongshotCanvas(width: width, frameHeight: frameH,
                                           params: LongshotParams(minRatio: 0.84, minFixedRows: 8))
        let visibleFirst = sliceFrame(scrollY: 0)
        visibleCanvas.seed(visibleFirst, context: .init(image: visibleFirst, selection: selected))
        let loading = sliceFrame(scrollY: 30, skeletonBottomRows: 7)
        XCTAssertEqual(visibleCanvas.push(loading, context: .init(image: loading, selection: selected), downwardOnly: true),
                       .appended(offset: 30, rows: 30))
        let settled = sliceFrame(scrollY: 30)
        XCTAssertEqual(visibleCanvas.push(settled, context: .init(image: settled, selection: selected), downwardOnly: true,
                                          preserveVerifiedEnd: true),
                       .still)
        XCTAssertTrue(try XCTUnwrap(visibleCanvas.exportBuffer()).rgba.elementsEqual(doc.prefix(150 * width * 4)))

        // 4. Full-page stepping (`~80%-85%` of scrollable screen per jump with fixed top browser bar & bottom bar)
        XCTAssertGreaterThanOrEqual(LongshotScrollSpeed.normal.viewportStepFraction, 0.75)
        XCTAssertGreaterThanOrEqual(LongshotScrollSpeed.fast.viewportStepFraction, 0.84)

        let fullW = 200
        let fullFrameH = 240 // 30px fixed top bar + 190px scrollable body + 20px fixed bottom bar
        let fullDocH = 900
        var fullDoc = [UInt8](repeating: 255, count: fullW * fullDocH * 4)
        for y in 0..<fullDocH {
            for x in 0..<fullW {
                let o = (y * fullW + x) * 4
                fullDoc[o] = UInt8(((y / 5) * 41 + x * 3) & 0xFF)
                fullDoc[o + 1] = UInt8(((y / 5) * 83 + y * 7) & 0xFF)
                fullDoc[o + 2] = UInt8(((y / 5) * 29 + (x ^ y)) & 0xFF)
                fullDoc[o + 3] = 255
            }
        }
        func renderFullPageStep(scrollY: Int) -> PixelBufferRGBA {
            var rgba = [UInt8](repeating: 255, count: fullW * fullFrameH * 4)
            for y in 0..<fullFrameH {
                for x in 0..<fullW {
                    let dst = (y * fullW + x) * 4
                    if y < 30 {
                        rgba[dst] = 35; rgba[dst + 1] = UInt8(60 + x / 2); rgba[dst + 2] = 120; rgba[dst + 3] = 255
                    } else if y >= 220 {
                        rgba[dst] = 95; rgba[dst + 1] = 45; rgba[dst + 2] = UInt8(50 + x / 2); rgba[dst + 3] = 255
                    } else {
                        let src = ((scrollY + (y - 30)) * fullW + x) * 4
                        rgba[dst] = fullDoc[src]; rgba[dst + 1] = fullDoc[src + 1]; rgba[dst + 2] = fullDoc[src + 2]; rgba[dst + 3] = 255
                    }
                }
            }
            return PixelBufferRGBA(width: fullW, height: fullFrameH, rgba: rgba)
        }

        let pageCanvas = LongshotCanvas(width: fullW, frameHeight: fullFrameH, params: LongshotParams(minRatio: 0.84, minFixedRows: 8))
        pageCanvas.seed(renderFullPageStep(scrollY: 0))
        // Step 1: ~75% of body (`142` rows out of `190`), Step 2 & 3: `84%` of body (`160` rows out of `190` — nearly 1 full screen per jump!)
        XCTAssertEqual(pageCanvas.push(renderFullPageStep(scrollY: 142)), .appended(offset: 142, rows: 142))
        XCTAssertEqual(pageCanvas.headerHeight, 30)
        XCTAssertEqual(pageCanvas.footerHeight, 20)
        XCTAssertEqual(pageCanvas.push(renderFullPageStep(scrollY: 302)), .appended(offset: 160, rows: 160))
        XCTAssertEqual(pageCanvas.push(renderFullPageStep(scrollY: 462)), .appended(offset: 160, rows: 160))
        XCTAssertEqual(pageCanvas.totalHeight, 30 + (190 + 142 + 160 + 160) + 20)
    }

    func testLongshotRealBrowserStickyHeaderSubpixelNoiseSidebarAndNoDuplicateDump() throws {
        let w = 640
        let fh = 440
        let docH = 1400
        let sidebarW = 120

        // Build realistic forum topic list (`y = 0..<1400`) on white background with dark text rows & divider lines
        var doc = [UInt8](repeating: 255, count: w * docH * 4)
        for topicIdx in 0..<(docH / 44) {
            let baseY = topicIdx * 44
            // 1px topic divider line
            let divY = baseY + 43
            if divY < docH {
                for x in (sidebarW + 16)..<(w - 28) {
                    let o = (divY * w + x) * 4
                    doc[o] = 232; doc[o + 1] = 235; doc[o + 2] = 240; doc[o + 3] = 255
                }
            }
            // Topic title + tag badges (`8` text rows)
            for ty in 10..<20 {
                let y = baseY + ty
                guard y < docH else { continue }
                let titleEnd = sidebarW + 140 + ((topicIdx * 79) % 260)
                for x in (sidebarW + 20)..<min(w - 90, titleEnd) {
                    if ((x * 5 + topicIdx * 13 + ty * 7) % 4) != 0 {
                        let o = (y * w + x) * 4
                        doc[o] = UInt8(28 + (topicIdx * 17) % 70)
                        doc[o + 1] = UInt8(34 + (ty * 9) % 60)
                        doc[o + 2] = UInt8(45 + (x * 3 + topicIdx * 23) % 90)
                        doc[o + 3] = 255
                    }
                }
            }
        }

        func renderBrowserFrame(scrollY: Int, stepIdx: Int) -> PixelBufferRGBA {
            var rgba = [UInt8](repeating: 255, count: w * fh * 4)
            for y in 0..<fh {
                for x in 0..<w {
                    let dst = (y * w + x) * 4
                    // Deterministic ±2 RGB subpixel compositor noise crossing `& 0xFC` bucket boundaries (127<->128, 251<->252)
                    let jitter = ((x * 17 + y * 31 + stepIdx * 13) % 5) - 2
                    func clamp(_ v: Int) -> UInt8 { UInt8(max(0, min(255, v + jitter))) }

                    if y < 22 {
                        // Browser tab bar with animated tab favicon/title changing every frame!
                        rgba[dst] = UInt8((190 + stepIdx * 19 + x / 8) & 0xFF)
                        rgba[dst + 1] = UInt8((210 + stepIdx * 11) & 0xFF)
                        rgba[dst + 2] = 248
                        rgba[dst + 3] = 255
                    } else if y < 64 {
                        // Opaque browser URL & bookmarks bar (`127`/`251` values right on old `& 0xFC` hash boundary!)
                        rgba[dst] = clamp(x % 29 == 0 ? 127 : 237)
                        rgba[dst + 1] = clamp(242)
                        rgba[dst + 2] = clamp(251)
                        rgba[dst + 3] = 255
                    } else if y < 94 {
                        // Translucent `backdrop-filter: blur` sticky site header (background tint shifts slightly per step!)
                        let blurShift = (stepIdx * 3) % 7
                        if x > 40 && x < 170 && y >= 72 && y < 86 {
                            rgba[dst] = clamp(32); rgba[dst + 1] = clamp(36); rgba[dst + 2] = clamp(42)
                        } else {
                            rgba[dst] = clamp(249 - blurShift)
                            rgba[dst + 1] = clamp(250 - blurShift / 2)
                            rgba[dst + 2] = clamp(252)
                        }
                        rgba[dst + 3] = 255
                    } else if y < 96 {
                        // Crisp 2px bottom border of sticky site header (`headerHeight == 96`)
                        rgba[dst] = clamp(218); rgba[dst + 1] = clamp(222); rgba[dst + 2] = clamp(228); rgba[dst + 3] = 255
                    } else {
                        // Body region (`y = 96..<440`)
                        if x < sidebarW {
                            // Fixed left navigation sidebar: clean gap rows + stationary menu items + 1px divider at `sidebarW - 1`
                            if x == sidebarW - 1 {
                                rgba[dst] = 228; rgba[dst + 1] = 231; rgba[dst + 2] = 236; rgba[dst + 3] = 255
                            } else if y >= 112 && y < 136 && x >= 12 && x < sidebarW - 12 {
                                // Stationary active pill highlight in sidebar
                                rgba[dst] = 224; rgba[dst + 1] = 238; rgba[dst + 2] = 254; rgba[dst + 3] = 255
                            } else if (y >= 160 && y < 340) && ((y - 160) % 28 < 8) && x >= 18 && x < sidebarW - 24 && ((x + y) % 3 == 0) {
                                // Stationary sidebar menu text
                                rgba[dst] = 60; rgba[dst + 1] = 68; rgba[dst + 2] = 80; rgba[dst + 3] = 255
                            } else {
                                rgba[dst] = 255; rgba[dst + 1] = 255; rgba[dst + 2] = 255; rgba[dst + 3] = 255
                            }
                        } else {
                            let srcY = min(docH - 1, scrollY + (y - 96))
                            let src = (srcY * w + x) * 4
                            // Animated user avatar changing in a narrow column (`x = 520..<534`)
                            if x >= 520 && x < 534 && (srcY % 44 >= 12 && srcY % 44 < 24) {
                                rgba[dst] = UInt8((stepIdx * 53 + x * 7) & 0xFF)
                                rgba[dst + 1] = UInt8((stepIdx * 97 + y * 3) & 0xFF)
                                rgba[dst + 2] = 180
                                rgba[dst + 3] = 255
                            } else {
                                rgba[dst] = clamp(Int(doc[src]))
                                rgba[dst + 1] = clamp(Int(doc[src + 1]))
                                rgba[dst + 2] = clamp(Int(doc[src + 2]))
                                rgba[dst + 3] = 255
                            }
                        }

                        // Stationary dark wallpaper outside rounded bottom-left & bottom-right window corners (`y >= 418`)
                        if y >= 418 && (x < 5 || x >= w - 5) {
                            rgba[dst] = 24; rgba[dst + 1] = 26; rgba[dst + 2] = 32; rgba[dst + 3] = 255
                        }
                    }
                }
            }
            return PixelBufferRGBA(width: w, height: fh, rgba: rgba)
        }

        let canvas = LongshotCanvas(width: w, frameHeight: fh, params: LongshotParams(minRatio: 0.84, minFixedRows: 8), maxHeight: 30000)
        canvas.seed(renderBrowserFrame(scrollY: 0, stepIdx: 0))

        // Step 1: scroll 210px -> atomically locks exact `headerHeight == 96` and rounded corner cap!
        XCTAssertEqual(canvas.push(renderBrowserFrame(scrollY: 210, stepIdx: 1)), .appended(offset: 210, rows: 210))
        XCTAssertEqual(canvas.headerHeight, 96)
        XCTAssertGreaterThanOrEqual(canvas.footerHeight, 22)

        // 5 consecutive unaligned garbage frames MUST return `.failed` and NEVER stack full browser windows onto the canvas!
        let heightBeforeGarbage = canvas.totalHeight
        let garbage = PixelBufferRGBA(width: w, height: fh, rgba: [UInt8](repeating: 80, count: w * fh * 4))
        for _ in 0..<5 {
            XCTAssertEqual(canvas.push(garbage), .failed)
        }
        XCTAssertEqual(canvas.totalHeight, heightBeforeGarbage)

        // Step 2 & Step 3: ~80% full-screen jumps (`256px` out of `320px` scrollable body!) stitch seamlessly!
        XCTAssertEqual(canvas.push(renderBrowserFrame(scrollY: 466, stepIdx: 2)), .appended(offset: 256, rows: 256))
        XCTAssertEqual(canvas.push(renderBrowserFrame(scrollY: 722, stepIdx: 3)), .appended(offset: 256, rows: 256))
        XCTAssertEqual(canvas.totalHeight, fh + 210 + 256 + 256)

        let out = try XCTUnwrap(canvas.exportBuffer())
        XCTAssertEqual(out.height, fh + 210 + 256 + 256)
        // Verify intermediate seam rows (`y = 520`) do NOT have dark `(24,26,32)` rounded-corner notches at `x = 2`!
        XCTAssertGreaterThan(out.pixel(x: 2, y: 520).r, 200)
    }

    func testRetinaDPIMetadataPreservesOneToOneDisplayScaleAcrossAllFormatsAndSmartCompression() throws {
        let pxW = 420
        let pxH = 180
        var rgba = [UInt8](repeating: 255, count: pxW * pxH * 4)
        for y in 0..<pxH {
            for x in 0..<pxW {
                let i = (y * pxW + x) * 4
                rgba[i] = UInt8((x * 3 + y) & 0xFF)
                rgba[i + 1] = UInt8((120 + y) & 0xFF)
                rgba[i + 2] = UInt8((200 - (x / 3)) & 0xFF)
                rgba[i + 3] = (x < 8 && y < 8) ? 0 : 255
            }
        }
        let buf = PixelBufferRGBA(width: pxW, height: pxH, rgba: rgba)
        let cg = try XCTUnwrap(buf.makeCGImage())

        func readDPIAndPointSize(_ data: Data) throws -> (dpiW: Double, dpiH: Double, ptSize: NSSize) {
            let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
            let dpiW = try XCTUnwrap(props[kCGImagePropertyDPIWidth] as? Double)
            let dpiH = try XCTUnwrap(props[kCGImagePropertyDPIHeight] as? Double)
            let nsImg = try XCTUnwrap(NSImage(data: data))
            return (dpiW, dpiH, nsImg.size)
        }

        // 2x Retina (`144 DPI`, `pHYs = 5669` ppm): opening in Preview / NSImage MUST yield `210 x 90 pt` (1:1 Retina, never 2x enlarged!)
        let rawPng2x = try ImageEncoder.encode(cg, format: .png, scale: 2.0)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("isnip-dpi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("retina2x.png")
        let delivery = PNGFileDelivery(registry: dir.appendingPathComponent("owners"), supervisor: HelperSupervisor())
        let done = expectation(description: "PNGFileDelivery 2x Retina optimization")
        var outcome: PNGOptimizationOutcome?
        delivery.save(.image(cg, scale: 2.0), target: try XCTUnwrap(SaveTarget.inspect(target)),
                      optimize: true, quality: .visuallyLossless,
                      original: { if case .failure(let error) = $0 { XCTFail("original: \(error)"); done.fulfill() } },
                      finished: { outcome = $0; done.fulfill() })
        wait(for: [done], timeout: 20)
        let smartPng2x = try Data(contentsOf: target)
        XCTAssertEqual(outcome, .replaced(bytes: smartPng2x.count))
        XCTAssertLessThan(smartPng2x.count, rawPng2x.count)
        let jpeg2x = try ImageEncoder.encode(cg, format: .jpeg, scale: 2.0)
        let webp2x = try ImageEncoder.encode(cg, format: .webp, scale: 2.0)

        for (label, encoded) in [("rawPNG@2x", rawPng2x), ("smartPNG@2x", smartPng2x), ("JPEG@2x", jpeg2x), ("WebP@2x", webp2x)] {
            let info = try readDPIAndPointSize(encoded)
            XCTAssertEqual(info.dpiW, 144.0, accuracy: 0.5, "\(label) dpiWidth mismatch")
            XCTAssertEqual(info.dpiH, 144.0, accuracy: 0.5, "\(label) dpiHeight mismatch")
            XCTAssertEqual(Double(info.ptSize.width), Double(pxW) / 2.0, accuracy: 0.5, "\(label) NSImage point width was enlarged!")
            XCTAssertEqual(Double(info.ptSize.height), Double(pxH) / 2.0, accuracy: 0.5, "\(label) NSImage point height was enlarged!")
        }

        // Verify 2x WebP with VP8X+EXIF still preserves 100% lossless pixel & alpha roundtrip
        let webpSrc = try XCTUnwrap(CGImageSourceCreateWithData(webp2x as CFData, nil))
        let webpDecoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(webpSrc, 0, nil))
        XCTAssertEqual(PixelBufferRGBA(cgImage: webpDecoded), PixelBufferRGBA(cgImage: cg))

        // 1x non-Retina (`72 DPI`): logical point size equals pixel size (`420 x 180 pt`)
        let rawPng1x = try ImageEncoder.encode(cg, format: .png, scale: 1.0)
        let info1x = try readDPIAndPointSize(rawPng1x)
        XCTAssertEqual(info1x.dpiW, 72.0, accuracy: 0.5)
        XCTAssertEqual(Double(info1x.ptSize.width), Double(pxW), accuracy: 0.5)
        XCTAssertEqual(Double(info1x.ptSize.height), Double(pxH), accuracy: 0.5)
    }

    func testHotkeyDescriptorsCoverEachBindingInSettingsOrder() {
        let global: [WritableKeyPath<HotkeyConfig, HotkeyBinding>] = [
            \.screenshot, \.windowCapture, \.longshotCapture, \.ocrCapture,
            \.pin, \.togglePinsVisibility, \.pinBorderToggle,
        ]
        let overlay: [WritableKeyPath<HotkeyConfig, HotkeyBinding>] = [\.recapture, \.longshot, \.ocr]
        let descriptors = HotkeyDescriptor.all
        XCTAssertEqual(descriptors.filter { $0.scope == .global }.map { $0.keyPath }, global)
        XCTAssertEqual(descriptors.filter { $0.scope == .overlay }.map { $0.keyPath }, overlay)
        XCTAssertEqual(Set(descriptors.map(\.slotID)).count, descriptors.count)

        let config = AirSnipConfig()
        XCTAssertTrue(config.hotkeyConflicts().isEmpty)
        XCTAssertEqual(AnnotationTool.allOrdered.map { config.toolKeys.binding(for: $0).displayString },
                       AnnotationTool.allOrdered.map(\.defaultShortcutDigit))
    }

    func testControlASDFDefaultHotkeysCustomBindingsAndAppLanguageLocalization() throws {
        let fresh = AirSnipConfig()
        XCTAssertEqual(fresh.hotkeys.screenshot, HotkeyBinding(keyCode: kVK_ANSI_A, modifiers: [.control]))
        XCTAssertEqual(fresh.hotkeys.windowCapture, HotkeyBinding(keyCode: kVK_ANSI_S, modifiers: [.control]))
        XCTAssertEqual(fresh.hotkeys.longshotCapture, HotkeyBinding(keyCode: kVK_ANSI_D, modifiers: [.control]))
        XCTAssertEqual(fresh.hotkeys.ocrCapture, HotkeyBinding(keyCode: kVK_ANSI_F, modifiers: [.control]))
        XCTAssertEqual(fresh.hotkeys.screenshot.displayString(in: .en), "⌃A")
        XCTAssertEqual(fresh.hotkeys.windowCapture.displayString(in: .en), "⌃S")
        XCTAssertEqual(fresh.hotkeys.longshotCapture.displayString(in: .en), "⌃D")
        XCTAssertEqual(fresh.hotkeys.ocrCapture.displayString(in: .en), "⌃F")
        XCTAssertTrue(fresh.hotkeyConflicts(in: .en).isEmpty)

        var custom = fresh
        custom.hotkeys.screenshot = HotkeyBinding(keyCode: kVK_F1)
        custom.hotkeys.windowCapture = HotkeyBinding(keyCode: kVK_F5)
        custom.hotkeys.longshotCapture = HotkeyBinding(keyCode: kVK_F4)
        custom.hotkeys.ocrCapture = HotkeyBinding(keyCode: kVK_F2)
        custom.language = .en
        let saved = try JSONEncoder().encode(custom)
        let reloaded = try JSONDecoder().decode(AirSnipConfig.self, from: saved)
        XCTAssertEqual(reloaded.hotkeys, custom.hotkeys)
        XCTAssertEqual(reloaded.language, .en)

        // Verify English vs Chinese localization strings
        XCTAssertEqual(AnnotationTool.rect.displayName(in: .en), "Rectangle")
        XCTAssertEqual(AnnotationTool.rect.displayName(in: .zhHans), "矩形")
        XCTAssertEqual(ThemeSetting.follow.title(in: .en), "System")
        XCTAssertEqual(ThemeSetting.follow.title(in: .zhHans), "跟随系统")
        XCTAssertEqual(HotkeyBinding.unbound.displayString(in: .en), "Not Set")
        XCTAssertEqual(HotkeyBinding.unbound.displayString(in: .zhHans), "未设置")

        var conflictCfg = AirSnipConfig(language: .en)
        conflictCfg.hotkeys.pin = conflictCfg.hotkeys.screenshot
        XCTAssertEqual(conflictCfg.hotkeyConflicts(in: .en), ["Capture Area conflicts with Pin or Restore (⌃A)"])
        XCTAssertEqual(conflictCfg.hotkeyConflicts(in: .zhHans), ["截图 与 贴图或恢复 冲突（⌃A）"])
    }

    func testReleaseAssetSelectorMatchesArm64AndAmd64Architectures() {
        let dualAssets: [(name: String, url: String)] = [
            ("isnip-macos-arm64-v0.3.19.dmg", "https://example.com/arm64.dmg"),
            ("isnip-macos-arm64-v0.3.19.zip", "https://example.com/arm64.zip"),
            ("isnip-macos-amd64-v0.3.19.dmg", "https://example.com/amd64.dmg"),
            ("isnip-macos-amd64-v0.3.19.zip", "https://example.com/amd64.zip"),
        ]
        XCTAssertEqual(
            ReleaseAssetSelector.selectDownloadURL(assets: dualAssets, arch: "arm64")?.absoluteString,
            "https://example.com/arm64.dmg"
        )
        XCTAssertEqual(
            ReleaseAssetSelector.selectDownloadURL(assets: dualAssets, arch: "amd64")?.absoluteString,
            "https://example.com/amd64.dmg"
        )
        XCTAssertEqual(
            ReleaseAssetSelector.selectDownloadURL(assets: dualAssets, arch: "x86_64")?.absoluteString,
            "https://example.com/amd64.dmg"
        )

        // Reversed order still picks exact architecture match
        XCTAssertEqual(
            ReleaseAssetSelector.selectDownloadURL(assets: dualAssets.reversed(), arch: "arm64")?.absoluteString,
            "https://example.com/arm64.dmg"
        )

        // Legacy arm64-only release never offers an incompatible arm64 DMG to an amd64 Mac
        let armOnly: [(name: String, url: String)] = [
            ("isnip-macos-arm64-v0.3.18.dmg", "https://example.com/legacy-arm64.dmg")
        ]
        XCTAssertEqual(
            ReleaseAssetSelector.selectDownloadURL(assets: armOnly, arch: "arm64")?.absoluteString,
            "https://example.com/legacy-arm64.dmg"
        )
        XCTAssertNil(ReleaseAssetSelector.selectDownloadURL(assets: armOnly, arch: "amd64"))
    }

    private func premultipliedRGBA(of image: CGImage) throws -> [UInt8] {
        let data = try XCTUnwrap(image.dataProvider?.data) as Data
        XCTAssertEqual(data.count, image.width * image.height * 4)
        return Array(data)
    }

    func testLongshotThumbnailAntialiasesThinLinesWithoutStripingOrDarkHalos() throws {
        // 1. Thin horizontal dark lines placed on non-nearest-neighbor rows must still register contrast.
        let lineW = 300, lineH = 300
        var lineBytes = [UInt8](repeating: 255, count: lineW * lineH * 4)
        // Downscale 300 -> 100 maps each output row ty to [3*ty, 3*ty + 3).
        // Nearest-neighbor only samples 3*ty, completely dropping lines at 3*ty + 1.
        for ty in 0..<100 {
            let sy = ty * 3 + 1
            for x in 0..<lineW {
                let idx = (sy * lineW + x) * 4
                lineBytes[idx] = 0
                lineBytes[idx + 1] = 0
                lineBytes[idx + 2] = 0
            }
        }
        let lineCanvas = LongshotCanvas(width: lineW, frameHeight: lineH)
        lineCanvas.seed(PixelBufferRGBA(width: lineW, height: lineH, rgba: lineBytes))
        let lineThumb = try XCTUnwrap(lineCanvas.makeThumbnail(maxWidth: 100, maxHeight: 100))
        XCTAssertEqual(lineThumb.width, 100)
        XCTAssertEqual(lineThumb.height, 100)
        let linePixels = try premultipliedRGBA(of: lineThumb)
        // Average of (255, 0, 255) = 170; nearest-neighbor would give 255 (100% dropped line).
        for y in 0..<100 {
            let idx = (y * 100 + 50) * 4
            XCTAssertEqual(linePixels[idx], 170, "Row \(y) lost thin horizontal line contrast")
            XCTAssertEqual(linePixels[idx + 3], 255)
        }

        // 2. Non-integer ratio (700 -> 284 = 2.46x, alternating span 2 and 3) must stay uniform with zero striping.
        let stripeW = 700, stripeH = 100
        var uniform = [UInt8](repeating: 0, count: stripeW * stripeH * 4)
        for i in stride(from: 0, to: uniform.count, by: 4) {
            uniform[i] = 200; uniform[i + 1] = 160; uniform[i + 2] = 120; uniform[i + 3] = 255
        }
        let stripeCanvas = LongshotCanvas(width: stripeW, frameHeight: stripeH)
        stripeCanvas.seed(PixelBufferRGBA(width: stripeW, height: stripeH, rgba: uniform))
        let stripeThumb = try XCTUnwrap(stripeCanvas.makeThumbnail(maxWidth: 284, maxHeight: 284))
        XCTAssertEqual(stripeThumb.width, 284)
        let stripePixels = try premultipliedRGBA(of: stripeThumb)
        for i in stride(from: 0, to: stripePixels.count, by: 4) {
            XCTAssertEqual(stripePixels[i], 200)
            XCTAssertEqual(stripePixels[i + 1], 160)
            XCTAssertEqual(stripePixels[i + 2], 120)
            XCTAssertEqual(stripePixels[i + 3], 255)
        }

        // 3. Premultiply-before-average: opaque red + transparent -> (128, 0, 0, 128), and translucent 0 < a < 255.
        let alphaBytes: [UInt8] = [
            255, 0, 0, 255,   0, 0, 0, 0,
            0, 0, 0, 0,       255, 0, 0, 255,
        ]
        let alphaCanvas = LongshotCanvas(width: 2, frameHeight: 2)
        alphaCanvas.seed(PixelBufferRGBA(width: 2, height: 2, rgba: alphaBytes))
        let alphaThumb = try XCTUnwrap(alphaCanvas.makeThumbnail(maxWidth: 1, maxHeight: 1))
        let alphaPixels = try premultipliedRGBA(of: alphaThumb)
        XCTAssertEqual(alphaPixels, [128, 0, 0, 128])
        XCTAssertLessThanOrEqual(alphaPixels[0], alphaPixels[3])

        let semiBytes: [UInt8] = [
            200, 100, 50, 128,  200, 100, 50, 128,
            200, 100, 50, 128,  200, 100, 50, 128,
        ]
        let semiCanvas = LongshotCanvas(width: 2, frameHeight: 2)
        semiCanvas.seed(PixelBufferRGBA(width: 2, height: 2, rgba: semiBytes))
        let semiDown = try XCTUnwrap(semiCanvas.makeThumbnail(maxWidth: 1, maxHeight: 1))
        XCTAssertEqual(try premultipliedRGBA(of: semiDown), [100, 50, 25, 128])
        let semiExact = try XCTUnwrap(semiCanvas.makeThumbnail(maxWidth: 10, maxHeight: 10))
        XCTAssertEqual(Array(try premultipliedRGBA(of: semiExact).prefix(4)), [100, 50, 25, 128])
    }

    func testLongshotThumbnail1To1CopySkinnyCanvasAndOverflowBoundaries() throws {
        // 1:1 exact copy preserves single-pixel detail without blur.
        var exact = [UInt8](repeating: 0, count: 6 * 4 * 4)
        for y in 0..<4 {
            for x in 0..<6 {
                let idx = (y * 6 + x) * 4
                let v: UInt8 = (x + y).isMultiple(of: 2) ? 10 : 240
                exact[idx] = v; exact[idx + 1] = v; exact[idx + 2] = v; exact[idx + 3] = 255
            }
        }
        let exactCanvas = LongshotCanvas(width: 6, frameHeight: 4)
        exactCanvas.seed(PixelBufferRGBA(width: 6, height: 4, rgba: exact))
        let exactThumb = try XCTUnwrap(exactCanvas.makeThumbnail(maxWidth: 284, maxHeight: 1600))
        XCTAssertEqual(exactThumb.width, 6)
        XCTAssertEqual(exactThumb.height, 4)
        XCTAssertEqual(try premultipliedRGBA(of: exactThumb), exact)

        // Extreme skinny aspect ratio (tw == 1) and distinct colors across seed (180) + visibleTailRows (90) seam.
        var tailBytes = [UInt8](repeating: 0, count: 10 * 400 * 4)
        for y in 0..<400 {
            let v: UInt8 = y < 200 ? 180 : 90
            for x in 0..<10 {
                let i = (y * 10 + x) * 4
                tailBytes[i] = v; tailBytes[i + 1] = v; tailBytes[i + 2] = v; tailBytes[i + 3] = 255
            }
        }
        let tailImage = PixelBufferRGBA(width: 10, height: 400, rgba: tailBytes)
        let tailCanvas = LongshotCanvas(width: 10, frameHeight: 200, maxHeight: 600)
        tailCanvas.seed(context: LongshotContext(
            image: tailImage,
            selection: PixelRect(x: 0, y: 0, width: 10, height: 200),
            scrollRegion: PixelRect(x: 0, y: 0, width: 10, height: 400)
        ))
        let beforeTailVersion = tailCanvas.contentVersion
        tailCanvas.includeVisibleTail(positionAtRegionEnd: true)
        XCTAssertEqual(tailCanvas.totalHeight, 400)
        let afterTailVersion = tailCanvas.contentVersion
        XCTAssertNotEqual(afterTailVersion, beforeTailVersion)
        // Second call adds 0 rows and must not bump contentVersion.
        tailCanvas.includeVisibleTail(positionAtRegionEnd: true)
        XCTAssertEqual(tailCanvas.contentVersion, afterTailVersion)

        let skinny = try XCTUnwrap(tailCanvas.makeThumbnail(maxWidth: 1, maxHeight: 200))
        XCTAssertEqual(skinny.width, 1)
        XCTAssertEqual(skinny.height, 40)
        let skinnyPixels = try premultipliedRGBA(of: skinny)
        XCTAssertEqual(Array(skinnyPixels.prefix(4)), [180, 180, 180, 255])
        XCTAssertEqual(Array(skinnyPixels.suffix(4)), [90, 90, 90, 255])

        // Invalid / zero bounds safely return nil; huge max bounds clamp cleanly to source size.
        XCTAssertNil(exactCanvas.makeThumbnail(maxWidth: 0, maxHeight: 100))
        XCTAssertNil(exactCanvas.makeThumbnail(maxWidth: 100, maxHeight: -1))
        let clamped = try XCTUnwrap(exactCanvas.makeThumbnail(maxWidth: Int.max, maxHeight: Int.max))
        XCTAssertEqual(clamped.width, 6)
        XCTAssertEqual(clamped.height, 4)
    }

    func testLongshotCanvasContentVersionTracksRealPixelMutationsAcrossSnapshotsAndReseeds() throws {
        let frameAt = longshotFrameWithFixedBars(yOffset:)
        let canvas = LongshotCanvas(width: 64, frameHeight: 60)
        let emptyVersion = canvas.contentVersion

        canvas.seed(frameAt(0))
        let seededVersion = canvas.contentVersion
        XCTAssertNotEqual(seededVersion, emptyVersion)

        // Identical stationary frame through matchSnapshot() must NOT bump contentVersion.
        let snap1 = canvas.matchSnapshot()
        XCTAssertEqual(snap1.contentVersion, seededVersion)
        XCTAssertEqual(snap1.push(frameAt(0)), .still)
        XCTAssertEqual(snap1.contentVersion, seededVersion)

        // Stationary frame with actually changed pixels on firstFrame MUST bump contentVersion.
        var mutatedFirst = frameAt(0)
        mutatedFirst.rgba[mutatedFirst.rgba.count / 2] ^= 0x3F
        XCTAssertEqual(snap1.push(mutatedFirst), .still)
        let mutatedStillVersion = snap1.contentVersion
        XCTAssertNotEqual(mutatedStillVersion, seededVersion)

        // Upward prepend also bumps contentVersion.
        let upCanvas = LongshotCanvas(width: 64, frameHeight: 60)
        upCanvas.seed(frameAt(50))
        let upSeeded = upCanvas.contentVersion
        XCTAssertEqual(upCanvas.push(frameAt(36)), .appended(offset: -14, rows: 14))
        XCTAssertNotEqual(upCanvas.contentVersion, upSeeded)

        // Real append bumps contentVersion.
        let snap2 = snap1.matchSnapshot()
        XCTAssertEqual(snap2.push(frameAt(12)), .appended(offset: 12, rows: 12))
        let appendedVersion = snap2.contentVersion
        XCTAssertNotEqual(appendedVersion, mutatedStillVersion)

        // Generating a thumbnail must never trigger StitchedRows COW page duplication on subsequent appends.
        let copiesBefore = snap2.rowStoragePagesCopied
        _ = snap2.makeThumbnail(maxWidth: 64, maxHeight: 120)
        XCTAssertEqual(snap2.push(frameAt(24)), .appended(offset: 12, rows: 12))
        XCTAssertEqual(snap2.rowStoragePagesCopied, copiesBefore)

        // Undo bumps contentVersion.
        let beforeUndo = snap2.contentVersion
        XCTAssertTrue(snap2.undoLast())
        let undoneVersion = snap2.contentVersion
        XCTAssertNotEqual(undoneVersion, beforeUndo)
        XCTAssertNotEqual(undoneVersion, seededVersion)

        // Re-seeding the same instance bumps contentVersion (never resets back to seededVersion).
        snap2.seed(frameAt(0))
        XCTAssertNotEqual(snap2.contentVersion, undoneVersion)
        XCTAssertNotEqual(snap2.contentVersion, seededVersion)

        // A brand-new canvas instance (e.g. restartFromStart) has a distinct lineage token.
        let freshCanvas = LongshotCanvas(width: 64, frameHeight: 60)
        freshCanvas.seed(frameAt(0))
        XCTAssertNotEqual(freshCanvas.contentVersion, seededVersion)
    }

    func testAnnotationBoundsGeometryControlBoundsAndTranslationClamp() {
        let style = AnnotationStyle(color: ColorPalette.defaultSwatches[1], lineWidth: 4)
        let bounds = ASRect(x: 100, y: 100, width: 200, height: 150) // [100..300] x [100..250]

        // ASPoint.clamped(to:)
        XCTAssertEqual(ASPoint(50, 300).clamped(to: bounds), ASPoint(100, 250))
        XCTAssertEqual(ASPoint(350, 40).clamped(to: bounds), ASPoint(300, 100))
        XCTAssertEqual(ASPoint(150, 180).clamped(to: bounds), ASPoint(150, 180))

        // Curved arrow controlBounds must enclose outer Bezier control points c1/c2,
        // which extend beyond the flattened curve boundingBox.
        let curvedArrow = AnnotationObject(
            style: style,
            kind: .arrow(
                from: ASPoint(140, 175),
                c1: ASPoint(180, 105),
                c2: ASPoint(220, 245),
                to: ASPoint(260, 175)
            )
        )
        XCTAssertEqual(curvedArrow.controlBounds, ASRect(x: 140, y: 105, width: 120, height: 140))
        XCTAssertGreaterThan(curvedArrow.controlBounds.height, curvedArrow.boundingBox.height)

        // Non-arrow objects match boundingBox.
        let rectObj = AnnotationObject(
            style: style,
            kind: .rect(a: ASPoint(120, 120), b: ASPoint(180, 160), cornerRadius: 0, filled: false)
        )
        XCTAssertEqual(rectObj.controlBounds, rectObj.boundingBox)

        // Translation clamp: in-bounds object stops cleanly at all four walls.
        let inBox = ASRect(x: 120, y: 120, width: 80, height: 60) // maxX=200, maxY=180
        let rightWall = bounds.clampedTranslation(for: inBox, dx: 250, dy: 200)
        XCTAssertEqual(rightWall.dx, 100, accuracy: 1e-9) // 300 - 200
        XCTAssertEqual(rightWall.dy, 70, accuracy: 1e-9)  // 250 - 180
        let leftWall = bounds.clampedTranslation(for: inBox, dx: -50, dy: -40)
        XCTAssertEqual(leftWall.dx, -20, accuracy: 1e-9)  // 100 - 120
        XCTAssertEqual(leftWall.dy, -20, accuracy: 1e-9)  // 100 - 120

        // Non-teleporting clamp: partially out-of-bounds box (e.g. after shrinking selection)
        // cannot move further out, does not teleport inward on outward push, and pulls back smoothly.
        let protrudingRight = ASRect(x: 260, y: 120, width: 80, height: 60) // maxX = 340 > 300
        let pushFurtherOut = bounds.clampedTranslation(for: protrudingRight, dx: 15, dy: 0)
        XCTAssertEqual(pushFurtherOut.dx, 0, accuracy: 1e-9)
        let pullInward = bounds.clampedTranslation(for: protrudingRight, dx: -25, dy: 0)
        XCTAssertEqual(pullInward.dx, -25, accuracy: 1e-9)
        let pullPastLeftWall = bounds.clampedTranslation(for: protrudingRight, dx: -200, dy: 0)
        XCTAssertEqual(pullPastLeftWall.dx, -160, accuracy: 1e-9) // 100 - 260

        // Oversized box spanning both walls locks to (0, 0) without teleporting.
        let oversized = ASRect(x: 80, y: 80, width: 260, height: 200)
        let lockedPos = bounds.clampedTranslation(for: oversized, dx: 10, dy: -10)
        XCTAssertEqual(lockedPos.dx, 0, accuracy: 1e-9)
        XCTAssertEqual(lockedPos.dy, 0, accuracy: 1e-9)
    }

    func testBoundedGeometrySnapPreservesTrueSquareAnd45DegreeRaysInsideBounds() {
        let bounds = ASRect(x: 0, y: 0, width: 100, height: 100)

        // Existing unbounded public APIs remain unchanged.
        XCTAssertEqual(GeometrySnap.squareCorner(from: ASPoint(80, 50), to: ASPoint(95, 95)), ASPoint(125, 95))
        let unboundedDiag = GeometrySnap.snapDirection(from: ASPoint(80, 50), to: ASPoint(100, 80))
        XCTAssertGreaterThan(unboundedDiag.x, 100)

        // Bounded squareCorner truncates side to available room while staying an exact square.
        let sqBottomRight = GeometrySnap.squareCorner(from: ASPoint(80, 50), to: ASPoint(95, 95), in: bounds)
        XCTAssertEqual(sqBottomRight.x, 100, accuracy: 1e-9)
        XCTAssertEqual(sqBottomRight.y, 70, accuracy: 1e-9)
        XCTAssertEqual(abs(sqBottomRight.x - 80), abs(sqBottomRight.y - 50), accuracy: 1e-9)

        let sqTopLeft = GeometrySnap.squareCorner(from: ASPoint(25, 15), to: ASPoint(5, 5), in: bounds)
        XCTAssertEqual(sqTopLeft.x, 10, accuracy: 1e-9)
        XCTAssertEqual(sqTopLeft.y, 0, accuracy: 1e-9)
        XCTAssertEqual(abs(sqTopLeft.x - 25), abs(sqTopLeft.y - 15), accuracy: 1e-9)

        // Wall-origin direct caller with out-of-bounds target flips inward rather than collapsing to zero size.
        let sqFromRightWall = GeometrySnap.squareCorner(from: ASPoint(100, 50), to: ASPoint(120, 80), in: bounds)
        XCTAssertEqual(sqFromRightWall.x, 70, accuracy: 1e-9)
        XCTAssertEqual(sqFromRightWall.y, 80, accuracy: 1e-9)

        // Bounded snapDirection intersects the snapped 45-degree ray with bounds (true 45 degrees).
        let diagBR = GeometrySnap.snapDirection(from: ASPoint(80, 50), to: ASPoint(100, 80), in: bounds)
        XCTAssertEqual(diagBR.x, 100, accuracy: 1e-9)
        XCTAssertEqual(diagBR.y, 70, accuracy: 1e-9)
        XCTAssertEqual(diagBR.x - 80, diagBR.y - 50, accuracy: 1e-9)

        // Horizontal and vertical rays clamp cleanly to edges with zero drift.
        let horizRight = GeometrySnap.snapDirection(from: ASPoint(70, 40), to: ASPoint(130, 45), in: bounds)
        XCTAssertEqual(horizRight.x, 100, accuracy: 1e-9)
        XCTAssertEqual(horizRight.y, 40, accuracy: 1e-9)

        let vertUp = GeometrySnap.snapDirection(from: ASPoint(50, 20), to: ASPoint(52, -30), in: bounds)
        XCTAssertEqual(vertUp.x, 50, accuracy: 1e-9)
        XCTAssertEqual(vertUp.y, 0, accuracy: 1e-9)
    }

    func testMovingEndpointWithinBoundsClampsCarriedControlPointWithoutStraighteningCurvedArrow() throws {
        let style = AnnotationStyle(color: ColorPalette.defaultSwatches[1], lineWidth: 4)
        let bounds = ASRect(x: 0, y: 0, width: 100, height: 100)

        let curved = AnnotationObject(
            style: style,
            kind: .arrow(
                from: ASPoint(20, 50),
                c1: ASPoint(35, 10),
                c2: ASPoint(75, 90),
                to: ASPoint(80, 50)
            )
        )
        let startHandle = try XCTUnwrap(curved.endpointHandles.first { $0.end == .start })
        // Dragging start endpoint upward toward y = 0 carries c1 by dy = -45 (10 - 45 = -35),
        // which must clamp back to y = 0 while preserving curvature.
        let movedStart = curved.movingEndpoint(startHandle, to: ASPoint(15, 5), within: bounds)
        guard case .arrow(let from1, let c1a, let c2a, let to1) = movedStart else {
            return XCTFail("Expected curved arrow")
        }
        XCTAssertEqual(from1, ASPoint(15, 5))
        XCTAssertEqual(c1a, ASPoint(30, 0))
        XCTAssertEqual(c2a, ASPoint(75, 90))
        XCTAssertEqual(to1, ASPoint(80, 50))
        XCTAssertNotEqual(movedStart, AnnotationKind.straightArrow(from: from1, to: to1))

        let endHandle = try XCTUnwrap(curved.endpointHandles.first { $0.end == .end })
        // Dragging end endpoint beyond bounds clamps both `to` and carried `c2`.
        let movedEnd = curved.movingEndpoint(endHandle, to: ASPoint(140, 80), within: bounds)
        guard case .arrow(let from2, let c1b, let c2b, let to2) = movedEnd else {
            return XCTFail("Expected curved arrow")
        }
        XCTAssertEqual(from2, ASPoint(20, 50))
        XCTAssertEqual(c1b, ASPoint(35, 10))
        XCTAssertEqual(to2, ASPoint(100, 80))
        // dx = 100 - 80 = +20, dy = 80 - 50 = +30 -> raw c2 = (95, 120) -> clamped (95, 100)
        XCTAssertEqual(c2b, ASPoint(95, 100))
        XCTAssertNotEqual(movedEnd, AnnotationKind.straightArrow(from: from2, to: to2))

        // Straight arrow stays straight when endpoint is dragged within bounds.
        let straight = AnnotationObject(style: style, kind: .straightArrow(from: ASPoint(20, 20), to: ASPoint(80, 20)))
        let straightEnd = try XCTUnwrap(straight.endpointHandles.first { $0.end == .end })
        let movedStraight = straight.movingEndpoint(straightEnd, to: ASPoint(150, 90), within: bounds)
        XCTAssertEqual(movedStraight, .straightArrow(from: ASPoint(20, 20), to: ASPoint(100, 90)))
    }
}
