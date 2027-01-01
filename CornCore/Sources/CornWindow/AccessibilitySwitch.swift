import CornCore
import Foundation

/// How a Chromium browser gets `--force-renderer-accessibility`, without which it shows its pages to nobody. Arch's
/// packages start their browser through a script or small program that reads extra switches from a file of the user's;
/// one line there is enough. A browser without such a file gets instructions instead. Nothing here runs by itself:
/// the window changes the file on a click, and takes the line out again on another.
public struct AccessibilitySwitch: Equatable, Sendable {
    public static let word = "--force-renderer-accessibility"

    /// A browser whose package was read for this: the folder its program is in, and where its switches come from.
    struct Known: Sendable {
        var name: String
        var folder: String
        /// The user's file with extra switches, in `XDG_CONFIG_HOME`.
        var file: String?
        /// Without such a file: its command, and the system's desktop entry that runs it.
        var command: String?
    }

    /// From the launchers of Arch's `chromium` and the AUR's `google-chrome`, `brave-bin`, `brave-origin-bin`,
    /// `microsoft-edge-stable-bin` and `ardia-bin`.
    static let known = [
        Known(name: "Chromium", folder: "/usr/lib/chromium", file: "chromium-flags.conf"),
        Known(name: "Google Chrome", folder: "/opt/google/chrome", file: "chrome-flags.conf"),
        Known(name: "Brave", folder: "/opt/brave-bin", file: "brave-flags.conf"),
        Known(name: "Brave Origin", folder: "/opt/brave-origin-bin", file: "brave-origin-flags.conf"),
        Known(name: "Microsoft Edge", folder: "/opt/microsoft/msedge", file: "microsoft-edge-stable-flags.conf"),
        Known(name: "Ardia", folder: "/usr/lib/ardia", command: "ardia"),
    ]

    /// What the window offers for a browser.
    public enum Offer: Equatable, Sendable {
        /// Adds the line to this file (its path).
        case add(String)
        /// The line is in this file already: the browser was started before that, or another way.
        case restart(String)
        /// Steps to copy.
        case instructions(String)
    }

    public var name: String
    public var offer: Offer

    /// The browsers the agent reports unreadable for want of the switch, each once; `executable` tells a process's
    /// program (`/proc/PID/exe`), `read` a file's contents.
    public static func offers(_ browsers: [AgentBrowser], folder: String, executable: (Int32) -> String?,
                              read: (String) -> Data?) -> [AccessibilitySwitch] {
        var seen = Set<String>()
        return browsers.filter { $0.unreadable && $0.reading.contains("started without \(word)") }.compactMap { browser in
            let program = executable(browser.pid)
            let known = program.flatMap { p in Self.known.first { $0.folder == (p as NSString).deletingLastPathComponent } }
            let name = known?.name ?? browser.name
            guard seen.insert(name).inserted else { return nil }
            if let file = known?.file {
                let path = folder + "/" + file
                return .init(name: name, offer: holds(read(path) ?? Data()) ? .restart(path) : .add(path))
            }
            return .init(name: name, offer: .instructions(known?.command.map(entryCommands) ?? general(name)))
        }
    }

    /// The window's line about them, `nil` when there are none.
    public static func line(_ offers: [AccessibilitySwitch]) -> String? {
        guard !offers.isEmpty else { return nil }
        let names = offers.map(\.name).formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        let many = offers.count > 1
        let restart = offers.allSatisfy { if case .restart = $0.offer { true } else { false } }
        return "\(names) can't be read: \(many ? "they were" : "it was") started without \(word)"
            + (restart ? ". Restart \(many ? "them" : "it") to use the switch you added." : ", so a block with paths or exceptions closes \(many ? "them" : "it").")
    }

    /// What the dialog says about the browser.
    public var explanation: String {
        switch offer {
        case let .add(path):
            "Started without \(Self.word). \(name) reads extra switches from \(path): one line added there is enough; what is in the file stays."
        case let .restart(path): "The switch is in \(path). Close \(name) and start it again."
        case .instructions: "Started without \(Self.word). \(name) reads no file with extra switches, so start it with the switch yourself:"
        }
    }

    /// The files of known browsers that hold the line on its own, for taking it out again.
    public static func added(folder: String, read: (String) -> Data?) -> [(name: String, path: String)] {
        known.compactMap { k in
            guard let file = k.file, let data = read(folder + "/" + file), removing(from: data) != data else { return nil }
            return (k.name, folder + "/" + file)
        }
    }

    /// What starts a browser with the switch that reads no file of its own: a copy of its desktop entry in the user's
    /// folder, which wins over the system's.
    static func entryCommands(_ command: String) -> String {
        """
        mkdir -p ~/.local/share/applications
        sed 's/^Exec=\(command)/& \(word)/' /usr/share/applications/\(command).desktop > ~/.local/share/applications/\(command).desktop
        # a key binding or a script of yours starts it with:
        \(command) \(word)
        """
    }

