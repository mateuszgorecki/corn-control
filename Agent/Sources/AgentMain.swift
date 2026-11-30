import AppKit
import CornCore
import CornXPC

/// `corn-control-agent`: enforces the daemon's effective policy in the user session.
///
///     CornControlAgent              production: the root daemon's Mach service
///     CornControlAgent --dev DIR    dev: the daemon started with `corn-controld --dev DIR`; log in DIR/agent.log
///
/// In dev, start it with `open -n CornControlAgent.app --args --dev DIR` so macOS asks for Automation
/// on behalf of the agent's own bundle, not the terminal.
final class AgentDelegate: NSObject, NSApplicationDelegate {
    private var agent: Agent?

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            let args = CommandLine.arguments
            var endpoint = DaemonEndpoint.production
            if let i = args.firstIndex(of: "--dev"), i + 1 < args.count {
                let dir = URL(fileURLWithPath: args[i + 1], isDirectory: true)
                endpoint = .dev(directory: dir)
                AgentLog.useFile(URL(fileURLWithPath: DaemonEndpoint.devPath(dir)).appendingPathComponent("agent.log"))
            }
            guard let pageURL = Bundle.main.url(forResource: "blocked", withExtension: "html") else {
                AgentLog.say("blocked.html is missing from the agent bundle")
                exit(1)
            }
            let agent = Agent(feed: PolicyFeed(endpoint: endpoint), page: BlockPage(base: pageURL))
            agent.start()
            self.agent = agent
        }
    }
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
