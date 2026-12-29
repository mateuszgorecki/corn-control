import CornAgent
import CornCore
import Foundation
import Testing

/// An accessibility tree made of synthetic nodes; it logs every read so a test can tell what the reader looked at.
final class FakeTree: AccessibleTree {
    struct Node {
        var role: UInt32
        var states: [Int] = []
        var name = ""
        var attributes: [String: String] = [:]
        var children: [String] = []
    }

    var nodes: [String: Node]
    /// Whether the browser offers `Collection.GetMatches`.
    var collection: Bool
    private(set) var reads: [String] = []

    init(_ nodes: [String: Node], collection: Bool = true) {
        self.nodes = nodes
        self.collection = collection
    }

    static func ref(_ id: String) -> AccessibleRef { AccessibleRef(bus: ":1.7", path: "/n/\(id)") }
    private func id(_ r: AccessibleRef) -> String { String(r.path.dropFirst(3)) }

    private func node(_ r: AccessibleRef, _ what: String) throws -> Node {
        reads.append("\(what) \(id(r))")
        guard let n = nodes[id(r)] else { throw DBusFailure.rejected("org.freedesktop.DBus.Error.UnknownObject: \(id(r))") }
        return n
    }

    func role(_ node: AccessibleRef) throws -> UInt32 { try self.node(node, "role").role }
    func states(_ node: AccessibleRef) throws -> AccessibleStates { AccessibleStates(try self.node(node, "states").states) }
    func children(_ node: AccessibleRef) throws -> [AccessibleRef] { try self.node(node, "children").children.map(Self.ref) }
    func name(_ node: AccessibleRef) throws -> String { try self.node(node, "name").name }
    func documentAttributes(_ node: AccessibleRef) throws -> [String: String] { try self.node(node, "attributes").attributes }

    func parent(_ node: AccessibleRef) throws -> AccessibleRef? {
        reads.append("parent \(id(node))")
        return nodes.first { $0.value.children.contains(id(node)) }.map { Self.ref($0.key) }
    }

    /// Like `GetMatches`: every web document below `frame`, in documents too, in tree order.
    func documents(in frame: AccessibleRef, showing: Bool, limit: Int32) throws -> [AccessibleRef]? {
        guard collection else { return nil }
        var out: [AccessibleRef] = []
        func walk(_ id: String) {
            guard let n = nodes[id] else { return }
            for c in n.children {
                if let child = nodes[c], child.role == AccessibleRole.documentWeb, !showing || child.states.contains(AccessibleStates.showing) {
                    out.append(Self.ref(c))
                }
                walk(c)
            }
        }
        walk(self.id(frame))
        return limit > 0 ? Array(out.prefix(Int(limit))) : out
    }
}

let docWeb = AccessibleRole.documentWeb
let showing = AccessibleStates.showing
let pushButton: UInt32 = 43
let entry: UInt32 = 79
let panel: UInt32 = 39

/// A Gecko-like window: the active tab shows an allowed page whose content holds a text field with a blocked address
/// and an iframe of a blocked page; a background tab has a blocked page too.
func geckoWindow() -> [String: FakeTree.Node] {
    [
        "app": .init(role: 75, children: ["frame"]),
        "frame": .init(role: AccessibleRole.frame, states: [showing], name: "Allowed — Browser", children: ["toolbar", "panel"]),
        "toolbar": .init(role: 62, states: [showing], children: ["urlbar"]),
        "urlbar": .init(role: entry, states: [showing], name: "https://site.example/ok"),
        "panel": .init(role: panel, states: [showing], children: ["tab1", "tab2"]),
        "tab1": .init(role: docWeb, states: [showing], attributes: ["DocURL": "https://site.example/ok", "URI": "https://wrong.example/"],
                      children: ["field", "iframe"]),
        "field": .init(role: entry, states: [showing], name: "https://site.example/news"),
        "iframe": .init(role: panel, states: [showing], children: ["inner"]),
        "inner": .init(role: docWeb, states: [showing], attributes: ["DocURL": "https://site.example/news/inner"]),
        "tab2": .init(role: docWeb, attributes: ["DocURL": "https://site.example/news/background"]),
    ]
}

