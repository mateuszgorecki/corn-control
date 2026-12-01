// Regression probe for the agent's Accessibility timeout: built together with Agent/Sources/AXClient.swift
// (see check.sh). Finds the stalled window of pid argv[1] while it still answers, waits for the file
// argv[2], then times one request to a child of the app element (the window's title). Prints the
// seconds it took. With `--app-only` it bounds only the app element, as the agent did before.
import ApplicationServices
import Foundation

@main struct Probe {
    static func main() {
        let args = CommandLine.arguments
        let pid = pid_t(args[1])!, ready = args[2]
        let app = AXUIElementCreateApplication(pid)
        if args.contains("--app-only") { AXUIElementSetMessagingTimeout(app, AXClient.timeout) } else { AXClient.boundEveryRequest() }
        var window: CFTypeRef?
        for _ in 0 ..< 100 {
            var windows: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) == .success,
               let first = (windows as? [AXUIElement])?.first { window = first; break }
            usleep(50_000)
        }
        guard let window else { print("no window"); exit(2) }
        while !FileManager.default.fileExists(atPath: ready) { usleep(20_000) }
        usleep(200_000)
        let start = Date()
        var title: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title)
        print(String(format: "%.2f %d", Date().timeIntervalSince(start), err.rawValue))
    }
}
