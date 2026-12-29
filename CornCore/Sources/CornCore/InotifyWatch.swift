#if os(Linux)
import Foundation

/// File-system events on a folder and on the path to it, through inotify: the folder's own contents (a file
/// replaced, written, removed) and, in each folder above it, the entry that leads to it (renamed, replaced or
/// removed, as when a whole bundle is swapped). Other activity in those parent folders is not an event.
/// `onEvent` runs on `queue` once per burst of events, `latency` seconds after the first of them (a rename
/// arrives as several events, and the replacement is read once it is all in place, as the file-system events on
/// macOS are coalesced); it only ever starts a check.
///
/// After a whole folder is swapped the watch stays on the folder that was moved away; it doesn't follow the new
/// one. That is enough for its one user, `BinaryWatcher`: the swap itself is an event on the path, the check it
/// starts reads a different executable and the exit follows; and if the daemon stays (a save failed), the
/// watcher's poll every `BinaryWatch.interval` seconds still reads the new folder's executable.
final class InotifyWatch: @unchecked Sendable {
    /// How long a burst of events is collected before `onEvent` runs.
    static let latency: TimeInterval = 0.2

    private let source: DispatchSourceRead
    /// For each watch above the folder, the name of the entry in it that leads to the folder.
    private let childOf: [Int32: String]
    private let folderWatch: Int32
    /// Whether a burst is being collected; read and written on the queue only.
    private var collecting = false

    /// Events in the watched folder itself.
    private static let inFolder = UInt32(IN_CREATE | IN_DELETE | IN_MODIFY | IN_ATTRIB | IN_CLOSE_WRITE | IN_MOVED_FROM
        | IN_MOVED_TO | IN_DELETE_SELF | IN_MOVE_SELF)
    /// Events in a folder above it: only what can move or remove the path to the watched one.
    private static let inParent = UInt32(IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO)

    /// `nil` when inotify can't be set up (no descriptors, no watch on the folder): the caller polls as before.
    init?(folder: String, queue: DispatchQueue, onEvent: @escaping @Sendable () -> Void) {
        let fd = inotify_init1(Int32(IN_NONBLOCK | IN_CLOEXEC))
        guard fd >= 0 else { return nil }
        let watch = inotify_add_watch(fd, folder, Self.inFolder)
        guard watch >= 0 else {
            close(fd)
            return nil
        }
        folderWatch = watch
        var children: [Int32: String] = [:]
        var child = folder
        while true {
            let parent = (child as NSString).deletingLastPathComponent
            if parent.isEmpty || parent == child { break }
            let wd = inotify_add_watch(fd, parent, Self.inParent)
            if wd >= 0 { children[wd] = (child as NSString).lastPathComponent }
            child = parent
        }
        childOf = children
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, Self.drain(fd, folderWatch: folderWatch, childOf: childOf), !collecting else { return }
            collecting = true
            queue.asyncAfter(deadline: .now() + Self.latency) { [weak self] in
                self?.collecting = false
                onEvent()
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    deinit { source.cancel() }

    /// Reads what is waiting; true when any of it concerns the folder or the path to it.
    private static func drain(_ fd: Int32, folderWatch: Int32, childOf: [Int32: String]) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 8192)
        var relevant = false
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { return relevant }
            var offset = 0
            while offset + MemoryLayout<inotify_event>.size <= n {
                let event = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: inotify_event.self) }
                let nameLength = Int(event.len)
                if event.wd == folderWatch {
                    relevant = true
                } else if let child = childOf[event.wd], nameLength > 0 {
                    let start = offset + MemoryLayout<inotify_event>.size
                    let name = buffer[start ..< start + nameLength].prefix { $0 != 0 }
                    if String(decoding: name, as: UTF8.self) == child { relevant = true }
                }
                offset += MemoryLayout<inotify_event>.size + nameLength
            }
        }
    }
}
#endif
