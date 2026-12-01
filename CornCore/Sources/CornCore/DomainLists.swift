import Foundation

/// Domain names as the resolver's lists hold them: lowercase ASCII, international labels in punycode.
public enum DomainName {
    /// The name in resolver form, or `nil` when it isn't a usable domain: no dot (a single label would
    /// block a whole TLD or a local name), an empty or overlong label, or characters a name can't hold.
    /// A leading `*.` is dropped, since a plain entry already covers every subdomain; any other `*` is
    /// kept as a resolver wildcard. A trailing dot is dropped.
    public static func normalize(_ raw: String) -> String? {
        var name = raw.trimmingCharacters(in: .whitespaces).precomposedStringWithCanonicalMapping.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        while name.hasPrefix("*.") { name.removeFirst(2) }
        if name.hasPrefix(".") { name.removeFirst() }
        guard !name.isEmpty, name.utf8.count <= 253 * 4 else { return nil }
        var labels: [String] = []
        for label in name.split(separator: ".", omittingEmptySubsequences: false) {
            guard !label.isEmpty else { return nil }
            let ascii: String
            if label.unicodeScalars.allSatisfy(\.isASCII) {
                ascii = String(label)
            } else {
                guard let encoded = Punycode.encode(String(label)) else { return nil }
                ascii = "xn--" + encoded
            }
            guard ascii.utf8.count <= 63,
                  ascii.utf8.allSatisfy({ isNameByte($0) }),
                  !ascii.hasPrefix("-"), !ascii.hasSuffix("-")
            else { return nil }
            labels.append(ascii)
        }
        guard labels.count >= 2, !labels.last!.contains("*") else { return nil }
        let out = labels.joined(separator: ".")
        guard out.utf8.count <= 253, out != "localhost.localdomain" else { return nil }
        return out
    }

    /// A host pattern in the form names are compared in: lowercase, international labels in punycode,
    /// wildcards kept. A label holding both `*` and non-ASCII letters becomes `*`, which overlaps more
    /// names, never fewer.
    public static func comparable(_ pattern: String) -> String {
        let lower = pattern.precomposedStringWithCanonicalMapping.lowercased()
        guard !lower.unicodeScalars.allSatisfy(\.isASCII) else { return lower }
        return lower.split(separator: ".", omittingEmptySubsequences: false).map { label -> String in
            if label.unicodeScalars.allSatisfy(\.isASCII) { return String(label) }
            if label.contains("*") { return "*" }
            return Punycode.encode(String(label)).map { "xn--" + $0 } ?? "*"
        }.joined(separator: ".")
    }

    static func isNameByte(_ b: UInt8) -> Bool {
        (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x5F || b == 0x2A
    }

    /// Whether `name` is `parent` or one of its subdomains.
    public static func isWithin(_ name: String, _ parent: String) -> Bool {
        name == parent || name.hasSuffix("." + parent)
    }

    /// Whether two names, each covering its subdomains and possibly holding `*`, could cover a common
    /// name. Literal names overlap when one is within the other. With a wildcard only the fixed part after
    /// its last `*` is compared, as a plain string suffix either way; an empty or dotless fixed part
    /// overlaps everything. When in doubt: overlap.
    public static func mayOverlap(_ x: String, _ y: String) -> Bool {
        if !x.contains("*") && !y.contains("*") { return isWithin(x, y) || isWithin(y, x) }
        let tx = fixedTail(x), ty = fixedTail(y)
        if !tx.contains(".") || !ty.contains(".") { return true }
        return tx.hasSuffix(ty) || ty.hasSuffix(tx)
    }

    /// The part after the last `*`, or the whole name without one.
    static func fixedTail(_ name: String) -> String {
        guard let star = name.lastIndex(of: "*") else { return name }
        return String(name[name.index(after: star)...])
    }

    /// Whether the resolver entry `entry` (which may hold `*`) blocks `name`: `name` or one of its parent
    /// domains is the entry, or matches the entry's wildcard.
    static func entryBlocks(_ entry: String, _ name: String) -> Bool {
        guard entry.contains("*") else { return isWithin(name, entry) }
        var rest = Substring(name)
        while true {
            if glob(entry, String(rest)) { return true }
            guard let dot = rest.firstIndex(of: ".") else { return false }
            rest = rest[rest.index(after: dot)...]
        }
    }
}

/// How a list source writes its domains.
public enum ListFormat: String, Codable, Hashable, Sendable, CaseIterable {
    /// Hosts file: `0.0.0.0 name…` or `127.0.0.1 name…`; other addresses are skipped.
    case hosts
    /// One domain per line, each covering its subdomains.
    case domains
    /// Adblock-style DNS rules: `||domain^`; exceptions, modifiers, paths and cosmetic rules are skipped.
    case adguard
}

/// Turns a downloaded list into resolver entries.
public enum ListParser {
    /// The list's domains in resolver form, without repeats, in the order they first appear.
    public static func parse(_ text: String, format: ListFormat) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        func add(_ raw: Substring) {
            if let d = DomainName.normalize(String(raw)), seen.insert(d).inserted { out.append(d) }
        }
        text.enumerateLines { line, _ in
            switch format {
            case .hosts:
                let fields = stripComment(line, marker: "#").split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard fields.count >= 2, ["0.0.0.0", "127.0.0.1"].contains(fields[0]) else { return }
                for name in fields.dropFirst() where !localNames.contains(name.lowercased()) { add(name) }
            case .domains:
                let fields = stripComment(line, marker: "#").split(whereSeparator: { $0 == " " || $0 == "\t" })
                // A hosts-style line in a domain list still names one domain.
                if fields.count == 1 {
                    add(fields[0])
                } else if fields.count == 2, ["0.0.0.0", "127.0.0.1"].contains(fields[0]) {
                    add(fields[1])
                }
            case .adguard:
                if let name = adguardDomain(line) { add(Substring(name)) }
            }
        }
        return out
    }

