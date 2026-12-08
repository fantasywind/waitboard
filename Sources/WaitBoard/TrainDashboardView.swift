// The departure dashboard inside the train card (the pop-up of a "merge train" row): KPIs, bars, timeline, accounts, heat map and the PR tabs.
// The numbers come from WaitBoardCore's `TrainDashStats`; this file only lays them out. Design: docs/design/TrainDashboard.dc.html.
import AppKit
import SwiftUI
import WaitBoardCore

enum DashTab: Hashable { case onBoard, waiting, sentBack, selected }

/// What the dashboard of one repo shows and has picked: the saved log, the account and range filters, the picked train and tab.
final class TrainDashModel: ObservableObject {
    @Published private(set) var repo = ""
    @Published var range: TrainDashRange = .month
    /// nil: all accounts
    @Published var driver: String?
    @Published var selectedRun: Int?
    @Published var tab: DashTab = .onBoard
    @Published private(set) var runs: [TrainRun] = []
    @Published var contentHeight: CGFloat = 0
    /// The tallest the card may be (the screen); nil lays the card out in full (snapshots).
    var maxHeight: CGFloat?
    /// The runs of a repo kept in the log (read off the main thread)
    var load: (String) -> [TrainRun] = { _ in [] }
    private var generation = 0

    /// Show another repo: filters and the picked train belong to one repo, so they start over; the range stays.
    func open(repo newRepo: String) {
        if newRepo.lowercased() != repo.lowercased() {
            repo = newRepo; driver = nil; selectedRun = nil; tab = .onBoard; runs = []; contentHeight = 0
        }
        reload()
    }

    /// Reads the log again; a newer read makes an older one that is still running drop its answer.
    func reload(sync: Bool = false) {
        guard !repo.isEmpty else { return }
        generation += 1
        let gen = generation, repo = repo, load = load
        let apply: ([TrainRun]) -> Void = { [weak self] runs in
            guard let self, gen == self.generation, runs != self.runs else { return }
            self.runs = runs
        }
        if sync { apply(load(repo)) } else {
            DispatchQueue.global(qos: .userInitiated).async { let runs = load(repo); DispatchQueue.main.async { apply(runs) } }
        }
    }
}

extension TrainOutcome {
    var dashColor: Color {
        switch self {
        case .landed: return Color(nsColor: .systemGreen)
        case .failed: return Ink.fail
        case .voided: return Color(nsColor: .systemGray)
        case .onTheRoad: return Color(nsColor: .systemBlue)
        case .unknown: return Color.primary.opacity(0.22)
        }
    }

    /// Text colour for the outcome (the grey of "unknown" would vanish as text)
    var dashTextColor: Color { self == .unknown ? .secondary : dashColor }

    var dashName: String {
        switch self {
        case .landed: return L("All landed")
        case .failed: return L("CI failed, members removed")
        case .voided: return L("Voided, reassembled")
        case .onTheRoad: return L("On the road")
        case .unknown: return L("Outcome unknown")
        }
    }
}

extension TrainDashRange {
    var title: String { self == .day ? L("24 hours") : self == .fortnight ? L("14 days") : L("30 days") }
    var longTitle: String { self == .day ? L("Last 24 hours") : LF("Last %d days", days) }
}

enum TrainDashText {
    private static func formatter(_ pattern: String?, template: String? = nil) -> DateFormatter {
        let f = DateFormatter()
        if let pattern { f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = pattern }
        else if let template { f.locale = Locale.autoupdatingCurrent; f.setLocalizedDateFormatFromTemplate(template) }
        return f
    }

    static func hm(_ d: Date) -> String { formatter("HH:mm").string(from: d) }
    static func md(_ d: Date) -> String { formatter(nil, template: "Md").string(from: d) }
    static func weekday(_ d: Date) -> String { formatter(nil, template: "EEE").string(from: d) }
    static func mdTime(_ d: Date) -> String { md(d) + " " + hm(d) }

    /// "42 min" under an hour, then "1.4 hr"
    static func minutes(_ seconds: TimeInterval) -> String {
        seconds < 3600 ? LF("%d min", Int((seconds / 60).rounded())) : LF("%.1f hr", seconds / 3600)
    }

    static func account(_ name: String) -> String { name.isEmpty ? "—" : name }
}

private enum Tip: Equatable {
    case bin(Int)
    case seg(Int)
    case heat(day: Int, hour: Int)
}

