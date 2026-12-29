import Foundation

/// A property-list value a browser policy sets.
public indirect enum PolicyValue: Hashable, Sendable {
    case bool(Bool)
    case int(Int)
    case string(String)
    case array([PolicyValue])
    case dict([String: PolicyValue])

    /// The Foundation object `PropertyListSerialization` writes for it.
    public var plist: Any {
        switch self {
        case let .bool(b): b
        case let .int(i): i
        case let .string(s): s
        case let .array(a): a.map(\.plist)
        case let .dict(d): d.mapValues(\.plist)
        }
    }
}

/// One policy: a key path into the preference domain's top-level dictionary and the value set there.
public struct PolicySetting: Hashable, Sendable {
    /// Keys from the top level down; the last one gets the value, the others are dictionaries.
    public var path: [String]
    public var value: PolicyValue

    public init(_ path: [String], _ value: PolicyValue) {
        self.path = path
        self.value = value
    }
}

/// The policies the daemon keeps in one preference domain's file in Managed Preferences.
public struct DomainPolicy: Hashable, Sendable {
    /// The preference domain, e.g. `org.mozilla.firefox`; its file is `<domain>.plist`.
    public var domain: String
    public var settings: [PolicySetting]

    public init(domain: String, settings: [PolicySetting]) {
        self.domain = domain
        self.settings = settings
    }

    /// `base` with every setting of this policy written over it; every other key, at any depth, stays.
    /// A key on the path that holds something other than a dictionary is replaced by one.
    public func merged(into base: [String: Any]) -> [String: Any] {
        var out = base
        for s in settings where !s.path.isEmpty { Self.set(s.value.plist, at: s.path[...], in: &out) }
        return out
    }

    private static func set(_ value: Any, at path: ArraySlice<String>, in dict: inout [String: Any]) {
        guard let key = path.first else { return }
        if path.count == 1 {
            dict[key] = value
            return
        }
        var child = dict[key] as? [String: Any] ?? [:]
        set(value, at: path.dropFirst(), in: &child)
        dict[key] = child
    }
}

/// The anti-bypass browser policies the daemon writes while Protection is on: encrypted DNS off, proxy
/// and VPN extensions blocked, proxy settings locked, and the browsers' own VPN and Tor windows off.
///
/// The preference domains are **policy targets**: where a browser reads its managed policies from,
/// whether or not it is installed (a browser installed later picks them up). They are not used to
/// detect browsers, which goes through LaunchServices and the scripting dictionary.
public enum BrowserPolicies {
    /// Gecko browsers: they read the enterprise policies from these domains.
    public static let geckoDomains = ["org.mozilla.firefox", "app.zen-browser.zen"]
    /// Chromium browsers.
    public static let chromiumDomains = ["com.google.Chrome", "org.chromium.Chromium", "com.brave.Browser", "com.microsoft.Edge"]
    /// The Chromium browser with its own VPN and Tor windows.
    static let braveDomain = "com.brave.Browser"

    /// The policies for every target browser.
    public static let production: [DomainPolicy] = geckoDomains.map(gecko) + chromiumDomains.map(chromium)

    /// The root test mode's targets: one domain per browser family, which no browser reads, so a live
    /// test can check the writer without touching a real browser's policies.
    public static let test: [DomainPolicy] = [
        gecko("pl.mateusz.corncontrol.test.gecko"),
        chromium("pl.mateusz.corncontrol.test.chromium"),
    ]

    /// A Gecko browser's policies. Proxy and VPN extensions need the "proxy" permission, so blocking it
    /// disables them, installed ones too; the locked proxy mode stops manual SOCKS and HTTP proxies.
    public static func gecko(_ domain: String) -> DomainPolicy {
        DomainPolicy(domain: domain, settings: [
            PolicySetting(["EnterprisePoliciesEnabled"], .bool(true)),
            PolicySetting(["DNSOverHTTPS"], .dict(["Enabled": .bool(false), "Locked": .bool(true)])),
            PolicySetting(["ExtensionSettings", "*", "blocked_permissions"], .array([.string("proxy")])),
            PolicySetting(["Proxy"], .dict(["Mode": .string("none"), "Locked": .bool(true)])),
            // The browser's built-in VPN.
            PolicySetting(["IPProtectionAvailable"], .bool(false)),
        ])
    }

    /// A Chromium browser's policies (Brave's VPN and Tor windows off as well).
    /// `ForceYouTubeRestrict` is set to 0, not left out: the merge keeps keys, so a 1 written earlier
    /// would otherwise stay (Restricted Mode hides comments and posts).
    public static func chromium(_ domain: String) -> DomainPolicy {
        DomainPolicy(domain: domain, settings: chromiumSettings(brave: domain == braveDomain))
    }

    /// A Chromium browser's settings; `brave`: with Brave's VPN and Tor windows off.
    static func chromiumSettings(brave: Bool) -> [PolicySetting] {
        var settings = [
            PolicySetting(["DnsOverHttpsMode"], .string("off")),
            PolicySetting(["BuiltInDnsClientEnabled"], .bool(false)),
            PolicySetting(["ForceGoogleSafeSearch"], .bool(true)),
            PolicySetting(["ForceYouTubeRestrict"], .int(0)),
            PolicySetting(["ExtensionSettings", "*", "blocked_permissions"], .array([.string("proxy"), .string("vpnProvider")])),
            PolicySetting(["ProxySettings"], .dict(["ProxyMode": .string("direct")])),
        ]
        if brave {
            settings += [PolicySetting(["BraveVPNDisabled"], .bool(true)), PolicySetting(["TorDisabled"], .bool(true))]
        }
        return settings
    }

    /// What a pass does with the policies.
    public enum Action: Equatable, Sendable {
        /// Write (or put back) the policies.
        case apply
        /// Put back what was there before the daemon wrote, and keep nothing.
        case restore
        /// Touch nothing: `corn-control-macos.sh` is installed and owns the policies (the evidence).
        case backOff(String)
    }

    /// The action for a pass. `protection`: an enforced filter with resolver settings is on.
    /// `scriptInstall`: what shows the script is installed (`ScriptInstall.evidence`), or `nil`.
    public static func action(protection: Bool, scriptInstall: String?) -> Action {
        if let why = scriptInstall { return .backOff(why) }
        return protection ? .apply : .restore
    }
}
