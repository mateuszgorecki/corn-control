import Foundation

/// The resolver's files as the daemon writes them: dnscrypt-proxy `blocked_names` / `allowed_names` lists
/// (one name per line, each covering its subdomains), the block domains list and the cloaking rules.
public struct ResolverFiles: Hashable, Sendable {
    /// Names blocked by the filters that are on.
    public static let blockedNamesFile = "blocked-names.txt"
    /// Names a filter's allowlist lets through where only that filter's own lists block a parent domain.
    public static let allowedNamesFile = "allowed-names.txt"
    /// Pure domains of the blocks blocking right now; rewritten whenever that set changes.
    public static let blockDomainsFile = "block-domains.txt"
    /// SafeSearch rewrites of the Protection filter (empty when it is off).
    public static let cloakingRulesFile = "cloaking-rules.txt"
    /// What dnscrypt-proxy reads as its one `blocked_names_file`: the filters' names and the block domains.
    public static let servedBlockedNamesFile = "resolver-blocked-names.txt"
    /// The files dnscrypt-proxy reads; a change to any of them restarts it.
    public static let servedFiles = [servedBlockedNamesFile, allowedNamesFile, cloakingRulesFile]

    public var blockedNames: String
    public var allowedNames: String
    public var blockDomains: String
    public var cloakingRules: String
    public var servedBlockedNames: String

    /// File name and contents of every file.
    public var files: [(name: String, contents: String)] {
        [(Self.blockedNamesFile, blockedNames), (Self.allowedNamesFile, allowedNames),
         (Self.blockDomainsFile, blockDomains), (Self.cloakingRulesFile, cloakingRules),
         (Self.servedBlockedNamesFile, servedBlockedNames)]
    }

    static let header = "# Managed by corn-controld; edits are overwritten.\n"

    static func text(_ names: some Sequence<String>) -> String {
        header + names.sorted().map { $0 + "\n" }.joined()
    }

    /// The files for the filters that are on, with `lists` giving the last good entries of each source
    /// (`nil`: none yet) and `blockDomains` the pure domains of blocking blocks.
    ///
    /// A filter's allowlist removes its own list entries that lie entirely inside an allowlisted name. An
    /// allowlisted name its own lists still block (through a parent domain or a wildcard entry) goes to
    /// `allowed-names` only when nothing else (another filter, the filter's extra domains, a block domain)
    /// could block any name it covers: the resolver's allowlist is global, so one filter's allowlist must
    /// never let through what another filter or a block still blocks. Wildcards count as overlapping when
    /// in doubt (`DomainName.mayOverlap`).
    public static func render(filters: [Filter], lists: (ListSource) -> [String]?, blockDomains: Set<String>) -> ResolverFiles {
        let on = filters.filter(\.enabled)
        let blocks = Set(blockDomains.compactMap(DomainName.normalize))
        var listed: [Set<String>] = []
        var extras: [Set<String>] = []
        var allow: [[String]] = []
        for f in on {
            var entries = Set<String>()
            for s in f.sources { entries.formUnion(lists(s) ?? []) }
            listed.append(entries)
            extras.append(Set(f.extraDomains.compactMap(DomainName.normalize)))
            allow.append(f.allowlist.compactMap(DomainName.normalize))
        }
        var own: [Set<String>] = []
        for (i, entries) in listed.enumerated() {
            let a = allow[i]
            let kept = a.isEmpty ? entries : entries.filter { e in !a.contains { lets($0, through: e) } }
            own.append(kept.union(extras[i]))
        }
        var blocked = Set<String>()
        for set in own { blocked.formUnion(set) }

        var allowed = Set<String>()
        for (i, names) in allow.enumerated() {
            let wildcards = listed[i].filter { $0.contains("*") }
            for a in names {
                let stillBlocked = a.contains("*")
                    ? listed[i].contains { DomainName.mayOverlap(a, $0) && !lets(a, through: $0) }
                    : hasStrictParent(a, in: listed[i]) || wildcards.contains { DomainName.entryBlocks($0, a) }
                guard stillBlocked else { continue }
                let others = own.indices.filter { $0 != i }.map { own[$0] } + [extras[i], blocks]
                if !others.contains(where: { related(a, $0) }) { allowed.insert(a) }
            }
        }

        var cloaking = header
        if on.contains(where: { $0.resolver?.safeSearch == true }) { cloaking += safeSearchRules }
        return ResolverFiles(blockedNames: text(blocked), allowedNames: text(allowed), blockDomains: text(blocks),
                             cloakingRules: cloaking, servedBlockedNames: text(blocked.union(blocks)))
    }

