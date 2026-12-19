#if canImport(Darwin)
import XCTest
@testable import WaitBoardRelay

final class ClaimSlotTests: XCTestCase {
    private func claim(_ fp: String) -> PendingClaim { PendingClaim(name: "n-\(fp)", kind: "ios", fingerprint: fp) }

    /// The user reads claim "aa"; a later poll brings "bb". "bb" is not shown, and an approval can only ever name what was shown.
    func testALateClaimNeverReplacesTheOneOnScreen() {
        var slot = ClaimSlot<String>()
        XCTAssertTrue(slot.offer("first", shown: claim("aa")))
        XCTAssertFalse(slot.offer("second", shown: claim("bb")), "a late answer is dropped")
        XCTAssertEqual(slot.shown?.fingerprint, "aa")
        XCTAssertNil(slot.take(matching: "bb"), "the fingerprint of a claim that was never shown approves nothing")
        XCTAssertEqual(slot.take(matching: "aa"), "first")
        XCTAssertNil(slot.take(matching: "aa"), "handed out once: a second tap does not approve twice")
    }

    func testClearingMakesRoomForTheNextPairing() {
        var slot = ClaimSlot<String>()
        XCTAssertTrue(slot.offer("first", shown: claim("aa")))
        slot.clear()
        XCTAssertNil(slot.shown)
        XCTAssertNil(slot.take(matching: "aa"))
        XCTAssertTrue(slot.offer("next", shown: claim("cc")))
        XCTAssertEqual(slot.take(matching: "cc"), "next")
    }

    func testNothingIsApprovedWithoutAClaim() {
        var slot = ClaimSlot<String>()
        XCTAssertNil(slot.take(matching: ""))
        XCTAssertNil(slot.take(matching: "aa"))
    }

    /// `stopLocal()` clears from whichever thread stops the runtime while the main queue offers and takes: two users of the slot never overlap.
    func testLockedClaimNeverLetsTwoThreadsInsideAtOnce() {
        let slot = LockedClaim<String>()
        let inside = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        var order: [String] = []
        let orderLock = NSLock()
        func note(_ s: String) { orderLock.lock(); order.append(s); orderLock.unlock() }
        let done = DispatchGroup()
        DispatchQueue.global().async(group: done) {
            slot.with { _ in note("a-in"); inside.signal(); release.wait(); note("a-out") }
        }
        inside.wait()
        DispatchQueue.global().async(group: done) { slot.clear(); note("b") }
        Thread.sleep(forTimeInterval: 0.2)
        note("main-check")
        release.signal()
        done.wait()
        XCTAssertEqual(order, ["a-in", "main-check", "a-out", "b"], "the clear waited for the first user to leave")
    }

    func testLockedClaimKeepsTheSlotRules() {
        let slot = LockedClaim<String>()
        XCTAssertTrue(slot.offer("x", shown: claim("aa")))
        XCTAssertFalse(slot.offer("y", shown: claim("bb")))
        XCTAssertEqual(slot.shown?.fingerprint, "aa")
        XCTAssertNil(slot.take(matching: "bb"))
        slot.clear()
        XCTAssertNil(slot.shown)
    }
}
#endif
