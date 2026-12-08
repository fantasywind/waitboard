import SwiftUI
import WaitBoardCore
import WaitBoardPhone

// MARK: - Palette

/// Repo colours of the usage chart, the same low-saturation set as the Mac panel. The last slot is the grey "other".
enum GanttPalette {
    static let slots: [Color] = [
        Color(red: 0.31, green: 0.56, blue: 0.55), Color(red: 0.79, green: 0.64, blue: 0.30), Color(red: 0.60, green: 0.48, blue: 0.65),
        Color(red: 0.56, green: 0.69, blue: 0.54), Color(red: 0.83, green: 0.60, blue: 0.49), Color(red: 0.49, green: 0.53, blue: 0.71),
        Color(red: 0.78, green: 0.78, blue: 0.80),
    ]
    static func color(_ slot: Int) -> Color { slots[min(max(slot, 0), slots.count - 1)] }
}

// MARK: - Runner tab

struct RunnerListView: View {
    @EnvironmentObject var model: PhoneModel
    @EnvironmentObject var env: AppEnv
    @State private var picked: PickedCell?
    @State private var path: [String] = []

    private var cards: [RunnerOrgCard] { RunnerGrid.orgs(model.board ?? BoardState(updatedAt: Date())) }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if cards.isEmpty {
                    ContentUnavailableView(L("No runners"), systemImage: "server.rack", description: Text(L("Runners of the organizations you watch show up here"))).listRowBackground(Color.clear)
                } else {
                    Section { RunnerLegend() }.listRowBackground(Color.clear).listRowInsets(.init(top: 0, leading: 16, bottom: 0, trailing: 16))
                    ForEach(cards) { card in
                        Section {
                            NavigationLink(value: card.org) { RunnerOrgHeader(card: card) }
                            ForEach(card.lanes) { lane in RunnerLaneView(lane: lane, org: card.org) { picked = PickedCell(org: card.org, cell: $0) } }
                            if card.accessDenied { Caption(L("No runner list access")) }
                            if card.hasUtil { RunnerUsageRow(values: card.util) }
                        }
                    }
                }
            }
            .navigationTitle(Copy.sectionRunner)
            .navigationDestination(for: String.self) { RunnerOrgDetailView(org: $0) }
            .sheet(item: $picked) { RunnerCellSheet(pick: $0).presentationDetents([.medium, .large]) }
            #if DEBUG
            .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { debugOpen() } }
            #endif
        }
    }

    #if DEBUG
    /// Scripted screenshots: `--runner-org Acme` opens that organization, `--runner-cell Acme/acme-runner-1` opens one runner's sheet.
    private func debugOpen() {
        let a = env.args
        if let i = a.firstIndex(of: "--runner-org"), i + 1 < a.count, path.isEmpty { path = [a[i + 1]] }
        if let i = a.firstIndex(of: "--runner-cell"), i + 1 < a.count {
            let parts = a[i + 1].split(separator: "/").map(String.init)
            if parts.count == 2, let c = cards.first(where: { $0.org == parts[0] })?.lanes.flatMap(\.cells).first(where: { $0.name == parts[1] }) { picked = PickedCell(org: parts[0], cell: c) }
        }
    }
    #endif
}

struct PickedCell: Identifiable {
    let org: String
    let cell: RunnerCell
    var id: String { org + "|" + cell.id }
}

/// Busy, idle, offline: the same three marks as the cells, explained once at the top.
struct RunnerLegend: View {
    var body: some View {
        HStack(spacing: 16) {
            item(.busy, L("Busy")); item(.idle, L("Idle")); item(.offline, L("Offline")); item(.estimatedIdle, L("estimated"))
            Spacer(minLength: 0)
        }
        .font(.caption).foregroundStyle(.secondary).accessibilityElement(children: .combine)
    }
    private func item(_ s: RunnerCellState, _ text: String) -> some View {
        HStack(spacing: 5) { RunnerCellMark(state: s, size: 14); Text(text) }
    }
}

