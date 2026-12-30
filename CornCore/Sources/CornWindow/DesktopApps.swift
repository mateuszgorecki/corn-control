import CornCore
import Foundation

/// An installed application as its `.desktop` entry names it, for the editor's app chooser.
public struct DesktopApp: Equatable, Sendable {
    /// The desktop file ID, e.g. `org.example.Editor.desktop`.
    public var id: String
    public var name: String
    /// The icon's name or path, as the entry gives it.
    public var icon: String?
    /// The program the entry starts, symlinks resolved: what a rule for the app names.
    public var executable: String

    public init(id: String, name: String, icon: String?, executable: String) {
        self.id = id
        self.name = name
        self.icon = icon
        self.executable = executable
    }

    /// The rule the app adds to a block: its executable.
    public var rule: AppRule { .binary(path: executable) }
}

/// Reads the installed applications from the `.desktop` files in the XDG data folders.
public enum DesktopApps {
    /// Programs that start other programs: a rule naming them would close every app they start, so entries
    /// started through them are not offered (their file can still be chosen).
    public static let launchers: Set<String> = ["flatpak", "snap", "env", "sh", "bash", "gtk-launch", "kioclient", "xdg-open"]

    /// The `applications` folders, most important first: `XDG_DATA_HOME`, then `XDG_DATA_DIRS`.
    public static func folders(_ environment: [String: String], home: String) -> [String] {
        let dataHome = environment["XDG_DATA_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.local/share"
        let dataDirs = (environment["XDG_DATA_DIRS"].flatMap { $0.isEmpty ? nil : $0 } ?? "/usr/local/share:/usr/share")
            .split(separator: ":").map(String.init)
        return ([dataHome] + dataDirs).map { $0 + "/applications" }
    }

    /// The `[Desktop Entry]` group's keys of a desktop file, unlocalized keys only (`Name`, not `Name[pl]`)
    /// unless `locale` names one to prefer.
    static func entry(_ text: String, locale: String?) -> [String: String] {
        var keys: [String: String] = [:]
        var localized: [String: String] = [:]
        var inEntry = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") {
                inEntry = line == "[Desktop Entry]"
                continue
            }
            guard inEntry, let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if let open = key.firstIndex(of: "["), key.hasSuffix("]") {
                let lang = String(key[key.index(after: open) ..< key.index(before: key.endIndex)])
                if let locale, lang == locale || lang == locale.split(separator: "_").first.map(String.init) {
                    localized[String(key[..<open])] = value
                }
            } else if keys[key] == nil {
                keys[key] = value
            }
        }
        return keys.merging(localized) { _, new in new }
    }

    /// The program of an `Exec` line: its first word (quotes taken off), `nil` for a line without one.
    static func program(_ exec: String) -> String? {
        var word = ""
        var quoted = false
        var started = false
        for c in exec {
            if c == "\"" { quoted.toggle(); started = true; continue }
            if c == " " && !quoted {
                if started { break }
                continue
            }
            started = true
            word.append(c)
        }
        return word.isEmpty ? nil : word
    }

    /// The app of one desktop file, `nil` for one the chooser doesn't offer: not an application, hidden, without
    /// a name, started through a launcher, or whose program isn't found. `TryExec` only says whether the app is
    /// installed (it isn't when that file isn't found); the rule names the program of `Exec`.
    public static func app(id: String, text: String, locale: String?, path: [String], isExecutable: (String) -> Bool,
                           resolve: (String) -> String) -> DesktopApp? {
        let keys = entry(text, locale: locale)
        guard keys["Type"] == "Application", keys["NoDisplay"] != "true", keys["Hidden"] != "true",
              let name = keys["Name"], !name.isEmpty else { return nil }
        func locate(_ program: String) -> String? {
            program.hasPrefix("/") ? (isExecutable(program) ? program : nil) : path.map { $0 + "/" + program }.first(where: isExecutable)
        }
        if let check = keys["TryExec"], !check.isEmpty, locate(check) == nil { return nil }
        guard let program = keys["Exec"].flatMap(program),
              !launchers.contains((program as NSString).lastPathComponent),
              let found = locate(program) else { return nil }
        let real = resolve(found)
        // A program that resolves to a launcher (a symlink to flatpak, say) isn't offered either.
        guard !launchers.contains((real as NSString).lastPathComponent) else { return nil }
        return DesktopApp(id: id, name: name, icon: keys["Icon"].flatMap { $0.isEmpty ? nil : $0 }, executable: real)
    }

    /// Every app the chooser offers, sorted by name; a desktop file ID found in more than one folder counts once,
    /// from the first folder (as the XDG menu does).
    public static func load(folders: [String], locale: String?, path: [String], list: (String) -> [String],
                            read: (String) -> String?, isExecutable: (String) -> Bool,
                            resolve: (String) -> String) -> [DesktopApp] {
        var seen = Set<String>()
        var apps: [DesktopApp] = []
        for folder in folders {
            for file in list(folder).sorted() where file.hasSuffix(".desktop") && seen.insert(file).inserted {
                guard let text = read(folder + "/" + file),
                      let app = app(id: file, text: text, locale: locale, path: path, isExecutable: isExecutable, resolve: resolve)
                else { continue }
                apps.append(app)
            }
        }
        return apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// The apps installed on this system.
    public static func installed(environment: [String: String] = ProcessInfo.processInfo.environment) -> [DesktopApp] {
        let fm = FileManager.default
        let home = environment["HOME"] ?? NSHomeDirectory()
        let locale = environment["LC_ALL"].flatMap { $0.isEmpty ? nil : $0 } ?? environment["LC_MESSAGES"].flatMap { $0.isEmpty ? nil : $0 }
            ?? environment["LANG"]
        let lang = locale.map { String($0.split(separator: ".").first ?? "") }
        return load(folders: folders(environment, home: home), locale: lang,
                    path: (environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin").split(separator: ":").map(String.init),
                    list: { (try? fm.contentsOfDirectory(atPath: $0)) ?? [] },
                    read: { try? String(contentsOfFile: $0, encoding: .utf8) },
                    isExecutable: { var dir: ObjCBool = false; return fm.fileExists(atPath: $0, isDirectory: &dir) && !dir.boolValue && fm.isExecutableFile(atPath: $0) },
                    resolve: LinuxAppRules.resolvingSymlinks)
    }

    /// The rule for a file or folder the user chose: a folder closes every program inside it, a file one program.
    /// `nil` with the reason for a file that isn't executable.
    public static func rule(chosen path: String, isFolder: Bool, isExecutable: Bool) -> (AppRule?, String?) {
        if isFolder { return (.folder(path: path), nil) }
        guard isExecutable else { return (nil, "\((path as NSString).lastPathComponent) is not an executable") }
        return (.binary(path: path), nil)
    }
}
