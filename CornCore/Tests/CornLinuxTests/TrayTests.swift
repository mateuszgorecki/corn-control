@testable import CornAgent
@testable import CornCore
import Foundation
import Testing

/// A session bus as the tray sees it: the bus's own methods answer from `names` (well-known name → unique owner),
/// the watcher's `RegisterStatusNotifierItem` is recorded, and so are the answers and signals the tray sends.
final class FakeTrayBus: DBusServing, @unchecked Sendable {
    var uniqueName = ":1.5"
    var names: [String: String] = [:]
    private(set) var registered: [(watcher: String, item: String)] = []
    private(set) var answers: [(call: DBusCall, answer: DBusAnswer)] = []
    private(set) var signals: [String] = []
    private(set) var lookups = 0

    func call(_ destination: String, _ path: String, _ interface: String, _ method: String, _ arguments: [DBusArgument],
              timeout: TimeInterval) throws -> [DBusValue] {
        switch (destination, method) {
        case ("org.freedesktop.DBus", "GetNameOwner"):
            guard case let .string(name) = arguments.first, let owner = names[name] else { throw DBusFailure.gone("no owner") }
            return [.string(owner)]
        case ("org.freedesktop.DBus", "ListNames"):
            lookups += 1
            return [.array((["org.freedesktop.DBus"] + names.keys.sorted()).map { .string($0) })]
        case (_, "RegisterStatusNotifierItem"):
            guard names[WatcherTracker.name] == destination, case let .string(item) = arguments.first else {
                throw DBusFailure.gone("no watcher")
            }
            registered.append((destination, item))
            return []
        default:
            throw DBusFailure.rejected("no \(method)")
        }
    }

    func answer(_ call: DBusCall, _ answer: DBusAnswer) { answers.append((call, answer)) }
    func emit(path: String, interface: String, member: String, _ values: [DBusOut]) { signals.append(member) }

    /// The bus's signal that `name` has a new owner (`""`: none).
    func ownerChanged(_ name: String, from old: String, to new: String, sender: String = "org.freedesktop.DBus") -> DBusIncoming {
        if sender == "org.freedesktop.DBus" { names[name] = new.isEmpty ? nil : new }
        return .signal(DBusSignal(sender: sender, path: "/org/freedesktop/DBus", interface: "org.freedesktop.DBus",
                                  member: "NameOwnerChanged", arguments: [.string(name), .string(old), .string(new)]))
    }
}

