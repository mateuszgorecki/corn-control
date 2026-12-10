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
    /// `AXParent`; `nil` at the top or when it can't be read.
    func parent(_ node: Node) throws -> Node?
    /// The two nodes are the same element.
    func same(_ a: Node, _ b: Node) -> Bool
}

/// A breadth-first walk of one window that stops at web areas (their content is the page, not the
/// browser) and looks for the page URL and the address bar.
public struct WindowSearch<Node> {
    /// `AXURL` of the first web area that has one and is no browser overlay (`isBrowserUI`).
    public var webAreaURL: String?
    public var hasWebArea = false
    /// The first text field or combo box inside a toolbar, else the first one anywhere outside web areas.
    public var addressBar: Node?
    /// The walk covered the whole window: it didn't stop at `budget` and every role and child list it
    /// needed could be read (the subtree of a node whose role can't be read counts as unread).
    public var complete = true
    /// A scroll area outside web areas lists no children: a content host that shows something it
    /// doesn't expose (Yab's page after a tab switch, or one still loading), so no proof of "no page".
    public var emptyContentHost = false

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
            // A role that can't be read may be the page's web area or its host: nothing below it (a
            // frame's URL, a field in the page) is trusted, and the window isn't searched to the end.
            guard let role = try tree.role(node) else { unread = true; continue }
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
            if role == "AXScrollArea", children.isEmpty { emptyContentHost = true }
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

    /// Parent steps `focusedPage` takes at most.
    public static var ancestorBudget: Int { 200 }

    /// What the app's focused element says about the page, when the walk from the window can't reach
    /// it: some browsers (Yab after a tab switch) host the page's web area out of process and list it as
    /// nobody's child, yet its parents still lead to the window. The page is the outermost web area
    /// between `focused` and `window` (an inner one is a frame).
    /// - `.url`: the chain ends at `window`, every role on it can be read, and the outermost web area
    ///   has a URL that is no browser UI.
    /// - `.unsearched`: the chain ends at `window` but a role on it can't be read (it may be the real
    ///   page above a frame), or the chain is longer than `ancestorBudget`; the window may hold a page
    ///   nobody can name.
    /// - `nil`: no evidence about this window (focus in another window, no URL, browser UI, or the
    ///   chain broke).
    public static func focusedPage<Tree: WindowTree>(focused: Node, window: Node, in tree: Tree) throws -> WindowSnapshot.WebArea?
    where Tree.Node == Node {
        var node: Node? = focused
        // The URL of the outermost web area so far; replaced by every web area further up.
        var pageURL: String?
        // A role on the chain couldn't be read; it counts only once the chain reaches `window`.
        var unknownRole = false
        for _ in 0 ..< ancestorBudget {
            guard let n = node else { return nil }
            if tree.same(n, window) {
                if unknownRole { return .unsearched }
                guard let pageURL, !isBrowserUI(pageURL) else { return nil }
                return .url(pageURL)
            }
            if let role = try tree.role(n) {
                if role == "AXWebArea" { pageURL = try tree.url(n) }
            } else {
                unknownRole = true
            }
            node = try tree.parent(n)
        }
        return .unsearched
    }

    /// `webArea`, or what the app's focused element says (`focusedPage`) when the walk found no page
    /// URL: its page URL, or uncertainty that keeps the window from reading as `absent`. `focused` is
    /// asked only then.
    public func webArea<Tree: WindowTree>(window: Node, focused: () throws -> Node?, in tree: Tree) throws -> WindowSnapshot.WebArea
    where Tree.Node == Node {
        guard webAreaURL == nil, let node = try focused(),
              let page = try Self.focusedPage(focused: node, window: window, in: tree) else { return webArea }
        if case .url = page { return page }
        return webArea == .absent ? page : webArea
    }

    /// What the walk says about the page content, for `WindowSnapshot.webArea`. Only a whole window
    /// without a web area or an empty content host is `absent`, the positive evidence of "no page".
    public var webArea: WindowSnapshot.WebArea {
        if let webAreaURL { return .url(webAreaURL) }
        if hasWebArea { return .withoutURL }
        return complete && !emptyContentHost ? .absent : .unsearched
    }
}
