import CornAgent
import CornCore
import Foundation

/// `--dump`: what the agent sees, for setting it up and for the VM test. Page addresses are printed here only,
/// on the terminal of the user who asked; the agent never logs more than host and path.
enum Dump {
    static func process(_ pid: Int32) {
        let args = BrowserScanner.arguments(pid)
        print("pid \(pid): \(args.count) arguments, helper \(LinuxBrowsers.isHelper(arguments: args)), started \(ProcessStart.ticks(pid).map(String.init) ?? "?")")
        print("first: \(args.prefix(3))")
    }

    static func run() {
        let hyprland = HyprlandSockets()
        print("compositor: \(hyprland.available ? "Hyprland at \(hyprland.folder() ?? "?")" : "none the agent knows")")
        if let active = try? hyprland.activeWindow() { print("focused: pid \(active.pid) \(active.className) \"\(active.title)\" \(active.address)") }
        for w in (try? hyprland.windows()) ?? [] { print("window: pid \(w.pid) \(w.className) \"\(w.title)\" \(w.address)") }
        for p in BrowserScanner().scan(notBrowsers: []) {
            print("browser: \(p.name) pid \(p.pid) engine \(p.engine?.rawValue ?? "unknown") \(p.missingSettings ?? "settings present")")
            let session = BrowserSession(process: p)
            let started = Date()
            do {
                let windows = try session.withTree { app, tree in try TabReader.windows(app: app, engine: p.engine, in: tree) }
                print("  read in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
                for w in windows {
                    print("  frame \"\(w.title)\": \(w.pages.count) showing, \(w.hiddenPages) hidden\(w.complete ? "" : ", not searched to the end")")
                    for page in w.pages { print("    page \(page.url ?? "(no address)")") }
                }
            } catch {
                print("  unreadable: \(error)")
            }
        }
    }
}
