import XCTest
@testable import WaitBoardCore

final class SafeURLTests: XCTestCase {
    func testGitHubOverHTTPSIsAllowed() {
        for u in ["https://github.com/acme/widget/pull/120", "https://GitHub.com/acme/widget/actions/runs/1", "https://api.github.com/repos/a/b", "https://gist.github.com/x",
                  "https://github.com:443/acme/widget", "https://github.com/acme/widget/pull/1?x=1#files"] {
            XCTAssertNotNil(SafeURL.check(u), u)
        }
    }

    func testOtherSchemesAndHostsAreRefused() {
        for u in ["http://github.com/a/b", "file:///etc/passwd", "ssh://github.com/a/b", "x-apple.systempreferences:com.apple.preference.security", "javascript:alert(1)",
                  "https://evilgithub.com/a", "https://github.com.evil.example/a", "https://evil.example/github.com", "https://github.com@evil.example/a",
                  "https://user:pw@github.com/a", "https://github.com:8443/a", "https://github.com./a", "https://gıthub.com/a", "https://github\u{2024}com/a",
                  "//github.com/a", "github.com/a", "", " ", "https://", "https:///github.com", "https://notgithub.com", "https://.github.com", "waitboard://pair?x=1"] {
            XCTAssertNil(SafeURL.check(u), u)
        }
        XCTAssertNil(SafeURL.check(nil))
    }

    func testAConfiguredEnterpriseHostIsAllowedExactlyAndOverHTTPSOnly() {
        let hosts: Set<String> = ["ghe.corp.example"]
        XCTAssertNotNil(SafeURL.check("https://ghe.corp.example/acme/widget/pull/1", extraHosts: hosts))
        XCTAssertNotNil(SafeURL.check("https://GHE.corp.example/x", extraHosts: hosts))
        XCTAssertNil(SafeURL.check("http://ghe.corp.example/x", extraHosts: hosts))
        XCTAssertNil(SafeURL.check("https://sub.ghe.corp.example/x", extraHosts: hosts), "subdomains of a configured host are not implied")
        XCTAssertNil(SafeURL.check("https://ghe.corp.example.evil.example/x", extraHosts: hosts))
        XCTAssertNil(SafeURL.check("https://ghe.corp.example/x"), "not configured")
    }

    func testConfiguredHostsComeFromDefaultsAndEnvironment() {
        let d = UserDefaults(suiteName: "wb-safeurl-\(UUID().uuidString)")!
        d.set(["Ghe.One.example", " "], forKey: "gheHosts")
        XCTAssertEqual(SafeURL.configuredHosts(defaults: d, environment: ["WB_GHE_HOSTS": "ghe.two.example, ghe.three.example"]), ["ghe.one.example", "ghe.two.example", "ghe.three.example"])
    }

    func testARefusalIsLoggedWithoutThePathOrQuery() {
        var logged: [String] = []
        let saved = SafeURL.onRefused
        SafeURL.onRefused = { logged.append($0) }
        defer { SafeURL.onRefused = saved }
        XCTAssertNil(SafeURL.open("https://evil.example/steal?token=secret", extraHosts: []))
        XCTAssertNil(SafeURL.open("file:///etc/passwd", extraHosts: []))
        XCTAssertNotNil(SafeURL.open("https://github.com/a/b", extraHosts: []))
        XCTAssertEqual(logged, ["https://evil.example", "file://"])
    }

    func testAHostWithEncodedNewlinesCannotForgeALogLine() {
        var logged: [String] = []
        let saved = SafeURL.onRefused
        SafeURL.onRefused = { logged.append($0) }
        defer { SafeURL.onRefused = saved }
        _ = SafeURL.open("https://evil.example%0a2026-01-01T00:00:00Z%20refused-url%20https://github.com/x", extraHosts: [])
        _ = SafeURL.open("https://a\u{1b}[31m\r\nb.example/x", extraHosts: [])
        _ = SafeURL.open("https://" + String(repeating: "a", count: 500) + ".example/x", extraHosts: [])
        XCTAssertEqual(logged.count, 3)
        for l in logged {
            XCTAssertFalse(l.contains("\n") || l.contains("\r") || l.contains("\u{1b}"), l)
            XCTAssertLessThanOrEqual(l.count, 100 + 100 + 3)
            XCTAssertTrue(l.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-?:/".contains($0)) }, l)
        }
    }
}
