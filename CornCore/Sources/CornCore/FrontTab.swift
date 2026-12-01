import Foundation

/// An Apple Event error a browser answered with (or the event manager gave instead of an answer).
public struct EventError: Error, Hashable, Sendable, CustomStringConvertible {
    public var number: Int
    public var message: String

    public init(number: Int, message: String) {
        self.number = number
        self.message = message
    }

    public var description: String { "\(message) (\(number))" }

    /// A `TabFailure` for errors that say the browser can't be reached (denied, timed out, gone), else
    /// this error: the browser answered but rejected the request.
    public var failure: Error {
        switch number {
        case Self.notPermitted: TabFailure.denied(description)
        case Self.timedOut: TabFailure.timedOut(description)
        case Self.noSuchProcess: TabFailure.gone(description)
        default: self
        }
    }

    /// Whether the browser said the object asked for doesn't exist (errAENoSuchObject, errAEIllegalIndex).
    public var isNoSuchObject: Bool { number == Self.noSuchObject || number == Self.illegalIndex }

    /// errAEEventNotPermitted: the user denied Automation for this browser.
    public static let notPermitted = -1743
    /// errAETimeout
    public static let timedOut = -1712
    /// procNotFound: the process quit.
    public static let noSuchProcess = -600
    /// errAENoSuchObject: e.g. `window 1` when the browser has no window.
    public static let noSuchObject = -1728
    /// errAEIllegalIndex: an index past the last element.
    public static let illegalIndex = -1719
}

/// The Apple Event reads tier 1 makes of a browser's front tab. Each call throws `TabFailure` when the
/// browser can't be reached, or another error (usually `EventError`) when it rejected the request.
public protocol FrontTabSource {
    /// `URL of <visible tab> of window 1`; `nil` for a tab without a URL.
    func frontURL() throws -> String?
    /// How many windows the browser has.
    func windowCount() throws -> Int
    /// Whether `<visible tab> of window 1` names a tab.
    func frontTabExists() throws -> Bool
}

/// Reads the front tab for metering and redirects, failing closed.
public enum FrontTab {
    /// The front tab's URL (`.present`), a positively confirmed empty front (`.absent`: no window, or a
    /// front tab without a URL), or `.unreadable` for every other rejection. `TabFailure` is rethrown.
    /// A rejected read is never taken as an empty tab: a browser that keeps refusing the URL getter
    /// leaves the tab unreadable, so it can't hide what it shows from the allowance meter.
    public static func read(_ source: FrontTabSource) throws -> TabReading {
        do {
            return try source.frontURL().map(TabReading.present) ?? .absent
        } catch let failure as TabFailure {
            throw failure
        } catch let error as EventError where error.isNoSuchObject {
            return try confirmedEmpty(source) ? .absent : .unreadable
        } catch {
            return .unreadable
        }
    }

    /// After a "no such object" answer: no window at all, or a front tab that exists but has no URL.
    private static func confirmedEmpty(_ source: FrontTabSource) throws -> Bool {
        do {
            if try source.windowCount() == 0 { return true }
            return try source.frontTabExists()
        } catch let failure as TabFailure {
            throw failure
        } catch {
            return false
        }
    }
}

/// What the agent last read of one browser's front tab, and when; the metering side of the
/// unreadable-tab rule.
public struct FrontTabRecord: Hashable, Sendable {
    /// A read older than this doesn't count (the browser stopped answering, or no tier reads it).
    public static let maxAge: TimeInterval = 3

    public private(set) var url: String?
    public private(set) var readAt: Date = .distantPast

    public init() {}

    /// Takes a scan's result: only a scan that read the front tab (or confirmed it empty) refreshes it.
    public mutating func record(read: Bool, url: String?, at date: Date) {
        guard read else { return }
        self.url = url
        readAt = date
    }

    /// The front tab for metering at `now` while `tier` is the browser's active tier: `.present`/`.absent`
    /// from a read at most `maxAge` old, else `.unreadable`. At tier 4 no tier reads the browser, so
    /// it is always `.unreadable`, whatever an earlier tier read.
    public func reading(at now: Date, tier: Tier) -> TabReading {
        guard tier != .close, now.timeIntervalSince(readAt) <= Self.maxAge, readAt <= now.addingTimeInterval(Self.maxAge)
        else { return .unreadable }
        return url.map(TabReading.present) ?? .absent
    }
}
