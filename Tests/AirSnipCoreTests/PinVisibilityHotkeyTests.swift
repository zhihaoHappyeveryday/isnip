import Carbon
import XCTest
@testable import AirSnipCore

final class PinVisibilityHotkeyTests: XCTestCase {
    func testNewAndUpgradedConfigsLeavePinVisibilityUnbound() throws {
        XCTAssertEqual(AirSnipConfig().hotkeys.togglePinsVisibility, .unbound)
        XCTAssertTrue(AirSnipConfig().hotkeys.togglePinsVisibility.isUnbound)

        let old = Data("""
        {
            "hotkeyDefaultsMigratedV2": true,
            "hotkeys": {
                "pin": {"keyCode": \(kVK_F8), "modifiers": 0},
                "longshot": {"keyCode": \(kVK_ANSI_L), "modifiers": 0}
            },
            "toolKeys": {"keys": {"\(AnnotationTool.arrow.rawValue)": {"keyCode": \(kVK_ANSI_J), "modifiers": 0}}}
        }
        """.utf8)
        let upgraded = try JSONDecoder().decode(AirSnipConfig.self, from: old)
        XCTAssertTrue(upgraded.hotkeys.togglePinsVisibility.isUnbound)
        XCTAssertEqual(upgraded.hotkeys.pin, HotkeyBinding(keyCode: kVK_F8))
        XCTAssertEqual(upgraded.hotkeys.longshot, HotkeyBinding(keyCode: kVK_ANSI_L))
        XCTAssertEqual(upgraded.toolKeys.binding(for: .arrow), HotkeyBinding(keyCode: kVK_ANSI_J))
        XCTAssertTrue(upgraded.hotkeyConflicts().isEmpty)
    }

    func testCustomAndClearedVisibilityBindingsRoundTripAndParticipateInConflicts() throws {
        var config = AirSnipConfig()
        config.hotkeys.togglePinsVisibility = config.hotkeys.pin
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let bound = try decoder.decode(AirSnipConfig.self, from: encoder.encode(config))
        XCTAssertEqual(bound.hotkeys.togglePinsVisibility, HotkeyBinding(keyCode: kVK_F3))
        XCTAssertEqual(bound.hotkeyConflicts(in: .en), ["Pin or Restore conflicts with Hide / Show All Pins (F3)"])

        config.hotkeys.togglePinsVisibility = .unbound
        let cleared = try decoder.decode(AirSnipConfig.self, from: encoder.encode(config))
        XCTAssertEqual(cleared.hotkeys.togglePinsVisibility, .unbound)
        XCTAssertTrue(cleared.hotkeys.togglePinsVisibility.isUnbound)
        XCTAssertTrue(cleared.hotkeyConflicts().isEmpty)
    }
}
