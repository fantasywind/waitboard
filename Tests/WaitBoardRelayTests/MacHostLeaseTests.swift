// The Mac host agent (`waitboard-agent run --mac-host`, kind agentVM) keeps its relay lease by renewing it.
import XCTest
@testable import WaitBoardRelay

final class MacHostLeaseTests: XCTestCase {
    func testRelayLeaseRenews() {
        let w = TestWorld()
        let agent = w.add(.agentVM)
        w.run(20)
        XCTAssertTrue(agent.holding, "a lone agent takes the lease")
        let epoch = w.server.lease.epoch
        let grantedAt = w.server.lease.grantedAt
        let firstExpiry = w.server.lease.expiresAt
        w.run(300)
        XCTAssertTrue(agent.holding, "still the holder after five minutes")
        XCTAssertEqual(w.server.lease.epoch, epoch, "renewing does not start a new epoch")
        XCTAssertEqual(w.server.lease.holder, agent.id)
        XCTAssertGreaterThan(w.server.lease.expiresAt, firstExpiry + 200_000, "the expiry moved forward with every renewal")
        XCTAssertGreaterThan(w.server.lease.expiresAt, w.clock.serverMs, "the lease has not run out")
        XCTAssertLessThanOrEqual(grantedAt, w.server.lease.grantedAt)
        XCTAssertFalse(agent.stops.contains(.fenced))
    }
}
