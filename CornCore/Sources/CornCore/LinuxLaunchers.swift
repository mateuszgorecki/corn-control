#if os(Linux)
import Foundation

/// The program a `.desktop` entry really starts, when its `Exec` names a launcher: a script that `exec`s the app
/// (`/usr/bin/firefox`, Ardia's `/usr/bin/ardia`) or a small program that does (Arch's `/usr/bin/chromium`). App rules
/// match the running executable (`/proc/PID/exe`), which is never the script (it is the interpreter) nor the launcher
/// (it `exec`s), so a rule must name the program behind them.
///
/// Scripts are never read past their `#!`: the program of a script is told only for the few apps of `knownScripts`,
/// by the script's real path, and only while that program is where the table says. Every other script is unknown, and
/// the chooser asks the user to pick the running app or its executable.
public enum LinuxLaunchers {
    /// What a launcher leads to.
    public enum Program: Hashable, Sendable {
        /// An ordinary program: a rule names it.
        case itself
        /// A known app's script (`knownScripts`) that starts this program (its real path).
        case program(String)
        /// A small program that names this one, of the same name, in an app's own folder (Arch's Chromium launcher):
        /// a rule names both, since a program can't be read with certainty.
        case launcher(String)
        /// A script whose program isn't known, and why: a rule for it would close nothing.
        case unknown(String)
    }

    /// The file system as `LinuxLaunchers` needs it (tests give their own).
    public struct Files: Sendable {
        /// The file's first `limit` bytes, `nil` when it can't be read.
        public var read: @Sendable (_ path: String, _ limit: Int) -> Data?
        /// It is an executable regular file.
        public var isExecutable: @Sendable (String) -> Bool
        /// The path with every symlink resolved.
        public var resolve: @Sendable (String) -> String

        public init(read: @escaping @Sendable (String, Int) -> Data?, isExecutable: @escaping @Sendable (String) -> Bool,
                    resolve: @escaping @Sendable (String) -> String) {
            self.read = read
            self.isExecutable = isExecutable
            self.resolve = resolve
        }

        /// This system's files.
        public static let system = Files(read: { file, limit in
                guard let handle = FileHandle(forReadingAtPath: file) else { return nil }
                defer { try? handle.close() }
                return try? handle.read(upToCount: limit)
            }, isExecutable: { file in
                var dir: ObjCBool = false
                return FileManager.default.fileExists(atPath: file, isDirectory: &dir) && !dir.boolValue
                    && FileManager.default.isExecutableFile(atPath: file)
            }, resolve: { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
    }

    /// The largest program read as a possible launcher; Arch's Chromium launcher has 15 KB.
    public static let launcherLimit = 64 * 1024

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
    public static func isScript(_ path: String, files: Files = .system) -> Bool {
        files.read(path, 2).map { $0.elementsEqual("#!".utf8) } ?? false
    }

    /// The scripts whose program is known, by the script's real path: the apps whose `.desktop` entry starts them
    /// through a script, as their Arch packages install them.
    public static let knownScripts: [String: String] = [
        // Ardia (`ardia-bin`): `/usr/bin/ardia` runs `ardia-launch`; `chrome` is the archive's other name for it.
        "/usr/bin/ardia": "/usr/lib/ardia/ardia",
        "/usr/lib/ardia/ardia-launch": "/usr/lib/ardia/ardia",
        "/usr/lib/ardia/chrome": "/usr/lib/ardia/ardia",
        // Firefox (`firefox`; `/usr/lib/firefox/firefox-bin` is a symlink to the script).
        "/usr/bin/firefox": "/usr/lib/firefox/firefox",
        // Zen (`zen-browser-bin`).
        "/usr/bin/zen-browser": "/opt/zen-browser-bin/zen-bin",
    ]

    /// Why a script's program isn't told.
    public static let unknownScript = "corn-control knows the program behind the scripts of only a few apps"

    /// What `invoked` (the program as an entry names it, found) leads to.
    public static func program(of invoked: String, files: Files) -> Program {
        let real = files.resolve(invoked)
        guard let head = files.read(real, 4) else { return .itself }
        if head.starts(with: "#!".utf8) { return known(script: real, files: files) }
        guard head.elementsEqual([0x7F, 0x45, 0x4C, 0x46]), let target = launcherTarget(of: real, files: files) else { return .itself }
        return .launcher(target)
    }

    /// The program of the script at `real` from `knownScripts`, when that program is an executable regular file, no
    /// script and no interpreter, outside the folders the whole system shares; unknown otherwise, so an app that moved
    /// leads to a question, never to a rule for something else.
    static func known(script real: String, files: Files) -> Program {
        guard let listed = knownScripts[real] else { return .unknown(unknownScript) }
        let target = files.resolve(listed)
        guard files.isExecutable(target), !isInterpreter(target),
              !LinuxAppRules.sharedFolders.contains((target as NSString).deletingLastPathComponent.lowercased()),
              files.read(target, 2).map({ !$0.elementsEqual("#!".utf8) }) ?? false
        else { return .unknown("the program its script starts isn't where corn-control expects it") }
        return .program(target)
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

}
#endif
