import Foundation

/// The parts of a browser window's accessibility tree that tier 2 reads; the agent answers them through
/// Accessibility, tests through a fake tree.
public protocol WindowTree {
    associatedtype Node
    /// `AXRole`; `nil` when it can't be read.
    func role(_ node: Node) throws -> String?
    /// `AXURL` of a web area; `nil` when it has none.
    func url(_ node: Node) throws -> String?
    /// The child list; `[]` for a node that demonstrably has no children, `nil` when the list can't be
    /// read (an error or a value that is no list), which is no proof that nothing is below.
    func children(_ node: Node) throws -> [Node]?
}

/// A breadth-first walk of one window that stops at web areas (their content is the page, not the
/// browser) and looks for the page URL and the address bar.
public struct WindowSearch<Node> {
    /// `AXURL` of the first web area that has one and is no browser overlay (`isBrowserUI`).
    public var webAreaURL: String?
    public var hasWebArea = false
    /// The first text field or combo box inside a toolbar, else the first one anywhere outside web areas.
    public var addressBar: Node?
    /// The walk covered the whole window: it didn't stop at `budget` and every child list it needed
    /// could be read.
    public var complete = true

    /// Nodes visited at most, so a huge or cyclic tree can't stall the scan.
    public static var budget: Int { 3000 }

    public init<Tree: WindowTree>(window: Node, in tree: Tree) throws where Tree.Node == Node {
        var queue: [(Node, Bool)] = [(window, false)]
        var visited = 0
        var looseField: Node?
        var unread = false
        while !queue.isEmpty, visited < Self.budget {
            let (node, inToolbar) = queue.removeFirst()
            visited += 1
            let role = try tree.role(node) ?? ""
            switch role {
            case "AXWebArea":
                hasWebArea = true
                if webAreaURL == nil, let u = try tree.url(node), !Self.isBrowserUI(u) { webAreaURL = u }
                continue
            case "AXTextField", "AXComboBox":
                if inToolbar, addressBar == nil { addressBar = node }
                if looseField == nil { looseField = node }
                continue
            default:
                break
            }
            if webAreaURL != nil, addressBar != nil { break }
            guard let children = try tree.children(node) else { unread = true; continue }
            for child in children { queue.append((child, inToolbar || role == "AXToolbar")) }
        }
        if !queue.isEmpty || unread, webAreaURL == nil || addressBar == nil { complete = false }
        if addressBar == nil { addressBar = looseField }
    }

    /// A web area of the browser's own interface laid over the page, not a page: Chromium's overlays
    /// such as the address bar popup (`chrome://omnibox-popup.top-chrome/`) and Gecko's dialogs
    /// (`chrome://global/content/commonDialog.xhtml`, `chrome://browser/content/…`). It can sit above
    /// the page in the tree, so it never counts as the page URL. Internal pages shown in a tab
    /// (`chrome://new-tab-page/`, `chrome://settings/`; Gecko's are `about:`) stay readable as the page.
    public static func isBrowserUI(_ url: String) -> Bool {
        guard let u = URL(string: url), u.scheme?.lowercased() == "chrome", let host = u.host?.lowercased() else { return false }
        return host.hasSuffix(".top-chrome") || (["global", "browser"].contains(host) && u.path.hasPrefix("/content/"))
    }

    /// What the walk says about the page content, for `WindowSnapshot.webArea`.
    public var webArea: WindowSnapshot.WebArea {
        if let webAreaURL { return .url(webAreaURL) }
        if hasWebArea { return .withoutURL }
        return complete ? .absent : .unsearched
    }
}
