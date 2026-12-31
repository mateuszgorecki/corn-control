import CornCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// The programs running for the user, for the editor's "Add Running App": the way to block an app whose entry starts
/// it through a script that can't be read (`LinuxLaunchers`), since a rule names what runs (`/proc/PID/exe`).
public enum RunningApps {
    /// One app per running executable, named after the installed app that starts it, else by its file name; sorted
    /// by name. Interpreters and shells (a rule would close every program that runs on them), browsers' helper
    /// processes and programs whose file is gone are left out.
    public static func list(_ processes: [(executable: String, arguments: [String])], installed: [DesktopApp],
                            isHelperProgram: (String) -> Bool = { LinuxBrowsers.isHelperProgram(executable: $0) }) -> [DesktopApp] {
        var seen = Set<String>()
        var apps: [DesktopApp] = []
        for p in processes where !p.executable.isEmpty && !p.executable.hasSuffix(" (deleted)") {
            guard !seen.contains(p.executable), !LinuxLaunchers.isInterpreter(p.executable),
                  !LinuxBrowsers.isHelper(arguments: p.arguments), !isHelperProgram(p.executable) else { continue }
            seen.insert(p.executable)
            let known = installed.first { $0.closesNothing == nil && $0.executable == p.executable }
            apps.append(DesktopApp(id: known?.id ?? "", name: known?.name ?? (p.executable as NSString).lastPathComponent,
                                   icon: known?.icon, executable: p.executable))
        }
        return apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// The user's running programs now, from `/proc`.
    public static func current(installed: [DesktopApp]) -> [DesktopApp] {
        let uid = getuid()
        let fm = FileManager.default
        var processes: [(executable: String, arguments: [String])] = []
        for entry in (try? fm.contentsOfDirectory(atPath: "/proc")) ?? [] {
            guard let pid = Int32(entry), pid > 1, pid != getpid() else { continue }
            var st = stat()
            guard stat("/proc/\(pid)", &st) == 0, st.st_uid == uid,
                  let exe = try? fm.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe") else { continue }
            let arguments = (fm.contents(atPath: "/proc/\(pid)/cmdline") ?? Data()).split(separator: 0)
                .map { String(decoding: $0, as: UTF8.self) }
            processes.append((exe, arguments))
        }
        return list(processes, installed: installed)
    }
}
