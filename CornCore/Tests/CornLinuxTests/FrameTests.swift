import CornCore
@testable import CornSocket
import Foundation
import Testing

@Suite struct FrameTests {
    @Test func aFrameSplitAnywhereIsReadWhole() throws {
        let payload = Data(#"{"status":{}}"#.utf8)
        let frame = try Frame.encode(payload)
        for split in 0 ... frame.count {
            var reader = FrameReader()
            let first = try reader.append(frame[..<split])
            if split < frame.count { #expect(first == nil) }
            let whole = split < frame.count ? try reader.append(frame[split...]) : first
            #expect(whole == payload, "split at \(split)")
        }
        // One byte at a time.
        var reader = FrameReader()
        var out: Data?
        for byte in frame { out = try reader.append([byte]) ?? out }
        #expect(out == payload)
    }

    @Test func anOversizedLengthIsRefusedBeforeThePayload() throws {
        var reader = FrameReader(limit: 16)
        #expect(throws: FrameError.tooLarge(17, limit: 16)) { try reader.append([0, 0, 0, 17]) }
        #expect(throws: FrameError.self) { try Frame.encode(Data(count: 17), limit: 16) }
        // A length that would overflow 32 bits on the wire is just too large.
        var big = FrameReader()
        #expect(throws: FrameError.self) { try big.append([0xFF, 0xFF, 0xFF, 0xFF]) }
    }

    @Test func bytesAfterTheFrameAreIgnored() throws {
        var reader = FrameReader()
        let frame = try Frame.encode(Data("ab".utf8)) + Data("junk".utf8)
        #expect(try reader.append(frame) == Data("ab".utf8))
    }
}
