import CornCore
import CornWindow
import Foundation
import Testing

/// A file system in memory for `LinuxLaunchers`.
struct FakeFiles {
    var files: [String: Data] = [:]
    var links: [String: String] = [:]
    /// Files that are there but not executable.
    var plain: Set<String> = []

    static let elf = Data([0x7F, 0x45, 0x4C, 0x46, 2, 1, 1, 0])

    mutating func script(_ path: String, _ text: String) { files[path] = Data(text.utf8) }
    mutating func program(_ path: String, size: Int = 4096, naming: [String] = []) {
        var data = Self.elf
        for name in naming { data += Data([0]) + Data(name.utf8) + Data([0]) }
        files[path] = data + Data(repeating: 0, count: max(0, size - data.count))
    }

    func system() -> LinuxLaunchers.Files {
        let all = files
        let links = links
        let plain = plain
        @Sendable func resolve(_ p: String) -> String {
            var p = p
            for _ in 0 ..< 8 { if let to = links[p] { p = to } }
            return p
        }
        return LinuxLaunchers.Files(read: { p, limit in all[resolve(p)].map { $0.prefix(limit) } },
                                    isExecutable: { all[resolve($0)] != nil && !plain.contains(resolve($0)) }, resolve: resolve)
    }
}

@Suite struct LauncherTests {
    var fs: FakeFiles = {
        var fs = FakeFiles()
        // Ardia as `ardia-bin` installs it (its archive's `install.sh` with the prefix `/usr`).
        fs.script("/usr/bin/ardia", "#!/usr/bin/env sh\nexec \"/usr/lib/ardia/ardia-launch\" \"$@\"\n")
        fs.script("/usr/lib/ardia/ardia-launch", "#!/usr/bin/env bash\nset -u\nexec \"$browser\" \"$@\"\n")
        fs.script("/usr/lib/ardia/chrome", "#!/bin/sh\nexec \"$(dirname -- \"$(readlink -f -- \"$0\")\")/ardia\" \"$@\"\n")
        fs.program("/usr/lib/ardia/ardia")
        // Firefox and Zen start their program from a one-line script; Arch's Chromium from a small program.
        fs.script("/usr/bin/firefox", "#!/bin/sh\nexec /usr/lib/firefox/firefox \"$@\"\n")
        fs.program("/usr/lib/firefox/firefox")
        fs.links["/usr/lib/firefox/firefox-bin"] = "/usr/bin/firefox"
        fs.script("/usr/bin/zen-browser", "#!/bin/bash\n\nexec /opt/zen-browser-bin/zen-bin \"$@\"\n")
        fs.program("/opt/zen-browser-bin/zen-bin")
        fs.program("/usr/bin/chromium", size: 14424, naming: ["/lib64/ld-linux-x86-64.so.2", "/usr/lib/chromium/chromium",
                                                                "/usr/lib/chromiuromium/chromium", "chromium.desktop"])
        fs.program("/usr/lib/chromium/chromium", size: 300_000)
        fs.program("/usr/bin/bash")
        fs.links["/usr/bin/sh"] = "/usr/bin/bash"
        fs.program("/usr/bin/python3.13")
        fs.links["/usr/bin/python3"] = "/usr/bin/python3.13"
        fs.program("/usr/bin/sleep")
        fs.program("/opt/app/app")
        fs.program("/opt/app/helper")
        return fs
    }()

    func program(_ path: String, _ fs: FakeFiles? = nil) -> LinuxLaunchers.Program {
        LinuxLaunchers.program(of: path, files: (fs ?? self.fs).system())
    }

    /// What the chooser stores for `path`, through the real resolver: chosen as a file, and as an entry's `Exec`, with
    /// what it says about each.
    func stored(_ path: String, _ fs: FakeFiles) -> (chosen: [AppRule], entry: [AppRule], problems: [String?]) {
        let files = fs.system()
        let launched: (String) -> LinuxLaunchers.Program = { LinuxLaunchers.program(of: $0, files: files) }
        let chosen = DesktopApps.rules(chosen: path, isFolder: false, isExecutable: true, launched: launched)
        let entry = DesktopApps.app(id: "x.desktop", text: "[Desktop Entry]\nType=Application\nName=X\nExec=\(path) %U\n",
                                    locale: nil, path: ["/usr/bin"], isExecutable: files.isExecutable, resolve: files.resolve,
                                    launched: launched)
        return (chosen.rules, entry?.rules ?? [.binary(path: "not offered")], [chosen.problem, entry?.problem])
    }

