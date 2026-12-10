import AppKit
import CornCore
import CornXPC

/// `corn-control-agent`: enforces the daemon's effective policy in the user session.
///
///     CornControlAgent              production: the root daemon's Mach service
///     CornControlAgent --dev DIR    dev: the daemon started with `corn-controld --dev DIR`; log in DIR/agent.log
///         [--tier2 ID[,ID…]]        dev test switch: ignore tier 1 for these bundle IDs, so tier 2 runs
///         [--assume-active]         dev test switch (Debug builds only): the user counts as active for metering
///
/// Notices warn `NoticeLeadMinutes` (user default of the agent's bundle ID, default 5) before a block starts
/// and when that much allowance is left: `defaults write <agent bundle ID> NoticeLeadMinutes -int 10`.
/// The keys of posted notices live in `notices.json` (Application Support, or the dev directory).
///
/// In dev, start it with `open -n CornControlAgent.app --args --dev DIR` so macOS asks for Automation
/// on behalf of the agent's own bundle, not the terminal.
final class AgentDelegate: NSObject, NSApplicationDelegate {
    private var agent: Agent?
    private var server: LocalBlockPage?
    /// Exits for a replaced executable (production only: launchd's KeepAlive starts the new one; a dev agent
    /// started with `open` has nothing to start it again).
    private var update: BinaryWatcher?
    /// Ends the agent on SIGTERM after one bounded report (`TerminationExit`).
    private var termination: DispatchSourceSignal?
    /// Where SIGTERM is handled and its deadline runs: never the main queue, which a hung call may hold.
    private let terminationQueue = DispatchQueue(label: "pl.mateusz.corncontrol.agent.sigterm")

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            let args = CommandLine.arguments
            var endpoint = DaemonEndpoint.production
            var forceTier2: Set<String> = []
            var assumeActive = false
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            var noticeFile = support.appendingPathComponent(Bundle.main.bundleIdentifier ?? "CornControlAgent")
                .appendingPathComponent("notices.json")
            if let i = args.firstIndex(of: "--dev"), i + 1 < args.count {
                let dir = URL(fileURLWithPath: args[i + 1], isDirectory: true)
                endpoint = .dev(directory: dir)
                AgentLog.useFile(URL(fileURLWithPath: DaemonEndpoint.devPath(dir)).appendingPathComponent("agent.log"))
                noticeFile = URL(fileURLWithPath: DaemonEndpoint.devPath(dir)).appendingPathComponent("notices.json")
                if let j = args.firstIndex(of: "--tier2"), j + 1 < args.count {
                    forceTier2 = Set(args[j + 1].split(separator: ",").map(String.init))
                }
                #if DEBUG
                assumeActive = args.contains("--assume-active")
                #endif
            }
            guard let pageURL = Bundle.main.url(forResource: "blocked", withExtension: "html"),
                  let html = try? Data(contentsOf: pageURL)
            else {
                AgentLog.say("blocked.html is missing from the agent bundle")
                exit(1)
            }
            var pages = [BlockPage(base: pageURL)]
            let server = LocalBlockPage(html: html)
            if let local = server?.start() {
                pages.append(BlockPage(base: local))
            } else {
                AgentLog.say("can't serve the block page on 127.0.0.1; browsers that refuse file:// will be closed")
            }
            self.server = server
            let lead = UserDefaults.standard.integer(forKey: "NoticeLeadMinutes")
            let feed = PolicyFeed(client: DaemonClient(endpoint: endpoint, timeout: 5), log: AgentLog.say,
                                  version: ComponentVersion.current)
            handleTermination(feed: feed)
            let agent = Agent(feed: feed, pages: pages, noticeFile: noticeFile,
                              noticeLeadMinutes: (1...120).contains(lead) ? lead : NoticeTiming.defaultLeadMinutes,
                              forceTier2: forceTier2, assumeActive: assumeActive)
            agent.start()
            self.agent = agent
            if endpoint == .production {
                let update = BinaryWatcher(queue: .main) { _ in MainActor.assumeIsolated { AgentMain.delegate.exitForUpdate() } }
                if update.watching { update.start() } else { AgentLog.say("can't read my own executable: updates take effect at the next start") }
                self.update = update
            }
        }
    }
}

extension AgentDelegate {
    /// On SIGTERM: one report of the use counted so far, then exit, after `TerminationExit.limit` at the latest.
    @MainActor func handleTermination(feed: PolicyFeed) {
        termination = Self.terminationSource(feed: feed, queue: terminationQueue)
    }

    /// Nonisolated, so its closures run on `queue` without the main actor (a closure formed on the main actor
    /// would trap there).
    nonisolated static func terminationSource(feed: PolicyFeed, queue: DispatchQueue) -> DispatchSourceSignal {
        let exit = TerminationExit(flush: { done in feed.flush(final: true, done) },
                                   after: { delay, work in queue.asyncAfter(deadline: .now() + delay, execute: work) },
                                   exit: { reason in
                                       AgentLog.say(reason)
                                       Darwin.exit(0)
                                   })
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        source.setEventHandler { exit.terminate() }
        source.resume()
        signal(SIGTERM, SIG_IGN)
        return source
    }

    /// See `Agent.exitForUpdate`.
    @MainActor func exitForUpdate() { agent?.exitForUpdate() }
}

@main
@MainActor
enum AgentMain {
    static let delegate = AgentDelegate()

    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