private struct TipRow: Identifiable {
    enum Mark { case square(Color), line(Color), dot(Color) }
    let id = UUID()
    let mark: Mark
    let label: String
    let value: String
}

/// The tooltip that replaces the legend: a title, a subtitle and rows with a colour mark.
private struct TipCard: View {
    static let width: CGFloat = 220
    let title: String
    let sub: String
    let rows: [TipRow]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 12, weight: .semibold))
            Text(sub).font(.system(size: 12)).foregroundColor(.secondary)
            ForEach(rows) { r in
                HStack(spacing: 6) {
                    mark(r.mark)
                    Text(r.label).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(r.value).font(.system(size: 12)).monospacedDigit().lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(width: Self.width, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.18), lineWidth: 1))
        .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
        .allowsHitTesting(false)
    }

    @ViewBuilder private func mark(_ m: TipRow.Mark) -> some View {
        switch m {
        case .square(let c): RoundedRectangle(cornerRadius: 2).fill(c).frame(width: 8, height: 8)
        case .line(let c): Rectangle().fill(c).frame(width: 12, height: 2)
        case .dot(let c): Circle().fill(c).frame(width: 8, height: 8)
        }
    }
}

private struct Hatch: View {
    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color.primary.opacity(0.04)))
            var p = Path()
            var x: CGFloat = -size.height
            while x < size.width {
                p.move(to: CGPoint(x: x, y: size.height)); p.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += 6
            }
            ctx.stroke(p, with: .color(Color.primary.opacity(0.10)), lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 2))
    }
}

private struct HeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Everything the dashboard draws, worked out once per redraw.
private struct DashData {
    let all: [TrainRun]
    let range: TrainDashRange
    let driver: String?
    let now: Date
    let from: Date
    let activation: Date?
    /// Every account that drove a train in the log, busiest first (colours stay with the account whatever the filter)
    let accounts: [String]
    let kpi: TrainDashKPI
    let bins: [TrainDashBin]
    let table: [TrainDashDriver]
    let heat: [TrainHeatRow]
    let segments: [TrainRun]
    let selected: TrainRun?
    let current: TrainRun?
    let departed: Int

    init(model: TrainDashModel, now: Date) {
        all = model.runs; range = model.range; driver = model.driver; self.now = now
        let mine = TrainDashStats.filter(all, driver: driver)
        from = TrainDashStats.start(range, now: now)
        activation = TrainDashStats.activation(all)
        accounts = TrainDashStats.drivers(all)
        let departedMine = TrainDashStats.departed(mine, range: range, now: now)
        kpi = TrainDashStats.kpi(departedMine)
        departed = departedMine.count
        bins = TrainDashStats.bins(departedMine, range: range, now: now, activation: activation)
        table = TrainDashStats.driverTable(TrainDashStats.departed(all, range: range, now: now))
        heat = TrainDashStats.heat(mine, now: now)
        segments = TrainDashStats.overlapping(mine, range: range, now: now)
        current = TrainDashStats.currentRun(all)
        let runs = all, picked = model.selectedRun
        selected = picked.flatMap { n in runs.first { $0.number == n } } ?? TrainDashStats.defaultSelection(runs)
    }

    func color(_ account: String) -> Color {
        let palette: [Color] = [Color(nsColor: .systemPurple), Color(nsColor: .systemTeal), Color(nsColor: .systemYellow), Color(nsColor: .systemOrange)]
        return palette[(accounts.firstIndex(of: account) ?? 0) % palette.count]
    }
}

/// The train card: the status of the repo on top, the departure dashboard below.
struct TrainStatusDetail: View {
    let row: TrainStatusRow
    let now: Date
    @ObservedObject var dash: TrainDashModel
    /// Snapshot only: a tooltip shown without a pointer
    fileprivate var previewTip: Tip? = nil
    @State private var tip: Tip?

    static let plotWidth = Metrics.trainCardWidth - 2 * 16
    private static let chartHeight: CGFloat = 132

    fileprivate init(row: TrainStatusRow, now: Date, dash: TrainDashModel, previewTip: Tip? = nil) {
        self.row = row; self.now = now; self.dash = dash; self.previewTip = previewTip
        _tip = State(initialValue: previewTip)
    }

    init(row: TrainStatusRow, now: Date, dash: TrainDashModel) { self.init(row: row, now: now, dash: dash, previewTip: nil) }