    @Test func theKnownAppsScriptsLeadToTheirPrograms() {
        var fs = fs
        let rows: [(script: String, program: String)] = [
            ("/usr/bin/ardia", "/usr/lib/ardia/ardia"), ("/usr/lib/ardia/ardia-launch", "/usr/lib/ardia/ardia"),
            ("/usr/lib/ardia/chrome", "/usr/lib/ardia/ardia"), ("/usr/bin/firefox", "/usr/lib/firefox/firefox"),
            ("/usr/bin/zen-browser", "/opt/zen-browser-bin/zen-bin"),
        ]
        #expect(Set(rows.map(\.script)) == Set(LinuxLaunchers.knownScripts.keys))
        for (script, target) in rows {
            let link = "/home/u/bin/" + (script as NSString).lastPathComponent
            fs.links[link] = script
            // By the real path and by a symlink to it, through both ways a rule is built.
            for path in [script, link] {
                #expect(program(path, fs) == .program(target), "\(path)")
                let rules = stored(path, fs)
                #expect(rules.chosen == [.binary(path: target)] && rules.entry == [.binary(path: target)], "\(path): \(rules)")
                #expect(rules.problems == [nil, nil], "\(path)")
            }
        }
        // Arch's `firefox-bin` is a symlink to the script.
        #expect(program("/usr/lib/firefox/firefox-bin", fs) == .program("/usr/lib/firefox/firefox"))
        // The programs themselves, and Arch's Chromium launcher (a small program, not a script).
        for p in ["/usr/lib/ardia/ardia", "/usr/lib/firefox/firefox", "/opt/zen-browser-bin/zen-bin", "/usr/lib/chromium/chromium"] {
            #expect(program(p, fs) == .itself, "\(p)")
        }
        #expect(program("/usr/bin/chromium", fs) == .launcher("/usr/lib/chromium/chromium"))
        #expect(stored("/usr/bin/chromium", fs).entry == [.binary(path: "/usr/bin/chromium"), .binary(path: "/usr/lib/chromium/chromium")])
    }

    @Test func aKnownScriptWhoseProgramIsntWhereTheTableSaysIsUnknown() {
        var missing = fs
        missing.files["/usr/lib/firefox/firefox"] = nil
        var notExecutable = fs
        notExecutable.plain.insert("/usr/lib/firefox/firefox")
        var script = fs
        script.script("/usr/lib/firefox/firefox", "#!/bin/sh\nexec /opt/app/app\n")
        var interpreter = fs
        interpreter.files["/usr/lib/firefox/firefox"] = nil
        // An interpreter outside the shared folders, so only its name tells it.
        interpreter.links["/usr/lib/firefox/firefox"] = "/usr/lib/jvm/bin/java"
        interpreter.program("/usr/lib/jvm/bin/java")
        var shared = fs
        shared.files["/usr/lib/firefox/firefox"] = nil
        shared.links["/usr/lib/firefox/firefox"] = "/usr/bin/sleep"
        for (name, fs) in [("missing", missing), ("not executable", notExecutable), ("a script", script),
                           ("an interpreter", interpreter), ("in a shared folder", shared)] {
            guard case .unknown = program("/usr/bin/firefox", fs) else { Issue.record("\(name): \(program("/usr/bin/firefox", fs))"); continue }
            let rules = stored("/usr/bin/firefox", fs)
            #expect(rules.chosen.isEmpty && rules.entry.isEmpty, "\(name): \(rules)")
            #expect(rules.problems.allSatisfy { $0?.contains("would close nothing") == true }, "\(name)")
        }
    }

    @Test func everyOtherScriptAsksTheUser() {
        var fs = fs
        let scripts: [String: String] = [
            // A plain `exec` of a program in a folder of its own.
            "/usr/bin/plain": "#!/bin/sh\nexec /opt/app/app \"$@\"\n",
            // A variable checked with `-x` that the script also sets to the app's path, and a fallback after it.
            "/usr/bin/checked": "#!/bin/sh\nT=/opt/app/app\n[ -n \"$X\" ] && T=\"$X\"\nif [ -x \"$T\" ]; then\n  exec \"$T\" \"$@\"\nfi\nexec /opt/app/helper\n",
            // A copy of a known script elsewhere, and a user's script with a known script's name.
            "/opt/ardia/lib/ardia/ardia-launch": fs.files["/usr/lib/ardia/ardia-launch"].map { String(decoding: $0, as: UTF8.self) }!,
            "/home/u/bin/firefox": "#!/bin/sh\nexec /usr/lib/firefox/firefox \"$@\"\n",
            "/home/u/.local/bin/notes": "#!/bin/bash\nexec /home/u/apps/notes/notes-bin \"$@\"\n",
        ]
        fs.program("/opt/ardia/lib/ardia/ardia")
        fs.program("/home/u/apps/notes/notes-bin")
        for (path, text) in scripts { fs.script(path, text) }
        for path in scripts.keys.sorted() {
            #expect(program(path, fs) == .unknown(LinuxLaunchers.unknownScript), "\(path)")
            let rules = stored(path, fs)
            #expect(rules.chosen.isEmpty && rules.entry.isEmpty, "\(path) gave rules: \(rules)")
            for problem in rules.problems {
                #expect(problem?.contains("would close nothing") == true && problem?.contains("Add Running App") == true, "\(path)")
            }
        }
    }

