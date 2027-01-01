import Foundation

/// The configuration as a JSON file, for moving it to another computer (`cornctl export`, `cornctl import`, the Linux
/// window's import). It holds what the user set up and nothing of this computer's state: no statistics, no used
/// allowance, no unlocks and no pending unlock text. A lock is only settings (its kind, length or wait, and its
/// window), so there is nothing secret in one to leave out.
public enum ConfigurationFile {
    /// Files over this size aren't read: the daemon takes no larger message anyway.
    public static let maxSize = 8 << 20

    /// Why a file isn't a configuration, in words for the user.
    public struct Problem: Error, Equatable, CustomStringConvertible, Sendable {
        public var description: String
        public init(_ description: String) { self.description = description }
    }

    /// The file's contents: readable, and the same for the same configuration.
    public static func encode(_ configuration: Configuration) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try e.encode(configuration)
        data.append(0x0A)
        return data
    }

    /// The configuration a file holds.
    public static func decode(_ data: Data) throws(Problem) -> Configuration {
        do {
            return try JSONDecoder().decode(Configuration.self, from: data)
        } catch let error as DecodingError {
            throw Problem(describe(error))
        } catch {
            throw Problem("\(error)")
        }
    }

    /// The configuration in the file at `path`, for a file the user picked: only a regular file up to `maxSize` is read.
    public static func read(_ path: String) throws(Problem) -> Configuration {
        let attributes = try? FileManager.default.attributesOfItem(atPath: URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
        guard let attributes else { throw Problem("it can't be read") }
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw Problem("it isn't a file") }
        if let size = (attributes[.size] as? NSNumber)?.intValue, size > maxSize {
            throw Problem("it is too large (\(size >> 20) MB; a configuration has at most \(maxSize >> 20) MB)")
        }
        guard let data = FileManager.default.contents(atPath: path) else { throw Problem("it can't be read") }
        do { return try decode(data) } catch { throw Problem("it isn't a corn-control configuration: \(error)") }
    }

    /// What a daemon's state exports, or why there is nothing to export.
    public static func exported(_ state: DaemonState) throws(Problem) -> Configuration {
        if state.isTombstone { throw Problem("corn-control is uninstalled: there is no configuration to export") }
        return state.configuration
    }

    /// The filters with a list address that holds a user name or password; the file holds the address as it is, since
    /// the list can't be fetched without them.
    public static func filtersWithSignIn(_ configuration: Configuration) -> [String] {
        configuration.filters.filter { f in
            f.sources.contains { s in URL(string: s.url).map { $0.user != nil || $0.password != nil } ?? false }
        }.map(\.name)
    }

    /// "blocks.2.lock: …" instead of Swift's dump of the error.
    private static func describe(_ error: DecodingError) -> String {
        func at(_ context: DecodingError.Context, _ last: (any CodingKey)? = nil) -> String {
            let path = (context.codingPath + (last.map { [$0] } ?? []))
                .map { $0.intValue.map { String($0 + 1) } ?? $0.stringValue }.joined(separator: " › ")
            return path.isEmpty ? "" : "\(path): "
        }
        switch error {
        case let .keyNotFound(key, context): return "\(at(context, key))missing"
        case let .valueNotFound(_, context): return "\(at(context))empty"
        case let .typeMismatch(_, context), let .dataCorrupted(context): return "\(at(context))\(context.debugDescription)"
        @unknown default: return "\(error)"
        }
    }
}
