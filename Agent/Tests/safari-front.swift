// Helper for dev-live.sh: what Safari's focused window really shows, read through Accessibility
// (the process running the check needs the Accessibility permission).
//
//   safari-front url              prints the AXURL of the focused window's web area (empty if none)
//   safari-front tabs             prints how many tabs the focused window has
//   safari-front close-if TEXT    ⌘W to Safari when that URL contains TEXT; waits until the window
//                                 has one tab less
import AppKit
import ApplicationServices

func value(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    var out: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &out) == .success ? out : nil
}

func frontURL(_ app: AXUIElement) -> String {
    guard let w = value(app, kAXFocusedWindowAttribute) else { return "" }
    var queue = [w as! AXUIElement]
    var visited = 0
    while !queue.isEmpty, visited < 3000 {
        let e = queue.removeFirst()
        visited += 1
        if value(e, kAXRoleAttribute) as? String == "AXWebArea" {
            if let u = value(e, kAXURLAttribute) as? URL { return u.absoluteString }
            continue
        }
        queue += (value(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }
    return ""
}

/// Tabs of the focused window: the radio buttons of its tab bar (web content is not walked).
func tabCount(_ app: AXUIElement) -> Int {
    guard let w = value(app, kAXFocusedWindowAttribute) else { return 0 }
    var queue = [w as! AXUIElement]
    var count = 0
    var visited = 0
    while !queue.isEmpty, visited < 3000 {
        let e = queue.removeFirst()
        visited += 1
        let role = value(e, kAXRoleAttribute) as? String
        if role == "AXWebArea" { continue }
        if role == "AXRadioButton" { count += 1 }
        queue += (value(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }
    return count
}

guard AXIsProcessTrusted() else {
    FileHandle.standardError.write(Data("safari-front: this process has no Accessibility permission\n".utf8))
    exit(2)
}
guard let safari = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").first else { exit(1) }
let app = AXUIElementCreateApplication(safari.processIdentifier)
let args = CommandLine.arguments
switch args.count > 1 ? args[1] : "" {
case "url":
    print(frontURL(app))
case "tabs":
    print(tabCount(app))
case "close-if" where args.count > 2:
    let before = frontURL(app)
    guard before.contains(args[2]) else { print("front tab is not \(args[2]): \(before)"); exit(1) }
    let tabs = tabCount(app)
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: 0x0D, keyDown: down)!
        e.flags = .maskCommand
        e.postToPid(safari.processIdentifier)
    }
    func closed() -> Bool { tabs > 1 ? tabCount(app) < tabs : frontURL(app) != before }
    for _ in 0 ..< 20 where !closed() { usleep(100_000) }
    if !closed() { print("tab not closed"); exit(1) }
default:
    FileHandle.standardError.write(Data("usage: safari-front url | tabs | close-if TEXT\n".utf8))
    exit(64)
}
