import XCTest
@testable import WaitBoardCore

// TypeScript: packages/engine/test/quota.test.ts
final class QuotaTests: XCTestCase {
    private let rest = RateInfo(limit: 5000, remaining: 4000, resetAt: Date(timeIntervalSince1970: 1))
    private let graphql = RateInfo(limit: 5000, remaining: 1000, resetAt: Date(timeIntervalSince1970: 2))

    func testNilUntilGitHubHasAnswered() { XCTAssertNil(QuotaInfo.of(rest: nil, graphql: nil, usedThisHour: 3)) }

    func testTakesTheTighterLimitAndCarriesTheHourSpend() {
        XCTAssertEqual(QuotaInfo.of(rest: rest, graphql: graphql, usedThisHour: 12), QuotaInfo(limit: 5000, remaining: 1000, resetAt: Date(timeIntervalSince1970: 2), usedThisHour: 12))
        XCTAssertEqual(QuotaInfo.of(rest: rest, graphql: nil, usedThisHour: 0)?.remaining, 4000)
    }

    func testTieTakesGraphQL() {
        var g = rest; g.resetAt = Date(timeIntervalSince1970: 9)
        XCTAssertEqual(QuotaInfo.of(rest: rest, graphql: g, usedThisHour: 1)?.resetAt, Date(timeIntervalSince1970: 9))
    }

    func testPercentLeftRoundsDown() {
        XCTAssertEqual(QuotaInfo(limit: 5000, remaining: 4999, resetAt: nil, usedThisHour: 0).percentLeft, 99)
        XCTAssertEqual(QuotaInfo(limit: 5000, remaining: 0, resetAt: nil, usedThisHour: 0).percentLeft, 0)
        XCTAssertEqual(QuotaInfo(limit: 0, remaining: 0, resetAt: nil, usedThisHour: 0).percentLeft, 100)
    }
}