    /// Snapshot only: the card with a bar, a timeline segment or a heat cell hovered.
    static func preview(row: TrainStatusRow, now: Date, dash: TrainDashModel, tip kind: String?) -> TrainStatusDetail {
        let data = DashData(model: dash, now: now)
        let tip: Tip?
        switch kind {
        case "bin": tip = .bin(data.bins.lastIndex { $0.total > 0 } ?? 0)
        case "seg": tip = data.segments.last.map { .seg($0.number) }
        case "heat": tip = .heat(day: 6, hour: Calendar.current.component(.hour, from: now))
        default: tip = nil
        }
        return TrainStatusDetail(row: row, now: now, dash: dash, previewTip: tip)
    }

    var body: some View {
        if let max = dash.maxHeight {
            ScrollView(.vertical, showsIndicators: true) {
                content.background(GeometryReader { Color.clear.preference(key: HeightKey.self, value: $0.size.height) })
            }
            .onPreferenceChange(HeightKey.self) { h in
                DispatchQueue.main.async { if abs(h - dash.contentHeight) > 0.5 { dash.contentHeight = h } }
            }
            .frame(height: min(dash.contentHeight > 0 ? dash.contentHeight : max, max))
        } else {
            content
        }
    }

    private var content: some View {
        let data = DashData(model: dash, now: now)
        return VStack(alignment: .leading, spacing: 14) {
            header(data)
            Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
            if data.all.isEmpty {
                Text(L("Reading GitHub history; older trains appear within a few minutes."))
                    .font(.system(size: 12)).foregroundColor(.secondary).frame(maxWidth: .infinity, minHeight: 60)
            } else {
                filters(data)
                kpis(data)
                if data.departed == 0 {
                    Text(L("No trains in this range.")).font(.system(size: 12)).foregroundColor(.secondary).frame(maxWidth: .infinity, minHeight: 40)
                }
                barChart(data).zIndex(isTip(.bin) ? 1 : 0)
                timeline(data).zIndex(isTip(.seg) ? 1 : 0)
                accountTable(data)
                heatMap(data).zIndex(isTip(.heat) ? 1 : 0)
                tabs(data)
            }
            HStack(spacing: 6) {
                if row.trainURL != nil { ActionPill(title: L("Open train PR")) { openURLString(row.url) } }
                if !row.unreadable { ActionPill(title: L("Waiting PRs")) { openURLString("https://github.com/\(row.repo)/pulls") } }
                Spacer()
            }
        }
        .padding(16)
        .frame(width: Metrics.trainCardWidth, alignment: .leading)
    }

    private func isTip(_ kind: TipKind) -> Bool {
        guard let tip else { return false }
        switch (kind, tip) {
        case (.bin, .bin), (.seg, .seg), (.heat, .heat): return true
        default: return false
        }
    }

    private enum TipKind { case bin, seg, heat }

    // MARK: header

