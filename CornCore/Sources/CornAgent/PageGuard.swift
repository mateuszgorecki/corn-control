import CornCore
import Foundation

/// What the agent did about a blocked page.
public enum PageAction: Hashable, Sendable {
    /// The window no longer showed the page when it was read again: nothing was sent.
    case moved
    /// `Ctrl+W` went to that window only, and reading it back showed the page gone.
    case closedTab(window: String)
    /// The page couldn't be made to go without closing the browser (why).
    case closeBrowser(String)
}

/// Makes a blocked page go away, in order, each step read back: (1) the block page in the tab is not offered on
/// Linux (no browser lets AT-SPI confirm an address bar it set, see `Linux/README.md`); (2) `Ctrl+W` to exactly the
/// compositor window that shows it, only while it still shows the blocked address; (3) otherwise the caller closes
/// the browser. Nothing is ever typed into whatever has focus, and no window of another process is touched.
public struct PageGuard {
    /// The compositor; `nil` without one the agent knows (then step 2 is skipped).
    public var compositor: Compositor?
    /// Reads one window of the browser again; `nil` when it is gone.
    public var reread: (AccessibleRef) throws -> WindowReading?
    /// Whether an address is blocked now.
    public var blocked: (String) -> Bool
    /// How long `Ctrl+W` gets to take effect.
    public var wait: TimeInterval = 1.5
    /// Waits between read-backs.
    public var pause: () -> Void = { usleep(50_000) }
    public var now: () -> Date = Date.init

    public init(compositor: Compositor?, reread: @escaping (AccessibleRef) throws -> WindowReading?, blocked: @escaping (String) -> Bool) {
        self.compositor = compositor
        self.reread = reread
        self.blocked = blocked
    }

    /// Whether a window reading still shows a blocked page; `nil` when it can't be told (an address unread).
    func showsBlocked(_ w: WindowReading?) -> Bool? {
        guard let w else { return false }
        if w.pages.contains(where: { $0.url.map(blocked) ?? false }) { return true }
        return w.pages.allSatisfy { $0.url != nil } ? false : nil
    }

    /// Acts on the blocked page shown in `window` of process `pid`, whose AT-SPI tree lists `frames` windows.
    public func act(window: WindowReading, pid: Int32, frames: Int) throws -> PageAction {
        guard let compositor else { return .closeBrowser("no compositor to send Ctrl+W to its window") }
        let target: CompositorWindow
        do {
            let mine = try compositor.windows().filter { $0.pid == pid }
            let titled = mine.filter { $0.title == window.title }
            if titled.count == 1 {
                target = titled[0]
            } else if titled.isEmpty, mine.count == 1, frames == 1 {
                target = mine[0]
            } else {
                return .closeBrowser("\(titled.count) of its \(mine.count) \(compositor.name) windows match the window that shows it")
            }
        } catch {
            return .closeBrowser("\(compositor.name) didn't list the windows: \(error)")
        }
        // Read back right before the key: only a window that still shows the blocked address gets it.
        switch showsBlocked(try reread(window.frame)) {
        case false?: return .moved
        case nil: return .closeBrowser("the window couldn't be read again before Ctrl+W")
        case true?: break
        }
        do {
            try compositor.sendShortcut("CTRL", "W", to: target.address)
        } catch {
            return .closeBrowser("\(compositor.name) refused Ctrl+W: \(error)")
        }
        let end = now().addingTimeInterval(wait)
        repeat {
            pause()
            if showsBlocked(try reread(window.frame)) == false { return .closedTab(window: target.address) }
        } while now() < end
        return .closeBrowser("the window still showed it \(wait) s after Ctrl+W")
    }
}
