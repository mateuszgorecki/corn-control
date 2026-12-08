import Foundation

/// `corn-controld`'s command line.
///
///     corn-controld                      production
///     corn-controld --dev DIR [switches] dev launcher (DevLauncher)
///     corn-controld --dev-serve DIR [switches]  the daemon the launcher's launchd job starts
///
/// Switches: `--no-backstop` (no process backstop); Debug builds only: `--cooldown SECONDS` (how long a
/// loosening filter change waits) and `--system` (root test mode: the real resolver, pf and DNS settings,
/// under test names, with the store in DIR) and `--watch-binary` (exit when the executable on disk is replaced, as
/// the production daemon does after an update; the launcher's job then has KeepAlive) and `--guard-delay SECONDS`
/// (every resolver guard pass holds the guard's queue this long and logs its start and end, so a test sees an
/// update exit wait for the pass in flight).
public struct DaemonArguments: Equatable, Sendable {
    public enum Mode: Equatable, Sendable {
        case production
        case devLauncher(directory: String)
        case devServe(directory: String)
    }

    public var mode: Mode
    public var backstop = true
    public var cooldown: TimeInterval?
    public var system = false
    /// Exit for a replaced executable (always on in production).
    public var watchBinary = false
    /// How long every resolver guard pass holds the guard's queue (a test switch); `nil` for no hold.
    public var guardDelay: TimeInterval?

    public static let usage = "usage: corn-controld [--dev DIR [--no-backstop] [--cooldown SECONDS] [--system] [--watch-binary] [--guard-delay SECONDS]]"

    public struct Failure: Error, CustomStringConvertible {
        public var description: String
    }

    /// Parses `args` (without the program name); `debug` tells whether this is a Debug build.
    public static func parse(_ args: [String], debug: Bool) throws -> DaemonArguments {
        guard let first = args.first else { return DaemonArguments(mode: .production) }
        guard args.count >= 2, first == "--dev" || first == "--dev-serve" else { throw Failure(description: usage) }
        var out = DaemonArguments(mode: first == "--dev" ? .devLauncher(directory: args[1]) : .devServe(directory: args[1]))
        var rest = args.dropFirst(2)
        while let a = rest.popFirst() {
            switch a {
            case "--no-backstop":
                out.backstop = false
            case "--cooldown":
                guard debug else { throw Failure(description: "--cooldown is only available in Debug builds") }
                guard let v = rest.popFirst(), let s = TimeInterval(v), s >= 0, s.isFinite else {
                    throw Failure(description: "--cooldown needs a number of seconds")
                }
                out.cooldown = s
            case "--system":
                guard debug else { throw Failure(description: "--system is only available in Debug builds") }
                out.system = true
            case "--watch-binary":
                guard debug else { throw Failure(description: "--watch-binary is only available in Debug builds") }
                out.watchBinary = true
            case "--guard-delay":
                guard debug else { throw Failure(description: "--guard-delay is only available in Debug builds") }
                guard let v = rest.popFirst(), let s = TimeInterval(v), s > 0, s.isFinite else {
                    throw Failure(description: "--guard-delay needs a positive number of seconds")
                }
                out.guardDelay = s
            default:
                throw Failure(description: usage)
            }
        }
        return out
    }

    /// The switches the dev launcher passes on to the daemon it starts.
    public var switches: [String] {
        (backstop ? [] : ["--no-backstop"]) + (cooldown.map { ["--cooldown", String($0)] } ?? []) + (system ? ["--system"] : [])
            + (watchBinary ? ["--watch-binary"] : []) + (guardDelay.map { ["--guard-delay", String($0)] } ?? [])
    }
}