@Suite struct TabReaderTests {
    let frame = FakeTree.ref("frame")

    @Test func theAddressIsTheAttributeTheEngineSets() {
        let attributes = ["DocURL": "https://gecko.example/", "URI": "https://chromium.example/"]
        #expect(TabReader.address(attributes, engine: .gecko) == "https://gecko.example/")
        #expect(TabReader.address(attributes, engine: .chromium) == "https://chromium.example/")
        #expect(TabReader.address(attributes, engine: nil) == "https://gecko.example/")
        #expect(TabReader.address(["URI": "https://chromium.example/"], engine: nil) == "https://chromium.example/")
        // An attribute another engine sets doesn't count, and an empty one is no address.
        #expect(TabReader.address(["URI": "https://chromium.example/"], engine: .gecko) == nil)
        #expect(TabReader.address(["DocURL": "  "], engine: .gecko) == nil)
    }

    @Test func aWindowShowsItsActiveTabsDocumentNotWhatIsInsideIt() throws {
        for collection in [true, false] {
            let tree = FakeTree(geckoWindow(), collection: collection)
            let w = try TabReader.window(frame, engine: .gecko, in: tree)
            #expect(w.title == "Allowed — Browser")
            #expect(w.pages == [PageReading(document: FakeTree.ref("tab1"), url: "https://site.example/ok")])
            #expect(w.readable && w.complete)
            // The page's content (the field with an address in it, the iframe's document) is never read.
            #expect(!tree.reads.contains("name field") && !tree.reads.contains("attributes inner"))
            #expect(!tree.reads.contains("name urlbar"))
            if !collection { #expect(!tree.reads.contains("children tab1")) }
        }
    }

    @Test func theBackgroundTabCountsOnlyWhenNothingShows() throws {
        var nodes = geckoWindow()
        nodes["tab1"]!.states = []
        nodes["inner"]!.states = []
        for collection in [true, false] {
            let w = try TabReader.window(frame, engine: .gecko, in: FakeTree(nodes, collection: collection))
            #expect(w.pages.isEmpty && w.hiddenPages >= 1 && w.readable)
        }
    }

    @Test func aDocumentWithoutTheEnginesAddressMakesTheWindowUnreadable() throws {
        var nodes = geckoWindow()
        nodes["tab1"]!.attributes = ["URI": "https://site.example/ok"]
        let w = try TabReader.window(frame, engine: .gecko, in: FakeTree(nodes))
        #expect(w.pages.map(\.url) == [nil])
        #expect(!w.readable)
    }

    @Test func aDefunctDocumentIsLeftOut() throws {
        var nodes = geckoWindow()
        nodes["tab1"]!.states = [showing, AccessibleStates.defunct]
        for collection in [true, false] {
            #expect(try TabReader.window(frame, engine: .gecko, in: FakeTree(nodes, collection: collection)).pages.isEmpty)
        }
    }

    @Test func aSplitViewShowsTwoPages() throws {
        var nodes = geckoWindow()
        nodes["tab2"]!.states = [showing]
        let w = try TabReader.window(frame, engine: .gecko, in: FakeTree(nodes))
        #expect(w.pages.map(\.url) == ["https://site.example/ok", "https://site.example/news/background"])
    }

    @Test func aDocumentWhoseWayUpDoesntReachTheFrameLeavesTheWindowIncomplete() throws {
        // A cycle above the document: the reader gives up after its depth limit.
        let nodes: [String: FakeTree.Node] = [
            "frame": .init(role: AccessibleRole.frame, name: "Loop", children: ["a"]),
            "a": .init(role: panel, children: ["b", "doc"]),
            "b": .init(role: panel, children: ["a"]),
            "doc": .init(role: docWeb, states: [showing], attributes: ["URI": "https://site.example/"]),
        ]
        final class Loop: AccessibleTree {
            let inner: FakeTree
            init(_ inner: FakeTree) { self.inner = inner }
            func role(_ n: AccessibleRef) throws -> UInt32 { try inner.role(n) }
            func states(_ n: AccessibleRef) throws -> AccessibleStates { try inner.states(n) }
            func children(_ n: AccessibleRef) throws -> [AccessibleRef] { try inner.children(n) }
            func name(_ n: AccessibleRef) throws -> String { try inner.name(n) }
            func documentAttributes(_ n: AccessibleRef) throws -> [String: String] { try inner.documentAttributes(n) }
            func documents(in f: AccessibleRef, showing: Bool, limit: Int32) throws -> [AccessibleRef]? { [FakeTree.ref("doc")] }
            // a's parent is b and b's is a: never the frame.
            func parent(_ n: AccessibleRef) throws -> AccessibleRef? { FakeTree.ref(n.path == "/n/a" ? "b" : "a") }
        }
        let w = try TabReader.window(frame, engine: .chromium, in: Loop(FakeTree(nodes)))
        #expect(w.pages.isEmpty && !w.complete && !w.readable)
    }

    @Test func aTreeLargerThanTheBudgetIsIncomplete() throws {
        var nodes: [String: FakeTree.Node] = ["frame": .init(role: AccessibleRole.frame, name: "Huge", children: (0 ..< 2000).map { "p\($0)" })]
        for i in 0 ..< 2000 { nodes["p\(i)"] = .init(role: panel) }
        let tree = FakeTree(nodes, collection: false)
        let w = try TabReader.window(frame, engine: .gecko, in: tree)
        #expect(!w.complete && !w.readable)
        #expect(tree.reads.filter { $0.hasPrefix("role ") }.count == TabReader.budget)
    }

    @Test func windowsAreTheApplicationsFrames() throws {
        var nodes = geckoWindow()
        nodes["app"]!.children = ["frame", "dialog"]
        nodes["dialog"] = .init(role: 16)
        let ws = try TabReader.windows(app: FakeTree.ref("app"), engine: .gecko, in: FakeTree(nodes))
        #expect(ws.map(\.frame) == [frame])
    }

    @Test func readingAGoneWindowAgainGivesNothing() throws {
        var nodes = geckoWindow()
        #expect(try TabReader.reread(frame, engine: .gecko, in: FakeTree(nodes)) != nil)
        nodes["frame"]!.states = [AccessibleStates.defunct]
        #expect(try TabReader.reread(frame, engine: .gecko, in: FakeTree(nodes)) == nil)
        nodes["frame"] = nil
        #expect(try TabReader.reread(frame, engine: .gecko, in: FakeTree(nodes)) == nil)
    }

    @Test func aBrowserThatTimesOutFailsTheWholeRead() {
        final class Hung: AccessibleTree {
            func role(_ n: AccessibleRef) throws -> UInt32 { AccessibleRole.frame }
            func states(_ n: AccessibleRef) throws -> AccessibleStates { AccessibleStates([]) }
            func children(_ n: AccessibleRef) throws -> [AccessibleRef] { [FakeTree.ref("frame")] }
            func name(_ n: AccessibleRef) throws -> String { "" }
            func documentAttributes(_ n: AccessibleRef) throws -> [String: String] { [:] }
            func documents(in f: AccessibleRef, showing: Bool, limit: Int32) throws -> [AccessibleRef]? {
                throw DBusFailure.timedOut("org.a11y.atspi.Collection.GetMatches within 750 ms")
            }
        }
        #expect(throws: DBusFailure.timedOut("org.a11y.atspi.Collection.GetMatches within 750 ms")) {
            try TabReader.windows(app: FakeTree.ref("app"), engine: .gecko, in: Hung())
        }
    }
}

