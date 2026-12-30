import CornCore
@testable import CornWindow
import Foundation
import Testing

@Suite struct DesktopAppsTests {
    let files: [String: String] = [
        "/home/u/.local/share/applications/editor.desktop": """
        [Desktop Entry]
        Type=Application
        Name=Text Editor
        Name[pl]=Edytor tekstu
        Exec=editor %U
        Icon=org.example.Editor
        [Desktop Action new]
        Name=New Window
        Exec=editor --new
        """,
        "/usr/share/applications/editor.desktop": "[Desktop Entry]\nType=Application\nName=Old Editor\nExec=/usr/bin/old\n",
        "/usr/share/applications/game.desktop": "[Desktop Entry]\nType=Application\nName=Game\nExec=\"/opt/Game Folder/game\" --fullscreen\n",
        "/usr/share/applications/hidden.desktop": "[Desktop Entry]\nType=Application\nName=Hidden\nExec=hidden\nNoDisplay=true\n",
        "/usr/share/applications/flat.desktop": "[Desktop Entry]\nType=Application\nName=Flat\nExec=/usr/bin/flatpak run org.example.Flat\n",
        "/usr/share/applications/link.desktop": "[Desktop Entry]\nType=Link\nName=Web\nURL=https://example.test\n",
        "/usr/share/applications/missing.desktop": "[Desktop Entry]\nType=Application\nName=Missing\nExec=nowhere\n",
        // `TryExec` names a file that only says the app is there; the rule is for what `Exec` starts.
        "/usr/share/applications/paint.desktop": "[Desktop Entry]\nType=Application\nName=Paint\nTryExec=/opt/example/check\nExec=/opt/example/paint %F\n",
        "/usr/share/applications/gone.desktop": "[Desktop Entry]\nType=Application\nName=Gone\nTryExec=uninstalled\nExec=/usr/bin/old\n",
    ]
    let executables: Set<String> = ["/usr/bin/editor", "/usr/bin/old", "/opt/Game Folder/game", "/usr/bin/hidden", "/usr/bin/flatpak",
                                    "/opt/example/check", "/opt/example/paint"]

    func load(locale: String? = nil) -> [DesktopApp] {
        DesktopApps.load(folders: DesktopApps.folders(["XDG_DATA_DIRS": "/usr/share"], home: "/home/u"), locale: locale, path: ["/usr/bin"],
                         list: { folder in files.keys.filter { ($0 as NSString).deletingLastPathComponent == folder }.map { ($0 as NSString).lastPathComponent } },
                         read: { files[$0] }, isExecutable: { executables.contains($0) },
                         resolve: { $0 == "/usr/bin/editor" ? "/usr/lib/editor/editor" : $0 })
    }

    @Test func installedAppsComeFromTheirDesktopEntries() {
        let apps = load()
        #expect(apps.map(\.name) == ["Game", "Paint", "Text Editor"])
        #expect(apps[2] == DesktopApp(id: "editor.desktop", name: "Text Editor", icon: "org.example.Editor", executable: "/usr/lib/editor/editor"))
        #expect(apps[2].rules == [.binary(path: "/usr/lib/editor/editor")])
        // `TryExec` is found, so Paint is offered; its rule names what `Exec` starts. Gone's `TryExec` isn't found.
        #expect(apps[1].rules == [.binary(path: "/opt/example/paint")])
        #expect(apps[0].executable == "/opt/Game Folder/game" && apps[0].icon == nil)
        #expect(load(locale: "pl_PL").map(\.name).contains("Edytor tekstu"))
    }

    @Test func theFoldersFollowXDG() {
        #expect(DesktopApps.folders([:], home: "/h") == ["/h/.local/share/applications", "/usr/local/share/applications", "/usr/share/applications"])
        #expect(DesktopApps.folders(["XDG_DATA_HOME": "/d", "XDG_DATA_DIRS": "/a:/b"], home: "/h") == ["/d/applications", "/a/applications", "/b/applications"])
    }

