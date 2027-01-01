import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// A top-level window as the compositor lists it.
public struct CompositorWindow: Hashable, Sendable {
    /// The compositor's handle of the window (Hyprland: `0x…`).
    public var address: String
    public var pid: Int32
    public var className: String
    public var title: String

    public init(address: String, pid: Int32, className: String, title: String) {
        self.address = address
        self.pid = pid
        self.className = className
        self.title = title
    }
}

/// What the agent asks of the compositor: which window has focus, which windows a process has, and a key press
/// sent to one exact window. Hyprland is the one there is; another compositor gets its own type.
public protocol Compositor: Sendable {
    var name: String { get }
    func activeWindow() throws -> CompositorWindow?
    func windows() throws -> [CompositorWindow]
    /// Sends `mods`+`key` (Hyprland's names, e.g. `CTRL`, `W`) to the window at `address` only.
    func sendShortcut(_ mods: String, _ key: String, to address: String) throws
}

/// What the compositor's event stream says, as far as the agent cares.
public enum CompositorEvent: Hashable, Sendable {
    /// Another window got focus (`nil` address: none).
    case focus(address: String?)
    /// A window's title changed (a tab switch or a page load).
    case title(address: String)
    case opened(address: String)
    case closed(address: String)
}

/// Hyprland's sockets (`$XDG_RUNTIME_DIR/hypr/<instance>/`): `.socket.sock` answers one request per connection,
/// `.socket2.sock` streams events, one line each.
public enum Hyprland {
    /// The event a line of `.socket2.sock` carries, `nil` for events the agent ignores.
    public static func event(_ line: Substring) -> CompositorEvent? {
        guard let sep = line.range(of: ">>") else { return nil }
        let name = line[..<sep.lowerBound]
        let data = line[sep.upperBound...]
        let first = data.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        switch name {
        case "activewindowv2": return .focus(address: first.isEmpty || first == "," ? nil : address(first))
        case "windowtitlev2": return first.isEmpty ? nil : .title(address: address(first))
        case "openwindow": return first.isEmpty ? nil : .opened(address: address(first))
        case "closewindow": return first.isEmpty ? nil : .closed(address: address(first))
        default: return nil
        }
    }

    /// The requests that send `mods`+`key` to the window at `address`: Lua's `hl.dsp.send_shortcut`, then the
    /// classic `sendshortcut` dispatcher. Only a plain address (`0x` and hex digits) is put into them.
    public static func shortcutRequests(_ mods: String, _ key: String, to address: String) -> [String] {
        let plain = { (s: String, extra: String) in !s.isEmpty && s.allSatisfy { $0.isLetter || $0.isNumber || extra.contains($0) } }
        guard address.hasPrefix("0x"), address.count > 2, address.dropFirst(2).allSatisfy(\.isHexDigit), plain(mods, "_ "), plain(key, "_") else { return [] }
        return ["dispatch hl.dsp.send_shortcut({mods=\"\(mods)\", key=\"\(key)\", window=\"address:\(address)\"})",
                "dispatch sendshortcut \(mods),\(key),address:\(address)"]
    }

