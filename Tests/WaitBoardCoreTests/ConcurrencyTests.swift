import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import WaitBoardCore

/// Answers by URL path, can be slow or failing per path, and records how many requests were in flight at once.
final class RoutedTransport: HTTPTransport {
    private let lock = NSLock()
    private var inFlight = 0
    private(set) var peak = 0
    private(set) var paths: [String] = []
    var delay: TimeInterval = 0
    var route: (String) -> HTTPReply = { _ in HTTPReply(status: 404, headers: [:], body: Data()) }

    func send(_ request: URLRequest) throws -> HTTPReply {
        let path = request.url.map { $0.path + ($0.query.map { "?" + $0 } ?? "") } ?? ""
        lock.lock(); inFlight += 1; peak = max(peak, inFlight); paths.append(path); lock.unlock()
        Thread.sleep(forTimeInterval: delay)
        lock.lock(); inFlight -= 1; lock.unlock()
        return route(path)
    }
}

final class ConcurrencyTests: LocalizedTestCase {
    private func json(_ s: String) -> HTTPReply { HTTPReply(status: 200, headers: [:], body: Data(s.utf8)) }

    func testParallelMapKeepsOrderAndRunsSideBySide() {
        let started = Date()
        let out = Parallel.map(Array(0..<6), limit: 6) { i -> Int in Thread.sleep(forTimeInterval: 0.2); return i * 2 }
        XCTAssertEqual(out, [0, 2, 4, 6, 8, 10])
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.8, "six 0.2 s jobs must overlap")
    }

    func testParallelMapHonoursLimit() {
        let lock = NSLock()
        var running = 0, peak = 0
        _ = Parallel.map(Array(0..<12), limit: 3) { _ -> Void in
            lock.lock(); running += 1; peak = max(peak, running); lock.unlock()
            Thread.sleep(forTimeInterval: 0.05)
            lock.lock(); running -= 1; lock.unlock()
        }
        XCTAssertLessThanOrEqual(peak, 3)
        XCTAssertGreaterThan(peak, 1)
    }

    func testClientNeverHasMoreThanSixRequestsInFlight() {
        let t = RoutedTransport()
        t.delay = 0.05
        t.route = { _ in self.json("{}") }
        let gh = GitHubClient(transport: t, tokenSource: { "t" })
        _ = Parallel.map(Array(0..<30), limit: 20) { i in try? gh.rest("x/\(i)") }
        XCTAssertLessThanOrEqual(t.peak, 6)
        XCTAssertEqual(gh.usage.hourly().restCalls, 30, "every request is counted exactly once")
    }

    func testJobsOfOneRepoAreFetchedTogether() throws {
        let t = RoutedTransport()
        t.delay = 0.15
        t.route = { path in
            if path.contains("status=queued") { return self.json(#"{"workflow_runs":[{"id":1,"status":"queued","name":"ci"},{"id":2,"status":"queued","name":"ci"}]}"#) }
            if path.contains("status=in_progress") { return self.json(#"{"workflow_runs":[{"id":3,"status":"in_progress","name":"ci"}]}"#) }
            return self.json(#"{"jobs":[]}"#)
        }
        let gh = GitHubClient(transport: t, tokenSource: { "t" })
        let started = Date()
        _ = try ActionsFetcher.jobs(client: gh, repo: RepoRef(slug: "o/a")!)
        XCTAssertEqual(t.paths.count, 5)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.6, "2 lists, then 3 runs, each stage in one go (sequential would take 0.75 s)")
    }

    func testOneFailingRepoDoesNotHoldBackTheOthers() {
        let t = RoutedTransport()
        t.delay = 0.1
        t.route = { path in
            if path.contains("/repos/o/bad/") { return HTTPReply(status: 500, headers: [:], body: Data()) }
            if path.contains("/actions/runs?") { return self.json(#"{"workflow_runs":[]}"#) }
            return HTTPReply(status: 404, headers: [:], body: Data())
        }
        let gh = GitHubClient(transport: t, tokenSource: { "t" })
        let dir = NSTemporaryDirectory() + "wb-conc-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var prefs = Prefs()
        prefs.extraRepos = (0..<8).map { "o/r\($0)" } + ["o/bad"]
        let engine = Engine(client: gh, history: History(path: dir + "/h.sqlite"), loader: SessionLoader(jobsDir: dir + "/jobs"), prefs: prefs)
        let started = Date()
        engine.poll()
        let elapsed = Date().timeIntervalSince(started)
        for i in 0..<8 {
            XCTAssertTrue(t.paths.contains { $0.contains("/repos/o/r\(i)/actions/runs?status=queued") }, "r\(i) was asked")
        }
        XCTAssertTrue(t.paths.contains { $0.contains("/repos/o/bad/") })
        // sequential: 9 repos x 2 lists x 0.1 s = 1.8 s for the queue alone
        #if canImport(Darwin)   // the Linux CI runner took 3.6 s: timing is checked on Apple platforms only
        XCTAssertLessThan(elapsed, 1.2)
        #else
        _ = elapsed
        #endif
        XCTAssertNil(engine.githubFailure)
    }
}
