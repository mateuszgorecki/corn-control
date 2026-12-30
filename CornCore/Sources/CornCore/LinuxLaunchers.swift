#if os(Linux)
import Foundation

/// The program a `.desktop` entry really starts, when its `Exec` names a launcher: a script that `exec`s the app
/// (`/usr/bin/firefox`, Ardia's `/usr/bin/ardia` → `ardia-launch` → `ardia`) or a small program that does
/// (Arch's `/usr/bin/chromium`). App rules match the running executable (`/proc/PID/exe`), which is never the script
/// (it is the interpreter) nor the launcher (it `exec`s), so a rule must name the program behind them.
///
/// Launchers are read, never run. A script's program is told only from its `exec` commands whose program is a
/// literal path, or a variable assigned once from literals and the script's own folder (`$(dirname "$0")` and the
/// like); `exec`s whose program can't be worked out are passed over, as they only add programs a rule would miss.
/// A script that runs its program on an interpreter (`exec python3 app.py`), or can start more than one program,
/// is not told: a rule for the interpreter would close every program that runs on it.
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

    /// What one `exec` of a script leads to.
    enum Outcome: Hashable {
        case program(String)
        case interpreter
        case unknown(String)
        /// Its program can't be worked out, or isn't on this system.
        case passed
    }

    /// The shells whose scripts are read.
    static let shells: Set<String> = ["sh", "bash", "dash", "zsh", "ksh", "mksh", "busybox"]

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

    static func script(invoked: String, real: String, files: Files, depth: Int) -> Program {
        guard let data = files.read(real, scriptLimit + 1), data.count <= scriptLimit,
              let text = String(data: data, encoding: .utf8) else { return .unknown("its script can't be read") }
        guard let shell = shell(of: text), shells.contains(shell) else {
            return .unknown("it is a script for another language, which isn't read")
        }
        let commands = ShellText.commands(text)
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
                case .arguments: return nil
                }
            }
            return out
        }
        var outcomes: Set<Outcome> = []
        for command in commands {
            guard let words = command.execWords, let first = words.first else { continue }
            var rest = words.dropFirst()
            var targetWords = first
            // `exec env [-i] [NAME=value…] program`
            if let w = value(targetWords), w == "env" || w.hasSuffix("/env") {
                while let next = rest.first, let v = value(next), v.hasPrefix("-") || v.contains("=") { rest = rest.dropFirst() }
                guard let next = rest.first else { outcomes.insert(.passed); continue }
                targetWords = next
                rest = rest.dropFirst()
            }
            guard let written = value(targetWords), !written.isEmpty else { outcomes.insert(.passed); continue }
            let found: String?
            if written.hasPrefix("/") {
                let clean = (written as NSString).standardizingPath
                found = files.isExecutable(clean) ? clean : nil
            } else if !written.contains("/") {
                found = files.path.map { $0 + "/" + written }.first(where: files.isExecutable)
            } else {
                found = nil
            }
            guard let found else { outcomes.insert(.passed); continue }
            let target = files.resolve(found)
            // Anything but switches and the script's own arguments after the program is a file it runs.
            let runsAFile = rest.contains { word in
                if word == [.arguments] { return false }
                if case let .text(t)? = word.first, t.hasPrefix("-") { return false }
                return true
            }
            if isInterpreter(target) || runsAFile {
                outcomes.insert(.interpreter)
                continue
            }
            switch program(of: found, real: target, files: files, depth: depth + 1) {
            case .itself, .launcher: outcomes.insert(.program(target))
            case let .program(p): outcomes.insert(.program(p))
            case let .unknown(why): outcomes.insert(.unknown(why))
            }
        }
        if outcomes.contains(.interpreter) { return .unknown(onAnInterpreter) }
        let programs = outcomes.compactMap { if case let .program(p) = $0 { p } else { nil } }
        if programs.count > 1 { return .unknown("it can start more than one program") }
        if let only = programs.first { return .program(only) }
        if let why = outcomes.compactMap({ if case let .unknown(w) = $0 { w } else { nil } }).sorted().first { return .unknown(why) }
        return .unknown("its program can't be told without running it")
    }
}

/// Just enough of the shell's syntax to read a launcher script: commands split at `;`, `&&`, `||`, `|`, `&` and
/// newlines, with quotes, comments, variables and command substitutions.
enum ShellText {
    /// A piece of a word.
    enum Part: Hashable {
        case text(String)
        case variable(String)
        /// A command substitution's text.
        case command(String)
        /// `$@` or `$*`.
        case arguments
    }

    typealias Word = [Part]