/// Answers D-Bus calls from a closure and logs them, for `AtspiTree`.
final class FakeCaller: DBusCaller {
    struct Call {
        var interface: String
        var method: String
        var arguments: [DBusArgument]
        var timeout: TimeInterval
    }

    var calls: [Call] = []
    var answer: (Call) throws -> [DBusValue]

    init(_ answer: @escaping (Call) throws -> [DBusValue]) { self.answer = answer }

    func call(_ destination: String, _ path: String, _ interface: String, _ method: String, _ arguments: [DBusArgument],
              timeout: TimeInterval) throws -> [DBusValue] {
        let c = Call(interface: interface, method: method, arguments: arguments, timeout: timeout)
        calls.append(c)
        return try answer(c)
    }
}

@Suite struct AtspiTreeTests {
    let frame = AccessibleRef(bus: ":1.7", path: "/org/a11y/atspi/accessible/3")

    @Test func eachCallWaitsAtMostWhatIsLeftOfTheRead() throws {
        let caller = FakeCaller { _ in [.uint32(AccessibleRole.frame)] }
        let tree = AtspiTree(bus: caller, callLimit: 0.75)
        tree.begin(limit: 0.3)
        _ = try tree.role(frame)
        #expect(caller.calls.count == 1 && caller.calls[0].timeout <= 0.3)
        tree.begin(limit: 10)
        _ = try tree.role(frame)
        #expect(caller.calls[1].timeout == 0.75)
    }