    /// Only the first bytes of a script are read, whatever its size.
    @Test func aScriptIsReadNoFurtherThanItsFirstLine() {
        let seen = ReadLog()
        let fs = fs.system()
        let files = LinuxLaunchers.Files(read: { path, limit in seen.add(path, limit); return fs.read(path, limit) },
                                         isExecutable: fs.isExecutable, resolve: fs.resolve)
        for path in ["/usr/bin/firefox", "/usr/bin/ardia", "/usr/bin/zen-browser"] {
            _ = LinuxLaunchers.program(of: path, files: files)
        }
        var other = self.fs
        other.script("/usr/bin/other", "#!/bin/sh\nexec /opt/app/app\n")
        let otherFiles = other.system()
        _ = LinuxLaunchers.program(of: "/usr/bin/other", files: LinuxLaunchers.Files(
            read: { path, limit in seen.add(path, limit); return otherFiles.read(path, limit) },
            isExecutable: otherFiles.isExecutable, resolve: otherFiles.resolve))
        let scripts = Set(["/usr/bin/firefox", "/usr/bin/ardia", "/usr/bin/zen-browser", "/usr/bin/other"])
        #expect(seen.reads.filter { scripts.contains($0.path) }.allSatisfy { $0.limit <= 4 }, "\(seen.reads)")
        #expect(seen.reads.contains { $0.path == "/usr/bin/other" })
    }

    @Test func aSmallProgramIsALauncherOnlyForOneProgramOfItsNameInAFolderOfItsOwn() {
        var fs = fs
        fs.program("/usr/bin/big", size: LinuxLaunchers.launcherLimit + 1, naming: ["/opt/big/big"])
        fs.program("/opt/big/big")
        fs.program("/usr/bin/tool", naming: ["/usr/lib/tool"])
        fs.files["/usr/lib/tool"] = FakeFiles.elf
        fs.program("/usr/bin/two", naming: ["/opt/a/two", "/opt/b/two"])
        fs.program("/opt/a/two")
        fs.program("/opt/b/two")
        fs.program("/usr/bin/runs", naming: ["/opt/runs/runs"])
        fs.script("/opt/runs/runs", "#!/bin/sh\nexec /opt/runs/real\n")
        for p in ["/usr/bin/big", "/usr/bin/tool", "/usr/bin/two", "/usr/bin/runs"] {
            #expect(program(p, fs) == .itself, "\(p)")
        }
    }

    @Test func interpretersAreToldByTheirNameWithoutAVersion() {
        for p in ["/usr/bin/python3", "/usr/bin/python3.13", "/usr/bin/bash", "/bin/sh", "/usr/bin/node", "/usr/lib/jvm/bin/java",
                  "/usr/bin/electron33", "/usr/bin/lua5.4", "/usr/bin/env"] {
            #expect(LinuxLaunchers.isInterpreter(p), "\(p)")
        }
        for p in ["/usr/lib/firefox/firefox", "/usr/bin/shotwell", "/usr/bin/nodejs-tool", "/usr/lib/ardia/ardia", "/usr/bin/x264"] {
            #expect(!LinuxLaunchers.isInterpreter(p), "\(p)")
        }
    }

    @Test func aRuleForAScriptOrAnInterpreterIsShownAsClosingNothing() {
        let script: (String) -> Bool = { $0 == "/usr/bin/ardia" }
        #expect(LinuxAppRules.notEnforced(.binary(path: "/usr/bin/ardia"), resolve: { $0 }, isScript: script)?.contains("script") == true)
        #expect(LinuxAppRules.notEnforced(.binary(path: "/usr/bin/python3"), resolve: { $0 }, isScript: script)?.contains("interpreter") == true)
        #expect(LinuxAppRules.notEnforced(.binary(path: "/usr/lib/ardia/ardia"), resolve: { $0 }, isScript: script) == nil)
        // A real script on disk, read by default.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("launch").path
        FileManager.default.createFile(atPath: file, contents: Data("#!/bin/sh\nexec /opt/x/x\n".utf8))
        #expect(LinuxAppRules.notEnforced(.binary(path: file)) != nil)
        #expect(LinuxAppRules.notEnforced(.binary(path: folder.path + "/missing")) == nil)
    }

    @Test func theBackstopDropsInterpreterRulesWithoutReadingScripts() {
        let config = Configuration(blocks: [Block(name: "Apps", apps: [.binary(path: "/usr/bin/python3"), .binary(path: "/usr/lib/ardia/ardia"),
                                                                       .binary(path: "/usr/bin/ardia")])])
        let policy = EffectivePolicy(configuration: config, at: Date(), usage: [:], allowancesSuspended: true, clock: WeekClock())
        let apps = LinuxAppRules.enforced(policy, resolve: { $0 }).active.flatMap(\.block.apps)
        #expect(apps == [.binary(path: "/usr/lib/ardia/ardia"), .binary(path: "/usr/bin/ardia")])
    }
}

/// The reads a `LinuxLaunchers.Files` was asked for.
final class ReadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [(path: String, limit: Int)] = []
    var reads: [(path: String, limit: Int)] { lock.withLock { all } }
    func add(_ path: String, _ limit: Int) { lock.withLock { all.append((path, limit)) } }
}
