import AppKit
import AirSnipCore
import Carbon
import CryptoKit
import ObjectiveC
import XCTest
@testable import AirSnipApp

@MainActor
final class CaptureCursorTests: XCTestCase {
    func testStationaryStartResolvesAllScreenCaptureModes() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let frame = fixture.frame
        let hit = NSPoint(x: 130, y: 120)
        let miss = NSPoint(x: 430, y: 240)
        let candidate = pickerCandidate()

        for seed in [NSCursor.arrow, .iBeam] {
            for (mode, point, expected): (CaptureSessionCoordinator.SessionMode, NSPoint, NSCursor) in [
                (.normalCapture, hit, .crosshair),
                (.directWindowCapture, hit, .pointingHand),
                (.directWindowCapture, miss, .crosshair),
                (.directLongshotCapture, hit, .crosshair)
            ] {
                let snapshot = try fixture.snapshot(candidates: [candidate])
                fixture.probe.location = frame.screenPoint(point)
                let session = fixture.makeSession(mode)
                defer { session.cancelSession() }
                try fixture.probe.withoutAutomaticPointerCallbacks {
                    seed.set()
                    session.startWithSnapshots([snapshot])
                    let overlay = try fixture.overlay(in: session)
                    XCTAssertTrue(overlay.window.isVisible)
                    XCTAssertTrue(overlay.window.isKeyWindow)
                    XCTAssertTrue(NSApp.isActive)
                    XCTAssertEqual(NSCursor.current, expected, "Stationary start: \(mode) at \(point)")
                }
            }
        }
    }

    func testStationaryStartResolvesLockedStandaloneAndBothPinPresentations() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let image = try fixture.image(width: 220, height: 150)
        let screen = fixture.screen

        for seed in [NSCursor.arrow, .iBeam] {
            let standalone = fixture.makeSession(.standaloneImageEdit(image, 1, screen))
            fixture.probe.location = screen.frame.center
            try checkLockedStart(standalone, seed: seed, fixture: fixture) {
                standalone.startStandaloneImageEdit(cgImage: image, backingScale: 1, screen: screen)
            }

            for coversDesktop in [false, true] {
                fixture.controller.updateConfig { $0.pinAnnotationCoversDesktop = coversDesktop }
                let pins = fixture.controller.pinManager
                XCTAssertTrue(pins.createPin(cgImage: image, backingScale: 1,
                                             preferredScreenOriginAppKit: fixture.frame.origin,
                                             config: fixture.controller.config))
                let pin = try XCTUnwrap(pins.windows.last)
                let pinFrame = pin.window.frame
                fixture.probe.location = pinFrame.center
                let session = fixture.makeSession(.pinAnnotation(pin))
                try checkLockedStart(session, seed: seed, fixture: fixture) {
                    session.startPinAnnotation()
                } inspect: { overlay in
                    XCTAssertFalse(pin.window.isVisible)
                    if coversDesktop {
                        XCTAssertEqual(overlay.window.frame, screen.frame)
                    } else {
                        XCTAssertTrue(overlay.window.frame.contains(pinFrame))
                        XCTAssertNotEqual(overlay.window.frame, screen.frame)
                        let gutter = NSPoint(x: overlay.window.frame.minX + 3, y: pinFrame.midY)
                        XCTAssertFalse(pinFrame.contains(gutter))
                        fixture.probe.location = gutter
                        NSCursor.iBeam.set()
                        let checkpoint = fixture.probe.writes.count
                        session.refocus()
                        XCTAssertFalse(fixture.probe.writes.dropFirst(checkpoint).contains(.crosshair))
                    }
                }
                XCTAssertEqual(pin.window.frame, pinFrame)
                XCTAssertTrue(pin.window.isVisible)
            }
        }
    }

    func testTrackingAreasAndRefocusRouteToTheCanvasUnderTheCurrentPointer() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, left, right) = try makeTwoOverlays(fixture)
        let leftPoint = NSPoint(x: 90, y: 110)
        let rightPoint = NSPoint(x: 140, y: 130)
        XCTAssertTrue(left.window.isKeyWindow)

        for overlay in [left, right] {
            let expected: [NSTrackingArea.Options] = [
                [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                [.cursorUpdate, .activeInActiveApp, .inVisibleRect]
            ]
            for _ in 0..<2 {
                overlay.canvas.updateTrackingAreas()
                let areas = overlay.canvas.trackingAreas
                XCTAssertEqual(Set(areas.map(\.options.rawValue)), Set(expected.map(\.rawValue)))
                XCTAssertEqual(areas.count, expected.count)
                XCTAssertTrue(areas.allSatisfy { $0.owner === overlay.canvas })
            }
        }

        // No movement event is sent. A cursorUpdate with no tracking area
        // must work even though the pointer's panel isn't key.
        try right.cursorUpdate(at: rightPoint)
        XCTAssertEqual(NSCursor.current, .pointingHand)
        XCTAssertFalse(right.window.isKeyWindow)

        try fixture.probe.withoutAutomaticPointerCallbacks {
            NSCursor.iBeam.set()
            session.refocus()
            XCTAssertTrue(right.window.isKeyWindow)
            XCTAssertEqual(NSCursor.current, .pointingHand)

            NSCursor.arrow.set()
            session.refocus()
            XCTAssertEqual(NSCursor.current, .pointingHand, "Already-key refocus must still refresh")

            let menu = NSMenu()
            do {
                let notifications = NotificationCenter.default
                notifications.post(name: NSMenu.didBeginTrackingNotification, object: menu)
                defer { notifications.post(name: NSMenu.didEndTrackingNotification, object: menu) }
                try right.rightDown(at: rightPoint)
                XCTAssertTrue(session.hasVisibleWindows)
                NSCursor.iBeam.set()
                let checkpoint = fixture.probe.writes.count
                session.refocus()
                XCTAssertFalse(fixture.probe.writes.dropFirst(checkpoint).contains(.pointingHand))
            }

            // A key notification is a reason to refresh, not an ownership claim.
            NSCursor.iBeam.set()
            left.window.makeKey()
            XCTAssertTrue(left.window.isKeyWindow)
            XCTAssertEqual(NSCursor.current, .pointingHand)

            left.placePointer(at: leftPoint)
            session.refocus()
            XCTAssertEqual(NSCursor.current, .crosshair)

            fixture.probe.location = NSPoint(x: fixture.frame.maxX + 30, y: fixture.frame.midY)
            NSCursor.iBeam.set()
            let checkpoint = fixture.probe.writes.count
            session.refocus()
            XCTAssertFalse(fixture.probe.writes.dropFirst(checkpoint).contains(.crosshair))
            XCTAssertFalse(fixture.probe.writes.dropFirst(checkpoint).contains(.pointingHand))
        }
    }

    func testInactiveHoverStillTracksAndActivationRefreshesWithoutMovingAgain() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let inside = NSPoint(x: 135, y: 125)
        let (_, other, overlay) = try makeTwoOverlays(fixture)
        XCTAssertEqual(NSCursor.current, .crosshair)
        XCTAssertTrue(other.window.isKeyWindow)

        // Control the WindowServer's state at the NSApplication boundary so
        // key-before-active can be delivered in the same stack in every run.
        fixture.probe.appActive = false
        NSCursor.iBeam.set()
        let checkpoint = fixture.probe.writes.count
        try overlay.move(to: inside)
        try overlay.cursorUpdate(at: inside)
        XCTAssertEqual(fixture.probe.writes.count, checkpoint)
        let renderedBeforeActivation = try overlay.canvasPixels()
        let scale = Double(renderedBeforeActivation.width) / overlay.canvas.bounds.width
        XCTAssertGreaterThan(renderedBeforeActivation.pixel(x: Int(110 * scale), y: Int(110 * scale)).r, 240,
                             "Window preview should already be visible")
        let farEdge = Int((overlay.canvas.bounds.maxX - 8) * scale)
        XCTAssertLessThan(renderedBeforeActivation.pixel(x: farEdge, y: Int(105 * scale)).r, 200,
                          "Outside the preview should already be dimmed")

        // Let the actual AppKit key transition start while active, then model
        // key-before-active just as the panel returns from AppKit's callback.
        let keyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: overlay.window, queue: nil
        ) { _ in
            MainActor.assumeIsolated { fixture.probe.appActive = false }
        }
        defer { NotificationCenter.default.removeObserver(keyObserver) }
        fixture.probe.appActive = nil
        fixture.probe.withoutAutomaticPointerCallbacks { overlay.window.makeKey() }
        XCTAssertEqual(fixture.probe.appActive, false, "AppKit must deliver a real key transition")
        XCTAssertFalse(fixture.probe.writes.dropFirst(checkpoint).contains(.pointingHand))

        fixture.probe.appActive = true
        fixture.probe.withoutAutomaticPointerCallbacks {
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            XCTAssertEqual(NSCursor.current, .pointingHand)
        }
    }

    func testFastRegionDragLocksImmediatelyAndResolvesEachReleasePosition() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let bounds = CGRect(x: 95, y: 130, width: 315, height: 130)
        let scenarios: [(point: NSPoint, expected: NSCursor?)] = [
            (NSPoint(x: 30, y: 310), .crosshair),
            (NSPoint(x: bounds.maxX, y: bounds.maxY), nil),
            (bounds.center, .openHand)
        ]
        for (point, expected) in scenarios {
            let (session, overlay) = try fixture.start(at: bounds.origin)
            defer { session.cancelSession() }
            NSCursor.iBeam.set()
            try overlay.down(at: bounds.origin)
            XCTAssertEqual(NSCursor.current, .crosshair)
            NSCursor.arrow.set()
            try overlay.drag(to: NSPoint(x: bounds.maxX, y: bounds.maxY))
            XCTAssertEqual(NSCursor.current, .crosshair)
            try overlay.up(at: point)
            if let expected {
                XCTAssertEqual(NSCursor.current, expected)
            } else {
                assertResizeCursor(NSCursor.current)
            }
        }

        let (_, tiny) = try fixture.start(at: bounds.origin)
        try tiny.down(at: bounds.origin)
        try tiny.drag(to: NSPoint(x: bounds.minX + 3, y: bounds.minY + 2))
        try tiny.up(at: bounds.origin)
        XCTAssertEqual(NSCursor.current, .crosshair)
        _ = try tiny.renderCanvas()
        XCTAssertNil(tiny.canvas.toolbarItemRect(id: "tool.rect"))
    }

    func testDirectWindowClickAndSubthresholdDragUseTheCurrentDepthAndRefreshOnCapture() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let point = NSPoint(x: 308, y: 120)
        let front = pickerCandidate(id: 24)
        let back = pickerCandidate(id: 25)
        let (session, overlay) = try fixture.start(.directWindowCapture, at: point, candidates: [front, back])
        let image = try fixture.image(width: Int(back.rect.width), height: Int(back.rect.height))
        let requested = expectation(description: "Window picker requested capture")
        session.hasWindowCapturePermission = { true }
        session.captureIsolatedWindow = { id, _ in
            XCTAssertEqual(id, back.windowID, "Tab-selected window depth must survive the click")
            requested.fulfill()
            return CapturedWindowImage(image: image, scale: 1)
        }

        try overlay.key(kVK_Tab)
        XCTAssertEqual(NSCursor.current, .pointingHand)
        try overlay.down(at: point)
        XCTAssertEqual(NSCursor.current, .crosshair)
        let insideThreshold = NSPoint(x: point.x + 4, y: point.y)
        XCTAssertFalse(back.rect.contains(ASPoint(insideThreshold)))
        try overlay.drag(to: insideThreshold)
        XCTAssertEqual(NSCursor.current, .crosshair)
        try overlay.up(at: insideThreshold)
        XCTAssertEqual(NSCursor.current, .crosshair, "Hover after mouse-up is outside the preview")
        XCTAssertTrue(overlay.canvas.isCapturingIsolatedWindow, "The 4-point drag still clicks the previewed window")
        overlay.placePointer(at: NSPoint(x: back.rect.midX, y: back.rect.midY))
        NSCursor.iBeam.set()
        let didRefresh = expectation(description: "Isolated capture refreshes while the pointer is still")
        fixture.probe.onSet = { [weak probe = fixture.probe] cursor in
            if cursor == .crosshair {
                probe?.onSet = nil
                didRefresh.fulfill()
            }
        }
        await fulfillment(of: [requested, didRefresh], timeout: 3, enforceOrder: true)
        fixture.probe.onSet = nil
        XCTAssertEqual(NSCursor.current, .crosshair, "A locked window selection does not use the window-picker hand")
    }

    func testDirectWindowDragPastThresholdStaysCrosshairAndDoesNotClickCandidate() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let start = NSPoint(x: 125, y: 115)
        let end = NSPoint(x: 220, y: 160)
        let candidate = pickerCandidate()
        let (session, overlay) = try fixture.start(.directWindowCapture, at: start, candidates: [candidate])
        session.hasWindowCapturePermission = {
            XCTFail("A drag must not take the isolated-window click path")
            return false
        }
        XCTAssertEqual(NSCursor.current, .pointingHand)
        try overlay.down(at: start)
        XCTAssertEqual(NSCursor.current, .crosshair)
        try overlay.drag(to: end)
        try overlay.cursorUpdate(at: start)
        XCTAssertEqual(NSCursor.current, .crosshair)
        try overlay.up(at: NSPoint(x: 280, y: 95))
        XCTAssertEqual(NSCursor.current, .crosshair)
        XCTAssertTrue(session.hasVisibleWindows)
    }

    func testSelectionMovingAndResizingKeepTheirDragCursorsThroughOtherHoverTargets() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let selection = CGRect(x: 95, y: 105, width: 320, height: 170)
        let (movingSession, overlay) = try fixture.start()
        try overlay.select(selection)
        let toolbar = try overlay.button("tool.rect").center
        try overlay.cursorUpdate(at: selection.center)
        XCTAssertEqual(NSCursor.current, .openHand)
        try assertDrag(.closedHand, on: overlay, from: selection.center, through: toolbar)
        let priorToast = visibleToastWindow
        try overlay.rightDown(at: toolbar)
        XCTAssertTrue(visibleToastWindow === priorToast)
        try overlay.up(at: NSPoint(x: 30, y: 40))
        XCTAssertEqual(NSCursor.current, .crosshair)
        movingSession.cancelSession()

        // Do not use the geometry that was changed by the previous drag.
        let (_, resize) = try fixture.start()
        try resize.select(selection)
        let right = NSPoint(x: selection.maxX, y: selection.midY)
        let top = NSPoint(x: selection.midX, y: selection.minY)
        try resize.cursorUpdate(at: right)
        let horizontal = NSCursor.current
        assertResizeCursor(horizontal)
        try resize.cursorUpdate(at: top)
        let vertical = NSCursor.current
        assertResizeCursor(vertical)
        XCTAssertNotEqual(horizontal.image.tiffRepresentation, vertical.image.tiffRepresentation)

        let resizeToolbar = try resize.button("tool.rect").center
        try assertDrag(horizontal, on: resize, from: right,
                       through: NSPoint(x: right.x + 30, y: resizeToolbar.y), cursorUpdateAt: resizeToolbar)
        try resize.rightDown(at: top)
        try resize.up(at: top)
        XCTAssertEqual(NSCursor.current, vertical)

        // With a tool selected, Space is the existing way to move the selection.
        try resize.key(kVK_ANSI_1)
        resize.placePointer(at: selection.center)
        try resize.key(kVK_Space)
        XCTAssertEqual(NSCursor.current, .openHand)
        try resize.down(at: selection.center)
        XCTAssertEqual(NSCursor.current, .closedHand)
        try resize.key(kVK_Space, type: .keyUp)
        XCTAssertEqual(NSCursor.current, .closedHand)
        try resize.drag(to: NSPoint(x: selection.midX + 20, y: selection.midY + 20))
        XCTAssertEqual(NSCursor.current, .closedHand)
        try resize.up(at: NSPoint(x: 30, y: 40))
        XCTAssertEqual(NSCursor.current, .crosshair)
    }

    func testAnnotationDrawingMovingResizingAndCornerRadiusLockAndRespectHoverPriority() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        fixture.controller.updateConfig { $0.defaultFillEnabled = true }
        let (_, overlay) = try fixture.start()
        try overlay.select(CGRect(x: 95, y: 105, width: 340, height: 165))
        let left = NSPoint(x: 95, y: 155)
        try overlay.cursorUpdate(at: left)
        let selectionEdge = NSCursor.current
        assertResizeCursor(selectionEdge)

        try overlay.key(kVK_ANSI_1)
        let start = NSPoint(x: 255, y: 240)
        try assertDrag(.crosshair, on: overlay, from: start, through: left,
                       cursorUpdateAt: try overlay.button("tool.rect").center)
        try overlay.up(at: left)
        let objectDiagonal = NSCursor.current
        assertResizeCursor(objectDiagonal)
        XCTAssertNotEqual(objectDiagonal.image.tiffRepresentation, selectionEdge.image.tiffRepresentation,
                          "The object's diagonal handle wins over the underlying selection's horizontal edge")

        let corner = NSPoint(x: 245, y: 165)
        try overlay.cursorUpdate(at: corner)
        XCTAssertEqual(NSCursor.current, .pointingHand)
        let blank = NSPoint(x: 490, y: 70)
        try assertDrag(.pointingHand, on: overlay, from: corner, through: NSPoint(x: 235, y: 183), cursorUpdateAt: blank)
        let priorToast = visibleToastWindow
        try overlay.rightDown(at: blank)
        XCTAssertTrue(visibleToastWindow === priorToast)
        try overlay.up(at: blank)
        XCTAssertEqual(NSCursor.current, .crosshair)

        let toolbar = try overlay.button("tool.rect").center
        try assertDrag(objectDiagonal, on: overlay, from: left, through: NSPoint(x: 112, y: 160), cursorUpdateAt: toolbar)
        try overlay.up(at: blank)
        XCTAssertEqual(NSCursor.current, .crosshair)

        let border = NSPoint(x: 152, y: 160)
        try overlay.cursorUpdate(at: border)
        XCTAssertEqual(NSCursor.current, .openHand)
        try assertDrag(.closedHand, on: overlay, from: border, through: NSPoint(x: 164, y: 170), cursorUpdateAt: toolbar)
        try overlay.up(at: blank)
        XCTAssertEqual(NSCursor.current, .crosshair)

        let objectCenter = NSPoint(x: 197, y: 210)
        try overlay.cursorUpdate(at: objectCenter)
        XCTAssertEqual(NSCursor.current, .crosshair)
        for flags: NSEvent.ModifierFlags in [.control, .command] {
            overlay.placePointer(at: objectCenter)
            try overlay.flagsChanged(flags)
            XCTAssertEqual(NSCursor.current, .openHand)
            try assertDrag(.closedHand, on: overlay, from: objectCenter, through: objectCenter,
                           cursorUpdateAt: toolbar, flags: flags)
            try overlay.up(at: blank)
            XCTAssertEqual(NSCursor.current, .crosshair)
        }
        try overlay.key(kVK_ANSI_1)
        try overlay.cursorUpdate(at: objectCenter)
        XCTAssertEqual(NSCursor.current, .openHand)
        try overlay.down(at: objectCenter)
        XCTAssertEqual(NSCursor.current, .closedHand)
        try overlay.up(at: objectCenter)
        XCTAssertEqual(NSCursor.current, .openHand)
    }

    func testCurveControlKeepsPointingHandAsItPassesASelectionEdge() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        try overlay.select(CGRect(x: 95, y: 100, width: 340, height: 180))
        try overlay.key(kVK_ANSI_2)
        try overlay.down(at: NSPoint(x: 120, y: 120))
        try overlay.rightDown(at: NSPoint(x: 120, y: 120))
        try overlay.drag(to: NSPoint(x: 360, y: 240))
        try overlay.up(at: NSPoint(x: 360, y: 240))
        let control = NSPoint(x: 200, y: 160) // first third of the straight arrow
        try overlay.cursorUpdate(at: control)
        XCTAssertEqual(NSCursor.current, .pointingHand)
        try assertDrag(.pointingHand, on: overlay, from: control, through: NSPoint(x: 205, y: 155),
                       cursorUpdateAt: NSPoint(x: 95, y: 100))
        let priorToast = visibleToastWindow
        try overlay.rightDown(at: control)
        XCTAssertTrue(visibleToastWindow === priorToast)
        try overlay.up(at: NSPoint(x: 490, y: 85))
        XCTAssertEqual(NSCursor.current, .crosshair)
    }

    func testColorPickerAndToolbarDragMappingsAndDragOutCancellation() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, overlay) = try fixture.start()
        try overlay.select(CGRect(x: 95, y: 95, width: 340, height: 125))
        let textButton = try overlay.button("tool.text")
        let buttonGap = NSPoint(x: textButton.midX, y: textButton.minY - 2)
        try overlay.cursorUpdate(at: textButton.center)
        XCTAssertEqual(NSCursor.current, .pointingHand)
        try overlay.cursorUpdate(at: buttonGap)
        XCTAssertEqual(NSCursor.current, .crosshair, "Toolbar background isn't a button")
        let outside = NSPoint(x: 430, y: 65)
        try assertDrag(.pointingHand, on: overlay, from: textButton.center, through: outside)
        try overlay.up(at: outside)
        XCTAssertEqual(NSCursor.current, .crosshair)
        try overlay.cursorUpdate(at: NSPoint(x: 185, y: 145))
        XCTAssertEqual(NSCursor.current, .openHand, "Dragging out cancelled the text tool press")

        try overlay.key(kVK_ANSI_1)
        let swatch = try overlay.button("swatch.1")
        try overlay.click(at: swatch.center, count: 2)
        _ = try overlay.renderCanvas()
        // The default-sized picker opens below this fixture's swatch row.
        // These points fall inside the visible gradient, hue track and first swatch.
        let pickerLeft = max(8, min(overlay.canvas.bounds.maxX - 228, (swatch.midX - 110).rounded()))
        let pickerTop = (swatch.midY + 14 + 8).rounded()
        let sv = NSPoint(x: pickerLeft + 67, y: pickerTop + 60)
        let hue = NSPoint(x: pickerLeft + 152, y: pickerTop + 130)
        let quickColor = NSPoint(x: pickerLeft + 23, y: pickerTop + 156)
        try overlay.cursorUpdate(at: quickColor)
        XCTAssertEqual(NSCursor.current, .pointingHand)
        for control in [sv, hue] {
            try overlay.cursorUpdate(at: control)
            XCTAssertEqual(NSCursor.current, .crosshair)
            let oldColor = session.config.swatchColors[1]
            try assertDrag(.crosshair, on: overlay, from: control, through: NSPoint(x: control.x, y: outside.y),
                           cursorUpdateAt: textButton.center)
            XCTAssertNotEqual(session.config.swatchColors[1], oldColor, "The drag must also adjust the swatch")
            try overlay.up(at: quickColor)
            XCTAssertEqual(NSCursor.current, .pointingHand)
        }
    }

    func testCrossCanvasDragOwnsCursorUntilReleasedOnTheOtherCanvas() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (_, left, right) = try makeTwoOverlays(fixture)
        let selection = CGRect(x: 30, y: 75, width: 190, height: 120)
        try left.select(selection)
        let rightPoint = NSPoint(x: 110, y: 120)
        try right.cursorUpdate(at: rightPoint)
        XCTAssertEqual(NSCursor.current, .pointingHand)
        try left.down(at: selection.center)
        XCTAssertEqual(NSCursor.current, .closedHand)

        let crossing = left.localPoint(right.screenPoint(rightPoint))
        try left.drag(to: crossing)
        XCTAssertEqual(NSCursor.current, .closedHand)
        try right.move(to: rightPoint)
        XCTAssertEqual(NSCursor.current, .closedHand)
        try right.cursorUpdate(at: rightPoint)
        XCTAssertEqual(NSCursor.current, .closedHand)
        try left.flagsChanged(.command)
        XCTAssertEqual(NSCursor.current, .closedHand)
        try left.up(at: crossing)
        XCTAssertEqual(NSCursor.current, .pointingHand, "Release resolves the destination, not the window that caught the drag")
        _ = try left.renderCanvas()
        _ = try right.renderCanvas()
        XCTAssertNotNil(left.canvas.toolbarItemRect(id: "tool.rect"))
        XCTAssertNil(right.canvas.toolbarItemRect(id: "tool.rect"))
    }

    func testSpaceReleasedOnAnotherCanvasOrDuringDeactivationDoesNotStayLatched() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, left, right) = try makeTwoOverlays(fixture)
        let selection = CGRect(x: 30, y: 75, width: 190, height: 120)
        try left.select(selection)
        try left.key(kVK_ANSI_1)
        try left.cursorUpdate(at: selection.center)
        XCTAssertEqual(NSCursor.current, .crosshair)
        try left.key(kVK_Space)
        XCTAssertEqual(NSCursor.current, .openHand)

        right.placePointer(at: NSPoint(x: 145, y: 125))
        session.refocus()
        XCTAssertTrue(right.window.isKeyWindow)
        try right.key(kVK_Space, type: .keyUp)
        try left.cursorUpdate(at: selection.center)
        XCTAssertEqual(NSCursor.current, .crosshair)

        session.refocus()
        try left.key(kVK_Space)
        XCTAssertEqual(NSCursor.current, .openHand)
        fixture.probe.appActive = false
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        fixture.probe.appActive = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertEqual(NSCursor.current, .crosshair)
    }

    func testTextAndNumberEditorsKeepNativeCursorAndResumeCanvasOnCommitOrCancel() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, overlay) = try fixture.start()
        let selection = CGRect(x: 95, y: 100, width: 340, height: 200)
        try overlay.select(selection)
        try overlay.key(kVK_ANSI_3)
        let placement = NSPoint(x: selection.minX + 1, y: selection.midY)
        try overlay.cursorUpdate(at: placement)
        XCTAssertEqual(NSCursor.current, .iBeam, "Text placement takes precedence over the would-be selection edge")
        let textPoint = NSPoint(x: 175, y: 160)
        try overlay.down(at: textPoint)
        let text = try XCTUnwrap(overlay.window.firstResponder as? NSTextView)
        text.insertText("Editable", replacementRange: text.selectedRange())
        let insideText = overlay.canvas.convert(text.bounds.center, from: text)
        try assertNativeEditorOwnsCursor(overlay, at: insideText, session: session, editor: text)

        let toolbar = try overlay.button("tool.text").center
        try overlay.cursorUpdate(at: toolbar)
        XCTAssertEqual(NSCursor.current, .pointingHand, "While editing, a point routed to the toolbar still belongs to the canvas")
        overlay.placePointer(at: insideText)
        NSCursor.arrow.set()
        let cancellation = try overlay.keyEvent(kVK_Escape, characters: "\u{1b}")
        text.keyDown(with: cancellation)
        XCTAssertFalse(overlay.window.firstResponder === text)
        XCTAssertEqual(NSCursor.current, .iBeam, "Escape should restore the placement hint immediately")

        try overlay.down(at: textPoint)
        let committedText = try XCTUnwrap(overlay.window.firstResponder as? NSTextView)
        committedText.insertText("Saved", replacementRange: committedText.selectedRange())
        let committedPoint = overlay.canvas.convert(committedText.bounds.center, from: committedText)
        try overlay.rightDown(at: committedPoint)
        XCTAssertFalse(overlay.window.firstResponder === committedText)
        XCTAssertEqual(NSCursor.current, .iBeam)

        try overlay.key(kVK_ANSI_7)
        let number = NSPoint(x: 275, y: 210)
        try overlay.down(at: number)
        XCTAssertEqual(NSCursor.current, .crosshair, "Placing a badge is a draw, not field editing")
        let priorToast = visibleToastWindow
        try overlay.rightDown(at: number)
        XCTAssertTrue(visibleToastWindow === priorToast)
        try overlay.up(at: number)
        try overlay.down(at: number, count: 2)
        let fieldEditor = try XCTUnwrap(overlay.window.firstResponder as? NSTextView)
        XCTAssertTrue(fieldEditor.isFieldEditor)
        fieldEditor.insertText("42", replacementRange: NSRange(location: 0, length: fieldEditor.string.utf16.count))
        try assertNativeEditorOwnsCursor(overlay, at: number, session: session, editor: fieldEditor)
        let enter = try overlay.keyEvent(kVK_Return, characters: "\r")
        fieldEditor.keyDown(with: enter)
        XCTAssertFalse(overlay.window.firstResponder === fieldEditor)
        XCTAssertNotEqual(NSCursor.current, .iBeam)
        try overlay.down(at: number, count: 2)
        let reopened = try XCTUnwrap(overlay.window.firstResponder as? NSTextView)
        XCTAssertEqual(reopened.string, "42")
    }

    func testPinSlotRejectionKeepsTheSameEditorUntilRetryIsAccepted() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let point = NSPoint(x: 115, y: 105)
        let (session, overlay) = try fixture.start(at: point)
        defer { session.cancelSession() }
        let image = try fixture.colorSnapshot().cgImage
        let manager = fixture.controller.pinManager
        var config = fixture.controller.config
        config.pinMaxCount = 1
        XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: config))
        session.reservePin = { output, scale, origin in
            manager.reservePin(cgImage: output.image, backingScale: scale, preferredScreenOriginAppKit: origin,
                               config: config, annotationState: output.state)
        }
        session.onCompletePin = nil
        let selection = CGRect(x: 80, y: 90, width: 320, height: 230)
        try overlay.select(selection)
        try overlay.click(at: overlay.button("tool.rect").center)
        try overlay.stroke(from: CGPoint(x: 140, y: 150), to: CGPoint(x: 220, y: 210))
        let action = try overlay.button(ToolbarSlot.pin.key).center
        try overlay.click(at: action)
        XCTAssertEqual(session.phase, .editing)
        XCTAssertTrue(overlay.window.isVisible)
        manager.windows[0].closeSelf()
        try overlay.click(at: action)
        XCTAssertFalse(session.hasVisibleWindows)
        let accepted = try XCTUnwrap(manager.windows.last)
        XCTAssertTrue(accepted.window.isVisible)
        XCTAssertEqual(accepted.cgImage.width, 320)
        manager.closeAll()
    }

    func testTwoPhysical2880DisplaysSampleOnlyTheActiveCornerIncludingNegativeOrigin() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let session = fixture.makeSession(.normalCapture)
        var reads: [PixelRect] = []
        session.readPixels = { source, rect in
            reads.append(rect)
            return source.pixels(in: rect)
        }
        let width = 2880, height = 1800
        let corners = [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1)]
        let snapshots = try [1, 2].enumerated().map { display, scale -> CapturedScreenSnapshot in
            var bytes = [UInt8](repeating: 255, count: width * height * 4)
            for (corner, point) in corners.enumerated() { bytes[(point.1 * width + point.0) * 4] = UInt8(display * 16 + corner) }
            let frame = CGRect(x: display == 0 ? -width : 0, y: -100, width: width / scale, height: height / scale)
            return CapturedScreenSnapshot(screen: fixture.screen, frameInGlobalAppKit: frame,
                                          frameTopDown: ASRect(x: frame.minX, y: 100, width: frame.width, height: frame.height),
                                          cgImage: try XCTUnwrap(PixelBufferRGBA(width: width, height: height, rgba: bytes).makeCGImage()),
                                          backingScale: Double(scale), windowsLocalTopDown: [])
        }
        fixture.probe.withoutAutomaticPointerCallbacks { session.startWithSnapshots(snapshots) }
        var color: String?
        session.writeColorToClipboard = { color = $0; return true }
        for (display, snapshot) in snapshots.enumerated() {
            let overlay = try fixture.overlay(in: session, frame: snapshot.frameInGlobalAppKit)
            for (corner, point) in corners.enumerated() {
                try overlay.move(to: CGPoint(x: Double(point.0) / snapshot.backingScale, y: Double(point.1) / snapshot.backingScale))
                try overlay.key(kVK_ANSI_C)
                XCTAssertEqual(color, String(format: "#%02XFFFF", display * 16 + corner))
                XCTAssertTrue(session.hasVisibleWindows)
            }
        }
        XCTAssertFalse(reads.isEmpty)
        XCTAssertTrue(reads.allSatisfy { $0.width <= 11 && $0.height <= 11 })
    }

    func testLocalSampleFailureNeverPublishesOrShowsAConfirmation() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let snapshot = try fixture.colorSnapshot()
        for shift in [false, true] {
            let (session, overlay) = try fixture.start(at: NSPoint(x: 115, y: 105), snapshot: snapshot)
            defer { session.cancelSession() }
            let clock = FeedbackTestClock()
            session.scheduleColorCopyConfirmation = clock.schedule
            var reads = 0
            session.readPixels = { _, rect in
                reads += 1
                XCTAssertLessThanOrEqual(rect.width * rect.height, 121)
                return nil
            }
            let change = fixture.board.changeCount
            try overlay.key(kVK_ANSI_C, characters: "c", flags: shift ? [.shift] : [])
            XCTAssertGreaterThan(reads, 0)
            XCTAssertEqual(fixture.board.changeCount, change)
            XCTAssertTrue(clock.pendingDeadlines.isEmpty)
            XCTAssertEqual(session.hasVisibleWindows, !shift)
        }
    }

    func testBareCImmediatelyCopiesHEXAndKeepsOnlyTheMagnifierFeedback() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        ToastHUD.dismiss(ToastHUD.show("Reset test feedback", kind: .information))
        let point = NSPoint(x: 115, y: 105)
        let snapshot = try fixture.colorSnapshot()

        for showCompletionToast in [false, true] {
            fixture.controller.updateConfig { $0.showCompletionToast = showCompletionToast }
            let (session, overlay) = try fixture.start(at: point, snapshot: snapshot)
            defer { if session.hasVisibleWindows { session.cancelSession() } }
            let clock = FeedbackTestClock()
            session.scheduleColorCopyConfirmation = clock.schedule
            var exits = 0
            session.onSessionEnded = {
                XCTAssertFalse(overlay.window.isVisible)
                XCTAssertFalse(overlay.window.isKeyWindow)
                exits += 1
            }
            let previousChange = fixture.board.changeCount
            let before = try overlay.canvasPixels()
            var paint: [(CanvasPlane, CGRect)] = []
            overlay.canvas.observeLayerDraw = { paint.append(($0, $1)) }

            try overlay.key(kVK_ANSI_C, characters: "c")

            XCTAssertEqual(fixture.board.string(forType: .string), "#3A7BFF")
            XCTAssertEqual(fixture.board.changeCount, previousChange + 1)
            XCTAssertTrue(session.hasVisibleWindows)
            XCTAssertFalse(ToastHUD.isShowing)
            try assertOnlyKeycapChanged(from: before, in: overlay)
            XCTAssertEqual(paint.map(\.0), [.chrome])
            XCTAssertLessThanOrEqual(try XCTUnwrap(paint.first?.1.width), 22)
            overlay.canvas.observeLayerDraw = nil
            XCTAssertEqual(clock.pendingDeadlines, [0.5])

            clock.advance(to: 0.49)
            XCTAssertTrue(session.hasVisibleWindows)
            XCTAssertEqual(exits, 0)
            clock.advance(to: 0.5)
            XCTAssertFalse(session.hasVisibleWindows)
            XCTAssertEqual(exits, 1)
            XCTAssertEqual(fixture.board.changeCount, previousChange + 1)

            let (reopened, freshOverlay) = try fixture.start(at: point, snapshot: snapshot)
            defer { if reopened.hasVisibleWindows { reopened.cancelSession() } }
            XCTAssertTrue(try freshOverlay.canvasPixels() == before, "A new loupe should draw the original C keycap")
        }
    }

    func testBareCRestartsTheDeadlineWithANewSampleButIgnoresAutoRepeatAndPointerMovement() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, overlay) = try fixture.start(snapshot: fixture.colorSnapshot())
        let clock = FeedbackTestClock()
        session.scheduleColorCopyConfirmation = clock.schedule
        var exits = 0
        session.onSessionEnded = { exits += 1 }
        let previousChange = fixture.board.changeCount

        try overlay.key(kVK_ANSI_C, characters: "c")
        XCTAssertEqual(fixture.board.string(forType: .string), "#3A7BFF")
        clock.advance(to: 0.125)
        try overlay.move(to: NSPoint(x: 130.375, y: 120.375)) // rounds to pixel (261, 241) at 2x
        try overlay.key(kVK_ANSI_C, characters: "c", isARepeat: true)
        try overlay.key(kVK_ANSI_C, characters: "c", flags: .shift, isARepeat: true)
        XCTAssertEqual(clock.pendingDeadlines, [0.5])
        XCTAssertEqual(fixture.board.changeCount, previousChange + 1)
        XCTAssertEqual(fixture.board.string(forType: .string), "#3A7BFF")

        clock.advance(to: 0.375)
        try overlay.key(kVK_ANSI_C, characters: "c")
        XCTAssertEqual(fixture.board.string(forType: .string), "#E1336D")
        XCTAssertEqual(fixture.board.changeCount, previousChange + 2)
        XCTAssertEqual(clock.pendingDeadlines, [0.875])
        clock.advance(to: 0.5, deliveringCancelled: true)
        XCTAssertEqual(exits, 0)
        XCTAssertTrue(session.hasVisibleWindows)
        clock.advance(to: 0.875)
        XCTAssertEqual(exits, 1)
        XCTAssertFalse(session.hasVisibleWindows)
        XCTAssertEqual(fixture.board.changeCount, previousChange + 2)
    }

    func testShiftCCopiesRGBWithTheExistingToastAndWindowPickerHEXExitsSilently() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let snapshot = try fixture.colorSnapshot()

        for (windowPicker, showCompletionToast) in [(false, true), (false, false), (true, true)] {
            fixture.controller.updateConfig { $0.showCompletionToast = showCompletionToast }
            ToastHUD.dismiss(ToastHUD.show("Reset test feedback", kind: .information))
            defer { ToastHUD.dismiss(ToastHUD.show("Reset test feedback", kind: .information)) }
            let point = windowPicker ? NSPoint(x: fixture.frame.width - 0.5, y: fixture.frame.height - 0.5) : NSPoint(x: 115, y: 105)
            let (session, overlay) = try fixture.start(windowPicker ? .directWindowCapture : .normalCapture,
                                                       at: point, snapshot: snapshot)
            let clock = FeedbackTestClock()
            session.scheduleColorCopyConfirmation = clock.schedule
            var exits = 0
            session.onSessionEnded = { exits += 1 }
            let previousChange = fixture.board.changeCount

            try overlay.key(kVK_ANSI_C, characters: "c", flags: windowPicker ? [] : .shift)

            XCTAssertEqual(fixture.board.string(forType: .string), windowPicker ? "#0B1621" : "58, 123, 255")
            XCTAssertEqual(fixture.board.changeCount, previousChange + 1)
            XCTAssertFalse(session.hasVisibleWindows)
            XCTAssertEqual(exits, 1)
            XCTAssertTrue(clock.pendingDeadlines.isEmpty)
            let labels = toastTextFields(in: visibleToastWindow?.contentView).map(\.stringValue)
            XCTAssertEqual(labels, !windowPicker && showCompletionToast ? [L10n.tr("已复制 58, 123, 255", "Copied 58, 123, 255")] : [])
        }
    }

    func testFailedHEXWriteExitsWithoutConfirmationOrRetry() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        fixture.controller.updateConfig { $0.showCompletionToast = true }
        ToastHUD.dismiss(ToastHUD.show("Reset test feedback", kind: .information))
        let (session, overlay) = try fixture.start(snapshot: fixture.colorSnapshot())
        let clock = FeedbackTestClock()
        session.scheduleColorCopyConfirmation = clock.schedule
        var attempted: [String] = []
        session.writeColorToClipboard = { attempted.append($0); return false }
        var exits = 0
        session.onSessionEnded = { exits += 1 }
        let previousChange = fixture.board.changeCount

        try overlay.key(kVK_ANSI_C, characters: "c")
        XCTAssertEqual(attempted, ["#3A7BFF"])
        XCTAssertFalse(session.hasVisibleWindows)
        XCTAssertFalse(ToastHUD.isShowing)
        XCTAssertEqual(exits, 1)
        XCTAssertTrue(clock.pendingDeadlines.isEmpty)
        clock.advance(to: 1, deliveringCancelled: true)
        XCTAssertEqual(attempted, ["#3A7BFF"])
        XCTAssertEqual(fixture.board.changeCount, previousChange)
        XCTAssertEqual(exits, 1)
    }

    func testASelectionOrRecaptureRetiresThePendingColorCopy() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        defer { ToastHUD.dismiss(ToastHUD.show("Reset test feedback", kind: .information)) }
        let snapshot = try fixture.colorSnapshot()

        for recapturing in [false, true] {
            let (session, overlay) = try fixture.start(snapshot: snapshot)
            defer { if session.hasVisibleWindows { session.cancelSession() } }
            let clock = FeedbackTestClock()
            session.scheduleColorCopyConfirmation = clock.schedule
            var exits = 0
            session.onSessionEnded = { exits += 1 }
            try overlay.key(kVK_ANSI_C, characters: "c")
            XCTAssertEqual(clock.pendingDeadlines, [0.5])

            if recapturing {
                try overlay.key(kVK_F1, flags: .shift)
                let labels = toastTextFields(in: visibleToastWindow?.contentView).map(\.stringValue)
                XCTAssertEqual(labels, [L10n.tr("已重新抓屏", "Recaptured")])
                let pixels = try overlay.canvasPixels()
                XCTAssertFalse(try keycapContainsCheckmark(in: pixels, of: overlay))
            } else {
                try overlay.down(at: NSPoint(x: 115, y: 105))
            }
            XCTAssertTrue(clock.pendingDeadlines.isEmpty)
            clock.advance(to: 0.5, deliveringCancelled: true)
            XCTAssertEqual(exits, 0)
            XCTAssertTrue(session.hasVisibleWindows)
            if !recapturing {
                let end = NSPoint(x: 420, y: 305)
                try overlay.drag(to: end)
                try overlay.up(at: end)
                XCTAssertFalse(try overlay.button(ToolbarSlot.copy.key).isEmpty)
            }
        }
    }

    func testAnnotatedOutputFailsClosedAcrossAllEditorPresentationsAndActions() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        fixture.controller.updateConfig {
            $0.windowCaptureShadow = true
            $0.showCompletionToast = false
        }
        enum Presentation { case selection, window, standalone, windowedPin, fullscreenPin }
        for mode in [Presentation.selection, .window, .standalone, .windowedPin, .fullscreenPin] {
            let image = try fixture.image(width: 360, height: 260)
            let session: CaptureSessionCoordinator
            let overlay: CursorOverlay
            let center: CGPoint
            var editedPin: PinWindowController?
            switch mode {
            case .selection:
                (session, overlay) = try fixture.start()
                let rect = CGRect(x: 95, y: 110, width: 360, height: 260)
                try overlay.select(rect)
                center = rect.center
            case .window:
                (session, overlay) = try fixture.start(.directWindowCapture, candidates: [pickerCandidate()])
                session.captureIsolatedWindow = { _, scale in CapturedWindowImage(image: image, scale: scale) }
                session.hasWindowCapturePermission = { true }
                try overlay.click(at: CGPoint(x: 130, y: 120))
                await session.windowTask?.value
                center = CGPoint(x: 235, y: 195)
            case .standalone:
                let screen = fixture.screen
                session = fixture.makeSession(.standaloneImageEdit(image, 1, screen))
                session.startStandaloneImageEdit(cgImage: image, backingScale: 1, screen: screen)
                overlay = try fixture.overlay(in: session)
                center = overlay.canvas.bounds.center
            case .windowedPin, .fullscreenPin:
                fixture.controller.updateConfig { $0.pinAnnotationCoversDesktop = mode == .fullscreenPin }
                let pins = fixture.controller.pinManager
                XCTAssertTrue(pins.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil,
                                             config: fixture.controller.config))
                let pin = try XCTUnwrap(pins.windows.last)
                editedPin = pin
                session = fixture.makeSession(.pinAnnotation(pin))
                session.startPinAnnotation()
                overlay = try fixture.overlay(in: session)
                center = overlay.localPoint(pin.projectedImageFrame.center)
            }
            try overlay.click(at: overlay.button("tool.blur").center)
            try overlay.stroke(from: CGPoint(x: center.x - 65, y: center.y - 45), to: center)
            try overlay.click(at: overlay.button("tool.text").center)
            try overlay.down(at: CGPoint(x: center.x - 25, y: center.y + 28))
            let editor = try XCTUnwrap(overlay.window.firstResponder as? NSTextView, "\(mode)")
            editor.insertText("Private", replacementRange: editor.selectedRange())
            let originalBake = session.bakeAnnotations
            var outputs = 0
            var exits = 0
            var copied: CGImage?
            session.onCompleteCopy = { image, _ in copied = image; outputs += 1 }
            session.onCompletePin = { _, _, _ in outputs += 1 }
            session.onSaveImage = { _, _, _, _ in outputs += 1; return .cancelled }
            session.onSessionEnded = { exits += 1 }
            let originalSchedule = ToastHUD.scheduleDismissal
            var warnings = 0
            ToastHUD.scheduleDismissal = { delay, action in
                warnings += 1
                return originalSchedule(delay, action)
            }
            defer { ToastHUD.scheduleDismissal = originalSchedule }
            for failBlur in [false, true] {
                session.bakeAnnotations = { raw, objects, origin, scale in
                    XCTAssertEqual(objects.count, 2, "\(mode)")
                    XCTAssertTrue(objects.contains { if case .text(_, "Private", _, _, _, _, _, _, _) = $0.kind { return true }; return false })
                    guard failBlur else { return nil }
                    return AnnotationRenderer.bakeOutput(rawSelection: raw, objects: objects, selectionOrigin: origin,
                        pixelsPerPoint: scale, blurImage: { _, _ in nil })
                }
                let actions = ["done", "copy", "save", "save as"] + (editedPin == nil ? ["pin"] : [])
                for action in actions {
                    let before = warnings
                    switch action {
                    case "done": try overlay.click(at: overlay.button(ToolbarSlot.copy.key).center)
                    case "copy": try overlay.key(kVK_Return)
                    case "save": try overlay.click(at: overlay.button(ToolbarSlot.save.key).center)
                    case "save as": try overlay.key(kVK_ANSI_S, flags: [.command, .shift])
                    default: try overlay.click(at: overlay.button(ToolbarSlot.pin.key).center)
                    }
                    XCTAssertEqual(warnings, before + 1, "\(mode): \(action)")
                    XCTAssertEqual(outputs, 0)
                    XCTAssertEqual(exits, 0)
                    XCTAssertTrue(session.hasVisibleWindows)
                    if let editedPin { XCTAssertTrue(editedPin.cgImage === image) }
                }
            }
            try overlay.key(kVK_ANSI_Z, flags: [.command])
            session.bakeAnnotations = { _, objects, _, _ in
                XCTAssertEqual(objects.count, 1, "One undo must remove the committed text, not a failed output")
                if case .blur = objects.first?.kind {} else { XCTFail("Blur was lost") }
                return nil
            }
            try overlay.key(kVK_Return)
            try overlay.key(kVK_ANSI_Z, flags: [.command, .shift])
            var baked: CGImage?
            session.bakeAnnotations = { raw, objects, origin, scale in
                baked = originalBake(raw, objects, origin, scale)
                return baked
            }
            var shadowAttempts = 0
            session.addWindowShadow = { _, _ in shadowAttempts += 1; return nil }
            try overlay.key(kVK_Return)
            XCTAssertEqual(shadowAttempts, mode == .window ? 1 : 0)
            let delivered = try XCTUnwrap(editedPin?.cgImage ?? copied)
            let expected = try XCTUnwrap(PixelBufferRGBA(cgImage: XCTUnwrap(baked)))
            XCTAssertTrue(PixelBufferRGBA(cgImage: delivered) == expected, "Deliver the baked pixels, even without a shadow")
            if mode == .window { XCTAssertFalse(expected == PixelBufferRGBA(cgImage: image)) }
            XCTAssertEqual(exits, 1)
            XCTAssertEqual(outputs, editedPin == nil ? 1 : 0)
            XCTAssertFalse(session.hasVisibleWindows)
        }
    }

    func testOCRAndLongshotIgnoreAnnotationsAndUseOriginalPixels() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        for action in [ToolbarSlot.longshot, .ocr] {
            let (session, overlay) = try fixture.start()
            try overlay.select(CGRect(x: 80, y: 75, width: 400, height: 260))
            try overlay.click(at: overlay.button("tool.rect").center)
            try overlay.stroke(from: CGPoint(x: 140, y: 125), to: CGPoint(x: 215, y: 190))
            session.bakeAnnotations = { _, _, _, _ in XCTFail("Raw handoff invoked compositor"); return nil }
            var raw: PixelBufferRGBA?
            session.onStartOCR = { image, _ in raw = PixelBufferRGBA(cgImage: image) }
            session.onStartLongshot = { _, _, crop, _, _ in raw = crop }
            try overlay.click(at: overlay.button(action.key).center)
            let delivered = try XCTUnwrap(raw)
            XCTAssertEqual(delivered.width, 400)
            XCTAssertTrue(delivered.rgba.allSatisfy { $0 == 255 })
        }
    }

    func testMissingPixelsDoNotOpenAFittedSubstituteOrDiscardTheCurrentDraft() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let image = try fixture.image(width: 320, height: 240)
        let screen = fixture.screen
        let schedule = ToastHUD.scheduleDismissal
        var warnings = 0
        ToastHUD.scheduleDismissal = { delay, action in warnings += 1; return schedule(delay, action) }
        defer { ToastHUD.scheduleDismissal = schedule }
        let standalone = fixture.makeSession(.standaloneImageEdit(image, 1, screen))
        standalone.makePixelSource = { $0 === image ? nil : ImagePixelSource($0) }
        standalone.startStandaloneImageEdit(cgImage: image, backingScale: 1, screen: screen)
        XCTAssertEqual(standalone.phase, .terminated)
        XCTAssertFalse(standalone.hasVisibleWindows)
        XCTAssertEqual(warnings, 1)

        let pins = fixture.controller.pinManager
        XCTAssertTrue(pins.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil,
                                     config: fixture.controller.config))
        let pin = try XCTUnwrap(pins.windows.first)
        let editor = fixture.makeSession(.pinAnnotation(pin))
        editor.makePixelSource = { _ in nil }
        editor.startPinAnnotation()
        XCTAssertEqual(editor.phase, .terminated)
        XCTAssertTrue(pin.window.isVisible)
        XCTAssertTrue(pin.cgImage === image)
        XCTAssertEqual(warnings, 2)

        let base = try fixture.snapshot()
        let (session, overlay) = try fixture.start(snapshot: base)
        session.readPixels = { _, _ in nil }
        try overlay.select(CGRect(x: 80, y: 75, width: 400, height: 260))
        try overlay.click(at: overlay.button("tool.rect").center)
        try overlay.stroke(from: CGPoint(x: 140, y: 125), to: CGPoint(x: 215, y: 190))
        session.onStartLongshot = { _, _, _, _, _ in XCTFail("Delivered a missing crop") }
        try overlay.click(at: overlay.button(ToolbarSlot.longshot.key).center)
        XCTAssertEqual(warnings, 3)
        session.makePixelSource = { _ in nil }
        try overlay.key(kVK_F1, flags: .shift)
        XCTAssertEqual(warnings, 4)
        XCTAssertTrue(session.hasVisibleWindows)
        let bake = session.bakeAnnotations
        session.bakeAnnotations = { raw, objects, origin, scale in
            XCTAssertEqual(raw.width, 400)
            XCTAssertEqual(objects.count, 1)
            return bake(raw, objects, origin, scale)
        }
        let before = fixture.board.changeCount
        try overlay.key(kVK_Return)
        waitForClipboard(fixture.controller)
        XCTAssertEqual(fixture.board.changeCount, before + 1)
    }

    private final class WindowReply {
        let requested = XCTestExpectation(description: "Window read started")
        var continuation: CheckedContinuation<CGImage?, Never>?

        func read(_ windowID: UInt32, _ scale: Double) async -> CapturedWindowImage? {
            let image: CGImage? = await withCheckedContinuation {
                continuation = $0
                requested.fulfill()
            }
            return image.map { CapturedWindowImage(image: $0, scale: scale) }
        }

        func deliver(_ image: CGImage?) {
            continuation?.resume(returning: image)
            continuation = nil
        }
    }

    func testInvalidatedWindowRepliesAreSilentAfterNewInteraction() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let point = NSPoint(x: 135, y: 100)
        for change in ["down", "other canvas", "withdraw here", "withdraw elsewhere", "text", "save", "exit"] {
            for reply in ["image", "empty", "permission lost"] {
                let (session, left, right) = try makeTwoOverlays(fixture)
                let read = WindowReply()
                var preflights = 0
                session.hasWindowCapturePermission = { preflights += 1; return true }
                session.captureIsolatedWindow = read.read
                if change == "withdraw elsewhere" {
                    try right.select(CGRect(x: 40, y: 330, width: 230, height: 100))
                }
                let original = right.canvas.selection
                try right.click(at: point)
                let task = try XCTUnwrap(session.windowTask)
                await fulfillment(of: [read.requested], timeout: 3)
                try left.move(to: point)
                XCTAssertTrue(right.canvas.isCapturingIsolatedWindow, "Hover is not interaction")
                switch change {
                case "down": try right.down(at: point)
                case "other canvas": try left.key(kVK_Space)
                case "withdraw here", "withdraw elsewhere":
                    let receiver = change == "withdraw here" ? right : left
                    try receiver.rightDown(at: point)
                    XCTAssertTrue(session.hasVisibleWindows)
                    XCTAssertEqual(right.canvas.selection, original)
                    if original == nil {
                        try right.cursorUpdate(at: point)
                        XCTAssertEqual(NSCursor.current, .pointingHand)
                    }
                    try receiver.select(CGRect(x: 20, y: 70, width: 250, height: 150))
                    XCTAssertEqual(receiver.canvas.selection?.width, 250)
                case "text":
                    try right.select(NSRect(x: 25, y: 70, width: 280, height: 190))
                    try right.click(at: right.button("tool.text").center)
                    try right.click(at: point)
                    let editor = try XCTUnwrap(right.window.firstResponder as? NSTextView)
                    editor.insertText("Keep draft", replacementRange: editor.selectedRange())
                case "save":
                    session.onSaveImage = { _, _, _, _ in .cancelled }
                    session.finishWithSave(image: fixture.snapshotImage, scale: 1, forceDialog: true)
                default: session.cancelSession()
                }
                XCTAssertFalse(right.canvas.isCapturingIsolatedWindow)
                session.hasWindowCapturePermission = { preflights += 1; return reply != "permission lost" }
                // Sample a stable patch away from the insertion caret/loupe on each canvas.
                let area = PixelRect(x: 35, y: 82, width: 50, height: 30)
                let before = try [left, right].map { try XCTUnwrap($0.canvasPixels().cropped(to: area)) }
                let editor = right.window.firstResponder as? NSTextView
                let schedule = ToastHUD.scheduleDismissal
                ToastHUD.scheduleDismissal = { _, _ in XCTFail("A retired window request showed a warning"); return {} }
                defer { ToastHUD.scheduleDismissal = schedule }
                let checkpoint = fixture.probe.writes.count
                await fixture.probe.withoutSystemCursorEvents {
                    read.deliver(reply == "image" ? fixture.snapshotImage : nil)
                    await task.value
                }
                XCTAssertFalse(fixture.probe.writes.dropFirst(checkpoint).contains { $0 == .pointingHand || $0 == .crosshair })
                let after = try [left, right].map { try XCTUnwrap($0.canvasPixels().cropped(to: area)) }
                XCTAssertTrue(before == after)
                if change == "text" {
                    XCTAssertTrue(right.window.firstResponder === editor)
                    XCTAssertEqual(editor?.string, "Keep draft")
                }
                XCTAssertEqual(preflights, 1)
                XCTAssertEqual(session.hasVisibleWindows, change != "exit")
                session.cancelSession()
            }
        }
    }

    func testBothLongIsolatedWindowSourcesKeepFullResolutionForVectorOutput() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        fixture.controller.updateConfig { $0.windowCaptureShadow = false }
        for width in [1200, 2880] {
            let (session, overlay) = try fixture.start(.directWindowCapture, candidates: [pickerCandidate()])
            let cg = try XCTUnwrap(CGContext(data: nil, width: width, height: 30000, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
            session.captureIsolatedWindow = { _, scale in CapturedWindowImage(image: cg, scale: scale) }
            session.hasWindowCapturePermission = { true }
            try overlay.click(at: CGPoint(x: 130, y: 120))
            await session.windowTask?.value
            let result = try XCTUnwrap(session.renderStandaloneAnnotatedOutputSample())
            XCTAssertEqual(result.width, width)
            XCTAssertEqual(result.height, 30000)
            session.cancelSession()
        }
    }

    func testFittedIsolatedWindowUsesBothRoundedAxesAndOriginalDPI() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        fixture.controller.updateConfig { $0.windowCaptureShadow = false }
        let (session, overlay) = try fixture.start(.directWindowCapture, candidates: [pickerCandidate()])
        let source = try fixture.image(width: 1193, height: 901)
        session.hasWindowCapturePermission = { true }
        session.captureIsolatedWindow = { _, scale in CapturedWindowImage(image: source, scale: scale) }
        try overlay.click(at: CGPoint(x: 130, y: 120))
        await session.windowTask?.value
        let fit = min(overlay.canvas.bounds.width * 0.92 / 1193, overlay.canvas.bounds.height * 0.86 / 901)
        let expected = CGSize(width: 1193 / (1193 * fit).rounded(), height: 901 / (901 * fit).rounded())
        XCTAssertNotEqual(expected.width, expected.height)
        let center = overlay.canvas.bounds.center
        try overlay.click(at: overlay.button("tool.blur").center)
        try overlay.stroke(from: CGPoint(x: center.x - 27, y: center.y - 21), to: center)
        let bake = session.bakeAnnotations
        var projection: CGSize?, dpiScale: Double?
        session.bakeAnnotations = { raw, objects, origin, scales in
            projection = scales
            return bake(raw, objects, origin, scales)
        }
        session.onCompleteCopy = { image, scale in
            XCTAssertEqual(image.width, source.width)
            XCTAssertEqual(image.height, source.height)
            dpiScale = scale
        }
        try overlay.click(at: overlay.button(ToolbarSlot.copy.key).center)
        XCTAssertEqual(projection, expected)
        XCTAssertEqual(dpiScale, 1)
    }

    func testIsolatedWindowUsesSourceScaleNotPreviewDisplay() async throws {
        let fixture = try CursorFixture { $0.windowCaptureShadow = false }
        defer { fixture.cleanup() }
        let (session, overlay) = try fixture.start(.directWindowCapture, candidates: [pickerCandidate()])
        let image = try fixture.image(width: 340, height: 240)
        session.hasWindowCapturePermission = { true }
        session.captureIsolatedWindow = { _, _ in CapturedWindowImage(image: image, scale: 2) }
        try overlay.click(at: CGPoint(x: 130, y: 120))
        await session.windowTask?.value
        XCTAssertEqual(overlay.canvas.selection?.width, 170)
        var scale: Double?
        session.onCompleteCopy = { _, value in scale = value }
        try overlay.key(kVK_Return)
        XCTAssertEqual(scale, 2)
    }

    func testWindowClipboardHandoffUsesUnshadowedSourceAxesNotPreviewOrFinalSize() async throws {
        enum Shadow: CaseIterable { case off, on, renderFailure }
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let app = fixture.controller
        let context = try XCTUnwrap(CGContext(data: nil, width: 1301, height: 291, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 1301, height: 291), cornerWidth: 15, cornerHeight: 15, transform: nil))
        context.fillPath()
        let image = try XCTUnwrap(context.makeImage())
        for scale in [1.0, 2.0] {
            for previewWidth in [600.0, 1500.0] {
                for shadow in Shadow.allCases {
                    app.updateConfig { $0.windowCaptureShadow = shadow != .off }
                    let frame = CGRect(origin: fixture.frame.origin, size: CGSize(width: previewWidth, height: fixture.frame.height))
                    let snapshot = try fixture.snapshot(in: frame, candidates: [pickerCandidate()])
                    let (session, overlay) = try fixture.start(.directWindowCapture, snapshot: snapshot)
                    session.hasWindowCapturePermission = { true }
                    session.captureIsolatedWindow = { _, _ in .init(image: image, scale: scale) }
                    if shadow == .renderFailure { session.addWindowShadow = { _, _ in nil } }
                    try overlay.click(at: CGPoint(x: 130, y: 120))
                    await session.windowTask?.value
                    let selection = try XCTUnwrap(overlay.canvas.selection)
                    try overlay.click(at: overlay.button("tool.rect").center)
                    try overlay.stroke(from: CGPoint(x: selection.minX + 10, y: selection.minY + 12),
                                       to: CGPoint(x: selection.minX + 58, y: selection.minY + 41))
                    try overlay.key(kVK_Return)
                    await app.waitForPendingClipboardPublication()
                    let publicImage = try XCTUnwrap(OutputService.readImageFromClipboard(from: fixture.board)).cgImage
                    await withCheckedContinuation { done in app.triggerPinOrRestore { done.resume() } }
                    let pin = try XCTUnwrap(app.pinManager.windows.last)
                    XCTAssertEqual(pin.cgImage.width, 1301 + (shadow == .on ? Int(68 * scale) : 0))
                    XCTAssertEqual(pin.cgImage.height, 291 + (shadow == .on ? Int(68 * scale) : 0))
                    XCTAssertTrue(PixelBufferRGBA(cgImage: pin.cgImage) == PixelBufferRGBA(cgImage: publicImage))
                    if shadow == .off {
                        let state = try XCTUnwrap(pin.pinAnnotationState)
                        XCTAssertEqual(state.pixelsPerPoint, CGSize(width: 1301 / selection.width, height: 291 / selection.height))
                        XCTAssertEqual(state.document.objects.first?.boundingBox, ASRect(x: 10, y: 12, width: 48, height: 29))
                        pin.requestAnnotation()
                        let edit = try XCTUnwrap(app.activeCaptureSession)
                        let deadline = ContinuousClock.now + .seconds(5)
                        while edit.phase == .openingPin, ContinuousClock.now < deadline { await Task.yield() }
                        let editor = try PinAnnotationEditor(edit)
                        try editor.key(kVK_ANSI_Z, "z", modifiers: .command)
                        try editor.key(kVK_Return, "\r")
                        XCTAssertNil(pin.pinAnnotationState)
                        XCTAssertTrue(PixelBufferRGBA(cgImage: pin.cgImage) == PixelBufferRGBA(cgImage: image))
                    } else {
                        XCTAssertNil(pin.pinAnnotationState)
                    }
                    pin.closeSelf()
                }
            }
        }
    }

    func testMixedScaleWindowCopySaveAndPinUseFrozenSourceIdentity() async throws {
        let fixture = try CursorFixture { cfg in
            cfg.windowCaptureShadow = true
            cfg.askBeforeSave = true
            cfg.showCompletionToast = true
        }
        defer { fixture.cleanup() }
        let app = fixture.controller
        var sources: [UInt32] = []
        let resolve = ToastHUD.resolveDisplay
        defer { ToastHUD.resolveDisplay = resolve }
        ToastHUD.resolveDisplay = { id in
            sources.append(id)
            return (fixture.screen, fixture.screen.visibleFrame)
        }
        for sourceScale in [1.0, 2.0] {
            let displayScale = 3 - sourceScale
            let image = try fixture.image(width: 1320, height: 290)
            let sourceID: UInt32 = 987
            var referenceOutput: PixelBufferRGBA?
            for previewWidth in [600.0, 1500.0] {
                let preview = CGRect(origin: fixture.frame.origin, size: CGSize(width: previewWidth, height: fixture.frame.height))
                let snapshot = CapturedScreenSnapshot(screen: fixture.screen, frameInGlobalAppKit: preview,
                    frameTopDown: .init(x: 0, y: 0, width: preview.width, height: preview.height),
                    cgImage: fixture.snapshotImage, backingScale: displayScale, windowsLocalTopDown: [pickerCandidate()], displayID: sourceID)
                for route in [ToolbarSlot.copy, .save, .pin] {
                    let (session, overlay) = try fixture.start(.directWindowCapture, snapshot: snapshot)
                    session.hasWindowCapturePermission = { true }
                    session.captureIsolatedWindow = { _, scale in
                        XCTAssertEqual(scale, displayScale)
                        return .init(image: image, scale: sourceScale)
                    }
                    try overlay.click(at: CGPoint(x: 130, y: 120))
                    await session.windowTask?.value
                    let projection = try XCTUnwrap(overlay.canvas.selection)
                    XCTAssertEqual(projection.width < Double(image.width) / sourceScale, preview.width == 600)
                    let file = app.configURL.deletingLastPathComponent().appendingPathComponent("window.png")
                    app.saves.writeOriginal = isolatedPNGWriter(registry: file.deletingLastPathComponent().appendingPathComponent("registry"))
                    app.saves.chooseDestination = { _ in .init(url: file, format: .png, smartPngCompression: false, quality: .balanced) }
                    sources.removeAll()
                    try overlay.click(at: overlay.button(route.key).center)
                    waitForSave(app)
                    await app.waitForPendingClipboardPublication()
                    let shadowWidth = image.width + Int(68 * sourceScale)
                    switch route {
                    case .copy:
                        let output = try XCTUnwrap(OutputService.readImageFromClipboard(from: fixture.board))
                        let pixels = try XCTUnwrap(PixelBufferRGBA(cgImage: output.cgImage))
                        if let referenceOutput {
                            XCTAssertTrue(pixels == referenceOutput, "Fitting the same window must not change its shadow or pixels")
                        }
                        referenceOutput = pixels
                        XCTAssertEqual(output.cgImage.width, shadowWidth)
                        XCTAssertEqual(output.pointSize.width, Double(shadowWidth) / sourceScale, accuracy: 0.2)
                        XCTAssertEqual(sources, [sourceID])
                    case .save:
                        let rep = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: file)))
                        let cgImage = try XCTUnwrap(rep.cgImage)
                        XCTAssertTrue(PixelBufferRGBA(cgImage: cgImage) == referenceOutput)
                        XCTAssertEqual(rep.pixelsWide, shadowWidth)
                        XCTAssertEqual(rep.size.width, Double(shadowWidth) / sourceScale, accuracy: 0.2)
                        XCTAssertEqual(sources, [sourceID])
                    default:
                        let pin = try XCTUnwrap(app.pinManager.windows.last)
                        XCTAssertEqual(pin.cgImage.width, image.width)
                        XCTAssertEqual(pin.baseSize.width, Double(image.width) / sourceScale)
                        pin.closeSelf()
                    }
                }
            }
        }
    }

    func testWindowRequestRetiredBeforeDispatchDoesNotStartSystemRead() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, _, right) = try makeTwoOverlays(fixture)
        session.hasWindowCapturePermission = { true }
        session.captureIsolatedWindow = { _, _ in XCTFail("Started retired capture"); return nil }
        let point = NSPoint(x: 135, y: 100)
        try right.click(at: point)
        let retired = try XCTUnwrap(session.windowTask)
        try right.down(at: point)
        await retired.value
        XCTAssertTrue(session.hasVisibleWindows)
        XCTAssertFalse(right.canvas.isCapturingIsolatedWindow)
    }

    func testInvalidatedWindowCannotReleaseNewRequestOrEraseColorOnAnotherCanvas() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        fixture.controller.updateConfig { $0.windowSnap = true }
        let (session, left, right) = try makeTwoOverlays(fixture)
        let clock = FeedbackTestClock()
        session.scheduleColorCopyConfirmation = clock.schedule
        let point = NSPoint(x: 135, y: 100)
        try left.key(kVK_Space) // Leave the left canvas ready for bare C.
        let a = WindowReply()
        session.hasWindowCapturePermission = { true }
        session.captureIsolatedWindow = a.read
        try right.click(at: point)
        let first = try XCTUnwrap(session.windowTask)
        await fulfillment(of: [a.requested], timeout: 3)
        left.placePointer(at: point)
        try right.key(kVK_ANSI_C, isARepeat: true)
        XCTAssertTrue(right.canvas.isCapturingIsolatedWindow)
        try right.key(kVK_ANSI_C) // The key panel is right; the actual interaction is on the left.
        XCTAssertEqual(clock.pendingDeadlines, [0.5])
        a.deliver(nil)
        await first.value
        XCTAssertEqual(clock.pendingDeadlines, [0.5])

        let b = WindowReply()
        session.captureIsolatedWindow = b.read
        try right.click(at: point)
        let second = try XCTUnwrap(session.windowTask)
        await fulfillment(of: [b.requested], timeout: 3)
        let c = WindowReply()
        session.captureIsolatedWindow = c.read
        try right.click(at: point)
        let third = try XCTUnwrap(session.windowTask)
        await fulfillment(of: [c.requested], timeout: 3)
        b.deliver(fixture.snapshotImage)
        await second.value
        XCTAssertTrue(right.canvas.isCapturingIsolatedWindow)
        c.deliver(try fixture.image(width: 220, height: 130))
        await third.value
        XCTAssertFalse(right.canvas.isCapturingIsolatedWindow)
        XCTAssertFalse(try right.button(ToolbarSlot.copy.key).isEmpty)
    }

    func testWindowFailureClearsOnlyItsOwnColorConfirmation() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        fixture.controller.updateConfig { $0.windowSnap = true }
        let point = NSPoint(x: 135, y: 100)
        for result in ["empty", "conversion", "denied", "shift", "write failure", "picker"] {
            let mode: CaptureSessionCoordinator.SessionMode = result == "picker" ? .directWindowCapture : .normalCapture
            let (session, overlay) = try fixture.start(mode, at: point, candidates: [pickerCandidate()])
            let clock = FeedbackTestClock()
            session.scheduleColorCopyConfirmation = clock.schedule
            let read = WindowReply()
            session.captureIsolatedWindow = read.read
            session.hasWindowCapturePermission = { true }
            try overlay.click(at: point)
            let task = try XCTUnwrap(session.windowTask)
            await fulfillment(of: [read.requested], timeout: 3)
            if result == "write failure" { session.writeColorToClipboard = { _ in false } }
            try overlay.key(kVK_ANSI_C, flags: result == "shift" ? [.shift] : [])
            let pending = ["empty", "conversion", "denied"].contains(result)
            XCTAssertEqual(overlay.canvas.isCapturingIsolatedWindow, pending)
            XCTAssertEqual(clock.pendingDeadlines.isEmpty, !pending)
            session.makePixelSource = { _ in nil }
            ToastHUD.dismiss(ToastHUD.show("Reset", kind: .information))
            session.hasWindowCapturePermission = { result != "denied" }
            read.deliver(result == "conversion" ? fixture.snapshotImage : nil)
            await task.value
            clock.advance(to: 1, deliveringCancelled: true)
            let warned = result == "empty" || result == "conversion"
            XCTAssertEqual(session.hasVisibleWindows, warned)
            XCTAssertEqual(ToastHUD.isShowing, warned)
            session.cancelSession()
        }
    }

    func testWindowSnapCompletingDuringColorConfirmationKeepsTheSelectionOpen() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        fixture.controller.updateConfig { $0.windowSnap = true }
        let point = NSPoint(x: 150, y: 120)
        let (session, overlay) = try fixture.start(at: point, candidates: [pickerCandidate()])
        let clock = FeedbackTestClock()
        session.scheduleColorCopyConfirmation = clock.schedule
        let captures = AsyncStream<CGImage>.makeStream()
        defer { captures.continuation.finish() }
        session.hasWindowCapturePermission = { true }
        session.captureIsolatedWindow = { _, _ in
            var iterator = captures.stream.makeAsyncIterator()
            return await iterator.next().map { CapturedWindowImage(image: $0, scale: 1) }
        }

        try overlay.click(at: point)
        XCTAssertTrue(overlay.canvas.isCapturingIsolatedWindow)
        try overlay.key(kVK_ANSI_C, characters: "c")
        XCTAssertEqual(fixture.board.string(forType: .string), "#FFFFFF")
        XCTAssertEqual(clock.pendingDeadlines, [0.5])

        captures.continuation.yield(try fixture.image(width: 180, height: 120))
        let deadline = ContinuousClock.now + .seconds(3)
        while overlay.canvas.isCapturingIsolatedWindow, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(overlay.canvas.isCapturingIsolatedWindow)
        XCTAssertTrue(clock.pendingDeadlines.isEmpty)
        clock.advance(to: 0.5, deliveringCancelled: true)
        XCTAssertTrue(session.hasVisibleWindows)
        XCTAssertFalse(try overlay.button(ToolbarSlot.copy.key).isEmpty)
    }

    func testEscAndExternalCancelRetireThePendingColorCopyBeforeReplacingTheSession() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let snapshot = try fixture.colorSnapshot()

        for viaEsc in [true, false] {
            let clock = FeedbackTestClock()
            let (first, original) = try fixture.start(snapshot: snapshot)
            first.scheduleColorCopyConfirmation = clock.schedule
            var originalExits = 0
            first.onSessionEnded = { originalExits += 1 }
            try original.key(kVK_ANSI_C, characters: "c")
            if viaEsc { try original.key(kVK_Escape) } else { first.cancelSession() }
            XCTAssertEqual(originalExits, 1)
            XCTAssertTrue(clock.pendingDeadlines.isEmpty)

            clock.advance(to: 0.25)
            let (second, replacement) = try fixture.start(snapshot: snapshot)
            second.scheduleColorCopyConfirmation = clock.schedule
            var replacementExits = 0
            second.onSessionEnded = { replacementExits += 1 }
            try replacement.key(kVK_ANSI_C, characters: "c")
            clock.advance(to: 0.5, deliveringCancelled: true)
            XCTAssertEqual(originalExits, 1)
            XCTAssertEqual(replacementExits, 0)
            XCTAssertTrue(second.hasVisibleWindows)
            XCTAssertTrue(try keycapContainsCheckmark(in: replacement.canvasPixels(), of: replacement))
            clock.advance(to: 0.75)
            XCTAssertEqual(replacementExits, 1)
            XCTAssertFalse(second.hasVisibleWindows)
        }
    }

    func testSupersededDirectOCRCannotLaunchAnOverlayOrReportCaptureErrors() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let app = fixture.controller
        app.hasRecordingPermission = { true }
        app.showRecordingGuidance = { XCTFail("Stale capture requested permission") }
        app.reportCaptureFailure = { XCTFail("Stale capture reported failure") }
        app.reportCaptureNotice = { _ in XCTFail("Stale capture reported notice") }
        for succeed in [true, false] {
            app.captureDisplays = {
                _ = app.ocrBubbleManager.beginResult()
                if succeed { return [try fixture.snapshot()] }
                throw CocoaError(.fileReadUnknown)
            }
            app.triggerDirectOCRCapture()
            await app.snapshotTask?.value
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            XCTAssertNil(app.activeCaptureSession)
            app.activeCaptureSession?.cancelSession()
        }
    }

    func testCaptureStartupClassifiesEmptyErrorsAndRejectsCompetingActions() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let app = fixture.controller
        let capture = app.captureDisplays
        let guidance = app.showRecordingGuidance
        let failure = app.reportCaptureFailure
        defer {
            app.captureDisplays = capture
            app.showRecordingGuidance = guidance
            app.reportCaptureFailure = failure
        }
        XCTAssertTrue(app.pinManager.createPin(cgImage: fixture.snapshotImage, backingScale: 1,
            preferredScreenOriginAppKit: nil, config: app.config))
        let pin = try XCTUnwrap(app.pinManager.windows.first)
        enum CaptureReply { case none, empty, error, cancelled, stale }
        let cases: [(reply: CaptureReply, allowed: [Bool], guidance: Int, failures: Int)] = [
            (.none, [false], 1, 0), (.empty, [true, false], 1, 0), (.error, [true, false], 1, 0),
            (.empty, [true, true], 0, 1), (.error, [true, true], 0, 1),
            (.cancelled, [true], 0, 0), (.stale, [true], 0, 0)
        ]
        for scenario in cases {
            var checks = 0, guidance = 0, failures = 0, reads = 0
            func compete() {
                app.triggerCapture()
                app.startScreenCaptureOverlay(mode: .normalCapture, fromMenu: true)
                var completed = false
                app.triggerPinOrRestore { completed = true }
                XCTAssertTrue(completed)
                app.startPinAnnotation(pin: pin)
                app.startStandaloneAnnotateSession(image: fixture.snapshotImage, scale: 1, screen: fixture.screen)
                XCTAssertNil(app.activeCaptureSession)
                XCTAssertTrue(pin.window.isVisible)
            }
            app.hasRecordingPermission = {
                guard checks < scenario.allowed.count else { XCTFail("Unexpected permission recheck"); return false }
                defer { checks += 1 }
                return scenario.allowed[checks]
            }
            app.showRecordingGuidance = { guidance += 1; compete() }
            app.reportCaptureFailure = { failures += 1; compete() }
            app.captureDisplays = {
                reads += 1
                compete()
                switch scenario.reply {
                case .none: XCTFail("Attempted capture without permission"); return []
                case .empty: return []
                case .error: throw CocoaError(.fileReadUnknown)
                case .cancelled: throw CancellationError()
                case .stale:
                    app.snapshotTask?.cancel()
                    return [try fixture.snapshot()]
                }
            }
            app.triggerCapture()
            let task = try XCTUnwrap(app.snapshotTask)
            await task.value
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            XCTAssertFalse(app.isCapturingSnapshots)
            XCTAssertEqual(reads, scenario.reply == .none ? 0 : 1)
            XCTAssertEqual(checks, scenario.allowed.count)
            XCTAssertEqual(guidance, scenario.guidance)
            XCTAssertEqual(failures, scenario.failures)
            XCTAssertNil(app.activeCaptureSession)
        }
    }

    func testGlobalHotkeysReceivedInsideSaveCannotReplayAfterSuccess() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let app = fixture.controller
        let image = fixture.snapshotImage
        app.startStandaloneAnnotateSession(image: image, scale: 1, screen: fixture.screen)
        let session = try XCTUnwrap(app.activeCaptureSession)
        let dispatch = try XCTUnwrap(app.hotkeyManager.onTrigger)
        var late: [GlobalHotkeyManager.Action] = []
        app.hotkeyManager.onTrigger = { action in
            if app.activeCaptureSession == nil { late.append(action) }
            else { dispatch(action) }
        }
        let destination = app.configURL.deletingLastPathComponent().appendingPathComponent("saved.png")
        app.saves.chooseDestination = { _ in
            do {
                try deliverCarbonHotkey(.screenshot)
                try deliverCarbonHotkey(.pin)
            } catch { XCTFail(String(describing: error)) }
            return .init(url: destination,
                         format: .png, smartPngCompression: false, quality: .balanced)
        }
        session.finishWithSave(image: image, scale: 1, forceDialog: true)
        waitForSave(app)
        XCTAssertNil(app.activeCaptureSession)
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertTrue(late.isEmpty)
        XCTAssertFalse(app.isCapturingSnapshots)
        app.hotkeyManager.onTrigger = dispatch
    }

    func testSaveReentryCannotReplaceHiddenEditorOrCommitAStaleDestination() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let app = fixture.controller
        let writer = app.saves.writeOriginal
        for boundary in ["choose and accept", "choose and cancel", "failed write alert", "already written"] {
            let image = try fixture.image(width: 210, height: 160)
            XCTAssertTrue(app.pinManager.createPin(cgImage: image, backingScale: 1, preferredScreenOriginAppKit: nil, config: app.config))
            let pin = try XCTUnwrap(app.pinManager.windows.first)
            app.startPinAnnotation(pin: pin)
            let old = try XCTUnwrap(app.activeCaptureSession)
            let oldEnd = try XCTUnwrap(old.onSessionEnded)
            var replacement: CaptureSessionCoordinator?
            let configBefore = try Data(contentsOf: app.configURL)
            let dest = app.configURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + "/saved.png")
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            var writes = 0, alerts = 0, didSave = 0
            old.didSave = { _ in didSave += 1 }
            func compete() {
                app.triggerCapture()
                app.startScreenCaptureOverlay(mode: .directWindowCapture, fromMenu: true)
                app.startPinAnnotation(pin: pin)
                app.startStandaloneAnnotateSession(image: image, scale: 1, screen: fixture.screen)
                old.refocus()
                old.finishWithSave(image: image, scale: 1)
                var completed = false
                app.triggerPinOrRestore { completed = true }
                XCTAssertTrue(completed)
                XCTAssertTrue(app.activeCaptureSession === old)
                XCTAssertFalse(old.hasVisibleWindows)
                XCTAssertFalse(app.isCapturingSnapshots)
            }
            func closeAndReplace() {
                app.pinManager.closeAll()
                XCTAssertNil(app.activeCaptureSession)
                app.startStandaloneAnnotateSession(image: image, scale: 1, screen: fixture.screen)
                replacement = app.activeCaptureSession
            }
            app.saves.chooseDestination = { _ in
                compete()
                if boundary.hasPrefix("choose") { closeAndReplace() }
                return boundary == "choose and cancel" ? nil : .init(url: dest, format: .png, smartPngCompression: false, quality: .balanced)
            }
            app.saves.writeOriginal = { request, compressed, complete in
                writes += 1
                if boundary == "failed write alert" { complete(.failure(CocoaError(.fileWriteUnknown))); return }
                writer(request, compressed) { result in
                    closeAndReplace()
                    complete(result)
                }
            }
            app.saves.reportFailure = { _, _ in alerts += 1; compete(); closeAndReplace() }
            old.finishWithSave(image: image, scale: 1, forceDialog: true)
            waitForSave(app)
            oldEnd()
            XCTAssertNotNil(replacement)
            XCTAssertTrue(app.activeCaptureSession === replacement)
            XCTAssertTrue(replacement?.hasVisibleWindows == true)
            XCTAssertEqual(writes, boundary.hasPrefix("choose") ? 0 : 1)
            XCTAssertEqual(alerts, boundary == "failed write alert" ? 1 : 0)
            XCTAssertEqual(didSave, 0)
            XCTAssertEqual(FileManager.default.fileExists(atPath: dest.path), boundary == "already written")
            XCTAssertEqual(try Data(contentsOf: app.configURL), configBefore)
            replacement?.cancelSession()
        }
        app.saves.chooseDestination = nil
        app.saves.writeOriginal = writer
        app.saves.reportFailure = OutputService.showSaveFailure
    }

    func testQuickSaveCancellationKeepsSessionAndDoesNotReviveColorTimer() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        fixture.controller.updateConfig { $0.askBeforeSave = false }
        let (session, overlay) = try fixture.start(snapshot: fixture.colorSnapshot())
        let clock = FeedbackTestClock()
        session.scheduleColorCopyConfirmation = clock.schedule
        try overlay.key(kVK_ANSI_C, characters: "c")
        var exits = 0
        session.onSessionEnded = { exits += 1 }
        session.onSaveImage = { _, _, dialog, _ in
            XCTAssertFalse(dialog)
            XCTAssertFalse(overlay.window.isVisible)
            clock.advance(to: 1, deliveringCancelled: true)
            return .cancelled
        }
        session.finishWithSave(image: fixture.snapshotImage, scale: 1)
        XCTAssertTrue(overlay.window.isVisible)
        XCTAssertEqual(exits, 0)
    }

    func testCancelledSaveRestoresTheCanvasWithoutThePendingColorCopy() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, overlay) = try fixture.start(snapshot: fixture.colorSnapshot())
        let clock = FeedbackTestClock()
        session.scheduleColorCopyConfirmation = clock.schedule
        var exits = 0
        session.onSessionEnded = { exits += 1 }
        let normalKeycap = try overlay.canvasPixels()
        try overlay.key(kVK_ANSI_C, characters: "c")
        try assertOnlyKeycapChanged(from: normalKeycap, in: overlay)

        var saveRequests = 0
        session.onSaveImage = { _, _, forceDialog, _ in
            saveRequests += 1
            XCTAssertTrue(forceDialog)
            XCTAssertFalse(overlay.window.isVisible)
            XCTAssertTrue(clock.pendingDeadlines.isEmpty)
            clock.advance(to: 1, deliveringCancelled: true)
            return .cancelled
        }
        session.finishWithSave(image: fixture.snapshotImage, scale: 1, forceDialog: true)

        XCTAssertEqual(saveRequests, 1)
        XCTAssertEqual(exits, 0)
        XCTAssertTrue(session.hasVisibleWindows)
        XCTAssertTrue(try overlay.canvasPixels() == normalKeycap)
    }

    func testSaveCancellationRestoresOnlyTheCurrentCanvasAfterDialog() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        fixture.controller.updateConfig { $0.askBeforeSave = true }
        let selection = CGRect(x: 95, y: 105, width: 320, height: 150)
        let (session, overlay) = try fixture.start()
        try overlay.select(selection)
        let saveButton = try overlay.button(ToolbarSlot.save.key).center
        let center = selection.center
        var saveAttempts = 0
        session.onSaveImage = { [weak session] _, _, forceDialog, _ in
            saveAttempts += 1
            XCTAssertTrue(forceDialog)
            XCTAssertEqual(session?.hasVisibleWindows, false)
            overlay.placePointer(at: center)
            NSCursor.iBeam.set()
            let checkpoint = fixture.probe.writes.count
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            session?.refocus()
            XCTAssertEqual(fixture.probe.writes.count, checkpoint)
            return .cancelled
        }
        try fixture.probe.withoutAutomaticPointerCallbacks {
            try overlay.click(at: saveButton)
            XCTAssertEqual(saveAttempts, 1)
            XCTAssertTrue(overlay.window.isVisible)
            XCTAssertTrue(overlay.window.isKeyWindow)
            XCTAssertEqual(NSCursor.current, .openHand)
        }
    }

    func testSaveCancellationDoesNotRestoreHoverFromBeforeTheWindowsWereHidden() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, left, right) = try makeTwoOverlays(
            fixture, rightCandidates: [pickerCandidate(id: 1), pickerCandidate(id: 2)]
        )
        try left.select(CGRect(x: 25, y: 65, width: 280, height: 190))
        let selection = try XCTUnwrap(left.canvas.selection)
        let clearRight = try right.canvasPixels()
        try right.move(to: NSPoint(x: 120, y: 120))
        XCTAssertEqual(right.canvas.windowLayerLabel, "1/2 ")
        XCTAssertFalse(try right.canvasPixels() == clearRight)

        session.onSaveImage = { [weak session] _, _, _, _ in
            XCTAssertEqual(session?.hasVisibleWindows, false)
            fixture.probe.appActive = false
            fixture.probe.location = NSPoint(x: fixture.frame.maxX + 20, y: fixture.frame.midY)
            return .cancelled
        }
        // A window removed from the screen need not receive an AppKit exit or a subsequent move.
        try fixture.probe.withoutAutomaticPointerCallbacks {
            try left.key(kVK_ANSI_S, flags: .command)
        }
        XCTAssertTrue(left.window.isVisible && right.window.isVisible)
        XCTAssertEqual(left.canvas.selection, selection)
        XCTAssertEqual(right.canvas.windowLayerLabel, "")
        XCTAssertTrue(try right.canvasPixels() == clearRight)
    }

    func testToolbarCursorUsesTheLayoutAfterChangingTools() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        let selection = CGRect(x: 90, y: fixture.frame.height - 235, width: 340, height: 177)
        try overlay.select(selection)
        let original = try overlay.button("tool.rect").center
        XCTAssertGreaterThan(original.y, selection.maxY)
        try overlay.click(at: original)
        XCTAssertEqual(NSCursor.current, .crosshair, "The old button moved away on mouseUp")
        let new = try overlay.button("tool.rect").center
        XCTAssertLessThan(new.y, selection.minY)
    }

    func testFinishCancelAndLongshotLeaveTheCursorToAppKit() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let selection = CGRect(x: 85, y: 95, width: 240, height: 140)
        for mode: CaptureSessionCoordinator.SessionMode in [.normalCapture, .directLongshotCapture, .directOCRCapture] {
            let (session, overlay) = try fixture.start(mode)
            var exits = 0
            var handoffs = 0
            session.onSessionEnded = { exits += 1 }
            session.onStartLongshot = { [weak session] _, rect, crop, _, forceAutoScroll in
                XCTAssertTrue(forceAutoScroll)
                XCTAssertEqual(rect.cgRect, selection)
                XCTAssertEqual(crop.width, Int(selection.width))
                XCTAssertEqual(session?.hasVisibleWindows, false)
                handoffs += 1
            }
            session.onStartOCR = { [weak session] image, _ in
                XCTAssertEqual(image.width, Int(selection.width))
                XCTAssertEqual(session?.hasVisibleWindows, false)
                handoffs += 1
            }

            try overlay.down(at: selection.origin)
            try overlay.drag(to: selection.center)
            try overlay.rightDown(at: selection.center)
            try overlay.up(at: selection.center)
            XCTAssertTrue(session.hasVisibleWindows)
            XCTAssertEqual(handoffs, 0)

            try overlay.down(at: selection.origin)
            let end = NSPoint(x: selection.maxX, y: selection.maxY)
            try overlay.drag(to: end)
            NSCursor.iBeam.set()
            var checkpoint = fixture.probe.writes.count
            try overlay.up(at: end)
            if !session.isDirectLongshotCapture && !session.isDirectOCRCapture {
                let revision = fixture.board.changeCount
                checkpoint = fixture.probe.writes.count
                try overlay.key(kVK_Return, characters: "\r")
                waitForClipboard(fixture.controller)
                XCTAssertGreaterThan(fixture.board.changeCount, revision)
            } else {
                XCTAssertEqual(handoffs, 1)
            }
            XCTAssertEqual(fixture.probe.writes.count, checkpoint)
            XCTAssertEqual(exits, 1)
            XCTAssertFalse(session.hasVisibleWindows)
        }

        let (session, overlay) = try fixture.start()
        NSCursor.iBeam.set()
        let checkpoint = fixture.probe.writes.count
        try overlay.key(kVK_Escape, characters: "\u{1b}")
        XCTAssertFalse(session.hasVisibleWindows)
        XCTAssertEqual(fixture.probe.writes.count, checkpoint)
    }

    func testLateCallbacksAndIsolatedCaptureCannotWriteIntoAReplacementSession() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let point = NSPoint(x: 150, y: 120)
        let (old, oldOverlay) = try fixture.start(.directWindowCapture, at: point, candidates: [pickerCandidate()])
        var exits = 0
        old.onSessionEnded = { exits += 1 }
        let requested = expectation(description: "Isolated capture started")
        var response: CheckedContinuation<CGImage?, Never>?
        old.hasWindowCapturePermission = { true }
        old.captureIsolatedWindow = { _, scale in
            let image: CGImage? = await withCheckedContinuation {
                response = $0
                requested.fulfill()
            }
            return image.map { CapturedWindowImage(image: $0, scale: scale) }
        }
        try oldOverlay.click(at: point)
        await fulfillment(of: [requested], timeout: 3)
        defer { response?.resume(returning: nil) }

        let readTask = try XCTUnwrap(old.windowTask)
        old.cancelSession()
        let (current, _) = try fixture.start(at: point)
        XCTAssertEqual(NSCursor.current, .crosshair)
        let checkpoint = fixture.probe.writes.count
        try oldOverlay.cursorUpdate(at: point)
        try oldOverlay.move(to: point)
        try oldOverlay.up(at: point)
        try oldOverlay.key(kVK_Escape, characters: "\u{1b}")
        XCTAssertEqual(exits, 1)
        XCTAssertEqual(fixture.probe.writes.count, checkpoint)

        let pending = try XCTUnwrap(response)
        response = nil
        pending.resume(returning: fixture.snapshotImage)
        await readTask.value
        XCTAssertFalse(oldOverlay.canvas.isCapturingIsolatedWindow)
        XCTAssertFalse(old.hasVisibleWindows)
        XCTAssertTrue(current.hasVisibleWindows)
        XCTAssertEqual(NSCursor.current, .crosshair)
        XCTAssertFalse(fixture.probe.writes.dropFirst(checkpoint).contains(.pointingHand))
    }

    func testStatusMenuEndsTrackingBeforeCaptureStarts() async throws {
        let app = NSApplication.shared
        try XCTSkipUnless(!NSScreen.screens.isEmpty, "Requires a GUI session")
        let previousPolicy = app.activationPolicy()
        let wasActive = app.isActive
        let previousCursor = NSCursor.current
        let previousLanguage = L10n.current
        let previousTheme = ToastHUD.getTheme
        let pasteboard = NSPasteboard.withUniqueName()
        let config = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("config.json")
        let controller = AirSnipAppController(configURL: config, pinPasteboard: pasteboard)
        let screen = try XCTUnwrap(NSScreen.main)
        let frame = CGRect(x: 50, y: 50, width: 200, height: 100)
        let pixels = PixelBufferRGBA(width: 200, height: 100, rgba: Array(repeating: 255, count: 80000))
        let image = try XCTUnwrap(pixels.makeCGImage())
        controller.hasRecordingPermission = { true }
        let popup = NSPanel(contentRect: CGRect(x: screen.visibleFrame.minX + 40, y: screen.visibleFrame.minY + 40,
                                               width: 25, height: 25),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        popup.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)))
        popup.orderFrontRegardless()
        popup.display()
        var entryTime: TimeInterval?
        var modeAtEntry: RunLoop.Mode?
        var excluded: Set<Int> = []
        controller.captureDisplays = { [gate = controller.captureMenuGate] in
            entryTime = ProcessInfo.processInfo.systemUptime
            modeAtEntry = RunLoop.main.currentMode
            excluded = gate.excludedWindows
            return [CapturedScreenSnapshot(screen: screen, frameInGlobalAppKit: frame,
                frameTopDown: ASRect(x: 0, y: 0, width: 200, height: 100), cgImage: image,
                backingScale: 1, windowsLocalTopDown: [])]
        }
        defer {
            popup.close()
            controller.settingsController = nil
            pasteboard.releaseGlobally()
            try? FileManager.default.removeItem(at: config.deletingLastPathComponent())
            L10n.current = previousLanguage
            ToastHUD.getTheme = previousTheme
            if !wasActive && app.isActive { app.deactivate() }
            app.setActivationPolicy(previousPolicy)
            previousCursor.set()
        }

        XCTAssertTrue(app.setActivationPolicy(.accessory))
        let menu = NSMenu(title: "Capture cursor test")
        controller.menuNeedsUpdate(menu)
        let capture = try XCTUnwrap(menu.items.first { $0.action.map(NSStringFromSelector) == "menuCapture" })
        XCTAssertTrue(capture.target === controller)
        // Only expose the production Capture Area item; never offer Quit or settings.
        menu.removeAllItems()
        menu.addItem(capture)
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(statusItem) }
        let button = try XCTUnwrap(statusItem.button)
        button.title = "+"
        statusItem.menu = menu

        let captureReached = expectation(description: "Production screenshot action reached its first window")
        var selectedMenu: StatusMenuProbe?
        for _ in 0..<3 {
            let attempt = StatusMenuProbe(app: app, menu: menu, onCapture: { captureReached.fulfill() })
            attempt.observe()
            NSCursor.iBeam.set()
            attempt.log("before status button click")
            button.performClick(nil)
            attempt.log("status button returned")
            // AppKit can dismiss the status menu without forwarding the synthetic selection.
            // Retry only an unselected menu; any delivered action must satisfy the checks below.
            if attempt.stages != ["didBeginTracking", "didEndTracking"] {
                selectedMenu = attempt
                break
            }
            attempt.cleanup()
        }
        let probe = try XCTUnwrap(selectedMenu, "AppKit did not select the capture item")
        defer { probe.cleanup() }

        // Let the actual menu action install the controlled snapshot.
        await fulfillment(of: [captureReached], timeout: 4)
        XCTAssertEqual(probe.stages, ["didBeginTracking", "didEndTracking", "willSendAction", "didSendAction"])
        let actionTime = try XCTUnwrap(probe.actionTime)
        let latency = try XCTUnwrap(entryTime) - actionTime
        XCTAssertGreaterThanOrEqual(latency, 0, "Capture must start after the menu action returns")
        XCTAssertNotEqual(modeAtEntry, .eventTracking)
        XCTAssertLessThan(latency, 0.05, "Capture should start on the next default-mode turn, without a fixed sleep")
        XCTAssertTrue(excluded.contains(popup.windowNumber), "An owned popup still on screen must be excluded")
        print(String(format: "[Capture menu] action-return to capture-entry: %.3f ms", latency * 1000))
    }

    func testCaptureMenuGateDoesNotStartWhileAMenuIsStillTracking() async throws {
        let gate = CaptureMenuGate()
        let notifications = NotificationCenter.default
        let menu = NSMenu()
        notifications.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        let ready = expectation(description: "Capture can start after menu tracking")
        var entered = false
        let request = Task { @MainActor in
            await gate.prepareCapture(fromMenu: true)
            entered = true
            ready.fulfill()
        }
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertFalse(entered)
        notifications.post(name: NSMenu.didEndTrackingNotification, object: menu)
        await fulfillment(of: [ready], timeout: 2)
        await request.value
    }

    private func assertOnlyKeycapChanged(from before: PixelBufferRGBA, in overlay: CursorOverlay) throws {
        let after = try overlay.canvasPixels()
        let cap = keycapPixels(in: after, of: overlay)
        let outside = [
            PixelRect(x: 0, y: 0, width: after.width, height: cap.y),
            PixelRect(x: 0, y: cap.maxY, width: after.width, height: after.height - cap.maxY),
            PixelRect(x: 0, y: cap.y, width: cap.x, height: cap.height),
            PixelRect(x: cap.maxX, y: cap.y, width: after.width - cap.maxX, height: cap.height)
        ]
        for rect in outside {
            XCTAssertTrue(before.cropped(to: rect) == after.cropped(to: rect), "Only the C keycap may change")
        }
        XCTAssertFalse(try keycapContainsCheckmark(in: before, of: overlay))
        XCTAssertTrue(try keycapContainsCheckmark(in: after, of: overlay))
    }

    private func keycapPixels(in buffer: PixelBufferRGBA, of overlay: CursorOverlay) -> PixelRect {
        // Keycap at the fixture's (115, 105) cursor, including 1 pt for the antialiased edge.
        let cap = CGRect(x: 242.5, y: 258, width: 20, height: 16)
        let scale = CGFloat(buffer.width) / overlay.canvas.bounds.width
        let rect = cap.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        return PixelRect(x: Int(rect.minX), y: Int(rect.minY), width: Int(rect.width), height: Int(rect.height))
    }

    private func keycapContainsCheckmark(in buffer: PixelBufferRGBA, of overlay: CursorOverlay) throws -> Bool {
        let cap = try XCTUnwrap(buffer.cropped(to: keycapPixels(in: buffer, of: overlay)))
        return stride(from: 0, to: cap.rgba.count, by: 4).contains { offset in
            let red = Int(cap.rgba[offset])
            let green = Int(cap.rgba[offset + 1])
            return green > 210 && green - red > 35 && cap.rgba[offset + 2] > 160
        }
    }

    private func pickerCandidate(id: UInt32 = 1) -> WindowSnapCandidate {
        WindowSnapCandidate(windowID: id, rect: ASRect(x: 65, y: 65, width: 245, height: 165), isMaximizedLike: false)
    }

    func testOtherDisplayOnlyTakesOrdinarySelectionAfterValidDrag() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, left, right) = try makeTwoOverlays(fixture)
        let initial = CGRect(x: 30, y: 80, width: 290, height: 220)
        try left.select(initial)
        let old = left.canvas.selection
        let point = CGPoint(x: 125, y: 110)
        session.hasWindowCapturePermission = { XCTFail("A click cannot request a window"); return false }
        for end in [point, CGPoint(x: point.x + 20, y: point.y + 1)] {
            try right.down(at: point)
            XCTAssertTrue(left.window.isKeyWindow)
            try right.drag(to: end)
            try right.up(at: end)
            XCTAssertEqual(left.canvas.selection, old)
            XCTAssertNil(right.canvas.selection)
        }
        try right.select(initial)
        XCTAssertNil(left.canvas.selection)
        XCTAssertNotNil(right.canvas.selection)
        XCTAssertTrue(right.window.isKeyWindow)
    }

    func testForeignClickAndNewEntryCannotDisplaceInlineDraftOrStealKeyWindow() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, left, right) = try makeTwoOverlays(fixture, separateToastDisplays: true)
        try left.select(CGRect(x: 20, y: 60, width: 335, height: 280))
        try left.click(at: left.button("tool.text").center)
        try left.click(at: CGPoint(x: 105, y: 147))
        let editor = try XCTUnwrap(left.window.firstResponder as? NSTextView)
        editor.insertText("keep", replacementRange: editor.selectedRange())
        let point = CGPoint(x: 120, y: 150)
        right.placePointer(at: point)
        XCTAssertFalse(right.window.canBecomeKey)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
            right.window.sendEvent(try right.mouseEvent(type, at: point, count: 2))
        }
        XCTAssertFalse(right.window.isKeyWindow)
        XCTAssertTrue(left.window.firstResponder === editor)
        try right.click(at: point, count: 2)
        session.refocus()
        XCTAssertTrue(left.window.firstResponder === editor)
        XCTAssertEqual(editor.string, "keep")
        editor.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0), replacementRange: editor.selectedRange())
        let composing = editor.string
        try right.rightDown(at: point)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertTrue(left.window.firstResponder === editor)
        XCTAssertEqual(editor.string, composing)
        XCTAssertEqual(right.toastTitleOnDisplay, L10n.tr("已保留标注，按 Esc 可退出", "Annotations kept. Press Esc to exit"))
        XCTAssertNil(right.canvas.selection)
    }

    func testRightClickClearsAcrossScreensBeforeExiting() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, left, right) = try makeTwoOverlays(fixture)
        let rect = CGRect(x: 25, y: 70, width: 280, height: 190)
        try left.select(rect)
        try left.click(at: left.button("tool.rect").center)
        try right.rightDown(at: rect.center)
        XCTAssertTrue(session.hasVisibleWindows)
        XCTAssertNil(left.canvas.selection)
        XCTAssertNil(left.canvas.toolbarItemRect(id: "tool.text"))
        try right.select(rect)
        XCTAssertEqual(right.canvas.selection?.cgRect, rect)
        try right.rightDown(at: rect.center)
        try right.click(at: rect.center, count: 2)
        XCTAssertEqual(right.canvas.selection?.width, right.canvas.bounds.width)
        try right.rightDown(at: rect.center)
        XCTAssertNil(right.canvas.selection)
        XCTAssertTrue(session.hasVisibleWindows)
        try right.rightDown(at: rect.center)
        XCTAssertFalse(session.hasVisibleWindows)
    }

    func testClearOrWithdrawRestoresPickerWithoutMovingPointer() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let point = CGPoint(x: 130, y: 110), end = CGPoint(x: 208, y: 184)
        for mode in ["region", "space", "direct"] {
            let (session, overlay) = try fixture.start(mode == "direct" ? .directWindowCapture : .normalCapture,
                                                       at: point, candidates: [pickerCandidate()])
            if mode == "space" { try overlay.key(kVK_Space) }
            let cursor: NSCursor = mode == "region" ? .crosshair : .pointingHand
            for commit in [false, true] {
                try overlay.down(at: point)
                try overlay.drag(to: end)
                if commit { try overlay.up(at: end) }
                try overlay.rightDown(at: point)
                XCTAssertNil(overlay.canvas.selection)
                XCTAssertEqual(NSCursor.current, cursor)
                if !commit { try overlay.up(at: end) }
            }
            session.hasWindowCapturePermission = { true }
            session.captureIsolatedWindow = { _, _ in CapturedWindowImage(image: fixture.snapshotImage, scale: 1) }
            try overlay.click(at: point)
            await session.windowTask?.value
            XCTAssertNotNil(overlay.canvas.selection)
            try overlay.rightDown(at: point)
            XCTAssertNil(overlay.canvas.selection)
            XCTAssertEqual(NSCursor.current, cursor)
            try overlay.rightDown(at: point)
            XCTAssertFalse(session.hasVisibleWindows)
        }
    }

    func testOnlyThePaletteCanvasCanCloseItsPalette() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, left, right) = try makeTwoOverlays(fixture)
        defer { session.cancelSession() }
        try left.select(CGRect(x: 20, y: 60, width: 320, height: 165))
        try left.click(at: left.button("tool.rect").center)
        try left.click(at: left.button("swatch.1").center, count: 2)
        let point = CGPoint(x: 135, y: 110)
        try right.rightDown(at: point)
        XCTAssertNotNil(left.canvas.selection)
        try left.rightDown(at: point)
        XCTAssertNotNil(left.canvas.selection, "The first local click only closes the palette")
        try right.rightDown(at: point)
        XCTAssertNil(left.canvas.selection)
        XCTAssertTrue(session.hasVisibleWindows)
    }

    func testRightClickDisarmsToolbarWithoutCommittingInlineText() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, overlay) = try fixture.start()
        try overlay.select(CGRect(x: 30, y: 60, width: 540, height: 220))
        try overlay.click(at: overlay.button("tool.text").center)
        try overlay.click(at: CGPoint(x: 160, y: 125))
        let editor = try XCTUnwrap(overlay.window.firstResponder as? NSTextView)
        editor.insertText("keep editing", replacementRange: editor.selectedRange())
        let before = fixture.board.changeCount
        session.onSaveImage = { _, _, _, _ in XCTFail("Disarmed save fired"); return .cancelled }
        for id in ["file.copy", "file.save", "file.cancel"] {
            let button = try overlay.button(id).center
            let priorToast = visibleToastWindow
            try overlay.down(at: button)
            try overlay.rightDown(at: button)
            try overlay.up(at: button)
            XCTAssertTrue(session.hasVisibleWindows)
            XCTAssertTrue(overlay.window.firstResponder === editor)
            XCTAssertEqual(editor.string, "keep editing")
            XCTAssertTrue(visibleToastWindow === priorToast)
            XCTAssertEqual(fixture.board.changeCount, before)
        }
        let button = try overlay.button("file.cancel").center
        try overlay.down(at: button)
        try overlay.drag(to: .zero)
        try overlay.up(at: .zero)
        XCTAssertFalse(overlay.window.firstResponder === editor)
        XCTAssertTrue(session.hasVisibleWindows)
    }

    func testWithdrawOutsideRedoOnlyFramePreservesHistory() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, left, right) = try makeTwoOverlays(fixture, separateToastDisplays: true)
        defer { session.cancelSession() }
        try left.select(CGRect(x: 20, y: 50, width: 250, height: 180))
        let old = left.canvas.selection
        try left.click(at: left.button("tool.number").center)
        try left.click(at: CGPoint(x: 130, y: 120))
        try left.key(kVK_ANSI_Z, flags: .command)
        let point = CGPoint(x: 65, y: 400)
        try left.down(at: point)
        try left.drag(to: CGPoint(x: 210, y: 480))
        try right.rightDown(at: point)
        try left.up(at: point)
        XCTAssertNil(right.toastTitleOnDisplay)
        XCTAssertEqual(left.canvas.selection, old)
        try left.key(kVK_ANSI_Z, flags: [.shift, .command])
        try right.rightDown(at: point)
        XCTAssertEqual(right.toastTitleOnDisplay, L10n.tr("已保留标注，按 Esc 可退出", "Annotations kept. Press Esc to exit"))
    }

    func testUnfinishedReselectionRestoresOldFrameAndIgnoresStaleRelease() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        for existing in [false, true] {
            for foreign in [false, true] {
                let (session, left, right) = try makeTwoOverlays(fixture)
                if existing { try left.select(CGRect(x: 20, y: 60, width: 255, height: 160)) }
                let old = left.canvas.selection
                let drawing = foreign ? right : left
                let attempt = CGPoint(x: 82, y: 380), end = CGPoint(x: 260, y: 480)
                for path in [[], [end], [end, attempt]] {
                    try drawing.down(at: attempt)
                    for point in path { try drawing.drag(to: point) }
                    try right.rightDown(at: end)
                    try drawing.drag(to: end)
                    try drawing.up(at: end)
                    XCTAssertTrue(session.hasVisibleWindows)
                    XCTAssertEqual(left.canvas.selection, old)
                    XCTAssertNil(right.canvas.selection)
                }
                session.cancelSession()
            }
        }
    }

    func testRedoOnlyDraftSurvivesMenuHotkeysAndForeignColorUntilConfirmedDiscard() async throws {
        let fixture = try CursorFixture { $0.confirmCancel = true }
        defer { fixture.cleanup() }
        let app = fixture.controller
        let a = fixture.frame
        let b = fixture.frame.offsetBy(dx: fixture.frame.width, dy: 0)
        installToastDisplays(left: a, right: b, screen: fixture.screen)
        app.hasRecordingPermission = { true }
        app.captureDisplays = { try [fixture.snapshot(in: a, displayID: 41), fixture.snapshot(in: b, displayID: 42)] }
        app.triggerCapture()
        await app.snapshotTask?.value
        let session = try XCTUnwrap(app.activeCaptureSession)
        defer { session.cancelSession() }
        session.pointerLocation = { fixture.probe.location }
        let left = try fixture.overlay(in: session, frame: a), right = try fixture.overlay(in: session, frame: b)
        try left.select(CGRect(x: 20, y: 60, width: 335, height: 280))
        try left.click(at: left.button("tool.rect").center)
        try left.stroke(from: CGPoint(x: 80, y: 100), to: CGPoint(x: 180, y: 195))
        try left.key(kVK_ANSI_Z, flags: .command)
        let clock = FeedbackTestClock()
        session.scheduleColorCopyConfirmation = clock.schedule
        right.placePointer(at: CGPoint(x: 120, y: 150))
        for menu in [true, false] {
            for mode: CaptureSessionCoordinator.SessionMode in [.normalCapture, .directWindowCapture, .directLongshotCapture, .directOCRCapture] {
                app.startScreenCaptureOverlay(mode: mode, fromMenu: menu)
                XCTAssertTrue(app.activeCaptureSession === session)
                XCTAssertTrue(left.window.isKeyWindow)
            }
        }
        try left.key(kVK_ANSI_C, characters: "c")
        XCTAssertEqual(fixture.board.string(forType: .string), "#FFFFFF")
        let write = session.writeColorToClipboard
        session.writeColorToClipboard = { _ in false }
        try left.key(kVK_ANSI_C, characters: "c")
        XCTAssertTrue(clock.pendingDeadlines.isEmpty, "A failure clears the old success feedback")
        session.writeColorToClipboard = write
        try left.key(kVK_ANSI_C, characters: "c")
        clock.advance(to: 0.5)
        try left.key(kVK_ANSI_C, characters: "C", flags: .shift)
        XCTAssertTrue(session.hasVisibleWindows)
        session.writeColorToClipboard = { _ in false }
        try left.key(kVK_ANSI_C, characters: "c")
        XCTAssertTrue(session.hasVisibleWindows)
        try right.rightDown(at: CGPoint(x: 120, y: 150))
        XCTAssertTrue(session.hasVisibleWindows)
        XCTAssertEqual(right.toastTitleOnDisplay, L10n.tr("已保留编辑历史，按 Esc 可退出", "Edit history kept. Press Esc to exit"))
        try left.key(kVK_Escape)
        XCTAssertNotNil(left.toastTitleOnDisplay)
        try left.key(kVK_ANSI_Z, flags: [.shift, .command])
        XCTAssertNil(visibleToastWindow, "Editing ends the confirmation along with the exit permission")
        try right.rightDown(at: CGPoint(x: 120, y: 150))
        XCTAssertTrue(session.hasVisibleWindows, "Redo invalidates the previous discard confirmation")
        try right.rightDown(at: CGPoint(x: 120, y: 150))
        XCTAssertTrue(session.hasVisibleWindows)
        XCTAssertEqual(right.toastTitleOnDisplay, L10n.tr("已保留标注，按 Esc 可退出", "Annotations kept. Press Esc to exit"))
        try left.key(kVK_Escape)
        let confirmation = L10n.tr("再按一次 Esc 退出", "Press Esc again to discard annotations")
        XCTAssertEqual(left.toastTitleOnDisplay, confirmation)
        try right.rightDown(at: CGPoint(x: 120, y: 150))
        XCTAssertNil(right.toastTitleOnDisplay)
        XCTAssertEqual(left.toastTitleOnDisplay, confirmation)
        try left.key(kVK_Escape)
        XCTAssertNil(app.activeCaptureSession)
    }

    func testTypingInNumberFieldInvalidatesForeignDiscardConfirmation() throws {
        let fixture = try CursorFixture { $0.confirmCancel = true }
        defer { fixture.cleanup() }
        let (session, left, right) = try makeTwoOverlays(fixture, separateToastDisplays: true)
        try left.select(CGRect(x: 20, y: 60, width: 335, height: 280))
        try left.click(at: left.button("tool.number").center)
        let point = CGPoint(x: 118, y: 150)
        try left.click(at: point)
        try left.click(at: point, count: 2)
        let field = try XCTUnwrap(left.canvas.subviews.compactMap { $0 as? NSTextField }.first)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        try right.rightDown(at: point)
        XCTAssertTrue(left.window.firstResponder === editor)
        XCTAssertEqual(editor.string, "1")
        try right.key(kVK_Escape)
        XCTAssertEqual(right.toastTitleOnDisplay, L10n.tr("再按一次 Esc 退出", "Press Esc again to discard annotations"))
        XCTAssertNil(left.toastTitleOnDisplay)
        editor.insertText("71", replacementRange: editor.selectedRange())
        try right.rightDown(at: point)
        XCTAssertTrue(session.hasVisibleWindows, "A right-click must not confirm discarding the new value")
        XCTAssertEqual(right.toastTitleOnDisplay, L10n.tr("已保留标注，按 Esc 可退出", "Annotations kept. Press Esc to exit"))
        XCTAssertNil(left.toastTitleOnDisplay)
        try right.rightDown(at: point)
        XCTAssertTrue(session.hasVisibleWindows)
        XCTAssertTrue(left.window.firstResponder === editor)
        XCTAssertEqual(editor.string, "71")
        editor.insertText("2", replacementRange: editor.selectedRange())
        XCTAssertEqual(editor.string, "712")
        editor.keyDown(with: try left.keyEvent(kVK_Escape, characters: "\u{1b}"))
        XCTAssertFalse(left.window.firstResponder === editor)
        try left.key(kVK_Escape)
        XCTAssertTrue(session.hasVisibleWindows, "Typing invalidated the previous exit request")
        try left.key(kVK_Escape)
        XCTAssertFalse(session.hasVisibleWindows)
    }

    func testFirstCapturePrioritizesInitiatorAndRetainsPhysicalSlotsAfterShortWindow() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let app = fixture.controller
        app.hasRecordingPermission = { true }
        let clock = FeedbackTestClock()
        let pipeline = app.firstCapture
        pipeline.schedule = clock.schedule
        pipeline.now = { clock.now }
        let displays = (1...3).map { id in
            CaptureDisplay(id: UInt32(id), screen: fixture.screen,
                           frame: fixture.frame.offsetBy(dx: CGFloat(id) * fixture.frame.width, dy: 0), scale: 1)
        }
        pipeline.displays = { displays }
        pipeline.pointer = { displays[2].frame.center }
        var held: [CheckedContinuation<CapturedScreenSnapshot?, Never>] = []
        defer { for call in held { call.resume(returning: nil) } }
        var starts: [UInt32] = []
        let hung = expectation(description: "Both bad screens entered the real API")
        hung.expectedFulfillmentCount = 2
        pipeline.enumerate = { _ in
            Dictionary(uniqueKeysWithValues: displays.map { d -> (UInt32, FirstCapture.FrameRead) in
                (d.id, {
                    starts.append(d.id)
                    if d.id == 3 {
                        return CapturedScreenSnapshot(screen: d.screen, frameInGlobalAppKit: d.frame,
                            frameTopDown: .init(x: 0, y: 0, width: d.frame.width, height: d.frame.height),
                            cgImage: fixture.snapshotImage, backingScale: 1, windowsLocalTopDown: [], displayID: d.id)
                    }
                    return await withCheckedContinuation { held.append($0); hung.fulfill() }
                })
            })
        }
        var messages: [AirSnipAppController.CaptureNotice] = []
        app.reportCaptureNotice = { messages.append($0) }
        app.triggerCapture()
        let first = try XCTUnwrap(app.snapshotTask)
        await fulfillment(of: [hung], timeout: 3)
        XCTAssertEqual(starts.first, 3)
        clock.advance(to: 0.1)
        await first.value
        let session = try XCTUnwrap(app.activeCaptureSession)
        defer { session.cancelSession() }
        XCTAssertEqual(session.screenControllers.count, 1)
        XCTAssertEqual(messages, [.partial])
        session.cancelSession()
        await Task.yield()
        app.triggerCapture()
        await app.snapshotTask?.value
        XCTAssertEqual(messages, [.partial, .failure(.busy)])
        XCTAssertEqual(starts.count, 3)
    }

    func testUnplugMovesSameEditableCanvasAndPreservesSourceCoordinatesAndRedo() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let session = fixture.makeSession(.normalCapture)
        let a = CaptureDisplay(id: 101, screen: fixture.screen, frame: fixture.frame, scale: 1)
        let b = CaptureDisplay(id: 102, screen: fixture.screen,
            frame: fixture.frame.offsetBy(dx: 110, dy: 0).insetBy(dx: 60, dy: 70), scale: 2)
        var live = [a, b]
        session.liveDisplays = { live }
        let snapshot = CapturedScreenSnapshot(screen: a.screen, frameInGlobalAppKit: a.frame,
            frameTopDown: .init(x: 0, y: 0, width: a.frame.width, height: a.frame.height),
            cgImage: fixture.snapshotImage, backingScale: 1, windowsLocalTopDown: [], displayID: a.id)
        session.startWithSnapshots([snapshot])
        let overlay = try fixture.overlay(in: session)
        try overlay.select(CGRect(x: 40, y: 70, width: 400, height: 280))
        try overlay.click(at: overlay.button("tool.rect").center)
        try overlay.stroke(from: CGPoint(x: 90, y: 100), to: CGPoint(x: 220, y: 210))
        try overlay.key(kVK_ANSI_Z, flags: .command)
        try overlay.click(at: overlay.button("tool.text").center)
        try overlay.click(at: CGPoint(x: 145, y: 175))
        let editor = try XCTUnwrap(overlay.window.firstResponder as? NSTextView)
        editor.insertText("still editable", replacementRange: editor.selectedRange())
        live = []
        session.reconcileDisplays()
        XCTAssertFalse(session.hasVisibleWindows)
        live = [b]
        session.reconcileDisplays()
        XCTAssertTrue(session.hasVisibleWindows)
        XCTAssertEqual(overlay.window.frame, b.frame)
        XCTAssertTrue(overlay.window.firstResponder === editor)
        XCTAssertEqual(editor.string, "still editable")
        XCTAssertEqual(overlay.canvas.selection?.width, 400)
        live.append(a)
        session.reconcileDisplays()
        XCTAssertEqual(overlay.window.frame, b.frame, "Reconnection must not take the draft back")
        try overlay.key(kVK_Escape)
        try overlay.key(kVK_ANSI_Z, flags: [.command, .shift])
        try overlay.rightDown(at: CGPoint(x: 90, y: 100))
        XCTAssertEqual(toastTextFields(in: visibleToastWindow?.contentView).first?.stringValue,
                       L10n.tr("已保留标注，按 Esc 可退出", "Annotations kept. Press Esc to exit"))
        let bake = session.bakeAnnotations
        var restoredObjects = 0
        session.bakeAnnotations = { image, objects, origin, scale in
            restoredObjects = objects.count
            return bake(image, objects, origin, scale)
        }
        var copies = 0
        session.onCompleteCopy = { image, scale in
            XCTAssertEqual(image.width, 400); XCTAssertEqual(scale, 1); copies += 1
        }
        try overlay.key(kVK_Return)
        XCTAssertEqual(copies, 1)
        XCTAssertEqual(restoredObjects, 1)
    }

    func testTimeoutAndMenuCancellationDoNotReturnEnumerationSlotUntilSystemReply() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let app = fixture.controller
        let clock = FeedbackTestClock()
        app.hasRecordingPermission = { true }
        let pipeline = app.firstCapture
        pipeline.schedule = clock.schedule
        pipeline.now = { clock.now }
        var notices: [AirSnipAppController.CaptureNotice] = []
        app.reportCaptureNotice = { notices.append($0) }
        for cancel in [false, true] {
            let entered = expectation(description: "enumeration began")
            var held: CheckedContinuation<[UInt32: FirstCapture.FrameRead], Never>?
            pipeline.enumerate = { _ in await withCheckedContinuation { held = $0; entered.fulfill() } }
            app.triggerCapture()
            let attempt = try XCTUnwrap(app.snapshotTask)
            await fulfillment(of: [entered], timeout: 3)
            if cancel {
                let menu = NSMenu()
                app.menuNeedsUpdate(menu)
                let action = try XCTUnwrap(menu.items.first { $0.action == #selector(app.cancelSnapshotAttempt) })
                XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(action.action), to: action.target, from: action))
            } else { clock.advance(to: 5) }
            await attempt.value
            XCTAssertFalse(app.isCapturingSnapshots)
            XCTAssertEqual(notices, cancel ? [] : [.failure(.timeout)])
            app.triggerCapture()
            await app.snapshotTask?.value
            XCTAssertEqual(notices.last, .failure(.busy))
            held?.resume(returning: [:])
            held = nil
            await Task.yield()
            notices.removeAll()
        }
    }

    func testSystemWindowMetadataReadDoesNotBlockCancellationOrReleasePhysicalSlotEarly() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let app = fixture.controller
        app.hasRecordingPermission = { true }
        let entered = expectation(description: "metadata lookup started off the UI thread")
        let returned = expectation(description: "physical lookup returned")
        let gate = DispatchSemaphore(value: 0)
        var notices: [AirSnipAppController.CaptureNotice] = []
        app.reportCaptureNotice = { notices.append($0) }
        app.firstCapture.enumerate = { displays in
            defer { returned.fulfill() }
            return try await ScreenCaptureService.displayReaders(for: displays, windowList: {
                XCTAssertFalse(Thread.isMainThread)
                entered.fulfill()
                XCTAssertEqual(gate.wait(timeout: .now() + 3), .success)
                return []
            }, shareableContent: { throw CancellationError() })
        }
        app.triggerCapture()
        await fulfillment(of: [entered], timeout: 3)
        app.cancelSnapshotAttempt()
        app.triggerCapture()
        await app.snapshotTask?.value
        XCTAssertEqual(notices, [.failure(.busy)])
        gate.signal()
        await fulfillment(of: [returned], timeout: 3)
    }

    func testDisplayReadersRunsWindowListAndShareableContentConcurrently() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let display = CaptureDisplay(id: 77, screen: fixture.screen, frame: fixture.frame, scale: 2)
        let shareableEntered = DispatchSemaphore(value: 0)
        final class OverlapState: @unchecked Sendable {
            let lock = NSLock()
            var windowObservedShareable = false
        }
        let state = OverlapState()
        do {
            _ = try await ScreenCaptureService.displayReaders(
                for: [display],
                windowList: {
                    if shareableEntered.wait(timeout: .now() + .milliseconds(400)) == .success {
                        state.lock.withLock { state.windowObservedShareable = true }
                    }
                    return []
                },
                shareableContent: {
                    shareableEntered.signal()
                    throw CancellationError()
                }
            )
        } catch is CancellationError {
            // Expected synthetic termination after proving overlap.
        }
        XCTAssertTrue(state.lock.withLock { state.windowObservedShareable },
                      "shareableContent must start while windowList is still running")
    }

    func testOverlayBackdropPrebuildsOffMainThreadMatchesScalarAndCancelsOnRelease() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let w = 640, h = 400
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let o = (y * w + x) * 4
                rgba[o] = UInt8((x * 3 + y) & 0xFF)
                rgba[o + 1] = UInt8((y * 5) & 0xFF)
                rgba[o + 2] = UInt8(((x ^ y) * 7) & 0xFF)
            }
        }
        let sourceImage = try XCTUnwrap(PixelBufferRGBA(width: w, height: h, rgba: rgba).makeCGImage())
        let snapshot = CapturedScreenSnapshot(
            screen: fixture.screen,
            frameInGlobalAppKit: CGRect(x: 0, y: 0, width: 320, height: 200),
            frameTopDown: ASRect(x: 0, y: 0, width: 320, height: 200),
            cgImage: sourceImage,
            backingScale: 2,
            windowsLocalTopDown: []
        )

        // Independent scalar oracle
        let dsW = max(64, w / 4), dsH = max(64, h / 4)
        var buf = [UInt8](repeating: 0, count: dsW * dsH * 4)
        let drewOracle = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base, width: dsW, height: dsH, bitsPerComponent: 8, bytesPerRow: dsW * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(sourceImage, in: CGRect(x: 0, y: 0, width: dsW, height: dsH))
            return true
        }
        XCTAssertTrue(drewOracle)
        let expected = try XCTUnwrap(BoxBlurEngine.blur(PixelBufferRGBA(width: dsW, height: dsH, rgba: buf), radius: 10).makeCGImage().flatMap(PixelBufferRGBA.init(cgImage:)))

        // 1. Immediate early first-frame backdrop() wait path (joins in-flight prebuild without duplicate blur).
        let sessionEarly = fixture.controller.makeSessionCoordinator(mode: .normalCapture)
        sessionEarly.startWithSnapshots([snapshot])
        defer { sessionEarly.cancelSession() }
        let earlyCanvas = try XCTUnwrap(sessionEarly.screenControllers.first?.canvasView)
        let earlyActual = try XCTUnwrap(earlyCanvas.backdrop().flatMap(PixelBufferRGBA.init(cgImage:)))
        XCTAssertEqual(earlyActual, expected)
        XCTAssertTrue(earlyCanvas.hasPreparedBackdrop)
        sessionEarly.cancelSession()

        // 2. Async prebuild completes off main thread and matches scalar BoxBlurEngine.blur (0/255 diff).
        let session = fixture.controller.makeSessionCoordinator(mode: .normalCapture)
        session.startWithSnapshots([snapshot])
        defer { session.cancelSession() }
        let canvas = try XCTUnwrap(session.screenControllers.first?.canvasView)
        let deadline = ContinuousClock.now + .seconds(3)
        while !canvas.hasPreparedBackdrop, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(canvas.hasPreparedBackdrop, "Backdrop should prebuild asynchronously upon snapshot arrival")
        let actual = try XCTUnwrap(canvas.backdrop().flatMap(PixelBufferRGBA.init(cgImage:)))
        XCTAssertEqual(actual, expected)

        // 3. Immediate cancel/release before prebuild finishes must prevent stale writeback.
        let session2 = fixture.controller.makeSessionCoordinator(mode: .normalCapture)
        session2.startWithSnapshots([snapshot])
        let canvas2 = try XCTUnwrap(session2.screenControllers.first?.canvasView)
        session2.cancelSession()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(canvas2.hasPreparedBackdrop, "Released canvas must not receive stale prebuilt backdrop")
        XCTAssertNil(canvas2.backdrop())
    }

    func testCaptureValidatesDisplayIdentityAndGeometryAtSealingNotOnlyOnArrival() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let pipeline = FirstCapture()
        let clock = FeedbackTestClock()
        pipeline.schedule = clock.schedule
        pipeline.now = { clock.now }
        let a = CaptureDisplay(id: 51, screen: fixture.screen, frame: fixture.frame, scale: 1)
        let b = CaptureDisplay(id: 52, screen: fixture.screen, frame: fixture.frame.offsetBy(dx: fixture.frame.width, dy: 0), scale: 1)
        var live = [a, b]
        pipeline.displays = { live }
        enum Delivery { case valid, wrongID, scaleChangedAfterReceipt, overdueWithFirstDisplayGone }
        for delivery in [Delivery.valid, .wrongID, .scaleChangedAfterReceipt, .overdueWithFirstDisplayGone] {
            live = [a, b]
            var elapsed: TimeInterval = 0
            pipeline.now = { clock.now + elapsed }
            let collected = (delivery == .scaleChangedAfterReceipt || delivery == .overdueWithFirstDisplayGone) ? expectation(description: "Valid B opened collection") : nil
            pipeline.schedule = { delay, callback in
                if delay == 0.1, elapsed == 0 { collected?.fulfill() }
                return clock.schedule(delay, callback)
            }
            let started = expectation(description: "Both displays requested")
            started.expectedFulfillmentCount = 2
            var waiting: [UInt32: CheckedContinuation<CapturedScreenSnapshot?, Never>] = [:]
            pipeline.enumerate = { displays in
                Dictionary(uniqueKeysWithValues: displays.map { screen -> (UInt32, FirstCapture.FrameRead) in
                    (screen.id, { await withCheckedContinuation { waiting[screen.id] = $0; started.fulfill() } })
                })
            }
            let capture = Task { try await pipeline.capture([a, b], pointer: a.frame.center) }
            await fulfillment(of: [started], timeout: 3)
            func frame(_ display: CaptureDisplay, id: UInt32) -> CapturedScreenSnapshot {
                CapturedScreenSnapshot(screen: display.screen, frameInGlobalAppKit: display.frame,
                    frameTopDown: .init(x: 0, y: 0, width: display.frame.width, height: display.frame.height),
                    cgImage: fixture.snapshotImage, backingScale: display.scale, windowsLocalTopDown: [], displayID: id)
            }
            waiting[b.id]?.resume(returning: frame(b, id: delivery == .wrongID ? a.id : b.id))
            if let collected {
                await fulfillment(of: [collected], timeout: 3)
                live = [a, CaptureDisplay(id: b.id, screen: b.screen, frame: b.frame, scale: 2)]
                if delivery == .overdueWithFirstDisplayGone {
                    elapsed = 0.15 // Result dequeued ahead of an overdue collection timer.
                    live = [a]
                }
            }
            waiting[a.id]?.resume(returning: frame(a, id: a.id))
            let outcome = try await capture.value
            XCTAssertEqual(outcome.snapshots.compactMap(\.displayID), delivery == .valid ? [a.id, b.id] : [a.id])
            XCTAssertEqual(outcome.hasMissingDisplays, delivery != .valid)
            XCTAssertTrue(clock.pendingDeadlines.isEmpty, "No timer wait after the last physical reply")
        }
    }

    func testChangedVisibleAreaReprojectsFrozenCanvasWithoutMovingSourcePoints() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let session = fixture.makeSession(.normalCapture)
        let frame = fixture.frame
        var screen = CaptureDisplay(id: 55, screen: fixture.screen, frame: frame, scale: 1)
        session.liveDisplays = { [screen] }
        let snapshot = CapturedScreenSnapshot(screen: screen.screen, frameInGlobalAppKit: frame,
            frameTopDown: .init(x: 0, y: 0, width: frame.width, height: frame.height), cgImage: fixture.snapshotImage,
            backingScale: 1, windowsLocalTopDown: [], displayID: screen.id)
        session.startWithSnapshots([snapshot])
        let overlay = try fixture.overlay(in: session)
        try overlay.select(CGRect(x: 45, y: 70, width: 285, height: 265))
        let stored = overlay.canvas.selection
        let visible = frame.insetBy(dx: 45, dy: 70)
        screen = CaptureDisplay(id: screen.id, screen: screen.screen, frame: frame, scale: 1, visibleFrame: visible)
        session.reconcileDisplays()
        XCTAssertEqual(overlay.canvas.selection, stored)
        XCTAssertEqual(overlay.canvas.bounds.size, frame.size)
        let projected = overlay.window.convertToScreen(overlay.canvas.convert(overlay.canvas.bounds, to: nil))
        XCTAssertTrue(visible.insetBy(dx: -0.01, dy: -0.01).contains(projected))
    }

    func testMigratedFrozenCanvasCanClearAndReselect() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let session = fixture.makeSession(.normalCapture)
        var live = CaptureDisplay(id: 101, screen: fixture.screen, frame: fixture.frame, scale: 1)
        session.liveDisplays = { [live] }
        let snapshot = CapturedScreenSnapshot(screen: live.screen, frameInGlobalAppKit: live.frame,
            frameTopDown: .init(x: 0, y: 0, width: live.frame.width, height: live.frame.height),
            cgImage: fixture.snapshotImage, backingScale: 1, windowsLocalTopDown: [], displayID: live.id)
        session.startWithSnapshots([snapshot])
        let overlay = try fixture.overlay(in: session)
        let rect = CGRect(x: 75, y: 80, width: 250, height: 160)
        try overlay.select(rect)
        let makePixels = session.makePixelSource
        var recaptured: CGImage?
        session.makePixelSource = { image in
            recaptured = image
            return makePixels(image)
        }
        try overlay.key(kVK_F1, flags: .shift)
        session.makePixelSource = makePixels
        let frozen = try XCTUnwrap(recaptured)
        try overlay.select(rect)
        live = CaptureDisplay(id: 102, screen: fixture.screen, frame: fixture.frame.insetBy(dx: 35, dy: 40), scale: 2)
        session.reconcileDisplays()
        XCTAssertEqual(overlay.window.frame, live.frame)
        try overlay.rightDown(at: rect.center)
        XCTAssertNil(overlay.canvas.selection)
        XCTAssertNil(overlay.canvas.toolbarItemRect(id: "tool.text"))
        try overlay.select(rect)
        XCTAssertEqual(try XCTUnwrap(overlay.canvas.selection).width, rect.width, accuracy: 0.000001)
        try overlay.rightDown(at: rect.center)
        try overlay.click(at: rect.center, count: 2)
        var copied: CGImage?
        session.onCompleteCopy = { image, _ in copied = image }
        try overlay.key(kVK_Return)
        let output = try XCTUnwrap(copied)
        XCTAssertTrue(PixelBufferRGBA(cgImage: output) == PixelBufferRGBA(cgImage: frozen),
                      "Clearing interactive chrome must not erase pixels already frozen by Shift-F1")
    }

    func testDraftToastsUseTheOperatingDisplayAndOnlyReplayTheLatestNotice() throws {
        let fixture = try CursorFixture { $0.confirmCancel = true; $0.showCompletionToast = false }
        defer { fixture.cleanup() }
        let (session, left, right) = try makeTwoOverlays(fixture, separateToastDisplays: true)
        let clock = FeedbackTestClock()
        clock.installForToastDismissal(in: self)
        session.discardClock = { clock.now }
        let point = CGPoint(x: 120, y: 110)
        try left.select(CGRect(x: 25, y: 60, width: 260, height: 190))
        try left.click(at: left.button("tool.number").center)
        try left.click(at: point)
        try right.rightDown(at: point)
        let retained = try XCTUnwrap(visibleToastWindow)
        XCTAssertEqual(toastTextFields(in: retained.contentView).first?.stringValue,
                       L10n.tr("已保留标注，按 Esc 可退出", "Annotations kept. Press Esc to exit"))
        XCTAssertEqual(retained.frame.midX, right.window.frame.midX, accuracy: 1)
        XCTAssertEqual(clock.pendingDeadlines, [1.8])
        XCTAssertTrue(left.window.isKeyWindow)
        XCTAssertTrue(retained.ignoresMouseEvents)

        clock.advance(to: 0.2)
        try right.key(kVK_Escape)
        let confirmation = try XCTUnwrap(visibleToastWindow)
        XCTAssertEqual(toastTextFields(in: confirmation.contentView).first?.stringValue,
                       L10n.tr("再按一次 Esc 退出", "Press Esc again to discard annotations"))
        XCTAssertFalse(retained.isVisible)
        XCTAssertEqual(confirmation.frame.midX, right.window.frame.midX, accuracy: 1)
        XCTAssertTrue(left.window.isKeyWindow)
        XCTAssertFalse(confirmation.canBecomeKey)
        let copied = ToastHUD.show("Copied", kind: .success)
        let saved = ToastHUD.show("Saved", kind: .success)
        defer { ToastHUD.dismiss(saved) }
        clock.advance(to: 1.9, deliveringCancelled: true)
        try left.rightDown(at: point)
        XCTAssertTrue(visibleToastWindow === confirmation)
        XCTAssertEqual(clock.pendingDeadlines, [2])
        clock.advance(to: 2)
        XCTAssertFalse(confirmation.isVisible)
        ToastHUD.dismiss(copied)
        XCTAssertEqual(toastTextFields(in: visibleToastWindow?.contentView).first?.stringValue, "Saved")
        XCTAssertEqual(clock.pendingDeadlines, [3])
        try left.key(kVK_Escape)
        XCTAssertTrue(session.hasVisibleWindows, "The expired confirmation cannot authorize an exit")
        XCTAssertEqual(try XCTUnwrap(visibleToastWindow).frame.midX, left.window.frame.midX, accuracy: 1)
        try left.key(kVK_Escape)
        XCTAssertFalse(session.hasVisibleWindows)
        XCTAssertNil(visibleToastWindow)
    }

    func testRightClickDoesNotExtendExitDeadlineOrDependOnConfirmationPreference() throws {
        for confirm in [true, false] {
            let fixture = try CursorFixture { $0.confirmCancel = confirm }
            defer { fixture.cleanup() }
            let (session, left, right) = try makeTwoOverlays(fixture, separateToastDisplays: true)
            var now = 0.0
            session.discardClock = { now }
            let point = CGPoint(x: 120, y: 110)
            try left.select(CGRect(x: 25, y: 60, width: 260, height: 190))
            try left.click(at: left.button("tool.number").center)
            try left.click(at: point)
            try right.rightDown(at: point)
            XCTAssertEqual(right.toastTitleOnDisplay, L10n.tr("已保留标注，按 Esc 可退出", "Annotations kept. Press Esc to exit"))
            try left.key(kVK_ANSI_Z, flags: .command)
            try right.rightDown(at: point)
            XCTAssertEqual(right.toastTitleOnDisplay, L10n.tr("已保留编辑历史，按 Esc 可退出", "Edit history kept. Press Esc to exit"))
            try left.key(kVK_Escape)
            if confirm {
                now = 1.7
                try right.rightDown(at: point)
                XCTAssertNil(right.toastTitleOnDisplay)
                now = 1.9
                try left.key(kVK_Escape)
                XCTAssertTrue(session.hasVisibleWindows)
                try left.key(kVK_Escape)
            }
            XCTAssertFalse(session.hasVisibleWindows)
            XCTAssertNil(visibleToastWindow, "Neither direct exit nor confirmed exit may leave a protection notice behind")
        }
    }

    func testReconnectedDisplayDoesNotReviveHoverWhenThePointerIsElsewhere() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let session = fixture.makeSession(.directWindowCapture)
        let display = CaptureDisplay(id: 55, screen: fixture.screen, frame: fixture.frame, scale: 1)
        var live = [display]
        session.liveDisplays = { live }
        let snapshot = CapturedScreenSnapshot(screen: display.screen, frameInGlobalAppKit: display.frame,
            frameTopDown: .init(x: 0, y: 0, width: display.frame.width, height: display.frame.height),
            cgImage: fixture.snapshotImage, backingScale: display.scale,
            windowsLocalTopDown: [pickerCandidate(id: 1), pickerCandidate(id: 2)], displayID: display.id)
        fixture.probe.withoutAutomaticPointerCallbacks { session.startWithSnapshots([snapshot]) }
        let overlay = try fixture.overlay(in: session)
        try overlay.move(to: NSPoint(x: 18, y: 110))
        let clear = try overlay.canvasPixels()
        try overlay.move(to: NSPoint(x: 120, y: 110))
        XCTAssertEqual(overlay.canvas.windowLayerLabel, "1/2 ")
        XCTAssertFalse(try overlay.canvasPixels() == clear)

        fixture.probe.appActive = false
        fixture.probe.location = NSPoint(x: fixture.frame.maxX + 20, y: fixture.frame.midY)
        var scans = 0
        session.didScanWindows = { scans += 1 }
        fixture.probe.withoutAutomaticPointerCallbacks {
            live = []
            session.reconcileDisplays()
            XCTAssertFalse(overlay.window.isVisible)
            live = [display]
            session.reconcileDisplays()
        }
        XCTAssertTrue(overlay.window.isVisible)
        XCTAssertEqual(overlay.canvas.windowLayerLabel, "")
        XCTAssertTrue(try overlay.canvasPixels() == clear)
        XCTAssertEqual(scans, 0, "Invalidating the old canvas does not resolve its old pointer location")
    }

    func testTopologyChangeDuringSaveRemainsHiddenUntilCancellationOrFailure() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        for result in [OutputService.SaveResult.cancelled, .failed, .saved(.init(url: URL(fileURLWithPath: "/unused"), updatePreferences: nil))] {
            let session = fixture.makeSession(.normalCapture)
            let a = CaptureDisplay(id: 201, screen: fixture.screen, frame: fixture.frame, scale: 1)
            let b = CaptureDisplay(id: 202, screen: fixture.screen, frame: fixture.frame.insetBy(dx: 50, dy: 30), scale: 2)
            var live = [a]
            session.liveDisplays = { live }
            let snapshot = CapturedScreenSnapshot(screen: a.screen, frameInGlobalAppKit: a.frame,
                frameTopDown: .init(x: 0, y: 0, width: a.frame.width, height: a.frame.height),
                cgImage: fixture.snapshotImage, backingScale: 1, windowsLocalTopDown: [], displayID: a.id)
            session.startWithSnapshots([snapshot])
            let overlay = try fixture.overlay(in: session)
            try overlay.select(CGRect(x: 45, y: 65, width: 300, height: 240))
            session.onSaveImage = { _, _, _, _ in
                try? overlay.rightDown(at: CGPoint(x: 90, y: 100))
                XCTAssertEqual(overlay.canvas.selection?.width, 300)
                live = [b]
                NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
                XCTAssertFalse(session.hasVisibleWindows)
                XCTAssertFalse(overlay.window.isKeyWindow)
                return result
            }
            try overlay.key(kVK_ANSI_S, flags: .command)
            if case .saved = result { XCTAssertFalse(session.hasVisibleWindows) }
            else {
                XCTAssertTrue(overlay.window.isVisible)
                XCTAssertEqual(overlay.window.frame, b.frame)
                XCTAssertEqual(overlay.canvas.selection?.width, 300)
            }
            session.cancelSession()
        }
    }

    private func installToastDisplays(left: CGRect, right: CGRect, screen: NSScreen) {
        let resolve = ToastHUD.resolveDisplay
        ToastHUD.resolveDisplay = { id in
            switch id {
            case 41: return (screen, left)
            case 42: return (screen, right)
            default: return resolve(id)
            }
        }
        addTeardownBlock { await MainActor.run { ToastHUD.resolveDisplay = resolve } }
    }

    private func makeTwoOverlays(
        _ fixture: CursorFixture,
        mode: CaptureSessionCoordinator.SessionMode = .directWindowCapture,
        leftCandidates: [WindowSnapCandidate] = [],
        rightCandidates: [WindowSnapCandidate]? = nil,
        separateToastDisplays: Bool = false
    ) throws -> (CaptureSessionCoordinator, CursorOverlay, CursorOverlay) {
        let frame = fixture.frame
        let half = floor(frame.width / 2)
        let left = CGRect(x: frame.minX, y: frame.minY, width: half, height: frame.height)
        let right = CGRect(x: left.maxX, y: frame.minY, width: frame.width - half, height: frame.height)
        let session = fixture.makeSession(mode)
        if separateToastDisplays { installToastDisplays(left: left, right: right, screen: fixture.screen) }
        let snapshots = try [fixture.snapshot(in: left, candidates: leftCandidates, displayID: separateToastDisplays ? 41 : nil),
                             fixture.snapshot(in: right, candidates: rightCandidates ?? [pickerCandidate()], displayID: separateToastDisplays ? 42 : nil)]
        fixture.probe.location = left.screenPoint(NSPoint(x: 90, y: 110))
        fixture.probe.withoutAutomaticPointerCallbacks { session.startWithSnapshots(snapshots) }
        return (session, try fixture.overlay(in: session, frame: left), try fixture.overlay(in: session, frame: right))
    }

    private func checkLockedStart(
        _ session: CaptureSessionCoordinator,
        seed: NSCursor,
        fixture: CursorFixture,
        start: () -> Void,
        inspect: (CursorOverlay) throws -> Void = { _ in }
    ) throws {
        defer { session.cancelSession() }
        try fixture.probe.withoutAutomaticPointerCallbacks {
            seed.set()
            start()
            let overlay = try fixture.overlay(in: session)
            XCTAssertTrue(overlay.window.isVisible)
            XCTAssertTrue(overlay.window.isKeyWindow)
            XCTAssertTrue(NSApp.isActive)
            XCTAssertTrue(session.allPanelsZeroAnimationAndExactFrame)
            XCTAssertEqual(NSCursor.current, .crosshair)
            let center = overlay.localPoint(fixture.probe.location)
            try overlay.down(at: center)
            XCTAssertEqual(NSCursor.current, .crosshair, "Blank space in a locked image should not start moving it")
            try overlay.up(at: center)
            try inspect(overlay)
            let fixed = overlay.canvas.selection
            try overlay.rightDown(at: center)
            XCTAssertFalse(session.hasVisibleWindows, "An empty fixed-image editor keeps its normal exit action")
            XCTAssertEqual(overlay.canvas.selection, fixed)
        }
    }

    private func assertResizeCursor(_ cursor: NSCursor, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(cursor.image.size, CGSize(width: 20, height: 20), file: file, line: line)
        XCTAssertEqual(cursor.hotSpot, NSPoint(x: 10, y: 10), file: file, line: line)
        XCTAssertNotEqual(cursor, .crosshair, file: file, line: line)
    }

    private func assertDrag(
        _ cursor: NSCursor,
        on overlay: CursorOverlay,
        from start: NSPoint,
        through end: NSPoint,
        cursorUpdateAt: NSPoint? = nil,
        flags: NSEvent.ModifierFlags = [],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        NSCursor.iBeam.set()
        try overlay.down(at: start, flags: flags)
        XCTAssertEqual(NSCursor.current, cursor, "mouseDown", file: file, line: line)
        NSCursor.arrow.set()
        try overlay.drag(to: end)
        XCTAssertEqual(NSCursor.current, cursor, "mouseDragged", file: file, line: line)
        try overlay.cursorUpdate(at: cursorUpdateAt ?? end)
        XCTAssertEqual(NSCursor.current, cursor, "cursorUpdate", file: file, line: line)
        try overlay.flagsChanged(.command)
        XCTAssertEqual(NSCursor.current, cursor, "flagsChanged", file: file, line: line)
        try overlay.key(kVK_Space)
        XCTAssertEqual(NSCursor.current, cursor, "Space down", file: file, line: line)
        try overlay.key(kVK_Space, type: .keyUp)
        XCTAssertEqual(NSCursor.current, cursor, "Space up", file: file, line: line)
    }

    private func assertNativeEditorOwnsCursor(
        _ overlay: CursorOverlay, at point: NSPoint, session: CaptureSessionCoordinator, editor: NSTextView,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let content = try XCTUnwrap(overlay.window.contentView)
        let hit = try XCTUnwrap(content.hitTest(overlay.canvas.convert(point, to: content.superview)))
        XCTAssertTrue(hit === editor || hit.isDescendant(of: editor), "AppKit routes this point to the native editor",
                      file: file, line: line)
        // A seeded I-beam alone could hide an erroneous canvas I-beam write.
        // Check that AppKit callbacks don't invoke any cursor-set path here.
        NSCursor.iBeam.set()
        let checkpoint = overlay.probe.writes.count
        try overlay.up(at: point)
        try overlay.cursorUpdate(at: point)
        try overlay.flagsChanged(.command)
        session.refocus()
        XCTAssertFalse(overlay.probe.writes.dropFirst(checkpoint).contains(.crosshair), file: file, line: line)
        XCTAssertFalse(overlay.probe.writes.dropFirst(checkpoint).contains(.iBeam), file: file, line: line)
        XCTAssertEqual(NSCursor.current, .iBeam, file: file, line: line)
        XCTAssertTrue(overlay.window.firstResponder === editor, file: file, line: line)
    }
}

