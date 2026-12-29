import CornCore
import Foundation

/// One AT-SPI object: the bus name of the application that owns it and its object path.
public struct AccessibleRef: Hashable, Sendable, CustomStringConvertible {
    public var bus: String
    public var path: String

    public init(bus: String, path: String) {
        self.bus = bus
        self.path = path
    }

    public var description: String { "\(bus)\(path)" }

    /// The root of an application on the accessibility bus.
    public static func root(of bus: String) -> AccessibleRef { AccessibleRef(bus: bus, path: "/org/a11y/atspi/accessible/root") }
}

/// The AT-SPI roles and states the tab reader looks at (`atspi-constants.h`).
public enum AccessibleRole {
    public static let frame: UInt32 = 23
    public static let documentWeb: UInt32 = 95
}

/// A state set (`GetState`: two 32-bit words).
public struct AccessibleStates: Hashable, Sendable {
    public var words: [UInt32]

    public init(words: [UInt32]) { self.words = words }

    public init(_ states: [Int]) {
        var w: [UInt32] = [0, 0]
        for s in states { w[s / 32] |= 1 << UInt32(s % 32) }
        words = w
    }

    public func contains(_ state: Int) -> Bool {
        state / 32 < words.count && words[state / 32] & (1 << UInt32(state % 32)) != 0
    }

    public static let showing = 25
    public static let defunct = 6
}

/// The AT-SPI reads the tab reader makes of one browser. Each call throws `DBusFailure` when the browser doesn't
/// answer within the time limit or is gone; tests answer from a fake tree.
public protocol AccessibleTree {
    func role(_ node: AccessibleRef) throws -> UInt32
    func states(_ node: AccessibleRef) throws -> AccessibleStates
    func children(_ node: AccessibleRef) throws -> [AccessibleRef]
    /// The accessible name (a frame's is its window title).
    func name(_ node: AccessibleRef) throws -> String
    /// The attributes of the `Document` interface (`DocURL`, `URI`, `MimeType`, …), which the browser sets from
    /// the loaded document, never from its content.
    func documentAttributes(_ node: AccessibleRef) throws -> [String: String]
}

/// A page a browser window shows (the active tab's top-level document).
public struct PageReading: Hashable, Sendable {
    public var document: AccessibleRef
    /// The address; `nil` when the document doesn't give one this engine is trusted for.
    public var url: String?

    public init(document: AccessibleRef, url: String?) {
        self.document = document
        self.url = url
    }
}

/// What the reader found in one top-level window of a browser.
public struct WindowReading: Hashable, Sendable {
    public var frame: AccessibleRef
    /// The window title (the frame's name), to find the compositor's window for it.
    public var title: String
    /// The showing top-level documents: the active tab, or two in a split view.
    public var pages: [PageReading]
    /// Top-level documents that are not showing (Gecko lists background tabs).
    public var hiddenPages: Int
    /// The whole window was searched within the budget.
    public var complete: Bool

    public init(frame: AccessibleRef, title: String, pages: [PageReading], hiddenPages: Int = 0, complete: Bool = true) {
        self.frame = frame
        self.title = title
        self.pages = pages
        self.hiddenPages = hiddenPages
        self.complete = complete
    }

    /// The window shows a page, or demonstrably none (searched to the end without any document).
    public var readable: Bool { pages.allSatisfy { $0.url != nil } && (complete || !pages.isEmpty) }
}

/// Reads the pages of a browser's windows from its accessibility tree. Only roles, states and the document's
/// attributes decide, never a page's text; the walk stops at each top-level document, so nothing inside a page (an
/// iframe's document, a field that looks like an address bar) is ever looked at.
public enum TabReader {
    /// Objects visited per window at most, so a huge or cyclic tree can't stall the agent.
    public static let budget = 1500

    /// The address of `attributes` for `engine`: Gecko's `DocURL`, Chromium's `URI`; for an engine not known (a
    /// browser only its `.desktop` file names), the first of them that isn't empty.
    public static func address(_ attributes: [String: String], engine: LinuxBrowserEngine?) -> String? {
        let keys: [String] = switch engine {
        case .gecko: ["DocURL"]
        case .chromium: ["URI"]
        case nil: ["DocURL", "URI"]
        }
        for key in keys {
            if let value = attributes[key]?.trimmingCharacters(in: .whitespaces), !value.isEmpty { return value }
        }
        return nil
    }

    /// The windows (frames) below the application root `app`.
    public static func windows(app: AccessibleRef, engine: LinuxBrowserEngine?, in tree: AccessibleTree) throws -> [WindowReading] {
        var out: [WindowReading] = []
        for child in try tree.children(app) where try tree.role(child) == AccessibleRole.frame {
            out.append(try window(child, engine: engine, in: tree))
        }
        return out
    }

    /// One window: a breadth-first walk from the frame that stops at documents.
    public static func window(_ frame: AccessibleRef, engine: LinuxBrowserEngine?, in tree: AccessibleTree) throws -> WindowReading {
        var queue = try tree.children(frame)[...]
        var seen: Set<AccessibleRef> = [frame]
        var pages: [PageReading] = []
        var hidden = 0
        var visited = 0
        while visited < budget, let node = queue.popFirst() {
            guard seen.insert(node).inserted else { continue }
            visited += 1
            if try tree.role(node) == AccessibleRole.documentWeb {
                let states = try tree.states(node)
                if states.contains(AccessibleStates.defunct) { continue }
                if states.contains(AccessibleStates.showing) {
                    pages.append(PageReading(document: node, url: address(try tree.documentAttributes(node), engine: engine)))
                } else {
                    hidden += 1
                }
                continue
            }
            queue.append(contentsOf: try tree.children(node))
        }
        return WindowReading(frame: frame, title: try tree.name(frame), pages: pages, hiddenPages: hidden, complete: queue.isEmpty)
    }

    /// Reads one window again, for the read-back after an action; `nil` when the frame is gone.
    public static func reread(_ frame: AccessibleRef, engine: LinuxBrowserEngine?, in tree: AccessibleTree) throws -> WindowReading? {
        do {
            if try tree.states(frame).contains(AccessibleStates.defunct) { return nil }
            return try window(frame, engine: engine, in: tree)
        } catch DBusFailure.rejected(_) {
            // The object no longer exists.
            return nil
        }
    }
}
