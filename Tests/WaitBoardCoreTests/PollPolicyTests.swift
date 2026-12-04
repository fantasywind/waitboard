import XCTest
@testable import WaitBoardCore

final class PollPolicyTests: XCTestCase {
    func testAccountQuotaSlowsPolling() {
        XCTAssertEqual(PollPolicy.interval(active: true, rateFraction: 0.5, usedThisHour: 0), 15)
        XCTAssertEqual(PollPolicy.interval(active: true, rateFraction: 0.39, usedThisHour: 0), 60, "below 40% left: active polls every minute")
        XCTAssertEqual(PollPolicy.interval(active: false, rateFraction: 0.39, usedThisHour: 0), 60)
        XCTAssertEqual(PollPolicy.interval(active: false, rateFraction: 0.39, usedThisHour: 0, idleSeconds: 120), 120, "never faster than the user's own setting")
        XCTAssertEqual(PollPolicy.interval(active: true, rateFraction: 0.09, usedThisHour: 0), 300, "below 10%: five minutes")
        XCTAssertEqual(PollPolicy.interval(active: true, rateFraction: nil, usedThisHour: 0), 15)
    }

    func testRateFractionTakesTheLowerQuota() throws {
        let mock = MockTransport()
        mock.replies = [
            HTTPReply(status: 200, headers: ["x-ratelimit-limit": "5000", "x-ratelimit-remaining": "4000", "x-ratelimit-resource": "core"], body: Data("{}".utf8)),
            HTTPReply(status: 200, headers: ["x-ratelimit-limit": "5000", "x-ratelimit-remaining": "1000", "x-ratelimit-resource": "graphql"], body: Data(#"{"data":{}}"#.utf8)),
        ]
        let gh = GitHubClient(transport: mock, tokenSource: { "t" })
        _ = try gh.rest("x")
        _ = try gh.graphql("query { x }")
        XCTAssertEqual(gh.rateFraction ?? 1, 0.2, accuracy: 0.001)
        XCTAssertEqual(PollPolicy.interval(active: true, rateFraction: gh.rateFraction, usedThisHour: 0), 60)
    }

    func testQuietReposAreAskedAboutTheirQueueEveryFiveMinutes() {
        let other = RepoRef(owner: "Acme", name: "Other")
        let asked = [repoA: t0.addingTimeInterval(-60), other: t0.addingTimeInterval(-60)]
        XCTAssertEqual(QueuePacing.due([repoA, other], hot: [], lastAsked: asked, now: t0), [], "asked a minute ago, nothing running")
        XCTAssertEqual(QueuePacing.due([repoA, other], hot: ["acme/widget"], lastAsked: asked, now: t0), [repoA], "something is running in one: every round")
        XCTAssertEqual(QueuePacing.due([repoA, other], hot: [], lastAsked: asked, now: t0.addingTimeInterval(241)), [repoA, other])
        XCTAssertEqual(QueuePacing.due([repoA], hot: [], lastAsked: [:], now: t0), [repoA], "never asked yet")
    }
}
