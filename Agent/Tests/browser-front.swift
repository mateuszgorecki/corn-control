// Helper for dev-live.sh: what a browser's focused window really shows, read through Accessibility
// (the process running the check needs the Accessibility permission). BUNDLE is the browser's
// bundle ID, e.g. com.apple.Safari or org.mozilla.firefox.
//
//   browser-front BUNDLE url             prints the AXURL of the focused window's web area (empty if none)
//   browser-front BUNDLE bar             prints the address bar text of the focused window
//   browser-front BUNDLE tabs            prints how many tabs the focused window has
//   browser-front BUNDLE close-if TEXT   ⌘W to the browser when that URL contains TEXT; waits until
//                                        the window has one tab less
//   browser-front BUNDLE close-marked TEXT  selects each tab of the focused window in turn and closes
//                                        those whose URL or address bar contains TEXT, wherever they
//                                        are; then selects the tab that was selected before again
//   browser-front BUNDLE close-front     ⌘W to the browser, whatever its front tab shows (the caller
//                                        has made sure it is its own tab); waits like close-if
//   browser-front BUNDLE new-tab         ⌘T to the browser (made active first); waits until the
//                                        focused window has one tab more and prints the count before
//   browser-front BUNDLE dump [DEPTH]    prints the focused window's Accessibility tree (roles, titles,
//                                        values, URLs), for finding out how a browser lays it out
import AppKit
import ApplicationServices

func value(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    var out: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &out) == .success ? out : nil
}

func children(_ e: AXUIElement) -> [AXUIElement] { (value(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }

func urlString(_ v: CFTypeRef?) -> String? {
    if let u = v as? URL { return u.absoluteString }
    return v as? String
}

/// Breadth-first over the focused window, web areas not entered; `visit` returns true to stop.
func walk(_ app: AXUIElement, _ visit: (AXUIElement, String?, _ inToolbar: Bool) -> Bool) {
    guard let w = value(app, kAXFocusedWindowAttribute) else { return }
    var queue = [(w as! AXUIElement, false)]
    var visited = 0
    while !queue.isEmpty, visited < 3000 {
        let (e, inToolbar) = queue.removeFirst()
        visited += 1
        let role = value(e, kAXRoleAttribute) as? String
        if visit(e, role, inToolbar) { return }
        if role == "AXWebArea" { continue }
        queue += children(e).map { ($0, inToolbar || role == kAXToolbarRole) }
    }
}

func isOverlay(_ url: String) -> Bool {
    guard let u = URL(string: url), u.scheme == "chrome", let host = u.host else { return false }
    return host.hasSuffix(".top-chrome") || (["global", "browser"].contains(host) && u.path.hasPrefix("/content/"))
}

func frontURL(_ app: AXUIElement) -> String {
    var page = ""
    walk(app) { e, role, _ in
        // Browser overlays (Chromium's chrome://*.top-chrome/, Gecko's chrome://global|browser/content/)
        // are no page, as in WindowSearch.isBrowserUI.
        guard role == "AXWebArea", let u = urlString(value(e, kAXURLAttribute)), !isOverlay(u) else { return false }
        page = u
        return true
    }
    return page
}

func barText(_ app: AXUIElement) -> String {
    var bar = ""
    walk(app) { e, role, inToolbar in
        guard inToolbar, role == kAXTextFieldRole || role == kAXComboBoxRole else { return false }
        bar = value(e, kAXValueAttribute) as? String ?? ""
        return true
    }
    return bar
}

/// Tabs of the focused window: the radio buttons (Safari, Chrome) or tab-role items (Gecko) outside
/// web content.
func tabCount(_ app: AXUIElement) -> Int {
    var count = 0
    walk(app) { e, role, _ in
        if role == "AXRadioButton" || (value(e, kAXSubroleAttribute) as? String) == "AXTabButton" { count += 1 }
        return false
    }
    return count
}

func tabButtons(_ app: AXUIElement) -> [AXUIElement] {
    var tabs: [AXUIElement] = []
    walk(app) { e, role, _ in
        if role == "AXRadioButton" || (value(e, kAXSubroleAttribute) as? String) == "AXTabButton" { tabs.append(e) }
        return false
    }
    return tabs
}

/// ⌘W to the browser; true once the focused window has one tab less (or, for its last tab, shows
/// something else than `before`).
func closeFront(_ app: AXUIElement, pid: pid_t, before: String) -> Bool {
    let tabs = tabCount(app)
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: 0x0D, keyDown: down)!
        e.flags = .maskCommand
        e.postToPid(pid)
    }
    func closed() -> Bool { tabs > 1 ? tabCount(app) < tabs : frontURL(app) != before }
    for _ in 0 ..< 20 where !closed() { usleep(100_000) }
    return closed()
}

