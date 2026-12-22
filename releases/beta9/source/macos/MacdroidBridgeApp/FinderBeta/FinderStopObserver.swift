#if MOUNTORA_MTP_UPLOAD_TRIAL || MOUNTORA_FILE_MANAGEMENT_PREVIEW || MOUNTORA_TREE_TRIAL
import AppKit
import ApplicationServices

// Finder can enter “Stopping…” while WebDAVFS still waits for the PUT reply.
// Read only the single matching copy in Finder's progress window.
enum FinderStopObserver {
    static var isAvailable: Bool { AXIsProcessTrusted() }

    static func isStopping(filename: String) -> Bool {
        guard isAvailable,
              let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
        else { return false }
        let application = AXUIElementCreateApplication(finder.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.08)
        let windows: [AXUIElement] = value(application, kAXWindowsAttribute) ?? []
        for window in windows.prefix(64) {
            guard value(window, kAXIdentifierAttribute) as String? == "Progress" else { continue }
            let areas: [AXUIElement] = value(window, kAXChildrenAttribute) ?? []
            for area in areas.prefix(12) where value(area, kAXRoleAttribute) as String? == kAXScrollAreaRole {
                let children: [AXUIElement] = value(area, kAXChildrenAttribute) ?? []
                guard children.count <= 32 else { continue }
                let texts = children.compactMap { element -> String? in
                    guard value(element, kAXRoleAttribute) as String? == kAXStaticTextRole else { return nil }
                    return value(element, kAXValueAttribute)
                }
                let copies = texts.filter { $0.hasPrefix("Copying ") }
                let expected = "Copying “\(filename)” to “Download”"
                guard copies == [expected], texts.filter({ $0 == "Stopping…" }).count == 1 else { continue }
                let stops = children.filter { element in
                    value(element, kAXRoleAttribute) as String? == kAXButtonRole &&
                        (value(element, kAXDescriptionAttribute) as String? == "stop progress" ||
                         value(element, kAXTitleAttribute) as String? == "stop progress")
                }
                if stops.count == 1, value(stops[0], kAXEnabledAttribute) as Bool? == false { return true }
            }
        }
        return false
    }

    private static func value<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result as? T
    }
}
#endif
