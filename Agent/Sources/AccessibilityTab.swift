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
    /// The blocked URL last left alone because it was only remembered (logged once). Touched on `queue` only.
    private var heldBack: String?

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
    /// `now` stamps the stops (the daemon's time).
    func scan(policy: EffectivePolicy, pages: [BlockPage], firstPage: Int, now: @escaping @Sendable () -> Date,
              done: @escaping @MainActor @Sendable (ScanResult) -> Void) {
        queue.async { [self] in
            prepareOnce()
            // The tab waits for the browser itself after each write, so no extra settle time.
            let redirector = Redirector(pages: pages, policy: policy, settle: {})
            let result = scanNow(redirector: redirector, firstPage: firstPage, now: now)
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

    private func scanNow(redirector: Redirector, firstPage: Int, now: () -> Date) -> ScanResult {
        do {
            let reading = try tab.read()
            let original: String
            switch reading {
            case let .present(u): original = u
            case .absent: return ScanResult(outcome: .answered, frontRead: true)
            case .unreadable: return ScanResult(outcome: .unreadable, detail: Self.unreadable)
            }
            let block: Block
            let step = redirector.step(for: reading, remembered: tab.lastReadRemembered)
            switch step {
            case .leave:
                heldBack = nil
                return ScanResult(outcome: .answered, frontURL: original, frontRead: true)
            case let .holdBack(caught):
                // Metered as the page, but no answer: a field that stays focused moves the browser on to tier 4.
                noteHeldBack(original, block: caught)
                return ScanResult(outcome: step.outcome, detail: "\(NormalizedURL.logged(original)) only remembered behind a focused field",
                                  frontURL: original, frontRead: true)
            case let .redirect(caught):
                heldBack = nil
                block = caught
            }
            var result = ScanResult(outcome: .answered, frontURL: original, frontRead: true)
            let outcome = try redirector.redirectOrClose(tab, original: original, block: block, first: firstPage)
            switch outcome {
            case .redirected, .closed:
                // Tier 2 sees the focused window only: the tab is the browser's front one.
                result.sweep.left(original, to: outcome, block: block, tab: "\(pid)/focused", at: now())
            case .moved:
                break
            case .unreadable:
                return ScanResult(outcome: .unreadable, detail: Self.unreadable)
            case .refused:
                return ScanResult(outcome: .refused, detail: "kept \(NormalizedURL.logged(original)) and its tab, or its close could not be confirmed")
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

    /// Logs once per URL that a blocked URL tier 2 only remembers (a focused field over a page that no
    /// longer shows its URL) was left alone; a fresh reading of it is still redirected.
    private func noteHeldBack(_ url: String, block: Block) {
        guard heldBack != url else { return }
        heldBack = url
        AgentLog.say("pid \(pid) via accessibility: not redirecting \(NormalizedURL.logged(url)) (rule \(block.loggedRule(matching: url)) of \"\(block.name)\"): "
            + "only remembered behind a focused field, the window doesn't show it now; counts as unreadable "
            + "(tier 4 after \(TierTracker.unreadableLimit) in a row)")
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
    /// How long `AXConfirm` gets before Return is pressed too: some bars (Gecko) accept the action and
    /// do nothing, and the block page must still show within 2 s.
    static let confirmWait: TimeInterval = 0.3

    init(pid: pid_t, app: AXUIElement) {
        self.pid = pid
        self.app = app
    }

    func read() throws -> TabReading { reader.read(try snapshot()) }

    /// The last `read` gave the URL remembered behind a focused field, not one the window shows now.
    var lastReadRemembered: Bool { reader.remembered }

    func snapshot() throws -> WindowSnapshot {
        guard let window = try AX.element(app, kAXFocusedWindowAttribute, top: true) else {
            return WindowSnapshot(window: nil, windowCount: (try AX.value(app, kAXWindowsAttribute) as? [AXUIElement])?.count)
        }
        let found = try AXWindowSearch(window: window)
        let webArea = try found.webArea(window: window, focused: { try AX.element(app, kAXFocusedUIElementAttribute) }, in: AXTree())
        var s = WindowSnapshot(window: Int(bitPattern: CFHash(window)), title: try AX.string(window, kAXTitleAttribute),
                               webArea: webArea)
        if let bar = found.addressBar {
            s.addressBar = .init(focused: try AX.bool(bar, kAXFocusedAttribute), text: try AX.string(bar, kAXValueAttribute))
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
        try type(url, into: bar)
        if AXUIElementPerformAction(bar, kAXConfirmAction as CFString) == .success,
           try waitForChange(from: before, newURL: true, within: Self.confirmWait) { return }
        Keys.post(Keys.returnKey, to: pid)
        _ = try waitForChange(from: before, newURL: true, within: Self.changeWait)
    }

    /// Sets the bar's value until it reads back as `url`: a Gecko bar that is still taking focus puts
    /// its own text back over the first write.
    private func type(_ url: String, into bar: AXUIElement) throws {
        for attempt in 0 ..< 4 {
            if attempt > 0 { usleep(30_000) }
            try AX.check(AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, url as CFString), "set the address bar")
            if try AX.string(bar, kAXValueAttribute) == url { return }
        }
    }

    /// `⌘W` to this process only. What the reader saw stays: only a different URL, window or page
    /// confirms the close.
    func close() throws {
        let before = try read()
        Keys.post(Keys.wKey, flags: .maskCommand, to: pid)
        _ = try waitForChange(from: before, newURL: false, within: Self.changeWait)
    }

    /// Waits until the window reads differently from `before`: a different URL after a write (a page
    /// in the middle of loading reads as nothing), anything readable after ⌘W (the window may be gone).
    private func waitForChange(from before: TabReading, newURL: Bool, within wait: TimeInterval) throws -> Bool {
        let end = Date().addingTimeInterval(wait)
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

/// The window walk of `WindowSearch` over the live Accessibility tree.
struct AXTree: WindowTree {
    func role(_ node: AXUIElement) throws -> String? { try AX.string(node, kAXRoleAttribute) }
    func url(_ node: AXUIElement) throws -> String? { try AX.url(node, kAXURLAttribute) }
    func children(_ node: AXUIElement) throws -> [AXUIElement]? { try AX.children(node) }
    func parent(_ node: AXUIElement) throws -> AXUIElement? { try AX.element(node, kAXParentAttribute) }
    func same(_ a: AXUIElement, _ b: AXUIElement) -> Bool { CFEqual(a, b) }
}

typealias AXWindowSearch = WindowSearch<AXUIElement>

extension WindowSearch where Node == AXUIElement {
    init(window: AXUIElement) throws { try self.init(window: window, in: AXTree()) }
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

    /// `[]` for a leaf (no value, or no such attribute); `nil` when the list can't be read or is no list.
    static func children(_ e: AXUIElement) throws -> [AXUIElement]? {
        var out: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &out)
        switch err {
        case .success: return out as? [AXUIElement]
        case .noValue, .attributeUnsupported: return []
        case .apiDisabled: throw TabFailure.denied("Accessibility is not allowed for the agent")
        case .cannotComplete: throw TabFailure.timedOut("no Accessibility answer within \(AXClient.timeout) s")
        default: return nil
        }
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
