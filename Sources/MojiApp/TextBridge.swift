import AppKit
import ApplicationServices

/// Synthetic keystrokes we post carry this tag so our own event tap ignores them.
let mojiEventMarker: Int64 = 0x4D4F_4A49  // "MOJI"

enum Inserter {
    private static let queue = DispatchQueue(label: "moji.insert")

    /// Backspaces over the typed ":query", then types the emoji.
    static func replace(deleting count: Int, with text: String) {
        queue.async {
            let source = CGEventSource(stateID: .privateState)
            for _ in 0..<count {
                post(key: 51, source: source)
                usleep(1_500)  // some Electron apps drop back-to-back synthetic keys
            }
            usleep(3_000)
            let utf16 = Array(text.utf16)
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                event.setIntegerValueField(.eventSourceUserData, value: mojiEventMarker)
                event.post(tap: .cghidEventTap)
            }
        }
    }

    private static func post(key: CGKeyCode, source: CGEventSource?) {
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { continue }
            event.flags = []
            event.setIntegerValueField(.eventSourceUserData, value: mojiEventMarker)
            event.post(tap: .cghidEventTap)
        }
    }
}

enum Caret {
    /// The text caret's screen rect (Cocoa coordinates) in the focused app, via Accessibility.
    /// `precise` is false when only the text box's position was available.
    /// Safe off the main thread: pass the frontmost app's pid and the primary screen's height.
    static func rect(pid: pid_t, primaryHeight: CGFloat) -> (rect: NSRect, precise: Bool)? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)

        // Electron apps (Notion, Linear, …) only expose text fields once asked.
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        guard let element: AXUIElement = copy(system, kAXFocusedUIElementAttribute) else { return nil }

        if let rangeValue: AXValue = copy(element, kAXSelectedTextRangeAttribute) {
            var range = CFRange()
            AXValueGetValue(rangeValue, .cfRange, &range)
            var candidates = [range]
            if range.location > 0 { candidates.append(CFRange(location: range.location - 1, length: 1)) }
            if let caret = caretBounds(element, candidates, primaryHeight) { return (caret, true) }
        }

        // No caret bounds (Chrome before its AX tree is ready, some custom fields): use the text box itself.
        guard let position: AXValue = copy(element, kAXPositionAttribute),
              let sizeValue: AXValue = copy(element, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(position, .cgPoint, &origin)
        AXValueGetValue(sizeValue, .cgSize, &size)
        guard size.width > 0, size.height > 0 else { return nil }
        // Anchor to the box's first line so tall editors don't push the popup to their bottom edge.
        return (flip(CGRect(x: origin.x + 6, y: origin.y, width: 1, height: min(size.height, 22)), primaryHeight), false)
    }

    private static func caretBounds(_ element: AXUIElement, _ candidates: [CFRange], _ primaryHeight: CGFloat) -> NSRect? {
        for candidate in candidates {
            var r = candidate
            guard let value = AXValueCreate(.cfRange, &r) else { continue }
            var bounds: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(
                element, kAXBoundsForRangeParameterizedAttribute as CFString, value, &bounds
            ) == .success, let bounds, CFGetTypeID(bounds) == AXValueGetTypeID() else { continue }
            var rect = CGRect.zero
            AXValueGetValue(bounds as! AXValue, .cgRect, &rect)
            if rect.height > 0, rect.origin != .zero {
                return flip(rect, primaryHeight)
            }
        }
        return nil
    }

    private static func copy<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? T
    }

    /// AX uses a top-left origin on the primary screen; Cocoa uses bottom-left.
    private static func flip(_ rect: CGRect, _ primaryHeight: CGFloat) -> NSRect {
        return NSRect(x: rect.minX, y: primaryHeight - rect.maxY, width: max(rect.width, 1), height: rect.height)
    }
}

enum BrowserTab {
    /// True when the focused browser tab is a web app with its own ":" picker (Slack, GitHub, …).
    static func hasOwnPicker(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        if let host = host(of: app) {
            return Settings.shared.excludedSite(covering: host) != nil
        }
        guard let window: AXUIElement = attribute(app, kAXFocusedWindowAttribute),
              let title: String = attribute(window, kAXTitleAttribute) else { return false }
        let t = title.lowercased()
        return Settings.excludedTitleMarkers.contains { t.contains($0) }
    }

