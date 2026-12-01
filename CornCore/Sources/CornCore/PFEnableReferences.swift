import Foundation

/// One of pf's enable references: its token and the process pf recorded for it (pid and name of the
/// `pfctl -E` that asked for it).
public struct PFReference: Equatable, Sendable {
    public var token: String
    public var pid: Int32
    public var process: String

    public init(token: String, pid: Int32, process: String) {
        self.token = token
        self.pid = pid
        self.process = process
    }

    /// pf's enable references as `pfctl -s References` lists them, or `nil` when the output has a line
    /// that is neither a header nor a reference (a format this doesn't know is never read as "none").
    ///
    ///     TOKENS:
    ///     PID      Process Name                 TOKEN                    TIMESTAMP
    ///     4321     pfctl                        18446741874686297088     0 days 00:01:02
    public static func listed(in output: String) -> [PFReference]? {
        var found: [PFReference] = []
        for line in output.split(whereSeparator: \.isNewline) {
            let f = line.split(whereSeparator: \.isWhitespace).map(String.init)
            if f.isEmpty || f == ["TOKENS:"] || (f.first == "PID" && f.contains("TOKEN")) || f.first == "No" { continue }
            // pid, a process name that may hold spaces (or be empty), the token, then "N days HH:MM:SS".
            guard f.count >= 5, let pid = Int32(f[0]), isNumber(f[f.count - 4]), isNumber(f[f.count - 3]),
                  f[f.count - 2] == "days", f[f.count - 1].split(separator: ":").count == 3
            else { return nil }
            found.append(PFReference(token: f[f.count - 4], pid: pid, process: f[1 ..< f.count - 4].joined(separator: " ")))
        }
        return found
    }

    static func isNumber(_ s: String) -> Bool { !s.isEmpty && s.allSatisfy(\.isASCII) && s.allSatisfy(\.isNumber) }
}

/// An enable reference the daemon took, as it keeps it on disk: the reference and the boot it belongs
/// to (tokens mean nothing after a reboot).
public struct PFEnableReference: Equatable, Sendable {
    public var reference: PFReference
    /// When the system booted (seconds since 1970) as the daemon took it, or `nil` if that was unknown.
    public var boot: Int?

    public init(_ reference: PFReference, boot: Int?) {
        self.reference = reference
        self.boot = boot
    }

    public var token: String { reference.token }

    /// Whether pf lists this reference now, with the same token, pid and process name; anything else is not ours
    /// (pf dropped it, or a later reference reused the token value).
    public func isListed(in live: [PFReference]) -> Bool { live.contains(reference) }

    /// Whether it may belong to the current boot (unknown boots are kept; the listing still decides).
    public func isFrom(boot now: Int?) -> Bool { boot == nil || now == nil || boot == now }
}

/// The file of the daemon's pf enable references: one per line, `<token> <pid> <boot> <process name>`
/// (`-` for an unknown boot; the name last, as it may hold spaces). The token comes first, so a script
/// can release them with the first field alone.
public enum PFEnableReferences {
    /// The references in the file; none when it doesn't exist. Lines it can't read are skipped.
    public static func read(_ url: URL) throws -> [PFEnableReference] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return parse(try String(contentsOf: url, encoding: .utf8))
    }

    public static func parse(_ text: String) -> [PFEnableReference] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let f = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard f.count >= 3, PFReference.isNumber(f[0]), let pid = Int32(f[1]) else { return nil }
            let boot = Int(f[2])
            guard boot != nil || f[2] == "-" else { return nil }
            let process = f[3...].joined(separator: " ")
            return PFEnableReference(PFReference(token: f[0], pid: pid, process: process), boot: boot)
        }
    }

    public static func render(_ references: [PFEnableReference]) -> String {
        references.map { r in
            let fields = [r.token, "\(r.reference.pid)", r.boot.map(String.init) ?? "-", r.reference.process]
            return fields.filter { !$0.isEmpty }.joined(separator: " ") + "\n"
        }.joined()
    }

    /// Writes them atomically (mode 600); with none left, removes the file.
    public static func write(_ references: [PFEnableReference], to url: URL) throws {
        if references.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        try AtomicFile.write(Data(render(references).utf8), to: url, mode: 0o600)
    }
}