struct RunnerOrgHeader: View {
    let card: RunnerOrgCard
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(card.org).font(.headline).lineLimit(1)
                Spacer(minLength: 8)
                if card.online > 0 || card.isEstimated {
                    Text(card.isEstimated && card.online == 0 ? "\(card.busy)/\(card.lanes.reduce(0) { $0 + $1.cells.count })" : "\(card.busy)/\(card.online)")
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                Text(summary).font(.footnote).foregroundStyle(card.queueNeedsAttention ? Tone.queue.color : .secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
    private var summary: String {
        var parts: [String] = []
        if card.online > 0 { parts.append(card.busy > 0 ? LF("%d busy", card.busy) : L("Idle")) }
        if card.queued > 0 { parts.append(RunnerSummary.queueText(count: card.queued, oldest: card.oldestWait)) }
        if parts.isEmpty { parts.append(card.accessDenied ? L("No runner list access") : L("No CI in progress.")) }
        return parts.joined(separator: " · ")
    }
}

/// One architecture: its label and a wrapping grid with one cell per runner.
struct RunnerLaneView: View {
    let lane: RunnerLane
    let org: String
    let onPick: (RunnerCell) -> Void
    @ScaledMetric(relativeTo: .body) private var cell: CGFloat = 32

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L(lane.arch)).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                if lane.estimated { Text(L("estimated")).font(.caption2).foregroundStyle(.tertiary) }
                Spacer()
                Text(laneCount).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: cell, maximum: cell + 8), spacing: 6)], alignment: .leading, spacing: 6) {
                ForEach(lane.cells) { c in
                    Button { onPick(c) } label: { RunnerCellMark(state: c.state, size: cell) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(RunnerText.accessibility(c))
                }
            }
        }
        .padding(.vertical, 4)
    }
    private var laneCount: String { lane.offline > 0 ? LF("%1$d/%2$d · %3$d offline", lane.busy, lane.online, lane.offline) : "\(lane.busy)/\(lane.online)" }
}

/// The mark of one runner: filled with a bolt when busy, an empty frame when idle, dashed with a bar when offline, fainter when guessed.
struct RunnerCellMark: View {
    let state: RunnerCellState
    var size: CGFloat = 32

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
        ZStack {
            switch state {
            case .busy:
                shape.fill(Tone.run.color)
                Image(systemName: "bolt.fill").font(.system(size: size * 0.42, weight: .bold)).foregroundStyle(.white)
            case .idle:
                shape.fill(Tone.pass.color.opacity(0.14)); shape.strokeBorder(Tone.pass.color.opacity(0.75), lineWidth: 1.5)
            case .offline:
                shape.strokeBorder(Color.secondary.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2.5]))
                Image(systemName: "minus").font(.system(size: size * 0.38, weight: .semibold)).foregroundStyle(.secondary)
            case .estimatedBusy:
                shape.fill(Tone.run.color.opacity(0.45))
                Image(systemName: "bolt.fill").font(.system(size: size * 0.42, weight: .bold)).foregroundStyle(.white.opacity(0.9))
            case .estimatedIdle:
                shape.strokeBorder(Color.secondary.opacity(0.6), style: StrokeStyle(lineWidth: 1.25, dash: [2.5, 2]))
            }
        }
        .frame(width: size, height: size)
        .contentShape(Rectangle())
    }
}

/// The last day of usage: one pale bar per 15 minutes, as tall as the share of runners that were busy.
struct RunnerUsageRow: View {
    let values: [Double?]
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(L("Last 24 hours")).font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            UtilStrip(values: values).frame(height: 28)
        }
        .padding(.vertical, 2)
    }
}

