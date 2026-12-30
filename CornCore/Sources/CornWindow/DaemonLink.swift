import CornCore
import CornSocket
import Foundation

/// The window's launch arguments: `--dev DIR` reaches a dev daemon, as in `cornctl`.
public struct WindowArguments: Equatable, Sendable {
    public var dev: String?
    /// Arguments the window doesn't know.
    public var unknown: [String] = []

    public init(_ arguments: [String]) {
        var rest = Array(arguments.dropFirst())
        while !rest.isEmpty {
            let a = rest.removeFirst()
            if a == "--dev", !rest.isEmpty {
                dev = rest.removeFirst()
            } else if a.hasPrefix("--dev=") {
                dev = String(a.dropFirst(6))
            } else {
                unknown.append(a)
            }
        }
    }

    /// The daemon's socket.
    public var socket: String { dev.map { DaemonSocket.dev(directory: URL(fileURLWithPath: $0)) } ?? DaemonSocket.production }
}

/// Sends the window's requests to the daemon on a thread of their own, one at a time and in order, so the UI thread
/// never waits; each outcome is handed back through `deliver` (the GTK main loop's idle callback).
public final class DaemonLink: @unchecked Sendable {
    private let connection: any DaemonConnection
    private let queue = DispatchQueue(label: "pl.mateusz.corncontrol.window.link")
    private let deliver: @Sendable (@escaping @Sendable () -> Void) -> Void

    public init(connection: any DaemonConnection, deliver: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void) {
        self.connection = connection
        self.deliver = deliver
    }

    /// Sends `requests` in order (the next only when the one before was answered), then hands all outcomes to
    /// `then` through `deliver`. A connection failure ends the run: the rest isn't sent.
    public func send(_ requests: [DaemonRequest], then: @escaping @Sendable ([Outcome]) -> Void) {
        let connection = self.connection
        let deliver = self.deliver
        queue.async {
            var outcomes: [Outcome] = []
            for request in requests {
                do {
                    outcomes.append(.reply(try connection.send(request)))
                } catch {
                    outcomes.append(.unreachable(Self.describe(error)))
                    break
                }
            }
            let done = outcomes
            deliver { then(done) }
        }
    }

    /// Sends one request.
    public func send(_ request: DaemonRequest, then: @escaping @Sendable (Outcome) -> Void) {
        send([request]) { outcomes in then(outcomes.first ?? .unreachable("no answer")) }
    }

    static func describe(_ error: any Error) -> String {
        (error as? SocketError).map { "\($0)" } ?? "\(error)"
    }
}

/// When the window asks the daemon again: every `interval` seconds while a window is open, never two refreshes at
/// once, and right after a change (whose answer the refresh shows). Nothing polls while no window is open.
public struct RefreshPlan: Sendable {
    public var interval: TimeInterval = 2
    /// A refresh is on its way.
    public private(set) var inFlight = false
    /// A refresh was asked for while one was on its way: one more follows it.
    public private(set) var again = false
    /// A window is open.
    public var windowOpen = false

    public init() {}

    /// The timer fired or a change was answered: whether to start a refresh now.
    public mutating func want() -> Bool {
        guard windowOpen else { return false }
        if inFlight {
            again = true
            return false
        }
        inFlight = true
        return true
    }

    /// The refresh came back: whether to start another one now (one was asked for meanwhile).
    public mutating func finished() -> Bool {
        inFlight = false
        if again, windowOpen {
            again = false
            inFlight = true
            return true
        }
        again = false
        return false
    }

    /// The requests of one refresh.
    public static let requests: [DaemonRequest] = [.status, .snapshot]
}
