// A window that stops answering: shows one titled window, writes "ready" to the file in argv[1],
// then blocks its main thread (and so every Accessibility request to it) for argv[2] seconds.
import AppKit

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
window.title = "corn-control stall"
window.contentView = NSTextField(labelWithString: "stalling soon")
window.orderFrontRegardless()
DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
    try? "ready".write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8)
    usleep(UInt32((Double(CommandLine.arguments[2]) ?? 8) * 1_000_000))
    exit(0)
}
app.run()
