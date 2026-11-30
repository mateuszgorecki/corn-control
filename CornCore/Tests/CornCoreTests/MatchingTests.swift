import Testing
@testable import CornCore

@Suite struct MatchingTests {
    @Test func domainMatchesSubdomainsAndAnyPath() {
        let r: WebRule = "reddit.com"
        #expect(r.matches("https://reddit.com"))
        #expect(r.matches("https://www.reddit.com/r/swift"))
        #expect(r.matches("http://old.reddit.com/"))
        #expect(!r.matches("https://notreddit.com"))
        #expect(!r.matches("https://reddit.com.evil.net"))
    }

    @Test func subdomainRuleDoesNotMatchParent() {
        let r: WebRule = "music.youtube.com"
        #expect(r.matches("https://music.youtube.com/watch?v=1"))
        #expect(!r.matches("https://youtube.com/watch?v=1"))
        #expect(!r.matches("https://www.youtube.com/"))
    }

    @Test func pathPrefixOnSegmentBoundary() {
        let r: WebRule = "youtube.com/shorts"
        #expect(r.matches("https://www.youtube.com/shorts"))
        #expect(r.matches("https://youtube.com/shorts/abc123"))
        #expect(r.matches("https://m.youtube.com/shorts?feature=share"))
        #expect(!r.matches("https://youtube.com/shortsy"))
        #expect(!r.matches("https://youtube.com/watch?v=1"))
    }

    @Test func caseSchemeWWWAndPortAreIgnored() {
        let r: WebRule = "WWW.Example.com/Path"
        #expect(r.matches("HTTPS://example.COM:8443/path/x"))
        #expect(r.matches("http://www.example.com/PATH"))
    }

    @Test func percentEncodingIsDecoded() {
        let r: WebRule = "example.com/a b"
        #expect(r.matches("https://example.com/a%20b/c"))
    }

    @Test func wildcards() {
        #expect(WebRule("*.xxx").matches("https://anything.xxx/page"))
        #expect(!WebRule("*.xxx").matches("https://example.com/file.xxx"))
        #expect(WebRule("*unicorn*").matches("https://example.com/my-unicorn-page"))
        #expect(WebRule("*unicorn*").matches("https://unicorns.example"))
        #expect(WebRule("*.*").matches("https://a.b/c"))
        let search: WebRule = "google.com/*q=*unicorn*"
        #expect(search.matches("https://www.google.com/search?q=pink+unicorn"))
        #expect(!search.matches("https://www.google.com/search?q=horse"))
    }

    @Test func nonWebURLsAreIgnored() {
        #expect(!WebRule("*.*").matches("file:///Users/me/a.html"))
        #expect(!WebRule("*.*").matches("chrome://settings"))
        #expect(!WebRule("*.*").matches("about:blank"))
        #expect(!WebRule("file://*.*").isWebRule)
    }

    @Test func exceptionsBelongToTheirBlock() {
        let b = Block(name: "LinkedIn", web: ["linkedin.com"], exceptions: ["linkedin.com/jobs"])
        #expect(b.catches(NormalizedURL("https://www.linkedin.com/feed")!))
        #expect(!b.catches(NormalizedURL("https://www.linkedin.com/jobs/view/1")!))
        #expect(!b.catches(NormalizedURL("https://pl.linkedin.com/jobs")!))
    }

    @Test func domainOnly() {
        #expect(WebRule("reddit.com").domain == "reddit.com")
        #expect(WebRule("www.reddit.com/").domain == "reddit.com")
        #expect(WebRule("youtube.com/shorts").domain == nil)
        #expect(WebRule("*.xxx").domain == nil)
    }

    @Test func globBasics() {
        #expect(glob("a*c", "abc"))
        #expect(glob("a*c", "ac"))
        #expect(glob("*", ""))
        #expect(!glob("a*c", "abd"))
        #expect(glob("*a*b*", "xxaxxbxx"))
    }

    @Test func appRules() {
        let steam = AppIdentity(bundleID: "com.valvesoftware.steam", path: "/Users/x/Applications/Steam Copy.app")
        #expect(AppRule.bundle(id: "com.valvesoftware.steam", path: "/Applications/Steam.app").matches(steam))
        #expect(AppRule.bundle(id: "other", path: "/Users/x/Applications/steam copy.app").matches(steam))
        #expect(!AppRule.bundle(id: "other", path: "/Applications/Steam.app").matches(steam))
        #expect(AppRule.folder(path: "/Users/x/Applications").matches(steam))
        #expect(!AppRule.folder(path: "/Users/x/App").matches(steam))
        let java = AppIdentity(bundleID: nil, path: "/usr/bin/java", executablePath: "/usr/bin/java")
        #expect(AppRule.binary(path: "/usr/bin/java").matches(java))
    }
}