func dump(_ e: AXUIElement, depth: Int, max: Int) {
    let role = value(e, kAXRoleAttribute) as? String ?? "?"
    var line = String(repeating: "  ", count: depth) + role
    if let s = value(e, kAXSubroleAttribute) as? String { line += "/\(s)" }
    if let t = value(e, kAXTitleAttribute) as? String, !t.isEmpty { line += " title=\(t.prefix(60).debugDescription)" }
    if let d = value(e, kAXDescriptionAttribute) as? String, !d.isEmpty { line += " desc=\(d.prefix(60).debugDescription)" }
    if let v = value(e, kAXValueAttribute) { line += " value=\(String(describing: v).prefix(80).debugDescription)" }
    if let u = urlString(value(e, kAXURLAttribute)) { line += " url=\(u)" }
    if let f = value(e, kAXFocusedAttribute) as? NSNumber, f.boolValue { line += " FOCUSED" }
    print(line)
    guard depth < max, role != "AXWebArea" || depth < 3 else { return }
    for c in children(e) { dump(c, depth: depth + 1, max: max) }
}

guard AXIsProcessTrusted() else {
    FileHandle.standardError.write(Data("browser-front: this process has no Accessibility permission\n".utf8))
    exit(2)
}
let args = CommandLine.arguments
guard args.count > 2 else {
    FileHandle.standardError.write(Data("usage: browser-front BUNDLE url | bar | tabs | close-if TEXT | close-front | close-marked TEXT | new-tab | dump [DEPTH]\n".utf8))
    exit(64)
}
guard let browser = NSRunningApplication.runningApplications(withBundleIdentifier: args[1]).first else { exit(1) }
let app = AXUIElementCreateApplication(browser.processIdentifier)
// Gecko builds its tree only for assistive apps that ask (harmless elsewhere).
AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
switch args[2] {
case "url":
    print(frontURL(app))
case "bar":
    print(barText(app))
case "tabs":
    print(tabCount(app))
case "close-if" where args.count > 3:
    let before = frontURL(app)
    guard before.contains(args[3]) else { print("front tab is not \(args[3]): \(before)"); exit(1) }
    if !closeFront(app, pid: browser.processIdentifier, before: before) { print("tab not closed"); exit(1) }
case "close-front":
    if !closeFront(app, pid: browser.processIdentifier, before: frontURL(app)) { print("tab not closed"); exit(1) }
case "close-marked" where args.count > 3:
    // Chromium takes ⌘W only while it is the active app.
    browser.activate()
    usleep(300_000)
    let selected = tabButtons(app).first { (value($0, kAXValueAttribute) as? NSNumber)?.intValue == 1 }
    var i = 0
    var closed = 0
    for _ in 0 ..< 200 {
        let tabs = tabButtons(app)
        guard i < tabs.count else { break }
        AXUIElementPerformAction(tabs[i], kAXPressAction as CFString)
        usleep(300_000)
        let shown = frontURL(app)
        if (shown + " " + barText(app)).contains(args[3]), closeFront(app, pid: browser.processIdentifier, before: shown) {
            closed += 1
        } else {
            i += 1
        }
    }
    if let selected { AXUIElementPerformAction(selected, kAXPressAction as CFString) }
    print("closed \(closed) tab\(closed == 1 ? "" : "s")")
case "new-tab":
    browser.activate()
    usleep(300_000)
    let before = tabCount(app)
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: 0x11, keyDown: down)!
        e.flags = .maskCommand
        e.postToPid(browser.processIdentifier)
    }
    for _ in 0 ..< 30 where tabCount(app) <= before { usleep(100_000) }
    guard tabCount(app) == before + 1 else { print("no new tab"); exit(1) }
    print(before)
case "dump":
    guard let w = value(app, kAXFocusedWindowAttribute) else { print("no focused window"); exit(1) }
    dump(w as! AXUIElement, depth: 0, max: args.count > 3 ? Int(args[3]) ?? 12 : 12)
default:
    FileHandle.standardError.write(Data("usage: browser-front BUNDLE url | bar | tabs | close-if TEXT | close-front | close-marked TEXT | new-tab | dump [DEPTH]\n".utf8))
    exit(64)
}
