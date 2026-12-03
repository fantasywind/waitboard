// Detail pop-ups, opened by resting the pointer on a row: CI run, merge train and runner queue.
import SwiftUI
import WaitBoardCore

struct DetailView: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        let board = model.board
        Group {
            switch model.selected {
            case .ci(let id)?: if let r = board.ci.first(where: { $0.id == id }) { CIDetail(model: model, row: r) }
            case .train(let id)?: if let t = board.train.first(where: { $0.id == id }) { TrainDetail(row: t) }
            case .runner(let org)?:
                RunnerDetail(org: org, groups: RunnerSummary.sorted(board.runners.filter { ($0.org.isEmpty ? $0.name : $0.org) == org }))
            case nil: EmptyView()
            }
        }
        .frame(width: Metrics.detailWidth, alignment: .leading)
        .background(model.opaque ? Color(nsColor: .windowBackgroundColor) : Color.clear)
        .contentShape(Rectangle())
        .onHover { model.onHoverPopup($0) }
    }
}

struct DetailTitle: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(2)
            Text(subtitle).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(2)
        }
    }
}

struct KV: View {
    let left: String
    let right: String
    var rightColor: Color = .secondary
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(left).font(.system(size: 12)).lineLimit(1)
            Spacer(minLength: 6)
            Text(right).font(.system(size: 12)).foregroundColor(rightColor).lineLimit(1)
        }
    }
}

struct Block<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundColor(.secondary)
            content
        }
    }
}

struct CIDetail: View {
    @ObservedObject var model: PanelModel
    let row: CIRow
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DetailTitle(title: row.detailTitle, subtitle: row.subtitle)
            HStack(alignment: .firstTextBaseline) {
                Text(row.statusText).font(.system(size: 12)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Text(row.elapsedText).font(.system(size: 12)).foregroundColor(Ink.tertiary)
            }
            Block(title: L("Checks")) {
                ForEach(row.checks) { c in
                    HStack(spacing: 8) {
                        Text(c.name).font(.system(size: 12)).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(c.status.label).font(.system(size: 12)).foregroundColor(c.status.textColor)
                        Text(c.timeText).font(.system(size: 12)).foregroundColor(.secondary).frame(width: 78, alignment: .trailing)
                    }
                }
            }
            if let eta = row.etaText {
                Block(title: L("How the estimate is computed")) { Text(eta).font(.system(size: 12)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            if !row.sessionText.isEmpty { Text(row.sessionText).font(.system(size: 11)).foregroundColor(.secondary) }
            HStack(spacing: 6) {
                if let pr = row.prLinkURL { ActionPill(title: L("Open PR")) { openURLString(pr) } }
                if let run = row.runURL { ActionPill(title: L("Open run")) { openURLString(run) } }
                Spacer()
                Toggle(L("Notify me when done"), isOn: Binding(get: { row.notifyOn }, set: { _ in model.onToggleNotify(row.id) }))
                    .toggleStyle(.checkbox).font(.system(size: 12))
            }
        }
        .padding(14)
    }
}

struct TrainDetail: View {
    let row: TrainRow
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DetailTitle(title: row.title, subtitle: row.prTitle)
            Text(row.statusText).font(.system(size: 12)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            let note = row.note.trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty {
                Block(title: row.isOut ? L("Why it was removed (the train comment)") : L("Train comment (original)")) {
                    Text(note).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(14).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            if !row.sessionNames.isEmpty {
                Block(title: L("Related sessions")) { ForEach(Array(NSOrderedSet(array: row.sessionNames)) as? [String] ?? row.sessionNames, id: \.self) { Text($0).font(.system(size: 12)) } }
            }
            HStack(spacing: 6) {
                if let url = row.url { ActionPill(title: L("Open PR")) { openURLString(url) } }
                Spacer()
            }
        }
        .padding(14)
    }
}

struct RunnerDetail: View {
    let org: String
    let groups: [RunnerGroupRow]
    var body: some View {
        let members = (groups.first?.members ?? []).sorted { (RunnerSummary.archOrder($0.arch), $0.name) < (RunnerSummary.archOrder($1.arch), $1.name) }
        let running = groups.flatMap(\.running)
        let queue = groups.reduce(into: [RunnerLine]()) { acc, g in g.queue.forEach { l in if !acc.contains(where: { $0.left == l.left }) { acc.append(l) } } }
        VStack(alignment: .leading, spacing: 12) {
            DetailTitle(title: org, subtitle: RunnerSummary.orgText(groups))
            if !members.isEmpty {
                Block(title: "Runner") {
                    ForEach(members) { m in
                        HStack(spacing: 8) {
                            Text(m.name).font(.system(size: 12)).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(m.arch).font(.system(size: 12)).foregroundColor(.secondary).frame(width: 52, alignment: .leading)
                            Text(m.status).font(.system(size: 12)).foregroundColor(.secondary).frame(width: 36, alignment: .trailing)
                        }
                    }
                }
            }
            if !running.isEmpty { Block(title: L("Running now")) { ForEach(running) { KV(left: $0.left, right: $0.right) } } }
            if !queue.isEmpty {
                Block(title: L("Queued (by creation time)")) {
                    ForEach(queue) { KV(left: $0.left, right: $0.right) }
                    let more = groups.map(\.queueMore).max() ?? 0
                    if more > 0 { Text(LF("…%d more", more)).font(.system(size: 12)).foregroundColor(.secondary) }
                }
            }
            Text(L("The queue order is inferred: GitHub does not publish an organization's queue order, so jobs are sorted by creation time here and only repos WaitBoard watches are counted."))
                .font(.system(size: 11)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
    }
}