private extension CGRect {
    var center: NSPoint { NSPoint(x: midX, y: midY) }

    func screenPoint(_ flippedPoint: NSPoint) -> NSPoint {
        NSPoint(x: minX + flippedPoint.x, y: maxY - flippedPoint.y)
    }
}

@MainActor
private extension PixelBufferRGBA {
    func pixel(at point: CGPoint, in overlay: CursorOverlay) -> RGBAColor {
        let bounds = overlay.canvas.bounds
        let x = (point.x - bounds.minX) * CGFloat(width) / bounds.width
        let y = (point.y - bounds.minY) * CGFloat(height) / bounds.height
        return pixel(x: Int(x), y: Int(y))
    }
}

@MainActor
private final class CursorFixture {
    let app: NSApplication
    let screen: NSScreen
    let frame: NSRect
    let controller: AirSnipAppController
    let board: NSPasteboard
    let probe: CursorSystemProbe
    let snapshotImage: CGImage
    private let buffer: PixelBufferRGBA
    private let directory: URL
    private let previousPolicy: NSApplication.ActivationPolicy
    private let wasActive: Bool
    private let previousCursor: NSCursor
    private let previousLanguage: AppLanguage
    private let previousTheme: () -> ThemeSetting
    private var sessions: [CaptureSessionCoordinator] = []

