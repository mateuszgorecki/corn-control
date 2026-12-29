import CornAgent
import CornCore
import Foundation

/// `--dump`: what the agent sees, for setting it up and for the VM test. Page addresses are printed here only,
/// on the terminal of the user who asked; the agent never logs more than host and path.
enum Dump {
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
                let (windows, unknown) = try session.withTree { app, tree in
                    let windows = try TabReader.windows(app: app, engine: p.engine, in: tree)
                    // What a document without an address this engine is trusted for does say.
                    var unknown: [AccessibleRef: String] = [:]
                    for page in windows.flatMap(\.pages) where page.url == nil {
                        let attributes = (try? tree.documentAttributes(page.document)) ?? [:]
                        unknown[page.document] = attributes.keys.sorted().joined(separator: ", ")
                    }
                    return (windows, unknown)
                }
                print("  read in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
                for w in windows {
                    print("  frame \"\(w.title)\": \(w.pages.count) showing, \(w.hiddenPages) hidden\(w.complete ? "" : ", not searched to the end")")
                    for page in w.pages {
                        print("    page \(page.url ?? "(no address; the document's attributes: \(unknown[page.document] ?? ""))")")
                    }
                }
            } catch {
                print("  unreadable: \(error)")
            }
        }
    }
}
