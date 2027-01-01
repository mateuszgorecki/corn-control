import Foundation
import Testing
@testable import CornCore

/// Moving a configuration between computers: the file, what an import reports, and a round trip over both systems.
@Suite struct ConfigurationTransferTests {
    let t0 = local(2026, 12, 7, 10, 0)

    /// The two systems as the tests see them: only these paths and names are there.
    func mac(_ paths: Set<String> = []) -> LocalApps { LocalApps(system: .macOS, exists: { paths.contains($0) }) }
    func linux(_ paths: Set<String> = [], installed: Set<String> = []) -> LocalApps {
        LocalApps(system: .linux, exists: { paths.contains($0) }, isInstalled: { installed.contains($0) })
    }

    /// Every kind of rule, schedule, allowance, lock and filter.
    func everything() -> Configuration {
        let social = Block(
            name: "Social", web: ["social.example", "video.example/shorts", "*.chat.example", "*feed*"],
            exceptions: ["social.example/work"],
            apps: [.bundle(id: "com.example.chat", path: "/Applications/Chat.app"), .folder(path: "/Applications/Games"),
                   .binary(path: "/usr/local/bin/tool")],
            continuousBreak: .allowance(minutes: 15, reset: .day),
            lock: .randomText(length: 40, kind: .words, hidden: true, clearOnError: true),
            lockWindow: LockWindow(kind: .unlockableOnlyDuring, startMinute: 600, endMinute: 1440, days: [5, 6]))
        let evening = Block(
            name: "Evening", mode: .scheduled, web: ["late.example"], apps: [.binary(path: "/usr/lib/player/player")],
            segments: [Segment(day: 0, startMinute: 1080, endMinute: 1320),
                       Segment(day: 1, startMinute: 1080, endMinute: 1320, breakRule: .allowance(minutes: 5, reset: .segment)),
                       Segment(day: 6, startMinute: 1380, endMinute: 1500, breakRule: .allowance(minutes: 9, reset: .week))],
            lock: .delay(minutes: 90), lockWindow: LockWindow(kind: .lockedDuring, startMinute: 1200, endMinute: 360))
        let off = Block(name: "Off", enabled: false, web: ["off.example"],
                        lock: .randomText(length: 200, kind: .characters, hidden: false, clearOnError: false))
        let own = Filter(name: "Own", sources: [ListSource(url: "https://lists.example/a.txt", format: .domains),
                                                ListSource(url: "http://lists.example/hosts", format: .hosts)],
                         allowlist: ["ok.example"], extraDomains: ["ads.example"], lock: .delay(minutes: 30),
                         lockWindow: LockWindow(kind: .lockedDuring, startMinute: 0, endMinute: 60, days: [0]))
        return Configuration(blocks: [social, evening, off], filters: Filter.presets + [own],
                             notBrowsers: ["com.example.viewer", "/usr/lib/reader/reader"])
    }

    /// Exports what `c` holds as a file and reads it back.
    func file(_ c: DaemonController) throws -> Configuration {
        try ConfigurationFile.decode(ConfigurationFile.encode(ConfigurationFile.exported(c.redactedState)))
    }

    @Test func importingTheOwnExportChangesNothing() throws {
        var c = DaemonController(state: DaemonState(configuration: everything()))
        // A pending unlock, an unlock and used allowance are this computer's state: not in the file, and left alone.
        _ = c.handle(.unlock(block: "Evening", text: nil), at: t0)
        _ = c.handle(.unlockFilter(filter: "Own", text: nil), at: t0)
        #expect(c.state.locks.count == 2)
        let period = try #require(c.state.configuration.blocks[0].allowancePeriod(at: t0, clock: c.clock))
        c.state.usage = c.state.usage.adding([period.period: 60])
        let before = c.state
        let exported = try file(c)
        #expect(exported == before.configuration)
        #expect(c.handle(.importConfiguration(exported), at: t0) == .done("imported 3 blocks"))
        #expect(c.state == before)
        let report = ImportReport(exported, over: before.configuration, local: linux())
        #expect(report.changeLines == ["blocks: 3 (unchanged: 3)", "filters: 5 (unchanged: 5)"])
        #expect(report.switchedOn.isEmpty && report.dnsLine(done: true) == "DNS stays filtered on this computer: Adult, Protection, Own")
    }