    /// One simple command.
    struct Command: Hashable {
        var words: [Word]

        static let keywords: Set<String> = ["then", "do", "else", "elif", "if", "while", "until", "!", "{", "}", "(", ")", "time"]

        /// The command's words after leading keywords.
        var body: ArraySlice<Word> {
            var rest = words[...]
            while let first = rest.first, first.count == 1, case let .text(t) = first[0], Self.keywords.contains(t) { rest = rest.dropFirst() }
            return rest
        }

        /// `NAME=value` words that make up the whole command.
        var assignments: [(String, Word)] {
            let all = body.compactMap(Self.assignment)
            return all.count == body.count ? all : []
        }

        /// Names set some other way: `local`, `declare`, `export`, `readonly`, `read`, `for`, `+=` and assignments
        /// in front of a command.
        var otherwiseSet: [String] {
            guard let first = body.first, first.count == 1, case let .text(t) = first[0] else { return [] }
            let rest = body.dropFirst()
            switch t {
            case "local", "declare", "typeset", "export", "readonly", "read", "for", "unset", "mapfile", "readarray":
                return rest.compactMap { word in
                    guard case let .text(w)? = word.first else { return nil }
                    let name = w.split(separator: "=", maxSplits: 1).first.map(String.init) ?? w
                    return name.hasSuffix("+") ? String(name.dropLast()) : name
                }
            default:
                if t.contains("+=") { return [String(t.split(separator: "+").first ?? "")] }
                return assignments.isEmpty ? body.prefix { Self.assignment($0) != nil }.compactMap { Self.assignment($0)?.0 } : []
            }
        }

        /// The words after `exec` (and its `-a NAME`, `-c`, `-l` switches), when the command is an `exec`.
        var execWords: [Word]? {
            var rest = body.drop { Self.assignment($0) != nil }
            guard let first = rest.first, first == [.text("exec")] else { return nil }
            rest = rest.dropFirst()
            while let next = rest.first, case let .text(t)? = next.first, next.count == 1, t.hasPrefix("-") {
                rest = rest.dropFirst()
                if t.contains("a") { rest = rest.dropFirst() }
            }
            return Array(rest)
        }

        static func assignment(_ word: Word) -> (String, Word)? {
            guard case let .text(t)? = word.first, let eq = t.firstIndex(of: "=") else { return nil }
            let name = String(t[..<eq])
            guard let head = name.first, head == "_" || head.isLetter,
                  name.allSatisfy({ $0 == "_" || $0.isLetter || $0.isNumber }) else { return nil }
            let after = String(t[t.index(after: eq)...])
            return (name, (after.isEmpty ? [] : [.text(after)]) + word.dropFirst())
        }
    }

