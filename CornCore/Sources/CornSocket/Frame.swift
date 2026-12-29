import Foundation

/// One message on the daemon's Unix socket: a 4-byte big-endian length, then that many bytes of `DaemonWire`
/// JSON. A connection carries one request and its reply, as one XPC call does on macOS.
public enum Frame {
    /// The largest payload either side accepts: far above a real configuration or snapshot, small enough that a
    /// client can't make the daemon hold much memory.
    public static let maxSize = 8 << 20

    /// The length prefix and `payload`; throws when the payload is larger than `limit`.
    public static func encode(_ payload: Data, limit: Int = maxSize) throws -> Data {
        guard payload.count <= limit else { throw FrameError.tooLarge(payload.count, limit: limit) }
        let n = UInt32(payload.count)
        var out = Data([UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)])
        out.append(payload)
        return out
    }
}

public enum FrameError: Error, Equatable, CustomStringConvertible {
    /// The length prefix announced more than the limit.
    case tooLarge(Int, limit: Int)

    public var description: String {
        switch self {
        case let .tooLarge(n, limit): "a message of \(n) bytes is over the limit of \(limit)"
        }
    }
}

/// Collects bytes as they arrive, in any split, until one whole frame is in. Refuses a length over `limit`
/// as soon as the prefix is in, before any of the payload is kept.
public struct FrameReader: Sendable {
    public let limit: Int
    private var buffer: [UInt8] = []
    private var expected: Int?

    public init(limit: Int = Frame.maxSize) {
        self.limit = limit
    }

    /// Whether some bytes arrived but not yet a whole frame.
    public var isPartial: Bool { !buffer.isEmpty }

    /// Adds `bytes`; returns the payload once the frame is complete (bytes after it are ignored: a connection
    /// carries one message).
    public mutating func append(_ bytes: some Collection<UInt8>) throws -> Data? {
        buffer.append(contentsOf: bytes)
        if expected == nil, buffer.count >= 4 {
            let n = Int(buffer[0]) << 24 | Int(buffer[1]) << 16 | Int(buffer[2]) << 8 | Int(buffer[3])
            guard n <= limit else {
                buffer = []
                throw FrameError.tooLarge(n, limit: limit)
            }
            expected = n
        }
        guard let n = expected, buffer.count >= 4 + n else { return nil }
        return Data(buffer[4 ..< 4 + n])
    }
}
