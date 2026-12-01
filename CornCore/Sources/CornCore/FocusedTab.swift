import Foundation

/// What tier 2 found in a browser's focused window; the agent gathers it through Accessibility.
public struct WindowSnapshot: Hashable, Sendable {
    /// The page content of the window.
    public enum WebArea: Hashable, Sendable {
        case absent
        /// A web area that doesn't expose `AXURL`.
        case withoutURL
        case url(String)
    }

    /// The address bar text field.
    public struct Bar: Hashable, Sendable {
        /// It has keyboard focus: the user (or the agent) is typing in it.
        public var focused: Bool
        public var text: String?

        public init(focused: Bool, text: String?) {
            self.focused = focused
            self.text = text
        }
    }

    /// Identity of the focused window; `nil` when the browser has no window.
    public var window: Int?
    /// The window title, which follows the front tab's page title.
    public var title: String?
    public var webArea: WebArea
    public var addressBar: Bar?
    /// Another window of the process has a web area or an address bar.
    public var otherWindowReadable: Bool

    public init(window: Int?, title: String? = nil, webArea: WebArea = .absent, addressBar: Bar? = nil,
                otherWindowReadable: Bool = false) {
        self.window = window
        self.title = title
        self.webArea = webArea
        self.addressBar = addressBar
        self.otherWindowReadable = otherWindowReadable
    }
}

/// What tier 2 reads from the focused window.
public enum TabReading: Hashable, Sendable {
    case url(String)
    /// A known absence of a page address: no window, an empty bar, search text, someone typing in the
    /// bar of a page not seen before, or a settings window next to readable browser windows.
    case none
    /// A UI tier 2 can't read: a web area without `AXURL` and no address bar, or no window of the
    /// browser with either. Counts as a tier failure.
    case unknown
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

    public init() {}

    public mutating func read(_ s: WindowSnapshot) -> TabReading {
        guard let window = s.window else { return .none }
        if case let .url(u) = s.webArea { return remember(u, in: s, window) }
        guard let bar = s.addressBar else {
            if s.webArea == .withoutURL { return .unknown }
            return s.otherWindowReadable ? .none : .unknown
        }
        if bar.focused {
            if let seen, seen.window == window, seen.title == s.title { return .url(seen.url) }
            return .none
        }
        guard let u = bar.text.flatMap(AddressBar.url(from:)) else { return .none }
        return remember(u, in: s, window)
    }

    private mutating func remember(_ url: String, in s: WindowSnapshot, _ window: Int) -> TabReading {
        seen = Seen(window: window, title: s.title, url: url)
        return .url(url)
    }
}