    @Test func aChosenFileOrFolderBecomesARule() {
        #expect(DesktopApps.rules(chosen: "/opt/games", isFolder: true, isExecutable: false).rules == [.folder(path: "/opt/games")])
        #expect(DesktopApps.rules(chosen: "/opt/games/run", isFolder: false, isExecutable: true).rules == [.binary(path: "/opt/games/run")])
        let notes = DesktopApps.rules(chosen: "/opt/games/notes.txt", isFolder: false, isExecutable: false)
        #expect(notes.rules.isEmpty && notes.problem == "notes.txt is not an executable")
        // A script is followed to its program; one that can't be told, and an interpreter, are refused.
        let launched: (String) -> LinuxLaunchers.Program = { path in
            switch path {
            case "/usr/bin/game": .program("/opt/games/game-bin")
            case "/usr/bin/odd": .unknown("its program can't be told without running it")
            case "/usr/bin/small": .launcher("/opt/small/small")
            default: .itself
            }
        }
        #expect(DesktopApps.rules(chosen: "/usr/bin/game", isFolder: false, isExecutable: true, launched: launched).rules
            == [.binary(path: "/opt/games/game-bin")])
        // A small program that names one other program (Arch's chromium) might be the app or start it: both.
        #expect(DesktopApps.rules(chosen: "/usr/bin/small", isFolder: false, isExecutable: true, launched: launched).rules
            == [.binary(path: "/usr/bin/small"), .binary(path: "/opt/small/small")])
        let odd = DesktopApps.rules(chosen: "/usr/bin/odd", isFolder: false, isExecutable: true, launched: launched)
        #expect(odd.rules.isEmpty && odd.problem?.contains("would close nothing") == true && odd.problem?.contains("Add Running App") == true)
        let python = DesktopApps.rules(chosen: "/usr/bin/python3.13", isFolder: false, isExecutable: true, launched: launched)
        #expect(python.rules.isEmpty && python.problem?.contains("close all of them") == true)
    }

    @Test func anEntryStartedThroughALauncherNamesItsProgram() {
        let entries: [String: String] = [
            "/usr/share/applications/ardia.desktop": "[Desktop Entry]\nType=Application\nName=Ardia\nExec=/usr/bin/ardia %U\n",
            "/usr/share/applications/chromium.desktop": "[Desktop Entry]\nType=Application\nName=Chromium\nExec=chromium %U\n",
            "/usr/share/applications/odd.desktop": "[Desktop Entry]\nType=Application\nName=Odd\nExec=odd\n",
            "/usr/share/applications/py.desktop": "[Desktop Entry]\nType=Application\nName=Py Tool\nExec=python3 /usr/lib/x/app.py\n",
        ]
        let launched: (String) -> LinuxLaunchers.Program = { path in
            switch path {
            case "/usr/bin/ardia": .program("/usr/lib/ardia/ardia")
            case "/usr/bin/chromium": .launcher("/usr/lib/chromium/chromium")
            default: .unknown("its program can't be told without running it")
            }
        }
        let apps = DesktopApps.load(folders: ["/usr/share/applications"], locale: nil, path: ["/usr/bin"],
                                    list: { folder in entries.keys.filter { ($0 as NSString).deletingLastPathComponent == folder }.map { ($0 as NSString).lastPathComponent } },
                                    read: { entries[$0] }, isExecutable: { ["/usr/bin/ardia", "/usr/bin/chromium", "/usr/bin/odd", "/usr/bin/python3"].contains($0) },
                                    resolve: { $0 == "/usr/bin/python3" ? "/usr/bin/python3.13" : $0 },
                                    launched: { $0 == "/usr/bin/python3" ? .itself : launched($0) })
        #expect(apps.map(\.name) == ["Ardia", "Chromium", "Odd", "Py Tool"])
        #expect(apps[0].rules == [.binary(path: "/usr/lib/ardia/ardia")])
        #expect(apps[0].caption == "/usr/lib/ardia/ardia (started by /usr/bin/ardia)" && apps[0].problem == nil)
        // A small program that names another of its name might be the app itself: both are named.
        #expect(apps[1].rules == [.binary(path: "/usr/bin/chromium"), .binary(path: "/usr/lib/chromium/chromium")])
        // A script that can't be told adds no rule and says so.
        #expect(apps[2].rules.isEmpty && apps[2].executable == "/usr/bin/odd")
        #expect(apps[2].problem?.contains("would close nothing") == true)
        #expect(apps[2].caption.contains("a rule would close nothing"))
        // An entry that runs a script on an interpreter is warned about up front, with the same words and offer.
        #expect(apps[3].rules.isEmpty && apps[3].executable == "/usr/bin/python3.13")
        #expect(apps[3].problem == "Py Tool starts through a script, so a rule for it would close nothing: "
            + "\(LinuxLaunchers.onAnInterpreter). Start it and use Add Running App, or add its executable.")
        #expect(apps[3].caption.contains("a rule would close nothing"))
    }

    @Test func runningAppsAreOfferedWithoutInterpretersAndHelpers() {
        let installed = [DesktopApp(id: "ardia.desktop", name: "Ardia", icon: "ardia", executable: "/usr/lib/ardia/ardia",
                                    launcher: "/usr/bin/ardia")]
        let processes: [(executable: String, arguments: [String])] = [
            ("/usr/lib/ardia/ardia", ["/usr/lib/ardia/ardia --ozone-platform=wayland"]),
            ("/usr/lib/ardia/ardia", ["/usr/lib/ardia/ardia --type=renderer"]),
            ("/usr/lib/ardia/chrome_crashpad_handler", ["/usr/lib/ardia/chrome_crashpad_handler"]),
            ("/usr/bin/python3.13", ["python3", "/usr/bin/tool"]),
            ("/usr/bin/bash", ["/usr/bin/bash", "/usr/bin/ardia"]),
            ("/opt/tool/tool", ["/opt/tool/tool"]),
            ("/opt/gone/gone (deleted)", ["/opt/gone/gone"]),
        ]
        let apps = RunningApps.list(processes, installed: installed, isHelperProgram: { $0.hasSuffix("crashpad_handler") })
        #expect(apps.map(\.name) == ["Ardia", "tool"])
        #expect(apps.map(\.rules) == [[.binary(path: "/usr/lib/ardia/ardia")], [.binary(path: "/opt/tool/tool")]])
        #expect(apps[0].icon == "ardia")
    }
}