    init(configure: (inout AirSnipConfig) -> Void = { _ in }) throws {
        app = NSApplication.shared
        try XCTSkipUnless(!NSScreen.screens.isEmpty, "Requires a GUI session")
        screen = try XCTUnwrap(NSScreen.main)
        let visible = screen.visibleFrame
        let width = min(780, visible.width - 20)
        let height = min(620, visible.height - 20)
        try XCTSkipUnless(width >= 640 && height >= 540, "Requires a display large enough for the overlay fixtures")
        frame = CGRect(x: visible.minX + 10, y: visible.maxY - height - 10, width: floor(width), height: floor(height))
        previousPolicy = app.activationPolicy()
        wasActive = app.isActive
        previousCursor = NSCursor.current
        previousLanguage = L10n.current
        previousTheme = ToastHUD.getTheme
        buffer = PixelBufferRGBA(width: Int(frame.width), height: Int(frame.height),
                                 rgba: [UInt8](repeating: 255, count: Int(frame.width * frame.height) * 4))
        snapshotImage = try XCTUnwrap(buffer.makeCGImage())
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("capture-cursor-\(UUID().uuidString)", isDirectory: true)
        directory = dir
        var keepDirectory = false
        defer { if !keepDirectory { try? FileManager.default.removeItem(at: dir) } }

        let configURL = dir.appendingPathComponent("config.json")
        var config = AirSnipConfig()
        config.pinHistoryLimit = 0
        config.pinHistoryDirectory = dir.appendingPathComponent("pins").path
        config.lastSaveDirectory = dir.path
        config.showCompletionToast = false
        config.confirmCancel = false
        config.compressClipboardPng = false
        configure(&config)
        try config.save(to: configURL)

        let cursorProbe = CursorSystemProbe(location: frame.center)
        try cursorProbe.install()
        probe = cursorProbe
        board = NSPasteboard.withUniqueName()
        controller = AirSnipAppController(configURL: configURL, pinPasteboard: board)
        controller.saves.writeOriginal = isolatedPNGWriter(registry: controller.configURL.deletingLastPathComponent().appendingPathComponent("owners"))
        controller.saves.reportFailure = { _, error in XCTFail("Unexpected save error: \(error)") }
        XCTAssertTrue(app.setActivationPolicy(.accessory))
        keepDirectory = true
    }

