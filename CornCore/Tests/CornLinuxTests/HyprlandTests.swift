import CornAgent
import Foundation
import Glibc
import Synchronization
import Testing

/// A stand-in for Hyprland's request socket (`.socket.sock`) in a temporary runtime folder: one request per
/// connection, answered by `reply` (`nil`: no answer, the connection stays open until the test ends).
final class FakeHyprland: @unchecked Sendable {
    let runtime: String
    let signature = "synthetic_1700000000_1"
    private let fd: Int32
    private let lock = NSLock()
    private var log: [String] = []
    private var open: [Int32] = []

    var requests: [String] { lock.withLock { log } }

    init(reply: @escaping @Sendable (String) -> String?) throws {
        runtime = try TestSocket.folder().path
        let folder = "\(runtime)/hypr/\(signature)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        fd = try TestSocket.listen(at: folder + "/.socket.sock", backlog: 8)
        let listener = fd
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(listener, nil, nil)
                guard c >= 0 else { return }
                var buffer = [UInt8](repeating: 0, count: 4096)
                let n = read(c, &buffer, buffer.count)
                let text = n > 0 ? String(decoding: buffer[0 ..< n], as: UTF8.self) : ""
                lock.withLock { log.append(text) }
                if let answer = reply(text) {
                    _ = answer.utf8CString.withUnsafeBufferPointer { write(c, $0.baseAddress, $0.count - 1) }
                    close(c)
                } else {
                    lock.withLock { open.append(c) }
                }
            }
        }
    }

    var environment: [String: String] { ["XDG_RUNTIME_DIR": runtime, "HYPRLAND_INSTANCE_SIGNATURE": signature] }

    deinit {
        shutdown(fd, Int32(SHUT_RDWR))
        close(fd)
        lock.withLock { open.forEach { close($0) } }
        try? FileManager.default.removeItem(atPath: runtime)
    }
}

@Suite struct HyprlandTests {
    @Test func eventsNameTheWindowWithItsAddress() {
        #expect(Hyprland.event("activewindowv2>>55d0c0ffee10") == .focus(address: "0x55d0c0ffee10"))
        #expect(Hyprland.event("activewindowv2>>") == .focus(address: nil))
        #expect(Hyprland.event("windowtitlev2>>55d0c0ffee10,News, with a comma — Browser") == .title(address: "0x55d0c0ffee10"))
        #expect(Hyprland.event("openwindow>>abc,2,zen,Title") == .opened(address: "0xabc"))
        #expect(Hyprland.event("closewindow>>abc") == .closed(address: "0xabc"))
        #expect(Hyprland.event("workspacev2>>2,2") == nil)
        #expect(Hyprland.event("garbage") == nil)
    }

