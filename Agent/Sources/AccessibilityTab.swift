import AppKit
import ApplicationServices
import CornCore

/// Tier 2 for one running browser process: the URL of its focused window through Accessibility, and
/// the block page typed into its address bar. Requests go to one process on a queue of its own, each
/// with a bounded wait, like tier 1.
final class AXSession: @unchecked Sendable {
    let pid: pid_t
    private let app: AXUIElement
    private let queue: DispatchQueue
    /// Touched on `queue` only.
    private var prepared = false
    /// Kept across scans, so a focused address bar the agent left behind still reads as the page.
    private let tab: AXTab

    /// Set once for the whole process, before the first session makes a request.
    private static let bounded: Bool = AXClient.boundEveryRequest()

    init(pid: pid_t) {
        self.pid = pid
        if !Self.bounded { AgentLog.say("could not set the Accessibility timeout") }
        app = AXUIElementCreateApplication(pid)
        tab = AXTab(pid: pid, app: app)
        queue = DispatchQueue(label: "pl.mateusz.corncontrol.agent.ax.\(pid)")
    }

    /// Reads the focused window, sends a blocked tab to the first block page that takes or closes it,
    /// and calls `done` on the main actor.
    func scan(policy: EffectivePolicy, pages: [BlockPage], firstPage: Int,
              done: @escaping @MainActor @Sendable (ScanResult) -> Void) {
        queue.async { [self] in
            prepareOnce()
            // The tab waits for the browser itself after each write, so no extra settle time.
            let redirector = Redirector(pages: pages, policy: policy, settle: {})
            let result = scanNow(redirector: redirector, firstPage: firstPage)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(result) } }
        }
    }

    /// Gecko browsers build their web content tree only for assistive apps that ask for it.
    private func prepareOnce() {
        guard !prepared else { return }
        prepared = true
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    static let unreadable = "no readable page URL and no proof of an empty window in the focused window"

    private func scanNow(redirector: Redirector, firstPage: Int) -> ScanResult {
        do {
            let original: String
            switch try tab.read() {
            case let .present(u): original = u
            case .absent: return ScanResult(outcome: .answered, frontRead: true)
            case .unreadable: return ScanResult(outcome: .unreadable, detail: Self.unreadable)
            }
            guard let block = redirector.block(for: original) else { return ScanResult(outcome: .answered, frontURL: original, frontRead: true) }
            var result = ScanResult(outcome: .answered, frontURL: original, frontRead: true)
            switch try redirector.redirectOrClose(tab, original: original, block: block, first: firstPage) {
            case let .redirected(target, page):
                result.redirected.append((original, target))
                result.acceptedPage = page
            case .closed:
                result.closed.append(original)
            case .moved:
                break
            case .unreadable:
                return ScanResult(outcome: .unreadable, detail: Self.unreadable)
            case .refused:
                return ScanResult(outcome: .refused, detail: "kept \(original) and its tab, or its close could not be confirmed")
            }
            return result
        } catch let failure as TabFailure {
            switch failure {
            case let .denied(why): return ScanResult(outcome: nil, detail: why)  // the permission is checked live
            case let .timedOut(why): return ScanResult(outcome: .timedOut, detail: why)
            case let .gone(why): return ScanResult(outcome: nil, detail: why)
            }
        } catch {
            return ScanResult(outcome: .answered, detail: "\(error)")
        }
    }
}

/// The front tab of a browser's focused window, through Accessibility. The window is read again on
/// every call, because navigating or closing a tab rebuilds the tree; `FocusedTabReader` decides what
/// it shows. Used on its session's queue only.
final class AXTab: ClosableTab {
    struct Rejected: Error, CustomStringConvertible {
        var description: String
    }

    let pid: pid_t
    let app: AXUIElement
    private var reader = FocusedTabReader()

    /// How long a write waits for the browser to show a new address.
    static let changeWait: TimeInterval = 1.5

    init(pid: pid_t, app: AXUIElement) {
        self.pid = pid
        self.app = app
    }

    func read() throws -> TabReading { reader.read(try snapshot()) }

    func snapshot() throws -> WindowSnapshot {
        guard let window = try AX.element(app, kAXFocusedWindowAttribute, top: true) else {
            return WindowSnapshot(window: nil, windowCount: (try AX.value(app, kAXWindowsAttribute) as? [AXUIElement])?.count)
        }
        let found = try AXWindowSearch(window: window)
        var s = WindowSnapshot(window: Int(bitPattern: CFHash(window)), title: try AX.string(window, kAXTitleAttribute))
        if let u = found.webAreaURL {
            s.webArea = .url(u)
        } else if found.hasWebArea {
            s.webArea = .withoutURL
        } else if !found.complete {
            s.webArea = .unsearched
        }
        if let bar = found.addressBar {
            s.addressBar = .init(focused: try AX.bool(bar, kAXFocusedAttribute) == true, text: try AX.string(bar, kAXValueAttribute))
        }
        if s.webArea == .absent, s.addressBar == nil { s.otherWindowReadable = try otherWindowIsReadable(than: window) }
        return s
    }