    static func general(_ name: String) -> String {
        "Start \(name) with \(word): add the switch to the command in its desktop entry (a copy in ~/.local/share/applications), "
            + "key binding or script."
    }

    // MARK: The file's text

    /// Whether the switch is in the file, on a line of its own or next to others (a `#` line is a comment).
    static func holds(_ data: Data) -> Bool {
        lines(data).contains { line in
            let text = String(decoding: line, as: UTF8.self)
            return !text.trimmingCharacters(in: .whitespaces).hasPrefix("#") && text.split(whereSeparator: \.isWhitespace).contains(word[...])
        }
    }

    /// What to append to the file: the bare switch on a line of its own (no comment: Edge's script hands every word of
    /// the file to the browser).
    static func appendix(to data: Data) -> Data {
        Data(((data.isEmpty || data.last == 0x0A ? "" : "\n") + word + "\n").utf8)
    }

    /// The file without the lines that hold only the switch; everything else byte for byte.
    static func removing(from data: Data) -> Data {
        var out = Data()
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0x0A).map { $0 + 1 } ?? data.endIndex
            let line = data[start ..< end]
            if String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) != word { out.append(line) }
            start = end
        }
        return out
    }

    private static func lines(_ data: Data) -> [Data.SubSequence] { data.split(separator: 0x0A) }
}

/// The user's files the switch goes into.
public struct SwitchFiles: Sendable {
    /// `XDG_CONFIG_HOME`, or `~/.config`.
    public let folder: String

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        let home = environment["HOME"] ?? NSHomeDirectory()
        folder = environment["XDG_CONFIG_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? home + "/.config"
    }

    /// A real file holds a few switches: one larger than this isn't touched.
    static let maxSize = 64 << 10

    public func read(_ path: String) -> Data? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: real(path)))?[.size] as? NSNumber,
              size.intValue <= Self.maxSize else { return nil }
        return FileManager.default.contents(atPath: path)
    }

    /// The program of a process of this user.
    public static func executable(_ pid: Int32) -> String? {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe"))
            .map { $0.hasSuffix(" (deleted)") ? String($0.dropLast(10)) : $0 }
    }

    /// Adds the switch at the end of the file at `path`, making it when there is none; what is there stays, a symlink
    /// (a folder of dotfiles) too. Returns why it couldn't, `nil` when it is there now.
    public func add(to path: String) -> String? {
        do {
            let fm = FileManager.default
            if !fm.fileExists(atPath: path) {
                try fm.createDirectory(atPath: (real(path) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try AccessibilitySwitch.appendix(to: Data()).write(to: URL(fileURLWithPath: real(path)), options: .withoutOverwriting)
                return nil
            }
            guard let data = read(path) else { return "\(path) can't be read, or isn't a file of switches" }
            if AccessibilitySwitch.holds(data) { return nil }
            let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: AccessibilitySwitch.appendix(to: data))
            return nil
        } catch {
            return "\(path) can't be changed: \(error.localizedDescription)"
        }
    }

    /// Takes the switch's line out of the file at `path`, keeping the rest and the file's permissions; a file that held
    /// nothing else goes (unless it is a symlink). Returns why it couldn't, `nil` when it is out.
    public func remove(from path: String) -> String? {
        do {
            let fm = FileManager.default
            guard let data = read(path) else { return "\(path) can't be read, or isn't a file of switches" }
            let rest = AccessibilitySwitch.removing(from: data)
            guard rest != data else { return nil }
            let target = real(path)
            if rest.isEmpty, target == path {
                try fm.removeItem(atPath: path)
                return nil
            }
            let mode = (try fm.attributesOfItem(atPath: target))[.posixPermissions]
            // Written beside it and moved over it, so a crash leaves the old file or the new one.
            let new = target + ".corn-control-new"
            defer { try? fm.removeItem(atPath: new) }
            try rest.write(to: URL(fileURLWithPath: new), options: .withoutOverwriting)
            if let mode { try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: new) }
            guard rename(new, target) == 0 else { return "\(path) can't be changed: \(String(cString: strerror(errno)))" }
            return nil
        } catch {
            return "\(path) can't be changed: \(error.localizedDescription)"
        }
    }

    /// Where `path` leads when the file itself is a symlink (also one to a file that isn't there yet).
    private func real(_ path: String) -> String {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return path }
        let absolute = target.hasPrefix("/") ? target : (path as NSString).deletingLastPathComponent + "/" + target
        return URL(fileURLWithPath: absolute).resolvingSymlinksInPath().path
    }
}
