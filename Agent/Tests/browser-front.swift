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
//   browser-front BUNDLE type TEXT       ⌘L to the browser (made active first), then TEXT typed key by
//                                        key; when the field shows more than TEXT (an inline completion,
//                                        e.g. Yab's command bar completing youtube.com to a page from its
//                                        history), Backspace drops it; Return only once the field holds
//                                        TEXT (case aside), else Escape and exit 1: what a person does
//   browser-front BUNDLE open-tab TEXT   the same with ⌘T: TEXT opened as a new tab the way a person does
//   browser-front BUNDLE tab-titles      prints the title of each tab of the focused window, one a line:
//                                        its tab buttons, else the rows of a sidebar like Yab's
//   browser-front BUNDLE close-titled TEXT  closes each sidebar tab (Yab) whose title starts with TEXT,
//                                        reached with Tabs > Next Tab and closed with File > Close Tab;
//                                        prints how many closed, and exits 1 when any is left
//   browser-front BUNDLE window-list     one line per window of the app: subrole, title, web area URL
//   browser-front BUNDLE dump [DEPTH]    prints the focused window's Accessibility tree (roles, titles,
//                                        values, URLs), for finding out how a browser lays it out
//   browser-front BUNDLE windows [DEPTH] prints every window's tree, web areas not entered, the app's
//                                        focused element and its parents: the format the recorded
//                                        trees of CornCore's RecordedWindowTests are trimmed from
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

