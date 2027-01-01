import CornCore
@testable import CornWindow
import Foundation
import Testing

/// The window's import, uninstall and browser-switch dialogs.
@Suite struct ImportSessionTests {
    /// The window's state over `daemon`, as a refresh gives it.
    private func state(_ daemon: DaemonController) -> WindowState {
        var s = WindowState()
        s.refreshed(status: .reply(.status(StatusReport(at: Fixture.t0, blocks: [], uninstall: daemon.uninstallStatus(at: Fixture.t0)))),
                    snapshot: .reply(.snapshot(daemon.state)), monotonic: 100)
        return s
    }

    private func importing(_ c: Configuration, into daemon: DaemonController) throws -> ImportSession {
        var session = ImportSession()
        session.choose(path: "/home/u/mac.json", .success(c))
        #expect(!session.canImport)
        let check = session.check()
        let request = try #require(check)
        #expect(request == .checkImport(c) && session.busy)
        var copy = daemon
        session.checkAnswered(.reply(copy.handle(request, at: Fixture.t0)))
        #expect(copy.state == daemon.state)
        return session
    }

    @Test func aMacFileIsImportedAndItsAppsChosen() throws {
        let program = "/usr/lib/chat/chat"
        let mac = AppRule.bundle(id: "com.example.chat", path: "/Applications/Chat.app")
        let block = Block(name: "Social", web: ["social.example"], apps: [mac], lock: .delay(minutes: 30))
        // A fresh install: the built-in filters, all off.
        var daemon = DaemonController(state: DaemonState(configuration: Configuration(filters: DaemonController().presetsToAdd(switchedOn: false))))
        let file = Configuration(blocks: [block], filters: Filter.presets, notBrowsers: ["com.example.viewer"])
        var session = try importing(file, into: daemon)
        let summary = session.summary(state(daemon))
        #expect(summary.contains("Blocks: 1 (new: Social)."))
        #expect(summary.contains { $0.hasPrefix("DNS will be filtered on this computer: the import switches on ") })
        #expect(summary.last == "2 app entries of another system do nothing here until you choose the app; you can do that after the import.")
        #expect(session.canImport && session.rows.isEmpty)

        let start = session.start(state(daemon))
        let request = try #require(start)
        #expect(session.start(state(daemon)) == nil)
        session.importAnswered(.reply(daemon.handle(request, at: Fixture.t0)))
        #expect(daemon.state.configuration == file)
        #expect(session.result.first == "Imported mac.json." && session.result.last?.hasPrefix("DNS is now filtered on this computer") == true)
        #expect(session.rows.map(\.title) == [Describe.app(mac), "com.example.viewer"])
        #expect(session.rows[0].subtitle == "Social: a macOS app rule")

        // The block is locked; the app is added beside the macOS rule, which a lock allows.
        let chat = DesktopApp(id: "chat.desktop", name: "Chat", icon: nil, executable: program)
        let saving = session.choose(chat, for: session.rows[0].choice, state(daemon))
        let save = try #require(saving)
        session.chosenAnswered(.reply(daemon.handle(save, at: Fixture.t0)), app: chat, for: session.rows[0].choice)
        #expect(daemon.state.configuration.blocks[0].apps == [mac, .binary(path: program)])
        #expect(session.rows[0].subtitle == "Social: Chat added" && session.answer == nil)

        // The not-a-browser entry loosens every block, so the locked one refuses it: shown as the daemon words it.
        let adding = session.choose(chat, for: session.rows[1].choice, state(daemon))
        let add = try #require(adding)
        let reply = daemon.handle(add, at: Fixture.t0)
        guard case let .refused(why) = reply else { Issue.record("not refused: \(reply)"); return }
        session.chosenAnswered(.reply(reply), app: chat, for: session.rows[1].choice)
        #expect(session.answer == Notice(text: "Refused: \(why)", isError: true))
        #expect(session.rows[1].subtitle == "Not Browsers: a macOS bundle ID")

        // An app whose rule would close nothing adds none.
        let script = DesktopApp(id: "s.desktop", name: "Script", icon: nil, executable: "/usr/bin/s", closesNothing: "it is a script")
        #expect(session.choose(script, for: session.rows[0].choice, state(daemon)) == nil)
        #expect(session.answer?.text.hasPrefix("Script starts through a script") == true && !session.busy)
    }

