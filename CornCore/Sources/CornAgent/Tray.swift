import CornCore
import Foundation

/// What the tray icon shows: whether corn-controld answers, the blocks in force and their state, the least
/// allowance left, and the daemon's problems. Built from what the agent has anyway (the effective policy it
/// enforces, whether its last fetch reached the daemon, the last status it read), so the icon asks nothing more.
/// Minutes are whole, so the state changes (and the bar hears of it) at most once a minute while nothing else does.
public struct TrayState: Hashable, Sendable {
    public struct Line: Hashable, Sendable {
        public var name: String
        /// "blocking", "12 min of allowance left".
        public var state: String
    }

    /// The daemon answered the agent's last fetch; `nil` before the first one.
    public var reachable: Bool?
    public var active: [Line]
    /// Whole minutes, rounded up.
    public var leastAllowanceLeft: Int?
    /// The daemon's own problems (the agent's silence, outages), each a sentence.
    public var problems: [String]

    public init(reachable: Bool?, active: [Line] = [], leastAllowanceLeft: Int? = nil, problems: [String] = []) {
        self.reachable = reachable
        self.active = active
        self.leastAllowanceLeft = leastAllowanceLeft
        self.problems = problems
    }

    /// The state for `policy` (`nil` before the agent has one), the last fetch and the last status read.
    public init(policy: EffectivePolicy?, reachable: Bool?, status: StatusReport?) {
        self.reachable = reachable
        var least: TimeInterval?
        active = (policy?.active ?? []).map { a in
            switch a.state {
            case .blocking:
                return Line(name: a.block.name, state: "blocking")
            case let .metering(_, remaining):
                least = min(least ?? remaining, remaining)
                return Line(name: a.block.name, state: "\(StatusText.duration(remaining)) of allowance left")
            }
        }
        leastAllowanceLeft = least.map { Int(($0 / 60).rounded(.up)) }
        let lines = reachable == false ? [] : (status?.silenceLines ?? [])
        problems = lines.map { $0.prefix(1).uppercased() + $0.dropFirst() }
    }

    public static let iconName = "pl.mateusz.corncontrol"
    /// Another icon while corn-controld can't be reached.
    public static let offlineIconName = "pl.mateusz.corncontrol-offline"

    public var iconName: String { reachable == false ? Self.offlineIconName : Self.iconName }

    /// `Active`, or `NeedsAttention` while the daemon can't be reached or has a problem. Never `Passive`: a bar may
    /// hide a passive item.
    public var status: String { reachable == false || !problems.isEmpty ? "NeedsAttention" : "Active" }

