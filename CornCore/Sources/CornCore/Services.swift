/// State of a background service (the daemon or the agent) as `SMAppService` reports it, in the app's terms.
/// `CornCore` stays free of system frameworks, so the app maps `SMAppService.Status` through its raw value.
public enum ServiceState: Equatable, Sendable {
    /// Not registered yet: the app registers it on launch.
    case notRegistered
    /// Registered and allowed to run.
    case enabled
    /// Registered, but the user has to allow it in System Settings → Login Items.
    case requiresApproval
    /// The service's plist or program is missing from the bundle (or macOS lost track of it).
    case notFound
    /// A status this build doesn't know.
    case unknown(Int)

    /// Maps `SMAppService.Status.rawValue` (0 not registered, 1 enabled, 2 requires approval, 3 not found).
    public init(rawStatus: Int) {
        switch rawStatus {
        case 0: self = .notRegistered
        case 1: self = .enabled
        case 2: self = .requiresApproval
        case 3: self = .notFound
        default: self = .unknown(rawStatus)
        }
    }

    /// Whether the app should call `register()` on launch. `notFound` is also what a never-registered
    /// service reports on some macOS versions, so it gets a registration attempt too.
    public var needsRegistration: Bool {
        switch self {
        case .notRegistered, .notFound: true
        case .enabled, .requiresApproval, .unknown: false
        }
    }

    /// Whether the user has to act in System Settings → Login Items.
    public var needsApproval: Bool { self == .requiresApproval }

    /// One short sentence for the app's window and menu.
    public var summary: String {
        switch self {
        case .notRegistered: "not registered"
        case .enabled: "running"
        case .requiresApproval: "waiting for approval in System Settings → Login Items"
        case .notFound: "not found in the app bundle"
        case let .unknown(raw): "in an unknown state (\(raw))"
        }
    }
}

/// Who may connect to the production daemon over XPC, decided from the daemon's own signature.
public enum ClientCheck: Equatable, Sendable {
    /// Dev mode: any process of the current user.
    case anyone
    /// Production: only code that satisfies this code-signing requirement.
    case requirement(String)
    /// Production without a usable Team ID of our own: refuse everyone rather than accept anyone.
    case nobody

    /// The production check for a daemon signed by `team` (`nil` when unsigned or ad-hoc signed).
    public static func production(team: String?) -> ClientCheck {
        guard let team, isTeamID(team) else { return .nobody }
        return .requirement(clientRequirement(team: team))
    }

    /// Clients must be signed by Apple-issued certificates of our team.
    public static func clientRequirement(team: String) -> String {
        "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
    }

    /// A Team ID is ten uppercase letters or digits; anything else must not reach a requirement string.
    public static func isTeamID(_ s: String) -> Bool {
        s.utf8.count == 10 && s.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) }
    }
}

/// Words for the errors `SMAppService.register()` throws (`kSMError…` codes), `nil` for a code it doesn't use.
public func serviceErrorText(code: Int) -> String? {
    switch code {
    case 1: "macOS didn't allow it: approve corn-control in System Settings → Login Items"
    case 2: "macOS failed internally while registering it; try again or restart the Mac"
    case 3: "the app's code signature isn't valid; reinstall corn-control from a signed release"
    case 4: "macOS refused the authorization to register it"
    case 5: "the service's program in the app bundle isn't valid"
    case 6: "macOS doesn't know this service"
    case 7: "the service isn't available right now; try again in a moment"
    case 8: "the service's launchd plist is missing from the app bundle"
    case 9: "the service has to be allowed in System Settings → Login Items first"
    case 10: "the service's launchd plist in the app bundle is invalid"
    case 11: "it was turned off in System Settings → Login Items; turn it on there"
    case 12: "it is already registered"
    default: nil
    }
}
