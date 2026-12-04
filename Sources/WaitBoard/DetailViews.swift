// Detail pop-ups, opened by resting the pointer on a row: CI run, merge train and runner queue.
import SwiftUI
import WaitBoardCore

struct DetailView: View {
    @ObservedObject var model: PanelModel
    /// Snapshot only: a Gantt segment whose tooltip is shown without a pointer
    var previewPick: GanttPick? = nil

    var body: some View {
        let board = model.board
        Group {
            switch model.selected {
            case .ci(let id)?: if let r = board.ci.first(where: { $0.id == id }) { CIDetail(model: model, row: r) }
            case .train(let id)?: if let t = board.train.first(where: { $0.id == id }) { TrainDetail(row: t) }
            case .trainLine(let id)?: if let t = board.trainStatus.first(where: { $0.id == id }) { TrainStatusDetail(row: t, now: model.now) }
            case .runner(let org)?:
                RunnerDetail(model: model, org: org, previewPick: previewPick, groups: RunnerSummary.sorted(board.runners.filter { ($0.org.isEmpty ? $0.name : $0.org) == org }))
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

/// The merge train of one repo: the train PR, its members, who waits, who was sent back, the last release and the last sign of life.
struct TrainStatusDetail: View {
    let row: TrainStatusRow
    let now: Date
    private static let listLimit = 8

    private func list(_ lines: [TrainLine], marksMerged: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(lines.prefix(Self.listLimit))) { l in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("#\(l.number)").font(.system(size: 12, weight: .medium)).foregroundColor(marksMerged && l.merged ? Ink.tertiary : .primary)
                    Text(marksMerged && l.merged ? L("merged") : l.title).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                .onTapGesture { openURLString(l.url) }
            }
            if lines.count > Self.listLimit { Text(LF("%d more", lines.count - Self.listLimit)).font(.system(size: 12)).foregroundColor(Ink.tertiary) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DetailTitle(title: row.repo, subtitle: row.driver.map { LF("Driver %@", $0) } ?? "")
            Text(row.text).font(.system(size: 12)).foregroundColor(row.stalled ? Ink.attention : .secondary).fixedSize(horizontal: false, vertical: true)
            if let n = row.trainNumber {
                Block(title: L("Train PR")) {
                    Text("#\(n) \(row.trainTitle)").font(.system(size: 12)).foregroundColor(.secondary).lineLimit(2)
                }
            }
            if !row.members.isEmpty { Block(title: L("Members")) { list(row.members, marksMerged: true) } }
            // with a train out, the members above are already listed: here only those that have not boarded
            let onTrain = Set(row.members.map(\.number))
            let waiting = row.waiting.filter { !onTrain.contains($0.number) }
            if !waiting.isEmpty { Block(title: onTrain.isEmpty ? L("Waiting PRs") : L("Not on the train yet")) { list(waiting) } }
            if !row.removed.isEmpty { Block(title: L("Removed PRs")) { list(row.removed) } }
            if row.lastRelease != nil || row.lastActivity != nil {
                VStack(alignment: .leading, spacing: 4) {
                    if let r = row.lastRelease { KV(left: row.releaseLabel, right: TrainText.clock(r, now: nil)) }
                    if let a = row.lastActivity { KV(left: L("Last activity"), right: TrainText.clock(a, now: nil) + " · " + TrainText.ago(now.timeIntervalSince(a)), rightColor: row.stalled ? Ink.attention : .secondary) }
                }
            }
            HStack(spacing: 6) {
                if row.trainURL != nil { ActionPill(title: L("Open train PR")) { openURLString(row.url) } }
                Spacer()
            }
        }
        .padding(14)
    }
}

struct RunnerDetail: View {
    @ObservedObject var model: PanelModel
    let org: String
    /// Snapshot only: the job whose tooltip is shown without a pointer
    let previewPick: GanttPick?
    let groups: [RunnerGroupRow]

    private struct Entry: Identifiable { let id: Int; let title: String; let trailing: String; let attention: Bool }

    var body: some View {
        let members = (groups.first?.members ?? []).sorted { (RunnerSummary.archOrder($0.arch), $0.name) < (RunnerSummary.archOrder($1.arch), $1.name) }
        let history = model.board.runnerHistory[org]
        let chart = history.map { model.chart(for: $0) }
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(org).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                Picker(L("Hours shown"), selection: $model.ganttHours) {
                    Text("12h").tag(12)
                    Text("24h").tag(24)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 96)
            }
            if groups.contains(where: \.accessDenied) {
                Text(L("Listing this organization's runners needs organization admin access; CI checks and queued jobs are not affected."))
                    .font(.system(size: 11)).foregroundColor(Ink.tertiary).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
            }
            if let chart, !chart.groups.isEmpty {
                GanttChartView(chart: chart, preview: previewPick).padding(.top, 12)
                legend(chart).padding(.top, 10)
                if !chart.rangeLine.isEmpty { Text(chart.rangeLine).font(.system(size: 10)).foregroundColor(Ink.tertiary).padding(.top, 8) }
            } else {
                Text(L("No data")).font(.system(size: 12)).foregroundColor(.secondary).padding(.top, 10)
            }
            current(history, groups: groups).padding(.top, 10)
            if !members.isEmpty {
                Block(title: L("Runners")) {
                    ForEach(members) { m in
                        HStack(spacing: 8) {
                            Text(m.name).font(.system(size: 12)).lineLimit(1).frame(width: 118, alignment: .leading)
                            Text(m.arch).font(.system(size: 12)).foregroundColor(.secondary).frame(width: 52, alignment: .leading)
                            Spacer(minLength: 4)
                            memberStatus(m, chart: chart)
                        }
                    }
                }
                .padding(.top, 10)
            }
            Text(L("The queue order is inferred: GitHub does not publish an organization's queue order, so jobs are sorted by creation time here and only repos WaitBoard watches are counted."))
                .font(.system(size: 11)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }

    /// A busy runner shows its project (colour dot as in the chart legend), job and time so far; without a visible job it stays "Busy" with a grey note.
    @ViewBuilder private func memberStatus(_ m: RunnerMember, chart: GanttChart?) -> some View {
        if let job = m.job {
            let slot = chart?.legend.first { $0.slot < Gantt.paletteSize && $0.name == job.repo }?.slot ?? Gantt.paletteSize
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2).fill(GanttPalette.color(slot)).frame(width: 8, height: 8)
                Text(job.repo).font(.system(size: 12)).lineLimit(1).layoutPriority(2)
                Text("· \(job.name)").font(.system(size: 12)).foregroundColor(.secondary).lineLimit(1).truncationMode(.tail).layoutPriority(0)
                Text("· " + Fmt.duration(model.now.timeIntervalSince(job.startedAt))).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(1).fixedSize().layoutPriority(3)
            }
        } else if m.busy {
            HStack(spacing: 6) {
                Text(L("Not a watched repo")).font(.system(size: 11)).foregroundColor(Ink.tertiary).lineLimit(1)
                Text(m.status).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(1).fixedSize().frame(minWidth: 44, alignment: .trailing)
            }
        } else {
            Text(m.status).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(1).fixedSize().frame(minWidth: 44, alignment: .trailing)
        }
    }

    private func legend(_ chart: GanttChart) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 20), GridItem(.flexible())], alignment: .leading, spacing: 5) {
            ForEach(Array(chart.legend.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2).fill(GanttPalette.color(item.slot)).frame(width: 8, height: 8)
                    Text(item.name).font(.system(size: 11)).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(LF("legend.hours", String(format: "%.1f", item.seconds / 3600))).font(.system(size: 11)).foregroundColor(.secondary)
                }
            }
        }
    }

    /// Running jobs and the longest waiting ones, three each.
    @ViewBuilder private func current(_ history: RunnerHistory?, groups: [RunnerGroupRow]) -> some View {
        let now = model.now
        let archs = history.map { Set(Gantt.visibleArchs($0)) } ?? []
        let jobs = (history?.jobs ?? []).filter { archs.contains($0.arch) }
        let running = jobs.filter(\.isRunning).sorted { ($0.startedAt ?? now) < ($1.startedAt ?? now) }
        let waiting = jobs.filter(\.isWaiting).sorted { ($0.queuedAt, $0.id) < ($1.queuedAt, $1.id) }
        let runningRows = running.prefix(3).map { Entry(id: $0.id, title: "\($0.repoName) / \($0.jobName)", trailing: Fmt.duration(now.timeIntervalSince($0.startedAt ?? now)), attention: false) }
        let queueRows: [Entry] = history == nil
            ? groups.flatMap(\.queue).prefix(3).enumerated().map { Entry(id: $0, title: $1.left, trailing: $1.right, attention: false) }
            : waiting.prefix(3).map { Entry(id: $0.id, title: "\($0.repoName) / \($0.jobName)", trailing: Fmt.duration($0.wait(now: now)), attention: $0.wait(now: now) > RunnerSummary.queueAttention) }
        let more = history == nil ? max(0, (groups.map(\.queueMore).max() ?? 0)) : max(0, waiting.count - 3)
        if !runningRows.isEmpty || !queueRows.isEmpty {
            HStack(alignment: .top, spacing: 20) {
                list(L("Running now"), runningRows, more: 0)
                list(Copy.queued, queueRows, more: more)
            }
            .padding(.top, 10)
            .overlay(alignment: .top) { Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 0.5) }
        }
    }

    private func list(_ title: String, _ rows: [Entry], more: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.system(size: 10)).foregroundColor(Ink.tertiary).padding(.bottom, 3)
            ForEach(rows) { r in
                HStack {
                    Text(r.title).font(.system(size: 11)).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(r.trailing).font(.system(size: 11)).foregroundColor(r.attention ? Ink.attention : .secondary).lineLimit(1)
                }
                .frame(height: 18)
            }
            if rows.isEmpty { Text("—").font(.system(size: 11)).foregroundColor(Ink.tertiary).frame(height: 18) }
            if more > 0 { Text(LF("…%d more", more)).font(.system(size: 11)).foregroundColor(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