    /// Whether another window of the process has a web area or an address bar, so the focused one is a
    /// settings or downloads window, not a browser UI tier 2 doesn't know.
    private func otherWindowIsReadable(than focused: AXUIElement) throws -> Bool {
        let windows = (try AX.value(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        for w in windows where !CFEqual(w, focused) {
            let found = try AXWindowSearch(window: w)
            if found.hasWebArea || found.addressBar != nil { return true }
        }
        return false
    }

    /// Focuses the address bar, types `url` and confirms it (the `AXConfirm` action, then Return).
    func setURL(_ url: String) throws {
        let before = try read()
        guard let window = try AX.element(app, kAXFocusedWindowAttribute, top: true),
              let bar = try AXWindowSearch(window: window).addressBar
        else { throw Rejected(description: "no address bar") }
        try AX.check(AXUIElementSetAttributeValue(bar, kAXFocusedAttribute as CFString, kCFBooleanTrue), "focus the address bar")
        try AX.check(AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, url as CFString), "set the address bar")
        if AXUIElementPerformAction(bar, kAXConfirmAction as CFString) == .success, try waitForChange(from: before, newURL: true) { return }
        Keys.post(Keys.returnKey, to: pid)
        _ = try waitForChange(from: before, newURL: true)
    }

    /// `⌘W` to this process only. What the reader saw stays: only a different URL, window or page
    /// confirms the close.
    func close() throws {
        let before = try read()
        Keys.post(Keys.wKey, flags: .maskCommand, to: pid)
        _ = try waitForChange(from: before, newURL: false)
    }

    /// Waits until the window reads differently from `before`: a different URL after a write (a page
    /// in the middle of loading reads as nothing), anything readable after ⌘W (the window may be gone).
    private func waitForChange(from before: TabReading, newURL: Bool) throws -> Bool {
        let end = Date().addingTimeInterval(Self.changeWait)
        while Date() < end {
            usleep(50_000)
            let now = try read()
            guard now != before, now != .unreadable else { continue }
            if !newURL { return true }
            if case .present = now { return true }
        }
        return false
    }
}

/// A breadth-first walk of one window that stops at web areas (their content is the page, not the
/// browser) and looks for the page URL and the address bar.
struct AXWindowSearch {
    /// `AXURL` of the first web area that has one.
    var webAreaURL: String?
    var hasWebArea = false
    /// The first text field or combo box inside a toolbar, else the first one anywhere outside web areas.
    var addressBar: AXUIElement?
    /// The walk covered the whole window (it didn't stop at `budget`).
    var complete = true

    /// Nodes visited at most, so a huge or cyclic tree can't stall the scan.
    static let budget = 3000

    init(window: AXUIElement) throws {
        var queue: [(AXUIElement, Bool)] = [(window, false)]
        var visited = 0
        var looseField: AXUIElement?
        while !queue.isEmpty, visited < Self.budget {
            let (node, inToolbar) = queue.removeFirst()
            visited += 1
            let role = try AX.string(node, kAXRoleAttribute) ?? ""
            switch role {
            case "AXWebArea":
                hasWebArea = true
                if webAreaURL == nil, let u = try AX.url(node, kAXURLAttribute) { webAreaURL = u }
                continue
            case kAXTextFieldRole, kAXComboBoxRole:
                if inToolbar, addressBar == nil { addressBar = node }
                if looseField == nil { looseField = node }
                continue
            default:
                break
            }
            if webAreaURL != nil, addressBar != nil { break }
            for child in try AX.children(node) { queue.append((child, inToolbar || role == kAXToolbarRole)) }
        }
        if !queue.isEmpty, webAreaURL == nil || addressBar == nil { complete = false }
        if addressBar == nil { addressBar = looseField }
    }
}

/// Thin wrappers over the AX C API that turn "can't reach the app" into `TabFailure`.
enum AX {
    static func value(_ e: AXUIElement, _ name: String, top: Bool = false) throws -> CFTypeRef? {
        var out: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(e, name as CFString, &out)
        switch err {
        case .success: return out
        case .apiDisabled: throw TabFailure.denied("Accessibility is not allowed for the agent")
        case .cannotComplete: throw TabFailure.timedOut("no Accessibility answer within \(AXClient.timeout) s")
        case .invalidUIElement where top: throw TabFailure.gone("the process has no Accessibility element")
        default: return nil
        }
    }

    static func element(_ e: AXUIElement, _ name: String, top: Bool = false) throws -> AXUIElement? {
        guard let v = try value(e, name, top: top), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func string(_ e: AXUIElement, _ name: String) throws -> String? { try value(e, name) as? String }

    static func bool(_ e: AXUIElement, _ name: String) throws -> Bool? { (try value(e, name) as? NSNumber)?.boolValue }

    static func url(_ e: AXUIElement, _ name: String) throws -> String? {
        let v = try value(e, name)
        if let u = v as? URL { return u.absoluteString }
        return v as? String
    }

    static func children(_ e: AXUIElement) throws -> [AXUIElement] {
        (try value(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    /// Throws `TabFailure` for a lost app, `AXTab.Rejected` for anything else that failed.
    static func check(_ err: AXError, _ what: String) throws {
        switch err {
        case .success: return
        case .apiDisabled: throw TabFailure.denied("Accessibility is not allowed for the agent")
        case .cannotComplete: throw TabFailure.timedOut("no Accessibility answer within \(AXClient.timeout) s")
        default: throw AXTab.Rejected(description: "can't \(what) (AXError \(err.rawValue))")
        }
    }
}

/// Key presses posted to one process (they need the Accessibility permission too).
enum Keys {
    static let returnKey: CGKeyCode = 0x24
    static let wKey: CGKeyCode = 0x0D

    static func post(_ key: CGKeyCode, flags: CGEventFlags = [], to pid: pid_t) {
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else { continue }
            e.flags = flags
            e.postToPid(pid)
        }
    }
}
