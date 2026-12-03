import Cocoa

// Make a normal window of the target profile Chrome's last active one before a
// `--profile-directory` URL goes down the singleton socket.
//
// Chrome sends a command-line URL to the profile's last active window of any
// type, and opens a new window when that one cannot take tabs — the Google
// Meet PWA, say. That is a Chromium regression (M146+, macOS only); the full
// story is in docs/latency.md. Chrome's "last active" follows key-window
// changes, so focusing one of the profile's tabbed windows first is enough.
//
// Chrome exposes no profile per window in AppleScript, but its accessibility
// window title ends in the profile: `… - Google Chrome - Alex (cast.ai)`, or
// `… - Google Chrome - Alex` when the profile name is the account name. That
// needs Accessibility permission, which sticks now that Finch is signed with a
// Developer ID.
//
// Like the socket, this is best effort: anything missing (no permission, no
// matching window, no app window that could steal the URL) skips it, and the
// URL is delivered as before.

enum ProfileWindow {
    private static let flag = "--profile-directory="
    /// Seconds for one AX call into the browser. Its default is 6s, and a
    /// hung browser must not hold a link that long.
    private static let axTimeout: Float = 0.25
    /// How long to wait for the browser to report the window focused.
    private static let focusWaitMs = 200

    /// profile directory -> display name, from `Local State`. Only touched on
    /// the spawn queue, which is serial.
    private static var names: [String: String] = [:]

    /// Ask for Accessibility once, at launch, if any route needs it. macOS
    /// shows its own prompt; nothing happens until Alex allows it.
    static func requestAccessIfNeeded(_ specs: [BrowserSpec]) {
        guard specs.contains(where: { profileDir($0.args) != nil }) else { return }
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    /// Returns a short word for the trace: what was done, or why not.
    static func focus(bundleId: String, args: [String]) -> String {
        guard let dir = profileDir(args) else { return "noprofile" }
        // The only windows that take a URL and cannot hold it are app windows,
        // and every installed web app runs a `<browser id>.app.<id>` shim.
        // Without one, the profile's last window is a tabbed one already
        // (popups aside), so skip the cost.
        let apps = NSWorkspace.shared.runningApplications
        guard apps.contains(where: { $0.bundleIdentifier?.hasPrefix(bundleId + ".app.") == true })
        else { return "noapps" }
        guard AXIsProcessTrusted() else { return "untrusted" }
        guard let browser = apps.first(where: { $0.bundleIdentifier == bundleId }) else { return "notrunning" }
        guard let name = profileName(bundleId: bundleId, dir: dir) else { return "noname" }

        let app = AXUIElementCreateApplication(browser.processIdentifier)
        AXUIElementSetMessagingTimeout(app, axTimeout)
        // Front to back, so the first match is the one Alex used last.
        let windows = (value(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        guard let target = windows.first(where: { isTabbed($0) && belongs($0, to: name) })
        else { return "nowindow" }

        AXUIElementSetAttributeValue(target, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(target, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        // Chrome records the last active window when the window becomes key,
        // which happens on its main thread after activation. AX queries are
        // answered on that same thread, so once it reports the window focused
        // the record is made.
        for _ in 0 ..< focusWaitMs / 5 {
            if let focused = value(app, kAXFocusedWindowAttribute), CFEqual(focused, target),
               value(app, kAXFrontmostAttribute) as? Bool == true {
                return "focused"
            }
            usleep(5_000)
        }
        return "focustimeout"
    }

    static func clearCache() { names.removeAll() }

    private static func profileDir(_ args: [String]) -> String? {
        args.first { $0.hasPrefix(flag) }.map { String($0.dropFirst(flag.count)) }
    }

    private static func isTabbed(_ window: AXUIElement) -> Bool {
        value(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole as String
    }

    /// `… - Google Chrome - <name>` or `… - Google Chrome - <account> (<name>)`.
    private static func belongs(_ window: AXUIElement, to name: String) -> Bool {
        guard let title = value(window, kAXTitleAttribute) as? String,
              let range = title.range(of: " - Google Chrome - ", options: .backwards)
        else { return false }
        let label = title[range.upperBound...]
        return label == name || label.hasSuffix("(\(name))")
    }

    /// The name Chrome shows for a profile directory, from `Local State`.
    /// Read once per profile; a rename is picked up on config reload.
    private static func profileName(bundleId: String, dir: String) -> String? {
        if let cached = names[dir] { return cached }
        guard let data = Singleton.dataDirs[bundleId] else { return nil }
        let path = NSHomeDirectory() + "/Library/Application Support/" + data + "/Local State"
        guard let bytes = FileManager.default.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let profile = json["profile"] as? [String: Any],
              let cache = profile["info_cache"] as? [String: Any],
              let entry = cache[dir] as? [String: Any],
              let name = entry["name"] as? String, !name.isEmpty
        else { return nil }
        names[dir] = name
        return name
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &v) == .success ? v : nil
    }
}
