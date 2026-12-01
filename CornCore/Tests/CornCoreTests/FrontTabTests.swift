import Foundation
import Testing
@testable import CornCore

/// A browser's answers to the three front tab reads: a value, or the error to throw.
private struct FakeFront: FrontTabSource {
    var url: Result<String?, Error> = .success(nil)
    var windows: Result<Int, Error> = .success(1)
    var tabExists: Result<Bool, Error> = .success(true)

    func frontURL() throws -> String? { try url.get() }
    func windowCount() throws -> Int { try windows.get() }
    func frontTabExists() throws -> Bool { try tabExists.get() }
}

private func rejected(_ number: Int) -> Error { EventError(number: number, message: "rejected").failure }

@Suite struct FrontTabTests {
    @Test func aURLOrAnEmptyTabIsRead() throws {
        #expect(try FrontTab.read(FakeFront(url: .success("https://video.example/"))) == .present("https://video.example/"))
        #expect(try FrontTab.read(FakeFront(url: .success(nil))) == .absent)
    }

    /// Only "no such object" plus proof (no window, or a front tab that exists without a URL) is empty.
    @Test func onlyAConfirmedEmptyFrontIsAbsent() throws {
        for missing in [EventError.noSuchObject, EventError.illegalIndex] {
            #expect(try FrontTab.read(FakeFront(url: .failure(rejected(missing)), windows: .success(0))) == .absent)
            #expect(try FrontTab.read(FakeFront(url: .failure(rejected(missing)), windows: .success(2), tabExists: .success(true))) == .absent)
            // Windows exist but the front tab can't be named, or the proof itself is rejected: unreadable.
            #expect(try FrontTab.read(FakeFront(url: .failure(rejected(missing)), windows: .success(2), tabExists: .success(false))) == .unreadable)
            #expect(try FrontTab.read(FakeFront(url: .failure(rejected(missing)), windows: .failure(rejected(-1708)))) == .unreadable)
            #expect(try FrontTab.read(FakeFront(url: .failure(rejected(missing)), windows: .success(1), tabExists: .failure(rejected(-10000)))) == .unreadable)
        }
    }

    /// A browser that rejects the URL getter (event not handled, handler failed, any other code) while
    /// it shows a page is unreadable, never "read, no page": the meter must still count it.
    @Test func aRejectedReadIsUnreadable() throws {
        struct Odd: Error {}
        for number in [-1708, -10000, -1700, -1701, -1702, 1, 0] {
            #expect(try FrontTab.read(FakeFront(url: .failure(rejected(number)), windows: .success(0))) == .unreadable)
        }
        #expect(try FrontTab.read(FakeFront(url: .failure(Odd()), windows: .success(0))) == .unreadable)
    }

    /// Unreachable browsers end the scan as before (they move the browser between tiers).
    @Test func unreachableBrowsersStillThrow() {
        #expect(throws: TabFailure.denied("rejected (-1743)")) { try FrontTab.read(FakeFront(url: .failure(rejected(EventError.notPermitted)))) }
        #expect(throws: TabFailure.timedOut("rejected (-1712)")) { try FrontTab.read(FakeFront(url: .failure(rejected(EventError.timedOut)))) }
        #expect(throws: TabFailure.gone("rejected (-600)")) {
            try FrontTab.read(FakeFront(url: .failure(rejected(EventError.noSuchObject)), windows: .failure(rejected(EventError.noSuchProcess))))
        }
    }

    // MARK: Staleness (the agent's side of the unreadable-tab rule)

    let t0 = local(2026, 12, 1, 18, 0)

    @Test func aTabNeverReadIsUnreadable() {
        let record = FrontTabRecord()
        for tier in [Tier.appleEvents, .accessibility, .close] { #expect(record.reading(at: t0, tier: tier) == .unreadable) }
    }

    @Test func aRecentReadCountsUntilItGoesStale() {
        var record = FrontTabRecord()
        record.record(read: true, url: "https://video.example/", at: t0)
        #expect(record.reading(at: t0 + FrontTabRecord.maxAge, tier: .appleEvents) == .present("https://video.example/"))
        #expect(record.reading(at: t0 + FrontTabRecord.maxAge + 0.5, tier: .appleEvents) == .unreadable)
        record.record(read: true, url: nil, at: t0 + 10)
        #expect(record.reading(at: t0 + 11, tier: .accessibility) == .absent)
    }

    /// A scan whose front read failed doesn't refresh the record, so a browser that keeps failing goes stale.
    @Test func failedScansDontRefresh() {
        var record = FrontTabRecord()
        record.record(read: true, url: nil, at: t0)
        for s in 1...5 { record.record(read: false, url: nil, at: t0 + TimeInterval(s)) }
        #expect(record.reading(at: t0 + 5, tier: .appleEvents) == .unreadable)
    }

    /// At tier 4 (no tier reads the browser) the tab is unreadable even right after an earlier tier read it.
    @Test func tierFourIsAlwaysUnreadable() {
        var record = FrontTabRecord()
        record.record(read: true, url: nil, at: t0)
        #expect(record.reading(at: t0, tier: .close) == .unreadable)
        #expect(record.reading(at: t0 + 1, tier: .close) == .unreadable)
    }
}
