import CornCore
import Foundation

/// Notification text made safe for any notification server: a block's name is the user's text and must not turn
/// into markup.
public enum NotificationText {
    /// The summary is plain text by the specification, but some servers still read markup in it: `<`, `>` and `&`
    /// become look-alikes there.
    public static func title(_ s: String) -> String {
        String(s.map { c -> Character in
            switch c {
            case "<": "‹"
            case ">": "›"
            case "&": "＆"
            default: c
            }
        })
    }

    /// The body, escaped when the server reads markup in it (its capability `body-markup`), else as it is.
    public static func body(_ s: String, markup: Bool) -> String {
        guard markup else { return s }
        var out = ""
        for c in s {
            switch c {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default: out.append(c)
            }
        }
        return out
    }
}

/// Posts a desktop notification (`DesktopNotifications`; tests use a fake).
public protocol NotificationPoster: AnyObject, Sendable {
    /// Posts `title` and `body` without blocking the caller; `done` gets, on some other queue, the server's ID for
    /// the notification or why it wasn't taken.
    func post(title: String, body: String, done: @escaping @Sendable (Result<UInt32, Error>) -> Void)
}

/// Notifications through `org.freedesktop.Notifications` on the session bus, on a queue of their own, each post
/// bounded by `limit` seconds (connecting included), so a missing or hung notification server never holds up
/// enforcement. The connection is kept and made again after a failure.
public final class DesktopNotifications: NotificationPoster, @unchecked Sendable {
    private let queue = DispatchQueue(label: "pl.mateusz.corncontrol.agent.notifications")
    private let open: (Date) throws -> DBusLink
    /// Touched on `queue` only.
    private var bus: DBusLink?
    private var markup: Bool?
    public static let limit: TimeInterval = 2
    var limit = DesktopNotifications.limit
    public static let appName = "CornControl"

    public init(open: @escaping (Date) throws -> DBusLink = { try DBusConnection.open(address: DBusConnection.sessionAddress(), until: $0) }) {
        self.open = open
    }

    public func post(title: String, body: String, done: @escaping @Sendable (Result<UInt32, Error>) -> Void) {
        queue.async { [self] in done(Result { try postNow(title: title, body: body) }) }
    }

    /// One post, on `queue`.
    func postNow(title: String, body: String) throws -> UInt32 {
        let deadline = Date().addingTimeInterval(limit)
        do {
            let bus = try self.bus.flatMap { $0.connected ? $0 : nil } ?? open(deadline)
            if self.bus !== bus { markup = nil }
            self.bus = bus
            if markup == nil {
                let capabilities = try bus.call("org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications",
                                                "GetCapabilities", [], timeout: try AccessibilityBus.left(deadline))
                markup = (capabilities.first?.items ?? []).contains { $0.string == "body-markup" }
            }
            let reply = try bus.call("org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "Notify",
                                     [.string(Self.appName), .uint32(0), .string(""), .string(NotificationText.title(title)),
                                      .string(NotificationText.body(body, markup: markup ?? false)), .strings([]), .emptyDictionary("{sv}"), .int32(-1)],
                                     timeout: try AccessibilityBus.left(deadline))
            guard let id = reply.first?.uint32 else { throw DBusFailure.rejected("Notify gave no ID") }
            return id
        } catch {
            // Asked anew next time: the server may have gone or another taken its place.
            markup = nil
            if case DBusFailure.timedOut = error { bus = nil }
            throw error
        }
    }
}

/// What the agent closed and why, as notifications: a tab, a browser whose blocked page wouldn't go, a browser it
/// can't read. They name the block and at most the page's domain (as macOS's block page does), never its address.
public enum CloseNotice {
    /// The domain of a logged page (`host/path`, maybe with a scheme).
    static func domain(_ page: String) -> String {
        let rest = page.range(of: "://").map { String(page[$0.upperBound...]) } ?? page
        return String(rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" })
    }

    public static func tab(browser: String, page: String, block: String) -> Notice {
        let domain = domain(page)
        return Notice(key: "tab/\(browser)/\(domain)/\(block)", title: "\(block) closed a tab",
                      body: "\(domain) is blocked by \(block): its tab in \(browser) was closed.")
    }

    public static func browserClosed(browser: String, page: String, block: String) -> Notice {
        let domain = domain(page)
        return Notice(key: "page/\(browser)/\(domain)/\(block)", title: "\(block) closed \(browser)",
                      body: "\(domain) is blocked by \(block), and its tab couldn't be closed, so \(browser) was.")
    }

    /// A browser closed because no read can see its pages while `block` needs to (`EffectivePolicy.urlVisibilityBlock`),
    /// with what to do when it was started without the accessibility settings (`missing`).
    public static func unreadable(browser: String, block: String, missing: String?, engine: LinuxBrowserEngine?) -> Notice {
        var body = "\(block) has paths or exceptions, and the pages \(browser) shows can't be read, so it was closed."
        if let missing {
            let how = engine == .chromium ? "Start it with --force-renderer-accessibility (see Linux/README.md)."
                : "Start it again from the desktop: programs started there get the settings now."
            body += " This browser was started without accessibility settings (\(missing)). " + how
        }
        return Notice(key: "unreadable/\(browser)/\(block)/\(missing ?? "")", title: "\(block) closed \(browser)", body: body)
    }
}

/// Limits repeats of close notices, so a page that opens itself again doesn't flood: one notice per key every
/// `repeatAfter` seconds, and at most `perMinute` of all of them in a minute.
public struct CloseNoticeLimit: Sendable {
    public static let repeatAfter: TimeInterval = 600
    public static let perMinute = 5
    private var last: [String: Date] = [:]
    private var recent: [Date] = []