    @Test func lockedBlocksRefuseTheImportBeforeItIsSent() throws {
        let daemon = DaemonController(state: DaemonState(configuration: Configuration(blocks: [Fixture.block("Locked", lock: .delay(minutes: 15))])))
        var session = try importing(Configuration(blocks: [Fixture.block("Other")]), into: daemon)
        #expect(session.answer?.text.hasPrefix("Refused: ") == true && session.answer?.text.contains("Locked") == true)
        #expect(!session.canImport)
        #expect(session.start(state(daemon)) == nil)
    }

    @Test func aFileThatIsNoConfigurationIsNamed() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("corn-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func problem(_ path: String) -> String? {
            var session = ImportSession()
            session.choose(path: path, Result { () throws(ConfigurationFile.Problem) in try ConfigurationFile.read(path) })
            #expect(session.check() == nil && !session.canImport)
            return session.problem
        }
        let text = folder.appendingPathComponent("notes.json")
        try Data("{\"blocks\": 3}".utf8).write(to: text)
        #expect(problem(text.path)?.hasPrefix("notes.json can't be imported: it isn't a corn-control configuration: ") == true)
        #expect(problem(folder.path)?.hasSuffix("it isn't a file") == true)
        #expect(problem(folder.path + "/none.json") == "none.json can't be imported: it can't be read")
        let large = folder.appendingPathComponent("large.json")
        #expect(FileManager.default.createFile(atPath: large.path, contents: nil))
        try FileHandle(forWritingTo: large).truncate(atOffset: UInt64(ConfigurationFile.maxSize) + 1)
        #expect(problem(large.path)?.contains("it is too large") == true)
    }
}

@Suite struct UninstallSessionTests {
    private func state(_ uninstall: UninstallStatus?, filters: [Filter] = []) -> WindowState {
        var s = WindowState()
        s.refreshed(status: .reply(.status(StatusReport(at: Fixture.t0, blocks: [], uninstall: uninstall))),
                    snapshot: .reply(.snapshot(DaemonState(configuration: Configuration(filters: filters)))), monotonic: 100)
        return s
    }

    private func screen(_ s: WindowState) -> UninstallSession.Screen {
        UninstallSession().screen(s, now: Fixture.t0, calendar: Fixture.utc)
    }

    @Test func everyStateOffersWhatTheDaemonTakes() {
        let available = screen(state(.available))
        #expect(available.offersUninstall && available.refusal == nil && !available.offersCancel && !available.done)
        #expect(!available.text.contains("cooldown"))
        #expect(screen(state(.available, filters: Filter.presets)).text.contains("30-minute cooldown"))
        #expect(screen(state(.refused("Social is active and locked"))).refusal == "Not possible now: Social is active and locked.")
        let waiting = screen(state(.waiting(until: Fixture.t0.addingTimeInterval(1800))))
        #expect(waiting.text.hasPrefix("Protection goes away at 08:30, ") && waiting.offersCancel && !waiting.offersUninstall)
        #expect(screen(state(.waiting(until: nil))).text == "Taking everything down…")
        let done = screen(state(.done(at: Fixture.t0)))
        #expect(done.done && !done.offersUninstall && !done.offersCancel)
        #expect(screen(WindowState()).text == "Asking corn-controld…")
        var gone = WindowState()
        gone.refreshed(status: .unreachable("no socket"), snapshot: nil, monotonic: 1)
        #expect(!screen(gone).offersUninstall)
    }

    @Test func oneRequestAtATimeAndTheAnswerIsShown() {
        var session = UninstallSession()
        #expect(session.send(.requestUninstall) == .requestUninstall)
        #expect(session.send(.cancelUninstall) == nil)
        session.answered(.reply(.refused("Social is active and locked")))
        #expect(session.answer == Notice(text: "Refused: Social is active and locked", isError: true) && !session.busy)
        #expect(session.notice(on: screen(state(.available))) == session.answer)
        // A taken request shows in the screen; what a cancel did is said.
        _ = session.send(.requestUninstall)
        session.answered(.reply(.done("uninstalling")))
        #expect(session.notice(on: screen(state(.waiting(until: nil)))) == nil)
        #expect(session.notice(on: screen(state(.available)))?.text == "uninstalling")
    }
}

@Suite struct AccessibilitySwitchTests {
    private let missing = "unreadable: started without --force-renderer-accessibility"
    private func browser(_ name: String, _ pid: Int32, _ reading: String? = nil) -> AgentBrowser {
        AgentBrowser(name: name, pid: pid, reading: reading ?? missing, unreadable: true)
    }