    @Test func noCallIsMadeOnceTheReadsTimeIsUp() throws {
        let caller = FakeCaller { _ in
            Thread.sleep(forTimeInterval: 0.1)
            return [.uint32(AccessibleRole.frame)]
        }
        let tree = AtspiTree(bus: caller)
        tree.begin(limit: 0.05)
        _ = try tree.role(frame)
        #expect(throws: DBusFailure.self) { try tree.children(frame) }
        #expect(caller.calls.count == 1)
    }

    @Test func theDocumentSearchAsksForShowingWebDocumentsInOneRequest() throws {
        let caller = FakeCaller { _ in
            [.array([.structure([.string(""), .objectPath("/org/a11y/atspi/accessible/9")]),
                     .structure([.string(":1.7"), .objectPath("/org/a11y/atspi/null")])])]
        }
        let tree = AtspiTree(bus: caller)
        let docs = try tree.documents(in: frame, showing: true, limit: 0)
        #expect(docs == [AccessibleRef(bus: ":1.7", path: "/org/a11y/atspi/accessible/9")])
        let call = try #require(caller.calls.first)
        #expect(call.interface == "org.a11y.atspi.Collection" && call.method == "GetMatches")
        guard case let .matchRule(states, stateMatch, roles, roleMatch) = call.arguments.first else {
            Issue.record("no match rule")
            return
        }
        // SHOWING (25) in the first word, DOCUMENT_WEB (95) in the third; all states, any of the roles.
        #expect(states == [1 << 25, 0] && stateMatch == CollectionMatch.all)
        #expect(roles == [0, 0, Int32.min, 0] && roleMatch == CollectionMatch.any)
        guard call.arguments.count == 4, case .uint32(1) = call.arguments[1], case .int32(0) = call.arguments[2],
              case .bool(true) = call.arguments[3] else {
            Issue.record("sort order, count and traversal not as asked")
            return
        }
    }

    @Test func aBrowserWithoutCollectionGivesNoDocumentList() throws {
        let caller = FakeCaller { _ in throw DBusFailure.rejected("org.freedesktop.DBus.Error.UnknownMethod: no GetMatches") }
        #expect(try AtspiTree(bus: caller).documents(in: frame, showing: false, limit: 1) == nil)
        let refused = FakeCaller { _ in throw DBusFailure.rejected("org.freedesktop.DBus.Error.AccessDenied: no") }
        #expect(throws: DBusFailure.self) { try AtspiTree(bus: refused).documents(in: frame, showing: false, limit: 1) }
    }

    @Test func childrenAndParentNameObjectsOnTheSameBusWhenTheReplyLeavesItOut() throws {
        let caller = FakeCaller { call in
            call.method == "GetChildren"
                ? [.array([.structure([.string(""), .objectPath("/a")]), .structure([.string(":1.9"), .objectPath("/b")]),
                           .structure([.string(""), .objectPath("/org/a11y/atspi/null")])])]
                : [.variant(.structure([.string(""), .objectPath("/org/a11y/atspi/null")]))]
        }
        let tree = AtspiTree(bus: caller)
        #expect(try tree.children(frame) == [AccessibleRef(bus: ":1.7", path: "/a"), AccessibleRef(bus: ":1.9", path: "/b")])
        #expect(try tree.parent(frame) == nil)
    }
}