    public init() {}

    /// Whether the notice with `key` may be posted at `now`; counted when it may.
    public mutating func allow(_ key: String, at now: Date) -> Bool {
        last = last.filter { abs(now.timeIntervalSince($0.value)) < Self.repeatAfter }
        recent = recent.filter { abs(now.timeIntervalSince($0)) < 60 }
        guard last[key] == nil, recent.count < Self.perMinute else { return false }
        last[key] = now
        recent.append(now)
        return true
    }
}

/// The agent's notifications: block notices as on macOS (`NoticePlanner`; a notice counts as posted, and is saved
/// to `file`, only once the server took it, so neither a restart nor a refusal loses or repeats one) and what the
/// agent closed (`CloseNotice`, limited by `CloseNoticeLimit`, not retried). Used from one queue (the agent's main
/// queue); `hop` brings the poster's answers back to it.
public final class AgentNotices: @unchecked Sendable {
    public let file: URL
    private var planner: NoticePlanner
    private let poster: NotificationPoster
    private let log: (String) -> Void
    private let hop: (@escaping () -> Void) -> Void
    private var limit = CloseNoticeLimit()
    /// Posts refused in a row (no notification server): logged once; when the server takes one again, every refused
    /// notice that still applies is tried at once (as macOS does when the permission changes).
    private var refusedInARow = 0

    public var lead: TimeInterval { planner.lead }
    public var posted: [String: Date] { planner.posted }

    public init(file: URL, leadMinutes: Int, poster: NotificationPoster, log: @escaping (String) -> Void,
                hop: @escaping (@escaping () -> Void) -> Void) {
        self.file = file
        self.poster = poster
        self.log = log
        self.hop = hop
        planner = NoticePlanner(leadMinutes: leadMinutes, posted: Self.load(file, log: log))
    }

    /// Posts the block notices due under `policy`.
    public func post(policy: EffectivePolicy, clock: WeekClock, now: Date) {
        for notice in planner.due(policy: policy, clock: clock) {
            let refusals = planner.refusals(of: notice.key)
            log("notice \(refusals > 0 ? "retried after \(refusals) refusal\(refusals == 1 ? "" : "s")" : "due"): \(notice.title) (\(notice.key))")
            poster.post(title: notice.title, body: notice.body) { [self] result in
                hop { [self] in
                    switch result {
                    case let .success(id):
                        planner.delivered(notice.key, at: now)
                        Self.save(planner.posted, to: file, log: log)
                        log("notification \(notice.key) posted (\(id)): \(notice.title)")
                        answered(at: now)
                    case let .failure(error):
                        planner.refused(notice.key, handedOut: policy.at, at: now)
                        refused(notice.key, error)
                    }
                }
            }
        }
    }

    /// Tells the user what the agent closed and why, unless `CloseNoticeLimit` holds it back.
    public func close(_ notice: Notice, now: Date) {
        guard limit.allow(notice.key, at: now) else { return }
        poster.post(title: notice.title, body: notice.body) { [self] result in
            hop { [self] in
                switch result {
                case let .success(id):
                    log("notification \(notice.key) posted (\(id)): \(notice.title)")
                    answered(at: now)
                case let .failure(error):
                    refused(notice.key, error)
                }
            }
        }
    }

    private func answered(at now: Date) {
        guard refusedInARow > 0 else { return }
        refusedInARow = 0
        log("the notification server takes notifications again: retrying refused notices")
        planner.permissionChanged(at: now)
    }

    private func refused(_ key: String, _ error: Error) {
        refusedInARow += 1
        if refusedInARow == 1 { log("notification \(key) not posted, retried later: \(error)") }
    }

    /// `$XDG_STATE_HOME/corn-control/notices.json` (`~/.local/state/…`), or `notices.json` in the dev directory.
    public static func file(devDirectory: URL?, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let devDirectory { return devDirectory.appendingPathComponent("notices.json") }
        let state = environment["XDG_STATE_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
            ?? (environment["HOME"] ?? NSHomeDirectory()) + "/.local/state"
        return URL(fileURLWithPath: state).appendingPathComponent("corn-control/notices.json")
    }

    static func load(_ url: URL, log: (String) -> Void) -> [String: Date] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        do {
            return try JSONDecoder().decode([String: Date].self, from: data)
        } catch {
            log("can't read \(url.path), starting without posted notices: \(error)")
            return [:]
        }
    }

    static func save(_ posted: [String: Date], to url: URL, log: (String) -> Void) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(posted).write(to: url, options: .atomic)
        } catch {
            log("can't save posted notices to \(url.path): \(error)")
        }
    }
}
