import CornCore
import Foundation

/// The import dialog: the file chosen, what importing it would do, the daemon's word on whether it may, and after it
/// the app rules and not-a-browser entries that need an app chosen on this computer. The daemon decides: a block or
/// filter the locks guard refuses the import, in the daemon's words.
public struct ImportSession: Sendable {
    /// The chosen file's name.
    public private(set) var file: String?
    /// What it holds, `nil` while none is chosen or it can't be used.
    public private(set) var configuration: Configuration?
    /// Why the chosen file can't be used.
    public private(set) var problem: String?
    /// The daemon said the import is allowed (a dry run that changed nothing).
    public private(set) var allowed = false
    /// The daemon's refusal or failure of the check, the import or a chosen app.
    public private(set) var answer: Notice?
    /// A request is on its way.
    public private(set) var busy = false
    /// What the import did, once the daemon took it.
    public private(set) var imported: ImportReport?
    /// The apps chosen in this dialog, by the rule or entry they stand beside.
    private var chosen: [Choice: String] = [:]
    /// What was set up when the import was sent.
    private var before = Configuration()

    public init() {}

    public static let explanation = "Brings over the blocks, filters and not-a-browser list from a file that "
        + "`cornctl export --to FILE` wrote, on this computer or on a Mac. What is set up here is replaced."

    /// Takes the file the user picked: what it holds, or why it can't be used (`ConfigurationFile.read`).
    public mutating func choose(path: String, _ contents: Result<Configuration, ConfigurationFile.Problem>) {
        guard !busy else { return }
        self = ImportSession()
        file = (path as NSString).lastPathComponent
        switch contents {
        case let .success(configuration): self.configuration = configuration
        case let .failure(why): problem = "\(file ?? path) can't be imported: \(why)"
        }
    }

    // MARK: Before the import

    /// Asks the daemon whether the import is allowed; changes nothing.
    public mutating func check() -> DaemonRequest? {
        guard let configuration, !busy, imported == nil else { return nil }
        busy = true
        return .checkImport(configuration)
    }

    public mutating func checkAnswered(_ outcome: Outcome) {
        busy = false
        answer = Notice.problem(outcome).map { Notice(text: $0, isError: true) }
        allowed = answer == nil
    }

    /// What the import would do to what is set up here now, line by line.
    public func summary(_ state: WindowState) -> [String] {
        guard let configuration, imported == nil else { return [] }
        let report = ImportReport(configuration, over: state.configuration)
        let needed = report.apps.count + report.notBrowsers.count
        return report.changeLines.map(Self.sentence) + (report.dnsLine(done: false).map { [Self.sentence($0)] } ?? [])
            + (needed == 0 ? [] : ["\(needed) app \(needed == 1 ? "entry" : "entries") of another system \(needed == 1 ? "does" : "do") "
                + "nothing here until you choose the app; you can do that after the import."])
    }

    /// "Import" is on: a readable file the daemon didn't refuse.
    public var canImport: Bool { configuration != nil && allowed && !busy && imported == nil }

    /// The import; what is set up now (`state`) is kept to tell afterwards what it changed.
    public mutating func start(_ state: WindowState) -> DaemonRequest? {
        guard canImport, let configuration else { return nil }
        before = state.configuration
        busy = true
        answer = nil
        return .importConfiguration(configuration)
    }

    public mutating func importAnswered(_ outcome: Outcome) {
        busy = false
        guard let configuration else { return }
        if let problem = Notice.problem(outcome) {
            answer = Notice(text: problem, isError: true)
            allowed = false
            return
        }
        imported = ImportReport(configuration, over: before)
    }

    // MARK: After the import

    /// What the import did, line by line.
    public var result: [String] {
        guard let imported else { return [] }
        return ["Imported \(file ?? "the file")."] + (imported.dnsLine(done: true).map { [Self.sentence($0)] } ?? [])
    }

    /// An imported rule or entry that closes or matches nothing here, and so needs an app chosen.
    public enum Choice: Hashable, Sendable {
        case rule(AppRule, block: UUID)
        case notBrowser(String)
    }

    /// One row of the list of them.
    public struct Row: Equatable, Sendable {
        public var choice: Choice
        public var title: String
        /// The block it is in (or "Not Browsers"), and why it does nothing here, or the app chosen for it.
        public var subtitle: String
        /// The accessible name of its "Choose App…".
        public var buttonName: String
    }

    public var rows: [Row] {
        guard let imported else { return [] }
        return imported.apps.map { note in
            row(.rule(note.rule, block: note.block), title: Describe.app(note.rule), place: note.blockName, why: note.why)
        } + imported.notBrowsers.map { note in
            row(.notBrowser(note.entry), title: note.entry, place: "Not Browsers", why: note.why)
        }
    }

    private func row(_ choice: Choice, title: String, place: String, why: String) -> Row {
        Row(choice: choice, title: title, subtitle: "\(place): " + (chosen[choice].map { "\($0) added" } ?? why),
            buttonName: "Choose the app for \(title) in \(place)")
    }

    /// Adds `app` beside the rule or entry `choice`, which stays for the other system; `nil` (with the reason in
    /// `answer`) when a rule for the app would close nothing, or its block is gone.
    public mutating func choose(_ app: DesktopApp, for choice: Choice, _ state: WindowState) -> DaemonRequest? {
        guard !busy else { return nil }
        answer = nil
        let request: DaemonRequest
        switch choice {
        case let .rule(_, id):
            if let problem = app.problem {
                answer = Notice(text: problem, isError: true)
                return nil
            }
            guard var block = state.block(id) else {
                answer = Notice(text: "This block no longer exists in corn-controld.", isError: true)
                return nil
            }
            for rule in app.rules where !block.apps.contains(rule) { block.apps.append(rule) }
            request = .saveBlock(block)
        case .notBrowser:
            request = .addNotBrowser(NotBrowsersSession.entry(for: app))
        }
        busy = true
        return request
    }

    public mutating func chosenAnswered(_ outcome: Outcome, app: DesktopApp, for choice: Choice) {
        busy = false
        if let problem = Notice.problem(outcome) {
            answer = Notice(text: problem, isError: true)
        } else {
            chosen[choice] = app.name
        }
    }

    private static func sentence(_ line: String) -> String { line.prefix(1).uppercased() + line.dropFirst() + "." }
}
