#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Checks minisign signatures (Ed25519, over the file or over its BLAKE2b-512 hash), as dnscrypt-proxy's
/// releases are signed.
public enum Minisign {
    /// The key dnscrypt-proxy's releases are signed with.
    public static let dnscryptReleaseKey = "RWTk1xXqcTODeYttYMCMLo0YJHaFEHn7a3akqHlb/7QvIQXHVPxKbjB5"

    public struct Failure: Error, CustomStringConvertible {
        public var description: String
    }

    /// Verifies `signature` (the `.minisig` file's text) of `data` against the base64 `publicKey`; returns
    /// the trusted comment, which the signature covers too.
    public static func verify(_ data: Data, signature: String, publicKey: String) throws -> String {
        guard let key = Data(base64Encoded: publicKey), key.count == 42, key.prefix(2) == Data("Ed".utf8) else {
            throw Failure(description: "malformed public key")
        }
        let lines = signature.split(whereSeparator: \.isNewline).map(String.init)
        guard lines.count >= 4, let sig = Data(base64Encoded: lines[1]), sig.count == 74,
              lines[2].hasPrefix("trusted comment: "), let global = Data(base64Encoded: lines[3]), global.count == 64
        else { throw Failure(description: "malformed signature file") }
        guard sig[sig.startIndex + 2 ..< sig.startIndex + 10] == key[key.startIndex + 2 ..< key.startIndex + 10] else {
            throw Failure(description: "signed with another key")
        }
        let message: Data
        switch String(decoding: sig.prefix(2), as: UTF8.self) {
        case "Ed": message = data
        case "ED": message = Data(BLAKE2b.hash(data))
        default: throw Failure(description: "unknown signature algorithm")
        }
        let pk = try Curve25519.Signing.PublicKey(rawRepresentation: key.suffix(32))
        let signatureBytes = sig.suffix(64)
        guard pk.isValidSignature(signatureBytes, for: message) else { throw Failure(description: "bad signature") }
        let comment = String(lines[2].dropFirst("trusted comment: ".count))
        guard pk.isValidSignature(global, for: signatureBytes + Data(comment.utf8)) else {
            throw Failure(description: "bad signature of the trusted comment")
        }
        return comment
    }
}

/// BLAKE2b-512 (RFC 7693), unkeyed.
public enum BLAKE2b {
    static let iv: [UInt64] = [
        0x6A09_E667_F3BC_C908, 0xBB67_AE85_84CA_A73B, 0x3C6E_F372_FE94_F82B, 0xA54F_F53A_5F1D_36F1,
        0x510E_527F_ADE6_82D1, 0x9B05_688C_2B3E_6C1F, 0x1F83_D9AB_FB41_BD6B, 0x5BE0_CD19_137E_2179,
    ]
    static let sigma: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
        [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
        [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
        [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
        [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
        [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
        [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
        [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
        [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
    ]

    /// The 64-byte hash of `data`.
    public static func hash(_ data: Data) -> [UInt8] {
        var h = iv
        h[0] ^= 0x0101_0040  // no key, 64-byte digest
        let bytes = [UInt8](data)
        var counter: UInt64 = 0
        var offset = 0
        // Every block but the last is compressed as it comes; the last (possibly empty) one is final.
        while bytes.count - offset > 128 {
            counter &+= 128
            compress(&h, bytes, offset, counter, last: false)
            offset += 128
        }
        var block = [UInt8](repeating: 0, count: 128)
        block.replaceSubrange(0 ..< bytes.count - offset, with: bytes[offset...])
        counter &+= UInt64(bytes.count - offset)
        compress(&h, block, 0, counter, last: true)
        var out: [UInt8] = []
        out.reserveCapacity(64)
        for word in h { for i in 0 ..< 8 { out.append(UInt8(truncatingIfNeeded: word >> (8 * UInt64(i)))) } }
        return out
    }

    @inline(__always) static func rotr(_ x: UInt64, _ n: UInt64) -> UInt64 { (x >> n) | (x << (64 - n)) }

    static func compress(_ h: inout [UInt64], _ bytes: [UInt8], _ offset: Int, _ counter: UInt64, last: Bool) {
        var m = [UInt64](repeating: 0, count: 16)
        for i in 0 ..< 16 {
            var w: UInt64 = 0
            for j in 0 ..< 8 { w |= UInt64(bytes[offset + i * 8 + j]) << (8 * UInt64(j)) }
            m[i] = w
        }
        var v = h + iv
        v[12] ^= counter  // byte counts above 2^64 never occur here
        if last { v[14] = ~v[14] }
        func g(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt64, _ y: UInt64) {
            v[a] = v[a] &+ v[b] &+ x
            v[d] = rotr(v[d] ^ v[a], 32)
            v[c] = v[c] &+ v[d]
            v[b] = rotr(v[b] ^ v[c], 24)
            v[a] = v[a] &+ v[b] &+ y
            v[d] = rotr(v[d] ^ v[a], 16)
            v[c] = v[c] &+ v[d]
            v[b] = rotr(v[b] ^ v[c], 63)
        }
        for r in 0 ..< 12 {
            let s = sigma[r % 10]
            g(0, 4, 8, 12, m[s[0]], m[s[1]])
            g(1, 5, 9, 13, m[s[2]], m[s[3]])
            g(2, 6, 10, 14, m[s[4]], m[s[5]])
            g(3, 7, 11, 15, m[s[6]], m[s[7]])
            g(0, 5, 10, 15, m[s[8]], m[s[9]])
            g(1, 6, 11, 12, m[s[10]], m[s[11]])
            g(2, 7, 8, 13, m[s[12]], m[s[13]])
            g(3, 4, 9, 14, m[s[14]], m[s[15]])
        }
        for i in 0 ..< 8 { h[i] ^= v[i] ^ v[i + 8] }
    }
}