@Suite struct TrayTests {
    let utc: WeekClock = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return WeekClock(calendar: calendar)
    }()
    let noon = Date(timeIntervalSince1970: 1_799_150_400)  // 2027-01-05 12:00 UTC

    /// "Social" blocks all day; "Reading" has 4 min 10 s of its 10 minutes left today.
    func policy() -> EffectivePolicy {
        let social = Block(name: "Social", web: ["social.test"])
        let reading = Block(name: "Reading", web: ["site.test"], continuousBreak: .allowance(minutes: 10, reset: .day))
        let day = AllowancePeriod(blockID: reading.id, reset: .day, start: Date(timeIntervalSince1970: 1_799_107_200))
        return EffectivePolicy(configuration: Configuration(blocks: [social, reading]), at: noon, usage: [day: 350], clock: utc)
    }

    func call(_ path: String, _ interface: String, _ member: String, _ arguments: [DBusValue] = [], from sender: String = ":1.9")
        -> DBusCall {
        DBusCall(sender: sender, path: path, interface: interface, member: member, arguments: arguments)
    }

    // MARK: What the tray shows

    @Test func theStateListsTheActiveBlocksAndTheLeastAllowanceLeft() {
        let state = TrayState(policy: policy(), reachable: true, status: nil)
        #expect(state.active.map(\.name).sorted() == ["Reading", "Social"])
        #expect(state.active.contains(.init(name: "Social", state: "blocking")))
        #expect(state.active.contains(.init(name: "Reading", state: "5 min of allowance left")))
        #expect(state.leastAllowanceLeft == 5)
        #expect(state.iconName == "pl.mateusz.corncontrol")
        #expect(state.status == "Active")
        #expect(state.tooltip == "2 blocks active · 5 min of allowance left")
        let menu = state.menu.map(\.label)
        #expect(menu.first == "Active now:")
        #expect(menu.contains("Social: blocking"))
        #expect(menu.contains("Reading: 5 min of allowance left"))
        #expect(state.menu.suffix(2) == [.separator, .open])
        #expect(!menu.contains { $0.localizedCaseInsensitiveContains("quit") })
    }

    @Test func withoutBlocksOrPolicyTheMenuSaysSo() {
        let none = TrayState(policy: nil, reachable: true, status: nil)
        #expect(none.menu == [.text("No blocks active"), .separator, .open])
        #expect(none.tooltip == "No blocks active")
        #expect(none.leastAllowanceLeft == nil)
    }

    @Test func anUnreachableDaemonGetsTheOtherIconAndNoStaleProblems() {
        let status = StatusReport(at: noon, blocks: [], outages: [DaemonOutage(from: noon.addingTimeInterval(-7200), to: noon.addingTimeInterval(-3600))])
        let state = TrayState(policy: policy(), reachable: false, status: status)
        #expect(state.iconName == "pl.mateusz.corncontrol-offline")
        #expect(state.status == "NeedsAttention")
        #expect(state.tooltip == "corn-controld can't be reached")
        #expect(state.problems.isEmpty)
        #expect(state.menu == [.text("corn-controld can't be reached"), .separator, .open])
    }

    @Test func theDaemonsProblemsFollowTheBlocks() throws {
        let outage = DaemonOutage(from: noon.addingTimeInterval(-7200), to: noon.addingTimeInterval(-3600))
        let state = TrayState(policy: nil, reachable: true, status: StatusReport(at: noon, blocks: [], outages: [outage]))
        let problem = try #require(state.problems.first)
        #expect(problem.first?.isUppercase == true)
        #expect(problem.lowercased() == outage.summary.lowercased())
        #expect(state.status == "NeedsAttention")
        #expect(state.tooltip == "No blocks active · 1 problem")
        #expect(state.menu == [.text("No blocks active"), .separator, .text(problem), .separator, .open])
    }

    // MARK: The bar's view of the objects

    @Test func theMenuLayoutHasTheOpenItemAndGreyedLines() throws {
        let service = TrayService(state: TrayState(policy: policy(), reachable: true, status: nil))
        let outcome = service.handle(call(TrayService.menuPath, TrayService.menuInterface, "GetLayout", [.int32(0), .int32(-1), .array([])]))
        guard case let .values(values) = outcome.answer else { Issue.record("no layout: \(outcome.answer)"); return }
        #expect(values.map(\.signature) == ["u", "(ia{sv}av)"])
        guard case let .structure(root) = values[1], case let .array(_, children) = root[2] else { Issue.record("bad layout"); return }
        #expect(root[0] == .int32(0))
        let items: [(Int32, [String: DBusOut])] = children.compactMap {
            guard case let .variant(.structure(parts)) = $0, case let .int32(id) = parts[0], case let .array(_, props) = parts[1] else { return nil }
            var dict: [String: DBusOut] = [:]
            for case let .entry(.string(k), .variant(v)) in props { dict[k] = v }
            return (id, dict)
        }
        #expect(items.count == service.state.menu.count)
        let open = try #require(items.first { $0.1["label"] == .string("Open corn-control") })
        #expect(open.0 == TrayService.openID)
        #expect(open.1["enabled"] == .bool(true))
        #expect(items.contains { $0.1["label"] == .string("Social: blocking") && $0.1["enabled"] == .bool(false) })
        #expect(items.contains { $0.1["type"] == .string("separator") })
        #expect(Set(items.map(\.0)).count == items.count)
    }

    /// A bar's `GetLayout` depth is any `Int32`: none may end the agent (in a child process, so a trap fails the test
    /// instead of ending the run). Negative is "no limit", 0 the item alone.
    @Test func anyMenuDepthIsAnsweredWithoutEndingTheAgent() async {
        await #expect(processExitsWith: .success) {
            let service = TrayService(state: TrayState(reachable: true, active: [.init(name: "Social", state: "blocking")]))
            for depth: Int32 in [.min, -2, -1, 0, 1, 2, .max] {
                let outcome = service.handle(DBusCall(sender: ":1.9", path: TrayService.menuPath, interface: TrayService.menuInterface,
                                                      member: "GetLayout", arguments: [.int32(0), .int32(depth), .array([])]))
                guard case let .values(values) = outcome.answer, values.count == 2, case let .structure(root) = values[1],
                      case let .array(_, children) = root[2]
                else { exit(2) }
                if children.count != (depth == 0 ? 0 : service.state.menu.count) { exit(3) }
                // A child item asked for directly never has children of its own.
                let open = service.handle(DBusCall(sender: ":1.9", path: TrayService.menuPath, interface: TrayService.menuInterface,
                                                   member: "GetLayout", arguments: [.int32(TrayService.openID), .int32(depth), .array([])]))
                guard case let .values(v) = open.answer, case let .structure(item) = v[1], item[2] == .array(element: "v", []) else { exit(4) }
            }
        }
    }

    @Test func onlyTheOpenItemOrAClickOnTheIconOpensTheWindow() {
        let service = TrayService(state: TrayState(policy: policy(), reachable: true, status: nil))
        let menu = TrayService.menuPath, iface = TrayService.menuInterface
        #expect(service.handle(call(menu, iface, "Event", [.int32(1), .string("clicked"), .variant(.int32(0)), .uint32(0)])).opens)
        #expect(!service.handle(call(menu, iface, "Event", [.int32(1), .string("hovered"), .variant(.int32(0)), .uint32(0)])).opens)
        #expect(!service.handle(call(menu, iface, "Event", [.int32(2), .string("clicked"), .variant(.int32(0)), .uint32(0)])).opens)
        #expect(service.handle(call(menu, iface, "EventGroup", [.array([.structure([.int32(1), .string("clicked"), .variant(.int32(0)), .uint32(0)])])])).opens)
        #expect(service.handle(call(TrayService.itemPath, TrayService.itemInterface, "Activate", [.int32(0), .int32(0)])).opens)
        for member in ["SecondaryActivate", "ContextMenu", "Scroll"] {
            #expect(!service.handle(call(TrayService.itemPath, TrayService.itemInterface, member, [.int32(0), .int32(0)])).opens)
        }
        let token = service.handle(call(TrayService.itemPath, TrayService.itemInterface, "ProvideXdgActivationToken", [.string("tok")]))
        #expect(token.token == "tok" && !token.opens)
    }

    @Test func propertiesAreReadOnlyAndUnknownCallsAreErrors() {
        let service = TrayService(state: TrayState(policy: nil, reachable: false, status: nil))
        let all = service.handle(call(TrayService.itemPath, TrayService.properties, "GetAll", [.string(TrayService.itemInterface)]))
        guard case let .values(values) = all.answer, case let .array(_, entries) = values.first else { Issue.record("no properties"); return }
        #expect(values.first?.signature == "a{sv}")
        #expect(entries.contains(.entry(.string("IconName"), .variant(.string("pl.mateusz.corncontrol-offline")))))
        #expect(entries.contains(.entry(.string("Menu"), .variant(.objectPath("/MenuBar")))))
        #expect(entries.contains(.entry(.string("ItemIsMenu"), .variant(.bool(false)))))
        let tooltip = service.handle(call(TrayService.itemPath, TrayService.properties, "Get", [.string(TrayService.itemInterface), .string("ToolTip")]))
        guard case let .values(t) = tooltip.answer else { Issue.record("no tooltip"); return }
        #expect(t.first?.signature == "v")
        #expect(t.first == .variant(.structure([.string("pl.mateusz.corncontrol-offline"), .array(element: "(iiay)", []), .string("corn-control"),
                                                .string("corn-controld can't be reached")])))
        let set = service.handle(call(TrayService.itemPath, TrayService.properties, "Set", [.string(TrayService.itemInterface), .string("Status"), .variant(.string("Passive"))]))
        #expect(set.answer == .error(name: "org.freedesktop.DBus.Error.PropertyReadOnly", text: "read-only"))
        if case .error(DBusAnswer.unknownMethod, _) = service.handle(call(TrayService.itemPath, TrayService.itemInterface, "Quit")).answer {} else {
            Issue.record("Quit answered")
        }
        if case .error(DBusAnswer.unknownObject, _) = service.handle(call("/org/x", TrayService.itemInterface, "Activate")).answer {} else {
            Issue.record("another object answered")
        }
    }

    /// A bar whose image loader fails draws the pixmaps instead of the named icon: both sizes, in the state's colour.
    @Test(arguments: [(true, [0x2e, 0x7d, 0x32]), (false, [0x61, 0x61, 0x61])] as [(Bool, [Int])])
    func eachIconComesWithPixmapsABarCanDrawWithoutLoadingIt(reachable: Bool, background: [Int]) {
        let service = TrayService(state: TrayState(policy: nil, reachable: reachable, status: nil))
        for property in ["IconPixmap", "AttentionIconPixmap"] {
            let answer = service.handle(call(TrayService.itemPath, TrayService.properties, "Get", [.string(TrayService.itemInterface), .string(property)]))
            guard case let .values(v) = answer.answer, case let .variant(.array(element: "(iiay)", pixmaps)) = v.first else {
                Issue.record("no \(property)"); continue
            }
            var sizes: [Int32] = []
            for case let .structure(fields) in pixmaps {
                guard fields.count == 3, case let .int32(width) = fields[0], case let .int32(height) = fields[1],
                      case let .array(element: "y", bytes) = fields[2] else { Issue.record("\(property): \(fields.count) fields"); continue }
                sizes.append(width)
                let side = Int(width)
                #expect(width == height && bytes.count == side * side * 4)
                // ARGB in network byte order, left of the cob halfway down: opaque, the background's colour.
                let at = (side / 2 * side + side * 3 / 22) * 4
                let pixel: [Int] = bytes[at..<at + 4].compactMap { if case let .byte(b) = $0 { Int(b) } else { nil } }
                let near = zip(pixel.dropFirst(), background).allSatisfy { abs($0 - $1) <= 2 }
                #expect(pixel.first == 255 && near, "\(property) \(width): \(pixel)")
            }
            #expect(sizes == [22, 44], "\(property)")
        }
    }

    @Test func aNewStateSignalsOnlyWhatChanged() {
        var service = TrayService(state: TrayState(policy: nil, reachable: true, status: nil))
        #expect(service.update(service.state).isEmpty)
        let blocks = service.update(TrayState(policy: policy(), reachable: true, status: nil))
        #expect(blocks.map(\.member) == ["NewToolTip", "LayoutUpdated"])
        #expect(blocks.last?.values == [.uint32(2), .int32(0)])
        #expect(service.revision == 2)
        let offline = service.update(TrayState(policy: policy(), reachable: false, status: nil))
        #expect(offline.map(\.member) == ["NewIcon", "NewToolTip", "NewStatus", "LayoutUpdated"])
        #expect(offline[2].values == [.string("NeedsAttention")])
    }

    // MARK: Watcher and callers

    @Test func theWatcherIsFollowedOnlyThroughTheBus() {
        var tracker = WatcherTracker()
        let r1 = tracker.started(owner: nil)
        #expect(!r1)
        func change(_ old: String, _ new: String, sender: String = "org.freedesktop.DBus") -> DBusSignal {
            DBusSignal(sender: sender, path: "/org/freedesktop/DBus", interface: "org.freedesktop.DBus", member: "NameOwnerChanged",
                       arguments: [.string(WatcherTracker.name), .string(old), .string(new)])
        }
        let r2 = tracker.signal(change("", ":1.40", sender: ":1.66"))
        #expect(!r2)
        #expect(tracker.owner == nil)
        let r3 = tracker.signal(change("", ":1.40"))
        #expect(r3)
        #expect(tracker.owner == ":1.40")
        let r4 = tracker.signal(change(":1.40", ":1.40"))
        #expect(!r4)
        let r5 = tracker.signal(change(":1.40", ""))
        #expect(!r5)
        #expect(tracker.owner == nil)
        let r6 = tracker.signal(change("", ":1.41"))
        #expect(r6)
        let other = DBusSignal(sender: "org.freedesktop.DBus", path: "/org/freedesktop/DBus", interface: "org.freedesktop.DBus",
                               member: "NameOwnerChanged", arguments: [.string("org.example.Other"), .string(""), .string(":1.50")])
        let r7 = tracker.signal(other)
        #expect(!r7)
        #expect(tracker.owner == ":1.41")
    }

    @Test func strangersAreRefusedAndLookedUpAtMostOnceASecond() {
        var callers = TrayCallers()
        var lookups = 0
        let lookup = { () -> [String: String] in
            lookups += 1
            return [WatcherTracker.name: ":1.40", "org.kde.StatusNotifierHost-40": ":1.40", "org.kde.StatusNotifierHost-41": ":1.41"]
        }
        let r8 = callers.allows(":1.40", at: 100, lookup: lookup)
        #expect(r8)
        let r9 = callers.allows(":1.41", at: 100.1, lookup: lookup)
        #expect(r9)
        let r10 = callers.allows(":1.66", at: 100.2, lookup: lookup)
        #expect(!r10)
        let r11 = callers.allows(":1.66", at: 100.9, lookup: lookup)
        #expect(!r11)
        #expect(lookups == 1)
        let r12 = callers.allows(":1.66", at: 101.3, lookup: lookup)
        #expect(!r12)
        #expect(lookups == 2)
        #expect(callers.allowed == [":1.40", ":1.41"])
        #expect(TrayCallers.names(["org.kde.StatusNotifierWatcher", "org.kde.StatusNotifierHost-1234", "org.kde.StatusNotifierItem-9-1",
                                   "org.example.StatusNotifierHostile", ":1.3"])
            == ["org.kde.StatusNotifierWatcher", "org.kde.StatusNotifierHost-1234"])
    }

    @Test func aHostThatComesIsAnsweredAtItsFirstCallFromTheBussSignal() {
        var callers = TrayCallers()
        var lookups = 0
        let lookup = { () -> [String: String] in lookups += 1; return [WatcherTracker.name: ":1.40"] }
        let stranger = callers.allows(":1.66", at: 100, lookup: lookup)
        #expect(!stranger)
        // A bar's host takes its name right after: the bus's signal names its owner, so its first call is answered
        // within the second the stranger's lookup started, without another lookup.
        func change(_ name: String, from old: String = "", to new: String, sender: String = "org.freedesktop.DBus") -> DBusSignal {
            DBusSignal(sender: sender, path: "/org/freedesktop/DBus", interface: "org.freedesktop.DBus", member: "NameOwnerChanged",
                       arguments: [.string(name), .string(old), .string(new)])
        }
        let other = callers.signal(change("org.kde.StatusNotifierItem-5-1", to: ":1.70"))
        let spoofed = callers.signal(change("org.kde.StatusNotifierHost-70", to: ":1.70", sender: ":1.66"))
        #expect(!other && !spoofed)
        let early = callers.allows(":1.70", at: 100.05, lookup: lookup)
        #expect(!early)
        let host = callers.signal(change("org.kde.StatusNotifierHost-70", to: ":1.70"))
        #expect(host)
        let first = callers.allows(":1.70", at: 100.1, lookup: lookup)
        #expect(first)
        #expect(lookups == 1)
        // It goes: its calls are refused again; the watcher's owner still calls.
        _ = callers.signal(change("org.kde.StatusNotifierHost-70", from: ":1.70", to: ""))
        let gone = callers.allows(":1.70", at: 100.2, lookup: lookup)
        let watcher = callers.allows(":1.40", at: 100.3, lookup: lookup)
        #expect(!gone && watcher)
        #expect(lookups == 1)
    }

    @Test func aProgramTakingAndDroppingAHostNameCausesNoExtraLookups() {
        let bus = FakeTrayBus()
        bus.names = [WatcherTracker.name: ":1.40"]
        var opened = 0
        let endpoint = TrayEndpoint(bus: bus, serviceName: "item", state: TrayState(reachable: true), open: { _ in opened += 1 }, log: { _ in })
        endpoint.start()
        let activate = call(TrayService.itemPath, TrayService.itemInterface, "Activate", [.int32(0), .int32(0)], from: ":1.66")
        for i in 0 ..< 50 {
            let now = 100 + Double(i) * 0.01
            endpoint.handle([bus.ownerChanged("org.kde.StatusNotifierHost-66", from: "", to: ":1.66"),
                             bus.ownerChanged("org.kde.StatusNotifierHost-66", from: ":1.66", to: ""), .call(activate)], now: now)
        }
        #expect(bus.lookups <= 1)
        #expect(opened == 0)
        #expect(bus.answers.allSatisfy { if case .error(DBusAnswer.accessDenied, _) = $0.answer { true } else { false } })
        // A bar that restarts meanwhile gets its answers at once.
        var fromBar = activate
        fromBar.sender = ":1.80"
        endpoint.handle([bus.ownerChanged("org.kde.StatusNotifierHost-80", from: "", to: ":1.80"), .call(fromBar)], now: 100.6)
        #expect(opened == 1)
        #expect(bus.lookups <= 1)
    }

    @Test func theItemRegistersWhenTheBarComesLateAndAgainAfterItRestarts() {
        let bus = FakeTrayBus()
        var logs: [String] = []
        let endpoint = TrayEndpoint(bus: bus, serviceName: "org.kde.StatusNotifierItem-7-1", state: TrayState(reachable: true),
                                    open: { _ in }, log: { logs.append($0) })
        endpoint.start()
        #expect(bus.registered.isEmpty)
        #expect(endpoint.watcher == nil)
        // The bar starts after the agent.
        endpoint.handle([bus.ownerChanged(WatcherTracker.name, from: "", to: ":1.40")], now: 10)
        #expect(bus.registered.map(\.watcher) == [":1.40"])
        #expect(bus.registered.map(\.item) == ["org.kde.StatusNotifierItem-7-1"])
        // It goes, and comes back.
        endpoint.handle([bus.ownerChanged(WatcherTracker.name, from: ":1.40", to: "")], now: 20)
        #expect(endpoint.watcher == nil)
        endpoint.handle([bus.ownerChanged(WatcherTracker.name, from: "", to: ":1.52")], now: 30)
        #expect(bus.registered.map(\.watcher) == [":1.40", ":1.52"])
        // Another peer's made-up signal registers with nobody.
        endpoint.handle([bus.ownerChanged(WatcherTracker.name, from: ":1.52", to: ":1.66", sender: ":1.66")], now: 40)
        #expect(bus.registered.count == 2)
        #expect(endpoint.watcher == ":1.52")
    }

    @Test func aWatcherAlreadyThereIsRegisteredWithAtTheStart() {
        let bus = FakeTrayBus()
        bus.names[WatcherTracker.name] = ":1.40"
        let endpoint = TrayEndpoint(bus: bus, serviceName: "item", state: TrayState(reachable: true), open: { _ in }, log: { _ in })
        endpoint.start()
        #expect(bus.registered.map(\.watcher) == [":1.40"])
    }

    @Test func onlyTheBarsCallsAreAnswered() {
        let bus = FakeTrayBus()
        bus.names = [WatcherTracker.name: ":1.40", "org.kde.StatusNotifierHost-321": ":1.41", "org.example.Other": ":1.66"]
        var opened: [String?] = []
        let endpoint = TrayEndpoint(bus: bus, serviceName: "item", state: TrayState(policy: policy(), reachable: true, status: nil),
                                    open: { opened.append($0) }, log: { _ in })
        endpoint.start()
        let activate = call(TrayService.itemPath, TrayService.itemInterface, "Activate", [.int32(0), .int32(0)], from: ":1.66")
        let menuOpen = call(TrayService.menuPath, TrayService.menuInterface, "Event", [.int32(1), .string("clicked"), .variant(.int32(0)), .uint32(0)], from: ":1.66")
        let layout = call(TrayService.menuPath, TrayService.menuInterface, "GetLayout", [.int32(0), .int32(-1), .array([])], from: ":1.66")
        endpoint.handle([.call(activate), .call(menuOpen), .call(layout)], now: 50)
        #expect(opened.isEmpty)
        #expect(bus.answers.count == 3)
        #expect(bus.answers.allSatisfy { if case .error(DBusAnswer.accessDenied, _) = $0.answer { true } else { false } })
        // The watcher's owner and the host may call; a token the bar gave goes with the next opening, once.
        var fromHost = menuOpen
        fromHost.sender = ":1.41"
        let token = call(TrayService.itemPath, TrayService.itemInterface, "ProvideXdgActivationToken", [.string("t-1")], from: ":1.40")
        var fromWatcher = activate
        fromWatcher.sender = ":1.40"
        endpoint.handle([.call(token), .call(fromWatcher), .call(fromHost)], now: 52)
        #expect(opened == ["t-1", nil])
        #expect(bus.answers.suffix(3).allSatisfy { if case .values = $0.answer { true } else { false } })
    }

    @Test func aNewStateReachesTheBarAsSignals() {
        let bus = FakeTrayBus()
        let endpoint = TrayEndpoint(bus: bus, serviceName: "item", state: TrayState(reachable: true), open: { _ in }, log: { _ in })
        endpoint.update(TrayState(reachable: true))
        #expect(bus.signals.isEmpty)
        endpoint.update(TrayState(policy: policy(), reachable: true, status: nil))
        #expect(bus.signals == ["NewToolTip", "LayoutUpdated"])
        #expect(endpoint.state.active.count == 2)
    }

    // MARK: Opening the window

    @Test func theWindowStartsFromBesideTheAgentElseFromThePath() throws {
        let beside = try #require(WindowCommand.make(agentExecutable: "/opt/corn/bin/corn-control-agent", devDirectory: nil,
                                                     environment: ["PATH": "/usr/bin", "WAYLAND_DISPLAY": "wayland-1"], wayland: "/run/user/1000/wayland-9",
                                                     token: nil, isExecutable: { ["/opt/corn/bin/corn-control", "/usr/bin/corn-control"].contains($0) }))
        #expect(beside.executable == "/opt/corn/bin/corn-control")
        #expect(beside.arguments.isEmpty)
        #expect(beside.environment["WAYLAND_DISPLAY"] == "wayland-1")
        #expect(beside.environment["XDG_ACTIVATION_TOKEN"] == nil)
        let path = try #require(WindowCommand.make(agentExecutable: "/tmp/x/corn-control-agent", devDirectory: "/tmp/dev",
                                                   environment: ["PATH": "/usr/local/bin:/usr/bin"], wayland: "/run/user/1000/wayland-1",
                                                   token: "tok", isExecutable: { $0 == "/usr/bin/corn-control" }))
        #expect(path.executable == "/usr/bin/corn-control")
        #expect(path.arguments == ["--dev", "/tmp/dev"])
        #expect(path.environment["WAYLAND_DISPLAY"] == "/run/user/1000/wayland-1")
        #expect(path.environment["XDG_ACTIVATION_TOKEN"] == "tok")
        #expect(WindowCommand.make(agentExecutable: "/a/corn-control-agent", devDirectory: nil, environment: ["PATH": "/usr/bin"], wayland: nil,
                                   token: nil, isExecutable: { _ in false }) == nil)
    }

    @Test func underSystemdTheWindowGetsAScopeOfItsOwn() throws {
        let command = try #require(WindowCommand.make(agentExecutable: "/usr/local/bin/corn-control-agent", devDirectory: nil,
                                                      environment: ["PATH": "/usr/local/bin:/usr/bin", "INVOCATION_ID": "abc"], wayland: nil,
                                                      token: nil, isExecutable: { ["/usr/local/bin/corn-control", "/usr/bin/systemd-run"].contains($0) }))
        #expect(command.executable == "/usr/bin/systemd-run")
        #expect(command.arguments == ["--user", "--scope", "--collect", "--quiet", "--", "/usr/local/bin/corn-control"])
        #expect(command.environment["INVOCATION_ID"] == nil)
    }
}