    func cleanup() {
        for session in sessions.reversed() where session.hasVisibleWindows {
            session.cancelSession()
        }
        sessions.removeAll()
        controller.pinManager.closeAll()
        controller.settingsController = nil
        board.releaseGlobally()
        probe.restore()
        L10n.current = previousLanguage
        ToastHUD.getTheme = previousTheme
        if !wasActive && app.isActive { app.deactivate() }
        app.setActivationPolicy(previousPolicy)
        previousCursor.set()
        try? FileManager.default.removeItem(at: directory)
    }

    func makeSession(_ mode: CaptureSessionCoordinator.SessionMode) -> CaptureSessionCoordinator {
        let session = controller.makeSessionCoordinator(mode: mode)
        session.hasWindowServerCursorAuthority = { _, _ in true }
        sessions.append(session)
        return session
    }

    func snapshot(in bounds: CGRect? = nil, candidates: [WindowSnapCandidate] = [], displayID: CGDirectDisplayID? = nil) throws -> CapturedScreenSnapshot {
        let bounds = bounds ?? frame
        return CapturedScreenSnapshot(
            screen: screen, frameInGlobalAppKit: bounds,
            frameTopDown: ASRect(x: 0, y: 0, width: bounds.width, height: bounds.height),
            cgImage: snapshotImage, backingScale: 1,
            windowsLocalTopDown: candidates, displayID: displayID
        )
    }

