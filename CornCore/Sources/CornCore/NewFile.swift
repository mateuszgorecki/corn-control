#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Writes files in folders that aren't ours alone (the user's own, `/etc`). The new contents go to a file under a name
/// nothing else has, made only where nothing is, and move over the target: nobody's file is written through or removed
/// on the way, and a reader sees the old contents or the new.
public enum NewFile {
    /// The name of a file on its way to its place.
    public static func temporaryName(_ id: UUID = UUID()) -> String { ".corn-control-\(id.uuidString).tmp" }

    /// Replaces the file at `path` (or makes it) with `data`. The new file has `mode` from before its first byte.
    /// `name` is the temporary file's, beside the target; one that exists already is an error and stays.
    public static func replace(_ path: String, with data: Data, mode: Int, temporary name: String = temporaryName()) throws {
        let folder = (path as NSString).deletingLastPathComponent
        let new = (folder.isEmpty ? "." : folder) + "/" + name
        let fd = open(new, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AtomicFileError(path: new, code: errno) }
        // From here on the file is this call's own.
        var failure: Int32?
        if fchmod(fd, mode_t(mode)) != 0 { failure = errno }
        if failure == nil { failure = write(data, to: fd) }
        if failure == nil, fsync(fd) != 0 { failure = errno }
        if close(fd) != 0, failure == nil { failure = errno }
        if failure == nil, rename(new, path) != 0 { failure = errno }
        if let failure {
            unlink(new)
            throw AtomicFileError(path: path, code: failure)
        }
    }

    /// Writes `data` where a user said, readable to its owner only from its first byte: a new file, or in place of the
    /// regular file there (a link to one stays a link). What isn't a file (a terminal, a pipe, `/dev/null`) is written
    /// to and keeps its mode. Returns whether it is a file.
    @discardableResult
    public static func writePrivate(_ data: Data, to path: String) throws -> Bool {
        var info = stat()
        guard stat(path, &info) == 0 else {
            let code = errno
            // A link that leads nowhere: making what it names may not be what the user wants.
            var link = stat()
            guard code == ENOENT, lstat(path, &link) != 0 else { throw AtomicFileError(path: path, code: code) }
            try replace(path, with: data, mode: 0o600)
            return true
        }
        if info.st_mode & S_IFMT == S_IFREG {
            guard let real = realpath(path, nil) else { throw AtomicFileError(path: path, code: errno) }
            defer { free(real) }
            try replace(String(cString: real), with: data, mode: 0o600)
            return true
        }
        let fd = open(path, O_WRONLY | O_CLOEXEC | O_NOCTTY)
        guard fd >= 0 else { throw AtomicFileError(path: path, code: errno) }
        var failure = write(data, to: fd)
        if close(fd) != 0, failure == nil { failure = errno }
        if let failure { throw AtomicFileError(path: path, code: failure) }
        return false
    }

    /// Writes all of `data`; returns the error that stopped it.
    private static func write(_ data: Data, to fd: Int32) -> Int32? {
        data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                #if canImport(Darwin)
                let n = Darwin.write(fd, bytes.baseAddress! + done, bytes.count - done)
                #else
                let n = Glibc.write(fd, bytes.baseAddress! + done, bytes.count - done)
                #endif
                if n < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                done += n
            }
            return nil
        }
    }
}

/// The files the daemon is writing in folders that aren't its own (`/etc` on Linux). Each temporary file's path is
/// recorded in the store before the file is made, under the same random number as its name, so one that a killed daemon
/// left is known for the daemon's own, whatever it holds. `corn-control-release.sh` reads the records too.
public struct UnfinishedFiles: Hashable, Sendable {
    public let directory: URL

    public init(store: URL) { directory = store.appendingPathComponent("unfinished", isDirectory: true) }

    /// Replaces the file at `url` with `data`.
    public func replace(_ url: URL, with data: Data, mode: Int) throws {
        let id = UUID()
        let name = NewFile.temporaryName(id)
        let record = directory.appendingPathComponent(id.uuidString)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(name).path
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try AtomicFile.write(Data(temporary.utf8), to: record, mode: 0o600)
        defer {
            // One that couldn't be removed stays on record.
            var info = stat()
            if lstat(temporary, &info) != 0 { try? FileManager.default.removeItem(at: record) }
            rmdir(directory.path)
        }
        try NewFile.replace(url.path, with: data, mode: mode, temporary: name)
    }

    /// Removes what a daemon that was killed left. Only before the first write: a record may be one in progress.
    /// Returns the files that stay because they can't be told to be the daemon's, or can't be removed.
    public func removeLeft() -> [String] {
        var stay: [String] = []
        defer { rmdir(directory.path) }
        for id in ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted() {
            let record = directory.appendingPathComponent(id)
            // Anything else here is a record that was itself being written; no file was made for it yet.
            guard let uuid = UUID(uuidString: id) else { try? FileManager.default.removeItem(at: record); continue }
            guard let path = try? String(contentsOf: record, encoding: .utf8) else { stay.append(record.path); continue }
            guard path.hasPrefix("/"), (path as NSString).lastPathComponent == NewFile.temporaryName(uuid) else { stay.append(path); continue }
            var info = stat()
            if lstat(path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), unlink(path) == 0 else { stay.append(path); continue }
            }
            try? FileManager.default.removeItem(at: record)
        }
        return stay
    }
}
