#if os(Linux)
import Foundation

/// The program a `.desktop` entry really starts, when its `Exec` names a launcher: a script that `exec`s the app
/// (`/usr/bin/firefox`, Ardia's `/usr/bin/ardia` → `ardia-launch` → `ardia`) or a small program that does
/// (Arch's `/usr/bin/chromium`). App rules match the running executable (`/proc/PID/exe`), which is never the script
/// (it is the interpreter) nor the launcher (it `exec`s), so a rule must name the program behind them.
///
/// Launchers are read, never run, and a script's program is told only in a few shapes (`isMainPath`); every other
/// script is unknown, and the chooser asks the user. The last `exec` names the program by a literal path, a name in
/// `PATH`, or a variable assigned once from literals and the script's own folder (`$(dirname "$0")` and the like),
/// and stands at the top level or in a plain `if`'s `then`. Every other `exec` names the same program (or is passed
/// over: an uninstalled program, or one checked with `-x`, in a plain `if`'s `then`), and every other command is a
/// builtin, one of the script's functions, or a program that only reads or prints. Anything the reading doesn't
/// parse (a here-document, `eval`, …) makes the script unknown. A program that is an interpreter (`exec python3
/// app.py`) or lies in a shared program folder (`programFolders`) is never told: a rule for it would close nothing, or
/// other programs.
public enum LinuxLaunchers {
    /// What a launcher leads to.
    public enum Program: Hashable, Sendable {
        /// An ordinary program: a rule names it.
        case itself
        /// A script that `exec`s this program (its real path).
        case program(String)
        /// A small program that names this one, of the same name, in an app's own folder (Arch's Chromium launcher):
        /// a rule names both, since a program can't be read with certainty.
        case launcher(String)
        /// A script whose program can't be told, and why: a rule for it would close nothing.
        case unknown(String)
    }

    /// The file system as the launcher reading needs it (tests give their own).
    public struct Files: Sendable {
        /// The file's first `limit` bytes, `nil` when it can't be read.
        public var read: @Sendable (_ path: String, _ limit: Int) -> Data?
        /// It is an executable regular file.
        public var isExecutable: @Sendable (String) -> Bool
        /// The path with every symlink resolved.
        public var resolve: @Sendable (String) -> String
        /// `PATH`, for programs named without a folder.
        public var path: [String]

        public init(read: @escaping @Sendable (String, Int) -> Data?, isExecutable: @escaping @Sendable (String) -> Bool,
                    resolve: @escaping @Sendable (String) -> String, path: [String]) {
            self.read = read
            self.isExecutable = isExecutable
            self.resolve = resolve
            self.path = path
        }

        /// This system's files.
        public static func system(path: [String]) -> Files {
            Files(read: { file, limit in
                guard let handle = FileHandle(forReadingAtPath: file) else { return nil }
                defer { try? handle.close() }
                return try? handle.read(upToCount: limit)
            }, isExecutable: { file in
                var dir: ObjCBool = false
                return FileManager.default.fileExists(atPath: file, isDirectory: &dir) && !dir.boolValue
                    && FileManager.default.isExecutableFile(atPath: file)
            }, resolve: { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }, path: path)
        }
    }

    /// The most of a script that is read; a longer one is not told.
    public static let scriptLimit = 256 * 1024
    /// The largest program read as a possible launcher; Arch's Chromium launcher has 15 KB.
    public static let launcherLimit = 64 * 1024
    /// How many scripts deep a chain is followed.
    static let depthLimit = 4

    /// Interpreters and shells, by file name without a version (`python3.13`, `electron33`): a rule naming one would
    /// close every program that runs on it.
    public static let interpreters: Set<String> = [
        "sh", "bash", "dash", "zsh", "ksh", "mksh", "fish", "csh", "tcsh", "busybox", "env",
        "python", "pypy", "perl", "ruby", "node", "nodejs", "deno", "bun", "java", "lua", "luajit", "php", "tclsh",
        "wish", "electron", "gjs", "cjs", "mono", "dotnet", "wine", "wine64", "qemu-system-x86_64",
    ]

    /// Why a program that runs on an interpreter can't be told.
    public static let onAnInterpreter = "its program runs on an interpreter, which a rule can't name without closing every program on it"

    /// Whether the program at `path` is an interpreter or shell (`interpreters`), by its file name.
    public static func isInterpreter(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        if interpreters.contains(name) { return true }
        var stem = Substring(name)
        while let last = stem.last, last.isNumber || last == "." || last == "-" { stem = stem.dropLast() }
        return !stem.isEmpty && interpreters.contains(String(stem))
    }

    /// Whether the file at `path` is a script (starts with `#!`).
    public static func isScript(_ path: String, files: Files = .system(path: [])) -> Bool {
        files.read(path, 2).map { $0.elementsEqual("#!".utf8) } ?? false
    }

    /// What `invoked` (the program as an entry names it, found) leads to; `real` is its path with symlinks resolved.
    public static func program(of invoked: String, files: Files) -> Program {
        program(of: invoked, real: files.resolve(invoked), files: files, depth: 0)
    }