    func colorSnapshot() throws -> CapturedScreenSnapshot {
        let width = Int(2 * frame.width)
        let height = Int(2 * frame.height)
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for (x, y, pixel) in [
            (230, 210, [58, 123, 255, 255]), // (115, 105) pt
            (261, 241, [225, 51, 109, 255]),  // (130.5, 120.5) pt
            (width - 1, height - 1, [11, 22, 33, 255])
        ] {
            let offset = (y * width + x) * 4
            rgba.replaceSubrange(offset..<(offset + 4), with: pixel.map(UInt8.init))
        }
        let buffer = PixelBufferRGBA(width: width, height: height, rgba: rgba)
        return CapturedScreenSnapshot(
            screen: screen, frameInGlobalAppKit: frame,
            frameTopDown: ASRect(x: 0, y: 0, width: frame.width, height: frame.height),
            cgImage: try XCTUnwrap(buffer.makeCGImage()), backingScale: 2, windowsLocalTopDown: []
        )
    }

    func start(
        _ mode: CaptureSessionCoordinator.SessionMode = .normalCapture,
        at point: NSPoint = NSPoint(x: 115, y: 105),
        candidates: [WindowSnapCandidate] = [],
        snapshot: CapturedScreenSnapshot? = nil
    ) throws -> (CaptureSessionCoordinator, CursorOverlay) {
        probe.location = frame.screenPoint(point)
        let session = makeSession(mode)
        let snapshot = try snapshot ?? self.snapshot(candidates: candidates)
        probe.withoutAutomaticPointerCallbacks { session.startWithSnapshots([snapshot]) }
        XCTAssertTrue(app.isActive)
        return (session, try overlay(in: session))
    }

    func overlay(in session: CaptureSessionCoordinator, frame: NSRect? = nil) throws -> CursorOverlay {
        let window = try XCTUnwrap(app.windows.first {
            session.activeWindowNumbers.contains($0.windowNumber) && (frame == nil || frame == $0.frame)
        })
        // Match the sRGB layer readback instead of inheriting the display profile for AppKit's reference bitmap.
        window.colorSpace = .sRGB
        return CursorOverlay(window: window, canvas: try XCTUnwrap(window.captureCanvas), probe: probe)
    }

    func image(width: Int, height: Int) throws -> CGImage {
        let pixels = PixelBufferRGBA(width: width, height: height, rgba: [UInt8](repeating: 255, count: width * height * 4))
        return try XCTUnwrap(pixels.makeCGImage())
    }
}

@MainActor
private struct CursorOverlay {
    let window: NSWindow
    let canvas: OverlayCanvasView
    let probe: CursorSystemProbe

    var toastTitleOnDisplay: String? {
        guard let toast = visibleToastWindow, abs(toast.frame.midX - window.frame.midX) <= 1 else { return nil }
        return toastTextFields(in: toast.contentView).first?.stringValue
    }

    func placePointer(at point: NSPoint) {
        probe.location = screenPoint(point)
    }

    func screenPoint(_ point: NSPoint) -> NSPoint {
        window.convertPoint(toScreen: canvas.convert(point, to: nil))
    }

    func localPoint(_ point: NSPoint) -> NSPoint {
        canvas.convert(window.convertPoint(fromScreen: point), from: nil)
    }

    // Deliver directly rather than relying on OS dispatch of an XCTest
    // synthetic click to a nonactivating panel.
    func down(at point: NSPoint, count: Int = 1, flags: NSEvent.ModifierFlags = []) throws {
        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, at: point, count: count, flags: flags))
    }

    func drag(to point: NSPoint, flags: NSEvent.ModifierFlags = []) throws {
        canvas.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: point, flags: flags))
    }

    func up(at point: NSPoint, count: Int = 1, flags: NSEvent.ModifierFlags = []) throws {
        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, at: point, count: count, flags: flags))
    }

    func move(to point: NSPoint) throws {
        canvas.mouseMoved(with: try mouseEvent(.mouseMoved, at: point))
    }

    func exit(at point: NSPoint, timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) throws {
        let event = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseExited, location: canvas.convert(point, to: nil), modifierFlags: [],
            timestamp: timestamp, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
            trackingNumber: 0, userData: nil
        ))
        canvas.mouseExited(with: event)
    }

    func rightDown(at point: NSPoint) throws {
        canvas.rightMouseDown(with: try mouseEvent(.rightMouseDown, at: point))
    }

    func click(at point: NSPoint, count: Int = 1) throws {
        try down(at: point, count: count)
        try up(at: point, count: count)
    }

    func stroke(from start: NSPoint, to end: NSPoint) throws {
        try down(at: start)
        try drag(to: end)
        try up(at: end)
    }

    func select(_ rect: NSRect) throws {
        try stroke(from: rect.origin, to: NSPoint(x: rect.maxX, y: rect.maxY))
    }

    func button(_ id: String) throws -> NSRect {
        try XCTUnwrap(canvas.toolbarItemRect(id: id), "Missing toolbar button \(id)")
    }

    func canvasPixels() throws -> PixelBufferRGBA {
        let rep = try renderCanvas()
        return try XCTUnwrap(PixelBufferRGBA(cgImage: XCTUnwrap(rep.cgImage)))
    }

    func liveCanvasPixels() throws -> PixelBufferRGBA {
        canvas.layoutSubtreeIfNeeded()
        canvas.displayPendingCanvasLayers()
        let host = try XCTUnwrap(canvas.layer)
        let scale = host.contentsScale
        let bounds = host.bounds
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: Int((bounds.width * scale).rounded()), height: Int((bounds.height * scale).rounded()),
            bitsPerComponent: 8, bytesPerRow: 0, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.translateBy(x: -bounds.minX * scale, y: bounds.maxY * scale)
        ctx.scaleBy(x: scale, y: -scale)
        host.render(in: ctx)
        return try XCTUnwrap(PixelBufferRGBA(cgImage: XCTUnwrap(ctx.makeImage())))
    }

    func renderCanvas() throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
        canvas.cacheDisplay(in: canvas.bounds, to: rep)
        return rep
    }

    func cursorUpdate(at point: NSPoint) throws {
        placePointer(at: point)
        let event = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .cursorUpdate, location: canvas.convert(point, to: nil), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
            trackingNumber: 0, userData: nil
        ))
        XCTAssertNil(event.trackingArea)
        canvas.cursorUpdate(with: event)
    }

    func flagsChanged(_ flags: NSEvent.ModifierFlags) throws {
        canvas.flagsChanged(with: try keyEvent(kVK_Command, type: .flagsChanged, flags: flags))
    }

    func key(
        _ code: Int, type: NSEvent.EventType = .keyDown, characters: String = "", flags: NSEvent.ModifierFlags = [],
        isARepeat: Bool = false
    ) throws {
        let event = try keyEvent(code, type: type, characters: characters, flags: flags, isARepeat: isARepeat)
        if type == .keyDown { canvas.keyDown(with: event) } else { canvas.keyUp(with: event) }
    }

    func keyEvent(
        _ code: Int, type: NSEvent.EventType = .keyDown, characters: String = "", flags: NSEvent.ModifierFlags = [],
        isARepeat: Bool = false
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: type, location: window.convertPoint(fromScreen: probe.location), modifierFlags: flags,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: isARepeat, keyCode: UInt16(code)
        ))
    }

    func mouseEvent(
        _ type: NSEvent.EventType, at point: NSPoint, count: Int = 1, flags: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        placePointer(at: point)
        return try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: canvas.convert(point, to: nil), modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: count, pressure: type == .leftMouseUp ? 0 : 1
        ))
    }
}

// Substitute only system inputs, not the canvas resolver. AppKit is free to
// deliver its normal callbacks except while testing synchronous lifecycle writes.
@MainActor
final class CursorSystemProbe {
    var location: NSPoint
    var appActive: Bool?
    var onSet: ((NSCursor) -> Void)?
    private(set) var writes: [NSCursor] = []
    private var restores: [() -> Void] = []
    private var ignoreAutomaticPointerCallbacks = false

    init(location: NSPoint) { self.location = location }

    func install() throws {
        let isActive = try XCTUnwrap(class_getInstanceMethod(NSApplication.self, NSSelectorFromString("isActive")))
        let setCursor = try XCTUnwrap(class_getInstanceMethod(NSCursor.self, #selector(NSCursor.set)))
        let callbacks = try [#selector(NSResponder.cursorUpdate(with:)), #selector(NSResponder.mouseMoved(with:)),
                             #selector(NSResponder.mouseExited(with:))].map {
            try XCTUnwrap(class_getInstanceMethod(OverlayCanvasView.self, $0))
        }

        try installPointerLocation()
        typealias ActivationGetter = @convention(c) (NSApplication, Selector) -> Bool
        let originalIsActive = unsafeBitCast(method_getImplementation(isActive), to: ActivationGetter.self)
        let activeSelector = method_getName(isActive)
        let active: @convention(block) (NSApplication) -> Bool = { [unowned self] app in
            self.appActive ?? originalIsActive(app, activeSelector)
        }
        replace(isActive, with: imp_implementationWithBlock(active))

        typealias CursorSetter = @convention(c) (NSCursor, Selector) -> Void
        let originalSet = unsafeBitCast(method_getImplementation(setCursor), to: CursorSetter.self)
        let set: @convention(block) (NSCursor) -> Void = { [weak self] cursor in
            originalSet(cursor, #selector(NSCursor.set))
            self?.writes.append(cursor)
            self?.onSet?(cursor)
        }
        replace(setCursor, with: imp_implementationWithBlock(set))

        for callback in callbacks {
            typealias Handler = @convention(c) (NSView, Selector, NSEvent) -> Void
            let original = unsafeBitCast(method_getImplementation(callback), to: Handler.self)
            let selector = method_getName(callback)
            let handler: @convention(block) (NSView, NSEvent) -> Void = { [weak self] view, event in
                if self?.ignoreAutomaticPointerCallbacks != true { original(view, selector, event) }
            }
            replace(callback, with: imp_implementationWithBlock(handler))
        }
    }

    func installPointerLocation() throws {
        let getter = try XCTUnwrap(class_getClassMethod(NSEvent.self, #selector(getter: NSEvent.mouseLocation)))
        let position: @convention(block) (AnyObject) -> NSPoint = { [unowned self] _ in self.location }
        replace(getter, with: imp_implementationWithBlock(position))
    }

    func withoutAutomaticPointerCallbacks<T>(_ body: () throws -> T) rethrows -> T {
        let previous = ignoreAutomaticPointerCallbacks
        ignoreAutomaticPointerCallbacks = true
        defer { ignoreAutomaticPointerCallbacks = previous }
        return try body()
    }

    func withoutSystemCursorEvents(_ body: () async -> Void) async {
        let previous = ignoreAutomaticPointerCallbacks
        ignoreAutomaticPointerCallbacks = true
        defer { ignoreAutomaticPointerCallbacks = previous }
        await body()
    }

    func restore() {
        for restore in restores.reversed() { restore() }
        restores.removeAll()
        onSet = nil
    }

    private func replace(_ method: Method, with replacement: IMP) {
        let original = method_setImplementation(method, replacement)
        restores.append {
            method_setImplementation(method, original)
            imp_removeBlock(replacement)
        }
    }
}

@MainActor
func deliverCarbonHotkey(_ action: GlobalHotkeyManager.Action) throws {
    var event: EventRef?
    XCTAssertEqual(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed),
                               0, EventAttributes(kEventAttributeNone), &event), noErr)
    let press = try XCTUnwrap(event)
    defer { ReleaseEvent(press) }
    var hotkey = EventHotKeyID(signature: 0x4153_4E50, id: action.rawValue)
    XCTAssertEqual(SetEventParameter(press, EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &hotkey), noErr)
    XCTAssertEqual(SendEventToEventTarget(press, GetApplicationEventTarget()), noErr)
}

@MainActor
private func cursorName(_ cursor: NSCursor) -> String {
    if cursor == .arrow { return "arrow" }
    if cursor == .iBeam { return "iBeam" }
    if cursor == .crosshair { return "crosshair" }
    if cursor == .pointingHand { return "pointingHand" }
    let size = cursor.image.size
    return "custom(\(Int(size.width))x\(Int(size.height)))"
}

@MainActor
private final class StatusMenuProbe {
    let app: NSApplication
    let menu: NSMenu
    private let existingWindows: Set<ObjectIdentifier>
    private let onCapture: () -> Void
    private let started = ProcessInfo.processInfo.systemUptime
    private var observers: [NSObjectProtocol] = []
    private var navigationTimer: Timer?
    private var trackingTimeout: Timer?
    private var capturePoll: Timer?
    private weak var permissionWindow: NSWindow?
    private(set) var stages: [String] = []
    private(set) var actionTime: TimeInterval?
    private(set) var captureTime: TimeInterval?

    init(app: NSApplication, menu: NSMenu, onCapture: @escaping () -> Void) {
        self.app = app
        self.menu = menu
        self.onCapture = onCapture
        existingWindows = Set(app.windows.map(ObjectIdentifier.init))
    }

    func observe() {
        let notifications: [(Notification.Name, String)] = [
            (NSMenu.didBeginTrackingNotification, "didBeginTracking"),
            (NSMenu.didEndTrackingNotification, "didEndTracking"),
            (NSMenu.willSendActionNotification, "willSendAction"),
            (NSMenu.didSendActionNotification, "didSendAction")
        ]
        observers = notifications.map { name, label in
            NotificationCenter.default.addObserver(forName: name, object: menu, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.recordMenu(label) }
            }
        }
        let poll = Timer(timeInterval: 0.01, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.observeCaptureWindow() }
        }
        capturePoll = poll
        RunLoop.main.add(poll, forMode: .default)
        RunLoop.main.add(poll, forMode: .modalPanel)
    }

    func log(_ label: String) {
        let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1000
        print("[CaptureCursor C] +\(Int(elapsed)) ms \(label): cursor=\(cursorName(NSCursor.current))")
    }

    func cleanup() {
        navigationTimer?.invalidate()
        trackingTimeout?.invalidate()
        capturePoll?.invalidate()
        observers.forEach(NotificationCenter.default.removeObserver)
        permissionWindow?.orderOut(nil)
        dismissOverlays()
    }

    private func recordMenu(_ stage: String) {
        stages.append(stage)
        log(stage)
        switch stage {
        case "didBeginTracking":
            // Select the only item from the real native menu, not via a global shortcut.
            let navigation = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.navigateMenu() }
            }
            navigationTimer = navigation
            RunLoop.main.add(navigation, forMode: .eventTracking)
            let timeout = Timer(timeInterval: 1.5, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.menu.cancelTrackingWithoutAnimation() }
            }
            trackingTimeout = timeout
            RunLoop.main.add(timeout, forMode: .eventTracking)
        case "didEndTracking":
            navigationTimer?.invalidate()
            trackingTimeout?.invalidate()
        case "didSendAction":
            actionTime = ProcessInfo.processInfo.systemUptime
        default:
            break
        }
    }

    private func navigateMenu() {
        guard let capture = menu.items.first else { return }
        let key = menu.highlightedItem === capture ? kVK_Return : kVK_DownArrow
        if key == kVK_Return { navigationTimer?.invalidate() }
        for keyDown in [true, false] {
            if let cgEvent = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: keyDown),
               let event = NSEvent(cgEvent: cgEvent) {
                app.postEvent(event, atStart: false)
            }
        }
    }

    private var newOverlays: [NSWindow] {
        app.windows.filter {
            !existingWindows.contains(ObjectIdentifier($0)) && $0.isVisible && $0.captureCanvas != nil
        }
    }

    private func dismissOverlays() {
        // A right click on a fresh overlay cancels the session, without publishing.
        if let window = newOverlays.first, let canvas = window.captureCanvas,
           let event = NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                                          timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                          eventNumber: 0, clickCount: 1, pressure: 1) {
            canvas.rightMouseDown(with: event)
        }
    }

    private func observeCaptureWindow() {
        guard actionTime != nil, captureTime == nil else { return }
        if let modal = app.modalWindow, !existingWindows.contains(ObjectIdentifier(modal)) {
            captureTime = ProcessInfo.processInfo.systemUptime
            permissionWindow = modal
            log("capture reached permission guidance; cancelling without changing permission")
            app.stopModal(withCode: .cancel)
            onCapture()
        } else if !newOverlays.isEmpty {
            captureTime = ProcessInfo.processInfo.systemUptime
            log("capture overlay visible after menu tracking")
            dismissOverlays()
            onCapture()
        }
    }
}

extension CaptureCursorTests {
    func testDelayedMoveRoutesOneSampleToActualScreenAndDrawingDoesNotRescan() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, left, right) = try makeTwoOverlays(fixture)
        var samples = 0, scans = 0
        var location = right.screenPoint(.init(x: 120, y: 100))
        session.pointerLocation = { samples += 1; return location }
        session.didScanWindows = { scans += 1 }
        let writes = fixture.probe.writes.count
        try left.move(to: .init(x: 10, y: 10))
        XCTAssertEqual(samples, 1)
        XCTAssertEqual(scans, 1)
        XCTAssertEqual(Array(fixture.probe.writes.dropFirst(writes)), [.pointingHand])
        try left.move(to: .init(x: 11, y: 11))
        _ = try right.renderCanvas()
        _ = try left.renderCanvas()
        XCTAssertEqual(samples, 2)
        XCTAssertEqual(scans, 1)
        location = .init(x: fixture.frame.maxX + 20, y: fixture.frame.midY)
        let before = fixture.probe.writes.count
        try left.move(to: .init(x: 12, y: 12))
        XCTAssertEqual(samples, 3)
        XCTAssertEqual(scans, 1)
        XCTAssertEqual(fixture.probe.writes.count, before)
    }

    func testCrossScreenMoveClearsTheOldWindowHighlightAndMaskWithoutRescanning() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, left, right) = try makeTwoOverlays(
            fixture, leftCandidates: [pickerCandidate(id: 1), pickerCandidate(id: 2)],
            rightCandidates: [pickerCandidate(id: 3), pickerCandidate(id: 4), pickerCandidate(id: 5)]
        )
        XCTAssertNotIdentical(left.window, right.window)
        XCTAssertTrue(left.window.isVisible && right.window.isVisible)
        let blank = NSPoint(x: 18, y: 115)
        let candidate = NSPoint(x: 120, y: 115)
        try left.move(to: blank)
        let clearLeft = try left.canvasPixels()
        let clearRight = try right.canvasPixels()

        var location = left.screenPoint(candidate)
        var samples = 0, scans = 0
        session.pointerLocation = { samples += 1; return location }
        session.didScanWindows = { scans += 1 }
        try left.move(to: blank) // The queued event's window and coordinates are not authoritative.
        XCTAssertEqual(samples, 1)
        XCTAssertEqual(scans, 1)
        XCTAssertEqual(left.canvas.windowLayerLabel, "1/2 ")
        try left.key(kVK_Tab)
        XCTAssertEqual(left.canvas.windowLayerLabel, "2/2 ")
        let highlighted = try left.canvasPixels()
        let scale = Double(highlighted.width) / left.canvas.bounds.width
        let x = highlighted.width - Int(8 * scale), y = Int(115 * scale)
        XCTAssertLessThan(highlighted.pixel(x: x, y: y).g, clearLeft.pixel(x: x, y: y).g)

        var leftInvalidations = 0
        defer { left.canvas.observeLayerDraw = nil }
        left.canvas.observeLayerDraw = { plane, _ in
            XCTAssertNotEqual(plane, .backing)
            if plane == .mask { leftInvalidations += 1 }
        }
        samples = 0
        scans = 0
        location = right.screenPoint(candidate)
        try left.move(to: blank)
        XCTAssertEqual(samples, 1)
        XCTAssertEqual(scans, 1, "Only the destination may scan")
        XCTAssertEqual(left.canvas.windowLayerLabel, "")
        XCTAssertEqual(right.canvas.windowLayerLabel, "1/3 ")
        XCTAssertEqual(leftInvalidations, 1, "Only the old mask must be cleared")
        XCTAssertTrue(try left.canvasPixels() == clearLeft, "Neither dimming nor the candidate outline may remain")
        XCTAssertFalse(try right.canvasPixels() == clearRight, "Only the destination shows its preview")
        XCTAssertEqual(samples, 1, "Drawing uses the resolved hover result")
        XCTAssertEqual(scans, 1)

        location = left.screenPoint(NSPoint(x: 125, y: 115))
        try right.move(to: blank)
        XCTAssertEqual(samples, 2)
        XCTAssertEqual(scans, 2)
        XCTAssertEqual(left.canvas.windowLayerLabel, "2/2 ", "Returning to the same stack keeps its Tab depth")
        XCTAssertEqual(right.canvas.windowLayerLabel, "")
        XCTAssertTrue(try right.canvasPixels() == clearRight)

        location = NSPoint(x: fixture.frame.maxX + 20, y: fixture.frame.midY)
        try left.move(to: candidate)
        XCTAssertEqual(samples, 3)
        XCTAssertEqual(scans, 2, "Leaving both canvases has no destination to scan")
        XCTAssertEqual(left.canvas.windowLayerLabel, "")
        XCTAssertTrue(try left.canvasPixels() == clearLeft)
    }

    func testLoupeDisappearsOnCrossingAndOnExitWithoutPointerReads() throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let (session, left, right) = try makeTwoOverlays(fixture, mode: .normalCapture)
        let point = NSPoint(x: 90, y: 110)
        let beyondOverlays = NSPoint(x: fixture.frame.maxX + 20, y: fixture.frame.midY)
        let initiallyHovered = try left.canvasPixels()
        let clearRight = try right.canvasPixels()

        var location = beyondOverlays
        var samples = 0, scans = 0
        session.pointerLocation = { samples += 1; return location }
        session.didScanWindows = { scans += 1 }
        try left.move(to: point)
        let clearLeft = try left.canvasPixels()
        XCTAssertFalse(clearLeft == initiallyHovered, "The seeded loupe must be removed too")
        location = left.screenPoint(point)
        try left.move(to: point)
        XCTAssertTrue(try left.canvasPixels() == initiallyHovered, "Re-entry at the exact same point restores the loupe")

        let leftExitAt = ProcessInfo.processInfo.systemUptime
        let leftExitPoint = NSPoint(x: left.canvas.bounds.maxX + 2, y: point.y)
        location = right.screenPoint(point)
        try left.move(to: point)
        XCTAssertTrue(try left.canvasPixels() == clearLeft)
        let hoveredRight = try right.canvasPixels()
        XCTAssertFalse(hoveredRight == clearRight)
        XCTAssertEqual(samples, 3)
        XCTAssertEqual(scans, 0, "Magnifier-only movement has no candidates to scan")

        try left.exit(at: leftExitPoint, timestamp: leftExitAt)
        XCTAssertTrue(try right.canvasPixels() == hoveredRight, "A delayed exit from the old window must not clear the new one")
        var dirtyRects: [CGRect] = []
        defer { right.canvas.observeLayerDraw = nil }
        right.canvas.observeLayerDraw = { plane, rect in
            XCTAssertEqual(plane, .chrome, "A magnifier-only exit must not touch the background, mask or ink")
            dirtyRects.append(rect)
        }
        // Leaving the window need not produce another mouseMoved.
        location = beyondOverlays
        try right.exit(at: NSPoint(x: right.canvas.bounds.maxX + 2, y: point.y))
        XCTAssertTrue(try right.canvasPixels() == clearRight)
        XCTAssertEqual(dirtyRects.count, 1)
        XCTAssertLessThan(try XCTUnwrap(dirtyRects.first).width, right.canvas.bounds.width)
        XCTAssertEqual(samples, 3, "An exit already names the canvas and does not route a new move")
        XCTAssertEqual(scans, 0)

        location = left.screenPoint(point)
        try right.move(to: point)
        try left.exit(at: leftExitPoint, timestamp: leftExitAt)
        XCTAssertTrue(try left.canvasPixels() == initiallyHovered, "An old exit cannot undo a newer sample on the same canvas")
        XCTAssertEqual(samples, 4)
        XCTAssertEqual(scans, 0)
    }

    func testPendingPressCannotLeaveAnAlreadyPaintedMaskOnTheOldCanvas() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, left, right) = try makeTwoOverlays(fixture, leftCandidates: [pickerCandidate(id: 1), pickerCandidate(id: 2)])
        // Keep the press provisional so no key-window change repaints the old canvas for us.
        try right.select(CGRect(x: 30, y: 60, width: 255, height: 200))
        let blank = NSPoint(x: 18, y: 115)
        try left.move(to: blank)
        let clear = try left.canvasPixels()
        let hit = NSPoint(x: 120, y: 115)
        try left.move(to: hit)
        XCTAssertFalse(try left.canvasPixels() == clear)
        session.pointerLocation = { right.screenPoint(hit) }
        fixture.probe.appActive = false
        // The press resolves its own blank point; an inactive overlay gets no cursor refresh.
        try fixture.probe.withoutAutomaticPointerCallbacks { try left.down(at: blank) }
        var invalidations = 0
        defer { left.canvas.observeLayerDraw = nil }
        left.canvas.observeLayerDraw = { plane, _ in
            XCTAssertNotEqual(plane, .backing)
            if plane == .mask { invalidations += 1 }
        }
        try left.exit(at: NSPoint(x: left.canvas.bounds.maxX + 2, y: hit.y))
        XCTAssertEqual(invalidations, 1, "Rebinding the press must not lose the damage from the painted mask")
        XCTAssertTrue(try left.canvasPixels() == clear)
    }

    func testLeavingCanvasKeepsTheLoupeOfAnActiveSelectionDrag() throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let (_, left, _) = try makeTwoOverlays(fixture, mode: .normalCapture)
        let start = NSPoint(x: 90, y: 110)
        let end = NSPoint(x: 170, y: 110)
        try left.move(to: start)
        try left.down(at: start)
        try left.drag(to: end) // A horizontal drag has passed the threshold but has no drawable rectangle yet.
        let dragging = try left.canvasPixels()
        try left.exit(at: NSPoint(x: left.canvas.bounds.maxX + 2, y: end.y))
        XCTAssertTrue(try left.canvasPixels() == dragging, "This loupe comes from the drag, not the hover")
    }

    func testCrossScreenHoverKeepsTheProtectedDraftEditorAndUndoHistory() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, left, right) = try makeTwoOverlays(fixture)
        try left.select(CGRect(x: 20, y: 60, width: 285, height: 280))
        let selection = try XCTUnwrap(left.canvas.selection)

        func annotationEdgePixels() throws -> PixelBufferRGBA {
            let pixels = try left.canvasPixels()
            let scale = Double(pixels.width) / left.canvas.bounds.width
            // An edge of the drawn rectangle, away from handles, tooltips, and the editor.
            let edge = PixelRect(x: Int(108 * scale), y: Int(106 * scale),
                                 width: Int(30 * scale), height: Int(8 * scale))
            return try XCTUnwrap(pixels.cropped(to: edge))
        }

        let beforeDrawing = try annotationEdgePixels()
        try left.click(at: left.button("tool.rect").center)
        try left.stroke(from: NSPoint(x: 80, y: 110), to: NSPoint(x: 175, y: 185))
        try left.click(at: left.button("tool.text").center)
        let withAnnotation = try annotationEdgePixels()
        XCTAssertFalse(withAnnotation == beforeDrawing)
        try left.click(at: NSPoint(x: 185, y: 215))
        let editor = try XCTUnwrap(left.window.firstResponder as? NSTextView)
        editor.insertText("keep draft", replacementRange: editor.selectedRange())
        let caret = editor.selectedRange()
        XCTAssertTrue(session.hasProtectedSource)

        let oldHover = NSPoint(x: 52, y: 92)
        try left.move(to: oldHover)
        var samples = 0, scans = 0
        let destination = right.screenPoint(NSPoint(x: 120, y: 115))
        session.pointerLocation = { samples += 1; return destination }
        session.didScanWindows = { scans += 1 }
        try left.move(to: oldHover)
        XCTAssertEqual(samples, 1)
        XCTAssertEqual(scans, 1)
        XCTAssertTrue(session.hasProtectedSource)
        XCTAssertEqual(left.canvas.selection, selection)
        XCTAssertNil(right.canvas.selection)
        XCTAssertTrue(left.window.isKeyWindow)
        XCTAssertFalse(right.window.isKeyWindow)
        XCTAssertTrue(left.window.firstResponder === editor)
        XCTAssertEqual(editor.string, "keep draft")
        XCTAssertEqual(editor.selectedRange(), caret)
        XCTAssertTrue(try annotationEdgePixels() == withAnnotation)

        try left.key(kVK_Escape) // Close only the editor so the canvas can handle undo/redo.
        try left.key(kVK_ANSI_Z, flags: .command)
        XCTAssertTrue(try annotationEdgePixels() == beforeDrawing, "The old canvas can still undo its annotation")
        try left.key(kVK_ANSI_Z, flags: [.command, .shift])
        XCTAssertTrue(try annotationEdgePixels() == withAnnotation, "The old canvas can still redo its annotation")
        XCTAssertEqual(left.canvas.selection, selection)
    }
}

