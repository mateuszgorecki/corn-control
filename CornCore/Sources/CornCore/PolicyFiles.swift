import Foundation

/// One JSON policy file the guard keeps (Linux): where it goes, the files a browser ships that it replaces, and what
/// it holds.
public struct PolicyTarget: Hashable, Sendable {
    /// What the file holds; `policy.domain` names it in the store.
    public var policy: DomainPolicy
    public var file: URL
    /// Policy files in the browser's install folder that `file` replaces when it exists (Gecko reads one file only):
    /// the first one there is merged in below the user's file and ours, read again on every pass.
    public var shipped: [URL]
    /// The folder under which the daemon may make folders (`/etc`); a link on the way below it stops every write.
    public var root: URL

    public init(policy: DomainPolicy, file: URL, shipped: [URL] = [], root: URL) {
        self.policy = policy
        self.file = file
        self.shipped = shipped
        self.root = root
    }
}

extension BrowserPolicies {
    /// A Gecko browser's policies in a Linux `policies.json`: the same keys under `policies`, without
    /// `EnterprisePoliciesEnabled`, which only the macOS preference domain needs.
    public static func geckoFile(_ name: String) -> DomainPolicy {
        let settings = gecko(name).settings.filter { $0.path != ["EnterprisePoliciesEnabled"] }
        return DomainPolicy(domain: name, settings: settings.map { PolicySetting(["policies"] + $0.path, $0.value) })
    }

    /// The file of our own in a Chromium browser's managed policy folder.
    public static let chromiumFileName = "corn-control.json"

    /// The policy files on Linux, under `root` (`/`; tests use a temporary folder). Gecko browsers read one system
    /// file, `/etc/<app name>/policies/policies.json`, instead of the one in their install folder; Chromium browsers
    /// read every file in their managed folder, ours among them. Ardia reads Chromium's folder.
    public static func linux(root: URL = URL(fileURLWithPath: "/")) -> [PolicyTarget] {
        let etc = root.appendingPathComponent("etc", isDirectory: true)
        func gecko(_ name: String, _ app: String, shipped: [String]) -> PolicyTarget {
            PolicyTarget(policy: geckoFile(name), file: etc.appendingPathComponent("\(app)/policies/policies.json"),
                         shipped: shipped.map { root.appendingPathComponent($0) }, root: etc)
        }
        func chromium(_ name: String, _ folder: String, brave: Bool = false) -> PolicyTarget {
            PolicyTarget(policy: DomainPolicy(domain: name, settings: chromiumSettings(brave: brave)),
                         file: etc.appendingPathComponent("\(folder)/policies/managed/\(chromiumFileName)"), root: etc)
        }
        return [
            gecko("firefox", "firefox", shipped: ["usr/lib/firefox/distribution/policies.json"]),
            gecko("zen", "zen", shipped: ["opt/zen-browser-bin/distribution/policies.json", "usr/lib/zen-browser/distribution/policies.json"]),
            chromium("chrome", "opt/chrome"),
            chromium("chromium", "chromium"),
            chromium("brave", "brave", brave: true),
            chromium("edge", "opt/edge"),
        ]
    }
}

