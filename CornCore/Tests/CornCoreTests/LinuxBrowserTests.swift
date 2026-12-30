import CornCore
import Foundation
import Testing

@Suite struct LinuxBrowserTests {
    func engine(_ files: Set<String>) -> LinuxBrowserEngine? {
        LinuxBrowsers.engine(executable: "/opt/b/browser") { files.contains($0) }
    }

    @Test func theEngineIsToldByTheFilesBesideTheExecutable() {
        #expect(engine(["/opt/b/libxul.so"]) == .gecko)
        #expect(engine(["/opt/b/resources.pak", "/opt/b/chrome_100_percent.pak"]) == .chromium)
        #expect(engine(["/opt/b/resources.pak", "/opt/b/v8_context_snapshot.bin"]) == .chromium)
        // Electron and CEF apps carry Chromium's files and are no browsers.
        #expect(engine(["/opt/b/resources.pak", "/opt/b/chrome_100_percent.pak", "/opt/b/resources/app.asar"]) == nil)
        #expect(engine(["/opt/b/resources.pak", "/opt/b/chrome_100_percent.pak", "/opt/b/libcef.so"]) == nil)
        #expect(engine(["/opt/b/resources.pak"]) == nil)
        #expect(engine([]) == nil)
    }

    @Test func helperProcessesAreNoBrowsers() {
        #expect(LinuxBrowsers.isHelper(arguments: ["/usr/lib/chromium/chromium", "--type=renderer", "--lang=en"]))
        #expect(LinuxBrowsers.isHelper(arguments: ["/usr/lib/chromium/chromium --type=zygote --no-sandbox"]))
        #expect(LinuxBrowsers.isHelper(arguments: ["/opt/fox/fox -contentproc -isForBrowser -prefsLen 1 tab"]))
        #expect(!LinuxBrowsers.isHelper(arguments: ["/usr/lib/chromium/chromium", "--force-renderer-accessibility"]))
        #expect(!LinuxBrowsers.isHelper(arguments: ["/opt/fox/fox", "https://site.example/?a=--type=x"]))
        // The program's own name never counts as a switch.
        #expect(!LinuxBrowsers.isHelper(arguments: ["--type=odd-name"]))
    }

    /// The files of the current Arch packages (`firefox` 162, `chromium`) and of the archives `zen-browser-bin` and
    /// `ardia-bin` install, executables and the engine's marks.
    static let layouts: [String: [String]] = [
        "/usr/lib/firefox": ["firefox", "crashhelper", "crashreporter", "pingsender", "gfxtest", "libxul.so", "omni.ja"],
        "/opt/zen-browser-bin": ["zen", "zen-bin", "updater", "pingsender", "gfxtest", "libxul.so"],
        "/usr/lib/chromium": ["chromium", "chrome_crashpad_handler", "chrome-sandbox", "resources.pak",
                              "chrome_100_percent.pak", "v8_context_snapshot.bin"],
        "/usr/lib/ardia": ["ardia", "ardia-launch", "chrome", "ardia-update", "ardia-update-verify", "chrome_crashpad_handler",
                           "chrome-sandbox", "libardia_app.so", "resources.pak", "chrome_100_percent.pak", "v8_context_snapshot.bin"],
    ]