    /// The requests that set `key` to `value` in Hyprland's environment: Lua's `hl.env`, then the classic keyword.
    /// Only names and values of plain characters are put into them.
    public static func environmentRequests(_ key: String, _ value: String) -> [String] {
        guard !key.isEmpty, key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }),
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_-.:/=".contains($0)) }) else { return [] }
        return ["eval hl.env(\"\(key)\", \"\(value)\")", "keyword env \(key),\(value)"]
    }

    /// Hyprland's events name a window without `0x`, its JSON with it.
    public static func address(_ s: String) -> String { s.hasPrefix("0x") ? s : "0x" + s }

    /// One window of `j/activewindow` or `j/clients`; `nil` for `{}` (no window) or anything without a pid.
    public static func window(_ json: Any) -> CompositorWindow? {
        guard let d = json as? [String: Any], let address = d["address"] as? String, !address.isEmpty,
              let pid = (d["pid"] as? NSNumber)?.int32Value, pid > 0 else { return nil }
        return CompositorWindow(address: address, pid: pid, className: d["class"] as? String ?? "", title: d["title"] as? String ?? "")
    }

    /// The windows of a `j/clients` reply.
    public static func windows(_ data: Data) throws -> [CompositorWindow] {
        guard let list = try JSONSerialization.jsonObject(with: data) as? [Any] else { throw HyprlandError("j/clients is not a list") }
        return list.compactMap(window)
    }

    /// The instance folder to talk to: the one `signature` names while its socket is there, else the newest one
    /// with a socket (Hyprland restarted under a new signature), `nil` when there is none.
    public static func instance(runtime: String, signature: String?, list: (String) -> [String], modified: (String) -> Date?,
                                exists: (String) -> Bool) -> String? {
        let base = runtime + "/hypr"
        if let signature, !signature.isEmpty, exists("\(base)/\(signature)/.socket.sock") { return "\(base)/\(signature)" }
        let live = list(base).map { "\(base)/\($0)" }.filter { exists($0 + "/.socket.sock") }
        return live.max { (modified($0) ?? .distantPast) < (modified($1) ?? .distantPast) }
    }
}

public struct HyprlandError: Error, CustomStringConvertible {
    public var description: String
    /// Hyprland answered and refused: asking again won't change that, unlike after no answer.
    public var refused: Bool
    public init(_ description: String, refused: Bool = false) {
        self.description = description
        self.refused = refused
    }
}

/// Gives a compositor's instance environment variables once, and again to the next instance. One that doesn't answer
/// (Hyprland is busy while the session starts) is asked again at the next `give`; one that refuses isn't.
public struct EnvironmentGift {
    private var settled: String?
    private var logged: String?

    public init() {}

    /// Tries it where it is due. Returns the line to log: that it is done, or why not, each reason once in a row.
    public mutating func give(_ variables: KeyValuePairs<String, String>, to compositor: HyprlandSockets) -> String? {
        guard let folder = compositor.folder(), folder != settled else { return nil }
        do {
            try compositor.setEnvironment(variables)
            settled = folder
            logged = nil
            let list = variables.map { "\($0.key)=\($0.value)" }.joined(separator: " and ")
            return "\(compositor.name) starts programs with \(list) from now on"
        } catch {
            let refused = (error as? HyprlandError)?.refused == true
            if refused { settled = folder }
            let line = "can't give \(compositor.name) the accessibility settings\(refused ? "" : " yet"): \(error)"
            defer { logged = line }
            return line == logged ? nil : line
        }
    }
}

