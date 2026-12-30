import Foundation

/// The browser engine a Linux executable runs, told by the files next to it.
public enum LinuxBrowserEngine: String, Codable, Hashable, Sendable {
    case gecko
    case chromium
}

/// Which processes are browsers on Linux, without a list of browser names (the agent and the daemon's backstop):
/// an executable that ships a browser engine next to it, or one a `.desktop` file registers for both `http` and
/// `https`. Electron and CEF apps carry Chromium's files too and are no browsers; a few programs on a browser engine
/// that are no browsers (mail clients) are left out by name, terminals, editors and mail clients registered for web
/// links by their entry's category, and the user's not-a-browser list wins over everything.
public enum LinuxBrowsers {
    /// Executables on a browser engine that are no browsers.
    public static let nonBrowsers: Set<String> = ["thunderbird", "betterbird"]
    /// `.desktop` categories of programs that open web links but are no browsers.
    public static let nonBrowserCategories: Set<String> = ["terminalemulator", "texteditor", "ide", "email"]

    /// The engine of `executable` (its real path), by what `exists` finds in its folder: Gecko's `libxul.so`, or
    /// Chromium's resource packs without Electron's app archive or CEF's library.
    public static func engine(executable: String, exists: (String) -> Bool) -> LinuxBrowserEngine? {
        let dir = (executable as NSString).deletingLastPathComponent
        if exists(dir + "/libxul.so") { return .gecko }
        guard exists(dir + "/resources.pak"), exists(dir + "/chrome_100_percent.pak") || exists(dir + "/v8_context_snapshot.bin")
        else { return nil }
        let embedded = ["/resources/app.asar", "/resources/default_app.asar", "/resources/app", "/libcef.so"]
        return embedded.contains { exists(dir + $0) } ? nil : .chromium
    }

    /// Whether `arguments` (the command line) belong to a browser's helper process (Gecko's content processes,
    /// Chromium's renderers and zygotes), not to the browser process that owns its windows. Gecko's content
    /// processes rewrite their command line into one string, so the words of every argument count.
    public static func isHelper(arguments: [String]) -> Bool {
        let words = arguments.flatMap { $0.split(separator: " ") }
        return words.dropFirst().contains { $0 == "-contentproc" || $0.hasPrefix("--type=") }
    }

    /// Programs of their own that Firefox, Zen and Chromium browsers ship beside the engine and run next to the
    /// browser or after it (crash helpers and reporters, sandbox helpers, graphics tests, updaters), as the current
    /// Arch packages (`firefox`, `chromium`, `vivaldi`) and the archives of `zen-browser-bin` and `ardia-bin` name
    /// them. Chromium's crash handler (`chrome_crashpad_handler`) is told by its name's end wherever it is.
    public static let helperPrograms: Set<String> = [
        "crashhelper", "crashreporter", "pingsender", "gfxtest", "updater", "chrome-sandbox", "vivaldi-sandbox",
        "ardia-update-verify",
    ]

    /// Whether `executable` (the real path of a process's executable, never its command line) is a helper program
    /// a browser ships beside its engine, not a browser: Chromium's crash handler, or one of `helperPrograms` that
    /// `installedByRoot` says only root could have put there. So a copy of a browser renamed to a helper's name in a
    /// folder the user can write still counts as a browser.
    public static func isHelperProgram(executable: String,
                                       installedByRoot: (String) -> Bool = LinuxBrowsers.installedByRoot) -> Bool {
        let name = (executable as NSString).lastPathComponent
        if name.hasSuffix("crashpad_handler") { return true }
        return helperPrograms.contains(name) && installedByRoot(executable)
    }

    /// Whether the file at `path` and its folder belong to root and nobody else may write them (a package's files).
    public static func installedByRoot(_ path: String) -> Bool {
        let fm = FileManager.default
        return [path, (path as NSString).deletingLastPathComponent].allSatisfy { item in
            guard let attributes = try? fm.attributesOfItem(atPath: item),
                  let owner = attributes[.ownerAccountID] as? NSNumber, let mode = attributes[.posixPermissions] as? NSNumber
            else { return false }
            return owner.intValue == 0 && mode.intValue & 0o022 == 0
        }
    }

    /// Whether the user listed the browser as not a browser (`Configuration.notBrowsers`): by its executable's
    /// path, its file name, or the ID of the `.desktop` file that registers it (with or without `.desktop`).
    /// An empty `desktopID` (a program only a user's entry registers, `userAdded`) matches no entry of the list.
    public static func listed(executable: String, desktopID: String?, notBrowsers: [String]) -> Bool {
        let name = (executable as NSString).lastPathComponent.lowercased()
        let names = Set([executable.lowercased(), name]).union(desktopID.flatMap { $0.isEmpty ? nil : $0 }.map { id in
            let lower = id.lowercased()
            return [lower, lower.hasSuffix(".desktop") ? String(lower.dropLast(8)) : lower + ".desktop"]
        } ?? [])
        return notBrowsers.contains { names.contains($0.lowercased()) }
    }