    private func header(_ d: DashData) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                DetailTitle(title: row.repo, subtitle: row.driver.map { LF("Driver %@", $0) } ?? "")
                Spacer(minLength: 8)
                Text(TrainText.phaseText(row.phase, number: row.trainNumber))
                    .font(.system(size: 12)).lineLimit(1)
                    .padding(.horizontal, 9).padding(.vertical, 3)
                    .background(Capsule().fill(pillColor.opacity(0.16)))
                    .foregroundColor(pillColor)
            }
            Text(summary(d)).font(.system(size: 12)).foregroundColor(row.stalled ? Ink.attention : .secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var pillColor: Color {
        switch row.tone {
        case .warn: return Ink.attention
        case .fail: return Ink.fail
        case .run: return Color(nsColor: .systemBlue)
        default: return .secondary
        }
    }

    /// One line of what is going on now: a stalled integrator, the train on the road, or the last train and how the week went.
    private func summary(_ d: DashData) -> String {
        if row.stalled { return row.text }
        let waiting = row.waiting.filter { w in !row.members.contains { $0.number == w.number } }.count
        if let run = d.current, run.outcome == .onTheRoad {
            return LF("%1$d PRs aboard · left %2$@, out %3$@ · %4$d waiting", run.members.count, TrainDashText.hm(run.startedAt), TrainDashText.minutes(now.timeIntervalSince(run.startedAt)), waiting)
        }
        guard let last = d.current else { return row.text }
        let week = TrainDashStats.kpi(TrainDashStats.filter(d.all, driver: nil).filter { $0.startedAt >= now.addingTimeInterval(-7 * 86400) })
        var parts = [LF("Last train #%1$d closed %2$@ (%3$@)", last.number, TrainDashText.hm(last.endedAt ?? last.startedAt), last.outcome.dashName)]
        if let m = week.medianDuration { parts.append(LF("7-day median run time %@", TrainDashText.minutes(m))) }
        if let r = week.landRate { parts.append(LF("full landing %d%%", r)) }
        if waiting > 0 { parts.append(LF("%d waiting", waiting)) }
        return Copy.status(parts)
    }

    // MARK: filters and KPIs

    private func filters(_ d: DashData) -> some View {
        // the first accounts get a button; the table below holds them all
        var shown = Array(d.accounts.filter { !$0.isEmpty }.prefix(3))
        if let picked = d.driver, !picked.isEmpty, !shown.contains(picked) { shown.append(picked) }
        return HStack(spacing: 8) {
            Text(L("Departure log")).font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 8)
            Picker(L("Account"), selection: Binding(get: { dash.driver }, set: { dash.driver = $0 })) {
                Text(L("All accounts")).tag(String?.none)
                ForEach(shown, id: \.self) { Text($0).tag(String?.some($0)) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Picker(L("Range"), selection: $dash.range) {
                ForEach(TrainDashRange.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
    }

    private func kpis(_ d: DashData) -> some View {
        let k = d.kpi
        let perDay = TrainDashStats.perDay(k.departures, range: d.range, now: now, activation: d.activation)
        return HStack(spacing: 8) {
            kpiCard(L("Departures"), LF("%d departures", k.departures), d.range == .day ? L("Last 24 hours") : LF("%@ a day since launch", String(format: "%.1f", perDay)))
            kpiCard(L("Full landing"), k.landRate.map { "\($0)%" } ?? "—", LF("%d landed in one go", k.landedTrains))
            kpiCard(L("Median run time"), k.medianDuration.map(TrainDashText.minutes) ?? "—", L("Departure to close"))
            kpiCard(L("Into main"), LF("%d PRs", k.merged), L("Members of the trains that landed"))
        }
    }

    private func kpiCard(_ label: String, _ value: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
            Text(value).font(.system(size: 20, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            Text(sub).font(.system(size: 11)).foregroundColor(Ink.tertiary).lineLimit(1).minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
    }

    // MARK: bars and line

    private static let stack: [TrainOutcome] = [.landed, .failed, .voided, .unknown, .onTheRoad]

    private func barChart(_ d: DashData) -> some View {
        let n = d.bins.count
        let gap: CGFloat = n > 20 ? 2 : n > 12 ? 3 : 6
        let w = Self.plotWidth
        let bw = (w - gap * CGFloat(n - 1)) / CGFloat(n)
        let h = Self.chartHeight
        let maxTotal = max(1, d.bins.map(\.total).max() ?? 1)
        let maxMerged = max(1, d.bins.map(\.merged).max() ?? 1)
        func x(_ i: Int) -> CGFloat { CGFloat(i) * (bw + gap) + bw / 2 }
        func y(_ merged: Int) -> CGFloat { h - CGFloat(merged) / CGFloat(maxMerged) * (h - 12) }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(d.range.isHourly ? L("Departures per hour (bars) and PRs sent into main (line)") : L("Departures per day (bars) and PRs sent into main (line)"))
                Spacer(minLength: 8)
                Text(LF("At most %1$d trains · %2$d PRs", maxTotal, maxMerged))
            }
            .font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 1)
                Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 1).offset(y: h / 2)
                HStack(alignment: .bottom, spacing: gap) {
                    ForEach(d.bins) { b in
                        ZStack(alignment: .bottom) {
                            Rectangle().fill(tip == .bin(b.index) ? Color.primary.opacity(0.07) : .clear)
                            if b.beforeLaunch {
                                Hatch()
                            } else {
                                VStack(spacing: 0) {
                                    ForEach(Self.stack.reversed().filter { (b.counts[$0] ?? 0) > 0 }, id: \.self) { o in
                                        Rectangle().fill(o.dashColor)
                                            .frame(height: CGFloat(b.counts[o] ?? 0) / CGFloat(maxTotal) * (h - 12))
                                            .overlay(alignment: .top) { Rectangle().fill(Color(nsColor: .windowBackgroundColor)).frame(height: 1) }
                                    }
                                }
                            }
                        }
                        .frame(width: bw, height: h)
                        .contentShape(Rectangle())
                        .onHover { inside in hover(.bin(b.index), inside) }
                    }
                }
                Path { p in
                    var started = false
                    for b in d.bins where !b.beforeLaunch {
                        let pt = CGPoint(x: x(b.index), y: y(b.merged))
                        if started { p.addLine(to: pt) } else { p.move(to: pt); started = true }
                    }
                }
                .stroke(Color(nsColor: .systemBlue), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
                .allowsHitTesting(false)
            }
            .frame(width: w, height: h, alignment: .topLeading)
            .overlay(alignment: .bottom) { Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1) }
            .overlay(alignment: .bottomLeading) {
                if case .bin(let i)? = tip, i < d.bins.count { binTip(d.bins[i], d).offset(x: tipX(x(i), w), y: -(h + 6)) }
            }
            HStack(spacing: gap) {
                ForEach(d.bins) { b in
                    Text(binLabel(b, d)).font(.system(size: 10)).foregroundColor(Ink.tertiary).lineLimit(1).fixedSize().frame(width: bw)
                }
            }
        }
    }

    private func binLabel(_ b: TrainDashBin, _ d: DashData) -> String {
        let cal = Calendar.current
        if d.range.isHourly { let hour = cal.component(.hour, from: b.start); return hour % 3 == 0 ? String(format: "%02d", hour) : "" }
        if d.range == .month && cal.component(.weekday, from: b.start) != 2 { return "" }
        return TrainDashText.md(b.start)
    }

    private func binTip(_ b: TrainDashBin, _ d: DashData) -> some View {
        let title = d.range.isHourly ? "\(TrainDashText.md(b.start)) \(TrainDashText.hm(b.start))–\(TrainDashText.hm(b.end))" : "\(TrainDashText.md(b.start)) \(TrainDashText.weekday(b.start))"
        if b.beforeLaunch { return TipCard(title: title, sub: L("No log for these days"), rows: []) }
        var sub = LF("%d departures", b.total)
        if let m = b.medianDuration { sub += " · " + LF("median run time %@", TrainDashText.minutes(m)) }
        var rows = Self.stack.filter { (b.counts[$0] ?? 0) > 0 }.map { TipRow(mark: .square($0.dashColor), label: $0.dashName, value: LF("%d departures", b.counts[$0] ?? 0)) }
        rows.append(TipRow(mark: .line(Color(nsColor: .systemBlue)), label: L("Into main"), value: LF("%d PRs", b.merged)))
        if d.driver == nil { rows += b.byDriver.map { TipRow(mark: .dot(d.color($0.name)), label: TrainDashText.account($0.name), value: LF("%d departures", $0.count)) } }
        return TipCard(title: title, sub: sub, rows: rows)
    }

    /// Keeps a tooltip of `TipCard.width` inside the plot, centred on `x` when it can.
    private func tipX(_ x: CGFloat, _ width: CGFloat) -> CGFloat { min(max(x - TipCard.width / 2, 0), width - TipCard.width) }

    private func hover(_ t: Tip, _ inside: Bool) {
        if inside { if tip != t { tip = t } } else if tip == t, previewTip == nil { tip = nil }
    }

    // MARK: timeline

    private func timeline(_ d: DashData) -> some View {
        let w = Self.plotWidth
        let selected = d.selected?.number
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L("Timeline: one segment per train, width is run time, gaps are no train out"))
                Spacer(minLength: 8)
                Text(L("Hover for details, click a segment for its members"))
            }
            .font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1).minimumScaleFactor(0.85)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)).frame(width: w, height: 28)
                ForEach(d.segments) { r in
                    let s = TrainDashStats.segment(r, from: d.from, now: now)
                    let on = r.number == selected
                    Rectangle().fill(r.outcome.dashColor)
                        .frame(width: max(3, (s.end - s.start) * w), height: on ? 28 : 20)
                        .overlay(Rectangle().stroke(on ? Color.primary : .clear, lineWidth: 2))
                        .clipShape(RoundedRectangle(cornerRadius: 2))
                        .offset(x: s.start * w, y: on ? 0 : 4)
                        .zIndex(on ? 2 : 1)
                        .contentShape(Rectangle())
                        .onHover { inside in hover(.seg(r.number), inside) }
                        .onTapGesture { dash.selectedRun = r.number; dash.tab = .selected }
                        .accessibilityLabel("#\(r.number) \(TrainDashText.mdTime(r.startedAt)) \(r.outcome.dashName)")
                }
            }
            .frame(width: w, height: 28, alignment: .topLeading)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .topLeading) {
                if case .seg(let n)? = tip, let r = d.segments.first(where: { $0.number == n }) {
                    let s = TrainDashStats.segment(r, from: d.from, now: now)
                    segTip(r, d).offset(x: tipX((s.start + s.end) / 2 * w, w), y: 34)
                }
            }
            HStack {
                ForEach(Array([0, 0.25, 0.5, 0.75, 1].enumerated()), id: \.offset) { i, f in
                    let t = d.from.addingTimeInterval(now.timeIntervalSince(d.from) * f)
                    if i > 0 { Spacer(minLength: 0) }
                    Text(d.range.isHourly ? TrainDashText.hm(t) : TrainDashText.md(t)).font(.system(size: 10)).foregroundColor(Ink.tertiary)
                }
            }
        }
    }

    private func segTip(_ r: TrainRun, _ d: DashData) -> some View {
        var sub = TrainDashText.mdTime(r.startedAt)
        if let end = r.endedAt, let dur = r.duration { sub += "–" + TrainDashText.hm(end) + " · " + LF("run time %@", TrainDashText.minutes(dur)) } else { sub += " · " + L("On the road") }
        var rows = [TipRow(mark: .square(r.outcome.dashColor), label: L("Result"), value: r.outcome.dashName),
                    TipRow(mark: .dot(d.color(TrainDashStats.driver(r))), label: L("Driver"), value: TrainDashText.account(TrainDashStats.driver(r))),
                    TipRow(mark: .square(Color.primary.opacity(0.2)), label: L("Aboard"), value: LF("%d PRs", r.members.count))]
        if !r.removed.isEmpty { rows.append(TipRow(mark: .square(Ink.fail), label: L("Removed"), value: r.removed.map { "#\($0)" }.joined(separator: " "))) }
        return TipCard(title: LF("Train #%d", r.number), sub: sub, rows: rows)
    }

    // MARK: accounts

    private static let nameColumn: CGFloat = 150
    private static let shareColumn: CGFloat = 140

    private func accountTable(_ d: DashData) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(LF("Accounts (%@)", d.range.longTitle))
                Spacer(minLength: 8)
                Text(L("Click a row to show only that account"))
            }
            .font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
            tableRow(header: true, name: L("Account"), cols: [L("Trains"), L("Full landing"), L("Median run time"), L("Into main")], share: L("Share"), color: nil, fraction: 0, on: false)
            ForEach(d.table) { t in
                let on = d.driver == t.name
                tableRow(header: false, name: TrainDashText.account(t.name),
                         cols: [LF("%d departures", t.kpi.departures), t.kpi.landRate.map { "\($0)%" } ?? "—", t.kpi.medianDuration.map(TrainDashText.minutes) ?? "—", LF("%d PRs", t.kpi.merged)],
                         share: "", color: d.color(t.name), fraction: t.share, on: on)
                    .contentShape(Rectangle())
                    .onTapGesture { dash.driver = on ? nil : t.name }
            }
        }
    }

    private func tableRow(header: Bool, name: String, cols: [String], share: String, color: Color?, fraction: Double, on: Bool) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                if let color { Circle().fill(color).frame(width: 8, height: 8) }
                Text(name).lineLimit(1).truncationMode(.tail)
            }
            .frame(width: Self.nameColumn, alignment: .leading)
            ForEach(Array(cols.enumerated()), id: \.offset) { _, c in Text(c).monospacedDigit().lineLimit(1).frame(maxWidth: .infinity, alignment: .trailing) }
            Group {
                if header { Text(share) } else {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.14))
                            Capsule().fill(color ?? .secondary).frame(width: g.size.width * CGFloat(fraction))
                        }
                    }
                    .frame(height: 6)
                }
            }
            .frame(width: Self.shareColumn, alignment: .leading)
        }
        .font(.system(size: header ? 11 : 12)).foregroundColor(header ? Ink.tertiary : .primary)
        .padding(.horizontal, 8).padding(.vertical, header ? 0 : 7)
        .frame(minHeight: header ? 0 : 32)
        .background(RoundedRectangle(cornerRadius: 6).fill(header ? .clear : on ? Color.primary.opacity(0.14) : Color.primary.opacity(0.05)))
    }

    // MARK: heat map

    private static let heatLabel: CGFloat = 58

    private func heatMap(_ d: DashData) -> some View {
        let top = max(1, d.heat.flatMap(\.counts).max() ?? 1)
        let cellW = (Self.plotWidth - Self.heatLabel - 24 * 2) / 24
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L("Departures by hour, last 7 days") + (d.driver.map { " · " + TrainDashText.account($0) } ?? ""))
                Spacer(minLength: 8)
                Text(L("Hover for counts"))
            }
            .font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(d.heat.enumerated()), id: \.offset) { di, r in
                    HStack(spacing: 2) {
                        Text(TrainDashText.md(r.day) + " " + TrainDashText.weekday(r.day)).font(.system(size: 10)).foregroundColor(Ink.tertiary).lineLimit(1)
                            .frame(width: Self.heatLabel, alignment: .leading)
                        ForEach(0..<24, id: \.self) { h in
                            let v = r.counts[h]
                            RoundedRectangle(cornerRadius: 2)
                                .fill(v > 0 ? Color(nsColor: .systemBlue).opacity(0.2 + 0.8 * Double(v) / Double(top)) : Color.primary.opacity(0.06))
                                .frame(width: cellW, height: 14)
                                .contentShape(Rectangle())
                                .onHover { inside in hover(.heat(day: di, hour: h), inside) }
                        }
                    }
                }
                HStack(spacing: 2) {
                    Color.clear.frame(width: Self.heatLabel, height: 1)
                    ForEach([0, 6, 12, 18], id: \.self) { h in
                        Text(LF("%d o'clock", h)).font(.system(size: 10)).foregroundColor(Ink.tertiary).lineLimit(1)
                            .frame(width: cellW * 6 + 2 * 5, alignment: .leading)
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if case .heat(let di, let h)? = tip, di < d.heat.count {
                    let r = d.heat[di]
                    let v = r.counts[h]
                    let cx = Self.heatLabel + 2 + (CGFloat(h) + 0.5) * (cellW + 2)
                    TipCard(title: "\(TrainDashText.md(r.day)) \(String(format: "%02d", h)):00–\(String(format: "%02d", (h + 1) % 24)):00",
                            sub: v > 0 ? LF("%d trains left", v) : L("No trains left"), rows: [])
                        // the card has a title and a line and nothing else, so its height is fixed: it sits just above the cell
                        .offset(x: min(max(cx - TipCard.width / 2, 0), Self.plotWidth - TipCard.width), y: CGFloat(di) * 16 - 58)
                }
            }
        }
    }

    // MARK: tabs

    private struct PanelRow: Identifiable {
        let id: Int
        let url: String
        let title: String
        let author: String
        let state: String
        let stateColor: Color
        let numberColor: Color
    }

    private struct Panel {
        let head: String
        let tag: String
        let tagColor: Color
        let sub: String
        let rows: [PanelRow]
    }

    private func runLine(_ r: TrainRun) -> String {
        var s = "\(TrainDashText.mdTime(r.startedAt)) \(L("departed"))"
        if let end = r.endedAt, let dur = r.duration { s += " · \(TrainDashText.hm(end)) \(L("closed")) · " + LF("run time %@", TrainDashText.minutes(dur)) }
        return s + " · " + LF("Driver %@", TrainDashText.account(TrainDashStats.driver(r)))
    }

    private func memberRows(_ r: TrainRun) -> [PanelRow] {
        // the log may not know an author yet (a train that just left): the live row does for PRs still open
        let known = Dictionary((row.members + row.waiting + row.removed).compactMap { l in l.author.map { (l.number, $0) } }, uniquingKeysWith: { a, _ in a })
        return r.members.map { m in
            let state = TrainDashStats.memberState(r, number: m.number)
            let (text, color): (String, Color) = {
                switch state {
                case .landed: return (L("Merged in"), TrainOutcome.landed.dashColor)
                case .removed: return (L("Dropped"), Ink.fail)
                case .onBoard: return (L("On board"), Color(nsColor: .systemBlue))
                case .requeue: return (L("Reboards next train"), Color.secondary)
                }
            }()
            return PanelRow(id: m.number, url: m.url, title: m.title, author: m.author ?? known[m.number] ?? "—", state: text, stateColor: color, numberColor: state == .removed ? .secondary : .primary)
        }
    }

    private func linesRows(_ lines: [TrainLine], sentBack: Bool) -> [PanelRow] {
        lines.map { l in
            PanelRow(id: l.number, url: l.url, title: l.title, author: l.author ?? "—",
                     state: sentBack ? L("Sent back") : (l.updatedAt.map { LF("Updated %@ ago", Fmt.duration(now.timeIntervalSince($0))) } ?? L("Waiting")),
                     stateColor: sentBack ? Ink.fail : .secondary, numberColor: sentBack ? .secondary : .primary)
        }
    }

    private func panel(_ tab: DashTab, _ d: DashData) -> Panel {
        switch tab {
        case .onBoard:
            guard let r = d.current else { return Panel(head: L("No train yet"), tag: "", tagColor: .secondary, sub: "", rows: []) }
            let live = r.outcome == .onTheRoad
            return Panel(head: live ? LF("Train #%d on board", r.number) : LF("No train out · last one #%d", r.number), tag: r.outcome.dashName, tagColor: r.outcome.dashTextColor,
                         sub: runLine(r) + (live ? "" : ". " + L("The next tick assembles the next train from the waiting PRs.")), rows: memberRows(r))
        case .waiting:
            let onTrain = Set(row.members.map(\.number))
            return Panel(head: L("Waiting, not on a train yet"), tag: L("Boards by PR number"), tagColor: .secondary,
                         sub: L("PRs with the member label that are not on the train. The next train takes them in order, the rest keep waiting."),
                         rows: linesRows(row.waiting.filter { !onTrain.contains($0.number) }, sentBack: false))
        case .sentBack:
            return Panel(head: L("Sent back, waiting for the author to fix"), tag: L("Failed label"), tagColor: Ink.fail,
                         sub: L("Boards again once the author pushes a new commit and puts the member label back."), rows: linesRows(row.removed, sentBack: true))
        case .selected:
            guard let r = d.selected else { return Panel(head: L("No train yet"), tag: "", tagColor: .secondary, sub: "", rows: []) }
            return Panel(head: LF("Train #%d", r.number), tag: r.outcome.dashName, tagColor: r.outcome.dashTextColor,
                         sub: runLine(r) + (r.reason.flatMap { r.outcome == .landed || $0.isEmpty ? nil : ". " + $0 } ?? ""), rows: memberRows(r))
        }
    }

    private func tabs(_ d: DashData) -> some View {
        let onTrain = Set(row.members.map(\.number))
        let live = d.current?.outcome == .onTheRoad
        let defs: [(DashTab, String, String)] = [
            (.onBoard, live ? L("On board") : L("Last train"), "\(d.current?.members.count ?? 0)"),
            (.waiting, L("Waiting"), "\(row.waiting.filter { !onTrain.contains($0.number) }.count)"),
            (.sentBack, L("Sent back"), "\(row.removed.count)"),
            (.selected, L("Selected train"), d.selected.map { "#\($0.number)" } ?? "—"),
        ]
        let p = panel(dash.tab, d)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 2) {
                ForEach(defs, id: \.0) { id, label, count in
                    HStack(spacing: 4) {
                        Text(label)
                        Text(count).foregroundColor(Ink.tertiary)
                    }
                    .font(.system(size: 12)).foregroundColor(dash.tab == id ? .primary : .secondary)
                    .padding(.horizontal, 12).frame(minHeight: 34)
                    .overlay(alignment: .bottom) { Rectangle().fill(dash.tab == id ? Color(nsColor: .systemBlue) : .clear).frame(height: 2) }
                    .contentShape(Rectangle())
                    .onTapGesture { dash.tab = id }
                }
                Spacer(minLength: 0)
            }
            .overlay(alignment: .bottom) { Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1) }
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(p.head).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(p.tag).font(.system(size: 12)).foregroundColor(p.tagColor).lineLimit(1)
                }
                if !p.sub.isEmpty { Text(p.sub).font(.system(size: 12)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true) }
                if p.rows.isEmpty {
                    Text("—").font(.system(size: 12)).foregroundColor(Ink.tertiary)
                } else {
                    let list = VStack(alignment: .leading, spacing: 3) { ForEach(p.rows) { memberLine($0) } }
                    if p.rows.count > 12 { ScrollView { list }.frame(height: 270) } else { list }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(UnevenRoundedRectangle(bottomLeadingRadius: 8, bottomTrailingRadius: 8).fill(Color.primary.opacity(0.06)))
        }
    }

    private func memberLine(_ r: PanelRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: "#\(r.id)").font(.system(size: 12, weight: .medium)).foregroundColor(r.numberColor).frame(width: 44, alignment: .leading)
            Text(r.title.isEmpty ? "–" : r.title).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
            Text(r.author).font(.system(size: 12)).lineLimit(1).truncationMode(.tail).frame(width: 104, alignment: .leading)
            Text(r.state).font(.system(size: 12)).foregroundColor(r.stateColor).lineLimit(1).frame(width: 96, alignment: .trailing)
        }
        .frame(minHeight: 20)
        .contentShape(Rectangle())
        .onTapGesture { openURLString(r.url) }
    }
}