struct UtilStrip: View {
    let values: [Double?]
    var body: some View {
        Canvas { ctx, size in
            guard !values.isEmpty else { return }
            let w = size.width / CGFloat(values.count)
            for (i, v) in values.enumerated() {
                let x = CGFloat(i) * w
                if let v {
                    let h = max(1.5, CGFloat(min(1, max(0, v))) * size.height)
                    ctx.fill(Path(roundedRect: CGRect(x: x, y: size.height - h, width: max(0.5, w - 0.6), height: h), cornerRadius: 0.8), with: .color(Color.accentColor.opacity(0.6)))
                } else {
                    ctx.fill(Path(CGRect(x: x, y: 0, width: max(0.5, w - 0.6), height: size.height)), with: .color(Color.primary.opacity(0.06)))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

enum RunnerText {
    static func accessibility(_ c: RunnerCell) -> String {
        let state: String
        switch c.state {
        case .busy: state = L("Busy")
        case .idle: state = L("Idle")
        case .offline: state = L("Offline")
        case .estimatedBusy: state = L("Busy") + " · " + L("estimated")
        case .estimatedIdle: state = L("Idle") + " · " + L("estimated")
        }
        return c.name.isEmpty ? state : "\(c.name), \(L(c.arch)), \(state)"
    }
}

// MARK: - One runner

struct RunnerCellSheet: View {
    let pick: PickedCell
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let c = pick.cell
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        RunnerCellMark(state: c.state, size: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.name.isEmpty ? L("Runner (estimated)") : c.name).font(.headline)
                            Text("\(pick.org) · \(L(c.arch))").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    LabeledContent(L("Status"), value: statusText(c))
                }
                if let j = c.job {
                    Section(L("Running now")) {
                        LabeledContent(L("Repo"), value: j.repo)
                        LabeledContent(L("Job"), value: j.name)
                        LabeledContent(L("Running"), value: Fmt.duration(max(0, Date().timeIntervalSince(j.startedAt))))
                    }
                } else if c.state == .busy {
                    Section { Text(L("Not a watched repo")).foregroundStyle(.secondary) }
                }
                if c.state.isEstimated {
                    Section { Text(L("Estimated from recent jobs: the larger of the runner names seen in the last hour and the most jobs running at once.")).font(.footnote).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle(c.name.isEmpty ? pick.org : c.name).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L("Done")) { dismiss() } } }
        }
    }

    private func statusText(_ c: RunnerCell) -> String {
        switch c.state {
        case .busy, .estimatedBusy: return L("Busy")
        case .idle, .estimatedIdle: return L("Idle")
        case .offline: return L("Offline")
        }
    }
}

// MARK: - One organization

struct RunnerOrgDetailView: View {
    @EnvironmentObject var model: PhoneModel
    @Environment(\.openURL) private var openURL
    let org: String
    @State private var hours = 12
    @State private var tip: GanttPick?
    @State private var picked: PickedCell?

    var body: some View {
        let board = model.board ?? BoardState(updatedAt: Date())
        if let card = RunnerGrid.orgs(board).first(where: { $0.org == org }) {
            let history = board.runnerHistory[org]
            let chart = history.map { Gantt.build($0, hours: hours) }
            List {
                Section { RunnerOrgHeader(card: card) }
                Section(L("Runners")) {
                    ForEach(card.lanes) { lane in RunnerLaneView(lane: lane, org: org) { picked = PickedCell(org: org, cell: $0) } }
                    if card.accessDenied { Caption(L("Listing this organization's runners needs organization admin access; CI checks and queued jobs are not affected.")) }
                }
                Section(L("Runner activity")) {
                    Picker(L("Hours shown"), selection: $hours) { Text("12h").tag(12); Text("24h").tag(24) }.pickerStyle(.segmented)
                    if let chart, !chart.groups.isEmpty {
                        GanttChartView(chart: chart, pick: $tip)
                        if let pick = tip, let t = tipText(chart, pick) { GanttTipView(tip: t.tip, running: t.running, failed: t.failed) }
                        GanttLegend(chart: chart)
                        if !chart.rangeLine.isEmpty { Caption(chart.rangeLine) }
                    } else {
                        Text(L("No data")).foregroundStyle(.secondary)
                    }
                }
                current(history: history, card: card)
                if !members(card).isEmpty {
                    Section(L("Runners")) {
                        ForEach(members(card)) { m in
                            Button { picked = PickedCell(org: org, cell: RunnerCell(member: m)) } label: { RunnerMemberLine(member: m, chart: chart) }.buttonStyle(.plain)
                        }
                    }
                }
                Section {
                    if let u = SafeURL.check(settingsURL) { Button(L("Open runner settings")) { openURL(u) } }
                } footer: {
                    Caption(L("The queue order is inferred: GitHub does not publish an organization's queue order, so jobs are sorted by creation time here and only repos WaitBoard watches are counted."))
                }
            }
            .navigationTitle(org).navigationBarTitleDisplayMode(.inline)
            .sheet(item: $picked) { RunnerCellSheet(pick: $0).presentationDetents([.medium, .large]) }
        } else {
            ContentUnavailableView(L("No runners"), systemImage: "server.rack")
        }
    }

