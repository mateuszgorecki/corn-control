import Foundation

/// Time from beyond the local clock: the `Date` header of an HTTPS response. TLS proves who answered, so
/// the time can't be forged without breaking the connection; the daemon asks only while reboot holds wait
/// for it (`TrustedClock.confirm`).
public enum NetworkTime {
    /// Asked in order until one answers.
    public static let sources = [URL(string: "https://www.apple.com/")!, URL(string: "https://www.cloudflare.com/")!]
    /// How long one request may take.
    public static let timeout: TimeInterval = 10

    /// The wait before the next try after `failures` failed rounds: 10 s, doubling up to 2 minutes, so a
    /// boot whose network comes up a little later is confirmed soon after.
    public static func retryDelay(after failures: Int) -> TimeInterval {
        min(10 * pow(2, Double(max(0, failures - 1))), 120)
    }

    /// The time a response carried when it arrived: its `Date` (whole seconds, so half a second is added)
    /// plus its `Age` (seconds a cache held it); `nil` without a valid `Date`.
    public static func date(header: String?, age: String? = nil) -> Date? {
        guard let header, let date = formatter.date(from: header.trimmingCharacters(in: .whitespaces)) else { return nil }
        let held = age.flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }.map { max(0, $0) } ?? 0
        return date.addingTimeInterval(held + 0.5)
    }

    /// The HTTP date format (RFC 9110 IMF-fixdate).
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()
}
