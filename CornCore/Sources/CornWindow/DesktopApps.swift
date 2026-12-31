import CornCore
import Foundation

/// An installed application as its `.desktop` entry names it, for the editor's app chooser.
public struct DesktopApp: Equatable, Sendable {
    /// The desktop file ID, e.g. `org.example.Editor.desktop`.
    public var id: String
    public var name: String
    /// The icon's name or path, as the entry gives it.
    public var icon: String?
    /// The program the entry starts, symlinks resolved, behind a known app's script or a small launcher program
    /// (`LinuxLaunchers`): what a rule for the app names. The script itself when its program isn't known.
    public var executable: String
    /// The script or small program the entry starts the app through, when it isn't the program itself.
    public var launcher: String?
    /// Why a rule for the app would close nothing (a script whose program isn't known), `nil` when it works.
    public var closesNothing: String?
    /// The launcher is a program that might be the app itself, so a rule names it too.
    public var keepsLauncher: Bool

    public init(id: String, name: String, icon: String?, executable: String, launcher: String? = nil,
                closesNothing: String? = nil, keepsLauncher: Bool = false) {
        self.id = id
        self.name = name
        self.icon = icon
        self.executable = executable
        self.launcher = launcher
        self.closesNothing = closesNothing
        self.keepsLauncher = keepsLauncher
    }

    /// The rules the app adds to a block: its program (and the launcher that might be it); none when they would close
    /// nothing.
    public var rules: [AppRule] {
        if closesNothing != nil { return [] }
        return (keepsLauncher ? launcher.map { [AppRule.binary(path: $0)] } ?? [] : []) + [.binary(path: executable)]
    }

    /// The line under the app's name in the chooser.
    public var caption: String {
        if let closesNothing { return "\(executable): a rule would close nothing, \(closesNothing)" }
        guard let launcher else { return executable }
        return "\(executable) (started by \(launcher))"
    }

    /// What the editor says when the app is chosen but a rule for it would close nothing.
    public var problem: String? {
        closesNothing.map { why in
            "\(name) starts through a script, so a rule for it would close nothing: \(why). "
                + "Start it and use Add Running App, or add its executable."
        }
    }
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
    /// `launched` tells what a program (as found, and its real path) starts (`LinuxLaunchers.program`).
    public static func app(id: String, text: String, locale: String?, path: [String], isExecutable: (String) -> Bool,
                           resolve: (String) -> String,
                           launched: (String) -> LinuxLaunchers.Program = { _ in .itself }) -> DesktopApp? {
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
        var app = DesktopApp(id: id, name: name, icon: keys["Icon"].flatMap { $0.isEmpty ? nil : $0 }, executable: real)
        // An entry that runs a script on an interpreter (`Exec=python3 /usr/lib/x/app.py`) is one whose program
        // isn't known, as a script's: a rule for the interpreter would close nothing (the daemon drops it).
        if LinuxLaunchers.isInterpreter(real) {
            app.closesNothing = LinuxLaunchers.onAnInterpreter
            return app
        }
        switch launched(found) {
        case .itself: break
        case let .program(program):
            app.launcher = real
            app.executable = program
        case let .launcher(program):
            app.launcher = real
            app.executable = program
            app.keepsLauncher = true
        case let .unknown(why):
            app.closesNothing = why
        }
        return app
    }

    /// Every app the chooser offers, sorted by name; a desktop file ID found in more than one folder counts once,
    /// from the first folder (as the XDG menu does).
    public static func load(folders: [String], locale: String?, path: [String], list: (String) -> [String],
                            read: (String) -> String?, isExecutable: (String) -> Bool,
                            resolve: (String) -> String,
                            launched: (String) -> LinuxLaunchers.Program = { _ in .itself }) -> [DesktopApp] {
        var seen = Set<String>()
        var apps: [DesktopApp] = []
        for folder in folders {
            for file in list(folder).sorted() where file.hasSuffix(".desktop") && seen.insert(file).inserted {
                guard let text = read(folder + "/" + file),
                      let app = app(id: file, text: text, locale: locale, path: path, isExecutable: isExecutable, resolve: resolve,
                                    launched: launched)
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
        let path = (environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin").split(separator: ":").map(String.init)
        let files = LinuxLaunchers.Files.system
        return load(folders: folders(environment, home: home), locale: lang, path: path,
                    list: { (try? fm.contentsOfDirectory(atPath: $0)) ?? [] },
                    read: { try? String(contentsOfFile: $0, encoding: .utf8) },
                    isExecutable: files.isExecutable, resolve: LinuxAppRules.resolvingSymlinks,
                    launched: { LinuxLaunchers.program(of: $0, files: files) })
    }

    /// The rules for a file or folder the user chose: a folder closes every program inside it, a file one program
    /// (a launcher that might be the app itself, and the program it names, as for an entry); none, with the reason,
    /// for a file that isn't executable. A known app's script gives its program (`launched`); any other script, and an
    /// interpreter, is refused: a rule for it would close nothing, or every program that runs on it.
    public static func rules(chosen path: String, isFolder: Bool, isExecutable: Bool,
                             launched: (String) -> LinuxLaunchers.Program = { _ in .itself }) -> (rules: [AppRule], problem: String?) {
        if isFolder { return ([.folder(path: path)], nil) }
        let name = (path as NSString).lastPathComponent
        guard isExecutable else { return ([], "\(name) is not an executable") }
        if LinuxLaunchers.isInterpreter(path) {
            return ([], "\(name) runs other programs' scripts: a rule for it would close all of them. Choose the app's own executable.")
        }
        switch launched(path) {
        case .itself: return ([.binary(path: path)], nil)
        case let .launcher(program): return ([.binary(path: path), .binary(path: program)], nil)
        case let .program(program): return ([.binary(path: program)], nil)
        case let .unknown(why):
            return ([], "\(name) is a script, so a rule for it would close nothing: \(why). Start the app and use Add Running App, "
                + "or choose its executable.")
        }
    }
}
