import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import WaitBoardCore

let t0 = Date(timeIntervalSince1970: 1_800_000_000)
let repoA = RepoRef(owner: "Acme", name: "Widget")

func makeSession(_ id: String = "s1", name: String = "Widget work", phase: SessionPhase = .working,
                 prs: [Int] = [], repo: RepoRef = repoA, updated: Date? = nil, finished: Date? = nil) -> Session {
    Session(id: id, name: name, phase: phase, cwd: "/tmp/\(id)",
            children: prs.map { SessionChild(id: "\($0)", href: "https://github.com/\(repo.slug)/pull/\($0)", kind: "pr", title: nil) },
            updatedAt: updated ?? t0, lastTerminalAt: finished, cliVersion: "2.1.0")
}

func check(_ name: String, _ st: CheckStatus, start: TimeInterval? = nil, end: TimeInterval? = nil, wf: String? = "CI") -> CheckItem {
    CheckItem(name: name, status: st, startedAt: start.map { t0.addingTimeInterval($0) }, completedAt: end.map { t0.addingTimeInterval($0) },
              url: nil, workflow: wf, runURL: "https://github.com/Acme/Widget/actions/runs/1")
}

func snapshot(pr: Int, sha: String = "abc1234def", checks: [CheckItem], labels: [String] = [], open: Bool = true,
              repo: RepoRef = repoA, fetched: Date? = nil) -> CheckSnapshot {
    CheckSnapshot(target: .pr(repo, pr), prTitle: "PR \(pr)", prURL: "https://github.com/\(repo.slug)/pull/\(pr)", prOpen: open, isDraft: false,
                  headRef: "feat-\(pr)", labels: labels, comments: [], sha: sha, headline: "msg", committedAt: t0.addingTimeInterval(-3000),
                  checks: checks, fetchedAt: fetched ?? t0)
}

func makeJob(_ id: Int, created: TimeInterval, status: String = "queued", sha: String = "abc1234def", labels: [String] = ["self-hosted", "Linux", "X64"],
             runner: String? = nil, repo: RepoRef = repoA) -> ActionJob {
    ActionJob(id: id, runID: 1, repo: repo, name: "gate/test", labels: labels, status: status, createdAt: t0.addingTimeInterval(created),
              startedAt: status == "in_progress" ? t0.addingTimeInterval(created + 60) : nil, runnerName: runner, workflow: "Required gates",
              runNumber: 25, runURL: "https://github.com/Acme/Widget/actions/runs/1", headSHA: sha, headBranch: "feat")
}

func makeRunner(_ id: Int, name: String, busy: Bool, labels: [String] = ["self-hosted", "Linux", "X64"], org: String = "Acme") -> ActionRunner {
    ActionRunner(id: id, org: org, name: name, online: true, busy: busy, labels: labels)
}

func input(sessions: [Session], snaps: [CheckSnapshot] = [], now: Date? = nil, queue: QueueSnapshot = .empty, prefs: Prefs = Prefs()) -> BoardInput {
    BoardInput(now: now ?? t0, sessions: sessions, snapshots: Dictionary(uniqueKeysWithValues: snaps.map { ($0.target, $0) }), queue: queue, prefs: prefs, trainIntegrators: ["acme/widget": ["train-bot"]])
}

/// The fetchers send several requests at once, so the arrays are only touched under the lock: unguarded, they corrupt the heap
/// and the test run dies later, somewhere else.
final class MockTransport: HTTPTransport {
    var replies: [HTTPReply] = []
    private(set) var requests: [URLRequest] = []
    private let lock = NSLock()
    func send(_ request: URLRequest) throws -> HTTPReply {
        lock.lock(); defer { lock.unlock() }
        requests.append(request)
        return replies.isEmpty ? HTTPReply(status: 500, headers: [:], body: Data()) : replies.removeFirst()
    }
}

/// The repo's Resources folder (the .lproj directories), found from this file's location.
let resourcesURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")

/// Tests run with the language pinned, so they do not depend on the machine's language: Traditional Chinese unless a subclass says otherwise.
class LocalizedTestCase: XCTestCase {
    class var language: String { "zh-Hant" }

    override func setUp() {
        super.setUp()
        XCTAssertTrue(Loc.pin(language: Self.language, resources: resourcesURL))
    }

    override func tearDown() {
        Loc.unpin()
        super.tearDown()
    }
}