    /// Names hosts files give the machine itself.
    static let localNames: Set<String> = ["localhost", "localhost.localdomain", "local", "broadcasthost",
                                             "ip6-localhost", "ip6-loopback", "0.0.0.0"]

    static func stripComment(_ line: String, marker: Character) -> Substring {
        let s = Substring(line)
        return s.firstIndex(of: marker).map { s[..<$0] } ?? s
    }

    /// The domain of one `||domain^` blocking rule, or `nil` for anything else.
    static func adguardDomain(_ raw: String) -> String? {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("||") else { return nil }
        var body = line.dropFirst(2)
        // `$important` and similar modifiers change nothing for DNS; any other modifier narrows the rule.
        if let dollar = body.firstIndex(of: "$") {
            let modifiers = body[body.index(after: dollar)...].split(separator: ",")
            guard modifiers.allSatisfy({ $0 == "important" }) else { return nil }
            body = body[..<dollar]
        }
        if body.hasSuffix("^|") { body = body.dropLast() }
        guard body.hasSuffix("^") else { return nil }
        body = body.dropLast()
        guard !body.contains(where: { "/^|:?=&".contains($0) }) else { return nil }
        return String(body)
    }
}

/// RFC 3492 punycode for one label.
enum Punycode {
    static let base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700, initialBias = 72, initialN = 128

    /// The punycode of `label` (without the `xn--` prefix), or `nil` on overflow.
    static func encode(_ label: String) -> String? {
        let input = label.unicodeScalars.map { Int($0.value) }
        var output = input.filter { $0 < 0x80 }.map { Character(Unicode.Scalar(UInt8($0))) }
        let basicCount = output.count
        var handled = basicCount
        if basicCount > 0 { output.append("-") }
        var n = initialN, delta = 0, bias = initialBias
        while handled < input.count {
            guard let m = input.filter({ $0 >= n }).min() else { return nil }
            let (product, overflow) = (m - n).multipliedReportingOverflow(by: handled + 1)
            guard !overflow else { return nil }
            delta += product
            n = m
            for c in input {
                if c < n { delta += 1 }
                if c == n {
                    var q = delta
                    var k = base
                    while true {
                        let t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias)
                        if q < t { break }
                        output.append(digit(t + (q - t) % (base - t)))
                        q = (q - t) / (base - t)
                        k += base
                    }
                    output.append(digit(q))
                    bias = adapt(delta, handled + 1, handled == basicCount)
                    delta = 0
                    handled += 1
                }
            }
            delta += 1
            n += 1
        }
        return String(output)
    }

    static func digit(_ d: Int) -> Character {
        Character(Unicode.Scalar(UInt8(d < 26 ? d + 97 : d + 22)))
    }

    static func adapt(_ delta: Int, _ points: Int, _ first: Bool) -> Int {
        var delta = first ? delta / damp : delta / 2
        delta += delta / points
        var k = 0
        while delta > ((base - tMin) * tMax) / 2 {
            delta /= base - tMin
            k += base
        }
        return k + (base - tMin + 1) * delta / (delta + skew)
    }
}