    static func program(of invoked: String, real: String, files: Files, depth: Int) -> Program {
        guard let head = files.read(real, 4) else { return .itself }
        if head.starts(with: "#!".utf8) {
            guard depth < depthLimit else { return .unknown("it starts other scripts too many levels deep") }
            return script(invoked: invoked, real: real, files: files, depth: depth)
        }
        guard depth == 0, head.elementsEqual([0x7F, 0x45, 0x4C, 0x46]), let target = launcherTarget(of: real, files: files)
        else { return .itself }
        return .launcher(target)
    }

    /// The program a small program names with its own name in another folder, when exactly one such executable
    /// exists in a folder of its own (not one the whole system shares) and is no script.
    static func launcherTarget(of real: String, files: Files) -> String? {
        guard let data = files.read(real, launcherLimit + 1), data.count <= launcherLimit else { return nil }
        let name = (real as NSString).lastPathComponent
        var found: Set<String> = []
        for chunk in data.split(separator: 0) where chunk.count > name.count + 2 && chunk.first == UInt8(ascii: "/") {
            guard let text = String(bytes: chunk, encoding: .utf8), (text as NSString).lastPathComponent == name,
                  text != real, files.isExecutable(text) else { continue }
            let target = files.resolve(text)
            let folder = (target as NSString).deletingLastPathComponent
            guard target != real, !LinuxAppRules.sharedFolders.contains(folder.lowercased()), !isInterpreter(target),
                  files.read(target, 2).map({ !$0.elementsEqual("#!".utf8) }) ?? false else { continue }
            found.insert(target)
        }
        return found.count == 1 ? found.first : nil
    }

    /// The shells whose scripts are read.
    static let shells: Set<String> = ["sh", "bash", "dash", "zsh", "ksh", "mksh", "busybox"]

    /// The folders of programs the whole system shares, by real path: a program read from a script is never one of
    /// them, so a mistake in the reading can't give a rule for `sleep` or `flatpak`.
    public static let programFolders: Set<String> = ["/bin", "/sbin", "/usr/bin", "/usr/sbin", "/usr/local/bin", "/usr/local/sbin"]

    /// The program a script's `#!` line names, by file name (`#!/usr/bin/env bash` names `bash`).
    public static func shell(of text: String) -> String? {
        guard text.hasPrefix("#!"), let line = text.dropFirst(2).split(separator: "\n", omittingEmptySubsequences: false).first
        else { return nil }
        var words = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map { ($0 as NSString).lastPathComponent }[...]
        if words.first == "env" {
            words = words.dropFirst()
            while let w = words.first, w.hasPrefix("-") || w.contains("=") { words = words.dropFirst() }
        }
        return words.first
    }

    /// The shapes in which a script's last `exec` names its program: alone at the top level
    /// (`exec /usr/lib/app/app "$@"`), or directly in the `then` branch of a plain top-level `if … then … fi` when the
    /// script otherwise ends in a failing `exit` (Ardia's launcher: `if userns_ready || setuid_ready; then exec
    /// "$browser" "$@"; fi` … `exit 1`).
    static func isMainPath(_ command: ShellText.Command, in commands: [ShellText.Command]) -> Bool {
        if command.frames.isEmpty { return true }
        guard command.frames.count == 1, case .then(plain: true, _) = command.frames[0],
              let end = commands.last(where: { $0.frames.isEmpty })?.words, end.count == 2, end[0] == [.text("exit")],
              end[1].count == 1, case let .text(status) = end[1][0], let code = Int(status), code != 0 else { return false }
        return true
    }

