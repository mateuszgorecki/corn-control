import Combine
import Sparkle
import SwiftUI

/// Sparkle's updater: once a day it checks the signed appcast on the project's GitHub Releases, and an update
/// is installed only after the user accepts it (Info.plist: `SUFeedURL`, `SUPublicEDKey`, automatic checks
/// on, automatic installs off). The new app replaces this one at the same path; the daemon and the agent
/// notice their new executables and restart on their own. An update changes no blocks, locks or holds.
@MainActor
@Observable
final class Updates {
    /// The updater runs only for an installed app (the production daemon); a dev build shows the menu item
    /// disabled and never reaches the feed.
    let running: Bool
    /// Whether "Check for Updates…" can start a check now (not while one is under way).
    private(set) var canCheck = false
    @ObservationIgnored private let controller: SPUStandardUpdaterController
    @ObservationIgnored private var observation: AnyCancellable?

    init(running: Bool) {
        self.running = running
        controller = SPUStandardUpdaterController(startingUpdater: running, updaterDelegate: nil, userDriverDelegate: nil)
        guard running else { return }
        observation = controller.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] can in MainActor.assumeIsolated { self?.canCheck = can } }
    }

    /// Checks the feed now and shows Sparkle's window with the result.
    func check() { controller.checkForUpdates(nil) }
}

/// The "Check for Updates…" item, in the app menu and the menu bar item.
struct CheckForUpdatesButton: View {
    let updates: Updates

    var body: some View {
        Button("Check for Updates…") { updates.check() }
            .disabled(!updates.canCheck)
            .help(updates.running ? "Look for a new version of corn-control" : "Updates are off in development builds")
            .accessibilityIdentifier("updates.check")
    }
}