    /// The commands of a script.
    static func commands(_ text: String) -> [Command] {
        var commands: [Command] = []
        var words: [Word] = []
        var word: Word = []
        var started = false
        var literal = ""
        let chars = Array(text)
        var i = 0
        func flushText() {
            if !literal.isEmpty { word.append(.text(literal)); literal = "" }
        }
        func endWord() {
            flushText()
            if started { words.append(merged(word)) }
            word = []
            started = false
        }
        func endCommand() {
            endWord()
            if !words.isEmpty { commands.append(Command(words: words)) }
            words = []
        }
        /// The index of the `)` that closes the `(` at `open`, past quotes and nested substitutions.
        func closing(_ open: Int) -> Int {
            var j = open + 1
            var depth = 1
            while j < chars.count {
                switch chars[j] {
                case "\\": j += 1
                case "'":
                    j += 1
                    while j < chars.count, chars[j] != "'" { j += 1 }
                case "\"": j = closingQuote(j)
                case "(": depth += 1
                case ")":
                    depth -= 1
                    if depth == 0 { return j }
                default: break
                }
                j += 1
            }
            return chars.count
        }
        /// The index of the `"` that closes the one at `open`.
        func closingQuote(_ open: Int) -> Int {
            var j = open + 1
            while j < chars.count, chars[j] != "\"" {
                if chars[j] == "\\" {
                    j += 2
                } else if chars[j] == "$", j + 1 < chars.count, chars[j + 1] == "(" {
                    j = closing(j + 1) + 1
                } else {
                    j += 1
                }
            }
            return j
        }
        /// Reads `$…` at `i` (the `$`), into `word`.
        func dollar() {
            let next = i + 1 < chars.count ? chars[i + 1] : " "
            if next == "(" {
                // `$(…)`, to its matching parenthesis; `$((…))` is arithmetic, unknown too.
                let j = closing(i + 1)
                flushText()
                word.append(.command(String(chars[(i + 2) ..< min(j, chars.count)])))
                i = j + 1
                return
            }
            if next == "{" {
                var j = i + 2
                while j < chars.count, chars[j] != "}" { j += 1 }
                let inside = String(chars[(i + 2) ..< min(j, chars.count)])
                flushText()
                if inside == "@" || inside == "*" {
                    word.append(.arguments)
                } else if inside.allSatisfy({ $0 == "_" || $0.isLetter || $0.isNumber }) {
                    word.append(.variable(inside))
                } else {
                    // `${x:-y}`, `${#x}`, `${BASH_SOURCE[0]}`…: kept as text for `scriptFolder`, unknown as a value.
                    word.append(.command("${" + inside + "}"))
                }
                i = j + 1
                return
            }
            if next == "@" || next == "*" {
                flushText()
                word.append(.arguments)
                i += 2
                return
            }
            var j = i + 1
            if j < chars.count, chars[j].isNumber || "#?$!-".contains(chars[j]) {
                flushText()
                word.append(.command("$" + String(chars[j])))
                i = j + 1
                return
            }
            while j < chars.count, chars[j] == "_" || chars[j].isLetter || chars[j].isNumber { j += 1 }
            if j == i + 1 {
                literal.append("$")
                i += 1
                return
            }
            flushText()
            word.append(.variable(String(chars[(i + 1) ..< j])))
            i = j
        }
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "\\":
                if i + 1 < chars.count, chars[i + 1] == "\n" { i += 2; continue }
                if i + 1 < chars.count { literal.append(chars[i + 1]) }
                started = true
                i += 2
            case "'":
                started = true
                var j = i + 1
                while j < chars.count, chars[j] != "'" { j += 1 }
                literal += String(chars[(i + 1) ..< min(j, chars.count)])
                i = j + 1
            case "\"":
                started = true
                i += 1
                while i < chars.count, chars[i] != "\"" {
                    if chars[i] == "\\", i + 1 < chars.count {
                        literal.append(chars[i + 1])
                        i += 2
                    } else if chars[i] == "$" {
                        dollar()
                    } else {
                        literal.append(chars[i])
                        i += 1
                    }
                }
                i += 1
            case "$":
                started = true
                dollar()
            case "#" where !started:
                while i < chars.count, chars[i] != "\n" { i += 1 }
            case " ", "\t":
                endWord()
                i += 1
            case "\n", ";", "&", "|":
                endCommand()
                i += 1
            case "(" where !started, ")" where !started:
                endCommand()
                i += 1
            default:
                started = true
                literal.append(c)
                i += 1
            }
        }
        endCommand()
        return commands
    }

    /// Joins neighbouring text parts.
    static func merged(_ word: Word) -> Word {
        var out: Word = []
        for part in word {
            if case let .text(t) = part, case let .text(before)? = out.last {
                out[out.count - 1] = .text(before + t)
            } else {
                out.append(part)
            }
        }
        return out
    }

    /// Which folder a command substitution gives.
    enum Folder { case resolved, invoked }

    /// The script's own folder, when `command` (a command substitution's text) only works it out from the script's
    /// path (`dirname "$0"`, `dirname "$(readlink -f "${BASH_SOURCE[0]}")"`, `cd "$(dirname "$0")" && pwd`): with
    /// symlinks resolved when it uses `readlink`, `realpath` or `pwd -P`.
    static func scriptFolder(_ command: String) -> Folder? {
        let allowed: Set<String> = ["dirname", "readlink", "realpath", "-f", "-e", "-m", "--", "cd", "pwd", "-P", "&&",
                                    "CDPATH=", "$0", "${0}", "$BASH_SOURCE", "${BASH_SOURCE}", "${BASH_SOURCE[0]}"]
        let selves: Set<String> = ["$0", "${0}", "$BASH_SOURCE", "${BASH_SOURCE}", "${BASH_SOURCE[0]}"]
        let cleaned = command.replacingOccurrences(of: "$(", with: " ").replacingOccurrences(of: ")", with: " ")
            .replacingOccurrences(of: "\"", with: " ").replacingOccurrences(of: "'", with: " ")
        let tokens = cleaned.split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.contains("dirname"), tokens.contains(where: selves.contains), tokens.allSatisfy(allowed.contains),
              tokens.filter(selves.contains).count == 1 else { return nil }
        return tokens.contains("readlink") || tokens.contains("realpath") || tokens.contains("-P") ? .resolved : .invoked
    }
}
#endif
