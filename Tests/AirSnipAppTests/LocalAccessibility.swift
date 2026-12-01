import AppKit

/// Reads the current process’s AppKit/SwiftUI tree without requesting system AX access.
@MainActor
enum LocalAccessibility {
    static func enable() -> () -> Void {
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(attribute) as? Bool ?? false
        NSApp.accessibilitySetValue(true, forAttribute: attribute)
        return { NSApp.accessibilitySetValue(previous, forAttribute: attribute) }
    }

    // SwiftUI accessibility children expose these Objective-C selectors without
    // necessarily conforming to NSAccessibilityProtocol.
    static func value(_ key: String, on element: NSObject) -> Any? {
        element.responds(to: NSSelectorFromString(key)) ? element.value(forKey: key) : nil
    }

    static func matches(in element: NSObject, where predicate: (NSObject) -> Bool) -> [NSObject] {
        let children = value("accessibilityChildren", on: element) as? [NSObject] ?? []
        return (predicate(element) ? [element] : []) + children.flatMap { matches(in: $0, where: predicate) }
    }
}
