import CornCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// The browsers `.desktop` files register, read by the daemon itself so the backstop knows them without an agent
/// report (`LinuxBrowsers.registrations`): the system's folders, and the session user's
/// `~/.local/share/applications` read as root can do it safely there: regular files only, at most `maxSize` bytes
/// and `maxFiles` files, and no link followed, neither on the way into the folder nor to a file. Read again when a
/// folder changed (an entry added, removed or replaced), and at least every `refreshAfter` seconds, so an entry edited
/// in place counts within that time.
struct DesktopFolders {
    /// Real entries are a few kilobytes; a bigger file is skipped.
    static let maxSize = 64 << 10
    /// Files read per folder at most.
    static let maxFiles = 4000
    /// The user's folder below the home folder, entered one component at a time.
    static let userFolder = [".local", "share", "applications"]
    /// The longest an entry edited in place (its folder unchanged) goes unnoticed.
    static let refreshAfter: TimeInterval = 60

    var systemFolders = ["/usr/local/share/applications", "/usr/share/applications"]
    /// Where an entry's program without a slash is looked up: the system's folders, never the user's `PATH`.
    var path = ["/usr/local/bin", "/usr/bin", "/bin"]
    /// The home folder of `uid`.
    var home: (UInt32) -> String? = { uid in
        guard let pw = getpwuid(uid), let dir = pw.pointee.pw_dir else { return nil }
        return String(cString: dir)
    }

    private struct Stamp: Hashable {
        var device: UInt64, inode: UInt64, modified: Int, modifiedNanos: Int
    }

    /// The clock of `refreshAfter` (monotonic is not needed: a jump only reads the folders once more or later).
    var now: () -> Date = Date.init

    private var stamps: [Stamp?] = []
    private var readAt = Date.distantPast
    private var user: UInt32?
    private var known: [String: String] = [:]

    /// Real executable paths to desktop file IDs for the session's `user` (`nil`: system folders only).
    mutating func registrations(user: UInt32?) -> [String: String] {
        let system = systemFolders.map { Self.openSystem($0) }
        let folder = user.flatMap(home)
        let own = folder.map { Self.openUser(home: $0) } ?? -1
        let all = system + [own]
        defer { for fd in all where fd >= 0 { close(fd) } }
        let now = all.map(Self.stamp)
        let time = self.now()
        if now == stamps, user == self.user, !stamps.isEmpty, abs(time.timeIntervalSince(readAt)) < Self.refreshAfter { return known }
        stamps = now
        readAt = time
        self.user = user
        let systemEntries = system.flatMap { Self.entries($0, followingLinks: true) }
        let userEntries = Self.entries(own, followingLinks: false)
        known = LinuxBrowsers.registrations(system: systemEntries, user: userEntries, resolve: resolve)
        return known
    }

    /// A system folder (root's, so links in its path are followed); -1 when it is missing.
    static func openSystem(_ folder: String) -> Int32 {
        open(folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    }

    /// The user's folder below `home`, without following a link below `home`; -1 when there is none.
    static func openUser(home: String) -> Int32 {
        var fd = open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        for part in userFolder where fd >= 0 {
            let next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(fd)
            fd = next
        }
        return fd
    }

    /// The `.desktop` entries directly in the folder `fd` (left open), by file name; a link to an entry is followed
    /// only if `followingLinks` (the system's folders).
    static func entries(_ fd: Int32, followingLinks: Bool) -> [(id: String, entry: DesktopEntry)] {
        guard fd >= 0 else { return [] }
        let copy = dup(fd)
        guard copy >= 0, let dir = fdopendir(copy) else { return [] }
        defer { closedir(dir) }
        rewinddir(dir)
        var names: [String] = []
        while names.count < maxFiles, let item = readdir(dir) {
            let name = withUnsafeBytes(of: item.pointee.d_name) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name.hasSuffix(".desktop") { names.append(name) }
        }
        return names.sorted().compactMap { name in
            read(name, in: fd, followingLinks: followingLinks).map { (name, DesktopEntry(contents: $0)) }
        }
    }

    /// The text of the regular file `name` in the folder `fd` (not a link unless `followingLinks`), at most
    /// `maxSize` bytes.
    static func read(_ name: String, in folder: Int32, followingLinks: Bool) -> String? {
        let fd = openat(folder, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followingLinks ? 0 : O_NOFOLLOW))
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= maxSize else { return nil }
        var data = Data(count: Int(st.st_size))
        var done = 0
        while done < data.count {
            let n = data.withUnsafeMutableBytes { Glibc.read(fd, $0.baseAddress! + done, $0.count - done) }
            if n <= 0 { break }
            done += n
        }
        return String(decoding: data.prefix(done), as: UTF8.self)
    }

    /// The real path of an entry's program, looked up in `path` when it has no slash.
    func resolve(_ program: String) -> String? {
        guard !program.isEmpty else { return nil }
        let candidates = program.hasPrefix("/") ? [program] : program.contains("/") ? [] : path.map { $0 + "/" + program }
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return URL(fileURLWithPath: c).resolvingSymlinksInPath().path
        }
        return nil
    }

    private static func stamp(_ fd: Int32) -> Stamp? {
        var st = stat()
        guard fd >= 0, fstat(fd, &st) == 0 else { return nil }
        return Stamp(device: UInt64(st.st_dev), inode: UInt64(st.st_ino), modified: Int(st.st_mtim.tv_sec),
                     modifiedNanos: Int(st.st_mtim.tv_nsec))
    }
}