extension CaptureCursorTests {
    func testInitialLayerAndRedrawExemptionOnlyForPickerWithoutLoupe() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        for (mode, snap): (CaptureSessionCoordinator.SessionMode, Bool) in [
            (.directWindowCapture, false), (.normalCapture, true), (.normalCapture, false),
            (.directOCRCapture, true), (.directLongshotCapture, true)
        ] {
            fixture.controller.updateConfig { $0.windowSnap = snap }
            let (session, overlay) = try fixture.start(mode, candidates: [pickerCandidate(id: 1), pickerCandidate(id: 2)])
            let picker = session.isDirectWindowCapture
            var scans = 0
            session.didScanWindows = { scans += 1 }
            XCTAssertEqual(overlay.canvas.windowLayerLabel, picker ? "1/2 " : "")
            _ = try overlay.renderCanvas()
            XCTAssertEqual(scans, 0)
            var events: [(CanvasPlane, CGRect)] = []
            overlay.canvas.observeLayerDraw = { events.append(($0, $1)) }
            try overlay.move(to: CGPoint(x: 150, y: 140))
            _ = try overlay.renderCanvas()
            XCTAssertEqual(scans, picker || snap ? 1 : 0)
            XCTAssertEqual(events.map(\.0), picker ? [] : [.chrome])
            if !picker { XCTAssertLessThan(try XCTUnwrap(events.first?.1).width, overlay.canvas.bounds.width) }
            if picker {
                try overlay.key(kVK_Tab, flags: .shift)
                XCTAssertEqual(overlay.canvas.windowLayerLabel, "2/2 ")
                XCTAssertEqual(scans, 1)
                _ = try overlay.renderCanvas()
                XCTAssertEqual(events.map(\.0), [.chrome], "Two equally sized candidates only change the depth label")
                events.removeAll()
                try overlay.move(to: CGPoint(x: 400, y: 280))
                XCTAssertEqual(overlay.canvas.windowLayerLabel, "")
                XCTAssertEqual(events.filter { $0.0 == .mask }.count, 1)
                XCTAssertFalse(events.contains { $0.0 == .backing || $0.0 == .committed })
            }
            session.cancelSession()
        }
    }

    func testPressBindsBeforeActivationAndResolvesDepthAgainstNewStack() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let a = CGPoint(x: 85, y: 110), b = CGPoint(x: 166, y: 110), c = CGPoint(x: 245, y: 110)
        func window(_ id: UInt32, _ x: Double, _ w: Double) -> WindowSnapCandidate {
            .init(windowID: id, rect: .init(x: x, y: 60, width: w, height: 180), isMaximizedLike: false)
        }
        for (down, expected): (CGPoint, UInt32?) in [(b, 3), (c, 4), (CGPoint(x: 12, y: 20), nil)] {
            let session = fixture.makeSession(.directWindowCapture)
            let left = CGRect(x: fixture.frame.minX, y: fixture.frame.minY, width: 300, height: fixture.frame.height)
            let right = left.offsetBy(dx: 300, dy: 0)
            let snapshots = try [fixture.snapshot(in: left, candidates: [window(1, 40, 156), window(2, 40, 75),
                                                                         window(3, 130, 65), window(4, 215, 60)]),
                                 fixture.snapshot(in: right)]
            fixture.probe.location = left.screenPoint(a)
            fixture.probe.withoutAutomaticPointerCallbacks { session.startWithSnapshots(snapshots) }
            let source = try fixture.overlay(in: session, frame: left)
            let other = try fixture.overlay(in: session, frame: right)
            try source.key(kVK_Tab)
            XCTAssertEqual(source.canvas.windowLayerLabel, "2/2 ")
            other.window.makeKey()
            XCTAssertFalse(source.window.isKeyWindow)
            // Mouse-down is a queued B event. The key callback sees C, never B.
            session.pointerLocation = { source.screenPoint(c) }
            var requested: UInt32?
            session.hasWindowCapturePermission = { true }
            session.captureIsolatedWindow = { id, _ in requested = id; return CapturedWindowImage(image: fixture.snapshotImage, scale: 1) }
            try source.down(at: down)
            XCTAssertTrue(source.window.isKeyWindow)
            let up = CGPoint(x: down.x + 4, y: down.y)
            try source.drag(to: up)
            try source.up(at: up)
            await session.windowTask?.value
            XCTAssertEqual(requested, expected)
            session.cancelSession()
        }
    }

    func testOutsideOldSelectionClickAndThresholdLatchDoNotUseReleaseHover() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        fixture.controller.updateConfig { $0.windowSnap = true }
        let hit = CGPoint(x: 125, y: 100), miss = CGPoint(x: 350, y: 250)
        for selected in [false, true] {
            for gesture in ["click", "miss", "threshold and back"] {
                let (session, overlay) = try fixture.start(selected ? .normalCapture : .directWindowCapture, candidates: [pickerCandidate(id: 7)])
                if selected { try overlay.select(CGRect(x: 380, y: 35, width: 120, height: 90)) }
                var ids: [UInt32] = []
                session.hasWindowCapturePermission = { true }
                session.captureIsolatedWindow = { id, _ in ids.append(id); return CapturedWindowImage(image: fixture.snapshotImage, scale: 1) }
                try overlay.move(to: gesture == "miss" ? hit : miss)
                let down = gesture == "miss" ? miss : hit
                try overlay.down(at: down)
                if gesture == "threshold and back" {
                    try overlay.drag(to: CGPoint(x: down.x + (selected ? 3 : 5), y: down.y))
                    try overlay.drag(to: down)
                } else {
                    try overlay.drag(to: CGPoint(x: down.x + 2, y: down.y))
                }
                try overlay.up(at: down)
                await session.windowTask?.value
                XCTAssertEqual(ids, gesture == "click" ? [7] : [], "\(gesture), selected=\(selected)")
                session.cancelSession()
            }
        }
    }

    func testStaleEventKeyRoutesTabSpaceAndColorToActualScreenOrNowhere() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let session = fixture.makeSession(.directWindowCapture)
        let a = fixture.frame
        let b = a.offsetBy(dx: -a.width, dy: 0)
        let color = try fixture.colorSnapshot()
        let snapshots = try [fixture.snapshot(in: a), CapturedScreenSnapshot(screen: fixture.screen, frameInGlobalAppKit: b,
            frameTopDown: color.frameTopDown, cgImage: color.cgImage, backingScale: 2,
            windowsLocalTopDown: [pickerCandidate(id: 5), pickerCandidate(id: 6)])]
        fixture.probe.location = a.center
        fixture.probe.withoutAutomaticPointerCallbacks { session.startWithSnapshots(snapshots) }
        let left = try fixture.overlay(in: session, frame: a), actual = try fixture.overlay(in: session, frame: b)
        XCTAssertTrue(left.window.isKeyWindow)
        var reads = 0, scans = 0
        var location = actual.screenPoint(.init(x: 115, y: 105))
        session.pointerLocation = { reads += 1; return location }
        session.didScanWindows = { scans += 1 }
        try left.key(kVK_Tab)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(scans, 1)
        XCTAssertEqual(actual.canvas.windowLayerLabel, "2/2 ")
        try left.key(kVK_Tab, flags: .shift)
        XCTAssertEqual(actual.canvas.windowLayerLabel, "1/2 ")
        XCTAssertEqual(scans, 1)
        try left.key(kVK_Space)
        let baseline = fixture.board.changeCount
        let clock = FeedbackTestClock()
        session.scheduleColorCopyConfirmation = clock.schedule
        try left.key(kVK_ANSI_C)
        XCTAssertEqual(fixture.board.string(forType: .string), "#3A7BFF")
        XCTAssertTrue(session.hasVisibleWindows)
        XCTAssertEqual(clock.pendingDeadlines, [0.5])
        location = CGPoint(x: a.maxX + 20, y: a.midY)
        try left.key(kVK_ANSI_C, flags: .shift)
        try left.key(kVK_Space)
        try left.key(kVK_Tab)
        XCTAssertEqual(fixture.board.changeCount, baseline + 1)
        XCTAssertEqual(clock.pendingDeadlines, [0.5])
        location = actual.screenPoint(.init(x: 130.5, y: 120.5))
        try left.key(kVK_ANSI_C, flags: .shift)
        XCTAssertEqual(fixture.board.string(forType: .string), "225, 51, 109")
        XCTAssertFalse(session.hasVisibleWindows)
    }
}

extension CaptureCursorTests {
    func testDirectLongshotUsesPressedWindowNotTheOverlayAtItsCenter() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        fixture.controller.updateConfig { $0.windowSnap = true }
        let back = pickerCandidate(id: 8)
        let front = WindowSnapCandidate(windowID: 9, rect: .init(x: 135, y: 95, width: 100, height: 90), isMaximizedLike: false)
        let (session, overlay) = try fixture.start(.directLongshotCapture, candidates: [front, back])
        var target: WindowSnapCandidate?
        session.onStartLongshot = { _, rect, _, window, _ in
            XCTAssertEqual(rect, back.rect)
            target = window
        }
        try overlay.click(at: .init(x: 82, y: 82))
        XCTAssertEqual(target?.windowID, 8)
    }

    func testPickerTabWhilePressedRetiresClickWithoutUnlockingDrag() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let point = NSPoint(x: 120, y: 120)
        let (session, overlay) = try fixture.start(.directWindowCapture, at: point, candidates: [pickerCandidate(id: 1), pickerCandidate(id: 2)])
        session.hasWindowCapturePermission = { XCTFail("Retired click"); return false }
        try overlay.down(at: point)
        try overlay.key(kVK_Tab)
        XCTAssertEqual(overlay.canvas.windowLayerLabel, "2/2 ")
        XCTAssertEqual(NSCursor.current, .crosshair)
        try overlay.up(at: point)
        XCTAssertFalse(overlay.canvas.isCapturingIsolatedWindow)
        XCTAssertEqual(NSCursor.current, .pointingHand)
    }

    func testOldCanvasHoverAndTooltipCannotReappearAfterRoutingToAnotherScreen() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (session, left, right) = try makeTwoOverlays(fixture)
        try left.select(.init(x: 28, y: 65, width: 220, height: 180))
        let button = try left.button("tool.rect").center
        let blank = NSPoint(x: 12, y: 24)
        try left.move(to: blank)
        let baseline = try left.canvasPixels()
        for shown in [false, true] {
            try left.move(to: button)
            if shown { try await Task.sleep(for: .milliseconds(500)) }
            XCTAssertFalse(try left.canvasPixels() == baseline)
            var oldScans = 0
            session.didScanWindows = { oldScans += 1 }
            let location = shown ? CGPoint(x: fixture.frame.maxX + 20, y: fixture.frame.midY) : right.screenPoint(blank)
            session.pointerLocation = { location }
            try left.move(to: button)
            let atSwitch = oldScans
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(try left.canvasPixels() == baseline)
            XCTAssertEqual(oldScans, atSwitch)
            session.pointerLocation = { fixture.probe.location }
        }
    }
}

extension CaptureCursorTests {
    func testPickedWindowShadowUsesReleaseOptionNotPressOption() async throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let point = NSPoint(x: 120, y: 120)
        for defaultShadow in [false, true] {
            fixture.controller.updateConfig { $0.windowCaptureShadow = defaultShadow }
            for invert in [false, true] {
                let (session, overlay) = try fixture.start(.directWindowCapture, at: point, candidates: [pickerCandidate(id: 1)])
                session.hasWindowCapturePermission = { true }
                session.captureIsolatedWindow = { _, scale in CapturedWindowImage(image: fixture.snapshotImage, scale: scale) }
                var shadows = 0, outputs = 0
                session.addWindowShadow = { image, _ in shadows += 1; return image }
                session.onCompleteCopy = { _, _ in outputs += 1 }
                try overlay.down(at: point, flags: invert ? [] : .option)
                try overlay.up(at: point, flags: invert ? .option : [])
                await session.windowTask?.value
                try assertLiveCanvasMatchesReference(overlay, "locked window (shadow: \(defaultShadow != invert))")
                try overlay.key(kVK_Return)
                XCTAssertEqual(outputs, 1)
                XCTAssertEqual(shadows, defaultShadow != invert ? 1 : 0)
            }
        }
    }

    func testConfiguredRecaptureOnOptionCIsNotAColorSample() throws {
        let fixture = try CursorFixture { $0.hotkeys.recapture = HotkeyBinding(keyCode: kVK_ANSI_C, modifiers: .option) }
        defer { fixture.cleanup() }
        let (session, overlay) = try fixture.start()
        var recaptures = 0
        session.makePixelSource = { image in recaptures += 1; return ImagePixelSource(image) }
        let baseline = fixture.board.changeCount
        try overlay.key(kVK_ANSI_C, flags: .option)
        XCTAssertEqual(recaptures, 1)
        XCTAssertEqual(fixture.board.changeCount, baseline)
    }

    func testNonfiniteScaleReachesPinAndStandaloneOutputsAsTwo() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let image = fixture.snapshotImage
        let pin = try XCTUnwrap(fixture.controller.pinManager.reservePin(cgImage: image, backingScale: .nan,
            preferredScreenOriginAppKit: nil, config: fixture.controller.config))
        XCTAssertEqual(pin.backingScale, 2)
        XCTAssertEqual(pin.baseSize.width, max(32, Double(image.width) / 2))
        let session = fixture.makeSession(.normalCapture)
        var copiedScale: Double?
        session.onCompleteCopy = { _, scale in copiedScale = scale }
        session.startStandaloneImageEdit(cgImage: image, backingScale: .nan, screen: fixture.screen)
        let overlay = try fixture.overlay(in: session, frame: fixture.screen.frame)
        try overlay.key(kVK_Return)
        XCTAssertEqual(copiedScale, 2)
    }

    func testSubthresholdReleaseRedrawsLoupeEvenAfterDragRecordedSamePoint() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        fixture.controller.updateConfig { $0.windowSnap = false }
        let a = NSPoint(x: 100, y: 100), b = NSPoint(x: 102, y: 100)
        let (_, overlay) = try fixture.start(at: a)
        try overlay.move(to: a)
        try overlay.down(at: a)
        try overlay.drag(to: b)
        _ = try overlay.renderCanvas()
        var dirtyRects: [CGRect] = []
        defer { overlay.canvas.observeLayerDraw = nil }
        overlay.canvas.observeLayerDraw = { plane, rect in
            XCTAssertEqual(plane, .chrome)
            dirtyRects.append(rect)
        }
        try overlay.up(at: b)
        _ = try overlay.renderCanvas()
        XCTAssertEqual(dirtyRects.count, 1)
        XCTAssertLessThan(try XCTUnwrap(dirtyRects.first).width, overlay.canvas.bounds.width)
    }
}

extension CaptureCursorTests {
    func testLiveWindowRimsTrackSnapAndPickerDepth() throws {
        let fixture = try CursorFixture { $0.theme = .light; $0.windowSnap = true }
        defer { fixture.cleanup() }
        let front = pickerCandidate()
        let back = WindowSnapCandidate(windowID: 2, rect: ASRect(x: 100, y: 90, width: 280, height: 240),
                                       isMaximizedLike: false)
        let modes: [CaptureSessionCoordinator.SessionMode] = [.normalCapture, .directWindowCapture, .directOCRCapture, .directLongshotCapture]
        for mode in modes {
            let (session, overlay) = try fixture.start(mode, candidates: [front, back])
            defer { session.cancelSession() }
            let frontOnly = CGPoint(x: 80, y: 130)
            try overlay.move(to: CGPoint(x: 150, y: 130))
            let first = try assertLiveCanvasMatchesReference(overlay, "front window (\(mode))", exactAt: [frontOnly])
            XCTAssertEqual(first.pixel(at: frontOnly, in: overlay).r, 255)
            if session.isDirectWindowCapture { try overlay.key(kVK_Tab) }
            else { try overlay.move(to: CGPoint(x: 342, y: 260)) }
            let second = try assertLiveCanvasMatchesReference(overlay, "back window (\(mode))", exactAt: [frontOnly])
            XCTAssertLessThan(second.pixel(at: frontOnly, in: overlay).r, 200)
            try overlay.move(to: CGPoint(x: 460, y: 105))
            let plain = try assertLiveCanvasMatchesReference(overlay, "no window (\(mode))", exactAt: [frontOnly])
            XCTAssertEqual(plain.pixel(at: frontOnly, in: overlay).r, 255)
        }
    }

    func testLiveStandaloneEditorKeepsItsFixedImageUnderTheAnnotations() throws {
        let fixture = try CursorFixture { $0.uiScale = .p100; $0.defaultFillEnabled = true }
        defer { fixture.cleanup() }
        let image = fixture.snapshotImage
        let session = fixture.makeSession(.standaloneImageEdit(image, 2, fixture.screen))
        session.startStandaloneImageEdit(cgImage: image, backingScale: 2, screen: fixture.screen, frame: fixture.frame)
        let overlay = try fixture.overlay(in: session)
        let selection = try XCTUnwrap(overlay.canvas.selection)
        let untouched = CGPoint(x: selection.midX, y: selection.minY + 20)
        let before = try assertLiveCanvasMatchesReference(overlay, "standalone editor opened", exactAt: [untouched])
        try overlay.click(at: overlay.button("tool.rect").center)
        let start = CGPoint(x: selection.midX - 50, y: selection.midY - 40)
        let end = CGPoint(x: selection.midX + 45, y: selection.midY + 24)
        try overlay.stroke(from: start, to: end)
        let after = try assertLiveCanvasMatchesReference(overlay, "standalone editor with ink", exactAt: [untouched])
        XCTAssertEqual(after.pixel(at: untouched, in: overlay), before.pixel(at: untouched, in: overlay))
        let inside = CGPoint(x: selection.midX, y: selection.midY)
        XCTAssertNotEqual(after.pixel(at: inside, in: overlay), before.pixel(at: inside, in: overlay))
    }

