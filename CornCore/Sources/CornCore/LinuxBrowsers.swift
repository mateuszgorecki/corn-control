import Foundation

/// The browser engine a Linux executable runs, told by the files next to it.
public enum LinuxBrowserEngine: String, Codable, Hashable, Sendable {
    case gecko
    case chromium
}

/// Which processes are browsers on Linux, without a list of browser names (the agent and the daemon's backstop):
/// an executable that ships a browser engine next to it, or one a `.desktop` file registers for both `http` and
/// `https`. Electron and CEF apps carry Chromium's files too and are no browsers; a few programs on a browser engine
/// that are no browsers (mail clients) are left out by name, and the user's not-a-browser list wins over everything.
public enum LinuxBrowsers {
    /// Executables on a browser engine that are no browsers.
    public static let nonBrowsers: Set<String> = ["thunderbird", "betterbird"]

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
        // Chromium's crash reporter is a program of its own next to the browser, and outlives it.
        if let program = words.first, program.hasSuffix("crashpad_handler") { return true }
        return words.dropFirst().contains { $0 == "-contentproc" || $0.hasPrefix("--type=") }
    }

    /// Whether the user listed the browser as not a browser (`Configuration.notBrowsers`): by its executable's
    /// path, its file name, or the ID of the `.desktop` file that registers it (with or without `.desktop`).
    public static func listed(executable: String, desktopID: String?, notBrowsers: [String]) -> Bool {
        let name = (executable as NSString).lastPathComponent.lowercased()
        let names = Set([executable.lowercased(), name]).union(desktopID.map { id in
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
        guard (engine != nil && !nonBrowsers.contains(name)) || registered != nil else { return false }
        return !listed(executable: executable, desktopID: registered, notBrowsers: notBrowsers)
    }
}

/// One `.desktop` file's entry as far as browsers go.
public struct DesktopEntry: Hashable, Sendable {
    /// The program `Exec=` starts (its first word, after `env` and variable assignments).
    public var program: String?
    /// It handles both `x-scheme-handler/http` and `x-scheme-handler/https`.
    public var opensWebLinks: Bool

    /// Reads the `[Desktop Entry]` group of `contents`; other groups (actions) are skipped.
    public init(contents: String) {
        var inEntry = false
        var exec: String?
        var mime: [String] = []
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
            case "Hidden": hidden = value.lowercased() == "true"
            default: break
            }
        }
        opensWebLinks = !hidden && mime.contains("x-scheme-handler/http") && mime.contains("x-scheme-handler/https")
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
