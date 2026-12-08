import CornCore
import Foundation

/// Keeps `/usr/local/bin/cornctl` pointing at the `cornctl` in the daemon's own app bundle, and removes it
/// once the daemon is uninstalled (`CommandLink`). Production only: the dev daemon changes nothing system-wide.
/// Each new outcome is logged once.
final class CommandLinkKeeper {
    private let link: CommandLink
    /// The last line logged, so a repeated refusal or error is logged once.
    private var last: String?

    /// `nil` when the executable isn't inside an app bundle.
    init?(executable: String? = Bundle.main.executablePath) {
        guard let executable, let app = CommandLink.app(aroundExecutable: URL(fileURLWithPath: executable)) else { return nil }
        link = CommandLink(app: app, record: Store.productionDirectory.appendingPathComponent(CommandLink.recordName))
    }

    /// What is at the link's path now, read with the store's record (root only), for the status the app polls.
    var state: CommandLink.State { link.inspect() }

    /// Keeps the link, or removes it once `uninstalled`.
    func sync(uninstalled: Bool) {
        let line: String?
        do {
            if uninstalled {
                line = try link.remove() ? "removed \(link.link.path)" : nil
            } else {
                let outcome = try link.keep()
                line = outcome == .unchanged ? nil : outcome.summary(link)
            }
        } catch {
            line = "can't keep \(link.link.path) (cornctl on PATH): \(error.localizedDescription)"
        }
        if let line, line != last { say(line) }
        last = line
    }
}