    @Test func theHelpersBrowsersShipBesideTheEngineAreNoBrowsers() {
        let files = Set(Self.layouts.flatMap { folder, names in names.map { folder + "/" + $0 } })
        let browsers: Set<String> = ["/usr/lib/firefox/firefox", "/opt/zen-browser-bin/zen-bin", "/usr/lib/chromium/chromium",
                                     "/usr/lib/ardia/ardia"]
        let helpers: Set<String> = [
            "/usr/lib/firefox/crashhelper", "/usr/lib/firefox/crashreporter", "/usr/lib/firefox/pingsender", "/usr/lib/firefox/gfxtest",
            "/opt/zen-browser-bin/updater", "/opt/zen-browser-bin/pingsender", "/opt/zen-browser-bin/gfxtest",
            "/usr/lib/chromium/chrome_crashpad_handler", "/usr/lib/chromium/chrome-sandbox",
            "/usr/lib/ardia/chrome_crashpad_handler", "/usr/lib/ardia/chrome-sandbox", "/usr/lib/ardia/ardia-update-verify",
        ]
        for program in browsers.union(helpers) {
            // Every one of them sits beside the engine: only its name tells the helper.
            #expect(LinuxBrowsers.engine(executable: program, exists: files.contains) != nil, "\(program)")
            #expect(LinuxBrowsers.isHelperProgram(executable: program, installedByRoot: { _ in true }) == helpers.contains(program),
                    "\(program)")
        }
        // A copy of a browser renamed to a helper's name, in a folder the user can write, is still a browser; only
        // Chromium's crash handler is told by its name alone, as before.
        #expect(!LinuxBrowsers.isHelperProgram(executable: "/home/u/fox/crashhelper", installedByRoot: { _ in false }))
        #expect(!LinuxBrowsers.isHelperProgram(executable: "/home/u/zen/updater", installedByRoot: { _ in false }))
        #expect(LinuxBrowsers.isHelperProgram(executable: "/home/u/chromium/chrome_crashpad_handler", installedByRoot: { _ in false }))
        // The command line (`argv[0]`) no longer makes a crash handler: a browser started under that name is one.
        #expect(!LinuxBrowsers.isHelper(arguments: ["/usr/lib/chromium/chrome_crashpad_handler", "--monitor-self"]))
    }

    @Test func onlyAFileAndFolderNobodyButRootMayWriteCountAsInstalledByRoot() throws {
        // Executables are read through /proc/PID/exe, with every symlink resolved.
        #expect(LinuxBrowsers.installedByRoot(URL(fileURLWithPath: "/usr/bin/env").resolvingSymlinksInPath().path))
        // `/tmp` by its real path: on macOS a symlink to `/private/tmp`, which Foundation's own resolving drops.
        let tmp = realpath("/tmp", nil).map { path in defer { free(path) }; return String(cString: path) } ?? "/tmp"
        #expect(!LinuxBrowsers.installedByRoot(tmp), "a folder everyone may write")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appendingPathComponent("crashhelper").path
        #expect(FileManager.default.createFile(atPath: copy, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755]))
        #expect(getuid() == 0 || !LinuxBrowsers.installedByRoot(copy))
        #expect(!LinuxBrowsers.installedByRoot(folder.path + "/missing"))
    }

    @Test func aBrowserIsOnAnEngineOrRegisteredForWebLinksAndNotListed() {
        #expect(LinuxBrowsers.isBrowser(executable: "/opt/fox/fox", engine: .gecko, desktop: [:], notBrowsers: []))
        #expect(!LinuxBrowsers.isBrowser(executable: "/usr/lib/thunderbird/thunderbird", engine: .gecko, desktop: [:], notBrowsers: []))
        #expect(LinuxBrowsers.isBrowser(executable: "/usr/bin/lynx-gui", engine: nil, desktop: ["/usr/bin/lynx-gui": "lynx-gui.desktop"],
                                        notBrowsers: []))
        #expect(!LinuxBrowsers.isBrowser(executable: "/usr/bin/foot", engine: nil, desktop: [:], notBrowsers: []))
        let desktop = ["/opt/fox/fox": "org.example.Fox.desktop"]
        for listed in ["fox", "FOX", "/opt/fox/fox", "org.example.Fox.desktop", "org.example.fox"] {
            #expect(!LinuxBrowsers.isBrowser(executable: "/opt/fox/fox", engine: .gecko, desktop: desktop, notBrowsers: [listed]))
        }
        #expect(LinuxBrowsers.isBrowser(executable: "/opt/fox/fox", engine: .gecko, desktop: desktop, notBrowsers: ["fox.desktop"]))
    }

    @Test func aDesktopEntryOpensWebLinksWhenItTakesHttpAndHttps() {
        let both = """
        [Desktop Entry]
        Name=Browser
        Exec=env MOZ_X=1 "/opt/My Browser/browser" %U
        MimeType=text/html;x-scheme-handler/http;x-scheme-handler/https;

        [Desktop Action new-window]
        Exec=/opt/other/thing --new-window
        """
        let entry = DesktopEntry(contents: both)
        #expect(entry.opensWebLinks && entry.program == "/opt/My Browser/browser")
        #expect(!DesktopEntry(contents: "[Desktop Entry]\nExec=viewer %u\nMimeType=x-scheme-handler/http;\n").opensWebLinks)
        #expect(!DesktopEntry(contents: both.replacingOccurrences(of: "Name=Browser", with: "Hidden=true")).opensWebLinks)
        #expect(DesktopEntry(contents: "[Desktop Entry]\nExec=browser\n").program == "browser")
    }

    @Test func terminalsEditorsAndMailClientsRegisteredForWebLinksAreNoBrowsers() {
        let web = "[Desktop Entry]\nExec=prog %U\nMimeType=x-scheme-handler/http;x-scheme-handler/https;\n"
        #expect(DesktopEntry(contents: web).registersBrowser)
        #expect(DesktopEntry(contents: web + "Categories=Network;WebBrowser;\n").registersBrowser)
        for category in ["System;TerminalEmulator;", "Utility;TextEditor;", "Development;IDE;", "Office;Email;"] {
            let entry = DesktopEntry(contents: web + "Categories=\(category)\n")
            #expect(entry.opensWebLinks && !entry.registersBrowser)
        }
        // A mail client on a browser engine is no browser when an entry registers it either.
        #expect(!LinuxBrowsers.isBrowser(executable: "/usr/lib/thunderbird/thunderbird", engine: nil,
                                         desktop: ["/usr/lib/thunderbird/thunderbird": "thunderbird.desktop"], notBrowsers: []))
    }

    @Test func systemEntriesComeFirstAndTheUsersOnlyAddBrowsers() {
        let web = "\nMimeType=x-scheme-handler/http;x-scheme-handler/https;\n"
        func entry(_ exec: String, _ extra: String = "") -> DesktopEntry { DesktopEntry(contents: "[Desktop Entry]\nExec=\(exec)" + web + extra) }
        let resolve: (String) -> String? = { $0.hasPrefix("/") ? $0 : "/usr/bin/" + $0 }
        let found = LinuxBrowsers.registrations(
            system: [("a.desktop", entry("browser")), ("b.desktop", entry("/usr/bin/browser")), ("t.desktop", entry("term", "Categories=TerminalEmulator;"))],
            user: [("mine.desktop", entry("browser")), ("own.desktop", entry("/home/u/bin/own")), ("own2.desktop", entry("/home/u/bin/own"))],
            resolve: resolve)
        #expect(found == ["/usr/bin/browser": "a.desktop", "/home/u/bin/own": LinuxBrowsers.userAdded])
    }

    @Test func aUsersEntryGivesNoIDTheNotABrowserListMatches() {
        let web = "\nMimeType=x-scheme-handler/http;x-scheme-handler/https;\n"
        let engineBrowser = "/opt/gecko/browser-bin"
        // The user names their entry for an engine browser after a program the list already holds.
        let found = LinuxBrowsers.registrations(system: [], user: [("kitty.desktop", DesktopEntry(contents: "[Desktop Entry]\nExec=\(engineBrowser)" + web))],
                                                resolve: { $0 })
        #expect(found == [engineBrowser: LinuxBrowsers.userAdded])
        #expect(!LinuxBrowsers.listed(executable: engineBrowser, desktopID: found[engineBrowser], notBrowsers: ["kitty", "kitty.desktop"]))
        #expect(LinuxBrowsers.isBrowser(executable: engineBrowser, engine: .gecko, desktop: found, notBrowsers: ["kitty"]))
        // A system entry's ID still counts.
        #expect(LinuxBrowsers.listed(executable: engineBrowser, desktopID: "kitty.desktop", notBrowsers: ["kitty"]))
    }

    @Test func aProgramASystemEntryCallsATerminalStaysNoBrowserWhateverAUsersEntrySays() {
        let web = "\nMimeType=x-scheme-handler/http;x-scheme-handler/https;\n"
        let found = LinuxBrowsers.registrations(
            system: [("term.desktop", DesktopEntry(contents: "[Desktop Entry]\nExec=term" + web + "Categories=System;TerminalEmulator;\n")),
                     ("edit.desktop", DesktopEntry(contents: "[Desktop Entry]\nExec=edit\nCategories=Utility;TextEditor;\n"))],
            user: [("term-web.desktop", DesktopEntry(contents: "[Desktop Entry]\nExec=term" + web)),
                   ("edit-web.desktop", DesktopEntry(contents: "[Desktop Entry]\nExec=edit" + web + "Categories=Network;WebBrowser;\n")),
                   ("other.desktop", DesktopEntry(contents: "[Desktop Entry]\nExec=other" + web))],
            resolve: { "/usr/bin/" + $0 })
        #expect(found == ["/usr/bin/other": LinuxBrowsers.userAdded])
    }

    @Test func theStatusSaysWhetherTheAgentRunsAndWhatItReads() {
        let zen = AgentBrowser(name: "zen-bin", pid: 40, reading: "reading through AT-SPI", unreadable: false)
        let plain = AgentBrowser(name: "chromium", pid: 50, reading: "unreadable: started without --force-renderer-accessibility",
                                 unreadable: true)
        var status = StatusReport(at: Date(timeIntervalSince1970: 0), blocks: [], agentReported: true)
        #expect(status.agentLines.isEmpty)
        status.agentBrowsers = [zen, plain]
        #expect(status.agentLines == ["agent: running, 2 browsers:", "  zen-bin (pid 40): reading through AT-SPI",
                                      "  chromium (pid 50): unreadable: started without --force-renderer-accessibility"])
        status.agentBrowsers = []
        #expect(status.agentLines == ["agent: running, 0 browsers"])
        status.agentReported = false
        #expect(status.agentLines == ["agent: not running (no report since the daemon started)"])
        status.agentReported = true
        status.agentSilentSince = Date(timeIntervalSince1970: 0)
        #expect(status.agentLines.isEmpty)
    }

    @Test func theBrowsersTheAgentSeesTravelInItsReports() throws {
        var report = UsageReport(seconds: [:], at: Date(timeIntervalSince1970: 100))
        report.seen = [AgentBrowser(name: "zen-bin", pid: 40, reading: "reading through AT-SPI", unreadable: false)]
        let back = try JSONDecoder().decode(UsageReport.self, from: JSONEncoder().encode(report))
        #expect(back.seen == report.seen)
        // An agent that doesn't say sends none.
        let old = try JSONDecoder().decode(UsageReport.self, from: JSONEncoder().encode(UsageReport(seconds: [:], at: Date(timeIntervalSince1970: 100))))
        #expect(old.seen == nil)
    }
}
