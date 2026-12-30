@testable import CornAgent
import CornCore
@testable import corn_controld
import Foundation
import Testing

@Suite struct BrowserProcessTests {
    @Test func geckoNeedsTheAccessibilityVariableAndChromiumTheSwitch() {
        #expect(AccessibilitySettings.missing(engine: .gecko, environment: ["GNOME_ACCESSIBILITY": "1"], arguments: ["/opt/fox/fox"]) == nil)
        #expect(AccessibilitySettings.missing(engine: .gecko, environment: [:], arguments: ["/opt/fox/fox"]) == "started without GNOME_ACCESSIBILITY=1")
        // An environment it can't read says nothing.
        #expect(AccessibilitySettings.missing(engine: .gecko, environment: nil, arguments: ["/opt/fox/fox"]) == nil)
        // Chromium rewrites its command line into one string: the switch counts in any word.
        #expect(AccessibilitySettings.missing(engine: .chromium, environment: nil,
                                              arguments: ["/usr/lib/chromium/chromium --force-renderer-accessibility --flag"]) == nil)
        #expect(AccessibilitySettings.missing(engine: .chromium, environment: ["ACCESSIBILITY_ENABLED": "1"],
                                              arguments: ["/usr/lib/chromium/chromium"]) == "started without --force-renderer-accessibility")
        #expect(AccessibilitySettings.missing(engine: nil, environment: [:], arguments: ["/usr/bin/browser"]) == nil)
    }

    @Test func ardiasCommandLineInOneArgumentIsReadWordByWord() {
        // Ardia (Chromium) rewrites its command line into one argument, after the switches its launcher adds.
        let started = "/usr/lib/ardia/ardia --ardia-shared-wayland-display --ozone-platform=wayland --force-renderer-accessibility"
        #expect(AccessibilitySettings.missing(engine: .chromium, environment: nil, arguments: [started + " https://site.example/"]) == nil)
        #expect(AccessibilitySettings.missing(engine: .chromium, environment: nil, arguments: [started]) == nil)
        #expect(!LinuxBrowsers.isHelper(arguments: [started]))
        let without = "/usr/lib/ardia/ardia --ardia-shared-wayland-display --ozone-platform=wayland"
        #expect(AccessibilitySettings.missing(engine: .chromium, environment: nil, arguments: [without])
            == "started without --force-renderer-accessibility")
        // Words that only contain the switch don't count.
        #expect(AccessibilitySettings.missing(engine: .chromium, environment: nil,
                                              arguments: [without + " https://site.example/?q=--force-renderer-accessibility"])
            == "started without --force-renderer-accessibility")
        #expect(LinuxBrowsers.isHelper(arguments: ["/usr/lib/ardia/ardia --type=renderer --enable-features=X"]))
    }

    @Test func theEnvironmentIsReadFromNulSeparatedPairs() {
        let data = Data("A=1\0EMPTY=\0WITH=eq=uals\0junk\0".utf8)
        #expect(AccessibilitySettings.environment(data) == ["A": "1", "EMPTY": "", "WITH": "eq=uals"])
    }

    @Test func theStartTimeComesAfterACommandNameWithSpacesAndParentheses() {
        let fields = ["S", "1", "7", "7", "0", "-1", "4194560"] + Array(repeating: "0", count: 12) + ["98765"] + Array(repeating: "0", count: 30)
        #expect(ProcessStart.parse("40 (Web Content) (x)) " + fields.joined(separator: " ")) == 98765)
        #expect(ProcessStart.parse("40 (short) S 1") == nil)
        #expect(ProcessStart.parse("garbage") == nil)
    }

    @Test func theDaemonsBackstopClosesOnlyBrowsersMainProcesses() throws {
        let config = Configuration(blocks: [Block(name: "News", web: ["site.example/news"])])
        let policy = EffectivePolicy(configuration: config, at: Date(), usage: [:], allowancesSuspended: true, clock: WeekClock())
        let offered = try #require(BrowserBackstop(agentSilent: true, policy: policy, reportedIDs: ["/opt/reported/browser"]))
        let engines: Set<String> = ["/opt/fox/libxul.so", "/usr/lib/thunderbird/libxul.so", "/usr/lib/chromium/resources.pak",
                                    "/usr/lib/chromium/chrome_100_percent.pak", "/opt/editor/resources.pak",
                                    "/opt/editor/chrome_100_percent.pak", "/opt/editor/resources/app.asar"]
        let args: [Int32: [String]] = [
            10: ["/opt/fox/fox"], 11: ["/opt/fox/fox -contentproc -isForBrowser 12 tab"], 20: ["/usr/lib/chromium/chromium"],
            21: ["/usr/lib/chromium/chromium", "--type=renderer"], 22: ["/usr/lib/chromium/chrome_crashpad_handler", "--monitor-self"],
            30: ["/usr/lib/thunderbird/thunderbird"], 40: ["/opt/editor/editor"], 50: ["/opt/reported/browser"], 60: ["/usr/bin/foot"],
        ]
        let paths: [Int32: String] = [10: "/opt/fox/fox", 11: "/opt/fox/fox", 20: "/usr/lib/chromium/chromium",
                                      21: "/usr/lib/chromium/chromium", 22: "/usr/lib/chromium/chrome_crashpad_handler",
                                      30: "/usr/lib/thunderbird/thunderbird", 40: "/opt/editor/editor", 50: "/opt/reported/browser",
                                      60: "/usr/bin/foot"]
        let processes = paths.map { ProcessEntry(pid: $0.key, uid: 1000, path: $0.value) }
        var watch = LinuxBrowserBackstop()
        watch.exists = { engines.contains($0) }
        watch.arguments = { args[$0] ?? [] }
        watch.installedByRoot = { _ in true }
        let (browsers, mains) = watch.prepare(offered, processes: processes, notBrowsers: [])
        #expect(Set(mains.keys) == [10, 20, 50])
        #expect(mains[20] == CodeIdentity(identifier: "/usr/lib/chromium/chromium"))
        #expect(browsers.reportedIDs == ["/opt/fox/fox", "/usr/lib/chromium/chromium", "/opt/reported/browser"])

        // The user's not-a-browser list wins.
        let (_, listed) = watch.prepare(offered, processes: processes, notBrowsers: ["fox"])
        #expect(Set(listed.keys) == [20, 50])
    }

    @Test func firefoxsCrashHelperIsNoSecondBrowserButARenamedCopyIs() throws {
        let config = Configuration(blocks: [Block(name: "News", web: ["site.example/news"])])
        let policy = EffectivePolicy(configuration: config, at: Date(), usage: [:], allowancesSuspended: true, clock: WeekClock())
        let offered = try #require(BrowserBackstop(agentSilent: true, policy: policy, reportedIDs: []))
        // Firefox 162 from Arch keeps `crashhelper` running beside `libxul.so`; the user's copy of Firefox under that
        // name lies in a folder the user can write.
        let paths: [Int32: String] = [10: "/usr/lib/firefox/firefox", 11: "/usr/lib/firefox/crashhelper",
                                      12: "/usr/lib/firefox/firefox", 20: "/home/u/fox/crashhelper"]
        let args: [Int32: [String]] = [10: ["/usr/lib/firefox/firefox"], 11: ["/usr/lib/firefox/crashhelper", "10", "3", "4"],
                                       12: ["/usr/lib/firefox/firefox -contentproc -isForBrowser 10 tab"],
                                       20: ["/home/u/fox/crashhelper"]]
        var watch = LinuxBrowserBackstop()
        watch.exists = { ["/usr/lib/firefox/libxul.so", "/home/u/fox/libxul.so"].contains($0) }
        watch.arguments = { args[$0] ?? [] }
        watch.installedByRoot = { $0.hasPrefix("/usr/") }
        let (browsers, mains) = watch.prepare(offered, processes: paths.map { ProcessEntry(pid: $0.key, uid: 1000, path: $0.value) },
                                              notBrowsers: [])
        #expect(Set(mains.keys) == [10, 20])
        #expect(browsers.reportedIDs == ["/usr/lib/firefox/firefox", "/home/u/fox/crashhelper"])
    }

    /// The actions the daemon's backstop takes for `processes` while the agent is silent under a path block.
    func backstopActions(reported: Set<String>, processes: [ProcessEntry], notBrowsers: [String], desktop: [String: String])
        throws -> [ProcessBackstop.Action] {
        let config = Configuration(blocks: [Block(name: "News", web: ["site.example/news"])], notBrowsers: notBrowsers)
        let policy = EffectivePolicy(configuration: config, at: Date(), usage: [:], allowancesSuspended: true, clock: WeekClock())
        let offered = try #require(BrowserBackstop(agentSilent: true, policy: policy, reportedIDs: reported, notBrowsers: notBrowsers))
        var watch = LinuxBrowserBackstop()
        watch.exists = { $0 == "/opt/fox/libxul.so" }
        watch.arguments = { [ProcessEntry.path(of: $0, in: processes)] }
        let (browsers, mains) = watch.prepare(offered, processes: processes, notBrowsers: notBrowsers, desktop: desktop)
        var backstop = ProcessBackstop(protected: ProtectedProcesses(ownPID: 1, ownPaths: [], systemFolders: []))
        let code: (ProcessEntry) -> CodeIdentity? = { p in mains[p.pid].flatMap { $0.identifier == p.path ? $0 : nil } }
        return backstop.step(processes: processes, policy: policy, browsers: browsers, bundleID: { _ in nil },
                             codeIdentity: code, at: Date())
    }

    @Test func aProgramTheUserListedIsNeverClosedAsABrowserEvenWhenTheAgentReportedIt() throws {
        let fox = ProcessEntry(pid: 10, uid: 1000, path: "/opt/fox/fox")
        let desktop = ["/opt/fox/fox": "org.example.Fox.desktop"]
        // Reported earlier and on an engine: closed while nothing lists it.
        #expect(try backstopActions(reported: ["/opt/fox/fox"], processes: [fox], notBrowsers: [], desktop: desktop).count == 1)
        for listed in ["fox", "/opt/fox/fox", "org.example.Fox", "org.example.fox.desktop"] {
            #expect(try backstopActions(reported: ["/opt/fox/fox"], processes: [fox], notBrowsers: [listed], desktop: desktop).isEmpty)
        }
        // A reported program with no engine and no entry, listed by name.
        let plain = ProcessEntry(pid: 20, uid: 1000, path: "/opt/plain/plain")
        #expect(try backstopActions(reported: ["/opt/plain/plain"], processes: [plain], notBrowsers: [], desktop: [:]).count == 1)
        #expect(try backstopActions(reported: ["/opt/plain/plain"], processes: [plain], notBrowsers: ["plain"], desktop: [:]).isEmpty)
    }

    @Test func aBrowserKnownOnlyFromItsDesktopEntryIsClosedWithoutAReport() throws {
        let lynx = ProcessEntry(pid: 30, uid: 1000, path: "/usr/bin/lynx-gui")
        let foot = ProcessEntry(pid: 31, uid: 1000, path: "/usr/bin/foot")
        let actions = try backstopActions(reported: [], processes: [lynx, foot], notBrowsers: [],
                                          desktop: ["/usr/bin/lynx-gui": "lynx-gui.desktop"])
        #expect(actions.map(\.process.pid) == [30])
        #expect(try backstopActions(reported: [], processes: [lynx], notBrowsers: ["lynx-gui"],
                                    desktop: ["/usr/bin/lynx-gui": "lynx-gui.desktop"]).isEmpty)
    }

    /// A folder tree for `DesktopFolders`: a system folder, a home, executables under `bin`.
    struct DesktopTree {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("corn-desktop-\(UUID().uuidString)")
        var system: URL { root.appendingPathComponent("system") }
        var home: URL { root.appendingPathComponent("home") }
        var user: URL { home.appendingPathComponent(".local/share/applications") }
        var bin: URL { root.appendingPathComponent("bin") }

        init() throws {
            for dir in [system, user, bin] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        }

        func program(_ name: String) throws -> String {
            let path = bin.appendingPathComponent(name).path
            #expect(FileManager.default.createFile(atPath: path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755]))
            return path
        }

        func entry(_ folder: URL, _ name: String, exec: String, extra: String = "") throws {
            let text = "[Desktop Entry]\nExec=\(exec) %U\nMimeType=x-scheme-handler/http;x-scheme-handler/https;\n\(extra)"
            try text.write(to: folder.appendingPathComponent(name), atomically: false, encoding: .utf8)
        }

        func folders() -> DesktopFolders {
            var folders = DesktopFolders()
            folders.systemFolders = [system.path]
            folders.path = [bin.path]
            let home = home.path
            folders.home = { $0 == 1000 ? home : nil }
            return folders
        }
    }

    @Test func theDaemonReadsDesktopEntriesAndTheUsersOnlyAddBrowsers() throws {
        let tree = try DesktopTree()
        defer { try? FileManager.default.removeItem(at: tree.root) }
        let browser = try tree.program("browser")
        let own = try tree.program("own-browser")
        let term = try tree.program("term")
        try tree.entry(tree.system, "org.example.Browser.desktop", exec: "browser")
        try tree.entry(tree.system, "org.example.Term.desktop", exec: "term", extra: "Categories=System;TerminalEmulator;\n")
        // The user's entries: one adds a browser, one hides the system's browser, one renames it.
        try tree.entry(tree.user, "own.desktop", exec: own)
        try tree.entry(tree.user, "org.example.Browser.desktop", exec: "browser", extra: "Hidden=true\n")
        try tree.entry(tree.user, "renamed.desktop", exec: browser)
        var folders = tree.folders()
        #expect(folders.registrations(user: nil) == [browser: "org.example.Browser.desktop"])
        #expect(folders.registrations(user: 1000) == [browser: "org.example.Browser.desktop", own: LinuxBrowsers.userAdded])
        _ = term

        // A new entry counts once its folder changed.
        let later = try tree.program("later")
        try tree.entry(tree.user, "later.desktop", exec: later)
        #expect(folders.registrations(user: 1000)[later] == LinuxBrowsers.userAdded)
    }

    @Test func anEntryEditedInPlaceCountsWithinTheRefreshTime() throws {
        let tree = try DesktopTree()
        defer { try? FileManager.default.removeItem(at: tree.root) }
        let browser = try tree.program("browser")
        let renamed = try tree.program("renamed")
        try tree.entry(tree.system, "org.example.Browser.desktop", exec: "browser")
        var folders = tree.folders()
        var clock = Date(timeIntervalSince1970: 1000)
        folders.now = { clock }
        let folderTime = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: folderTime], ofItemAtPath: tree.system.path)
        #expect(folders.registrations(user: 1000) == [browser: "org.example.Browser.desktop"])
        // The same file rewritten in place, its folder's time put back: not seen at once.
        let file = tree.system.appendingPathComponent("org.example.Browser.desktop")
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("[Desktop Entry]\nExec=renamed %U\nMimeType=x-scheme-handler/http;x-scheme-handler/https;\n".utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: folderTime], ofItemAtPath: tree.system.path)
        clock += DesktopFolders.refreshAfter - 1
        #expect(folders.registrations(user: 1000) == [browser: "org.example.Browser.desktop"])
        clock += 1
        #expect(folders.registrations(user: 1000) == [renamed: "org.example.Browser.desktop"])
    }

    @Test func theAgentReadsDesktopEntriesByTheDaemonsRules() throws {
        let tree = try DesktopTree()
        defer { try? FileManager.default.removeItem(at: tree.root) }
        let browser = try tree.program("browser")
        let term = try tree.program("term")
        let own = try tree.program("own")
        let renamed = try tree.program("renamed")
        try tree.entry(tree.system, "org.example.Browser.desktop", exec: "browser")
        try tree.entry(tree.system, "org.example.Term.desktop", exec: "term", extra: "Categories=System;TerminalEmulator;\n")
        // The user's entries: the terminal as a browser, and one named after a program the list holds.
        try tree.entry(tree.user, "term-web.desktop", exec: term)
        try tree.entry(tree.user, "kitty.desktop", exec: own)
        let scanner = BrowserScanner(environment: ["HOME": tree.home.path, "XDG_DATA_DIRS": tree.root.path, "PATH": tree.bin.path])
        try FileManager.default.moveItem(at: tree.system, to: tree.root.appendingPathComponent("applications"))
        let system = tree.root.appendingPathComponent("applications")
        var clock = Date(timeIntervalSince1970: 1000)
        scanner.now = { clock }
        let folderTime = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: folderTime], ofItemAtPath: system.path)
        #expect(scanner.desktopRegistrations() == [browser: "org.example.Browser.desktop", own: LinuxBrowsers.userAdded])

        // Edited in place, the folder's time put back: seen within the refresh time.
        let handle = try FileHandle(forWritingTo: system.appendingPathComponent("org.example.Browser.desktop"))
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("[Desktop Entry]\nExec=renamed %U\nMimeType=x-scheme-handler/http;x-scheme-handler/https;\n".utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: folderTime], ofItemAtPath: system.path)
        clock += BrowserScanner.desktopRefresh - 1
        #expect(scanner.desktopRegistrations()[renamed] == nil)
        clock += 1
        #expect(scanner.desktopRegistrations()[renamed] == "org.example.Browser.desktop")
    }

    @Test func theDaemonFollowsNoLinkIntoOrInTheUsersFolderAndSkipsBigFiles() throws {
        let tree = try DesktopTree()
        defer { try? FileManager.default.removeItem(at: tree.root) }
        let outside = tree.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let linked = try tree.program("linked")
        let big = try tree.program("big")
        let plain = try tree.program("plain")
        try tree.entry(outside, "linked.desktop", exec: linked)
        try FileManager.default.createSymbolicLink(at: tree.user.appendingPathComponent("linked.desktop"),
                                                   withDestinationURL: outside.appendingPathComponent("linked.desktop"))
        try tree.entry(tree.user, "big.desktop", exec: big, extra: String(repeating: "#\n", count: DesktopFolders.maxSize))
        try tree.entry(tree.user, "plain.desktop", exec: plain)
        // The same link in a system folder is followed.
        try FileManager.default.createSymbolicLink(at: tree.system.appendingPathComponent("linked.desktop"),
                                                   withDestinationURL: outside.appendingPathComponent("linked.desktop"))
        var folders = tree.folders()
        #expect(folders.registrations(user: 1000) == [plain: LinuxBrowsers.userAdded, linked: "linked.desktop"])

        // A link on the way into the folder: nothing of the user's is read.
        let share = tree.home.appendingPathComponent(".local/share")
        try FileManager.default.moveItem(at: share, to: tree.root.appendingPathComponent("share"))
        try FileManager.default.createSymbolicLink(at: share, withDestinationURL: tree.root.appendingPathComponent("share"))
        #expect(folders.registrations(user: 1000) == [linked: "linked.desktop"])
    }
}

extension ProcessEntry {
    /// The path of `pid` among `processes`, for a fake command line.
    static func path(of pid: Int32, in processes: [ProcessEntry]) -> String {
        processes.first { $0.pid == pid }?.path ?? ""
    }
}