/// Why a JSON policy file is left alone or can't be kept.
public struct PolicyFailure: Error, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// The JSON targets (Linux). The rules are those of the property lists: merge, keep foreign keys, keep the original
/// once, put back on the next pass, restore exactly. Besides: a user's file that can't be read or isn't a JSON object
/// is never overwritten, nothing is written through a link, the browser's shipped file is merged in below, and the
/// folders the daemon made are removed once empty.
extension PolicyGuard {
    /// Writes one target's file when it differs from the merge; returns whether it wrote.
    func applyFile(_ t: PolicyTarget) throws -> Bool {
        let fm = FileManager.default
        let name = t.policy.domain
        let dst = t.file
        let folder = dst.deletingLastPathComponent()
        if let link = Self.link(in: folder, file: dst, below: t.root) { throw PolicyFailure("\(link) is a link; left as it is") }
        let current: Data?
        switch Self.read(dst) {
        case .absent: current = nil
        case let .data(d): current = d
        case let .failed(why): throw PolicyFailure("can't read \(dst.path) (\(why)); left as it is")
        }
        let currentObject = try current.map { data -> [String: Any] in
            guard let o = Self.jsonObject(data) else { throw PolicyFailure("\(dst.path) is not a JSON object, so it can't be merged; left as it is") }
            return o
        }
        try fm.createDirectory(at: paths.originals, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let firstPass = !isTakenOver(name)
        if firstPass {
            try AtomicFile.write(Data(dst.path.utf8), to: paths.targetFile(name), mode: 0o600)
            if let current {
                // The original keeps its mode on its copy (the store is root's only), so a restore gives it back.
                try AtomicFile.write(current, to: paths.original(name), mode: Self.mode(dst) ?? 0o644)
            } else {
                try AtomicFile.write(Data(), to: paths.noOriginal(name), mode: 0o600)
            }
        }
        let shipped = t.shipped.lazy.compactMap { try? Data(contentsOf: $0) }.first.flatMap(Self.jsonObject) ?? [:]
        func render(_ user: [String: Any]) throws -> Data {
            try Self.jsonData(t.policy.merged(into: Self.merged(user, over: shipped)))
        }
        let lastWritten = try? Data(contentsOf: paths.copy(name))
        var data = try render((try? Data(contentsOf: paths.userLayer(name))).flatMap(Self.jsonObject) ?? [:])
        if let current, let currentObject, current != lastWritten, current != data || firstPass {
            // Not what the daemon wrote: the file from before, or the user's change since, is the layer under ours.
            // The file found when the target is taken over is the layer also when it already equals what we would
            // write, so a later change of the shipped file can't win over its keys.
            try AtomicFile.write(current, to: paths.userLayer(name), mode: 0o600)
            data = try render(currentObject)
        }
        if current != data {
            try makeFolder(folder, below: t.root, record: true)
            try paths.unfinished.replace(dst, with: data, mode: 0o644)
        }
        if lastWritten != data { try AtomicFile.write(data, to: paths.copy(name), mode: 0o600) }
        return current != data
    }

    /// Puts back the file that was there before the daemon took the target over, byte for byte and with its mode, or
    /// removes it.
    func restoreFile(_ name: String) throws {
        let fm = FileManager.default
        let target = files.first { $0.policy.domain == name }
        guard let dst = target?.file ?? (try? String(contentsOf: paths.targetFile(name), encoding: .utf8)).map({ URL(fileURLWithPath: $0) }) else {
            throw PolicyFailure("can't tell where its file is (\(paths.targetFile(name).path) is missing)")
        }
        let folder = dst.deletingLastPathComponent()
        let root = target?.root ?? folder
        // A link in place of the file is replaced, not written through; a link on the way to it stops the restore.
        if let link = Self.link(in: folder, file: nil, below: root) { throw PolicyFailure("\(link) is a link; left as it is") }
        let original = paths.original(name)
        if fm.fileExists(atPath: original.path) {
            // The folder was there before the daemon came: it is made again, but not removed later.
            try makeFolder(folder, below: root, record: false)
            try paths.unfinished.replace(dst, with: try Data(contentsOf: original), mode: Self.mode(original) ?? 0o644)
            try fm.removeItem(at: original)
        } else {
            if Self.read(dst) != .absent {
                try system.makeWritable(folder)
                try fm.removeItem(at: dst)
            }
            try? fm.removeItem(at: paths.noOriginal(name))
        }
        for f in [paths.copy(name), paths.userLayer(name), paths.targetFile(name)] { try? fm.removeItem(at: f) }
    }

    /// Makes `folder` and the folders above it that are missing, up to `root`, and makes it writable. With `record`
    /// the ones it makes are written down first, so they are removed later even after a crash in between.
    private func makeFolder(_ folder: URL, below root: URL, record: Bool) throws {
        var missing: [URL] = []
        var f = folder.standardizedFileURL
        let top = root.standardizedFileURL.path
        while f.path.count > top.count, f.path.hasPrefix(top), Self.read(f) == .absent {
            missing.insert(f, at: 0)
            f = f.deletingLastPathComponent()
        }
        if !missing.isEmpty {
            if record {
                let known = createdFolders()
                let all = known + missing.map(\.path).filter { !known.contains($0) }
                if all != known { try saveCreatedFolders(all) }
            }
            try system.makeFolders(missing)
        }
        try system.makeWritable(folder)
    }

    /// Removes the folders the daemon made that are empty, deepest first; one that holds something else stays and
    /// is forgotten. Returns whether it removed any.
    func removeCreatedFolders() throws -> Bool {
        var left = createdFolders()
        var removed = false
        for path in left.sorted(by: { $0.split(separator: "/").count > $1.split(separator: "/").count }) {
            let url = URL(fileURLWithPath: path)
            if Self.read(url) != .absent, (try? FileManager.default.contentsOfDirectory(atPath: path))?.isEmpty == true {
                do {
                    try system.removeFolder(url)
                } catch {
                    try saveCreatedFolders(left)
                    throw PolicyFailure("can't remove \(path), which it made: \(error)")
                }
                removed = true
            }
            left.removeAll { $0 == path }
        }
        try saveCreatedFolders(left)
        return removed
    }

    /// The folders the daemon made, outermost first.
    public func createdFolders() -> [String] {
        (try? Data(contentsOf: paths.createdFolders)).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
    }

    private func saveCreatedFolders(_ folders: [String]) throws {
        if folders.isEmpty {
            if FileManager.default.fileExists(atPath: paths.createdFolders.path) { try FileManager.default.removeItem(at: paths.createdFolders) }
            return
        }
        try FileManager.default.createDirectory(at: paths.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try AtomicFile.write(try JSONEncoder().encode(folders), to: paths.createdFolders, mode: 0o600)
    }

    // MARK: Files

    enum Read: Equatable {
        case absent
        case data(Data)
        case failed(String)
    }

    /// A file's contents, its absence (a link counts as there), or why it can't be read.
    static func read(_ url: URL) -> Read {
        if (try? FileManager.default.attributesOfItem(atPath: url.path)) == nil { return .absent }
        do { return .data(try Data(contentsOf: url)) } catch { return .failed("\(error.localizedDescription)") }
    }

    /// The first link among `file` and the folders from `folder` up to `root` (not included), or `nil`.
    static func link(in folder: URL, file: URL?, below root: URL) -> String? {
        func isLink(_ u: URL) -> Bool {
            (try? FileManager.default.attributesOfItem(atPath: u.path))?[.type] as? FileAttributeType == .typeSymbolicLink
        }
        if let file, isLink(file) { return file.path }
        var f = folder.standardizedFileURL
        let top = root.standardizedFileURL.path
        while f.path.count > top.count, f.path.hasPrefix(top) {
            if isLink(f) { return f.path }
            f = f.deletingLastPathComponent()
        }
        return nil
    }

    static func mode(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
    }

    /// A JSON file's top-level object, or `nil` when it isn't one.
    static func jsonObject(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Indented JSON with sorted keys and a final newline, so an unchanged merge gives the same bytes.
    static func jsonData(_ object: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        return data
    }

    /// `top` over `base`: dictionaries are merged key by key at every depth, anything else in `top` wins.
    static func merged(_ top: [String: Any], over base: [String: Any]) -> [String: Any] {
        var out = base
        for (key, value) in top {
            if let t = value as? [String: Any], let b = out[key] as? [String: Any] {
                out[key] = merged(t, over: b)
            } else {
                out[key] = value
            }
        }
        return out
    }
}
