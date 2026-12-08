import XCTest
@testable import WaitBoardCore

/// The same code paths under English: the keywords people scan for in each language.
final class EnglishTextTests: LocalizedTestCase {
    override class var language: String { "en" }

    func testStatusWords() {
        XCTAssertEqual([Copy.queued, Copy.running, Copy.passed, Copy.failed, Copy.cancelled], ["Queued", "Running", "Passed", "Failed", "Cancelled"])
        XCTAssertEqual([Copy.trainRemoved, Copy.trainBoarded], ["Removed", "Boarded"])
    }

    func testDurations() {
        XCTAssertEqual(Fmt.duration(8), "8 sec")
        XCTAssertEqual(Fmt.duration(35 * 60), "35 min")
        XCTAssertEqual(Fmt.duration(5 * 3600), "5 hr")
        XCTAssertEqual(Fmt.duration(72 * 3600), "3 d")
        XCTAssertEqual(Fmt.estimate(18 * 60), "about 18 min")
        XCTAssertEqual(Fmt.clock(188), "3 min 08 sec")
        XCTAssertEqual(Fmt.ago(2), "just now")
        XCTAssertEqual(Fmt.ago(120), "2 min ago")
    }

    func testRelatedSessions() {
        XCTAssertEqual(Copy.related(["A", "B", "C", "D"]), "Related sessions: A, B, 2 more")
    }

    func testDemoBoardRows() {
        let b = Demo.board()
        XCTAssertEqual(b.ci[0].statusText, "Failed · Isolation · 1 not finished")
        XCTAssertEqual(b.ci[1].rowStatus, "Queued · #5 in queue")
        XCTAssertEqual(b.ci[1].checks[1].timeText, "51 min")
        XCTAssertEqual(b.ci[3].statusText, "Running · 3/5 passed · done in about 6 min")
        XCTAssertEqual(b.train[0].text, "Train #120: lint failed")
        XCTAssertEqual(b.runners[0].text, "x64 2/2 busy · 7 queued · oldest 2 hr")
    }

    func testTrainNotes() {
        XCTAssertEqual(TrainNote.boardedText("🚂 Boarded merge train #120 (https://github.com/acme/widget/pull/120)."), "Train #120")
        XCTAssertEqual(TrainNote.dropReason("🚂 Merge train removed this PR: Train #121 CI failed (test); x"), "Train #121: test failed")
        XCTAssertEqual(TrainNote.dropReason("Conflicts with main or train members (#130 #131): files"), "Conflicts with #130 #131")
        XCTAssertEqual(TrainNote.dropReason("Base is `develop`, not `main` (retarget)"), "Base is not main")
    }

    func testBanners() {
        XCTAssertEqual(Demo.loggedOut().banners.first?.title, "Can't read GitHub: gh is not logged in")
        XCTAssertEqual(Demo.rateLimited().banners.first?.title, "GitHub API quota used up, back at 22:58")
    }

    func testFailureTexts() {
        XCTAssertEqual(RepoDiscovery.failureText(.notLoggedIn, slug: "a/b", account: "me").title, "Not logged in to GitHub")
        XCTAssertEqual(RepoDiscovery.failureText(.http(500), slug: "a/b", account: "me").title, "Unexpected GitHub response (HTTP 500)")
    }
}

/// The two string tables stay in step with each other and with the keys the sources ask for.
final class LocalizationTableTests: XCTestCase {
    private func table(_ lang: String) throws -> [String: String] {
        let url = resourcesURL.appendingPathComponent("\(lang).lproj/Localizable.strings")
        return try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String], "\(lang) strings do not parse")
    }

    private func specifiers(_ s: String) -> [String] {
        let re = try! NSRegularExpression(pattern: "%(?:\\d+\\$)?[0-9.]*(?:@|d|lld|f|%)")
        return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).map { String(s[Range($0.range, in: s)!]) }.sorted()
    }

    func testBothLanguagesHaveTheSameKeys() throws {
        XCTAssertEqual(Set(try table("en").keys), Set(try table("zh-Hant").keys))
    }

    func testFormatSpecifiersAgree() throws {
        let en = try table("en"), zh = try table("zh-Hant")
        for (key, value) in en {
            XCTAssertEqual(specifiers(value), specifiers(zh[key] ?? ""), key)
            XCTAssertEqual(specifiers(key).count > 0 && value != key && !key.contains("."), false, "\(key): only dotted keys may differ from their English text")
        }
    }

    func testEveryKeyAskedForInTheSourcesExists() throws {
        // the iOS-only strings (ios/Strings) count too: the phone libraries under Sources ask for them
        let iosURL = resourcesURL.deletingLastPathComponent().appendingPathComponent("ios/Strings/en.strings")
        let en = try table("en").merging(NSDictionary(contentsOf: iosURL) as? [String: String] ?? [:]) { a, _ in a }
        let sources = resourcesURL.deletingLastPathComponent().appendingPathComponent("Sources")
        let re = try NSRegularExpression(pattern: "\\bLF?\\(\"((?:[^\"\\\\]|\\\\.)*)\"")
        var found = 0
        for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)) where url.pathExtension == "swift" {
            let text = try String(contentsOf: url)
            for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let raw = String(text[Range(m.range(at: 1), in: text)!])
                let key = raw.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\n", with: "\n")
                found += 1
                XCTAssertNotNil(en[key], "\(url.lastPathComponent): missing key \(key)")
            }
        }
        XCTAssertGreaterThan(found, 100)
    }

    func testChineseOutputHasNoEnglishFallbackForTheDemo() {
        XCTAssertTrue(Loc.pin(language: "zh-Hant", resources: resourcesURL))
        defer { Loc.unpin() }
        XCTAssertEqual(Demo.board().ci[0].statusText, "失敗 · Isolation · 另 1 項未完成")
        XCTAssertEqual(Demo.board().runners[0].text, "x64 2/2 忙碌 · 排隊 7 個 · 最久 2 小時")
    }
}
