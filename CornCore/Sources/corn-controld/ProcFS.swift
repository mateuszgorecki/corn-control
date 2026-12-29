import CornCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// One line of `/proc/<pid>/stat`, the fields the daemon reads.
struct ProcStat: Equatable {
    var pid: Int32
    /// The process name (`comm`), which may hold spaces and parentheses.
    var name: String
    var ppid: Int32
    var session: Int32
    /// Start time in clock ticks after boot.
    var startTicks: UInt64
}

/// Running processes through `/proc`: works in a root daemon without a session, as libproc does on macOS.
/// `root` is `/proc` except in tests.
struct ProcFS {
    var root = "/proc"

    // MARK: Parsing (pure)

    /// Parses `/proc/<pid>/stat`. The name sits in parentheses and may itself hold `)` and spaces, so the fields
    /// after it are read from the last `)`.
    static func parseStat(_ text: String) -> ProcStat? {
        guard let open = text.firstIndex(of: "("), let close = text.lastIndex(of: ")"), open < close,
              let pid = Int32(text[..<open].trimmingCharacters(in: .whitespaces))
        else { return nil }
        let name = String(text[text.index(after: open) ..< close])
        let rest = text[text.index(after: close)...].split(separator: " ", omittingEmptySubsequences: true)
        // rest[0] is field 3 (state); ppid is field 4, session field 6, starttime field 22.
        guard rest.count > 19, let ppid = Int32(rest[1]), let session = Int32(rest[3]), let start = UInt64(rest[19])
        else { return nil }
        return ProcStat(pid: pid, name: name, ppid: ppid, session: session, startTicks: start)
    }

    /// The real and effective user IDs from `/proc/<pid>/status` (`Uid:` real, effective, saved, file system).
    static func parseUIDs(status: String) -> (real: UInt32, effective: UInt32)? {
        for line in status.split(separator: "\n") where line.hasPrefix("Uid:") {
            let ids = line.dropFirst(4).split(whereSeparator: { $0 == " " || $0 == "\t" }).compactMap { UInt32($0) }
            guard ids.count >= 2 else { return nil }
            return (ids[0], ids[1])
        }
        return nil
    }

    /// The executable's path from the `exe` link. When the file was deleted while the process runs (`unlinked`:
    /// the open file has no name left) the kernel adds ` (deleted)`; the path it had is kept, so deleting a copied
    /// binary after starting it doesn't take it out of a rule. A file that merely has that suffix in its name keeps it.
    static func executablePath(link: String, unlinked: Bool) -> String {
        let suffix = " (deleted)"
        guard unlinked, link.hasSuffix(suffix) else { return link }
        return String(link.dropLast(suffix.count))
    }

    /// `btime` (boot time, seconds since 1970) from `/proc/stat`.
    static func parseBootTime(_ text: String) -> UInt64? {
        for line in text.split(separator: "\n") where line.hasPrefix("btime ") {
            return UInt64(line.dropFirst(6).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    /// Start time in microseconds since 1970 from ticks after boot.
    static func started(ticks: UInt64, bootTime: UInt64, hz: UInt64) -> UInt64 {
        bootTime * 1_000_000 + ticks * 1_000_000 / max(hz, 1)
    }

    // MARK: Reading

    static let hz = UInt64(max(1, sysconf(Int32(_SC_CLK_TCK))))
    /// Read once: the boot time doesn't change while the daemon runs.
    static let bootTime = ProcFS.read("/proc/stat").flatMap(parseBootTime) ?? 0

    /// The whole text of a file read to its end (`/proc` files report no size). Opening a FIFO waits for a writer:
    /// callers outside `/proc` check that the file is a regular one first.
    static func read(_ path: String) -> String? {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var out: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Glibc.read(fd, &buffer, buffer.count)
            if n > 0 {
                out += buffer[..<n]
            } else if n == 0 {
                return String(decoding: out, as: UTF8.self)
            } else if errno != EINTR {
                return nil
            }
        }
    }

    static func readLink(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let n = readlink(path, &buffer, buffer.count - 1)
        guard n > 0 else { return nil }
        return String(decoding: buffer[..<n].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Every pid in `/proc`.
    func pids() -> [Int32] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).compactMap { Int32($0) }.filter { $0 > 0 }
    }

    func procStat(_ pid: Int32) -> ProcStat? { Self.read("\(root)/\(pid)/stat").flatMap(Self.parseStat) }

    /// The executable of `pid`, `nil` for a kernel thread or a process that is gone or can't be read.
    func executable(_ pid: Int32) -> String? {
        let link = "\(root)/\(pid)/exe"
        guard let target = Self.readLink(link) else { return nil }
        var st = Glibc.stat()
        let unlinked = fstatat(AT_FDCWD, link, &st, 0) == 0 && st.st_nlink == 0
        return Self.executablePath(link: target, unlinked: unlinked)
    }

    /// One process as it is now, `nil` when it is gone, a kernel thread, or can't be read.
    func entry(_ pid: Int32) -> ProcessEntry? {
        guard pid > 0, let first = procStat(pid), let path = executable(pid),
              let ids = Self.read("\(root)/\(pid)/status").flatMap(Self.parseUIDs(status:)),
              // Read again after the path: a pid reused in between is another process.
              let again = procStat(pid), again.startTicks == first.startTicks
        else { return nil }
        return ProcessEntry(pid: pid, uid: ids.real, euid: ids.effective,
                            started: Self.started(ticks: first.startTicks, bootTime: Self.bootTime, hz: Self.hz), path: path)
    }

    /// Every process that can be read.
    func all() -> [ProcessEntry] { pids().compactMap(entry) }
}