    /// The focused tab's host without "www.", e.g. "x.com". Nil when the browser doesn't expose the URL.
    static func currentHost(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        if let h = host(of: app) { return h }
        // Chromium browsers (Dia, Arc, Brave…) may not build the page's accessibility tree until asked.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return host(of: app)
    }

    private static func host(of app: AXUIElement) -> String? {
        guard var host = focusedURL(app)?.host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    /// The page URL of the focused tab. Walks up from the focused element and keeps the outermost
    /// http(s) URL, so an iframe (Google Docs types into one at about:blank) doesn't hide the page.
    /// Falls back to searching the focused window for a web area when nothing has focus.
    private static func focusedURL(_ app: AXUIElement) -> URL? {
        var found: URL?
        var element: AXUIElement? = attribute(app, kAXFocusedUIElementAttribute)
        for _ in 0..<60 {
            guard let current = element else { break }
            if let url = webURL(current) { found = url }
            element = attribute(current, kAXParentAttribute)
        }
        if let found { return found }
        // Dia keeps a hidden overlay panel as its "focused window"; the tab lives in the main window.
        var windows: [AXUIElement] = []
        if let w: AXUIElement = attribute(app, kAXFocusedWindowAttribute) { windows.append(w) }
        if let w: AXUIElement = attribute(app, kAXMainWindowAttribute) { windows.append(w) }
        if let all: [AXUIElement] = attribute(app, kAXWindowsAttribute) {
            windows += all.filter { (attribute($0, kAXSubroleAttribute) as String?) == "AXStandardWindow" }.prefix(1)
        }
        for window in windows { if let url = firstWebArea(in: window) { return url } }
        return nil
    }

    /// Breadth-first search for the first web area with a page URL (the visible tab).
    private static func firstWebArea(in root: AXUIElement) -> URL? {
        var queue = [root]
        var visited = 0
        while !queue.isEmpty, visited < 400 {
            let el = queue.removeFirst()
            visited += 1
            if let role: String = attribute(el, kAXRoleAttribute), role == "AXWebArea", let url = webURL(el) { return url }
            if let kids: [AXUIElement] = attribute(el, kAXChildrenAttribute) { queue.append(contentsOf: kids) }
        }
        return nil
    }

    private static func webURL(_ element: AXUIElement) -> URL? {
        var url: URL? = attribute(element, "AXURL")
        if url == nil, let s: String = attribute(element, "AXURL") { url = URL(string: s) }
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { return nil }
        return url
    }

    /// Diagnostic: the chain from the focused element up, with roles and URLs. Reads only.
    static func describe(pid: pid_t) -> String {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var lines: [String] = []
        var element: AXUIElement? = attribute(app, kAXFocusedUIElementAttribute)
        if element == nil { lines.append("no focused element") }
        for _ in 0..<60 {
            guard let current = element else { break }
            let role: String = attribute(current, kAXRoleAttribute) ?? "?"
            var u: String = ""
            if let url: URL = attribute(current, "AXURL") { u = url.absoluteString }
            else if let s: String = attribute(current, "AXURL") { u = s }
            if role != "AXGroup" || !u.isEmpty { lines.append("\(role) \(u.prefix(60))") }
            element = attribute(current, kAXParentAttribute)
        }
        if let w: AXUIElement = attribute(app, kAXFocusedWindowAttribute) {
            lines.append("window web area: \(firstWebArea(in: w)?.host ?? "nil")")
        }
        if let wins: [AXUIElement] = attribute(app, kAXWindowsAttribute) {
            for w in wins {
                let t: String = attribute(w, kAXTitleAttribute) ?? "?"
                let sub: String = attribute(w, kAXSubroleAttribute) ?? "?"
                lines.append("WIN '\(t.prefix(40))' \(sub) web=\(firstWebArea(in: w)?.host ?? "nil")")
            }
        } else { lines.append("no focused window") }
        return lines.joined(separator: " | ")
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }
}