    @Test func aShortcutGoesToOneAddressInBothForms() {
        #expect(Hyprland.shortcutRequests("CTRL", "W", to: "0x55d0c0ffee10") == [
            "dispatch hl.dsp.send_shortcut({mods=\"CTRL\", key=\"W\", window=\"address:0x55d0c0ffee10\"})",
            "dispatch sendshortcut CTRL,W,address:0x55d0c0ffee10",
        ])
        // Nothing that could carry another request or a Lua expression gets in.
        for address in ["0x1,exec foot", "0x1\"})", "class:zen", "0x", "55d0"] {
            #expect(Hyprland.shortcutRequests("CTRL", "W", to: address).isEmpty)
        }
        #expect(Hyprland.shortcutRequests("CTRL\"", "W", to: "0x1").isEmpty)
        #expect(Hyprland.shortcutRequests("CTRL", "W;", to: "0x1").isEmpty)
    }

    @Test func theEnvironmentIsSetOnlyWithPlainNamesAndValues() {
        #expect(Hyprland.environmentRequests("GNOME_ACCESSIBILITY", "1") == ["eval hl.env(\"GNOME_ACCESSIBILITY\", \"1\")",
                                                                                 "keyword env GNOME_ACCESSIBILITY,1"])
        #expect(Hyprland.environmentRequests("A B", "1").isEmpty)
        #expect(Hyprland.environmentRequests("KEY", "1\")").isEmpty)
        #expect(Hyprland.environmentRequests("", "1").isEmpty)
    }

    @Test func windowsComeFromTheClientsList() throws {
        let json = #"[{"address":"0x1","pid":40,"class":"zen","title":"News"},{"address":"0x2","pid":-1},{"title":"x"}]"#
        #expect(try Hyprland.windows(Data(json.utf8)) == [CompositorWindow(address: "0x1", pid: 40, className: "zen", title: "News")])
        #expect(Hyprland.window([String: Any]()) == nil)
        #expect(throws: HyprlandError.self) { try Hyprland.windows(Data("{}".utf8)) }
    }

    @Test func theInstanceIsTheNamedOneElseTheNewest() {
        let sockets: Set<String> = ["/run/user/1000/hypr/old/.socket.sock", "/run/user/1000/hypr/new/.socket.sock"]
        let dates = ["/run/user/1000/hypr/old": Date(timeIntervalSince1970: 1), "/run/user/1000/hypr/new": Date(timeIntervalSince1970: 2)]
        func find(_ signature: String?) -> String? {
            Hyprland.instance(runtime: "/run/user/1000", signature: signature, list: { _ in ["old", "new", "dead"] },
                              modified: { dates[$0] }, exists: { sockets.contains($0) })
        }
        #expect(find("old") == "/run/user/1000/hypr/old")
        // A restarted Hyprland runs under a new signature: the newest folder with a socket.
        #expect(find("gone") == "/run/user/1000/hypr/new")
        #expect(find(nil) == "/run/user/1000/hypr/new")
        #expect(Hyprland.instance(runtime: "/r", signature: nil, list: { _ in [] }, modified: { _ in nil }, exists: { _ in false }) == nil)
    }

    @Test func theShortcutTriesTheLuaFormFirstThenTheClassicOne() throws {
        let lua = try FakeHyprland { $0.hasPrefix("dispatch hl.dsp") ? "ok" : "unknown" }
        try HyprlandSockets(environment: lua.environment).sendShortcut("CTRL", "W", to: "0xabc")
        #expect(lua.requests.count == 1 && lua.requests[0].hasPrefix("dispatch hl.dsp.send_shortcut"))

        let classic = try FakeHyprland { $0.hasPrefix("dispatch sendshortcut") ? "ok" : "Invalid dispatcher" }
        try HyprlandSockets(environment: classic.environment).sendShortcut("CTRL", "W", to: "0xabc")
        #expect(classic.requests == ["dispatch hl.dsp.send_shortcut({mods=\"CTRL\", key=\"W\", window=\"address:0xabc\"})",
                                     "dispatch sendshortcut CTRL,W,address:0xabc"])

        let neither = try FakeHyprland { _ in "no such window" }
        #expect(throws: HyprlandError.self) { try HyprlandSockets(environment: neither.environment).sendShortcut("CTRL", "W", to: "0xabc") }
    }

    @Test func windowsAndEnvironmentGoOverTheSocket() throws {
        let fake = try FakeHyprland { request in
            switch request {
            case "j/clients": #"[{"address":"0x5","pid":7,"class":"chromium","title":"Other page"}]"#
            case "j/activewindow": "{}"
            case let r where r.hasPrefix("eval"): "ok"
            default: "unknown request"
            }
        }
        let hyprland = HyprlandSockets(environment: fake.environment)
        #expect(try hyprland.windows() == [CompositorWindow(address: "0x5", pid: 7, className: "chromium", title: "Other page")])
        #expect(try hyprland.activeWindow() == nil)
        try hyprland.setEnvironment(["GNOME_ACCESSIBILITY": "1"])
        #expect(fake.requests.last == "eval hl.env(\"GNOME_ACCESSIBILITY\", \"1\")")
    }

    @Test func aHyprlandBusyAtLoginIsGivenTheEnvironmentAtALaterLook() throws {
        let busy = Mutex(true)
        let fake = try FakeHyprland { _ in busy.withLock { $0 } ? nil : "ok" }
        let hyprland = HyprlandSockets(environment: fake.environment)
        hyprland.timeout = 0.2
        var gift = EnvironmentGift()
        #expect(gift.give(["A": "1", "B": "1"], to: hyprland)?.contains("yet: no answer") == true)
        // The same reason is logged once.
        #expect(gift.give(["A": "1", "B": "1"], to: hyprland) == nil)
        busy.withLock { $0 = false }
        #expect(gift.give(["A": "1", "B": "1"], to: hyprland) == "Hyprland starts programs with A=1 and B=1 from now on")
        let asked = fake.requests.count
        #expect(gift.give(["A": "1", "B": "1"], to: hyprland) == nil)
        #expect(fake.requests.count == asked)
    }

    @Test func aHyprlandThatRefusesTheEnvironmentIsAskedOnce() throws {
        let fake = try FakeHyprland { _ in "unknown request" }
        let hyprland = HyprlandSockets(environment: fake.environment)
        var gift = EnvironmentGift()
        #expect(gift.give(["A": "1"], to: hyprland)?.hasPrefix("can't give Hyprland the accessibility settings: env A") == true)
        #expect(gift.give(["A": "1"], to: hyprland) == nil)
        #expect(fake.requests.count == 2)
    }

    @Test func aHyprlandThatDoesntAnswerFailsWithinTheTimeout() throws {
        let hung = try FakeHyprland { _ in nil }
        let hyprland = HyprlandSockets(environment: hung.environment)
        hyprland.timeout = 0.2
        let start = Date()
        #expect(throws: HyprlandError.self) { try hyprland.windows() }
        #expect(Date().timeIntervalSince(start) < 1.5)
    }

    @Test func withoutHyprlandEveryRequestFails() {
        let hyprland = HyprlandSockets(environment: ["XDG_RUNTIME_DIR": "/nonexistent-runtime"])
        #expect(!hyprland.available)
        #expect(throws: HyprlandError.self) { try hyprland.windows() }
    }
}