/// The tray on a real session bus (`dbus-daemon`, when the image has one): a watcher that comes late, goes and comes
/// back gets the item each time, the item answers the watcher's calls and refuses another connection's.
@Suite(.serialized, .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/dbus-daemon")))
struct TrayBusTests {
    final class Bus {
        let process = Process()
        let address: String
        let folder: URL

        init() throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("corn-tray-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let config = folder.appendingPathComponent("bus.conf")
            try """
                <busconfig><type>session</type><listen>unix:path=\(folder.path)/bus</listen><auth>ANONYMOUS</auth><allow_anonymous/>
                <policy context="default"><allow send_destination="*" eavesdrop="true"/><allow eavesdrop="true"/><allow own="*"/></policy></busconfig>
                """.write(to: config, atomically: true, encoding: .utf8)
            process.executableURL = URL(fileURLWithPath: "/usr/bin/dbus-daemon")
            process.arguments = ["--config-file=\(config.path)", "--nofork", "--nopidfile"]
            try process.run()
            address = "unix:path=\(folder.path)/bus"
            let until = Date().addingTimeInterval(5)
            while !FileManager.default.fileExists(atPath: folder.path + "/bus"), Date() < until { Thread.sleep(forTimeInterval: 0.02) }
        }

        deinit {
            // Foundation reaps it; waiting here would block the test's thread.
            kill(process.processIdentifier, SIGKILL)
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// A watcher: owns the name and records the items registered with it.
    func watcher(_ bus: Bus) throws -> (DBusConnection, () throws -> [String]) {
        let c = try DBusConnection.open(address: bus.address, until: Date().addingTimeInterval(5))
        #expect(try c.requestName(WatcherTracker.name, timeout: 2))
        return (c, {
            var items: [String] = []
            for message in try c.incoming() {
                if case let .call(call) = message, call.member == "RegisterStatusNotifierItem" {
                    items.append(call.arguments.first?.string ?? "")
                    c.answer(call, .values([]))
                }
            }
            return items
        })
    }

    func eventually(_ seconds: TimeInterval = 5, _ check: () throws -> Bool) rethrows -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if try check() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    @Test func theItemComesToALateWatcherAndBackAfterItRestarts() throws {
        let bus = try Bus()
        let opened = Locked(0)
        let tray = TrayIcon(address: bus.address, open: { _ in opened.withLock { $0 += 1 } }, log: { _ in })
        tray.start(TrayState(reachable: true, active: [.init(name: "Social", state: "blocking")]))
        let probe = try DBusConnection.open(address: bus.address, until: Date().addingTimeInterval(5))
        let item = "org.kde.StatusNotifierItem-\(getpid())-1"
        #expect(try eventually { try probe.owner(of: item, timeout: 1) != nil })
        var (first, registered): (DBusConnection?, () throws -> [String]) = try watcher(bus)
        var items: [String] = []
        #expect(try eventually { items += try registered(); return !items.isEmpty })
        #expect(items == [item])

        // The watcher may read the menu; it lists the active block.
        let layout = try #require(first).call(item, TrayService.menuPath, TrayService.menuInterface, "GetLayout",
                                    [.int32(0), .int32(-1), .strings([])], timeout: 2)
        #expect("\(layout)".contains("Social: blocking"))
        _ = try #require(first).call(item, TrayService.menuPath, TrayService.menuInterface, "Event",
                           [.int32(1), .string("clicked"), .variantString(""), .uint32(0)], timeout: 2)
        #expect(eventually { opened.withLock { $0 } == 1 })

        // Another connection is refused, and can't open the window.
        #expect(throws: DBusFailure.self) {
            _ = try probe.call(item, TrayService.itemPath, TrayService.itemInterface, "Activate", [.int32(0), .int32(0)], timeout: 2)
        }
        #expect(opened.withLock { $0 } == 1)

        // A host that takes its name right after the stranger's refusal is answered at once.
        let host = try DBusConnection.open(address: bus.address, until: Date().addingTimeInterval(5))
        #expect(try host.requestName("org.kde.StatusNotifierHost-77", timeout: 2))
        let hostLayout = try host.call(item, TrayService.menuPath, TrayService.menuInterface, "GetLayout",
                                       [.int32(0), .int32(-1), .strings([])], timeout: 2)
        #expect("\(hostLayout)".contains("Open corn-control"))

        // The bar restarts: a new watcher gets the item again.
        first = nil
        registered = { [] }
        (first, registered) = try watcher(bus)
        items = []
        #expect(try eventually { items += try registered(); return !items.isEmpty })
        #expect(items == [item])
        withExtendedLifetime((tray, first, probe, host)) {}
    }
}