    func testLiveWindowedPinFootprintPreservesTheForegroundAndInk() throws {
        let fixture = try CursorFixture {
            $0.pinAnnotationCoversDesktop = false
            $0.uiScale = .p100
            $0.defaultLineWidth = 4
        }
        defer { fixture.cleanup() }
        let width = 440, height = 352
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in (width / 5)..<width {
                let offset = (y * width + x) * 4
                rgba[offset + 1] = y < height / 3 ? 173 : 48
                rgba[offset + 2] = y < height / 3 ? 46 : 220
                rgba[offset + 3] = 255
            }
        }
        let image = try XCTUnwrap(PixelBufferRGBA(width: width, height: height, rgba: rgba).makeCGImage())
        let manager = fixture.controller.pinManager
        XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 2,
            preferredScreenOriginAppKit: fixture.frame.center, config: fixture.controller.config))
        let pin = try XCTUnwrap(manager.windows.first)
        let session = fixture.makeSession(.pinAnnotation(pin))
        session.startPinAnnotation()
        let overlay = try fixture.overlay(in: session)
        let selection = try XCTUnwrap(overlay.canvas.selection)
        let top = CGPoint(x: selection.midX, y: selection.minY + 24)
        let bottom = CGPoint(x: selection.midX, y: selection.maxY - 24)
        let transparent = CGPoint(x: selection.minX + 5, y: selection.midY)
        let pinPixels = try assertLiveCanvasMatchesReference(overlay, "windowed pin", exactAt: [top, bottom, transparent])
        XCTAssertEqual(pinPixels.pixel(at: top, in: overlay), RGBAColor(r: 0, g: 173, b: 46))
        XCTAssertEqual(pinPixels.pixel(at: bottom, in: overlay), RGBAColor(r: 0, g: 48, b: 220))
        XCTAssertLessThan(pinPixels.pixel(at: transparent, in: overlay).a, 10)
        try overlay.click(at: overlay.button("tool.rect").center)
        let from = CGPoint(x: selection.minX + 55, y: selection.minY + 18)
        let to = CGPoint(x: selection.midX + 28, y: selection.minY + 72)
        // Sample the stroke just inside the blue selection dash on its centerline.
        let ink = CGPoint(x: selection.midX, y: to.y - 1.5)
        try overlay.down(at: from)
        try overlay.drag(to: to)
        let live = try assertLiveCanvasMatchesReference(overlay, "active ink on a windowed pin", exactAt: [ink])
        XCTAssertGreaterThan(live.pixel(at: ink, in: overlay).r, 120, "The ink must stand out from the blue pin")
        try overlay.up(at: to)
        let committed = try assertLiveCanvasMatchesReference(overlay, "committed ink on a windowed pin", exactAt: [ink])
        XCTAssertEqual(committed.pixel(at: ink, in: overlay), live.pixel(at: ink, in: overlay))
    }

    func testLiveSpotlightsKeepTheSameHolesWhileAnOverlapMoves() throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        try overlay.select(CGRect(x: 30, y: 55, width: 550, height: 370))
        try overlay.click(at: overlay.button("tool.glow").center)
        try overlay.down(at: CGPoint(x: 160, y: 160))
        let firstEnd = CGPoint(x: 265, y: 244)
        try overlay.drag(to: firstEnd)
        try assertLiveCanvasMatchesReference(overlay, "first active spotlight")
        try overlay.up(at: firstEnd)
        try overlay.stroke(from: CGPoint(x: 240, y: 190), to: CGPoint(x: 370, y: 288))
        try overlay.down(at: CGPoint(x: 325, y: 230), flags: .command)
        let moved = CGPoint(x: 345, y: 246)
        let firstHole = CGPoint(x: 185, y: 180), secondHole = CGPoint(x: 320, y: 245)
        let dimmed = CGPoint(x: 115, y: 195)
        try overlay.drag(to: moved)
        let live = try assertLiveCanvasMatchesReference(overlay, "active patch replacing committed spotlight",
                                                        exactAt: [firstHole, secondHole, dimmed])
        XCTAssertEqual(live.pixel(at: firstHole, in: overlay).g, 255)
        XCTAssertEqual(live.pixel(at: secondHole, in: overlay).g, 255)
        XCTAssertLessThan(live.pixel(at: dimmed, in: overlay).g, 140)
        try overlay.up(at: moved)
        try assertLiveCanvasMatchesReference(overlay, "committed overlapping spotlights", exactAt: [firstHole, secondHole, dimmed])
    }

    func testLiveNativeTextAppearsAtCaretAndDisappearsOnEscape() throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        try overlay.select(CGRect(x: 44, y: 54, width: 505, height: 220))
        try overlay.click(at: overlay.button("tool.text").center)
        let before = try overlay.liveCanvasPixels()
        let caret = NSPoint(x: 180, y: 152)
        try overlay.down(at: caret)
        let editor = try XCTUnwrap(overlay.window.firstResponder as? NSTextView)
        editor.insertText("Live draft", replacementRange: editor.selectedRange())
        XCTAssertTrue(overlay.canvas.convert(editor.bounds, from: editor).contains(caret))
        overlay.window.displayIfNeeded()
        let draft = try assertLiveCanvasMatchesReference(overlay, "native draft")
        let scale = CGFloat(draft.width) / overlay.canvas.bounds.width
        let glyphs = PixelRect(x: Int(caret.x * scale), y: Int((caret.y - 10) * scale),
                               width: Int(100 * scale), height: Int(24 * scale))
        XCTAssertNotEqual(draft.cropped(to: glyphs), before.cropped(to: glyphs), "Native text must show on the live canvas")
        editor.keyDown(with: try overlay.keyEvent(kVK_Escape, characters: "\u{1b}"))
        XCTAssertFalse(overlay.window.firstResponder === editor)
        XCTAssertTrue(try overlay.liveCanvasPixels() == before)

        try overlay.down(at: caret)
        let newEditor = try XCTUnwrap(overlay.window.firstResponder as? NSTextView)
        newEditor.insertText("Live draft", replacementRange: newEditor.selectedRange())
        try overlay.down(at: CGPoint(x: 400, y: 210))
        try overlay.key(kVK_Escape)
        let committed = try assertLiveCanvasMatchesReference(overlay, "committed native text")
        XCTAssertNotEqual(committed.cropped(to: glyphs), before.cropped(to: glyphs))
        try overlay.key(kVK_ANSI_Z, flags: .command)
        let undone = try assertLiveCanvasMatchesReference(overlay, "undo committed text")
        XCTAssertEqual(undone.cropped(to: glyphs), before.cropped(to: glyphs))
    }

    func testDraftInkWaitsUntilReleaseToPaintItsSelection() throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        try overlay.select(CGRect(x: 40, y: 50, width: 490, height: 290))
        let start = CGPoint(x: 150, y: 135), end = CGPoint(x: 330, y: 225)
        let scale = try XCTUnwrap(overlay.canvas.layer).contentsScale
        let area = blurPixelRect(CGRect(x: 100, y: 85, width: 250, height: 155), scale: scale)

        func hasBlue(_ frame: PixelBufferRGBA, in area: PixelRect) throws -> Bool {
            let patch = try XCTUnwrap(frame.cropped(to: area))
            return stride(from: 0, to: patch.rgba.count, by: 4).contains {
                Int(patch.rgba[$0 + 2]) - Int(patch.rgba[$0]) > 40
            }
        }

        for tool: AnnotationTool in [.line, .arrow, .freehand, .number] {
            try overlay.click(at: overlay.button(ToolbarSlot.tool(tool).key).center)
            try overlay.down(at: start)
            for point in [CGPoint(x: 240, y: 180), end] {
                let draft = try checkedCanvasFrame(overlay, "\(tool) drag") { try overlay.drag(to: point) }
                XCTAssertFalse(try hasBlue(draft, in: area), "No blue frame, handle or tangent on draft \(tool)")
            }
            let released = try checkedCanvasFrame(overlay, "\(tool) release") { try overlay.up(at: end) }
            let object = try XCTUnwrap(overlay.canvas.displayedSelectedObject)
            let framed = tool == .number || tool == .freehand
            XCTAssertEqual(object.showsSelectionFrame, framed)
            XCTAssertTrue(object.resizeHandles.isEmpty)
            // Along the top edge, away from the diagonal stroke, end handles and arrow tangents.
            let box = object.boundingBox
            let edge = CGRect(x: box.midX - 9, y: box.minY - 2, width: 18, height: 4)
            XCTAssertEqual(try hasBlue(released, in: blurPixelRect(edge, scale: scale)), framed)
            let ends: [ASPoint]
            switch tool {
            case .line, .arrow: ends = [ASPoint(start), ASPoint(end)]
            case .number: ends = [ASPoint(end)]
            default: ends = []
            }
            XCTAssertEqual(object.endpointHandles.map(\.position), ends)
            var handles = ends
            if tool == .arrow {
                let curve = try XCTUnwrap(object.curveControlPoints)
                handles += [curve.c1, curve.c2]
            }
            for point in handles {
                let handle = CGRect(x: point.x - 5, y: point.y - 5, width: 10, height: 10)
                XCTAssertTrue(try hasBlue(released, in: blurPixelRect(handle, scale: scale)))
            }
            try overlay.key(kVK_ANSI_Z, flags: .command)
        }
    }

    func testSelectedLineAndArrowEndpointDragAndBodyMoveWithToolActive() throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        try overlay.select(CGRect(x: 40, y: 50, width: 490, height: 290))
        let start = ASPoint(140, 140), end = ASPoint(380, 220)
        let pointer = ASPoint(350, 153)
        let snapped = GeometrySnap.snapDirection(from: start, to: pointer)
        for tool: AnnotationTool in [.line, .arrow] {
            try overlay.click(at: overlay.button(ToolbarSlot.tool(tool).key).center)
            try overlay.stroke(from: start.cgPoint, to: end.cgPoint)
            let original = try XCTUnwrap(overlay.canvas.displayedSelectedObject)
            try overlay.cursorUpdate(at: end.cgPoint)
            XCTAssertEqual(NSCursor.current, .crosshair)
            try overlay.down(at: end.cgPoint)
            try overlay.drag(to: pointer.cgPoint, flags: .shift)
            try assertLiveCanvasMatchesReference(overlay, "Old endpoint and stroke cleared during drag")
            try overlay.up(at: pointer.cgPoint, flags: .shift)
            let edited = try XCTUnwrap(overlay.canvas.displayedSelectedObject)
            let expected: AnnotationKind = tool == .line ? .line(from: start, to: snapped) : .straightArrow(from: start, to: snapped)
            XCTAssertEqual(edited.kind, expected)
            try overlay.key(kVK_ANSI_Z, flags: .command)
            XCTAssertEqual(overlay.canvas.displayedSelectedObject, original)
            try overlay.key(kVK_ANSI_Z, flags: [.command, .shift])
            XCTAssertEqual(overlay.canvas.displayedSelectedObject, edited)

            try overlay.key(kVK_ANSI_Z, flags: .command)
            let startPointer = ASPoint(172, 177)
            try overlay.down(at: start.cgPoint)
            try overlay.drag(to: startPointer.cgPoint, flags: .shift)
            try overlay.up(at: startPointer.cgPoint, flags: .shift)
            let newStart = GeometrySnap.snapDirection(from: end, to: startPointer)
            let fromStart: AnnotationKind = tool == .line ? .line(from: newStart, to: end) : .straightArrow(from: newStart, to: end)
            XCTAssertEqual(overlay.canvas.displayedSelectedObject?.kind, fromStart)
            try overlay.key(kVK_ANSI_Z, flags: .command)

            // Inside the old rectangle, but far from its border and the arrow's bend controls.
            let mid = ASPoint.lerp(start, end, t: 0.5)
            try overlay.cursorUpdate(at: mid.cgPoint)
            XCTAssertEqual(NSCursor.current, .openHand)
            try overlay.stroke(from: mid.cgPoint, to: mid.offset(dx: 0, dy: 30).cgPoint)
            var moved = original
            moved.translate(dx: 0, dy: 30)
            XCTAssertEqual(overlay.canvas.displayedSelectedObject, moved)
            try overlay.key(kVK_Delete)
        }
    }

    func testBentArrowEndpointsCarryOnlyTheirAdjacentControl() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        try overlay.select(CGRect(x: 40, y: 50, width: 490, height: 290))
        try overlay.click(at: overlay.button("tool.arrow").center)
        let start = ASPoint(140, 140), end = ASPoint(380, 200)
        try overlay.stroke(from: start.cgPoint, to: end.cgPoint)
        let controls = try XCTUnwrap(overlay.canvas.displayedSelectedObject?.curveControlPoints)
        let bent = ASPoint(205, 220)
        try overlay.stroke(from: controls.c1.cgPoint, to: bent.cgPoint)
        let newStart = start.offset(dx: 15, dy: 20), newEnd = end.offset(dx: 10, dy: -10)
        try overlay.stroke(from: start.cgPoint, to: newStart.cgPoint)
        let c1 = bent.offset(dx: 15, dy: 20)
        XCTAssertEqual(overlay.canvas.displayedSelectedObject?.kind, .arrow(from: newStart, c1: c1, c2: controls.c2, to: end))
        try overlay.stroke(from: end.cgPoint, to: newEnd.cgPoint)
        XCTAssertEqual(overlay.canvas.displayedSelectedObject?.kind,
                       .arrow(from: newStart, c1: c1, c2: controls.c2.offset(dx: 10, dy: -10), to: newEnd))
        try overlay.click(at: c1.cgPoint, count: 2)
        XCTAssertEqual(overlay.canvas.displayedSelectedObject?.kind, .straightArrow(from: newStart, to: newEnd))
    }

    func testBadgeLeaderCanLeaveTheBadgeAgainBeforeReleaseAndCollapseOnRelease() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        try overlay.select(CGRect(x: 40, y: 50, width: 490, height: 290))
        try overlay.click(at: overlay.button("tool.number").center)
        let center = ASPoint(150, 140), tip = ASPoint(300, 195)
        try overlay.stroke(from: center.cgPoint, to: tip.cgPoint)
        try overlay.down(at: tip.cgPoint)
        let inside = center.offset(dx: 2, dy: 1)
        try overlay.drag(to: inside.cgPoint)
        XCTAssertTrue(try XCTUnwrap(overlay.canvas.displayedSelectedObject).endpointHandles.isEmpty)
        let outside = ASPoint(180, 249)
        try overlay.drag(to: outside.cgPoint, flags: .shift)
        let redirected = try XCTUnwrap(overlay.canvas.displayedSelectedObject)
        let snapped = GeometrySnap.snapDirection(from: center, to: outside)
        XCTAssertEqual(redirected.endpointHandles.map(\.position), [snapped])
        try overlay.up(at: outside.cgPoint)
        try overlay.stroke(from: snapped.cgPoint, to: inside.cgPoint)
        let badge = try XCTUnwrap(overlay.canvas.displayedSelectedObject)
        guard case .number(_, _, let n, let size) = redirected.kind else { return XCTFail("Expected badge") }
        XCTAssertEqual(badge.kind, .number(center: center, tip: center, number: n, fontSize: size))
        XCTAssertTrue(badge.showsSelectionFrame && badge.endpointHandles.isEmpty && badge.resizeHandles.isEmpty)
        try overlay.key(kVK_ANSI_Z, flags: .command)
        XCTAssertEqual(overlay.canvas.displayedSelectedObject, redirected)
        try overlay.key(kVK_ANSI_Z, flags: [.command, .shift])
        XCTAssertEqual(overlay.canvas.displayedSelectedObject, badge)
        try overlay.click(at: center.cgPoint, count: 2)
        XCTAssertTrue(try XCTUnwrap(overlay.window.firstResponder as? NSTextView).isFieldEditor)
    }

    func testFreehandFrameMovesTheWholeStroke() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        try overlay.select(CGRect(x: 40, y: 50, width: 490, height: 290))
        try overlay.click(at: overlay.button(ToolbarSlot.tool(.freehand).key).center)
        try overlay.down(at: CGPoint(x: 150, y: 140))
        try overlay.drag(to: CGPoint(x: 200, y: 230))
        try overlay.drag(to: CGPoint(x: 300, y: 180))
        try overlay.up(at: CGPoint(x: 300, y: 180))
        var stroke = try XCTUnwrap(overlay.canvas.displayedSelectedObject)
        try overlay.stroke(from: CGPoint(x: 225, y: 140), to: CGPoint(x: 245, y: 150))
        stroke.translate(dx: 20, dy: 10)
        XCTAssertEqual(overlay.canvas.displayedSelectedObject, stroke)
    }

    func testLiveVectorToolsAndHistoryMatchTheReference() throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        try overlay.select(CGRect(x: 35, y: 58, width: 536, height: 321))
        let tools: [AnnotationTool] = [.rect, .ellipse, .line, .arrow, .freehand, .number]
        for (index, tool) in tools.enumerated() {
            let name = ToolbarSlot.tool(tool).key
            try overlay.click(at: overlay.button(name).center)
            let start = CGPoint(x: 90 + index % 3 * 128, y: 120 + index / 3 * 110)
            let end = CGPoint(x: start.x + 72, y: start.y + 52)
            try overlay.down(at: start)
            try overlay.drag(to: end)
            try assertLiveCanvasMatchesReference(overlay, "active \(name)")
            try overlay.up(at: end)
            try assertLiveCanvasMatchesReference(overlay, "committed \(name)")
        }

        try overlay.key(kVK_ANSI_4) // The highlighter can be enabled without a toolbar slot.
        let end = CGPoint(x: 240, y: 190)
        try overlay.down(at: CGPoint(x: 141, y: 141))
        try overlay.drag(to: end)
        try assertLiveCanvasMatchesReference(overlay, "active highlighter over committed ink")
        try overlay.up(at: end)
        let withHighlight = try assertLiveCanvasMatchesReference(overlay, "committed highlighter")
        try overlay.key(kVK_ANSI_Z, flags: .command)
        let withoutHighlight = try assertLiveCanvasMatchesReference(overlay, "undo")
        XCTAssertNotEqual(withHighlight.pixel(at: CGPoint(x: 187, y: 167), in: overlay),
                          withoutHighlight.pixel(at: CGPoint(x: 187, y: 167), in: overlay))
        try overlay.key(kVK_ANSI_Z, flags: [.command, .shift])
        try assertLiveCanvasMatchesReference(overlay, "redo")

        try overlay.down(at: CGPoint(x: 90, y: 148), flags: .command)
        try overlay.drag(to: CGPoint(x: 110, y: 165))
        try assertLiveCanvasMatchesReference(overlay, "move older ink beneath the highlighter")
        try overlay.up(at: CGPoint(x: 110, y: 165))
        try overlay.down(at: CGPoint(x: 172, y: 147))
        try overlay.drag(to: CGPoint(x: 155, y: 162))
        try assertLiveCanvasMatchesReference(overlay, "round a moved corner")
        try overlay.up(at: CGPoint(x: 155, y: 162))
        try overlay.down(at: CGPoint(x: 182, y: 189))
        try overlay.drag(to: CGPoint(x: 206, y: 207))
        try assertLiveCanvasMatchesReference(overlay, "resize rounded ink")
        try overlay.up(at: CGPoint(x: 206, y: 207))
        try assertLiveCanvasMatchesReference(overlay, "commit rounded and resized ink")
    }

    func testLiveLoupeAtBothSourceScalesAndScreenEdges() throws {
        let fixture = try CursorFixture { $0.windowSnap = false; $0.uiScale = .p100 }
        defer { fixture.cleanup() }
        let snapshots = [try fixture.snapshot(), try fixture.colorSnapshot()]
        for theme in [ThemeSetting.light, .dark] {
            fixture.controller.updateConfig { $0.theme = theme }
            for snapshot in snapshots {
                let (session, overlay) = try fixture.start(snapshot: snapshot)
                defer { session.cancelSession() }
                for point in [CGPoint(x: 115, y: 105), CGPoint(x: overlay.canvas.bounds.maxX - 2, y: 2),
                              CGPoint(x: 2, y: overlay.canvas.bounds.maxY - 2)] {
                    try overlay.move(to: point)
                    try assertLiveCanvasMatchesReference(overlay, "\(theme) loupe, source \(snapshot.backingScale)× at \(point)")
                }
            }
        }
    }

    func testLiveToolbarStylesAndPickerRepaintAfterClicks() throws {
        let fixture = try CursorFixture { $0.windowSnap = false; $0.uiScale = .p100; $0.theme = .dark }
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        try overlay.select(CGRect(x: 40, y: 60, width: 530, height: 285))
        let rectTool = try overlay.button(ToolbarSlot.tool(.rect).key).center
        try overlay.move(to: rectTool)
        try assertLiveCanvasMatchesReference(overlay, "hover toolbar")
        try overlay.down(at: rectTool)
        try assertLiveCanvasMatchesReference(overlay, "press toolbar")
        try overlay.up(at: rectTool)
        let fill = try overlay.button(ToolbarSlot.fill.key).center
        try overlay.move(to: fill)
        try assertLiveCanvasMatchesReference(overlay, "hover style control")
        try overlay.click(at: fill)
        XCTAssertTrue(fixture.controller.config.defaultFillEnabled)
        try overlay.click(at: overlay.button("swatch.1").center, count: 2)
        let panel = overlay.canvas.chromeFrame(.picker)
        XCTAssertFalse(panel.isEmpty)
        let picker = ChromePickerGeometry(panel: panel)
        try assertLiveCanvasMatchesReference(overlay, "open color picker")
        let quickColor = picker.quickRects[8].center
        try overlay.move(to: quickColor)
        let toolbar = overlay.canvas.chromeFrame(.toolbar)
        let adjacentGlyph = CGPoint(x: panel.maxX - 4, y: toolbar.minY + 12)
        let before = try assertLiveCanvasMatchesReference(overlay, "hover quick color", exactAt: [adjacentGlyph])
        try overlay.click(at: quickColor)
        XCTAssertEqual(fixture.controller.config.swatchColors[1], ColorPalette.quickColors[8])
        let after = try assertLiveCanvasMatchesReference(overlay, "change quick color", exactAt: [adjacentGlyph])
        XCTAssertEqual(after.pixel(at: adjacentGlyph, in: overlay), before.pixel(at: adjacentGlyph, in: overlay),
                       "Repainting the picker must not alter the adjacent toolbar glyph")

        let hue = picker.hueRect
        let sv = picker.svRect
        for (track, label) in [(hue, "hue"), (sv, "saturation and value")] {
            let previous = fixture.controller.config.swatchColors[1]
            try overlay.down(at: CGPoint(x: track.minX + 12, y: track.midY))
            let end = CGPoint(x: track.maxX - 12, y: track.midY + track.height / 4)
            try overlay.drag(to: end)
            try assertLiveCanvasMatchesReference(overlay, "drag picker \(label)")
            try overlay.up(at: end)
            XCTAssertNotEqual(fixture.controller.config.swatchColors[1], previous)
        }
    }

    @discardableResult
    private func assertLiveCanvasMatchesReference(
        _ overlay: CursorOverlay, _ label: String, exactAt points: [CGPoint] = [],
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> PixelBufferRGBA {
        // Read the host first: cacheDisplay repaints, and could repair a missing live invalidation.
        let live = try overlay.liveCanvasPixels()
        let reference = try overlay.canvasPixels()
        XCTAssertEqual(live.width, reference.width, file: file, line: line)
        XCTAssertEqual(live.height, reference.height, file: file, line: line)
        guard live.width == reference.width, live.height == reference.height, live != reference else { return live }
        for point in points {
            XCTAssertEqual(live.pixel(at: point, in: overlay), reference.pixel(at: point, in: overlay),
                           "\(label) at \(point)", file: file, line: line)
        }
        // The reference blends in a single pass; CA rounds each premultiplied backing
        // store before compositing. Check every channel, allowing just that rounding.
        for i in live.rgba.indices where abs(Int(live.rgba[i]) - Int(reference.rgba[i])) > 3 {
            let x = (i / 4) % live.width, y = (i / 4) / live.width
            XCTFail("\(label) differs at (\(x), \(y)): live \(live.pixel(x: x, y: y)), reference \(reference.pixel(x: x, y: y))",
                    file: file, line: line)
            break
        }
        return live
    }

    func testWindowedPinTransparentGutterUsesWindowServerHitTesting() throws {
        let fixture = try CursorFixture {
            $0.pinAnnotationCoversDesktop = false
            $0.uiScale = .p100
        }
        defer { fixture.cleanup() }
        let pixels = PixelBufferRGBA(width: 24, height: 120, rgba: [UInt8](repeating: 0, count: 24 * 120 * 4))
        let image = try XCTUnwrap(pixels.makeCGImage())
        let manager = fixture.controller.pinManager
        XCTAssertTrue(manager.createPin(cgImage: image, backingScale: 2,
            preferredScreenOriginAppKit: fixture.frame.center, config: fixture.controller.config))
        let pin = try XCTUnwrap(manager.windows.first)
        pin.adjustZoom(delta: -1, anchorInWindow: .zero)
        let pinFrame = pin.window.frame
        let session = fixture.makeSession(.pinAnnotation(pin))
        session.startPinAnnotation()
        let overlay = try fixture.overlay(in: session)
        XCTAssertNotNil(session.renderStandaloneAnnotatedOutputSample())
        let gutter = CGPoint(x: overlay.window.frame.minX + 3, y: pinFrame.midY)
        func panel(_ offset: Int) -> NSPanel {
            let panel = NSPanel(contentRect: CGRect(x: gutter.x - 8, y: gutter.y - 8, width: 16, height: 16),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.backgroundColor = .white
            panel.level = .init(rawValue: overlay.window.level.rawValue + offset)
            panel.orderFrontRegardless()
            panel.display()
            return panel
        }
        let underlying = panel(-1), ceiling = panel(1)
        defer { ceiling.orderOut(nil); underlying.orderOut(nil) }
        overlay.window.display()
        RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        func check() -> Int { NSWindow.windowNumber(at: gutter, belowWindowWithWindowNumber: ceiling.windowNumber) }
        XCTAssertEqual(check(), underlying.windowNumber)
        XCTAssertEqual(NSWindow.windowNumber(at: pinFrame.center, belowWindowWithWindowNumber: ceiling.windowNumber),
                       overlay.window.windowNumber)

    }
}

extension CaptureCursorTests {
    func testNewAndExistingInkDragOnlyRepaintsTheirActiveFootprints() throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        try overlay.select(CGRect(x: 35, y: 60, width: 540, height: 340))
        try seedLayeredAnnotations(overlay)
        for existing in [false, true] {
            let start = existing ? CGPoint(x: 65, y: 107) : CGPoint(x: 320, y: 260)
            try overlay.down(at: start, flags: existing ? .command : [])
            overlay.canvas.displayPendingCanvasLayers()
            var paint: [(CanvasPlane, CGRect)] = []
            overlay.canvas.observeLayerDraw = { paint.append(($0, $1)) }
            defer { overlay.canvas.observeLayerDraw = nil }
            for step in 1...5 {
                let end = CGPoint(x: start.x + 8 + CGFloat(step) * 4, y: start.y + 18)
                paint.removeAll()
                try overlay.drag(to: end)
                overlay.canvas.displayPendingCanvasLayers()
                XCTAssertEqual(paint.map(\.0), [.active], "Only live ink changes when an edit is in flight")
                let dirty = try XCTUnwrap(paint.first?.1)
                // The first point of a new mark also removes the previous object's handles.
                let limit: CGFloat = !existing && step == 1 ? 240 : 120
                XCTAssertLessThan(dirty.width, limit)
                XCTAssertLessThan(dirty.height, 110)
                XCTAssertTrue(dirty.insetBy(dx: -12, dy: -12).contains(end))
            }
            paint.removeAll()
            try overlay.up(at: CGPoint(x: start.x + 28, y: start.y + 18))
            overlay.canvas.displayPendingCanvasLayers()
            XCTAssertEqual(Set(paint.map(\.0)), [.committed, .active])
        }
    }

    func testTwoSpotlightsShareTheSameDimmingWhileEditingAnExistingHole() throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        try overlay.select(CGRect(x: 30, y: 55, width: 550, height: 370))
        try overlay.click(at: overlay.button("tool.glow").center)
        try overlay.stroke(from: CGPoint(x: 160, y: 160), to: CGPoint(x: 265, y: 244))
        try overlay.stroke(from: CGPoint(x: 240, y: 190), to: CGPoint(x: 370, y: 288))
        try overlay.down(at: CGPoint(x: 325, y: 230), flags: .command)
        overlay.canvas.displayPendingCanvasLayers()
        var moves: [(CanvasPlane, CGRect)] = []
        overlay.canvas.observeLayerDraw = { moves.append(($0, $1)) }
        defer { overlay.canvas.observeLayerDraw = nil }
        try overlay.drag(to: CGPoint(x: 345, y: 246))
        let live = try overlay.canvasPixels()
        XCTAssertEqual(moves.map(\.0), [.active])
        XCTAssertLessThan(try XCTUnwrap(moves.first?.1.width), 230)
        try overlay.up(at: CGPoint(x: 345, y: 246))
        let committed = try overlay.canvasPixels()
        XCTAssertTrue(live == committed, "Moving one hole does not double-dim the other hole or change export coverage")
        let scale = CGFloat(live.width) / overlay.canvas.bounds.width
        func gray(_ x: CGFloat, _ y: CGFloat) -> UInt8 {
            live.pixel(x: Int(x * scale), y: Int(y * scale)).g
        }
        XCTAssertEqual(gray(185, 180), 255)
        XCTAssertEqual(gray(320, 245), 255)
        XCTAssertLessThan(gray(115, 195), 140)
    }

    func testCompletedBlurTileDoesNotWakeTheOtherLayers() async throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let session = fixture.makeSession(.normalCapture)
        let worker = DispatchQueue(label: "test.canvas.tile")
        worker.suspend()
        var suspended = true
        defer { if suspended { worker.resume() } }
        session.blurPreviewQueue = worker
        session.startWithSnapshots([try fixture.snapshot()])
        let overlay = try fixture.overlay(in: session)
        try overlay.select(CGRect(x: 35, y: 60, width: 540, height: 340))
        try overlay.click(at: overlay.button("tool.blur").center)
        try overlay.stroke(from: CGPoint(x: 190, y: 170), to: CGPoint(x: 274, y: 211))
        try await Task.sleep(for: .milliseconds(80)) // Finish any initial WindowServer display while the tile is held.
        overlay.canvas.displayPendingCanvasLayers()
        var paint: [(CanvasPlane, CGRect)] = []
        overlay.canvas.observeLayerDraw = { paint.append(($0, $1)) }
        defer { overlay.canvas.observeLayerDraw = nil }
        worker.resume()
        suspended = false
        for _ in 0..<100 where paint.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
            overlay.canvas.displayPendingCanvasLayers()
        }
        XCTAssertFalse(paint.isEmpty)
        for (plane, dirty) in paint {
            XCTAssertEqual(plane, .committed)
            XCTAssertTrue(CGRect(x: 188, y: 168, width: 88, height: 45).contains(dirty), "Tile repaint: \(dirty)")
        }
    }

    func testA1LayeredOverlayRedraw() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ISNIP_RUN_BASELINE_BENCH"] == "1",
                          "Set ISNIP_RUN_BASELINE_BENCH=1 to time real CALayer dirty draws")
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        // Raster timing does not require changing which app owns keyboard focus.
        fixture.probe.appActive = true
        let scale = fixture.screen.backingScaleFactor
        let image = try fixture.image(width: 5120, height: 2880)
        let logical = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        let frame = CGRect(x: fixture.frame.minX, y: fixture.frame.maxY - logical.height,
                           width: logical.width, height: logical.height)
        let snapshot = CapturedScreenSnapshot(screen: fixture.screen, frameInGlobalAppKit: frame,
            frameTopDown: ASRect(x: 0, y: 0, width: frame.width, height: frame.height),
            cgImage: image, backingScale: scale, windowsLocalTopDown: [])
        let (_, overlay) = try fixture.start(snapshot: snapshot)
        var draws: [(CanvasPlane, CGRect)] = []
        defer { overlay.canvas.observeLayerDraw = nil }

        func time(_ scenario: String, plane: CanvasPlane, step: (Int) throws -> Void) throws {
            overlay.canvas.displayPendingCanvasLayers()
            overlay.canvas.observeLayerDraw = { draws.append(($0, $1)) }
            var ms: [Double] = [], eventAndDraw: [Double] = [], pixels = 0, counts: [CanvasPlane: Int] = [:]
            for i in 0..<43 {
                draws.removeAll(keepingCapacity: true)
                let start = DispatchTime.now().uptimeNanoseconds
                try step(i)
                let deferred = draws.isEmpty
                let drawStart = DispatchTime.now().uptimeNanoseconds
                overlay.canvas.displayPendingCanvasLayers()
                let end = DispatchTime.now().uptimeNanoseconds
                if i < 3 { continue }
                XCTAssertTrue(deferred, "The pointer handler should schedule, not perform, the raster")
                ms.append(Double(end - drawStart) / 1_000_000)
                eventAndDraw.append(Double(end - start) / 1_000_000)
                for (kind, rect) in draws {
                    counts[kind, default: 0] += 1
                    pixels = max(pixels, Int(ceil(rect.width * scale) * ceil(rect.height * scale)))
                }
            }
            XCTAssertEqual(counts, [plane: 40])
            XCTAssertLessThan(pixels, 5120 * 2880 / 8)
            ms.sort()
            let mean = ms.reduce(0, +) / Double(ms.count)
            let combined = eventAndDraw.reduce(0, +) / Double(eventAndDraw.count)
            eventAndDraw.sort()
            let timings = String(format: "draw_mean_ms=%.3f draw_p50_ms=%.3f draw_p95_ms=%.3f event_and_draw_mean_ms=%.3f event_p50_ms=%.3f event_p95_ms=%.3f stage0_speedup=%.2f",
                                 mean, ms[20], ms[38], combined, eventAndDraw[20], eventAndDraw[38], 37.515 / mean)
            let countsReport = [CanvasPlane.backing, .mask, .committed, .active, .chrome].map { "\($0.rawValue):\(counts[$0, default: 0])" }
            print("[A1-layered] \(scenario) \(timings) max_dirty_pixels=\(pixels) draws=\(countsReport.joined(separator: ","))")
        }

        try time("magnifier", plane: .chrome) { i in
            try overlay.move(to: CGPoint(x: 220 + i % 2 * 4, y: 200))
        }
        try overlay.select(CGRect(x: 35, y: 60, width: 540, height: 340))
        try seedLayeredAnnotations(overlay)
        let trash = try overlay.button("file.cancel").center
        try time("toolbar-hover", plane: .chrome) { i in
            try overlay.move(to: i.isMultiple(of: 2) ? trash : CGPoint(x: 120, y: 30))
        }

        let start = CGPoint(x: 320, y: 260)
        try overlay.down(at: start)
        try time("active-ink", plane: .active) { i in
            try overlay.drag(to: CGPoint(x: start.x + 75 + CGFloat(i % 2) * 4, y: start.y + 50))
        }
        try overlay.up(at: CGPoint(x: start.x + 75, y: start.y + 50))
    }

    func testS25LiveMagnifierFrames() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ISNIP_REPORT_LOUPE_PARITY"] == "1", "Opt-in full layer snapshot")
        let fixture = try CursorFixture { $0.windowSnap = false; $0.theme = .light }
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start(snapshot: fixture.colorSnapshot())
        let layer = try XCTUnwrap(overlay.canvas.layer)
        let scale = layer.contentsScale
        overlay.canvas.displayPendingCanvasLayers()
        var paints: [CanvasPlane] = []
        overlay.canvas.observeLayerDraw = { plane, _ in paints.append(plane) }
        defer { overlay.canvas.observeLayerDraw = nil }
        for i in 0..<32 {
            let point = CGPoint(x: 6 + i * 223 % (Int(layer.bounds.width) - 12), y: 5 + i * 131 % (Int(layer.bounds.height) - 10))
            paints.removeAll()
            try overlay.move(to: point)
            overlay.canvas.displayPendingCanvasLayers()
            XCTAssertEqual(paints, [.chrome])
            let ctx = try XCTUnwrap(CGContext(data: nil, width: Int(layer.bounds.width * scale), height: Int(layer.bounds.height * scale),
                                              bitsPerComponent: 8, bytesPerRow: 0, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.scaleBy(x: scale, y: scale)
            layer.render(in: ctx)
            let raw = try XCTUnwrap(ctx.makeImage()?.dataProvider?.data) as Data
            print("[3B-01 live] \(scale)x \(i) \(SHA256.hash(data: raw))")
        }
    }

    func testS25CopyPreparationTiming() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ISNIP_RUN_BASELINE_BENCH"] == "1", "Opt-in Release timings")
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let snapshot = try fixture.colorSnapshot()
        let fixed = try fixture.image(width: 640, height: 400)
        for scenario in ["empty", "blur", "inline-edit", "fixed-image", "toolbar-click"] {
            var runs: [[String: Double]] = []
            for sample in 0..<23 {
                try autoreleasepool {
                    let session: CaptureSessionCoordinator, overlay: CursorOverlay
                    if scenario == "fixed-image" {
                        session = fixture.makeSession(.standaloneImageEdit(fixed, 2, fixture.screen))
                        session.startStandaloneImageEdit(cgImage: fixed, backingScale: 2, screen: fixture.screen)
                        overlay = try fixture.overlay(in: session)
                    } else {
                        (session, overlay) = try fixture.start(snapshot: snapshot)
                        try overlay.select(CGRect(x: 45, y: 60, width: 560, height: 390))
                    }
                    if scenario == "blur" {
                        try overlay.click(at: overlay.button("tool.blur").center)
                        try overlay.stroke(from: CGPoint(x: 70, y: 95), to: CGPoint(x: 553, y: 411))
                    }
                    if scenario == "inline-edit" {
                        try overlay.click(at: overlay.button("tool.text").center)
                        try overlay.down(at: CGPoint(x: 320, y: 248))
                        let editor = try XCTUnwrap(overlay.window.firstResponder as? NSTextView)
                        editor.insertText("Uncommitted text", replacementRange: editor.selectedRange())
                    }

                    let key = try overlay.keyEvent(kVK_Return, type: .keyDown, characters: "\r")
                    let button = try overlay.button(ToolbarSlot.copy.key).center
                    let click = scenario == "toolbar-click" || scenario == "inline-edit"
                    if click { try overlay.down(at: button) }
                    overlay.canvas.displayPendingCanvasLayers()
                    var steps: [(CaptureSessionCoordinator.CopyStep, UInt64)] = []
                    session.observeCopyStep = { steps.append(($0, DispatchTime.now().uptimeNanoseconds)) }
                    var publishes = 0
                    session.onCompleteCopy = { [weak session] _, _ in
                        XCTAssertEqual(session?.hasVisibleWindows, false)
                        publishes += 1
                    }
                    defer {
                        session.observeCopyStep = nil
                        session.onCompleteCopy = nil
                    }
                    let start = DispatchTime.now().uptimeNanoseconds
                    if click { try overlay.up(at: button) }
                    else { overlay.canvas.keyDown(with: key) }
                    let end = DispatchTime.now().uptimeNanoseconds
                    XCTAssertEqual(publishes, 1, scenario)
                    XCTAssertEqual(steps.last?.0, .publicationReturned)
                    let timestamps = Dictionary(uniqueKeysWithValues: steps)
                    let preparing = try XCTUnwrap(timestamps[.preparing])
                    let committed = try XCTUnwrap(timestamps[.committedEditors])
                    let cropped = try XCTUnwrap(timestamps[.cropped])
                    let baked = timestamps[.baked] ?? cropped
                    let prepared = try XCTUnwrap(timestamps[.prepared])
                    let closed = try XCTUnwrap(timestamps[.overlayClosed])
                    let receipt = try XCTUnwrap(timestamps[.publicationReturned])
                    let durations = ["editors": committed - preparing, "crop": cropped - committed, "bake": baked - cropped,
                                     "handoff": prepared - baked, "prep": prepared - preparing, "close": closed - prepared,
                                     "callback": receipt - closed, "event": end - start]
                    if sample >= 3 { runs.append(durations.mapValues { Double($0) / 1_000_000 }) }
                }
            }
            let summary = ["editors", "crop", "bake", "handoff", "prep", "close", "callback", "event"].map { stage in
                let ordered = runs.compactMap { $0[stage] }.sorted()
                return String(format: "%@_p50/p95=%.3f/%.3f", stage, ordered[10], ordered[18])
            }
            print("[3B-04] \(scenario) \(summary.joined(separator: " ")) ms")
        }
    }

    func testLiveLayerTreeAlignsMaskAndCommittedAnnotationsWithSnapshot() throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let (session1, overlay) = try fixture.start()
        // Asymmetric top-band selection so any vertical mirror is disjoint from the real box.
        let selection = CGRect(x: 40, y: 40, width: 320, height: 150)
        try overlay.select(selection)
        try overlay.click(at: overlay.button("tool.number").center)
        try overlay.click(at: CGPoint(x: 120, y: 115))
        overlay.canvas.displayPendingCanvasLayers()

        let host = try XCTUnwrap(overlay.canvas.layer)
        XCTAssertTrue(host.contentsAreFlipped())
        func assertAllSublayersFlipped(_ layer: CALayer) {
            XCTAssertTrue(layer.contentsAreFlipped(), "Layer \(type(of: layer)) must stay top-down under flipped NSView")
            if let mask = layer.mask { assertAllSublayersFlipped(mask) }
            for child in layer.sublayers ?? [] { assertAllSublayersFlipped(child) }
        }
        assertAllSublayersFlipped(host)

        let bounds = overlay.canvas.bounds
        let width = Int(bounds.width), height = Int(bounds.height)
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: cs, bitmapInfo: bitmapInfo))
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        host.render(in: ctx)
        let live = try XCTUnwrap(PixelBufferRGBA(cgImage: XCTUnwrap(ctx.makeImage())))

        // Inside selection (away from badge) must be bright white desktop; vertically mirrored spot must stay dimmed.
        let inside = live.pixel(x: 280, y: 115)
        let mirrored = live.pixel(x: 280, y: height - 115)
        XCTAssertGreaterThan(inside.r, 240, "Selection interior must not be dimmed")
        XCTAssertLessThan(mirrored.r, 170, "Mirrored bottom area must remain dimmed (no duplicate cutout)")

        // Committed number badge at (120, 115) must remain visible in the live CALayer tree after mouse-up.
        var redBadgePixels = 0
        for y in 95...135 {
            for x in 100...140 {
                let p = live.pixel(x: x, y: y)
                if p.r > 180 && p.g < 90 && p.b < 90 { redBadgePixels += 1 }
            }
        }
        XCTAssertGreaterThan(redBadgePixels, 100, "Committed annotation must stay visible inside selection on live layer tree")

        // Also test bottom-half selection + committed annotation + spotlight mask (underpaintMask / committedMask).
        session1.cancelSession()
        let (_, overlay2) = try fixture.start()
        let bounds2 = overlay2.canvas.bounds
        let bottomSelection = CGRect(x: 40, y: bounds2.height - 190, width: 320, height: 150)
        try overlay2.select(bottomSelection)
        try overlay2.click(at: overlay2.button("tool.number").center)
        let bottomBadge = CGPoint(x: 120, y: bottomSelection.midY)
        try overlay2.click(at: bottomBadge)
        try overlay2.click(at: overlay2.button("tool.glow").center)
        try overlay2.stroke(from: CGPoint(x: 200, y: bottomSelection.minY + 30),
                            to: CGPoint(x: 310, y: bottomSelection.minY + 110))
        overlay2.canvas.displayPendingCanvasLayers()
        let host2 = try XCTUnwrap(overlay2.canvas.layer)
        assertAllSublayersFlipped(host2)

        let w2 = Int(bounds2.width), h2 = Int(bounds2.height)
        let ctx2 = try XCTUnwrap(CGContext(data: nil, width: w2, height: h2, bitsPerComponent: 8,
                                           bytesPerRow: w2 * 4, space: cs, bitmapInfo: bitmapInfo))
        ctx2.translateBy(x: 0, y: CGFloat(h2))
        ctx2.scaleBy(x: 1, y: -1)
        host2.render(in: ctx2)
        let live2 = try XCTUnwrap(PixelBufferRGBA(cgImage: XCTUnwrap(ctx2.makeImage())))
        let topMirrored = live2.pixel(x: 255, y: Int(bounds2.height - bottomBadge.y))
        XCTAssertLessThan(topMirrored.r, 170, "Top mirrored area must stay dimmed when selecting bottom half")
        var bottomRed = 0
        let by = Int(bottomBadge.y)
        for y in (by - 20)...(by + 20) {
            for x in 100...140 {
                let p = live2.pixel(x: x, y: y)
                if p.r > 180 && p.g < 90 && p.b < 90 { bottomRed += 1 }
            }
        }
        XCTAssertGreaterThan(bottomRed, 100, "Bottom-half committed annotation must stay in bottom half, not jump to top")
    }

    func testLiveLayerTreeSuppressesImplicitAnimationsOnCommittedResizeAndToolClicks() throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        let selection = CGRect(x: 40, y: 40, width: 340, height: 220)
        try overlay.select(selection)
        let host = try XCTUnwrap(overlay.canvas.layer)

        func walk(_ layer: CALayer, _ visit: (CALayer) -> Void) {
            visit(layer)
            if let mask = layer.mask { walk(mask, visit) }
            for child in layer.sublayers ?? [] { walk(child, visit) }
        }

        // Simulate AppKit's outer implicit CATransaction (disableActions == false) so deferred
        // CALayer.display() runs during outer commit, exactly as it does during real user clicks.
        func inEventTransaction(_ body: () throws -> Void) throws {
            CATransaction.begin()
            defer {
                CATransaction.commit()
                CATransaction.flush()
            }
            try body()
        }

        try inEventTransaction { try overlay.click(at: overlay.button("tool.number").center) }
        try inEventTransaction { try overlay.click(at: CGPoint(x: 100, y: 100)) }
        try inEventTransaction { try overlay.click(at: CGPoint(x: 310, y: 210)) }
        try inEventTransaction { try overlay.click(at: overlay.button("tool.blur").center) }
        try inEventTransaction { try overlay.stroke(from: CGPoint(x: 140, y: 120), to: CGPoint(x: 240, y: 180)) }

        walk(host) { layer in
            if layer !== host {
                for key in ["contents", "bounds", "position", "hidden", "path", "mask"] {
                    XCTAssertNil(layer.action(forKey: key),
                                 "Manual overlay sublayer \(type(of: layer)) must suppress implicit '\(key)' animation")
                }
            }
            XCTAssertEqual(layer.animationKeys() ?? [], [],
                           "Layer \(type(of: layer)) must not attach implicit animations on annotation/tool redraws")
        }
    }

    func testBlurDragKeepsSourceUntilAsyncCommittedTileWithoutLayerAnimations() async throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let worker = DispatchQueue(label: "test.blur-drag-worker")
        let (overlay, source) = try startBlurCapture(fixture, worker: worker)
        let scale = fixture.screen.backingScaleFactor
        // Keep the real underpaint mask installed while the committed footprint grows.
        try overlay.key(kVK_ANSI_4)
        try overlay.stroke(from: CGPoint(x: 66, y: 219), to: CGPoint(x: 85, y: 241))
        let raw = try checkedCanvasFrame(overlay, "select number") { try overlay.click(at: overlay.button("tool.number").center) }
        let first = CGPoint(x: 100.25, y: 100.25), second = CGPoint(x: 305.25, y: 213.25)
        let badgeAreas = [first, second].map {
            blurPixelRect(CGRect(x: $0.x - 20, y: $0.y - 20, width: 40, height: 40), scale: scale)
        }
        var footprints: [CGRect] = []
        overlay.canvas.observeLayerDraw = { if $0 == .committed { footprints.append($1) } }
        defer { overlay.canvas.observeLayerDraw = nil }
        _ = try checkedCanvasFrame(overlay, "first badge committed") { try overlay.click(at: first) }
        let originalFootprint = try XCTUnwrap(footprints.last)
        let beforeResize = try checkedCanvasFrame(overlay, "second badge mouseDown") { try overlay.down(at: second) }
        footprints.removeAll()
        let afterResize = try checkedCanvasFrame(overlay, "second badge committed") { try overlay.up(at: second) }
        XCTAssertGreaterThan(try XCTUnwrap(footprints.last).width, originalFootprint.width)
        let badgeCenter = blurPixelRect(CGRect(x: first.x - 8, y: first.y - 8, width: 16, height: 16), scale: scale)
        XCTAssertTrue(afterResize.cropped(to: badgeCenter) == beforeResize.cropped(to: badgeCenter),
                      "Expanding the committed layer must not stretch the first badge")
        overlay.canvas.observeLayerDraw = nil
        let blank = CGPoint(x: 270, y: 115)
        let beforeDrag = try checkedCanvasFrame(overlay, "select blur and deselect badges") {
            try overlay.click(at: overlay.button("tool.blur").center)
            try overlay.click(at: blank)
        }
        for area in badgeAreas {
            XCTAssertTrue(beforeDrag.cropped(to: area) != raw.cropped(to: area), "Both committed badges must be visible")
        }

        let start = CGPoint(x: 135, y: 105), end = CGPoint(x: 240, y: 190)
        let box = ASRect.between(ASPoint(start), ASPoint(end)).cgRect
        let interior = blurPixelRect(CGRect(x: 153, y: 125, width: 44, height: 23), scale: scale)
        let unblurred = try XCTUnwrap(source.cropped(to: interior))
        XCTAssertTrue(beforeDrag.cropped(to: interior) == unblurred)
        try overlay.down(at: start)
        for (index, point) in [CGPoint(x: 216, y: 164), CGPoint(x: 228, y: 177), end].enumerated() {
            let step = "blur drag \(index + 1)"
            let dragging = try await heldBlurFrame(overlay, worker: worker, to: point, step: step)
            XCTAssertTrue(dragging.cropped(to: interior) == unblurred, "\(step): an idle, unblocked worker must leave the source intact")
            for gizmo in [
                CGRect(x: start.x + 12, y: start.y - 1, width: 24, height: 2), // dashed top edge
                CGRect(x: start.x - 4, y: start.y - 4, width: 4, height: 4) // top-left handle outside the edge
            ] {
                let patch = try XCTUnwrap(dragging.cropped(to: blurPixelRect(gizmo, scale: scale)))
                XCTAssertTrue(stride(from: 0, to: patch.rgba.count, by: 4).contains { patch.rgba[$0 + 2] > patch.rgba[$0] },
                              "\(step): the blue frame and handle must still be painted")
            }
        }
        let released: PixelBufferRGBA
        do {
            worker.suspend()
            defer { worker.resume() }
            released = try checkedCanvasFrame(overlay, "blur mouseUp") { try overlay.up(at: end) }
            XCTAssertTrue(released.cropped(to: interior) == unblurred, "Mouse-up must not render blur synchronously")
        }

        await drainBlurWorker(worker)
        let blurred = try checkedCanvasFrame(overlay, "committed tile delivered")
        let area = blurPixelRect(box, scale: scale)
        let expected = try referenceBlur(source, area: area, pointRadius: fixture.controller.config.defaultBlurRadius, scale: scale)
        let localInterior = PixelRect(x: interior.x - area.x, y: interior.y - area.y, width: interior.width, height: interior.height)
        XCTAssertTrue(blurred.cropped(to: interior) == expected.cropped(to: localInterior), "The first delivered frame must match BoxBlurEngine")
        assertPixelsOutsideBlur(area, in: blurred, match: released)

        // Remove just the editing gizmos so even the blur's edge pixels can be compared.
        let committed = try checkedCanvasFrame(overlay, "deselect blur") { try overlay.click(at: blank) }
        XCTAssertTrue(committed.cropped(to: area) == expected, "The entire committed box must match BoxBlurEngine")
        let undone = try checkedCanvasFrame(overlay, "undo blur") { try overlay.key(kVK_ANSI_Z, flags: .command) }
        XCTAssertTrue(undone.cropped(to: area) == source.cropped(to: area), "Undo must restore the source")
    }

    func testExistingBlurMoveResizeAndRoundCornerKeepSourceAndOtherCommittedBlur() async throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let worker = DispatchQueue(label: "test.blur-edit-worker")
        let (overlay, source) = try startBlurCapture(fixture, worker: worker)
        let scale = fixture.screen.backingScaleFactor
        let interior = blurPixelRect(CGRect(x: 163, y: 127, width: 39, height: 22), scale: scale)
        let unblurred = try XCTUnwrap(source.cropped(to: interior))
        let start = CGPoint(x: 135, y: 105), end = CGPoint(x: 233, y: 187)
        _ = try checkedCanvasFrame(overlay, "first blur committed") { try overlay.stroke(from: start, to: end) }
        await drainBlurWorker(worker)
        let firstBlur = try checkedCanvasFrame(overlay, "first tile delivered")
        XCTAssertTrue(firstBlur.cropped(to: interior) != unblurred, "The object being picked up must start out blurred")

        let otherStart = CGPoint(x: 158, y: 164), otherEnd = CGPoint(x: 242, y: 232)
        let overlap = blurPixelRect(CGRect(x: 171, y: 172, width: 31, height: 8), scale: scale)
        let pickup = CGPoint(x: 183, y: 133)
        let firstMove = CGPoint(x: 187, y: 135)
        let firstDelivery = expectation(description: "The already queued tile for the other blur was delivered")
        let allowReplacement = DispatchSemaphore(value: 0)
        let otherBlur: PixelBufferRGBA
        do {
            defer { allowReplacement.signal() }
            do {
                worker.suspend()
                defer { worker.resume() }
                _ = try checkedCanvasFrame(overlay, "second blur committed") { try overlay.stroke(from: otherStart, to: otherEnd) }
                let moving = try checkedCanvasFrame(overlay, "first blur moved over the second") {
                    try overlay.down(at: pickup, flags: .command)
                    XCTAssertEqual(NSCursor.current, .closedHand)
                    try overlay.drag(to: firstMove)
                }
                XCTAssertTrue(moving.cropped(to: overlap) == source.cropped(to: overlap), "The other tile must still be pending")
                // If picking up the first blur cancels the other tile, a replacement cannot hide it here.
                worker.async {
                    DispatchQueue.main.async { firstDelivery.fulfill() }
                    _ = allowReplacement.wait(timeout: .now() + 3)
                }
            }
            await fulfillment(of: [firstDelivery], timeout: 3)
            let moving = try checkedCanvasFrame(overlay, "other tile delivered under the active patch")
            XCTAssertTrue(moving.cropped(to: interior) == unblurred)
            otherBlur = try XCTUnwrap(moving.cropped(to: overlap))
            XCTAssertTrue(otherBlur != source.cropped(to: overlap), "The active patch must show the other tile on its first delivery")
        }

        func checkHeld(_ points: [CGPoint], step: String) async throws {
            for point in points {
                let dragging = try await heldBlurFrame(overlay, worker: worker, to: point, step: step)
                XCTAssertTrue(dragging.cropped(to: interior) == unblurred, "\(step): the edited blur must leave the source intact")
                XCTAssertTrue(dragging.cropped(to: overlap) == otherBlur, "\(step): the upper committed blur must keep every pixel")
            }
            _ = try checkedCanvasFrame(overlay, "\(step) mouseUp") { try overlay.up(at: XCTUnwrap(points.last)) }
            await drainBlurWorker(worker)
            let committed = try checkedCanvasFrame(overlay, "\(step) committed")
            XCTAssertTrue(committed.cropped(to: interior) != unblurred, "\(step): the edited blur must return on mouse-up")
            XCTAssertTrue(committed.cropped(to: overlap) == otherBlur, "\(step): the upper committed blur must stay intact")
        }

        let lastMove = CGPoint(x: 195, y: 141)
        try await checkHeld([CGPoint(x: 192, y: 139), lastMove], step: "move")
        let movedEnd = CGPoint(x: end.x + lastMove.x - pickup.x, y: end.y + lastMove.y - pickup.y)
        try overlay.down(at: movedEnd)
        assertResizeCursor(NSCursor.current)
        let resizedEnd = CGPoint(x: 258, y: 205)
        try await checkHeld([CGPoint(x: 251, y: 199), resizedEnd], step: "resize")
        let top = start.y + lastMove.y - pickup.y
        let cornerHandle = CGPoint(x: resizedEnd.x - 10, y: top + 10)
        try overlay.down(at: cornerHandle)
        XCTAssertEqual(NSCursor.current, .pointingHand, "The radius handle, not a resize knot, must own the edit")
        try await checkHeld([CGPoint(x: resizedEnd.x - 23, y: top + 23), CGPoint(x: resizedEnd.x - 36, y: top + 36)],
                            step: "corner radius")
    }

    func testNewPinBlurKeepsSourceDuringDragAndWhileWaitingForCommittedTile() async throws {
        let fixture = try CursorFixture { $0.pinAnnotationCoversDesktop = false; $0.pinBorder = false }
        defer { fixture.cleanup() }
        let worker = DispatchQueue(label: "test.pin-blur-worker")
        let scale = fixture.screen.backingScaleFactor
        let source = blurTestSource(size: CGSize(width: 260, height: 190), scale: scale)
        let image = try XCTUnwrap(source.makeCGImage())
        let manager = fixture.controller.pinManager
        XCTAssertTrue(manager.createPin(cgImage: image, backingScale: scale,
                                        preferredScreenOriginAppKit: fixture.frame.center, config: fixture.controller.config))
        let pin = try XCTUnwrap(manager.windows.first)
        let session = fixture.makeSession(.pinAnnotation(pin))
        session.blurPreviewQueue = worker
        session.startPinAnnotation()
        let overlay = try fixture.overlay(in: session)
        let selection = try XCTUnwrap(overlay.canvas.selection)
        let origin = CGPoint(x: selection.minX, y: selection.minY)
        let start = CGPoint(x: origin.x + 65, y: origin.y + 42), end = CGPoint(x: start.x + 103, y: start.y + 90)
        let interior = blurPixelRect(CGRect(x: start.x + 18, y: start.y + 18, width: 42, height: 24), scale: scale)
        let raw = try checkedCanvasFrame(overlay, "select pin blur") { try overlay.click(at: overlay.button("tool.blur").center) }
        let unblurred = try XCTUnwrap(raw.cropped(to: interior))
        try overlay.down(at: start)
        for (index, point) in [CGPoint(x: end.x - 20, y: end.y - 18), CGPoint(x: end.x - 10, y: end.y - 9), end].enumerated() {
            let step = "pin blur drag \(index + 1)"
            let dragging = try await heldBlurFrame(overlay, worker: worker, to: point, step: step)
            XCTAssertTrue(dragging.cropped(to: interior) == unblurred, "\(step): the pin must show source pixels, never a tile or a cover")
        }
        let released: PixelBufferRGBA
        do {
            worker.suspend()
            defer { worker.resume() }
            released = try checkedCanvasFrame(overlay, "pin blur mouseUp with tile pending") { try overlay.up(at: end) }
            XCTAssertTrue(released.cropped(to: interior) == unblurred, "A new pin blur must not flash the entry-state cover")
        }
        await drainBlurWorker(worker)
        let blurred = try checkedCanvasFrame(overlay, "pin tile delivered")
        let box = ASRect.between(ASPoint(start), ASPoint(end)).cgRect
        let area = blurPixelRect(box, scale: scale)
        let sourceArea = blurPixelRect(box.offsetBy(dx: -origin.x, dy: -origin.y), scale: scale)
        let expected = try referenceBlur(source, area: sourceArea, pointRadius: fixture.controller.config.defaultBlurRadius, scale: scale)
        let localInterior = PixelRect(x: interior.x - area.x, y: interior.y - area.y, width: interior.width, height: interior.height)
        XCTAssertTrue(blurred.cropped(to: interior) == expected.cropped(to: localInterior), "The released pin must get the reference blur")
        assertPixelsOutsideBlur(area, in: blurred, match: released)
    }

    private func startBlurCapture(_ fixture: CursorFixture, worker: DispatchQueue) throws -> (CursorOverlay, PixelBufferRGBA) {
        let scale = fixture.screen.backingScaleFactor
        let source = blurTestSource(size: fixture.frame.size, scale: scale)
        let snapshot = CapturedScreenSnapshot(
            screen: fixture.screen, frameInGlobalAppKit: fixture.frame,
            frameTopDown: ASRect(x: 0, y: 0, width: fixture.frame.width, height: fixture.frame.height),
            cgImage: try XCTUnwrap(source.makeCGImage()), backingScale: scale, windowsLocalTopDown: []
        )
        let session = fixture.makeSession(.normalCapture)
        session.blurPreviewQueue = worker
        session.startWithSnapshots([snapshot])
        let overlay = try fixture.overlay(in: session)
        try overlay.select(CGRect(x: 40, y: 40, width: 320, height: 220))
        try overlay.click(at: overlay.button("tool.blur").center)
        return (overlay, source)
    }

    private func blurTestSource(size: CGSize, scale: CGFloat) -> PixelBufferRGBA {
        let width = Int(size.width * scale), height = Int(size.height * scale), block = Int(12 * scale)
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width where (x / block + y / block).isMultiple(of: 2) {
                let offset = (y * width + x) * 4
                rgba[offset] = 0; rgba[offset + 1] = 0; rgba[offset + 2] = 0
            }
        }
        return PixelBufferRGBA(width: width, height: height, rgba: rgba)
    }

    private func checkedCanvasFrame(_ overlay: CursorOverlay, _ step: String, _ event: () throws -> Void = {}) throws -> PixelBufferRGBA {
        let host = try XCTUnwrap(overlay.canvas.layer)
        func checkAnimations(_ layer: CALayer) {
            XCTAssertEqual(layer.animationKeys() ?? [], [], "\(step): \(type(of: layer)) must not animate")
            if let mask = layer.mask { checkAnimations(mask) }
            for child in layer.sublayers ?? [] { checkAnimations(child) }
        }

        // Display in AppKit's outer transaction, with implicit actions still enabled.
        CATransaction.begin()
        CATransaction.setDisableActions(false)
        defer {
            CATransaction.commit()
            CATransaction.flush()
            checkAnimations(host)
        }
        try event()
        let frame = try overlay.liveCanvasPixels()
        checkAnimations(host)
        return frame
    }

    private func heldBlurFrame(_ overlay: CursorOverlay, worker: DispatchQueue, to point: CGPoint, step: String) async throws -> PixelBufferRGBA {
        // Display first so any erroneously requested tile is queued before the marker.
        _ = try checkedCanvasFrame(overlay, step) { try overlay.drag(to: point) }
        await drainBlurWorker(worker)
        return try checkedCanvasFrame(overlay, "\(step), worker drained before mouseUp")
    }

    private func drainBlurWorker(_ worker: DispatchQueue) async {
        // These boxes fit a single tile. The marker follows both the render and its main-queue delivery.
        let drained = expectation(description: "Blur worker and main-queue delivery drained")
        worker.async { DispatchQueue.main.async { drained.fulfill() } }
        await fulfillment(of: [drained], timeout: 3)
    }

    private func blurPixelRect(_ rect: CGRect, scale: CGFloat) -> PixelRect {
        let bounds = rect.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        return PixelRect(x: Int(bounds.minX), y: Int(bounds.minY), width: Int(bounds.width), height: Int(bounds.height))
    }

    private func referenceBlur(_ source: PixelBufferRGBA, area: PixelRect, pointRadius: Double, scale: CGFloat) throws -> PixelBufferRGBA {
        let radius = Int((pointRadius * max(1, scale * 0.65)).rounded())
        return BoxBlurEngine.blur(try XCTUnwrap(source.cropped(to: area)), radius: radius)
    }

    private func assertPixelsOutsideBlur(_ area: PixelRect, in frame: PixelBufferRGBA, match before: PixelBufferRGBA) {
        for rect in [
            PixelRect(x: 0, y: 0, width: frame.width, height: area.y),
            PixelRect(x: 0, y: area.maxY, width: frame.width, height: frame.height - area.maxY),
            PixelRect(x: 0, y: area.y, width: area.x, height: area.height),
            PixelRect(x: area.maxX, y: area.y, width: frame.width - area.maxX, height: area.height)
        ] {
            XCTAssertTrue(frame.cropped(to: rect) == before.cropped(to: rect), "Tile delivery must not change any pixel outside the blur: \(rect)")
        }
    }

    private func seedLayeredAnnotations(_ overlay: CursorOverlay) throws {
        try overlay.click(at: overlay.button("tool.rect").center)
        for i in 0..<24 {
            let x = 65 + (i % 8) * 59
            let y = 95 + (i / 8) * 50
            try overlay.stroke(from: CGPoint(x: x, y: y), to: CGPoint(x: x + 26, y: y + 22))
        }
        overlay.canvas.displayPendingCanvasLayers()
    }

    func testNewAnnotationsClampShiftSnapAndEdgeNumberBadgeInsideSelection() throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        let sel = CGRect(x: 100, y: 100, width: 200, height: 150) // [100..300] x [100..250]
        try overlay.select(sel)

        // Shift-constrained square started near right edge must stay a true square inside selection.
        try overlay.click(at: overlay.button("tool.rect").center)
        try overlay.down(at: CGPoint(x: 270, y: 140), flags: .shift)
        try overlay.drag(to: CGPoint(x: 295, y: 240), flags: .shift)
        try overlay.up(at: CGPoint(x: 295, y: 240), flags: .shift)
        let sqBox = try XCTUnwrap(overlay.canvas.documentObjects.last?.boundingBox)
        XCTAssertLessThanOrEqual(sqBox.maxX, 300.0 + 1e-6)
        XCTAssertLessThanOrEqual(sqBox.maxY, 250.0 + 1e-6)
        XCTAssertEqual(sqBox.width, sqBox.height, accuracy: 1e-6)
        XCTAssertEqual(sqBox.width, 30.0, accuracy: 1e-6)

        // Shift-constrained 45-degree arrow dragged past right wall must preserve true 45 degrees (not skew to 90).
        try overlay.click(at: overlay.button("tool.arrow").center)
        try overlay.down(at: CGPoint(x: 280, y: 170), flags: .shift)
        try overlay.drag(to: CGPoint(x: 360, y: 250), flags: .shift)
        try overlay.up(at: CGPoint(x: 360, y: 250), flags: .shift)
        let diagArrow = try XCTUnwrap(overlay.canvas.documentObjects.last)
        guard case .arrow(let aFrom, let aC1, let aC2, let aTo) = diagArrow.kind else {
            return XCTFail("Expected arrow")
        }
        for pt in [aFrom, aC1, aC2, aTo] {
            XCTAssertTrue(ASRect(x: 100, y: 100, width: 200, height: 150).contains(pt), "Arrow point \(pt) escaped selection")
        }
        XCTAssertEqual(aTo.x, 300.0, accuracy: 1e-6)
        XCTAssertEqual(aTo.y, 190.0, accuracy: 1e-6)
        XCTAssertEqual(aTo.x - aFrom.x, aTo.y - aFrom.y, accuracy: 1e-6)

        // Shallow-angle (~11 deg) Shift arrow dragged past right wall must snap to 0-degree horizontal, not 45/90.
        try overlay.down(at: CGPoint(x: 270, y: 175), flags: .shift)
        try overlay.drag(to: CGPoint(x: 420, y: 205), flags: .shift)
        try overlay.up(at: CGPoint(x: 420, y: 205), flags: .shift)
        let horizArrow = try XCTUnwrap(overlay.canvas.documentObjects.last)
        guard case .arrow(_, _, _, let hTo) = horizArrow.kind else {
            return XCTFail("Expected horizontal arrow")
        }
        XCTAssertEqual(hTo.x, 300.0, accuracy: 1e-6)
        XCTAssertEqual(hTo.y, 175.0, accuracy: 1e-6)

        // Edge-clicked number badge (just inside the selection border band, closer than badgeRadius to wall)
        // must inset its center by badgeRadius so the circle is never sliced.
        try overlay.click(at: overlay.button("tool.number").center)
        try overlay.click(at: CGPoint(x: 292, y: 130))
        let numObj = try XCTUnwrap(overlay.canvas.documentObjects.last)
        guard case .number(let center, _, let n, let fontSize) = numObj.kind else {
            return XCTFail("Expected number badge")
        }
        let r = AnnotationKind.badgeRadius(fontSize: fontSize, number: n)
        XCTAssertGreaterThan(r, 8.0)
        XCTAssertEqual(center.x, 300.0 - r, accuracy: 1e-6)
        XCTAssertLessThanOrEqual(center.x + r, 300.0 + 1e-6)
        XCTAssertGreaterThanOrEqual(center.y - r, 100.0 - 1e-6)
        XCTAssertLessThanOrEqual(numObj.boundingBox.maxX, 300.0 + 1e-6)
        XCTAssertGreaterThanOrEqual(numObj.boundingBox.minY, 100.0 - 1e-6)

        // Narrow selection (width 24 < 2*r ~ 31.2) centers the number badge on the narrow axis.
        let (narrowSession, narrowOverlay) = try fixture.start()
        defer { narrowSession.cancelSession() }
        try narrowOverlay.select(CGRect(x: 100, y: 100, width: 24, height: 140))
        try narrowOverlay.click(at: narrowOverlay.button("tool.number").center)
        try narrowOverlay.click(at: CGPoint(x: 114, y: 130))
        let narrowNum = try XCTUnwrap(narrowOverlay.canvas.documentObjects.last)
        guard case .number(let narrowCenter, _, _, _) = narrowNum.kind else {
            return XCTFail("Expected number badge in narrow selection")
        }
        XCTAssertEqual(narrowCenter.x, 112.0, accuracy: 1e-6)
    }

    func testSecondaryEditsCurvedArrowHandlesAndArrowKeyWallNoOpStayInsideSelection() throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        let sel = CGRect(x: 100, y: 100, width: 240, height: 180) // [100..340] x [100..280]
        let selRect = ASRect(x: 100, y: 100, width: 240, height: 180)
        try overlay.select(sel)

        // 1. Draw an arrow and bend c1 upward (attempting to drag c1 way above selection).
        try overlay.click(at: overlay.button("tool.arrow").center)
        try overlay.stroke(from: CGPoint(x: 140, y: 190), to: CGPoint(x: 260, y: 190))
        let arrowID = try XCTUnwrap(overlay.canvas.selectedAnnotationObject?.id)
        let initialC1 = try XCTUnwrap(overlay.canvas.selectedAnnotationObject?.curveControlPoints?.c1)

        // Drag c1 far above selection top edge (y = 20 < 100) -> must clamp to y = 100.
        try overlay.down(at: initialC1.cgPoint)
        try overlay.drag(to: CGPoint(x: initialC1.x, y: 20))
        try overlay.up(at: CGPoint(x: initialC1.x, y: 20))
        let afterCurve = try XCTUnwrap(overlay.canvas.documentObjects.first { $0.id == arrowID })
        let c1AfterCurve = try XCTUnwrap(afterCurve.curveControlPoints?.c1)
        XCTAssertEqual(c1AfterCurve.y, 100.0, accuracy: 1e-6)
        XCTAssertTrue(selRect.contains(c1AfterCurve))

        // Drag end endpoint far past right edge (x = 450 > 340) -> both `to` and carried `c2` stay inside selection,
        // and the curved arrow must remain curved.
        let endPt = try XCTUnwrap(afterCurve.endpointHandles.first { $0.end == .end }?.position)
        try overlay.down(at: endPt.cgPoint)
        try overlay.drag(to: CGPoint(x: 450, y: 120))
        try overlay.up(at: CGPoint(x: 450, y: 120))
        let afterEnd = try XCTUnwrap(overlay.canvas.documentObjects.first { $0.id == arrowID })
        let ptsAfterEnd = try XCTUnwrap(afterEnd.curveControlPoints)
        for pt in [ptsAfterEnd.from, ptsAfterEnd.c1, ptsAfterEnd.c2, ptsAfterEnd.to] {
            XCTAssertTrue(selRect.contains(pt), "Point \(pt) escaped selection after endpoint drag")
        }
        XCTAssertEqual(ptsAfterEnd.to.x, 340.0, accuracy: 1e-6)
        XCTAssertNotEqual(afterEnd.kind, .straightArrow(from: ptsAfterEnd.from, to: ptsAfterEnd.to))

        // Move curved arrow far past top-right -> all 4 Bezier points stay inside selection.
        let midCurve = CubicCurve.point(p0: ptsAfterEnd.from, p1: ptsAfterEnd.c1, p2: ptsAfterEnd.c2, p3: ptsAfterEnd.to, t: 0.5)
        try overlay.down(at: midCurve.cgPoint)
        try overlay.drag(to: CGPoint(x: midCurve.x + 200, y: midCurve.y - 200))
        try overlay.up(at: CGPoint(x: midCurve.x + 200, y: midCurve.y - 200))
        let afterMove = try XCTUnwrap(overlay.canvas.documentObjects.first { $0.id == arrowID })
        let boxAfterMove = afterMove.controlBounds
        XCTAssertGreaterThanOrEqual(boxAfterMove.minX, selRect.minX - 1e-6)
        XCTAssertLessThanOrEqual(boxAfterMove.maxX, selRect.maxX + 1e-6)
        XCTAssertGreaterThanOrEqual(boxAfterMove.minY, selRect.minY - 1e-6)
        XCTAssertLessThanOrEqual(boxAfterMove.maxY, selRect.maxY + 1e-6)

        // Arrow key nudge when already pinned against right/top wall must be a true no-op:
        // zero revision bump and zero layer redraw.
        overlay.canvas.displayPendingCanvasLayers()
        let revBeforeWall = overlay.canvas.documentRevision
        var draws = 0
        overlay.canvas.observeLayerDraw = { _, _ in draws += 1 }
        defer { overlay.canvas.observeLayerDraw = nil }
        try overlay.key(kVK_RightArrow, flags: .shift)
        try overlay.key(kVK_UpArrow, flags: .shift)
        overlay.canvas.displayPendingCanvasLayers()
        XCTAssertEqual(overlay.canvas.documentRevision, revBeforeWall, "Wall-pinned arrow key must not bump document revision")
        XCTAssertEqual(draws, 0, "Wall-pinned arrow key must not trigger layer redraw")
    }

    func testObjectResizeProportionalAndNonDestructiveSelectionShrink() throws {
        let fixture = try CursorFixture { $0.windowSnap = false }
        defer { fixture.cleanup() }
        let (_, overlay) = try fixture.start()
        let sel = CGRect(x: 100, y: 100, width: 200, height: 120) // [100..300] x [100..220]
        try overlay.select(sel)

        // Draw a 2:1 rectangle inside selection.
        try overlay.click(at: overlay.button("tool.rect").center)
        try overlay.stroke(from: CGPoint(x: 120, y: 120), to: CGPoint(x: 220, y: 170))
        let rectID = try XCTUnwrap(overlay.canvas.selectedAnnotationObject?.id)

        // Drag bottom-right handle far outside selection with Shift -> stays inside selection AND keeps 2:1 ratio.
        let br = ResizeHandle.bottomRight.position(in: try XCTUnwrap(overlay.canvas.selectedAnnotationObject?.boundingBox))
        try overlay.down(at: br.cgPoint, flags: .shift)
        try overlay.drag(to: CGPoint(x: 380, y: 290), flags: .shift)
        try overlay.up(at: CGPoint(x: 380, y: 290), flags: .shift)
        let resized = try XCTUnwrap(overlay.canvas.documentObjects.first { $0.id == rectID }?.boundingBox)
        XCTAssertLessThanOrEqual(resized.maxX, 300.0 + 1e-6)
        XCTAssertLessThanOrEqual(resized.maxY, 220.0 + 1e-6)
        XCTAssertEqual(resized.width / resized.height, 2.0, accuracy: 1e-6)
        XCTAssertEqual(resized.width, 180.0, accuracy: 1e-6)
        XCTAssertEqual(resized.height, 90.0, accuracy: 1e-6)

        // Unconstrained 8-point resize also clamps cleanly to selection bounds.
        let br2 = ResizeHandle.bottomRight.position(in: resized)
        try overlay.down(at: br2.cgPoint)
        try overlay.drag(to: CGPoint(x: 420, y: 350))
        try overlay.up(at: CGPoint(x: 420, y: 350))
        let resizedFree = try XCTUnwrap(overlay.canvas.documentObjects.first { $0.id == rectID }?.boundingBox)
        XCTAssertEqual(resizedFree.maxX, 300.0, accuracy: 1e-6)
        XCTAssertEqual(resizedFree.maxY, 220.0, accuracy: 1e-6)

        // Shrink selection from the right edge: selection must shrink freely and NOT move the existing rectangle.
        // First deselect tool + object so right-handle of selection is grabbed cleanly.
        try overlay.click(at: overlay.button("tool.rect").center)
        try overlay.click(at: CGPoint(x: 105, y: 105))
        let selRightHandle = CGPoint(x: 300, y: 160)
        try overlay.down(at: selRightHandle)
        try overlay.drag(to: CGPoint(x: 240, y: 160))
        try overlay.up(at: CGPoint(x: 240, y: 160))
        let shrunkSel = try XCTUnwrap(overlay.canvas.selection)
        XCTAssertEqual(shrunkSel.maxX, 240.0, accuracy: 1e-6)
        let rectAfterShrink = try XCTUnwrap(overlay.canvas.documentObjects.first { $0.id == rectID }?.boundingBox)
        XCTAssertEqual(rectAfterShrink, resizedFree, "Shrinking selection must not move existing annotations")

        // Re-select the protruding rectangle (maxX = 300 > shrunkSel.maxX = 240):
        // pushing further right must NOT escape or teleport; pulling left must move smoothly inward.
        try overlay.down(at: CGPoint(x: 120, y: 160))
        try overlay.drag(to: CGPoint(x: 150, y: 160))
        try overlay.up(at: CGPoint(x: 150, y: 160))
        let afterPushOut = try XCTUnwrap(overlay.canvas.documentObjects.first { $0.id == rectID }?.boundingBox)
        XCTAssertEqual(afterPushOut, resizedFree, "Pushing protruding object further outward must neither escape nor teleport")

        try overlay.down(at: CGPoint(x: 120, y: 160))
        try overlay.drag(to: CGPoint(x: 105, y: 160))
        try overlay.up(at: CGPoint(x: 105, y: 160))
        let afterPullIn = try XCTUnwrap(overlay.canvas.documentObjects.first { $0.id == rectID }?.boundingBox)
        XCTAssertEqual(afterPullIn.minX, resizedFree.minX - 15.0, accuracy: 1e-6)
        XCTAssertEqual(afterPullIn.maxX, resizedFree.maxX - 15.0, accuracy: 1e-6)
    }

    func testLockedPinAnnotationModeClampsEditsInsidePinSelection() throws {
        let fixture = try CursorFixture {
            $0.windowSnap = false
            $0.pinAnnotationCoversDesktop = false
        }
        defer { fixture.cleanup() }
        let image = try fixture.image(width: 240, height: 160)
        let pins = fixture.controller.pinManager
        XCTAssertTrue(pins.createPin(cgImage: image, backingScale: 1,
                                     preferredScreenOriginAppKit: fixture.frame.origin,
                                     config: fixture.controller.config))
        let pin = try XCTUnwrap(pins.windows.last)
        defer { pin.closeSelf() }
        // Zoom the pin so pinProjection has non-identity scale (> 1.0).
        pin.adjustZoom(delta: 1, anchorInWindow: NSPoint(x: 120, y: 80))
        XCTAssertGreaterThan(pin.zoomScale, 1.0)
        let session = fixture.makeSession(.pinAnnotation(pin))
        defer { session.cancelSession() }
        session.startPinAnnotation()
        let overlay = try fixture.overlay(in: session)
        let sel = try XCTUnwrap(overlay.canvas.selection)
        let docSel = try XCTUnwrap(overlay.canvas.documentSelection)

        // Draw an arrow inside the zoomed locked pin, then drag its end endpoint outside the pin window.
        try overlay.click(at: overlay.button("tool.arrow").center)
        let canvasStart = CGPoint(x: sel.minX + 40, y: sel.midY)
        let canvasEnd = CGPoint(x: sel.minX + 140, y: sel.midY)
        try overlay.stroke(from: canvasStart, to: canvasEnd)
        try overlay.down(at: canvasEnd)
        try overlay.drag(to: CGPoint(x: sel.maxX + 80, y: sel.maxY + 80))
        try overlay.up(at: CGPoint(x: sel.maxX + 80, y: sel.maxY + 80))

        let clamped = try XCTUnwrap(overlay.canvas.selectedAnnotationObject)
        guard case .arrow(_, _, _, let toPt) = clamped.kind else {
            return XCTFail("Expected arrow in locked pin mode")
        }
        // Must clamp cleanly to the zoomed pin's documentSelection boundary without escaping.
        XCTAssertEqual(toPt.x, docSel.maxX, accuracy: 1e-4)
        XCTAssertEqual(toPt.y, docSel.maxY, accuracy: 1e-4)
        let box = clamped.controlBounds
        XCTAssertGreaterThanOrEqual(box.minX, docSel.minX - 1e-4)
        XCTAssertGreaterThanOrEqual(box.minY, docSel.minY - 1e-4)
        XCTAssertLessThanOrEqual(box.maxX, docSel.maxX + 1e-4)
        XCTAssertLessThanOrEqual(box.maxY, docSel.maxY + 1e-4)
    }

    private func startCursorSyncSession(
        fixture: CursorFixture,
        mode: CaptureSessionCoordinator.SessionMode = .normalCapture,
        at point: NSPoint = NSPoint(x: 115, y: 105),
        candidates: [WindowSnapCandidate] = [],
        seed: NSCursor? = .arrow,
        authority: @escaping (NSPoint, Int) -> Bool,
        schedule: @escaping FeedbackScheduler = { _, _ in {} }
    ) throws -> (CaptureSessionCoordinator, CursorOverlay) {
        let session = fixture.makeSession(mode)
        session.hasWindowServerCursorAuthority = authority
        session.scheduleCursorSync = schedule
        let snapshot = try fixture.snapshot(candidates: candidates)
        fixture.probe.location = fixture.frame.screenPoint(point)
        fixture.probe.withoutAutomaticPointerCallbacks {
            seed?.set()
            session.startWithSnapshots([snapshot])
        }
        return (session, try fixture.overlay(in: session))
    }

    func testColdStartUnauthorizedFirstFrameBreaksCursorCacheOnceWhenAuthorityArrives() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let startPoint = NSPoint(x: 115, y: 105)
        let expectedScreenPoint = fixture.frame.screenPoint(startPoint)

        var authority = false
        var checkedPoints: [NSPoint] = []
        var checkedWindows: [Int] = []
        let (session, overlay) = try startCursorSyncSession(
            fixture: fixture,
            at: startPoint,
            authority: { point, windowNumber in
                checkedPoints.append(point)
                checkedWindows.append(windowNumber)
                return authority
            }
        )
        defer { session.cancelSession() }

        var samples = 0
        session.pointerLocation = {
            samples += 1
            return fixture.probe.location
        }

        // Initial presentation lacked WindowServer authority: local cache is crosshair, authority checked with sampled screenPoint.
        XCTAssertEqual(NSCursor.current, .crosshair)
        XCTAssertEqual(checkedPoints.last, expectedScreenPoint)
        XCTAssertEqual(checkedWindows.last, overlay.window.windowNumber)

        // An early cursorUpdate while WindowServer still has not composited the panel must NOT bounce the cursor.
        let earlyCheckpoint = fixture.probe.writes.count
        let samplesBeforeEarly = samples
        try overlay.cursorUpdate(at: startPoint)
        XCTAssertEqual(Array(fixture.probe.writes.dropFirst(earlyCheckpoint)), [.crosshair])
        XCTAssertEqual(samples, samplesBeforeEarly + 1, "Authority check must reuse the single pointerLocation() sample")

        // WindowServer finishes compositing and delivers cursorUpdate while NSCursor.current is already .crosshair.
        authority = true
        let syncCheckpoint = fixture.probe.writes.count
        try overlay.cursorUpdate(at: startPoint)
        XCTAssertEqual(NSCursor.current, .crosshair)
        XCTAssertEqual(
            Array(fixture.probe.writes.dropFirst(syncCheckpoint)),
            [.arrow, .crosshair],
            "Must break AppKit same-cursor cache once when WindowServer authority arrives"
        )
        XCTAssertEqual(samples, samplesBeforeEarly + 2, "Authority check must reuse the single pointerLocation() sample")

        // Subsequent steady-state moves while already synced must NOT bounce the cursor OR query WindowServer again.
        let checksAfterSync = checkedPoints.count
        let moveCheckpoint = fixture.probe.writes.count
        try overlay.move(to: NSPoint(x: 125, y: 115))
        XCTAssertEqual(Array(fixture.probe.writes.dropFirst(moveCheckpoint)), [.crosshair])
        XCTAssertEqual(checkedPoints.count, checksAfterSync, "Steady-state mouse moves must skip WindowServer authority IPC")
    }

    func testCrossSessionResignMenuAndSaveCancelRearmWindowServerCursorSync() throws {
        let fixture = try CursorFixture { $0.askBeforeSave = true }
        defer { fixture.cleanup() }
        let point = NSPoint(x: 115, y: 105)

        // 1. New session starts with needsSync = true even when authority is immediately true at frame 0 with stale .crosshair.
        let (firstSession, firstOverlay) = try fixture.start(at: point)
        try firstOverlay.key(kVK_Escape, characters: "\u{1b}")
        XCTAssertFalse(firstSession.hasVisibleWindows)
        XCTAssertEqual(NSCursor.current, .crosshair)

        do {
            fixture.probe.appActive = false
            let (freshSession, _) = try startCursorSyncSession(
                fixture: fixture,
                at: point,
                seed: nil,
                authority: { _, _ in true }
            )
            defer {
                fixture.probe.appActive = nil
                freshSession.cancelSession()
            }
            // No commitCursor has run yet (app was inactive) and no resign occurred: needsSync must come purely from init.
            NSCursor.crosshair.set()
            let initSyncCheckpoint = fixture.probe.writes.count
            fixture.probe.withoutAutomaticPointerCallbacks {
                fixture.probe.appActive = true
                NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            }
            XCTAssertEqual(
                Array(fixture.probe.writes.dropFirst(initSyncCheckpoint)),
                [.arrow, .crosshair],
                "New session init must arm one-shot cache break even when authority is true on frame 0"
            )
        }

        // 2. App resigns and becomes active again while NSCursor.current is still .crosshair.
        let clock = FeedbackTestClock()
        var authority = true
        let (session, overlay) = try startCursorSyncSession(
            fixture: fixture,
            at: point,
            authority: { _, _ in authority },
            schedule: clock.schedule
        )
        defer { session.cancelSession() }

        let resignCheckpoint = fixture.probe.writes.count
        fixture.probe.withoutAutomaticPointerCallbacks {
            fixture.probe.appActive = false
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            fixture.probe.appActive = true
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        }
        XCTAssertEqual(
            Array(fixture.probe.writes.dropFirst(resignCheckpoint)),
            [.arrow, .crosshair],
            "Resign + becomeActive must re-arm one-shot WindowServer cache break"
        )

        // 3. Menu tracking end self-heals immediately without requiring a subsequent cursorUpdate or mouseMoved.
        let menu = NSMenu()
        let menuCheckpoint = fixture.probe.writes.count
        fixture.probe.withoutAutomaticPointerCallbacks {
            NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
            NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        }
        XCTAssertEqual(
            Array(fixture.probe.writes.dropFirst(menuCheckpoint)),
            [.arrow, .crosshair],
            "Menu tracking end must proactively break stale cache without waiting for mouse movement"
        )

        // Untracked menu ending must NOT cancel an active fallback cycle.
        authority = false
        fixture.probe.withoutAutomaticPointerCallbacks {
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        }
        XCTAssertEqual(clock.pendingDeadlines.count, 1)
        let foreignMenu = NSMenu()
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: foreignMenu)
        XCTAssertEqual(clock.pendingDeadlines.count, 1, "Untracked menu end must not cancel active cold-start fallback")
        authority = true
        clock.advance(to: clock.pendingDeadlines[0])
        XCTAssertTrue(clock.pendingDeadlines.isEmpty)

        // 4. Save panel cancelled while NSCursor.current stays .openHand: restoring overlay must break cache once.
        let selection = CGRect(x: 95, y: 105, width: 240, height: 140)
        try overlay.select(selection)
        let center = selection.center
        try overlay.move(to: center)
        XCTAssertEqual(NSCursor.current, .openHand)
        let saveButton = try overlay.button(ToolbarSlot.save.key).center
        var saveRestoreCheckpoint = 0
        session.onSaveImage = { _, _, _, _ in
            overlay.placePointer(at: center)
            NSCursor.openHand.set()
            saveRestoreCheckpoint = fixture.probe.writes.count
            return .cancelled
        }
        try fixture.probe.withoutAutomaticPointerCallbacks {
            try overlay.click(at: saveButton)
        }
        let writesAfterRestore = Array(fixture.probe.writes.dropFirst(saveRestoreCheckpoint))
        XCTAssertEqual(NSCursor.current, .openHand)
        XCTAssertEqual(writesAfterRestore.first, .arrow, "Restoring overlay after cancelled save must break stale cursor cache once")
        XCTAssertEqual(writesAfterRestore.filter { $0 === NSCursor.arrow }.count, 1)
        XCTAssertEqual(writesAfterRestore.last, .openHand)
    }

    func testBoundedCursorSyncFallbackSyncsNonKeySecondaryMonitorWithoutRescanningAndStopsAfterFourTicks() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }
        let hit = NSPoint(x: 130, y: 120)
        let candidate = pickerCandidate()

        // Part A: 2-panel session where pointer sits on the non-key secondary panel with 0 cursorUpdate events.
        do {
            let clock = FeedbackTestClock()
            var authority = false
            var scans = 0
            var checkedWindows: [Int] = []
            let width = floor(fixture.frame.width / 2)
            let leftFrame = CGRect(x: fixture.frame.minX, y: fixture.frame.minY, width: width, height: fixture.frame.height)
            let rightFrame = CGRect(x: leftFrame.maxX, y: fixture.frame.minY, width: fixture.frame.width - width, height: fixture.frame.height)
            let leftSnap = try fixture.snapshot(in: leftFrame, candidates: [])
            let rightSnap = try fixture.snapshot(in: rightFrame, candidates: [candidate])

            let session = fixture.makeSession(.directWindowCapture)
            defer { session.cancelSession() }
            session.hasWindowServerCursorAuthority = { _, windowNumber in
                checkedWindows.append(windowNumber)
                return authority
            }
            session.scheduleCursorSync = clock.schedule
            session.didScanWindows = { scans += 1 }

            // Start with pointer on left so left becomes key, then move pointer onto non-key right without cursorUpdate.
            fixture.probe.location = leftFrame.screenPoint(NSPoint(x: 40, y: 40))
            fixture.probe.withoutAutomaticPointerCallbacks {
                NSCursor.arrow.set()
                session.startWithSnapshots([leftSnap, rightSnap])
            }
            let left = try fixture.overlay(in: session, frame: leftFrame)
            let right = try fixture.overlay(in: session, frame: rightFrame)
            XCTAssertTrue(left.window.isKeyWindow)
            XCTAssertFalse(right.window.isKeyWindow)

            // Pointer hovers onto non-key right panel while right panel is still unauthorized (0 cursorUpdate events).
            try right.move(to: hit)
            XCTAssertEqual(NSCursor.current, .pointingHand)
            XCTAssertEqual(checkedWindows.last, right.window.windowNumber, "Must check non-key secondary panel's windowNumber")
            let scansAfterMove = scans
            XCTAssertEqual(clock.pendingDeadlines.count, 1)
            XCTAssertEqual(clock.pendingDeadlines[0], 0.03, accuracy: 1e-6)

            // Tick 1 (30 ms): momentarily outside overlay (!ownsPointer) must NOT kill ticks 2..4.
            fixture.probe.location = NSPoint(x: fixture.frame.maxX + 40, y: fixture.frame.midY)
            clock.advance(to: 0.03)
            XCTAssertEqual(scans, scansAfterMove, "Fallback tick must not rescan windows")
            XCTAssertEqual(clock.pendingDeadlines.count, 1)
            XCTAssertEqual(clock.pendingDeadlines[0], 0.08, accuracy: 1e-6)

            // Tick 2 (80 ms): back on non-key right panel, still unauthorized.
            right.placePointer(at: hit)
            clock.advance(to: 0.08)
            XCTAssertEqual(scans, scansAfterMove, "Fallback tick must not rescan windows")
            XCTAssertEqual(checkedWindows.last, right.window.windowNumber)
            XCTAssertEqual(clock.pendingDeadlines.count, 1)
            XCTAssertEqual(clock.pendingDeadlines[0], 0.16, accuracy: 1e-6)

            // Tick 3 (160 ms): authority arrives on non-key secondary panel without any cursorUpdate or mouseMoved.
            authority = true
            let syncCheckpoint = fixture.probe.writes.count
            clock.advance(to: 0.16)
            XCTAssertEqual(scans, scansAfterMove, "Fallback sync must pass updateHover: false")
            XCTAssertEqual(checkedWindows.last, right.window.windowNumber)
            XCTAssertEqual(Array(fixture.probe.writes.dropFirst(syncCheckpoint)), [.arrow, .pointingHand])
            XCTAssertTrue(clock.pendingDeadlines.isEmpty, "Successful sync must stop scheduling fallback ticks")
        }

        // Part B: Authority stays false forever — fallback runs exactly 4 ticks (30, 80, 160, 300 ms) and stops.
        do {
            let clock = FeedbackTestClock()
            var scans = 0
            let (session, _) = try startCursorSyncSession(
                fixture: fixture,
                at: hit,
                candidates: [candidate],
                authority: { _, _ in false },
                schedule: clock.schedule
            )
            defer { session.cancelSession() }
            session.didScanWindows = { scans += 1 }
            let scansAfterStart = scans

            var observedDeadlines: [TimeInterval] = []
            for _ in 0..<4 {
                XCTAssertEqual(clock.pendingDeadlines.count, 1)
                let nextDeadline = clock.pendingDeadlines[0]
                observedDeadlines.append(nextDeadline)
                clock.advance(to: nextDeadline)
            }
            XCTAssertEqual(observedDeadlines.count, 4)
            for (actual, expected) in zip(observedDeadlines, [0.03, 0.08, 0.16, 0.30]) {
                XCTAssertEqual(actual, expected, accuracy: 1e-6)
            }
            XCTAssertTrue(clock.pendingDeadlines.isEmpty, "Fallback must stop automatically after 4 ticks (300 ms)")
            XCTAssertEqual(scans, scansAfterStart)

            let writesAfterCap = fixture.probe.writes.count
            clock.advance(to: 5.0)
            XCTAssertEqual(fixture.probe.writes.count, writesAfterCap, "No polling may continue past 300 ms")
        }
    }

    func testExitingSessionImmediatelyCancelsCursorSyncFallbackWithZeroDelayedWrites() throws {
        let fixture = try CursorFixture()
        defer { fixture.cleanup() }

        let exitPaths: [(name: String, performExit: (CursorOverlay) throws -> Void)] = [
            ("Escape", { overlay in
                try overlay.key(kVK_Escape, characters: "\u{1b}")
            }),
            ("Return", { overlay in
                try overlay.select(CGRect(x: 95, y: 105, width: 180, height: 120))
                try overlay.key(kVK_Return, characters: "\r")
                waitForClipboard(fixture.controller)
            })
        ]

        for (name, performExit) in exitPaths {
            let clock = FeedbackTestClock()
            let (session, overlay) = try startCursorSyncSession(
                fixture: fixture,
                authority: { _, _ in false },
                schedule: clock.schedule
            )
            defer { session.cancelSession() }
            XCTAssertFalse(clock.pendingDeadlines.isEmpty)

            try performExit(overlay)
            XCTAssertFalse(session.hasVisibleWindows, "\(name) exit must close windows")
            XCTAssertTrue(clock.pendingDeadlines.isEmpty, "\(name) exit must cancel pending cursor sync immediately")

            let checkpoint = fixture.probe.writes.count
            clock.advance(to: 1.0, deliveringCancelled: true)
            XCTAssertEqual(fixture.probe.writes.count, checkpoint, "No delayed cursor writes may occur after \(name) exit")
        }
    }
}
