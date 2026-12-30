import CornCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// One running browser process of the user.
public struct BrowserProcess: Hashable, Sendable {
    public var pid: Int32
    /// Start time since boot in clock ticks: with `pid`, one process for its whole life.
    public var started: UInt64
    /// The executable's real path; also the browser's ID in reports to the daemon.
    public var executable: String
    public var engine: LinuxBrowserEngine?
    /// Why AT-SPI won't show its pages: the settings it was started without; `nil` when it has them (or its engine
    /// is not known).
    public var missingSettings: String?

    public var name: String { (executable as NSString).lastPathComponent }
}

/// What a browser needs at its start to show its pages over AT-SPI (measured with Zen and Chromium): Gecko
/// `GNOME_ACCESSIBILITY=1` (or the accessibility bus's `IsEnabled`); Chromium `ACCESSIBILITY_ENABLED=1` (or
/// `IsEnabled`) to come onto the bus at all, and `--force-renderer-accessibility` to show its pages there.
public enum AccessibilitySettings {
    /// The settings `environment` and `arguments` lack for `engine`, `nil` when it has them (or `environment` is
    /// `nil`: not readable). Chromium rewrites its environment and command line in place (its process titles), so
    /// for it only the switch is looked for, in any word of the command line.
    public static func missing(engine: LinuxBrowserEngine?, environment: [String: String]?, arguments: [String]) -> String? {
        switch engine {
        case .gecko:
            guard let environment else { return nil }
            return environment["GNOME_ACCESSIBILITY"] == "1" ? nil : "started without GNOME_ACCESSIBILITY=1"
        case .chromium:
            let words = arguments.flatMap { $0.split(separator: " ") }
            return words.contains("--force-renderer-accessibility") ? nil : "started without --force-renderer-accessibility"
        case nil:
            return nil
        }
    }

    /// `NUL`-separated `KEY=value` pairs (`/proc/PID/environ`).
    public static func environment(_ data: Data) -> [String: String] {
        var out: [String: String] = [:]
        for part in data.split(separator: 0) {
            let s = String(decoding: part, as: UTF8.self)
            guard let eq = s.firstIndex(of: "=") else { continue }
            out[String(s[..<eq])] = String(s[s.index(after: eq)...])
        }
        return out
    }
}

/// Lists the user's browser processes from `/proc`: the executable's engine (cached per path), `.desktop` files
/// that register a program for web links (read again when their folders change), helper processes left out.
public final class BrowserScanner {
    private let uid = getuid()
    private var engines: [String: LinuxBrowserEngine?] = [:]
    private var desktop: [String: String] = [:]
    private var desktopStamp: [String: Date] = [:]
    private var desktopReadAt = Date.distantPast
    /// The user's folder of `.desktop` files, then the system's in XDG order.
    let userFolder: String
    let systemFolders: [String]
    /// The clock of `DesktopFolders`-like refreshes (`desktopRefresh`; tests move it).
    var now: () -> Date = Date.init
    /// The longest an entry edited in place (its folder unchanged) goes unnoticed.
    public static let desktopRefresh: TimeInterval = 60

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        let home = environment["HOME"] ?? NSHomeDirectory()
        let dataHome = environment["XDG_DATA_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.local/share"
        let dataDirs = (environment["XDG_DATA_DIRS"].flatMap { $0.isEmpty ? nil : $0 } ?? "/usr/local/share:/usr/share")
            .split(separator: ":").map(String.init)
        userFolder = dataHome + "/applications"
        systemFolders = dataDirs.map { $0 + "/applications" }
        path = (environment["PATH"] ?? "/usr/local/bin:/usr/bin").split(separator: ":").map(String.init)
    }

    private let path: [String]

