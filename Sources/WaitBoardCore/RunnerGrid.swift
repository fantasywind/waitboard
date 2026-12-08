// The runner grid: one cell per runner, grouped by organization and architecture, as the Runner tab of the phone draws it.
// Pure functions over `BoardState`, so the grouping and the state of each cell can be tested without a screen.
import Foundation

/// What a cell says about one runner. The two `estimated` states are guesses from recent jobs (the runner list is not readable).
public enum RunnerCellState: String, Equatable {
    case busy, idle, offline, estimatedBusy, estimatedIdle

    public var isBusy: Bool { self == .busy || self == .estimatedBusy }
    public var isEstimated: Bool { self == .estimatedBusy || self == .estimatedIdle }
}

public struct RunnerCell: Identifiable, Equatable {
    public let id: String
    /// Empty for an estimated cell: nothing is known about the runner behind it.
    public let name: String
    public let arch: String
    public let state: RunnerCellState
    public let job: RunnerMemberJob?

    public init(id: String, name: String, arch: String, state: RunnerCellState, job: RunnerMemberJob?) {
        self.id = id; self.name = name; self.arch = arch; self.state = state; self.job = job
    }

    /// The cell of one runner of the member table.
    public init(member m: RunnerMember) {
        self.init(id: m.name, name: m.name, arch: RunnerArch.normalize(m.arch),
                  state: m.busy || m.status == L("Busy") ? .busy : (m.status == L("Offline") ? .offline : .idle), job: m.job)
    }
}

/// One architecture of an organization: its cells, and how many of the online ones are busy.
public struct RunnerLane: Identifiable, Equatable {
    public var id: String { arch }
    public let arch: String
    public let cells: [RunnerCell]
    public let estimated: Bool
    public var online: Int { cells.filter { $0.state != .offline }.count }
    public var busy: Int { cells.filter { $0.state.isBusy }.count }
    public var offline: Int { cells.filter { $0.state == .offline }.count }
}

/// One organization: its lanes, its queue and the usage of the last day.
public struct RunnerOrgCard: Identifiable, Equatable {
    public var id: String { org }
    public let org: String
    public let lanes: [RunnerLane]
    public let queued: Int
    public let oldestWait: TimeInterval
    public let accessDenied: Bool
    public let util: [Double?]
    public let groups: [RunnerGroupRow]

    public var busy: Int { lanes.reduce(0) { $0 + $1.busy } }
    public var online: Int { lanes.reduce(0) { $0 + $1.online } }
    public var isEstimated: Bool { lanes.contains(where: \.estimated) }
    /// Only a queue that has waited past `RunnerSummary.queueAttention` asks for a look.
    public var queueNeedsAttention: Bool { queued > 0 && oldestWait > RunnerSummary.queueAttention }
    public var hasUtil: Bool { util.contains { $0 != nil } }
}

public enum RunnerGrid {
    /// Every organization of the board, in the order the runner rows came in; an organization without any readable or estimated runner keeps its card (queue or permission note).
    public static func orgs(_ board: BoardState) -> [RunnerOrgCard] {
        let order = board.runners.reduce(into: [String]()) { acc, g in let o = orgName(g); if !acc.contains(o) { acc.append(o) } }
        return order.map { org in
            let groups = RunnerSummary.sorted(board.runners.filter { orgName($0) == org })
            let denied = groups.contains(where: \.accessDenied)
            let history = board.runnerHistory[org]
            var lanes = lanes(members: groups.first(where: { !$0.members.isEmpty })?.members ?? [], hiddenArchs: groups)
            if lanes.isEmpty || denied { lanes += estimatedLanes(history?.estimatedNow ?? [], skipping: lanes.map(\.arch)) }
            return RunnerOrgCard(org: org, lanes: lanes, queued: RunnerSummary.queuedCount(groups), oldestWait: groups.map(\.oldestWait).max() ?? 0,
                                 accessDenied: denied, util: history?.util ?? [], groups: groups)
        }
    }

    static func orgName(_ g: RunnerGroupRow) -> String { g.org.isEmpty ? g.name : g.org }

    /// Members grouped by architecture (x64, ARM64, the rest); busy ones first inside a lane, then idle, then offline, each by name.
    /// Only the architectures that still have a group row are listed: the rest were hidden in the settings.
    static func lanes(members: [RunnerMember], hiddenArchs groups: [RunnerGroupRow]) -> [RunnerLane] {
        let shown = Set(groups.filter { !$0.arch.isEmpty }.map { RunnerArch.normalize($0.arch) })
        let byArch = Dictionary(grouping: members) { RunnerArch.normalize($0.arch) }
        return byArch.keys
            .filter { shown.isEmpty || shown.contains($0) }
            .sorted { (RunnerSummary.archOrder($0), $0) < (RunnerSummary.archOrder($1), $1) }
            .map { arch in
                let cells = (byArch[arch] ?? []).map { RunnerCell(member: $0) }.sorted { (rank($0.state), $0.name) < (rank($1.state), $1.name) }
                return RunnerLane(arch: arch, cells: cells, estimated: false)
            }
    }

    static func estimatedLanes(_ estimates: [EstimatedCapacity], skipping: [String]) -> [RunnerLane] {
        estimates.filter { !skipping.contains($0.arch) && $0.total > 0 }.map { e in
            let cells = (0..<e.total).map { i in
                RunnerCell(id: "\(e.arch)#\(i)", name: "", arch: e.arch, state: i < e.busy ? .estimatedBusy : .estimatedIdle, job: nil)
            }
            return RunnerLane(arch: e.arch, cells: cells, estimated: true)
        }
    }

    private static func rank(_ s: RunnerCellState) -> Int {
        switch s { case .busy, .estimatedBusy: return 0; case .idle, .estimatedIdle: return 1; case .offline: return 2 }
    }

    /// The colour slot of each repo named in the chart legend, the grey "other" slot for a repo that is not in it.
    public static func slot(of repo: String, in chart: GanttChart?) -> Int {
        chart?.legend.first { $0.slot < Gantt.paletteSize && $0.name == repo }?.slot ?? Gantt.paletteSize
    }
}
