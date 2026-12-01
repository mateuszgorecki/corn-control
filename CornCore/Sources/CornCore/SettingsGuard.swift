import Foundation

/// A System Settings pane the agent closes while a locked block is blocking. Each pane runs as its own
/// `.appex` process, so it is told apart by the path of that process, whatever the system language.
public enum GuardedPane: String, CaseIterable, Hashable, Sendable {
    case dateAndTime = "DateAndTime Extension.appex"
    case loginItems = "LoginItems.appex"

    /// The pane's name as System Settings shows it in English.
    public var title: String {
        switch self {
        case .dateAndTime: "Date & Time"
        case .loginItems: "Login Items & Extensions"
        }
    }

    /// The URL that opens the pane.
    public var url: String {
        switch self {
        case .dateAndTime: "x-apple.systempreferences:com.apple.Date-Time-Settings.extension"
        case .loginItems: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
        }
    }
}

/// One process in the agent's own session.
public struct SessionProcess: Hashable, Sendable {
    public var pid: Int32
    public var path: String

    public init(pid: Int32, path: String) {
        self.pid = pid
        self.path = path
    }
}

/// What the agent closes when a guarded pane is open.
public struct SettingsGuardOrder: Hashable, Sendable {
    /// The guarded panes found open, in `GuardedPane` order.
    public var panes: [GuardedPane]
    /// System Settings first, then the panes' processes.
    public var pids: [Int32]
    /// The locked block that turned the guard on.
    public var block: String

    public var message: String {
        "Closed System Settings: \(panes.map(\.title).joined(separator: " and ")) can't be opened while \"\(block)\" is locked."
    }
}

/// Decides when System Settings is closed for a guarded pane. Pure: the policy, lock states and processes
/// are passed in.
public enum SettingsGuard {
    /// Where the system keeps the panes' extensions.
    public static let extensionsDirectory = "/System/Library/ExtensionKit/Extensions/"
    public static let settingsBundleID = "com.apple.systempreferences"

    /// The pane whose extension runs from `executablePath`, if it is guarded. Only the exact bundles count:
    /// the panes' intents extensions and copies elsewhere (e.g. under `/System/iOSSupport`) don't.
    public static func pane(executablePath path: String) -> GuardedPane? {
        guard path.hasPrefix(extensionsDirectory) else { return nil }
        let bundle = path.dropFirst(extensionsDirectory.count).prefix { $0 != "/" }
        return GuardedPane(rawValue: String(bundle))
    }

    /// The first active block that blocks (no allowance left) and is locked; the guard applies only while
    /// there is one. Filters, Protection included, never turn it on: the user still needs Login Items to
    /// approve other apps.
    public static func guardingBlock(policy: EffectivePolicy, locks: [UUID: LockState], engine: LockEngine) -> Block? {
        policy.active.first { active in
            active.isBlocking && engine.isLocked(active.block, state: locks[active.block.id] ?? LockState(), at: policy.at)
        }?.block
    }

    /// The processes to close: System Settings and the guarded panes' extensions, when System Settings runs
    /// (`settingsPIDs`), a guarded pane's extension runs and a locked block is blocking. Other panes are never
    /// touched.
    public static func order(processes: [SessionProcess], settingsPIDs: [Int32], policy: EffectivePolicy,
                             locks: [UUID: LockState], engine: LockEngine) -> SettingsGuardOrder? {
        guard !settingsPIDs.isEmpty, let block = guardingBlock(policy: policy, locks: locks, engine: engine) else { return nil }
        let open = processes.compactMap { p in pane(executablePath: p.path).map { (p.pid, $0) } }
        guard !open.isEmpty else { return nil }
        let found = Set(open.map(\.1))
        return SettingsGuardOrder(panes: GuardedPane.allCases.filter(found.contains),
                                  pids: settingsPIDs + open.map(\.0), block: block.name)
    }
}