    /// The browser processes running now, under the user's not-a-browser list.
    public func scan(notBrowsers: [String]) -> [BrowserProcess] {
        refreshDesktop()
        var out: [BrowserProcess] = []
        let fm = FileManager.default
        for entry in (try? fm.contentsOfDirectory(atPath: "/proc")) ?? [] {
            guard let pid = Int32(entry), pid > 1 else { continue }
            var st = stat()
            guard stat("/proc/\(pid)", &st) == 0, st.st_uid == uid else { continue }
            let arguments = Self.arguments(pid)
            guard !arguments.isEmpty, !LinuxBrowsers.isHelper(arguments: arguments) else { continue }
            // A process with capabilities the agent lacks hides its executable and environment from it (the
            // kernel's ptrace check): then its command line names the executable.
            let exe = (try? fm.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe")) ?? resolve(arguments[0].split(separator: " ").first.map(String.init) ?? "")
            guard let exe else { continue }
            let executable = exe.hasSuffix(" (deleted)") ? String(exe.dropLast(10)) : exe
            let engine = engine(of: executable)
            guard engine != nil || desktop[executable] != nil else { continue }
            guard LinuxBrowsers.isBrowser(executable: executable, engine: engine, desktop: desktop, notBrowsers: notBrowsers),
                  !LinuxBrowsers.isHelperProgram(executable: executable) else { continue }
            guard let started = ProcessStart.ticks(pid) else { continue }
            let environ = (try? Data(contentsOf: URL(fileURLWithPath: "/proc/\(pid)/environ"))).map(AccessibilitySettings.environment)
            let missing = AccessibilitySettings.missing(engine: engine, environment: environ, arguments: arguments)
            out.append(BrowserProcess(pid: pid, started: started, executable: executable, engine: engine, missingSettings: missing))
        }
        return out
    }

    private func engine(of executable: String) -> LinuxBrowserEngine? {
        if let known = engines[executable] { return known }
        let found = LinuxBrowsers.engine(executable: executable) { FileManager.default.fileExists(atPath: $0) }
        engines[executable] = found
        return found
    }

    /// The command line of `pid`.
    public static func arguments(_ pid: Int32) -> [String] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: "/proc/\(pid)/cmdline")) else { return [] }
        return data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The programs `.desktop` files register as browsers, by real path (`LinuxBrowsers.registrations`).
    func desktopRegistrations() -> [String: String] {
        refreshDesktop()
        return desktop
    }

    /// Reads the `.desktop` files again when a folder of them changed, and at least every `desktopRefresh` seconds.
    /// The same rules as the daemon's: the user's entries only add browsers, without an ID the not-a-browser list
    /// matches, and never turn a program a system entry excludes into one.
    private func refreshDesktop() {
        let fm = FileManager.default
        let folders = [userFolder] + systemFolders
        var stamps: [String: Date] = [:]
        for folder in folders { stamps[folder] = (try? fm.attributesOfItem(atPath: folder))?[.modificationDate] as? Date ?? .distantPast }
        let time = now()
        guard stamps != desktopStamp || abs(time.timeIntervalSince(desktopReadAt)) >= Self.desktopRefresh else { return }
        desktopStamp = stamps
        desktopReadAt = time
        func entries(_ folder: String) -> [(id: String, entry: DesktopEntry)] {
            ((try? fm.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".desktop") }.sorted().compactMap { file in
                guard let text = try? String(contentsOfFile: folder + "/" + file, encoding: .utf8) else { return nil }
                return (file, DesktopEntry(contents: text))
            }
        }
        desktop = LinuxBrowsers.registrations(system: systemFolders.flatMap(entries), user: entries(userFolder), resolve: resolve)
    }

    /// The real path of `program`, looked up in `PATH` when it has no slash.
    private func resolve(_ program: String) -> String? {
        guard !program.isEmpty else { return nil }
        let candidates = program.contains("/") ? [program] : path.map { $0 + "/" + program }
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return URL(fileURLWithPath: c).resolvingSymlinksInPath().path
        }
        return nil
    }
}

/// When a process started, from `/proc/PID/stat`.
public enum ProcessStart {
    /// Field 22 (`starttime`), in clock ticks since boot.
    public static func ticks(_ pid: Int32) -> UInt64? {
        guard let text = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8) else { return nil }
        return parse(text)
    }

    /// `starttime` from the text of `/proc/PID/stat`; the command name in parentheses may hold spaces and `)`.
    public static func parse(_ text: String) -> UInt64? {
        guard let close = text.lastIndex(of: ")") else { return nil }
        let fields = text[text.index(after: close)...].split(separator: " ")
        // After the name: state is field 3, so starttime (22) is the 20th.
        guard fields.count >= 20 else { return nil }
        return UInt64(fields[19])
    }
}
