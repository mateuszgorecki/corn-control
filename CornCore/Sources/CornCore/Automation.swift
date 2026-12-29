#if canImport(CoreServices)
import CoreServices
#endif
import Foundation

#if !canImport(CoreServices)
// The `OSStatus` values `AutomationConsent(status:)` reads, where CoreServices doesn't define them.
private let errAEEventNotPermitted = -1743
private let errAEEventWouldRequireUserConsent = -1744
private let procNotFound = -600
#endif

/// The Automation (Apple Events) permission to one app, as `AEDeterminePermissionToAutomateTarget` answers it.
///
/// macOS attributes the agent's Apple Events to CornControl.app (launchd starts the agent for the app through
/// `SMAppService`), so the app's own answer is the agent's: the prompt names CornControl, and System Settings
/// lists the browsers under CornControl. A dev agent started with `open` asks as itself (CornControlAgent).
public enum AutomationConsent: Hashable, Sendable {
    case allowed
    case denied
    /// Nobody asked yet (or the prompt went unanswered): the next request with interaction allowed prompts.
    case notAsked
    /// The target isn't running, so macOS can't tell.
    case notRunning
    /// Any other status (an `OSStatus`).
    case failed(Int32)

    /// The answer of `AEDeterminePermissionToAutomateTarget`.
    public init(status: Int32) {
        switch status {
        case 0: self = .allowed
        case Int32(errAEEventNotPermitted): self = .denied  // -1743
        case Int32(errAEEventWouldRequireUserConsent): self = .notAsked  // -1744
        case Int32(procNotFound): self = .notRunning  // -600
        default: self = .failed(status)
        }
    }

#if canImport(CoreServices)
    /// The consent to the process `pid`; `ask` prompts when nobody asked yet and blocks until the user answers.
    public static func of(pid: pid_t, ask: Bool = false) -> AutomationConsent {
        determine(NSAppleEventDescriptor(processIdentifier: pid), ask: ask)
    }

    private static func determine(_ target: NSAppleEventDescriptor, ask: Bool) -> AutomationConsent {
        guard let desc = target.aeDesc else { return .failed(Int32(errAEWrongDataType)) }
        return AutomationConsent(status: AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, ask))
    }
#endif

    /// The state as the app and the log show it.
    public var label: String {
        switch self {
        case .allowed: "allowed"
        case .denied: "denied"
        case .notAsked: "not asked"
        case .notRunning: "not running"
        case let .failed(status): "unknown (error \(status))"
        }
    }
}

/// Where the user changes Automation, and what the entry is called there.
public enum AutomationSettings {
    /// System Settings → Privacy & Security → Automation.
    public static let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!
    /// The entry in that list whose browser switches the agent uses (the app's name; the agent asks as the app).
    public static let entryName = "CornControl"
}

/// The agent's Automation requests: macOS prompts only for an event sent with interaction allowed while nobody
/// asked yet, so the agent lets the first event to each browser (by bundle ID) prompt, once per agent run.
public struct AutomationRequests: Sendable {
    /// What to do before the first tier-1 event to a browser process.
    public enum Step: Hashable, Sendable {
        /// Send it: allowed, or asking now (the event prompts), or the event will tell.
        case send
        /// Don't: tier 1 counts as denied for this process (tier 2 or 4 take over).
        case skip(String)
    }

    /// Browsers (bundle IDs, or another stable key) whose prompt this run already caused.
    public private(set) var asked: Set<String> = []

    public init() {}

    /// The step for the browser `key`, whose consent was just checked; asking counts once per key.
    public mutating func firstContact(_ key: String, consent: AutomationConsent) -> Step {
        switch consent {
        case .denied:
            return .skip("Automation denied")
        case .notAsked:
            if asked.insert(key).inserted { return .send }
            return .skip("Automation asked once already and not answered")
        case .allowed, .notRunning, .failed:
            return .send
        }
    }

    /// Whether tier 1, unavailable for a browser, gets another try: only when the consent became allowed
    /// since it was last checked (the user allowed it in the prompt or in System Settings).
    public static func retry(last: AutomationConsent?, now: AutomationConsent) -> Bool {
        now == .allowed && last != nil && last != .allowed
    }
}

/// One browser in the app's Automation list.
public struct AutomationRow: Hashable, Sendable, Identifiable {
    /// What the row's button does.
    public enum Action: Hashable, Sendable {
        case none
        /// Ask macOS: it prompts while nobody asked yet.
        case ask
        /// macOS no longer prompts: the user switches the browser on in System Settings.
        case openSettings
    }

    public var bundleID: String
    public var name: String
    /// The process asked about (and asked for, by the button).
    public var pid: Int32
    public var consent: AutomationConsent
    public var id: String { bundleID }

    public init(bundleID: String, name: String, pid: Int32, consent: AutomationConsent) {
        self.bundleID = bundleID
        self.name = name
        self.pid = pid
        self.consent = consent
    }

    public var action: Action {
        switch consent {
        case .notAsked: .ask
        case .denied, .failed: .openSettings
        case .allowed, .notRunning: .none
        }
    }

    /// What the user does about it, naming the entry exactly as System Settings lists it.
    public var hint: String? {
        switch consent {
        case .allowed: nil
        case .notAsked: "Ask lets macOS show its prompt; allow it so the agent reads \(name)'s tabs directly."
        case .denied, .failed:
            "In System Settings → Privacy & Security → Automation, open \(AutomationSettings.entryName) and switch on "
                + "\(name). Until then the agent reads the front window through Accessibility or closes \(name) "
                + "while a block needs page addresses."
        case .notRunning: "Open \(name) to see its state."
        }
    }

    /// One row per running browser that tier 1 could use (a bundle ID once, its first process), by name; apps
    /// on the user's not-a-browser list are left out. `consent` is asked once per row, for that process.
    public static func rows(running: [(bundleID: String, name: String, pid: Int32)], notBrowsers: [String],
                            consent: (Int32) -> AutomationConsent) -> [AutomationRow] {
        let listed = Set(notBrowsers.map { $0.lowercased() })
        var seen = Set<String>()
        return running
            .filter { !listed.contains($0.bundleID.lowercased()) && seen.insert($0.bundleID).inserted }
            .map { AutomationRow(bundleID: $0.bundleID, name: $0.name, pid: $0.pid, consent: consent($0.pid)) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