    /// The tooltip's text under its title.
    public var tooltip: String {
        if reachable == false { return "corn-controld can't be reached" }
        var parts = [active.isEmpty ? "No blocks active" : "\(active.count) block\(active.count == 1 ? "" : "s") active"]
        if let least = leastAllowanceLeft { parts.append("\(least) min of allowance left") }
        if !problems.isEmpty { parts.append("\(problems.count) problem\(problems.count == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    /// The menu: what is in force or why nothing is known, the problems, then "Open corn-control". There is no
    /// Quit: the agent enforces the blocks.
    public var menu: [TrayMenuItem] {
        var items: [TrayMenuItem] = []
        if reachable == false {
            items.append(.text("corn-controld can't be reached"))
        } else if active.isEmpty {
            items.append(.text("No blocks active"))
        } else {
            items.append(.text("Active now:"))
            items += active.map { .text("\($0.name): \($0.state)") }
        }
        if !problems.isEmpty {
            items.append(.separator)
            items += problems.map { .text($0) }
        }
        items.append(.separator)
        items.append(.open)
        return items
    }
}

/// One entry of the tray's menu.
public enum TrayMenuItem: Hashable, Sendable {
    /// A line that does nothing (shown greyed out).
    case text(String)
    case separator
    /// "Open corn-control": starts the window, or raises it.
    case open

    public var label: String {
        switch self {
        case let .text(s): s
        case .separator: ""
        case .open: "Open corn-control"
        }
    }
}

/// Follows the owner of `org.kde.StatusNotifierWatcher` (the bar, or a watcher it runs): the item registers with
/// each new owner, so the icon appears when the bar starts after the agent and comes back after the bar restarts.
/// Only the bus itself may tell of a new owner.
public struct WatcherTracker: Hashable, Sendable {
    public static let name = "org.kde.StatusNotifierWatcher"
    public static let path = "/StatusNotifierWatcher"
    /// The match rule for the bus's signal of a new watcher owner.
    public static let match = "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='\(name)'"

    /// The watcher's unique name, `nil` while there is none.
    public private(set) var owner: String?

    public init() {}

    /// The owner found at the start (`nil`: none yet); returns whether to register with it.
    public mutating func started(owner: String?) -> Bool {
        self.owner = owner.flatMap { $0.isEmpty ? nil : $0 }
        return self.owner != nil
    }

    /// A signal on the connection; returns whether to register (a new watcher came).
    public mutating func signal(_ s: DBusSignal) -> Bool {
        guard s.sender == "org.freedesktop.DBus", s.interface == "org.freedesktop.DBus", s.member == "NameOwnerChanged",
              s.arguments.count == 3, s.arguments[0].string == Self.name, let new = s.arguments[2].string
        else { return false }
        let next = new.isEmpty ? nil : new
        defer { owner = next }
        return next != nil && next != owner
    }
}

/// Who may call the tray's objects: the bar, which is the watcher's owner or the owner of a
/// `org.kde.StatusNotifierHost-…` name. Any other caller is refused, whatever it asks.
public struct TrayCallers: Hashable, Sendable {
    public static let hostPrefix = "org.kde.StatusNotifierHost"
    /// The match rule for the bus's signals of new owners of `org.kde.…` names: a host that comes or goes is followed
    /// from the signal itself, so a new bar is answered at once and no lookup is needed.
    public static let match = "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0namespace='org.kde'"

    /// The owners of the watcher's and the hosts' names (well-known name → unique name): from the last lookup, then
    /// kept up to date by the bus's signals.
    public private(set) var owners: [String: String] = [:]
    /// When they were last looked up; an unknown caller makes a new lookup at most once a second, whatever names came
    /// and went meanwhile.
    public private(set) var lookedUp: TimeInterval?

    public init() {}

    /// The unique names allowed now.
    public var allowed: Set<String> { Set(owners.values) }

    /// Whether `sender` may call; `lookup` gives the owners of the watcher's and the hosts' names now, and runs only
    /// for a caller not allowed yet, at most once a second.
    public mutating func allows(_ sender: String, at now: TimeInterval, lookup: () -> [String: String]) -> Bool {
        if owners.values.contains(sender) { return true }
        if let lookedUp, now - lookedUp < 1, now >= lookedUp { return false }
        lookedUp = now
        owners = lookup()
        return owners.values.contains(sender)
    }

    /// The names whose owners may call, from all names on the bus.
    public static func names(_ all: [String]) -> [String] {
        all.filter { $0 == WatcherTracker.name || $0.hasPrefix(hostPrefix + "-") || $0 == hostPrefix }
    }

    /// A signal on the connection: the bus telling of a new owner of the watcher's or a host's name (or of none) is
    /// taken as it says. Returns whether it was one. A program that keeps taking and dropping a host name so costs
    /// no lookup.
    public mutating func signal(_ s: DBusSignal) -> Bool {
        guard s.sender == "org.freedesktop.DBus", s.interface == "org.freedesktop.DBus", s.member == "NameOwnerChanged",
              s.arguments.count == 3, let name = s.arguments[0].string, !Self.names([name]).isEmpty, let new = s.arguments[2].string
        else { return false }
        owners[name] = new.isEmpty ? nil : new
        return true
    }
}

/// The tray icon's two objects as the bar sees them: `/StatusNotifierItem` (`org.kde.StatusNotifierItem`) and its
/// menu `/MenuBar` (`com.canonical.dbusmenu`), with their properties and introspection. A call answers from the
/// state; the only thing any call can make happen is opening the window (`opens`).
public struct TrayService: Sendable {
    public static let itemPath = "/StatusNotifierItem"
    public static let menuPath = "/MenuBar"
    public static let itemInterface = "org.kde.StatusNotifierItem"
    public static let menuInterface = "com.canonical.dbusmenu"
    public static let properties = "org.freedesktop.DBus.Properties"
    public static let introspectable = "org.freedesktop.DBus.Introspectable"
    public static let peer = "org.freedesktop.DBus.Peer"
    /// The menu item that opens the window (`0` is the root).
    public static let openID: Int32 = 1

    public private(set) var state: TrayState
    /// Raised each time the menu's items change (`LayoutUpdated`).
    public private(set) var revision: UInt32 = 1

    public init(state: TrayState) { self.state = state }

    /// What a call answers, and whether it opens the window.
    public struct Outcome: Hashable, Sendable {
        public var answer: DBusAnswer
        public var opens = false
        /// An XDG activation token the bar gave for the next activation, which lets the window take the focus.
        public var token: String?
    }

    /// The signals that tell the bar what changed, for a new state.
    public mutating func update(_ next: TrayState) -> [(path: String, interface: String, member: String, values: [DBusOut])] {
        guard next != state else { return [] }
        let old = state
        state = next
        var out: [(String, String, String, [DBusOut])] = []
        if old.iconName != next.iconName { out.append((Self.itemPath, Self.itemInterface, "NewIcon", [])) }
        if old.tooltip != next.tooltip || old.iconName != next.iconName { out.append((Self.itemPath, Self.itemInterface, "NewToolTip", [])) }
        if old.status != next.status { out.append((Self.itemPath, Self.itemInterface, "NewStatus", [.string(next.status)])) }
        if old.menu != next.menu {
            revision &+= 1
            out.append((Self.menuPath, Self.menuInterface, "LayoutUpdated", [.uint32(revision), .int32(0)]))
        }
        return out.map { (path: $0.0, interface: $0.1, member: $0.2, values: $0.3) }
    }

    /// The answer to `call`, from a caller already allowed (`TrayCallers`).
    public func handle(_ call: DBusCall) -> Outcome {
        let args = call.arguments
        switch (call.path, call.interface, call.member) {
        case (_, Self.peer, "Ping"):
            return Outcome(answer: .values([]))
        case (Self.itemPath, Self.introspectable, "Introspect"):
            return Outcome(answer: .values([.string(Self.itemXML)]))
        case (Self.menuPath, Self.introspectable, "Introspect"):
            return Outcome(answer: .values([.string(Self.menuXML)]))
        case ("/", Self.introspectable, "Introspect"):
            return Outcome(answer: .values([.string(Self.rootXML)]))
        case (Self.itemPath, Self.properties, "Get"), (Self.menuPath, Self.properties, "Get"):
            guard args.count == 2, let iface = args[0].string, let name = args[1].string else { return Self.invalid }
            guard let value = properties(path: call.path, interface: iface)?[name] else {
                return Outcome(answer: .error(name: DBusAnswer.unknownProperty, text: "no property \(name)"))
            }
            return Outcome(answer: .values([.variant(value)]))
        case (Self.itemPath, Self.properties, "GetAll"), (Self.menuPath, Self.properties, "GetAll"):
            guard args.count == 1, let iface = args[0].string else { return Self.invalid }
            return Outcome(answer: .values([.properties(properties(path: call.path, interface: iface) ?? [:])]))
        case (Self.itemPath, Self.properties, "Set"), (Self.menuPath, Self.properties, "Set"):
            return Outcome(answer: .error(name: "org.freedesktop.DBus.Error.PropertyReadOnly", text: "read-only"))
        case (Self.itemPath, Self.itemInterface, "Activate"):
            // A click on the icon opens the window.
            return Outcome(answer: .values([]), opens: true)
        case (Self.itemPath, Self.itemInterface, "ProvideXdgActivationToken"):
            return Outcome(answer: .values([]), token: args.first?.string)
        case (Self.itemPath, Self.itemInterface, "SecondaryActivate"), (Self.itemPath, Self.itemInterface, "ContextMenu"),
             (Self.itemPath, Self.itemInterface, "Scroll"):
            return Outcome(answer: .values([]))
        case (Self.menuPath, Self.menuInterface, "GetLayout"):
            guard args.count >= 2, let parent = args[0].int32 else { return Self.invalid }
            let depth = args[1].int32 ?? -1
            guard let layout = layout(parent, depth: depth) else {
                return Outcome(answer: .error(name: DBusAnswer.invalidArgs, text: "no menu item \(parent)"))
            }
            return Outcome(answer: .values([.uint32(revision), layout]))
        case (Self.menuPath, Self.menuInterface, "GetGroupProperties"):
            let ids = args.first?.items?.compactMap(\.int32) ?? []
            let wanted = ids.isEmpty ? [0] + entries.map(\.id) : ids
            let found = Set(wanted).sorted().compactMap { id in itemProperties(id).map { DBusOut.structure([.int32(id), .properties($0)]) } }
            return Outcome(answer: .values([.array(element: "(ia{sv})", found)]))
        case (Self.menuPath, Self.menuInterface, "GetProperty"):
            guard args.count == 2, let id = args[0].int32, let name = args[1].string, let value = itemProperties(id)?[name] else {
                return Self.invalid
            }
            return Outcome(answer: .values([.variant(value)]))
        case (Self.menuPath, Self.menuInterface, "Event"):
            guard args.count >= 2, let id = args[0].int32, let event = args[1].string else { return Self.invalid }
            return Outcome(answer: .values([]), opens: id == Self.openID && event == "clicked")
        case (Self.menuPath, Self.menuInterface, "EventGroup"):
            let events = args.first?.items ?? []
            let opens = events.contains { e in
                guard let parts = e.items, parts.count >= 2 else { return false }
                return parts[0].int32 == Self.openID && parts[1].string == "clicked"
            }
            return Outcome(answer: .values([.array(element: "i", [])]), opens: opens)
        case (Self.menuPath, Self.menuInterface, "AboutToShow"):
            return Outcome(answer: .values([.bool(false)]))
        case (Self.menuPath, Self.menuInterface, "AboutToShowGroup"):
            return Outcome(answer: .values([.array(element: "i", []), .array(element: "i", [])]))
        case (Self.itemPath, _, _), (Self.menuPath, _, _):
            return Outcome(answer: .error(name: DBusAnswer.unknownMethod, text: "no method \(call.interface).\(call.member)"))
        default:
            return Outcome(answer: .error(name: DBusAnswer.unknownObject, text: "no object \(call.path)"))
        }
    }

    private static let invalid = Outcome(answer: .error(name: DBusAnswer.invalidArgs, text: "unexpected arguments"))

    // MARK: Properties

    func properties(path: String, interface: String) -> [String: DBusOut]? {
        switch (path, interface) {
        case (Self.itemPath, Self.itemInterface):
            return [
                "Category": .string("SystemServices"),
                "Id": .string("corn-control"),
                "Title": .string("corn-control"),
                "Status": .string(state.status),
                "WindowId": .int32(0),
                "IconName": .string(state.iconName),
                // Pixmaps too, so a bar that can't load the named icon (its image loader failing) still draws it.
                "IconPixmap": TrayPixmaps.value(state.iconName),
                "OverlayIconName": .string(""),
                "AttentionIconName": .string(state.iconName),
                "AttentionIconPixmap": TrayPixmaps.value(state.iconName),
                "ToolTip": .structure([.string(state.iconName), .array(element: "(iiay)", []), .string("corn-control"), .string(state.tooltip)]),
                "ItemIsMenu": .bool(false),
                "Menu": .objectPath(Self.menuPath),
            ]
        case (Self.menuPath, Self.menuInterface):
            return ["Version": .uint32(3), "TextDirection": .string("ltr"), "Status": .string("normal"), "IconThemePath": .array(element: "s", [])]
        default:
            return nil
        }
    }

    /// The menu's items with their IDs: "Open corn-control" is always `openID`, the others count from 2.
    var entries: [(id: Int32, item: TrayMenuItem)] {
        var next: Int32 = 2
        return state.menu.map { item in
            if item == .open { return (Self.openID, item) }
            defer { next += 1 }
            return (next, item)
        }
    }

    func itemProperties(_ id: Int32) -> [String: DBusOut]? {
        if id == 0 { return ["children-display": .string("submenu")] }
        guard let item = entries.first(where: { $0.id == id })?.item else { return nil }
        switch item {
        case .separator: return ["type": .string("separator")]
        case let .text(s): return ["label": .string(s), "enabled": .bool(false)]
        case .open: return ["label": .string(item.label), "enabled": .bool(true)]
        }
    }

    /// Item `id` with its children down to `depth` levels; any negative depth (the caller's, e.g. `Int32.min`) is "no
    /// limit". Only the root has children, so this goes one level down at most.
    func layout(_ id: Int32, depth: Int32) -> DBusOut? {
        guard let props = itemProperties(id) else { return nil }
        let below: Int32 = depth < 0 ? -1 : depth > 0 ? depth - 1 : 0
        let children: [DBusOut] = id == 0 && depth != 0
            ? entries.compactMap { e in layout(e.id, depth: below).map { DBusOut.variant($0) } }
            : []
        return .structure([.int32(id), .properties(props), .array(element: "v", children)])
    }

    // MARK: Introspection

    static let rootXML = """
        <!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
        <node><node name="StatusNotifierItem"/><node name="MenuBar"/></node>
        """

    static let common = """
        <interface name="org.freedesktop.DBus.Introspectable"><method name="Introspect"><arg type="s" direction="out"/></method></interface>
        <interface name="org.freedesktop.DBus.Properties">
        <method name="Get"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="out"/></method>
        <method name="GetAll"><arg type="s" direction="in"/><arg type="a{sv}" direction="out"/></method>
        </interface>
        """

    static let itemXML = """
        <!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
        <node>\(common)
        <interface name="org.kde.StatusNotifierItem">
        <property name="Category" type="s" access="read"/><property name="Id" type="s" access="read"/>
        <property name="Title" type="s" access="read"/><property name="Status" type="s" access="read"/>
        <property name="WindowId" type="i" access="read"/><property name="IconName" type="s" access="read"/>
        <property name="IconPixmap" type="a(iiay)" access="read"/><property name="OverlayIconName" type="s" access="read"/>
        <property name="AttentionIconName" type="s" access="read"/><property name="AttentionIconPixmap" type="a(iiay)" access="read"/>
        <property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
        <property name="ItemIsMenu" type="b" access="read"/><property name="Menu" type="o" access="read"/>
        <method name="ContextMenu"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
        <method name="Activate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
        <method name="SecondaryActivate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
        <method name="Scroll"><arg type="i" direction="in"/><arg type="s" direction="in"/></method>
        <method name="ProvideXdgActivationToken"><arg type="s" direction="in"/></method>
        <signal name="NewIcon"/><signal name="NewToolTip"/><signal name="NewStatus"><arg type="s"/></signal>
        </interface></node>
        """

    static let menuXML = """
        <!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
        <node>\(common)
        <interface name="com.canonical.dbusmenu">
        <property name="Version" type="u" access="read"/><property name="TextDirection" type="s" access="read"/>
        <property name="Status" type="s" access="read"/><property name="IconThemePath" type="as" access="read"/>
        <method name="GetLayout"><arg type="i" direction="in"/><arg type="i" direction="in"/><arg type="as" direction="in"/>
        <arg type="u" direction="out"/><arg type="(ia{sv}av)" direction="out"/></method>
        <method name="GetGroupProperties"><arg type="ai" direction="in"/><arg type="as" direction="in"/><arg type="a(ia{sv})" direction="out"/></method>
        <method name="GetProperty"><arg type="i" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="out"/></method>
        <method name="Event"><arg type="i" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="in"/><arg type="u" direction="in"/></method>
        <method name="EventGroup"><arg type="a(isvu)" direction="in"/><arg type="ai" direction="out"/></method>
        <method name="AboutToShow"><arg type="i" direction="in"/><arg type="b" direction="out"/></method>
        <method name="AboutToShowGroup"><arg type="ai" direction="in"/><arg type="ai" direction="out"/><arg type="ai" direction="out"/></method>
        <signal name="ItemsPropertiesUpdated"><arg type="a(ia{sv})"/><arg type="a(ias)"/></signal>
        <signal name="LayoutUpdated"><arg type="u"/><arg type="i"/></signal>
        <signal name="ItemActivationRequested"><arg type="i"/><arg type="u"/></signal>
        </interface></node>
        """
}

extension TrayPixmaps {
    /// Each icon's pixmaps as an `a(iiay)` value, decoded once.
    static let values: [String: DBusOut] = encoded.mapValues { pixmaps in
        .array(element: "(iiay)", pixmaps.compactMap { pixmap in
            Data(base64Encoded: pixmap.argb, options: .ignoreUnknownCharacters).map {
                .structure([.int32(pixmap.size), .int32(pixmap.size), .array(element: "y", $0.map(DBusOut.byte))])
            }
        })
    }

    /// The pixmaps of the icon named `name`; none for another name.
    static func value(_ name: String) -> DBusOut { values[name] ?? .array(element: "(iiay)", []) }
}
