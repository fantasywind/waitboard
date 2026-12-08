import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import WaitBoardCore

/// Answers by URL, so parallel requests do not depend on arrival order.
final class URLRouteTransport: HTTPTransport {
    var routes: [(match: String, reply: HTTPReply)] = []
    private(set) var urls: [String] = []
    private let lock = NSLock()
    func send(_ request: URLRequest) throws -> HTTPReply {
        let url = request.url?.absoluteString ?? ""
        lock.lock(); urls.append(url); lock.unlock()
        return routes.first { url.contains($0.match) }?.reply ?? HTTPReply(status: 404, headers: [:], body: Data("{}".utf8))
    }
    func json(_ match: String, _ body: String, status: Int = 200) { routes.append((match, HTTPReply(status: status, headers: [:], body: Data(body.utf8)))) }
}

func runJSON(_ id: Int, name: String = "CI", sha: String = "abc1234def5678abc1234def5678abc1234def56", status: String = "in_progress",
             conclusion: String? = nil, pr: Int? = nil, updated: Date = t0) -> String {
    let iso = ISO8601DateFormatter()
    return """
    {"id":\(id),"name":"\(name)","head_sha":"\(sha)","head_branch":"feat","event":"push","status":"\(status)","conclusion":\(conclusion.map { "\"\($0)\"" } ?? "null"),
     "html_url":"https://github.com/Acme/Widget/actions/runs/\(id)","created_at":"\(iso.string(from: t0.addingTimeInterval(-300)))","updated_at":"\(iso.string(from: updated))",
     "pull_requests":[\(pr.map { "{\"number\":\($0)}" } ?? "")]}
    """
}


// Builders shared by the wait tests.
func waitRun(_ id: Int = 9, status: String = "in_progress", conclusion: String? = nil, failed: [String] = [], workflow: String = "CI", sha: String = "abc1234def") -> WaitState.Run {
    WaitState.Run(repo: "Acme/Widget", id: id, workflow: workflow, headSha: sha, branch: "feat", event: "push", pr: nil, status: status, conclusion: conclusion,
                  failedJobs: failed, url: "https://github.com/Acme/Widget/actions/runs/\(id)", createdAt: t0.addingTimeInterval(-250), updatedAt: t0)
}
func waitState(_ runs: [WaitState.Run] = [], prs: [WaitState.PR] = [], waits: [WaitState.Ack] = []) -> WaitState {
    WaitState(updatedAt: t0, pollInterval: 15, runs: runs, prs: prs, waits: waits)
}
func waitReq(_ kind: WaitRequest.Kind, run: Int? = nil, pr: Int? = nil, sha: String? = nil, workflow: String? = nil, age: TimeInterval = 10) -> WaitRequest {
    WaitRequest(kind: kind, repo: "acme/widget", run: run, pr: pr, sha: sha, workflow: workflow, createdAt: t0.addingTimeInterval(-age), expiresAt: t0.addingTimeInterval(3600))
}


func waitPR(_ counts: WaitState.Counts, sha: String = "abc1234def", open: Bool = true, failed: [String] = []) -> WaitState.PR {
    WaitState.PR(repo: "Acme/Widget", number: 7, headSha: sha, open: open, url: "https://github.com/Acme/Widget/pull/7", checks: counts, failedChecks: failed, updatedAt: t0)
}

