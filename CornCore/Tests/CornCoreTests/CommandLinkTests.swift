import Foundation
import Testing
@testable import CornCore

/// The `/usr/local/bin/cornctl` link, on a temporary folder standing in for the filesystem root, with the
/// daemon's record in a temporary store.
@Suite struct CommandLinkTests {
    let root: URL
    let app: URL
    let record: URL
    let link: CommandLink
    let fm = FileManager.default

    init() throws {
        root = fm.temporaryDirectory.appendingPathComponent("corn-control-link-\(UUID().uuidString)", isDirectory: true)
        app = root.appendingPathComponent("Applications/CornControl.app", isDirectory: true)
        try fm.createDirectory(at: app.appendingPathComponent("Contents/Helpers"), withIntermediateDirectories: true)
        fm.createFile(atPath: app.appendingPathComponent(CommandLink.helperPath).path, contents: Data())
        let store = root.appendingPathComponent("store", isDirectory: true)
        try fm.createDirectory(at: store, withIntermediateDirectories: true)
        record = store.appendingPathComponent(CommandLink.recordName)
        link = CommandLink(root: root, app: app, record: record)
    }

    func cleanUp() { try? fm.removeItem(at: root) }

    func destination() -> String? { try? fm.destinationOfSymbolicLink(atPath: link.link.path) }

    func makeBin() throws { try fm.createDirectory(at: link.link.deletingLastPathComponent(), withIntermediateDirectories: true) }

    /// The same daemon after the app was moved to `place`: the record still names the old place.
    func moved(to place: String) throws -> CommandLink {
        let other = root.appendingPathComponent(place, isDirectory: true)
        try fm.createDirectory(at: other.appendingPathComponent("Contents/Helpers"), withIntermediateDirectories: true)
        return CommandLink(root: root, app: other, record: record)
    }

