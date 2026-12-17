import Foundation

/// What tier 2 found in a browser's focused window; the agent gathers it through Accessibility.
public struct WindowSnapshot: Hashable, Sendable {
    /// The page content of the window.
    public enum WebArea: Hashable, Sendable {
        /// The whole window was searched and has no web area.
        case absent
        /// A web area that doesn't expose `AXURL`.
        case withoutURL
        /// The search stopped before it covered the window, or found a content host that exposes
        /// nothing, so a page may be there.
        case unsearched
        case url(String)
    }

    /// The address bar text field.
    public struct Bar: Hashable, Sendable {
        /// It has keyboard focus: the user (or the agent) is typing in it. `nil` when `AXFocused` can't
        /// be read, which counts as focused: the text may be typed, not loaded.
        public var focused: Bool?
        /// Its `AXValue`; `nil` when the value is missing or not a string, which is not an empty bar.
        public var text: String?

        public init(focused: Bool?, text: String?) {
            self.focused = focused
            self.text = text
        }
    }

    /// Identity of the focused window; `nil` when none could be read.
    public var window: Int?
    /// How many windows the process lists; `nil` when the list can't be read. Only `0` proves that a
    /// missing focused window means "no page".
    public var windowCount: Int?
    /// The window title, which follows the front tab's page title.
    public var title: String?
    public var webArea: WebArea
    public var addressBar: Bar?
    /// Another window of the process has a web area or an address bar.
    public var otherWindowReadable: Bool

    public init(window: Int?, windowCount: Int? = nil, title: String? = nil, webArea: WebArea = .absent,
                addressBar: Bar? = nil, otherWindowReadable: Bool = false) {
        self.window = window
        self.windowCount = windowCount
        self.title = title
        self.webArea = webArea
        self.addressBar = addressBar
        self.otherWindowReadable = otherWindowReadable
    }
}

/// What reading a tab gives. Only positive evidence makes a tab `absent`; anything that can't be read
/// is `unreadable`, never "fine".
public enum TabReading: Hashable, Sendable {
    /// The tab shows this URL.
    case present(String)
    /// The tab demonstrably shows no page address: the browser has no window, the address bar holds
    /// no URL (empty or search text), or a settings window is in front of readable browser windows.
    case absent
    /// Nothing tier 2 can trust: a missing or non-string value, a web area without `AXURL` and no
    /// usable address bar, a bar being typed in on a page not seen before. Counts as a tier failure.
    case unreadable
}

/// Turns window snapshots into the front tab's URL for one browser process. Keeps the last URL it
/// saw, so a focused address bar still reads as that URL while the same window shows the same page
/// (title); only a different window, a different title or a different URL replaces it.
public struct FocusedTabReader: Hashable, Sendable {
    struct Seen: Hashable, Sendable {
        var window: Int
        var title: String?
        var url: String
    }

    private(set) var seen: Seen?
    /// The last `read` gave the remembered URL, not one the window shows now. Only the window and title
    /// tie it to the page, and a title can stay the same on another page of the site.
    public private(set) var remembered = false

    public init() {}

    /// The reading rule of tier 2, in order: the web area's `AXURL`, then the address bar (its text only
    /// when it is known not to be focused); a missing window, bar or value is `unreadable` unless
    /// something proves there is no page.
    public mutating func read(_ s: WindowSnapshot) -> TabReading {
        remembered = false
        guard let window = s.window else { return s.windowCount == 0 ? .absent : .unreadable }
        if case let .url(u) = s.webArea { return remember(u, in: s, window) }
        guard let bar = s.addressBar else {
            return s.webArea == .absent && s.otherWindowReadable ? .absent : .unreadable
        }
        if bar.focused != false {
            if let seen, seen.window == window, seen.title == s.title {
                remembered = true
                return .present(seen.url)
            }
            return s.webArea == .absent ? .absent : .unreadable
        }
        guard let text = bar.text else { return .unreadable }
        guard let u = AddressBar.url(from: text) else { return .absent }
        return remember(u, in: s, window)
    }

    private mutating func remember(_ url: String, in s: WindowSnapshot, _ window: Int) -> TabReading {
        seen = Seen(window: window, title: s.title, url: url)
        return .present(url)
    }
}

/// What a tier-2 scan does with the focused window's reading.
public enum FocusedTabStep: Equatable, Sendable {
    /// No page, or a URL no block catches: the scan answered.
    case leave
    /// A blocked URL the window shows now: redirect it.
    case redirect(Block)
    /// A blocked URL only remembered behind a focused field. It is not written over: the page may have moved
    /// on under the same title (Yab after a tab switch), and the field may be the one the user is typing a new
    /// address in. It is no answer either: the scan counts as `unreadable`, so a field that stays focused over
    /// it moves the browser on to tier 4 after `TierTracker.unreadableLimit` scans, like any other window
    /// tier 2 can't read.
    case holdBack(Block)

    /// The outcome the scan reports to its tier's tracker (`redirect` reports what the redirect did).
    public var outcome: TierTracker.Outcome { if case .holdBack = self { .unreadable } else { .answered } }
}

extension Redirector {
    /// The step for `reading`; `remembered`: the reader gave the URL remembered behind a focused field.
    public func step(for reading: TabReading, remembered: Bool) -> FocusedTabStep {
        guard case let .present(url) = reading, let block = block(for: url) else { return .leave }
        return remembered ? .holdBack(block) : .redirect(block)
    }
}