/// Hyprland through its sockets: no `hyprctl` process, a connection per request, each bounded by `timeout`. The
/// instance is looked up again for every request, so a restarted Hyprland is found under its new signature.
public final class HyprlandSockets: Compositor, @unchecked Sendable {
    public let name = "Hyprland"
    private let runtime: String
    private let signature: String?
    public var timeout: TimeInterval = 1

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        runtime = environment["XDG_RUNTIME_DIR"] ?? "/run/user/\(getuid())"
        signature = environment["HYPRLAND_INSTANCE_SIGNATURE"]
    }

    /// The instance folder in use now, `nil` without a running Hyprland.
    public func folder() -> String? {
        let fm = FileManager.default
        return Hyprland.instance(runtime: runtime, signature: signature,
                                 list: { (try? fm.contentsOfDirectory(atPath: $0)) ?? [] },
                                 modified: { (try? fm.attributesOfItem(atPath: $0))?[.modificationDate] as? Date },
                                 exists: { fm.fileExists(atPath: $0) })
    }

    /// Whether a Hyprland instance answers.
    public var available: Bool { (try? request("j/version")) != nil }

    public func activeWindow() throws -> CompositorWindow? {
        Hyprland.window(try JSONSerialization.jsonObject(with: try request("j/activewindow")))
    }

    public func windows() throws -> [CompositorWindow] { try Hyprland.windows(try request("j/clients")) }

    public func sendShortcut(_ mods: String, _ key: String, to address: String) throws {
        // A Lua configuration (Hyprland 0.55 and later) takes only its own dispatcher calls, a hyprland.conf only the
        // classic form: the Lua form first, the classic one when Hyprland doesn't take it.
        var replies: [String] = []
        for dispatch in Hyprland.shortcutRequests(mods, key, to: address) {
            let reply = String(decoding: try request(dispatch), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if reply == "ok" { return }
            replies.append(reply)
        }
        throw HyprlandError("sendshortcut: \(replies.joined(separator: " / "))")
    }

    /// Sets environment variables in Hyprland itself, so the programs it starts from now on (a browser from a
    /// keybinding or a launcher) get them: Lua's `hl.env`, else the classic `env` keyword.
    public func setEnvironment(_ variables: KeyValuePairs<String, String>) throws {
        for (key, value) in variables {
            var replies: [String] = []
            for r in Hyprland.environmentRequests(key, value) {
                let reply = String(decoding: try request(r), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if reply == "ok" { break }
                replies.append(reply)
            }
            if replies.count == 2 { throw HyprlandError("env \(key): \(replies.joined(separator: " / "))", refused: true) }
        }
    }

    /// Sends one request on `.socket.sock` and reads the reply to the end.
    func request(_ text: String) throws -> Data {
        guard let folder = folder() else { throw HyprlandError("no Hyprland instance in \(runtime)/hypr") }
        let fd = try Self.connect(folder + "/.socket.sock", timeout: timeout)
        defer { close(fd) }
        let bytes = Array(text.utf8)
        guard write(fd, bytes, bytes.count) == bytes.count else { throw HyprlandError("can't write to Hyprland") }
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n > 0 { out.append(contentsOf: chunk[0 ..< n]); continue }
            if n == 0 { break }
            if errno == EINTR { continue }
            throw HyprlandError(errno == EAGAIN || errno == EWOULDBLOCK ? "no answer from Hyprland within \(timeout) s" : "read failed")
        }
        return out
    }

    /// A connected Unix socket with send and receive timeouts.
    static func connect(_ path: String, timeout: TimeInterval) throws -> Int32 {
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        guard fd >= 0 else { throw HyprlandError("no socket") }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int((timeout - floor(timeout)) * 1e6))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); throw HyprlandError("socket path too long") }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glibc.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else { close(fd); throw HyprlandError("can't connect to \(path)") }
        return fd
    }

    /// Streams the events of `.socket2.sock` to `handler` on a thread of its own, connecting again (to a new
    /// instance after a restart) whenever the stream ends.
    public func watch(_ handler: @escaping @Sendable (CompositorEvent) -> Void) {
        let thread = Thread { [self] in
            while true {
                if let folder = folder(), let fd = try? Self.connect(folder + "/.socket2.sock", timeout: 0) {
                    var pending = Data()
                    var chunk = [UInt8](repeating: 0, count: 16384)
                    while true {
                        let n = read(fd, &chunk, chunk.count)
                        if n < 0, errno == EINTR { continue }
                        guard n > 0 else { break }
                        pending.append(contentsOf: chunk[0 ..< n])
                        while let nl = pending.firstIndex(of: 10) {
                            let line = String(decoding: pending[pending.startIndex ..< nl], as: UTF8.self)
                            pending.removeSubrange(pending.startIndex ... nl)
                            if let event = Hyprland.event(line[...]) { handler(event) }
                        }
                    }
                    close(fd)
                    handler(.focus(address: nil))
                }
                Thread.sleep(forTimeInterval: 1)
            }
        }
        thread.name = "hyprland-events"
        thread.start()
    }
}