    /// A script's program, told only in the shapes `isMainPath` accepts; anything else is "can't be told".
    static func script(invoked: String, real: String, files: Files, depth: Int) -> Program {
        guard let data = files.read(real, scriptLimit + 1), data.count <= scriptLimit,
              let text = String(data: data, encoding: .utf8) else { return .unknown("its script can't be read") }
        guard let shell = shell(of: text), shells.contains(shell) else {
            return .unknown("it is a script for another language, which isn't read")
        }
        let script = ShellText.Script(text)
        if let why = script.unsupported { return .unknown(why) }
        let commands = script.commands
        let invokedFolder = (invoked as NSString).deletingLastPathComponent
        let realFolder = (real as NSString).deletingLastPathComponent
        // Variables assigned exactly once, from what can be worked out; any other assignment makes a name unknown.
        var counts: [String: Int] = [:]
        var assigned: [String: [ShellText.Part]] = [:]
        for command in commands {
            for (name, value) in command.assignments {
                counts[name, default: 0] += 1
                assigned[name] = value
            }
            for name in command.otherwiseSet { counts[name, default: 0] += 2 }
        }
        var known: [String: String] = [:]
        func value(_ parts: [ShellText.Part], seen: Set<String> = []) -> String? {
            var out = ""
            for part in parts {
                switch part {
                case let .text(t): out += t
                case let .variable(name):
                    if let v = known[name] { out += v; continue }
                    guard counts[name] == 1, !seen.contains(name), let def = assigned[name],
                          let v = value(def, seen: seen.union([name])) else { return nil }
                    known[name] = v
                    out += v
                case let .command(c):
                    guard let folder = ShellText.scriptFolder(c) else { return nil }
                    out += folder == .resolved ? realFolder : invokedFolder
                case .other, .arguments: return nil
                }
            }
            return out
        }
        // Every command but an `exec` starts nothing that could be the app: a builtin, one of the script's functions,
        // or a program of the shared program folders that only reads or prints.
        for command in commands where command.programWords == nil {
            guard let first = command.named.first else { continue }
            guard first.count == 1, case let .text(name) = first[0] else { return .unknown("it runs a program it names by a variable") }
            if ShellText.Command.builtins.contains(name) || script.functions.contains(name) { continue }
            var found: String?
            if ShellText.Command.quietPrograms.contains((name as NSString).lastPathComponent) {
                if name.hasPrefix("/") {
                    found = files.isExecutable(name) ? name : nil
                } else if !name.contains("/"), counts["PATH"] == nil {
                    found = files.path.map { $0 + "/" + name }.first(where: files.isExecutable)
                }
            }
            guard let found, programFolders.contains((files.resolve(found) as NSString).deletingLastPathComponent) else {
                return .unknown("it runs \(name), which could start the app")
            }
        }
        let execs = commands.indices.filter { commands[$0].programWords != nil }
        guard let last = execs.last else { return .unknown("it starts no program with exec") }
        guard isMainPath(commands[last], in: commands) else {
            return .unknown("its last exec isn't in a place where it surely runs")
        }
        var programs: Set<String> = []
        for index in execs {
            let command = commands[index]
            if command.frames.contains(.function) || command.frames.contains(.substitution) {
                return .unknown("it starts a program from a function or a command substitution")
            }
            // Passed over, below, only directly in a plain top-level `if`'s `then`, as Ardia has them; never the last.
            var passable: Set<String>?
            if index != last, command.frames.count == 1, case let .then(plain: true, checked) = command.frames[0] { passable = checked }
            guard let words = command.programWords, let first = words.first else { continue }
            var rest = words.dropFirst()
            var targetWords = first
            // `exec env [-i] [NAME=value…] program`; another switch of `env`'s might take a value: not read.
            if let w = value(targetWords), w == "env" || w.hasSuffix("/env") {
                while let next = rest.first, let v = value(next), v.hasPrefix("-") || v.contains("=") {
                    guard v.contains("=") || ["-i", "-", "--", "--ignore-environment"].contains(v) else {
                        return .unknown("it starts its program through env in a way that isn't read")
                    }
                    rest = rest.dropFirst()
                }
                guard let next = rest.first else { return .unknown("its program can't be worked out without running it") }
                targetWords = next
                rest = rest.dropFirst()
            }
            guard let written = value(targetWords), !written.isEmpty else {
                // A program the script runs only once it has checked it is executable (`[ -x "$tool" ]`) is an
                // optional one (Ardia's command-line tool): it can only add a program a rule misses, never name another.
                if targetWords.count == 1, case let .variable(name) = targetWords[0], passable?.contains(name) == true { continue }
                return .unknown("its program can't be worked out without running it")
            }
            guard !written.contains(where: { $0.isWhitespace || "*?[".contains($0) }) else {
                return .unknown("its program can't be worked out without running it")
            }
            let literal = targetWords.allSatisfy { if case .text = $0 { true } else { false } }
            let found: String?
            if written.hasPrefix("/") {
                let clean = (written as NSString).standardizingPath
                found = files.isExecutable(clean) ? clean : nil
            } else if !written.contains("/") {
                // A script that sets its own `PATH` finds programs elsewhere than this system's `PATH` says.
                guard counts["PATH"] == nil else { return .unknown("it sets its own PATH") }
                found = files.path.map { $0 + "/" + written }.first(where: files.isExecutable)
            } else {
                return .unknown("it starts its program by a relative path")
            }
            guard let found else {
                // A program named in the script's own words that isn't installed can't run here.
                if literal, passable != nil { continue }
                return .unknown("its program can't be worked out without running it")
            }
            let target = files.resolve(found)
            // Anything but switches and the script's own arguments after the program is a file it runs.
            let runsAFile = rest.contains { word in
                if word == [.arguments] { return false }
                if case let .text(t)? = word.first, t.hasPrefix("-") { return false }
                return true
            }
            if isInterpreter(target) || runsAFile { return .unknown(onAnInterpreter) }
            switch program(of: found, real: target, files: files, depth: depth + 1) {
            case .itself, .launcher: programs.insert(target)
            case let .program(p): programs.insert(p)
            case let .unknown(why): return .unknown(why)
            }
        }
        if programs.count > 1 { return .unknown("it can start more than one program") }
        guard let only = programs.first else { return .unknown("its program can't be told without running it") }
        if programFolders.contains((only as NSString).deletingLastPathComponent) || isInterpreter(only) {
            return .unknown("its program is one the whole system shares, which a rule from a script never names")
        }
        return .program(only)
    }
}
#endif
