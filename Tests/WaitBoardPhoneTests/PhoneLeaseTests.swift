// The phone's part of the lease behaviour (relay DESIGN 4.6, phase 2 acceptance): a candidate only in the foreground, it releases on the way to the background
// and a Mac, an agent or nobody else takes over. Driven through the in-process fake relay of the relay tests.
import XCTest
import WaitBoardCore
@testable import WaitBoardRelay
@testable import WaitBoardPhone

final class PhoneLeaseTests: XCTestCase {
    private func phoneSensors(foreground: Bool, lowData: Bool = false) -> PhoneSensors {
        let s = PhoneSensors()
        s.hasToken = true
        s.setForeground(foreground)
        return s
    }

    func testForegroundIsEligibleAndViewingBackgroundIsNot() {
        let fg = LeaseScore.compute(phoneSensors(foreground: true).conditions(), kind: .ios)
        XCTAssertTrue(fg.eligible); XCTAssertTrue(fg.viewing)
        let bg = LeaseScore.compute(phoneSensors(foreground: false).conditions(), kind: .ios)
        XCTAssertFalse(bg.eligible); XCTAssertEqual(bg.reason, .background); XCTAssertFalse(bg.viewing)
    }

    func testNoTokenMakesThePhoneIneligibleForTheLease() {
        let s = phoneSensors(foreground: true)
        s.hasToken = false
        let st = LeaseScore.compute(s.conditions(), kind: .ios)
        XCTAssertFalse(st.eligible); XCTAssertEqual(st.reason, .githubAuth)
    }

    /// A phone without a token never sends acquire (the Mac is asleep, nobody else is there): the lease stays free.
    func testPhoneWithoutTokenNeverAcquires() {
        let w = TestWorld()
        let sensors = phoneSensors(foreground: true)
        sensors.hasToken = false
        let phone = w.add(.ios, conditions: sensors.conditions())
        w.run(60)
        XCTAssertFalse(phone.holding)
        XCTAssertNil(w.server.github.last(of: phone.id))
    }

    /// A holder that loses its token yields at the next tick.
    func testHolderThatLosesItsTokenYields() {
        let w = TestWorld()
        let sensors = phoneSensors(foreground: true)
        let phone = w.add(.ios, conditions: sensors.conditions())
        w.run(30)
        XCTAssertTrue(phone.holding)
        sensors.hasToken = false
        phone.conditions = sensors.conditions()
        w.run(10)
        XCTAssertFalse(phone.holding)
    }

    func testAnExpiredGitHubTokenMakesThePhoneIneligibleForTheLease() {
        let s = phoneSensors(foreground: true)
        s.githubState = .authFailed
        XCTAssertEqual(LeaseScore.compute(s.conditions(), kind: .ios).reason, .githubAuth)
    }

    /// iPhone alone (no Mac, no agent): holds while in the foreground, and after the background release nothing polls GitHub any more.
    func testPhoneAloneHoldsInTheForegroundAndPollsNothingAfterTheBackgroundRelease() {
        let w = TestWorld()
        let sensors = phoneSensors(foreground: true)
        let phone = w.add(.ios, conditions: sensors.conditions())
        w.run(30)
        XCTAssertTrue(phone.holding)
        XCTAssertFalse(w.server.github.entries.isEmpty)

        sensors.setForeground(false)
        phone.conditions = sensors.conditions()
        phone.client.releaseNow(reason: "background")
        let releasedAt = w.server.now
        XCTAssertEqual(phone.handoffUploads, 1, "the hand-over is made on the way out")
        w.run(120)
        XCTAssertFalse(phone.holding)
        XCTAssertLessThanOrEqual(w.server.github.last(of: phone.id) ?? 0, releasedAt, "no GitHub request after the release")
    }

    /// L2: Mac asleep, phone foreground holder, then background: the VM agent takes over within 20 s.
    func testAgentTakesOverFromABackgroundedPhoneWithinTwentySeconds() {
        let w = TestWorld()
        let mac = w.add(.mac, conditions: DeviceConditions(availability: .asleep, userActive: false, canRunInBackground: true))
        let sensors = phoneSensors(foreground: true)
        let phone = w.add(.ios, conditions: sensors.conditions())
        let vm = w.add(.agentVM)
        w.run(40)
        XCTAssertTrue(phone.holding); XCTAssertFalse(mac.holding)
        sensors.setForeground(false)
        phone.conditions = sensors.conditions()
        phone.client.releaseNow(reason: "background")
        let at = w.server.now
        var took: Int64?
        for _ in 0..<30 { w.run(1); if vm.holding { took = w.server.now - at; break } }
        XCTAssertNotNil(took)
        XCTAssertLessThanOrEqual(took ?? .max, 20_000)
    }

    /// Back in the foreground the phone is a candidate again, but a Mac that is awake and in use stays the holder (score 100+ against the phone's).
    func testReturningToTheForegroundDoesNotStealTheLeaseFromAnActiveMac() {
        let w = TestWorld()
        let mac = w.add(.mac, conditions: DeviceConditions(userActive: true, canRunInBackground: true))
        let sensors = phoneSensors(foreground: false)
        let phone = w.add(.ios, conditions: sensors.conditions())
        w.run(30)
        XCTAssertTrue(mac.holding)
        sensors.setForeground(true)
        phone.conditions = sensors.conditions()
        w.run(200)
        XCTAssertTrue(mac.holding); XCTAssertFalse(phone.holding)
    }
}
