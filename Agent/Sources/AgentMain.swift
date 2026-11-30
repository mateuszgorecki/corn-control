import AppKit
import CornCore
import os

/// Stage 0 placeholder for `corn-control-agent`.
/// Stage 2 adds the Apple Events browser adapters and app blocking; stage 3 the Accessibility adapter.
let log = Logger(subsystem: "pl.mateusz.corncontrol", category: "agent")

final class AgentDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        log.info("agent started (stage 0 stub)")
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