/// A daemon that answers from a script and records what it was sent, on whatever thread asks.
final class ScriptedDaemon: DaemonConnection, @unchecked Sendable {
    let lock = NSLock()
    var sent: [DaemonRequest] = []
    var answer: (DaemonRequest) throws -> DaemonReply
    var serviceName: String { "scripted" }

    init(_ answer: @escaping (DaemonRequest) throws -> DaemonReply) { self.answer = answer }

    func send(_ request: DaemonRequest) throws -> DaemonReply {
        lock.withLock { sent.append(request) }
        return try answer(request)
    }
}

struct Gone: Error, CustomStringConvertible { var description: String { "can't reach corn-controld: it isn't running" } }

@Suite struct DaemonLinkTests {
    @Test func requestsRunOffTheCallingThreadAndAnswersComeThroughDeliver() async {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let daemon = ScriptedDaemon { request in
            if request == .status {
                started.signal()
                release.wait()
            }
            return .done("ok")
        }
        let delivered = Locked<[Outcome]>([])
        let link = DaemonLink(connection: daemon) { work in work() }
        let done = DispatchSemaphore(value: 0)
        // The daemon hangs on the first request; `send` returns at once all the same.
        link.send([.status, .snapshot]) { outcomes in
            delivered.with { $0 += outcomes }
            done.signal()
        }
        started.wait()
        #expect(delivered.get.isEmpty)
        release.signal()
        done.wait()
        #expect(delivered.get == [.reply(.done("ok")), .reply(.done("ok"))])
        #expect(daemon.lock.withLock { daemon.sent } == [.status, .snapshot])
    }

    @Test func aConnectionFailureEndsTheRun() {
        let daemon = ScriptedDaemon { _ in throw Gone() }
        let link = DaemonLink(connection: daemon) { work in work() }
        let done = DispatchSemaphore(value: 0)
        let got = Locked<[Outcome]>([])
        link.send([.status, .snapshot]) { outcomes in
            got.with { $0 = outcomes }
            done.signal()
        }
        done.wait()
        #expect(got.get == [.unreachable("can't reach corn-controld: it isn't running")])
        #expect(daemon.lock.withLock { daemon.sent } == [.status])
    }

    @Test func refreshesNeverOverlapAndStopWithTheWindow() {
        var plan = RefreshPlan()
        var got: [Bool] = []
        got.append(plan.want())
        plan.windowOpen = true
        got += [plan.want(), plan.want(), plan.want()]
        // One more follows the one on its way, not two.
        got += [plan.finished(), plan.want(), plan.finished(), plan.want()]
        plan.windowOpen = false
        got += [plan.want(), plan.finished()]
        #expect(got == [false, true, false, false, true, true, false, true, false, false])
        #expect(RefreshPlan.requests == [.status, .snapshot])
    }

    /// The window's loop: a refresh asked for while one is on its way is sent when that one comes back, and the timer
    /// keeps refreshing after it.
    @Test func aRefreshAskedForMeanwhileIsSentAndTheTimerGoesOn() {
        var plan = RefreshPlan()
        plan.windowOpen = true
        var sent = 0
        var waiting = 0
        func refresh() {
            if plan.want() {
                sent += 1
                waiting += 1
            }
        }
        func answer() {
            waiting -= 1
            if plan.finished() { refresh() }
        }
        refresh()
        refresh()  // a change was answered while the refresh is on its way
        answer()
        #expect(sent == 2 && waiting == 1)
        answer()
        for _ in 0..<3 {
            refresh()  // the timer
            answer()
        }
        #expect(sent == 5 && waiting == 0)
    }

    @Test func devArgumentsReachADevDaemon() {
        #expect(WindowArguments(["corn-control"]).socket == "/run/corn-control/daemon.sock")
        let dev = WindowArguments(["corn-control", "--dev", "/tmp/corn-dev"])
        #expect(dev.dev == "/tmp/corn-dev" && dev.socket.hasSuffix("/corn-dev/daemon.sock") && dev.unknown.isEmpty)
        #expect(WindowArguments(["corn-control", "--dev=/x", "--what"]).unknown == ["--what"])
    }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func with<R>(_ f: (inout Value) -> R) -> R { lock.withLock { f(&value) } }
    var get: Value { lock.withLock { value } }
}