    @Test func createsTheLinkItsFolderAndTheRecord() throws {
        defer { cleanUp() }
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("usr/local/bin").path))
        #expect(link.inspect() == .missing)
        #expect(try link.keep() == .created)
        #expect(destination() == app.appendingPathComponent("Contents/Helpers/cornctl").path)
        #expect(link.recorded == link.target.path)
        #expect(link.inspect() == .linked)
        #expect(try link.keep() == .unchanged)
    }

    @Test func repairsTheLinkItMadeOnceTheAppMoved() throws {
        defer { cleanUp() }
        try link.keep()
        let later = try moved(to: "Other Folder/CornControl.app")
        // The old place is gone: the link dangles, and the record says the daemon made it.
        try fm.removeItem(at: app)
        #expect(later.inspect() == .stale(destination: link.target.path))
        #expect(try later.keep() == .repaired(from: link.target.path))
        #expect(destination() == later.target.path)
        #expect(later.recorded == later.target.path)
        #expect(try later.keep() == .unchanged)
    }

    @Test func leavesALinkToAnotherAppsCornctlAlone() throws {
        defer { cleanUp() }
        try makeBin()
        // Same bundle layout, but nothing says the daemon made it: without a record, and with a record naming
        // another place.
        let other = "/Applications/Other.app/Contents/Helpers/cornctl"
        try fm.createSymbolicLink(atPath: link.link.path, withDestinationPath: other)
        for reader in [link, CommandLink(root: root, app: app)] {
            #expect(reader.inspect() == .foreign)
            #expect(try reader.keep() == .refused)
            #expect(try reader.remove() == false)
            #expect(destination() == other)
        }
        try Data("/Applications/Elsewhere.app/Contents/Helpers/cornctl\n".utf8).write(to: record)
        #expect(link.inspect() == .foreign)
        #expect(try link.keep() == .refused)
        #expect(try link.remove() == false)
        #expect(destination() == other)
    }

    @Test func leavesFilesFoldersAndOtherLinksAlone() throws {
        defer { cleanUp() }
        try makeBin()
        for other in ["/opt/tools/cornctl", "/Users/someone/src/CornCore/.build/release/cornctl"] {
            try fm.createSymbolicLink(atPath: link.link.path, withDestinationPath: other)
            #expect(link.inspect() == .foreign)
            #expect(try link.keep() == .refused)
            #expect(try link.remove() == false)
            #expect(destination() == other)
            try fm.removeItem(at: link.link)
        }
        fm.createFile(atPath: link.link.path, contents: Data("#!/bin/sh\n".utf8))
        #expect(try link.keep() == .refused)
        #expect(try link.remove() == false)
        #expect(fm.contents(atPath: link.link.path) == Data("#!/bin/sh\n".utf8))
        try fm.removeItem(at: link.link)
        try fm.createDirectory(at: link.link, withIntermediateDirectories: false)
        #expect(try link.keep() == .refused)
        #expect(try link.remove() == false)
        var isDirectory: ObjCBool = false
        #expect(fm.fileExists(atPath: link.link.path, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    @Test func uninstallRemovesOnlyItsOwnLinkAndTheRecord() throws {
        defer { cleanUp() }
        #expect(try link.remove() == false)
        try link.keep()
        #expect(try link.remove() == true)
        #expect(link.inspect() == .missing)
        #expect(!fm.fileExists(atPath: record.path))
        // The link it made at an earlier place of the app goes too.
        try link.keep()
        let later = try moved(to: "Other Folder/CornControl.app")
        #expect(try later.remove() == true)
        #expect(link.inspect() == .missing)
        // The folder stays.
        #expect(fm.fileExists(atPath: link.link.deletingLastPathComponent().path))
    }

    /// Swaps `replacement` in at the link's path right before the removal's last check.
    func swapping(_ base: CommandLink, _ replacement: @escaping @Sendable (URL) -> Void) -> CommandLink {
        var swapped = base
        let path = base.link
        swapped.willRemove = {
            try? FileManager.default.removeItem(at: path)
            replacement(path)
        }
        return swapped
    }

    @Test func aRemovalLeavesWhatWasSwappedInAlone() throws {
        defer { cleanUp() }
        let folder: @Sendable (URL) -> Void = { url in
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            FileManager.default.createFile(atPath: url.appendingPathComponent("keep").path, contents: Data())
        }
        let foreignLink: @Sendable (URL) -> Void = { url in
            try? FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: "/opt/tools/cornctl")
        }
        for replacement in [folder, foreignLink] {
            // Uninstall: our link is replaced right before the unlink.
            try link.keep()
            #expect(try swapping(link, replacement).remove() == false)
            #expect(link.inspect() == .foreign)
            // Repair: the stale link is replaced right before the unlink.
            try fm.removeItem(at: link.link)
            try link.keep()
            let later = try moved(to: "Other Folder/CornControl.app")
            #expect(try swapping(later, replacement).keep() == .refused)
            #expect(later.inspect() == .foreign)
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: link.link.path, isDirectory: &isDirectory), isDirectory.boolValue {
                #expect(fm.fileExists(atPath: link.link.appendingPathComponent("keep").path))
                try fm.removeItem(at: link.link)
            } else {
                #expect(destination() == "/opt/tools/cornctl")
                try fm.removeItem(at: link.link)
            }
        }
    }

    @Test func findsTheAppAroundTheDaemon() {
        let daemon = URL(fileURLWithPath: "/Applications/CornControl.app/Contents/MacOS/corn-controld")
        #expect(CommandLink.app(aroundExecutable: daemon)?.path == "/Applications/CornControl.app")
        #expect(CommandLink(app: CommandLink.app(aroundExecutable: daemon)!).target.path
            == "/Applications/CornControl.app/Contents/Helpers/cornctl")
        #expect(CommandLink(app: CommandLink.app(aroundExecutable: daemon)!).link.path == "/usr/local/bin/cornctl")
        #expect(CommandLink.app(aroundExecutable: URL(fileURLWithPath: "/tmp/build/corn-controld")) == nil)
        #expect(CommandLink.app(aroundExecutable: URL(fileURLWithPath: "/x/Foo.app/Contents/Resources/corn-controld")) == nil)
    }

    /// The status as the app receives it: the daemon's `inspect()`, encoded and decoded over XPC.
    func reported(by daemon: CommandLink) throws -> CommandLink.State? {
        let report = StatusReport(at: Date(timeIntervalSince1970: 0), blocks: [], commandLink: daemon.inspect())
        return try JSONDecoder().decode(StatusReport.self, from: JSONEncoder().encode(report)).commandLink
    }

    @Test func theStatusCarriesWhatOnlyTheDaemonCanTell() throws {
        defer { cleanUp() }
        #expect(try reported(by: link) == .missing)
        #expect(CommandLink.State.line(reported: try reported(by: link)) == CommandLink.State.missing.summary)
        // The next status after the daemon links it says so; no app activation needed.
        try link.keep()
        #expect(try reported(by: link) == .linked)
        #expect(CommandLink.State.line(reported: .linked) == "cornctl is available in Terminal")
        // The app was moved: only the record (root's store) shows the old link is the daemon's own.
        let later = try moved(to: "Other Folder/CornControl.app")
        let old = link.target.path
        #expect(CommandLink(root: root, target: later.target).inspect() == .foreign)
        #expect(try reported(by: later) == .stale(destination: old))
        #expect(CommandLink.State.line(reported: try reported(by: later)).contains("the daemon fixes it"))
        try later.keep()
        #expect(try reported(by: later) == .linked)
        // A link the daemon didn't make stays foreign in the status too.
        try fm.removeItem(at: link.link)
        try fm.createSymbolicLink(atPath: link.link.path, withDestinationPath: "/opt/tools/cornctl")
        #expect(try reported(by: later) == .foreign)
    }

    @Test func aStatusWithoutTheLinkReadsAsUnknown() throws {
        let older = #"{"at": 0, "blocks": [], "usageReportsMissing": false, "filters": []}"#
        let report = try JSONDecoder().decode(StatusReport.self, from: Data(older.utf8))
        #expect(report.commandLink == nil)
        #expect(CommandLink.State.line(reported: nil) == "cornctl in Terminal: unknown until the daemon reports it")
        #expect(CommandLink.State.line(reported: nil) != CommandLink.State.missing.summary)
    }
}
