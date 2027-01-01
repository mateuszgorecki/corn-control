import CornCore
import Foundation

/// The uninstall dialog, as the macOS app's sheet: what the daemon says about uninstalling, its cooldown with a way to
/// cancel, and after it how to remove the package or set everything up again. The daemon refuses while a block is
/// active, or a filter is on, under a closed lock.
public struct UninstallSession: Sendable {
    /// The daemon's answer to the last request.
    public private(set) var answer: Notice?
    /// A request is on its way.
    public private(set) var busy = false

    public init() {}

    /// The command that removes the package once the daemon is uninstalled.
    public static let removeCommand = "sudo pacman -R corn-control"

    /// What the dialog shows and offers.
    public struct Screen: Equatable, Sendable {
        public var text: String
        /// Why uninstalling isn't possible now.
        public var refusal: String?
        /// "Uninstall" is shown, and on unless refused.
        public var offersUninstall = false
        public var offersCancel = false
        /// The daemon is uninstalled: the package's command and "Set Up Again".
        public var done = false
    }

    public func screen(_ state: WindowState, now: Date, calendar: Calendar = .current) -> Screen {
        switch state.reach {
        case .unknown: return Screen(text: "Asking corn-controld…")
        case .unreachable, .notAllowed: return Screen(text: "corn-controld can't be reached, so it can't be uninstalled now.")
        case .answering: break
        }
        switch state.status?.uninstall {
        case nil:
            return Screen(text: "This corn-controld doesn't say whether it can be uninstalled; update corn-control.")
        case .available?:
            return Screen(text: Self.explanation(state), offersUninstall: true)
        case let .refused(why)?:
            return Screen(text: Self.explanation(state), refusal: "Not possible now: \(why).", offersUninstall: true)
        case let .waiting(until?)?:
            return Screen(text: "Protection goes away at \(StatusText.clock(until, now: now, calendar: calendar)), after the same cooldown as "
                + "switching it off. Then everything else goes. You can close this window meanwhile.", offersCancel: true)
        case .waiting(nil)?:
            return Screen(text: "Taking everything down…", offersCancel: true)
        case .done?:
            return Screen(text: "corn-control is uninstalled: it enforces nothing and sets nothing up any more. Remove the package with this "
                + "command in a terminal, or set everything up again.", done: true)
        }
    }

    private static func explanation(_ state: WindowState) -> String {
        let protectionOn = state.configuration.filters.contains { $0.enabled && $0.resolver != nil }
        return "corn-controld stops enforcing blocks and takes down the DNS filter and the browser policies. The blocks, filters and "
            + "statistics are deleted; export them first to keep them (`cornctl export --to FILE`)."
            + (protectionOn ? " Protection goes first, after the same 30-minute cooldown as switching it off; you can cancel until then." : "")
    }

    /// The answer as far as `screen` doesn't say it already: a request that was taken shows in the screen itself.
    public func notice(on screen: Screen) -> Notice? {
        answer?.isError == false && (screen.offersCancel || screen.done) ? nil : answer
    }

    /// The request of a button, `nil` while another is on its way.
    public mutating func send(_ request: DaemonRequest) -> DaemonRequest? {
        guard !busy else { return nil }
        busy = true
        answer = nil
        return request
    }

    public mutating func answered(_ outcome: Outcome) {
        busy = false
        answer = Notice.answer(outcome, target: nil)
    }
}
