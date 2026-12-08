import Foundation
import Testing
@testable import CornCore

/// The `/usr/local/bin/cornctl` link, on a temporary folder standing in for the filesystem root.
@Suite struct CommandLinkTests {
    let root: URL
    let app: URL
    let link: CommandLink
    let fm = FileManager.default

    init() throws {
        root = fm.temporaryDirectory.appendingPathComponent("corn-control-link-\(UUID().uuidString)", isDirectory: true)
        app = root.appendingPathComponent("Applications/CornControl.app", isDirectory: true)
        try fm.createDirectory(at: app.appendingPathComponent("Contents/Helpers"), withIntermediateDirectories: true)
        fm.createFile(atPath: app.appendingPathComponent(CommandLink.helperPath).path, contents: Data())
        link = CommandLink(root: root, app: app)
    }

    func cleanUp() { try? fm.removeItem(at: root) }

    func destination() -> String? { try? fm.destinationOfSymbolicLink(atPath: link.link.path) }

    @Test func createsTheLinkAndItsFolder() throws {
        defer { cleanUp() }
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("usr/local/bin").path))
        #expect(link.inspect() == .missing)
        #expect(try link.keep() == .created)
        #expect(destination() == app.appendingPathComponent("Contents/Helpers/cornctl").path)
        #expect(link.inspect() == .linked)
        #expect(try link.keep() == .unchanged)
    }

    @Test func repairsItsOwnWrongOrDanglingLink() throws {
        defer { cleanUp() }
        try fm.createDirectory(at: link.link.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Another copy of the app (moved, or gone since: the link dangles).
        for old in ["/Users/someone/Downloads/CornControl.app/Contents/Helpers/cornctl",
                    root.appendingPathComponent("Old/CornControl 2.app/Contents/Helpers/cornctl").path] {
            try fm.createSymbolicLink(atPath: link.link.path, withDestinationPath: old)
            #expect(link.inspect() == .stale(destination: old))
            #expect(try link.keep() == .repaired(from: old))
            #expect(destination() == link.target.path)
            try fm.removeItem(at: link.link)
        }
    }

    @Test func leavesWhatIsntItsOwnAlone() throws {
        defer { cleanUp() }
        let bin = link.link.deletingLastPathComponent()
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        // A link to a local build, and a link that only looks similar.
        for other in ["/opt/tools/cornctl", "/Users/someone/src/CornCore/.build/release/cornctl",
                      "/Users/someone/Helpers/cornctl", "/x/.app/Contents/Helpers/cornctl"] {
            try fm.createSymbolicLink(atPath: link.link.path, withDestinationPath: other)
            #expect(link.inspect() == .foreign)
            #expect(try link.keep() == .refused)
            #expect(try link.remove() == false)
            #expect(destination() == other)
            try fm.removeItem(at: link.link)
        }
        // A file, and a folder.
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

    @Test func uninstallRemovesOnlyItsOwnLink() throws {
        defer { cleanUp() }
        #expect(try link.remove() == false)
        try link.keep()
        #expect(try link.remove() == true)
        #expect(link.inspect() == .missing)
        // Its own link to another copy goes too.
        try fm.createSymbolicLink(atPath: link.link.path, withDestinationPath: "/Applications/CornControl.app/Contents/Helpers/cornctl")
        #expect(try link.remove() == true)
        #expect((try? fm.attributesOfItem(atPath: link.link.path)) == nil)
        // The folder stays.
        #expect(fm.fileExists(atPath: link.link.deletingLastPathComponent().path))
    }

    @Test func findsTheAppAroundTheDaemon() {
        let daemon = URL(fileURLWithPath: "/Applications/CornControl.app/Contents/MacOS/corn-controld")
        #expect(CommandLink.app(aroundExecutable: daemon)?.path == "/Applications/CornControl.app")
        #expect(CommandLink(app: CommandLink.app(aroundExecutable: daemon)!).target.path
            == "/Applications/CornControl.app/Contents/Helpers/cornctl")
        #expect(CommandLink(app: CommandLink.app(aroundExecutable: daemon)!).link.path == "/usr/local/bin/cornctl")
        // A daemon outside an app bundle (a dev build in a folder) has none.
        #expect(CommandLink.app(aroundExecutable: URL(fileURLWithPath: "/tmp/build/corn-controld")) == nil)
        #expect(CommandLink.app(aroundExecutable: URL(fileURLWithPath: "/x/Foo.app/Contents/Resources/corn-controld")) == nil)
    }
}