    private var settingsURL: String {
        "https://github.com/organizations/\(org.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? org)/settings/actions/runners"
    }

    private func members(_ card: RunnerOrgCard) -> [RunnerMember] {
        (card.groups.first(where: { !$0.members.isEmpty })?.members ?? []).sorted { (RunnerSummary.archOrder($0.arch), $0.name) < (RunnerSummary.archOrder($1.arch), $1.name) }
    }

    private func tipText(_ chart: GanttChart, _ p: GanttPick) -> (tip: GanttTip, running: Bool, failed: Bool)? {
        guard p.group < chart.groups.count, p.seg < chart.groups[p.group].segs.count else { return nil }
        let g = chart.groups[p.group], seg = g.segs[p.seg]
        return (Gantt.tip(seg, in: g, now: chart.to), seg.job.isRunning, seg.job.isFailure)
    }

    /// Running jobs and the longest waiting ones, from the history (all jobs of the organization, not only the watched repos' groups).
    @ViewBuilder private func current(history: RunnerHistory?, card: RunnerOrgCard) -> some View {
        let now = Date()
        let archs = history.map { Set(Gantt.visibleArchs($0)) } ?? []
        let jobs = (history?.jobs ?? []).filter { archs.contains($0.arch) }
        let running = jobs.filter(\.isRunning).sorted { ($0.startedAt ?? now) < ($1.startedAt ?? now) }
        let waiting = jobs.filter(\.isWaiting).sorted { ($0.queuedAt, $0.id) < ($1.queuedAt, $1.id) }
        if !running.isEmpty {
            Section(L("Running now")) {
                ForEach(running.prefix(5)) { j in RunnerJobLine(title: "\(j.repoName) / \(j.jobName)", trailing: Fmt.duration(now.timeIntervalSince(j.startedAt ?? now)), attention: false) }
                if running.count > 5 { Caption(LF("…%d more", running.count - 5)) }
            }
        }
        if history == nil ? !card.groups.flatMap(\.queue).isEmpty : !waiting.isEmpty {
            Section(Copy.queued) {
                if history == nil {
                    ForEach(Array(card.groups.flatMap(\.queue).prefix(5).enumerated()), id: \.offset) { _, l in RunnerJobLine(title: l.left, trailing: l.right, attention: false) }
                    let more = card.groups.map(\.queueMore).max() ?? 0
                    if more > 0 { Caption(LF("…%d more", more)) }
                } else {
                    ForEach(waiting.prefix(5)) { j in
                        let wait = j.wait(now: now)
                        RunnerJobLine(title: "\(j.repoName) / \(j.jobName)", trailing: Fmt.duration(wait), attention: wait > RunnerSummary.queueAttention)
                    }
                    if waiting.count > 5 { Caption(LF("…%d more", waiting.count - 5)) }
                }
            }
        }
    }
}

struct RunnerJobLine: View {
    let title: String
    let trailing: String
    let attention: Bool
    var body: some View {
        HStack { Text(title).font(.subheadline).lineLimit(2); Spacer(minLength: 8); Text(trailing).font(.caption.monospacedDigit()).foregroundStyle(attention ? Tone.queue.color : .secondary) }
    }
}

struct RunnerMemberLine: View {
    let member: RunnerMember
    let chart: GanttChart?
    var body: some View {
        let state = RunnerCell(member: member).state
        HStack(spacing: 12) {
            RunnerCellMark(state: state, size: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(member.name).font(.subheadline).foregroundStyle(.primary)
                if let job = member.job {
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2).fill(GanttPalette.color(RunnerGrid.slot(of: job.repo, in: chart))).frame(width: 8, height: 8)
                        Text("\(job.repo) · \(job.name)").lineLimit(1)
                    }.font(.caption).foregroundStyle(.secondary)
                } else if member.busy { Text(L("Not a watched repo")).font(.caption).foregroundStyle(.tertiary) }
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 2) {
                Text(member.status).font(.caption).foregroundStyle(.secondary)
                Text(L(RunnerArch.normalize(member.arch))).font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Gantt chart

struct GanttPick: Equatable { let group: Int; let seg: Int }

/// Where everything sits, in points: a label column, a plot as wide as the screen allows, and per architecture a queue band above its lanes.
struct GanttLayout {
    static let labelWidth: CGFloat = 44
    static let lane: CGFloat = 15
    static let bar: CGFloat = 11
    static let queueHeight: CGFloat = 24
    static let head: CGFloat = queueHeight + 2
    static let spacing: CGFloat = 6
    static let tickHeight: CGFloat = 20

    let chart: GanttChart
    let width: CGFloat
    let tops: [CGFloat]
    let plotHeight: CGFloat
    var plotWidth: CGFloat { max(1, width - Self.labelWidth) }
    var totalHeight: CGFloat { plotHeight + Self.tickHeight }

    init(_ chart: GanttChart, width: CGFloat) {
        self.chart = chart; self.width = width
        var y: CGFloat = 0
        var tops: [CGFloat] = []
        for g in chart.groups { tops.append(y); y += Self.head + CGFloat(g.lanes) * Self.lane + 6 + Self.spacing }
        self.tops = tops
        plotHeight = max(0, y - Self.spacing)
    }

    static func height(of chart: GanttChart) -> CGFloat { GanttLayout(chart, width: 100).totalHeight }

    func x(_ d: Date) -> CGFloat {
        let span = max(1, chart.to.timeIntervalSince(chart.from))
        return Self.labelWidth + plotWidth * CGFloat(max(0, min(1, d.timeIntervalSince(chart.from) / span)))
    }

    func rect(group gi: Int, seg: GanttSeg) -> CGRect {
        let x0 = x(seg.start), x1 = x(seg.end)
        return CGRect(x: x0, y: tops[gi] + Self.head + CGFloat(seg.lane) * Self.lane + 1, width: max(2, x1 - x0), height: Self.bar)
    }

    /// The segment nearest to a tap, within a finger's reach.
    func hit(_ p: CGPoint) -> GanttPick? {
        var best: (pick: GanttPick, distance: CGFloat)?
        for (gi, g) in chart.groups.enumerated() {
            for (si, seg) in g.segs.enumerated() {
                let r = rect(group: gi, seg: seg).insetBy(dx: -6, dy: -(Self.lane - Self.bar) / 2 - 1)
                guard r.contains(p) else { continue }
                let d = abs(p.x - r.midX) + abs(p.y - r.midY)
                if best == nil || d < best!.distance { best = (GanttPick(group: gi, seg: si), d) }
            }
        }
        return best?.pick
    }
}

struct GanttChartView: View {
    let chart: GanttChart
    @Binding var pick: GanttPick?

    var body: some View {
        GeometryReader { geo in
            let layout = GanttLayout(chart, width: geo.size.width)
            Canvas { ctx, _ in draw(ctx, layout) }
                .contentShape(Rectangle())
                .onTapGesture(coordinateSpace: .local) { p in let h = layout.hit(p); pick = h == pick ? nil : h }
        }
        .frame(height: GanttLayout.height(of: chart))
        .accessibilityElement()
        .accessibilityLabel(L("Runner activity"))
        .accessibilityValue(chart.rangeLine)
    }

    private func draw(_ ctx: GraphicsContext, _ layout: GanttLayout) {
        let line = Color.primary.opacity(0.08)
        for k in 1...3 {
            let x = (GanttLayout.labelWidth + layout.plotWidth * CGFloat(k) / 4).rounded()
            ctx.fill(Path(CGRect(x: x, y: 0, width: 1, height: layout.plotHeight)), with: .color(line))
        }
        let stepW = layout.plotWidth / CGFloat(chart.steps)
        for (gi, g) in chart.groups.enumerated() {
            let top = layout.tops[gi]
            ctx.draw(ctx.resolve(Text(L(g.arch)).font(.system(size: 11, weight: .semibold)).foregroundColor(.secondary)), at: CGPoint(x: 0, y: top + GanttLayout.head + 1), anchor: .topLeading)
            var edge = Path()
            for (k, cap) in g.capacity.enumerated() {
                guard let cap, cap > 0 else { continue }
                let x = GanttLayout.labelWidth + CGFloat(k) * stepW
                let h = CGFloat(cap) * GanttLayout.lane
                ctx.fill(Path(CGRect(x: x, y: top + GanttLayout.head, width: stepW + 0.3, height: h)), with: .color(Color.primary.opacity(g.estimated ? 0.03 : 0.06)))
                edge.move(to: CGPoint(x: x, y: top + GanttLayout.head + h)); edge.addLine(to: CGPoint(x: x + stepW, y: top + GanttLayout.head + h))
            }
            ctx.stroke(edge, with: .color(Color.primary.opacity(g.estimated ? 0.25 : 0.35)), style: StrokeStyle(lineWidth: 1, dash: g.estimated ? [3, 2] : []))
            for (k, q) in g.queue.enumerated() where q > 0 {
                let h = min(GanttLayout.queueHeight, CGFloat(3 + q * 2))
                ctx.fill(Path(CGRect(x: GanttLayout.labelWidth + CGFloat(k) * stepW, y: top + GanttLayout.queueHeight - h, width: stepW + 0.3, height: h)), with: .color(Tone.queue.color.opacity(0.65)))
            }
            for (si, seg) in g.segs.enumerated() {
                let r = layout.rect(group: gi, seg: seg)
                let path = Path(roundedRect: r, cornerRadius: 2)
                ctx.fill(path, with: .color(GanttPalette.color(seg.slot)))
                if seg.job.isRunning { ctx.stroke(path, with: .color(Tone.run.color), lineWidth: 1.25) }
                else if seg.job.isFailure { ctx.stroke(path, with: .color(Tone.fail.color), lineWidth: 1.25) }
                if pick == GanttPick(group: gi, seg: si) { ctx.stroke(Path(roundedRect: r.insetBy(dx: -1.5, dy: -1.5), cornerRadius: 3), with: .color(.primary), lineWidth: 1.75) }
            }
        }
        for gap in chart.gaps { drawGap(ctx, layout, gap) }
        let span = chart.to.timeIntervalSince(chart.from)
        for k in 0...4 {
            let t = chart.from.addingTimeInterval(span * Double(k) / 4)
            let text = ctx.resolve(Text(k == 4 ? L("now") : Gantt.clockText(t)).font(.system(size: 10)).foregroundColor(.secondary))
            let x = GanttLayout.labelWidth + layout.plotWidth * CGFloat(k) / 4
            ctx.draw(text, at: CGPoint(x: x, y: layout.plotHeight + 4), anchor: k == 0 ? .topLeading : (k == 4 ? .topTrailing : .top))
        }
    }

    /// No runner reading in this span (the app was closed): diagonal hatching over the plot.
    private func drawGap(_ ctx: GraphicsContext, _ layout: GanttLayout, _ gap: DateInterval) {
        let x0 = layout.x(gap.start), x1 = layout.x(gap.end)
        guard x1 - x0 > 1 else { return }
        let rect = CGRect(x: x0, y: 0, width: x1 - x0, height: layout.plotHeight)
        ctx.drawLayer { l in
            l.clip(to: Path(rect))
            var hatch = Path()
            var o = -rect.height
            while o < rect.width { hatch.move(to: CGPoint(x: x0 + o, y: 0)); hatch.addLine(to: CGPoint(x: x0 + o + rect.height, y: rect.height)); o += 5 }
            l.stroke(hatch, with: .color(Color.primary.opacity(0.1)), lineWidth: 1.5)
        }
    }
}

/// What a tapped job says, under the chart (a finger has no hover).
struct GanttTipView: View {
    let tip: GanttTip
    let running: Bool
    let failed: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(tip.repo).font(.subheadline.weight(.semibold))
                Spacer(minLength: 6)
                Text(tip.conclusion).font(.footnote).foregroundStyle(running ? Tone.run.color : failed ? Tone.fail.color : .secondary)
            }
            Text(tip.workflow).font(.footnote)
            Text(tip.branch).font(.footnote).foregroundStyle(.secondary)
            Text(tip.times).font(.footnote).foregroundStyle(.secondary)
            if !tip.runner.isEmpty { Text(tip.runner).font(.caption).foregroundStyle(.tertiary) }
        }
        .accessibilityElement(children: .combine)
    }
}

struct GanttLegend: View {
    let chart: GanttChart
    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible())], alignment: .leading, spacing: 6) {
            ForEach(Array(chart.legend.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2).fill(GanttPalette.color(item.slot)).frame(width: 9, height: 9)
                    Text(item.name).font(.caption).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(LF("legend.hours", String(format: "%.1f", item.seconds / 3600))).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
    }
}
