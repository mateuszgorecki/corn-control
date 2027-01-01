import Foundation

/// The configuration as a JSON file, for moving it to another computer (`cornctl export`, `cornctl import`, the Linux
/// window's import). It holds what the user set up and nothing of this computer's state: no statistics, no used
/// allowance, no unlocks and no pending unlock text. A lock is only settings (its kind, length or wait, and its
/// window), so there is nothing secret in one to leave out. A filter's list address may hold a secret
/// (`filtersWithSignIn`): leaving it out would make a weaker filter, so an export stops instead, unless asked for it.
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

    /// What a daemon's state exports, or why it exports nothing. `withSignIns`: also list addresses with a sign-in.
    public static func exported(_ state: DaemonState, withSignIns: Bool = false) throws(Problem) -> Configuration {
        if state.isTombstone { throw Problem("corn-control is uninstalled: there is no configuration to export") }
        let names = filtersWithSignIn(state.configuration)
        if !withSignIns, !names.isEmpty {
            throw Problem("nothing was exported: a list address of \(names.joined(separator: ", ")) holds a sign-in (a user name, "
                          + "password, token or key). Add --with-sign-ins to export it too, and keep the file to yourself")
        }
        return state.configuration
    }

    /// The filters with a list address that holds a sign-in: a user name or password, or a parameter that by its name is
    /// a secret. One in the address's path can't be told from any other path.
    public static func filtersWithSignIn(_ configuration: Configuration) -> [String] {
        configuration.filters.filter { $0.sources.contains { holdsSignIn($0.url) } }.map(\.name)
    }

    /// Read from the text, so an address that `URL` doesn't take is looked at too.
    static func holdsSignIn(_ address: String) -> Bool {
        let rest = address.range(of: "//").map { address[$0.upperBound...] } ?? address[...]
        let host = rest.prefix { !"/?#".contains($0) }
        if let at = host.lastIndex(of: "@"), at != host.startIndex { return true }
        return rest.split(whereSeparator: { "?#&;".contains($0) }).dropFirst().contains { parameter in
            guard let equals = parameter.firstIndex(of: "="), parameter.index(after: equals) != parameter.endIndex else { return false }
            let name = String(parameter[..<equals])
            return isSecret(name.removingPercentEncoding ?? name)
        }
    }

    /// Whether a parameter's name says that its value is a secret: `token`, `apiKey`, `X-Amz-Signature`, `auth_key`. A
    /// name taken for one by mistake only asks for `--with-sign-ins`.
    private static func isSecret(_ name: String) -> Bool {
        var words = [""]
        var wasLower = false
        for c in name {
            if !c.isLetter || (c.isUppercase && wasLower) { words.append("") }
            if c.isLetter { words[words.count - 1] += c.lowercased() }
            wasLower = c.isLowercase
        }
        let whole = words.joined()
        return words.contains(where: secretWords.contains) || whole.hasSuffix("key") || secretParts.contains(where: whole.contains)
    }

    private static let secretWords: Set<String> = ["key", "auth", "pass", "pwd", "pw", "pin", "sig", "sign", "hmac", "jwt", "sid", "cred",
                                                   "creds", "license", "licence"]
    private static let secretParts = ["token", "secret", "password", "passwd", "passphrase", "passcode", "signature", "credential",
                                      "apikey", "oauth", "authoriz", "authent", "bearer", "session"]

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