/// Breadth-first over `window` (the focused one when nil), web areas not entered; `visit` returns true
/// to stop.
func walk(_ app: AXUIElement, window: AXUIElement? = nil, _ visit: (AXUIElement, String?, _ inToolbar: Bool) -> Bool) {
    guard let w = window ?? value(app, kAXFocusedWindowAttribute).map({ $0 as! AXUIElement }) else { return }
    var queue = [(w, false)]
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

/// The URL of the window's web area. After a tab switch Yab lists the new tab's web area as nobody's
/// child until the app's focused element is read, and that element is the web area: it is the answer
/// for the focused window when the walk finds none.
func frontURL(_ app: AXUIElement, window: AXUIElement? = nil) -> String {
    var page = ""
    walk(app, window: window) { e, role, _ in
        // Browser overlays (Chromium's chrome://*.top-chrome/, Gecko's chrome://global|browser/content/)
        // are no page, as in WindowSearch.isBrowserUI.
        guard role == "AXWebArea", let u = urlString(value(e, kAXURLAttribute)), !isOverlay(u) else { return false }
        page = u
        return true
    }
    if page.isEmpty, window == nil, let f = value(app, kAXFocusedUIElementAttribute).map({ $0 as! AXUIElement }),
       value(f, kAXRoleAttribute) as? String == "AXWebArea", let u = urlString(value(f, kAXURLAttribute)), !isOverlay(u) {
        page = u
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

/// Tab rows of a sidebar whose tabs are no tab buttons (Yab): a hosting view holding a favicon (an image,
/// or a static text "•" for a page without one, such as the file:// block page), the title (an
/// AXUnknown's description) and its close button; returns the titles.
func sidebarRows(_ app: AXUIElement) -> [String] {
    var rows: [String] = []
    walk(app) { e, role, _ in
        guard role == kAXGroupRole, (value(e, kAXSubroleAttribute) as? String) == "AXHostingView" else { return false }
        let kids = children(e)
        func roleOf(_ k: AXUIElement) -> String? { value(k, kAXRoleAttribute) as? String }
        guard let first = kids.first, [kAXImageRole, kAXStaticTextRole].contains(roleOf(first)),
              let title = kids.first(where: { roleOf($0) == kAXUnknownRole }).flatMap({ value($0, kAXDescriptionAttribute) as? String })
        else { return false }
        rows.append(title)
        return false
    }
    return rows
}

/// Presses item `item` of the app's menu `menu` (its menu bar title); false when there is no such item.
func pressMenu(_ app: AXUIElement, _ menu: String, _ item: String) -> Bool {
    guard let bar = value(app, kAXMenuBarAttribute).map({ $0 as! AXUIElement }),
          let top = children(bar).first(where: { value($0, kAXTitleAttribute) as? String == menu }),
          let entry = children(top).flatMap(children).first(where: { value($0, kAXTitleAttribute) as? String == item })
    else { return false }
    return AXUIElementPerformAction(entry, kAXPressAction as CFString) == .success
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

/// Posts one key (down and up) to `pid`: a virtual key, or a character typed as Unicode on key 0.
func press(_ pid: pid_t, key: CGKeyCode = 0, char: Character? = nil, flags: CGEventFlags = []) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)!
        e.flags = flags
        if let char { e.keyboardSetUnicodeString(stringLength: char.utf16.count, unicodeString: Array(char.utf16)) }
        e.postToPid(pid)
        usleep(15_000)
    }
}

/// The text of the field the app's keyboard focus is in (the address or command bar right after ⌘L or
/// ⌘T), else the address bar of the focused window.
func typedField(_ app: AXUIElement) -> String {
    if let f = value(app, kAXFocusedUIElementAttribute) {
        let e = f as! AXUIElement
        let role = value(e, kAXRoleAttribute) as? String
        if role == kAXTextFieldRole || role == kAXComboBoxRole, let v = value(e, kAXValueAttribute) as? String { return v }
    }
    return barText(app)
}

/// ⌘ + `shortcut` (L: the bar of this tab, T: a new tab) to the active browser, `text` key by key, then
/// Return once the field holds exactly `text`: an inline completion after it (selected, so Backspace
/// removes it) is dropped first. Letter case is not compared, as a bar may show a completion's case.
/// Returns what the field showed when it did not hold `text`, after Escape; nil once Return was sent.
func typeInBar(_ app: AXUIElement, pid: pid_t, shortcut: CGKeyCode, _ text: String) -> String? {
    press(pid, key: shortcut, flags: .maskCommand)
    usleep(500_000)  // the bar or command bar opens
    for c in text { press(pid, char: c) }
    let want = text.lowercased()
    var shown = ""
    var settled = 0
    // A completion shows up a moment after the last key: the field must hold `text` on two readings in
    // a row before Return.
    for _ in 0 ..< 12 where settled < 2 {
        usleep(250_000)
        shown = typedField(app)
        let low = shown.lowercased()
        if low == want {
            settled += 1
        } else if low.isEmpty {
            settled = 0  // no reading yet (Accessibility mid-update)
        } else if low.hasPrefix(want) {
            settled = 0
            press(pid, key: 0x33)  // Backspace
        } else {
            break
        }
    }
    guard settled == 2 else {
        press(pid, key: 0x35)  // Escape
        return shown
    }
    press(pid, key: 0x24)  // Return
    return nil
}

/// One node per line, two spaces of indent per level. `appFocus` (the app's focused element) is marked
/// APPFOCUS; `intoWebAreas` false stops at web areas (the format `RecordedWindowTests` reads).
func dump(_ e: AXUIElement, depth: Int, max: Int, appFocus: AXUIElement? = nil, intoWebAreas: Bool = true, prefix: String = "") {
    let role = value(e, kAXRoleAttribute) as? String ?? "?"
    var line = String(repeating: "  ", count: depth) + prefix + role
    if let s = value(e, kAXSubroleAttribute) as? String { line += "/\(s)" }
    if let t = value(e, kAXTitleAttribute) as? String, !t.isEmpty { line += " title=\(t.prefix(60).debugDescription)" }
    if let d = value(e, kAXDescriptionAttribute) as? String, !d.isEmpty { line += " desc=\(d.prefix(60).debugDescription)" }
    if let v = value(e, kAXValueAttribute) { line += " value=\(String(describing: v).prefix(80).debugDescription)" }
    if let u = urlString(value(e, kAXURLAttribute)) { line += " url=\(u)" }
    if let f = value(e, kAXFocusedAttribute) as? NSNumber, f.boolValue { line += " FOCUSED" }
    if let appFocus, CFEqual(appFocus, e) { line += " APPFOCUS" }
    print(line)
    guard depth < max, role != "AXWebArea" || (intoWebAreas && depth < 3) else { return }
    for c in children(e) { dump(c, depth: depth + 1, max: max, appFocus: appFocus, intoWebAreas: intoWebAreas) }
}

/// Every window of the app, the focused one first. When the app's focused element is no listed child
/// (Yab hosts a page out of process and, after a tab switch, lists its web area under nobody), its
/// parent chain follows, the element itself marked `~` like in `RecordedWindowTests`.
func dumpWindows(_ app: AXUIElement, max: Int) {
    let focusedWindow = value(app, kAXFocusedWindowAttribute).map { $0 as! AXUIElement }
    let focus = value(app, kAXFocusedUIElementAttribute).map { $0 as! AXUIElement }
    var windows = (value(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    if let focusedWindow, let i = windows.firstIndex(where: { CFEqual($0, focusedWindow) }) { windows.insert(windows.remove(at: i), at: 0) }
    for w in windows {
        print("--- window\(focusedWindow.map { CFEqual($0, w) } == true ? " (focused)" : "")")
        dump(w, depth: 0, max: max, appFocus: focus, intoWebAreas: false)
    }
    guard let focus else { print("--- app focus: none"); return }
    var chain: [AXUIElement] = []
    var e: AXUIElement? = focus
    while let x = e, chain.count < 200 { chain.append(x); e = value(x, kAXParentAttribute).map { $0 as! AXUIElement } }
    print("--- app focus, then its parents")
    for (i, x) in chain.enumerated() { dump(x, depth: i, max: i, prefix: i == 0 ? "~" : "") }
}

guard AXIsProcessTrusted() else {
    FileHandle.standardError.write(Data("browser-front: this process has no Accessibility permission\n".utf8))
    exit(2)
}
let args = CommandLine.arguments
guard args.count > 2 else {
    FileHandle.standardError.write(Data("usage: browser-front BUNDLE url | bar | tabs | tab-titles | close-if TEXT | close-front | close-marked TEXT | close-titled TEXT | new-tab | type TEXT | open-tab TEXT | dump [DEPTH] | windows [DEPTH] | window-list\n".utf8))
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
case "tab-titles":
    let buttons = tabButtons(app)
    let titles = buttons.isEmpty ? sidebarRows(app) : buttons.map { value($0, kAXTitleAttribute) as? String ?? "" }
    for t in titles { print(t) }
case "close-titled" where args.count > 3:
    // A row's close button reacts only while the pointer is over it, so the tabs are walked with the
    // Tabs menu's Next Tab instead; the selected tab's title is the window's, and one titled TEXT is
    // closed with File > Close Tab. The tab selected before is selected again afterwards (by title).
    func matching() -> Int { sidebarRows(app).filter { $0.hasPrefix(args[3]) }.count }
    func windowTitle() -> String {
        value(app, kAXFocusedWindowAttribute).flatMap { value($0 as! AXUIElement, kAXTitleAttribute) as? String } ?? ""
    }
    func nextTab() {
        let before = windowTitle()
        _ = pressMenu(app, "Tabs", "Next Tab")
        for _ in 0 ..< 10 where windowTitle() == before { usleep(100_000) }
        usleep(100_000)
    }
    let selected = windowTitle()
    var closed = 0
    for _ in 0 ..< 2 * sidebarRows(app).count + 2 where matching() > 0 {
        guard windowTitle().hasPrefix(args[3]) else { nextTab(); continue }
        let rows = sidebarRows(app).count
        guard pressMenu(app, "File", "Close Tab") else { break }
        for _ in 0 ..< 20 where sidebarRows(app).count >= rows { usleep(100_000) }
        if sidebarRows(app).count < rows { closed += 1 }
    }
    if !selected.hasPrefix(args[3]) {
        for _ in 0 ..< sidebarRows(app).count where windowTitle() != selected { nextTab() }
    }
    print("closed \(closed) tab\(closed == 1 ? "" : "s")")
    if matching() > 0 { print("\(matching()) left"); exit(1) }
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
case "type" where args.count > 3, "open-tab" where args.count > 3:
    browser.activate()
    usleep(300_000)
    if let shown = typeInBar(app, pid: browser.processIdentifier, shortcut: args[2] == "type" ? 0x25 : 0x11, args[3]) {
        print("the bar shows \(shown.debugDescription), not \(args[3].debugDescription); no Return sent")
        exit(1)
    }
case "dump":
    guard let w = value(app, kAXFocusedWindowAttribute) else { print("no focused window"); exit(1) }
    dump(w as! AXUIElement, depth: 0, max: args.count > 3 ? Int(args[3]) ?? 12 : 12)
case "windows":
    dumpWindows(app, max: args.count > 3 ? Int(args[3]) ?? 40 : 40)
case "window-list":
    for w in (value(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
        let subrole = value(w, kAXSubroleAttribute) as? String ?? "-"
        let title = value(w, kAXTitleAttribute) as? String ?? ""
        print("\(subrole) \(title.prefix(60).debugDescription) \(frontURL(app, window: w))")
    }
default:
    FileHandle.standardError.write(Data("usage: browser-front BUNDLE url | bar | tabs | tab-titles | close-if TEXT | close-front | close-marked TEXT | close-titled TEXT | new-tab | type TEXT | open-tab TEXT | dump [DEPTH] | windows [DEPTH] | window-list\n".utf8))
    exit(64)
}