    @Test func theFileHoldsNoStateOfThisComputer() throws {
        var c = DaemonController(state: DaemonState(configuration: everything()))
        var random = SystemRandomNumberGenerator()
        guard case let .challenge(_, text) = c.handle(.unlock(block: "Social", text: nil), at: local(2026, 12, 5, 12, 0), rng: &random)
        else { Issue.record("no challenge"); return }
        let data = try ConfigurationFile.encode(ConfigurationFile.exported(c.state))
        #expect(!String(decoding: data, as: UTF8.self).contains(text))
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["version", "blocks", "filters", "notBrowsers"])
    }

    @Test func aRoundTripOverBothSystemsKeepsEverything() throws {
        let original = everything()
        let onMac = DaemonController(state: DaemonState(configuration: original))
        // A fresh Linux install: the built-in filters, all off.
        var onLinux = DaemonController()
        onLinux.state.configuration.filters = onLinux.presetsToAdd(switchedOn: false)
        guard case .done = onLinux.handle(.importConfiguration(try file(onMac)), at: t0) else { Issue.record("refused on Linux"); return }
        #expect(onLinux.state.configuration == original)
        // The Linux app is chosen beside the macOS rule, also while the block is locked.
        var social = onLinux.state.configuration.blocks[0]
        social.apps.append(.binary(path: "/usr/lib/chat/chat"))
        #expect(onLinux.handle(.saveBlock(social), at: t0) == .done("saved Social"))

        var back = onMac
        guard case .done = back.handle(.importConfiguration(try file(onLinux)), at: t0) else { Issue.record("refused on the Mac"); return }
        var expected = original
        expected.blocks[0] = social
        #expect(back.state.configuration == expected)
    }

    @Test func rulesOfTheOtherSystemAreKeptAndNamed() {
        let config = everything()
        let report = ImportReport(config, over: Configuration(), local: linux(["/usr/local/bin/tool"]))
        #expect(report.apps.map(\.rule) == [.bundle(id: "com.example.chat", path: "/Applications/Chat.app"), .folder(path: "/Applications/Games"),
                                            .binary(path: "/usr/lib/player/player")])
        #expect(report.apps.map(\.why) == ["a macOS app rule", "a macOS app rule", "not on this computer"])
        #expect(report.notBrowsers == [.init(entry: "com.example.viewer", why: "a macOS bundle ID"),
                                       .init(entry: "/usr/lib/reader/reader", why: "not on this computer")])
        #expect(report.choiceLines.contains("  Social: Chat.app (com.example.chat): a macOS app rule"))

        // On the Mac its own rules work; the Linux ones name nothing.
        let mac = ImportReport(config, over: Configuration(), local: mac(["/Applications/Games", "/usr/local/bin/tool"]))
        #expect(mac.apps.map(\.rule) == [.binary(path: "/usr/lib/player/player")])
        #expect(mac.notBrowsers.map(\.entry) == ["/usr/lib/reader/reader"])
    }

    @Test func anEntryOrPathThatIsHereNeedsNoChoice() {
        let here = linux(["/Users/u/game"], installed: ["org.example.viewer"])
        #expect(here.note(.binary(path: "/Users/u/game")) == nil)
        #expect(here.note(.binary(path: "/Users/u/other")) == "a macOS app rule")
        #expect(here.note(.binary(path: "/home/u/Tool.app/Contents/MacOS/Tool")) == "a macOS app rule")
        #expect(here.note(.bundle(id: "com.example.x", path: "")) == "a macOS app rule")
        #expect(here.note(notBrowser: "org.example.viewer") == nil)
        #expect(here.note(notBrowser: "viewer") == nil)
        #expect(here.note(notBrowser: "org.example.Other.desktop") == nil)
        #expect(mac().note(.bundle(id: "com.example.x", path: "/Applications/X.app")) == nil)
        #expect(mac().note(notBrowser: "com.example.x") == nil)
        #expect(mac().note(notBrowser: "org.example.Other.desktop") != nil && mac().note(notBrowser: "viewer") != nil)
    }

    @Test func aFreshInstallHearsThatItsDNSIsFiltered() {
        var fresh = DaemonController()
        fresh.state.configuration.filters = fresh.presetsToAdd(switchedOn: false)
        let report = ImportReport(everything(), over: fresh.state.configuration, local: linux())
        #expect(report.switchedOn == ["Adult", "Protection", "Own"])
        #expect(report.dnsLine(done: false) ==
            "DNS will be filtered on this computer: the import switches on Adult, Protection, Own; Protection can't be switched off again, only uninstalling takes it down")
        #expect(report.dnsLine(done: true) ==
            "DNS is now filtered on this computer: the import switched on Adult, Protection, Own; Protection can't be switched off again, only uninstalling takes it down")
        // A file without filters, or with all of them off, switches nothing on.
        var blocksOnly = everything()
        blocksOnly.filters = []
        let kept = ImportReport(blocksOnly, over: fresh.state.configuration, local: linux())
        #expect(kept.keepsFilters && kept.dnsLine(done: true) == nil)
        // Without Protection no resolver runs, so a filter that is on filters nothing yet.
        var unprotected = everything()
        unprotected.filters.removeAll { $0.resolver != nil }
        #expect(ImportReport(unprotected, over: Configuration(), local: linux()).dnsLine(done: true)?.hasPrefix("DNS isn't filtered") == true)
        #expect(ImportReport(everything(), over: Configuration(filters: [.protection]), local: linux()).dnsLine(done: true)
            == "DNS stays filtered on this computer; the import switched on Adult, Own")
    }

    @Test func aCheckAnswersAsTheImportWouldAndChangesNothing() {
        let config = everything()
        var c = DaemonController(state: DaemonState(configuration: config))
        var looser = config
        looser.blocks.removeFirst()
        let before = c.state
        let check = c.handle(.checkImport(looser), at: t0)
        #expect(c.state == before)
        guard case .refused = check else { Issue.record("not refused: \(check)"); return }
        #expect(c.handle(.importConfiguration(looser), at: t0) == check)
        looser.blocks = config.blocks + [Block(name: "More")]
        #expect(c.handle(.checkImport(looser), at: t0) == .done("this can be imported; nothing was changed"))
        #expect(c.state == before)
        #expect(ImportReport(looser, over: config, local: linux()).changeLines[0] == "blocks: 4 (new: More; unchanged: 3)")
    }

    @Test func anUninstalledOrBrokenSourceIsNamed() throws {
        #expect(throws: ConfigurationFile.Problem.self) {
            try ConfigurationFile.exported(DaemonState(uninstall: .done(at: t0)))
        }
        #expect(throws: ConfigurationFile.Problem("blocks: missing")) { try ConfigurationFile.decode(Data(#"{"version": 1}"#.utf8)) }
        #expect(throws: ConfigurationFile.Problem.self) { try ConfigurationFile.decode(Data("not JSON".utf8)) }
    }

    @Test(arguments: ["https://user:word@lists.example/b.txt", "https://user@lists.example/b.txt", "https://:word@lists.example/b.txt",
                      "https://lists.example/b.txt?token=word", "https://lists.example/b.txt?a=1&API_KEY=word", "https://lists.example/b?apiKey=word",
                      "https://lists.example/b?access%5Ftoken=word", "https://lists.example/b?X-Amz-Signature=word", "https://lists.example/b?sig=word",
                      "https://lists.example/b?auth=word", "https://lists.example/b?userPassword=word", "https://lists.example/b?client-secret=word",
                      "https://lists.example/b?a=1;key=word", "https://lists.example/b#token=word", "https://lists.example/a b?token=word"])
    func aSignInIsExportedOnlyWhenAskedFor(address: String) throws {
        var c = everything()
        #expect(ConfigurationFile.filtersWithSignIn(c) == [])
        c.filters[0].sources.append(ListSource(url: address, format: .domains))
        let state = DaemonState(configuration: c)
        #expect { try ConfigurationFile.exported(state) } throws: { error in
            let text = "\(error)"
            return text.contains("a list address of \(c.filters[0].name) holds a sign-in") && text.contains("--with-sign-ins")
                && !text.contains("word@") && !text.contains("=word") && !text.contains("lists.example")
        }
        // Asked for, it is whole: nothing is stripped, and the round trip keeps the filter as strict as it was.
        let exported = try ConfigurationFile.exported(state, withSignIns: true)
        #expect(try ConfigurationFile.decode(ConfigurationFile.encode(exported)) == c)
    }

    @Test(arguments: ["https://lists.example/b.txt", "https://lists.example/npm/pkg@1.2/b.txt?version=3&format=hosts", "https://lists.example/b?token=",
                      "https://lists.example/b?author=a&keyword=b&design=c", "https://lists.example/key=1/b.txt", "https://lists.example/b?mail=a@b.example"])
    func anAddressWithoutASignInIsExported(address: String) throws {
        #expect(!ConfigurationFile.holdsSignIn(address))
    }

    // MARK: The file

    private func mode(_ path: String) throws -> Int? {
        (try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue
    }

    @Test func theFileIsPrivateAndReplacedWhole() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("corn-export-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: folder) }
        let path = folder + "/export.json"
        #expect(try NewFile.writePrivate(Data("one".utf8), to: path))
        #expect(try mode(path) == 0o600)

        // A file others may read: whoever has it open keeps the old one, the new one was never theirs.
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        let reader = try #require(FileHandle(forReadingAtPath: path))
        defer { try? reader.close() }
        #expect(try NewFile.writePrivate(Data("two".utf8), to: path))
        #expect(try reader.readToEnd() == Data("one".utf8))
        #expect(try mode(path) == 0o600 && fm.contents(atPath: path) == Data("two".utf8))

        // Through a link the file it leads to is replaced, and the link stays; one that leads nowhere is refused.
        try fm.createSymbolicLink(atPath: folder + "/link", withDestinationPath: "export.json")
        #expect(try NewFile.writePrivate(Data("three".utf8), to: folder + "/link"))
        #expect(try fm.destinationOfSymbolicLink(atPath: folder + "/link") == "export.json" && fm.contents(atPath: path) == Data("three".utf8))
        try fm.createSymbolicLink(atPath: folder + "/nowhere", withDestinationPath: "none.json")
        #expect(throws: AtomicFileError.self) { try NewFile.writePrivate(Data(), to: folder + "/nowhere") }
        // A folder, and a folder that isn't there.
        #expect(throws: AtomicFileError.self) { try NewFile.writePrivate(Data(), to: folder) }
        #expect(throws: AtomicFileError.self) { try NewFile.writePrivate(Data(), to: folder + "/none/export.json") }
        #expect(try fm.contentsOfDirectory(atPath: folder).sorted() == ["export.json", "link", "nowhere"])
    }

    @Test func whatIsNoFileIsWrittenToAndKeepsItsMode() throws {
        let before = try mode("/dev/null")
        #expect(try !NewFile.writePrivate(Data("x".utf8), to: "/dev/null"))
        #expect(try mode("/dev/null") == before)
        let pipe = FileManager.default.temporaryDirectory.appendingPathComponent("corn-pipe-\(UUID().uuidString)").path
        #expect(mkfifo(pipe, 0o640) == 0)
        defer { unlink(pipe) }
        // Both ends, so neither waits for the other.
        let fd = open(pipe, O_RDWR)
        defer { close(fd) }
        #expect(try !NewFile.writePrivate(Data("piped".utf8), to: pipe))
        var buffer = [UInt8](repeating: 0, count: 16)
        #expect(read(fd, &buffer, 16) == 5 && Array(buffer.prefix(5)) == Array("piped".utf8))
        #expect(try mode(pipe) == 0o640)
        #if os(Linux)
        #expect(throws: AtomicFileError.self, "a full disk is reported") { try NewFile.writePrivate(Data("x".utf8), to: "/dev/full") }
        #endif
    }

    @Test func aTakenTemporaryNameStays() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("corn-new-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: folder + "/taken", withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: folder) }
        try Data("someone's".utf8).write(to: URL(fileURLWithPath: folder + "/file"))
        for name in ["taken", "file"] {
            #expect(throws: AtomicFileError.self) { try NewFile.replace(folder + "/x", with: Data("new".utf8), mode: 0o600, temporary: name) }
        }
        #expect(try fm.contentsOfDirectory(atPath: folder).sorted() == ["file", "taken"])
        #expect(fm.contents(atPath: folder + "/file") == Data("someone's".utf8))
    }
}
