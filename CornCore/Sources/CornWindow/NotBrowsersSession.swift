import CornCore
import Foundation

/// The not-a-browser list's dialog: apps the agent never reads, meters or reports as a browser and the daemon never
/// closes as one. On Linux an entry names an executable (its real path, or its file name) or the desktop file that
/// registers it, as `LinuxBrowsers.listed` matches them; an app chosen from the installed ones is stored as its
/// real executable path, which both the agent and the daemon match. Adding an entry spares the app from every block,
/// so the daemon refuses it while any block is locked; removing one is always allowed.
public struct NotBrowsersSession: Sendable {
    /// What is typed in the field.
    public var typed = ""
    /// The daemon's answer to the last change.
    public var answer: Notice?
    /// A request is on its way.
    public var busy = false

    public init() {}

    public static let explanation = "Apps on this list are never treated as browsers: their pages aren't read or counted "
        + "against allowances, and they aren't closed as browsers. Adding an app is refused while any block is locked."

    public static let fieldHint = "Executable path or name, or desktop file ID"

    /// The entries, as the daemon holds them.
    public static func entries(_ state: WindowState) -> [String] { state.configuration.notBrowsers }

    /// What an app chosen from the installed ones is stored as: its real executable path.
    public static func entry(for app: DesktopApp) -> String { app.executable }

    /// The installed apps that aren't listed yet.
    public static func offered(_ apps: [DesktopApp], listed: [String]) -> [DesktopApp] {
        apps.filter { !LinuxBrowsers.listed(executable: $0.executable, desktopID: $0.id, notBrowsers: listed) }
    }

    /// The installed app an entry names, for the line under it ("Firefox"), `nil` when none does.
    public static func appName(_ entry: String, apps: [DesktopApp]) -> String? {
        apps.first { LinuxBrowsers.listed(executable: $0.executable, desktopID: $0.id, notBrowsers: [entry]) }?.name
    }

    /// The line under an entry: the installed app it names, or why it matches nothing here (`needsApp`: it is offered
    /// "Choose App…", as an entry brought over from another system).
    public static func line(_ entry: String, apps: [DesktopApp], local: LocalApps = .here) -> (text: String, needsApp: Bool)? {
        if let name = appName(entry, apps: apps) { return (name, false) }
        return local.note(notBrowser: entry).map { ("Matches nothing here: \($0)", true) }
    }

    /// The request of "Add" for what is typed, `nil` while nothing is.
    public var addRequest: DaemonRequest? {
        let entry = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return entry.isEmpty || busy ? nil : .addNotBrowser(entry)
    }

    public static func removeRequest(_ entry: String) -> DaemonRequest { .removeNotBrowser(entry) }

    /// Takes the answer to a change; an "Add" of the typed entry that was taken empties the field.
    public mutating func answered(_ outcome: Outcome, typedEntry: Bool) {
        busy = false
        switch outcome {
        case let .reply(.done(text)):
            answer = Notice(text: text, isError: false)
            if typedEntry { typed = "" }
        default:
            answer = Notice.problem(outcome).map { Notice(text: $0, isError: true) }
        }
    }
}
