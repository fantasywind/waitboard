// Observable state behind the panel and the detail pop-ups.
import AppKit
import SwiftUI
import WaitBoardAgentLink
import WaitBoardCore

/// What a detail pop-up shows; opened by resting the pointer on a row, closed by leaving the row and the pop-up.
enum DetailTarget: Hashable {
    case ci(String)
    case train(String)
    /// The status row of a merge train repo (lowercased slug)
    case trainLine(String)
    case runner(String)

    func exists(in board: BoardState) -> Bool {
        switch self {
        case .ci(let id): return board.ci.contains { $0.id == id }
        case .train(let id): return board.train.contains { $0.id == id }
        case .trainLine(let id): return board.trainStatus.contains { $0.id == id }
        case .runner(let org): return board.runners.contains { $0.org.isEmpty ? $0.name == org : $0.org == org }
        }
    }

    /// The target a notification's row key points at, if the board still has it.
    static func resolve(rowKey: String, in board: BoardState) -> DetailTarget? {
        [DetailTarget.ci(rowKey), .train(rowKey), .trainLine(rowKey), .runner(rowKey)].first { $0.exists(in: board) }
    }
}

/// Where each row sits in the panel (top-left origin), so a pop-up can line up with its row.
struct RowFrames: PreferenceKey {
    static var defaultValue: [DetailTarget: CGRect] { [:] }
    static func reduce(value: inout [DetailTarget: CGRect], nextValue: () -> [DetailTarget: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

final class PanelModel: ObservableObject {
    @Published var board: BoardState
    /// The row whose pop-up is open
    @Published var selected: DetailTarget?
    @Published var now = Date()
    @Published var mutedUntil: Date?
    /// A poll is running (any cause); the header shows it.
    @Published var isPolling = false
    /// The agent's board while the app listens to waitboard-agent; nil in standalone mode.
    @Published var agent: AgentSnapshot?
    /// Why the last change through the agent did not happen (nil when it did or none was tried)
    @Published var agentNotice: (title: String, text: String)?
    /// Hours the runner Gantt chart covers (12 or 24)
    @Published var ganttHours = 12
    private var charts: [String: (key: String, chart: GanttChart)] = [:]
    /// Rows keep the place they had when the panel opened; new rows go to the end.
    private var order: [String: Int] = [:]
    var opaque = false
    /// The departure dashboard of the merge train card
    let dash = TrainDashModel()

    var onRefresh: () -> Void = {}
    var onToggleNotify: (String) -> Void = { _ in }
    var onMute: () -> Void = {}
    var onSettings: () -> Void = {}
    var onQuit: () -> Void = {}
    /// The pointer entered (true) or left a row.
    var onHoverRow: (DetailTarget, Bool) -> Void = { _, _ in }
    /// The pointer entered or left the open pop-up.
    var onHoverPopup: (Bool) -> Void = { _ in }
    /// Row click: the primary action, i.e. the GitHub page behind the row.
    var onOpenURL: (String?) -> Void = { _ in }
    /// Row positions in the panel, kept for lining pop-ups up with their rows
    var rowFrames: [DetailTarget: CGRect] = [:]

    init(board: BoardState) { self.board = board }

    /// The chart of an organization for the hours chosen, built once per poll and not on every redraw of the pop-up.
    func chart(for history: RunnerHistory) -> GanttChart {
        let key = "\(ganttHours)|\(history.now.timeIntervalSince1970)|\(history.jobs.count)"
        if let c = charts[history.org], c.key == key { return c.chart }
        let chart = Gantt.build(history, hours: ganttHours)
        charts[history.org] = (key, chart)
        return chart
    }

    func freezeOrder() {
        order = [:]
        board.ci.map(\.id).enumerated().forEach { order[$1] = $0 }
    }

    func stable<T>(_ rows: [T], id: (T) -> String) -> [T] {
        guard !order.isEmpty else { return rows }
        return rows.enumerated().sorted { a, b in
            (order[id(a.element)] ?? 10_000 + a.offset) < (order[id(b.element)] ?? 10_000 + b.offset)
        }.map(\.element)
    }
}

/// Colour is kept for what needs the user's attention: a failure (red) and a queue waiting too long or a PR moved out of the train (orange).
/// Everything else is greyscale: primary, secondary, tertiary.
enum Ink {
    static let fail = Color(nsColor: .systemRed)
    static let attention = Color(nsColor: .systemOrange)
    static let primary = Color.primary
    static let secondary = Color.secondary
    static let tertiary = Color(nsColor: .tertiaryLabelColor)
    static let faint = Color(nsColor: .quaternaryLabelColor)
}

extension CheckStatus {
    /// Progress bar: passed green, failed red, running blue, queued pale, so progress reads at a glance.
    var segmentColor: Color {
        switch self {
        case .pass: return Color(nsColor: .systemGreen)
        case .fail: return Ink.fail
        case .run: return Color(nsColor: .systemBlue)
        case .queue, .cancelled: return Ink.faint
        }
    }
    /// Only in the check list of a pop-up, where each check is read one by one.
    var textColor: Color {
        switch self {
        case .fail: return Ink.fail
        case .pass: return Color(nsColor: .systemGreen)
        case .run: return Color(nsColor: .systemBlue)
        case .queue, .cancelled: return Ink.secondary
        }
    }
}