    /// Whether the process running `executable` is a browser: on an engine (and not a known non-browser) or
    /// registered for web links (`desktop` maps real executable paths to desktop file IDs), and not listed.
    public static func isBrowser(executable: String, engine: LinuxBrowserEngine?, desktop: [String: String],
                                 notBrowsers: [String]) -> Bool {
        let name = (executable as NSString).lastPathComponent.lowercased()
        let registered = desktop[executable]
        guard engine != nil || registered != nil, !nonBrowsers.contains(name) else { return false }
        return !listed(executable: executable, desktopID: registered, notBrowsers: notBrowsers)
    }

    /// The ID given to a program that only a user's entry registers: it counts as registered, but its ID matches no
    /// entry of `notBrowsers`, since the user chose it.
    public static let userAdded = ""

    /// The browsers `.desktop` files register, as real executable paths to desktop file IDs (the daemon and the
    /// agent): every system entry (earlier folders first), then the user's entries only for executables no system
    /// entry names as a browser, under `userAdded`. So a user entry can add a browser, but never take one away,
    /// rename it, or give it an ID that the not-a-browser list matches (`listed` goes by the ID). A program a system
    /// entry calls a terminal, editor or mail client (`nonBrowserCategories`) stays no browser, whatever a user entry
    /// says. `resolve` gives the real path of an entry's program.
    public static func registrations(system: [(id: String, entry: DesktopEntry)], user: [(id: String, entry: DesktopEntry)],
                                     resolve: (String) -> String?) -> [String: String] {
        var found: [String: String] = [:]
        var excluded: Set<String> = []
        for (id, entry) in system {
            guard let program = entry.program, let real = resolve(program) else { continue }
            if !entry.categories.isDisjoint(with: nonBrowserCategories) { excluded.insert(real) }
            guard entry.registersBrowser, found[real] == nil else { continue }
            found[real] = id
        }
        for (_, entry) in user where entry.registersBrowser {
            guard let program = entry.program, let real = resolve(program), found[real] == nil, !excluded.contains(real) else { continue }
            found[real] = userAdded
        }
        return found
    }
}

/// One `.desktop` file's entry as far as browsers go.
public struct DesktopEntry: Hashable, Sendable {
    /// The program `Exec=` starts (its first word, after `env` and variable assignments).
    public var program: String?
    /// It handles both `x-scheme-handler/http` and `x-scheme-handler/https`.
    public var opensWebLinks: Bool
    /// Its `Categories=`, lowercased.
    public var categories: Set<String>

    /// It registers a browser: it opens web links and is not a terminal, editor or mail client
    /// (`LinuxBrowsers.nonBrowserCategories`).
    public var registersBrowser: Bool { opensWebLinks && categories.isDisjoint(with: LinuxBrowsers.nonBrowserCategories) }

    /// Reads the `[Desktop Entry]` group of `contents`; other groups (actions) are skipped.
    public init(contents: String) {
        var inEntry = false
        var exec: String?
        var mime: [String] = []
        var categories: [String] = []
        var hidden = false
        for raw in contents.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inEntry = line == "[Desktop Entry]"
                continue
            }
            guard inEntry, let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "Exec": exec = value
            case "MimeType": mime = value.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            case "Categories": categories = value.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            case "Hidden": hidden = value.lowercased() == "true"
            default: break
            }
        }
        opensWebLinks = !hidden && mime.contains("x-scheme-handler/http") && mime.contains("x-scheme-handler/https")
        self.categories = Set(categories.filter { !$0.isEmpty })
        program = exec.flatMap(Self.program(of:))
    }

    /// The program of an `Exec=` value: its first word that is neither `env` nor a variable assignment, unquoted.
    static func program(of exec: String) -> String? {
        var words: [String] = []
        var word = ""
        var quoted = false
        for c in exec {
            if c == "\"" { quoted.toggle(); continue }
            if c == " ", !quoted {
                if !word.isEmpty { words.append(word) }
                word = ""
                continue
            }
            word.append(c)
        }
        if !word.isEmpty { words.append(word) }
        var rest = words[...]
        if rest.first.map({ $0 == "env" || $0.hasSuffix("/env") }) ?? false {
            rest = rest.dropFirst()
            while let w = rest.first, w.hasPrefix("-") || w.contains("=") { rest = rest.dropFirst() }
        }
        return rest.first
    }
}