    @Test func eachBrowserIsOfferedWhatItsPackageReads() {
        let programs: [Int32: String] = [
            1: "/usr/lib/chromium/chromium", 2: "/opt/google/chrome/chrome", 3: "/opt/brave-bin/brave", 4: "/opt/microsoft/msedge/msedge",
            5: "/usr/lib/ardia/ardia", 6: "/opt/other/other", 7: "/usr/lib/chromium/chromium", 8: "/usr/lib/firefox/firefox",
        ]
        let browsers = [browser("chromium", 1), browser("chrome", 2), browser("brave", 3), browser("msedge", 4), browser("ardia", 5),
                        browser("other", 6), browser("chromium", 7), browser("firefox", 8, "unreadable: started without GNOME_ACCESSIBILITY=1")]
        let offers = AccessibilitySwitch.offers(browsers, folder: "/c", executable: { programs[$0] },
                                                read: { $0 == "/c/brave-flags.conf" ? Data("--force-renderer-accessibility\n".utf8) : nil })
        #expect(offers.map(\.name) == ["Chromium", "Google Chrome", "Brave", "Microsoft Edge", "Ardia", "other"])
        #expect(offers[0].offer == .add("/c/chromium-flags.conf") && offers[1].offer == .add("/c/chrome-flags.conf"))
        #expect(offers[2].offer == .restart("/c/brave-flags.conf") && offers[3].offer == .add("/c/microsoft-edge-stable-flags.conf"))
        guard case let .instructions(ardia) = offers[4].offer, case .instructions = offers[5].offer else {
            Issue.record("no instructions: \(offers)"); return
        }
        #expect(ardia.hasSuffix("ardia --force-renderer-accessibility"))
        // A browser that is read, or unreadable for another reason, gets no offer.
        #expect(AccessibilitySwitch.offers([browser("chromium", 1, "unreadable: not on the accessibility bus")], folder: "/c",
                                           executable: { programs[$0] }, read: { _ in nil }).isEmpty)
        #expect(AccessibilitySwitch.line([]) == nil)
        #expect(AccessibilitySwitch.line([offers[0]]) == "Chromium can't be read: it was started without --force-renderer-accessibility, "
            + "so a block with paths or exceptions closes it.")
        #expect(AccessibilitySwitch.line([offers[2]])?.hasSuffix("Restart it to use the switch you added.") == true)
    }

    @Test func theLineGoesInAndOutWithTheRestKept() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("corn-switch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let fm = FileManager.default
        let files = SwitchFiles(environment: ["HOME": home.path])
        #expect(files.folder == home.path + "/.config")
        #expect(SwitchFiles(environment: ["HOME": "/h", "XDG_CONFIG_HOME": "/x"]).folder == "/x")
        let path = files.folder + "/chromium-flags.conf"
        func text() -> String? { files.read(path).map { String(decoding: $0, as: UTF8.self) } }

        // No file and no folder yet: made. The undo leaves the file, as it would one that was there and empty.
        #expect(files.add(to: path) == nil && text() == "--force-renderer-accessibility\n")
        #expect(AccessibilitySwitch.added(folder: files.folder, read: files.read).map(\.path) == [path])
        #expect(files.add(to: path) == nil && text() == "--force-renderer-accessibility\n")
        #expect(files.remove(from: path) == nil && text() == "")
        #expect(files.add(to: path) == nil && text() == "--force-renderer-accessibility\n" && files.remove(from: path) == nil && text() == "")

        // What is there stays, a last line without its end and a comment too, and so do the permissions.
        let own = "# --force-renderer-accessibility\n--ozone-platform=wayland\n\n--enable-features=A,B"
        try Data(own.utf8).write(to: URL(fileURLWithPath: path))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        #expect(files.add(to: path) == nil && text() == own + "\n--force-renderer-accessibility\n")
        #expect(files.remove(from: path) == nil && text() == own + "\n")
        #expect((try fm.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try fm.contentsOfDirectory(atPath: files.folder) == ["chromium-flags.conf"])

        // A symlink into a folder of dotfiles stays one.
        let dotfiles = home.path + "/dotfiles"
        try fm.createDirectory(atPath: dotfiles, withIntermediateDirectories: true)
        try fm.moveItem(atPath: path, toPath: dotfiles + "/flags")
        try fm.createSymbolicLink(atPath: path, withDestinationPath: "../dotfiles/flags")
        #expect(files.add(to: path) == nil && files.remove(from: path) == nil && text() == own + "\n")
        #expect(try fm.destinationOfSymbolicLink(atPath: path) == "../dotfiles/flags")

        // The switch among others on one line is the user's: nothing to add, and nothing to take out.
        try Data("--a --force-renderer-accessibility\n".utf8).write(to: URL(fileURLWithPath: dotfiles + "/flags"))
        #expect(files.add(to: path) == nil && text() == "--a --force-renderer-accessibility\n")
        #expect(AccessibilitySwitch.added(folder: files.folder, read: files.read).isEmpty)
        #expect(files.remove(from: path) == nil && text() == "--a --force-renderer-accessibility\n")
        // A file that can't be changed says so.
        #expect(files.add(to: home.path + "/dotfiles") != nil)
    }

    private func folder() throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("corn-switch-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The name the window once wrote the new contents under, and removed afterwards whoever had made it.
    @Test(arguments: [false, true]) func undoingLeavesWhatIsBesideTheFile(isFolder: Bool) throws {
        let fm = FileManager.default
        let folder = try folder()
        defer { try? fm.removeItem(atPath: folder) }
        let path = folder + "/chromium-flags.conf"
        let beside = path + ".corn-control-new"
        let mine = isFolder ? beside + "/mine" : beside
        if isFolder { try fm.createDirectory(atPath: beside, withIntermediateDirectories: false) }
        try Data("mine".utf8).write(to: URL(fileURLWithPath: mine))
        try Data("--a\n--force-renderer-accessibility\n".utf8).write(to: URL(fileURLWithPath: path))
        #expect(SwitchFiles(environment: ["XDG_CONFIG_HOME": folder]).remove(from: path) == nil)
        #expect(fm.contents(atPath: path) == Data("--a\n".utf8))
        #expect(fm.contents(atPath: mine) == Data("mine".utf8))
        #expect(try fm.contentsOfDirectory(atPath: folder).count == 2)
    }

    /// Reading a pipe would wait for its writer, and the window with it.
    @Test(.timeLimit(.minutes(1))) func aPipeIsNotRead() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let path = folder + "/chromium-flags.conf"
        #expect(mkfifo(path, 0o600) == 0)
        try FileManager.default.createSymbolicLink(atPath: folder + "/chrome-flags.conf", withDestinationPath: "chromium-flags.conf")
        let files = SwitchFiles(environment: ["XDG_CONFIG_HOME": folder])
        for file in [path, folder + "/chrome-flags.conf"] {
            #expect(files.read(file) == nil)
            #expect(files.add(to: file)?.contains("isn't a file of switches") == true && files.remove(from: file) != nil)
        }
        #expect(AccessibilitySwitch.added(folder: folder, read: files.read).isEmpty)
    }

    @Test(arguments: [("ardia", "ardia"), ("ardia %U", "ardia"), ("/usr/bin/ardia", "/usr/bin/ardia"), ("/usr/bin/ardia %U", "/usr/bin/ardia"),
                      ("/usr/bin/ardia --profile-directory=Default %U", "/usr/bin/ardia")])
    func theCopiedCommandsPutTheSwitchIntoArdiasEntry(exec: String, program: String) throws {
        let home = try folder()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let others = "[Desktop Entry]\nName=Ardia\nTryExec=/usr/bin/ardia\n"
        let other = "[Desktop Action x]\nExec=/usr/bin/ardia-tool %U\n"
        try Data("\(others)Exec=\(exec)\n\(other)".utf8).write(to: URL(fileURLWithPath: home + "/ardia.desktop"))
        // The last line starts the browser.
        let commands = AccessibilitySwitch.entryCommands("ardia").split(separator: "\n").dropLast().joined(separator: "\n")
            .replacingOccurrences(of: "/usr/share/applications", with: home)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", commands]
        p.environment = ["HOME": home, "PATH": "/usr/bin:/bin"]
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
        let changed = try String(contentsOfFile: home + "/.local/share/applications/ardia.desktop", encoding: .utf8)
        #expect(changed == "\(others)Exec=\(program) --force-renderer-accessibility\(exec.dropFirst(program.count))\n\(other)")
    }
}