    /// Whether allowlist entry `allow` lets through everything list entry `entry` blocks, so the entry can
    /// simply be left out.
    static func lets(_ allow: String, through entry: String) -> Bool {
        if !allow.contains("*") { return DomainName.isWithin(entry, allow) }
        return !entry.contains("*") && DomainName.entryBlocks(allow, entry)
    }

    /// Whether a domain above `name` (not `name` itself) is in `set`.
    static func hasStrictParent(_ name: String, in set: Set<String>) -> Bool {
        var rest = Substring(name)
        while let dot = rest.firstIndex(of: ".") {
            rest = rest[rest.index(after: dot)...]
            if set.contains(String(rest)) { return true }
        }
        return false
    }

    /// Whether `set` could block any name `name` covers (the name, a parent or a child of it, wildcards on
    /// either side counted as in `DomainName.mayOverlap`).
    static func related(_ name: String, _ set: Set<String>) -> Bool {
        if !name.contains("*") && (set.contains(name) || hasStrictParent(name, in: set)) { return true }
        return set.contains { DomainName.mayOverlap(name, $0) }
    }

    /// Forced SafeSearch: the name apps ask for, and the host they get.
    static let safeSearchRules = """
        www.google.*              forcesafesearch.google.com
        =google.com               forcesafesearch.google.com
        www.bing.com              strict.bing.com
        =bing.com                 strict.bing.com
        =duckduckgo.com           safe.duckduckgo.com
        =www.duckduckgo.com       safe.duckduckgo.com
        =start.duckduckgo.com     safe.duckduckgo.com

        """
}

/// Writes a file so readers see either the old or the new contents: a temporary file next to it, flushed,
/// then renamed over it.
public enum AtomicFile {
    public static func write(_ data: Data, to url: URL, mode: Int) throws {
        let fm = FileManager.default
        let tmp = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".tmp")
        try? fm.removeItem(at: tmp)
        guard fm.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: mode]) else {
            throw AtomicFileError(path: tmp.path, code: errno)
        }
        do {
            let handle = try FileHandle(forWritingTo: tmp)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
        guard rename(tmp.path, url.path) == 0 else {
            let code = errno
            try? fm.removeItem(at: tmp)
            throw AtomicFileError(path: url.path, code: code)
        }
    }
}

public struct AtomicFileError: Error, CustomStringConvertible {
    public var path: String
    public var code: Int32
    public var description: String { "can't write \(path): \(String(cString: strerror(code)))" }
}

/// Sets and clears the user-immutable flag (`chflags uchg`) of a file.
public protocol FileFlags: Sendable {
    /// Sets (`true`) or clears the flag; a missing file is not an error.
    func setImmutable(_ url: URL, _ on: Bool) throws
    /// Whether the file carries the flag; a missing file doesn't.
    func isImmutable(_ url: URL) -> Bool
}

/// Writes a file only when its contents change, atomically; with `flags`, the file is kept immutable and
/// the flag is lifted only for the write.
public enum GuardedFile {
    /// Returns whether the file was written. `written` runs as soon as the new contents are on disk, before
    /// the flag goes back on, so a caller learns of the change even when that last step throws.
    @discardableResult
    public static func write(_ data: Data, to url: URL, mode: Int = 0o644, flags: (any FileFlags)?,
                             written: () -> Void = {}) throws -> Bool {
        if (try? Data(contentsOf: url)) == data {
            try flags?.setImmutable(url, true)
            return false
        }
        try flags?.setImmutable(url, false)
        try AtomicFile.write(data, to: url, mode: mode)
        written()
        try flags?.setImmutable(url, true)
        return true
    }
}

/// Writes resolver files into one directory, each only when its contents changed.
public struct ResolverWriter: Sendable {
    public let directory: URL
    /// Keeps the files dnscrypt-proxy reads immutable (`nil`: no flags, as in dev mode).
    public let flags: (any FileFlags)?

    public init(directory: URL, flags: (any FileFlags)? = nil) {
        self.directory = directory
        self.flags = flags
    }

    /// Writes the files whose contents differ from what is on disk; returns the names written.
    @discardableResult
    public func write(_ files: ResolverFiles) throws -> [String] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        var written: [String] = []
        for (name, contents) in files.files {
            let url = directory.appendingPathComponent(name)
            let locked = ResolverFiles.servedFiles.contains(name) ? flags : nil
            if try GuardedFile.write(Data(contents.utf8), to: url, flags: locked) { written.append(name) }
        }
        return written
    }
}
