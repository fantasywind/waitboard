// The menu bar panel (SwiftUI inside an AppKit panel). Wording follows docs/ui-copy.md:
// one row = title and time, one status line, a progress bar. Colour only for what needs attention (see Ink).
import AppKit
import SwiftUI
import WaitBoardAgentLink
import WaitBoardCore

enum Metrics {
    static let panelWidth: CGFloat = 440
    static let detailWidth: CGFloat = 460
    /// The train card holds the departure dashboard and is wider than the other pop-ups.
    static let trainCardWidth: CGFloat = 680

    static func detailWidth(for target: DetailTarget) -> CGFloat {
        if case .trainLine = target { return trainCardWidth }
        return detailWidth
    }
    static let pad: CGFloat = 16
}

struct PanelView: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        let b = model.board
        VStack(alignment: .leading, spacing: 0) {
            HeaderView(model: model)
            ForEach(b.banners) { BannerView(banner: $0) }
            if let notice = model.agentNotice { AgentNoticeView(title: notice.title, text: notice.text) }
            if let agent = model.agent {
                AgentSection(snapshot: agent)
            } else if b.isCalm {
                CalmView()
                if !b.trainStatus.isEmpty { TrainSection(model: model) }
            } else {
                if !b.ci.isEmpty { CISection(model: model) }
                if !b.train.isEmpty || !b.trainStatus.isEmpty { TrainSection(model: model) }
                if !b.runners.isEmpty { RunnerSection(model: model) }
            }
            FooterView(model: model)
        }
        .padding(.top, 12)
        .frame(width: Metrics.panelWidth, alignment: .leading)
        .coordinateSpace(name: "panel")
        .onPreferenceChange(RowFrames.self) { model.rowFrames = $0 }
        .background(model.opaque ? Color(nsColor: .windowBackgroundColor) : Color.clear)
    }
}

struct Rule: View {
    var body: some View { Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1).padding(.horizontal, Metrics.pad).padding(.vertical, 6) }
}

struct SectionHeader: View {
    let title: String
    let trailing: String
    var body: some View {
        VStack(spacing: 0) {
            Rule()
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundColor(.secondary)
                Spacer()
                Text(trailing).font(.system(size: 12)).foregroundColor(Color.secondary.opacity(0.8))
            }
            .padding(.horizontal, Metrics.pad).padding(.vertical, 4)
        }
    }
}

struct HeaderView: View {
    @ObservedObject var model: PanelModel
    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text("WaitBoard").font(.system(size: 14, weight: .semibold))
                Text(subtitle).font(.system(size: 12)).foregroundColor(.secondary)
            }
            Spacer()
            RefreshControl(isPolling: model.isPolling, action: model.onRefresh)
        }
        .padding(.horizontal, Metrics.pad)
    }
}

extension HeaderView {
    private var subtitle: String {
        if model.board.updatedAt == .distantPast { return L("Loading…") }
        if model.isPolling { return L("Refreshing…") }
        return LF("Updated %@", Fmt.ago(model.now.timeIntervalSince(model.board.updatedAt)))
    }
}

/// A bare glyph, not a button shape: secondary at rest, primary on hover, spinning while a poll runs.
struct RefreshControl: View {
    let isPolling: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        // The angle is derived from the clock, so the glyph stops the moment polling ends.
        // A repeatForever animation would keep running after its state flips back.
        TimelineView(.animation(minimumInterval: nil, paused: !isPolling)) { context in
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(hovering && !isPolling ? .primary : .secondary)
                .rotationEffect(.degrees(isPolling ? Self.angle(at: context.date) : 0))
        }
        .frame(width: 18, height: 18)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { if !isPolling { action() } }
        .help(isPolling ? L("Refreshing…") : L("Refresh now"))
        .accessibilityElement()
        .accessibilityLabel(isPolling ? L("Refreshing") : L("Refresh now"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if !isPolling { action() } }
    }

    private static func angle(at date: Date) -> Double {
        let period = 0.9
        return date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period * 360
    }
}

struct BannerView: View {
    let banner: Banner
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(banner.title).font(.system(size: 13, weight: .semibold))
            Text(banner.text).font(.system(size: 12)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            if let cmd = banner.command {
                HStack {
                    Text(cmd).font(.system(size: 12, design: .monospaced)).padding(.horizontal, 8).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.18)))
                    Button(L("Copy command")) { copyToPasteboard(cmd) }.font(.system(size: 12)).buttonStyle(.plain).foregroundColor(Ink.primary).underline()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.12)))
        .padding(.horizontal, Metrics.pad - 4).padding(.top, 10)
    }
}

struct CalmView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Rule()
            Text(Copy.calmDetail).font(.system(size: 12)).foregroundColor(Ink.secondary)
        }
        .padding(.horizontal, Metrics.pad).padding(.bottom, 8)
    }
}

// MARK: - Rows

/// The one row layout every section uses: a 16pt icon, the title with a time or badge on its line, one status line,
/// an optional bar, and a trailing ›. Resting the pointer on it opens the pop-up; clicking opens the GitHub page.
struct PanelRow<Extra: View>: View {
    @ObservedObject var model: PanelModel
    let target: DetailTarget
    let icon: String
    let iconColor: Color
    let title: String
    var badge: String? = nil
    var time: String = ""
    var status: String = ""
    var url: String? = nil
    var dim: Double = 1
    var statusColor: Color = Ink.secondary
    var statusLines = 1
    @ViewBuilder var extra: () -> Extra

    var body: some View {
        let open = model.selected == target
        HStack(alignment: .center, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon).font(.system(size: 14, weight: .medium)).foregroundColor(iconColor).frame(width: 16, height: 16)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(title).font(.system(size: 13, weight: .semibold)).foregroundColor(Ink.primary).lineLimit(1)
                        if let badge { Text(badge).font(.system(size: 12, weight: .medium)).foregroundColor(Ink.attention).lineLimit(1) }
                        Spacer(minLength: 8)
                        if !time.isEmpty { Text(time).font(.system(size: 12)).foregroundColor(Ink.tertiary) }
                    }
                    if !status.isEmpty {
                        Text(status).font(.system(size: 12)).foregroundColor(statusColor).lineLimit(statusLines).fixedSize(horizontal: false, vertical: statusLines > 1)
                    }
                    extra()
                }
            }
            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundColor(Ink.tertiary).frame(width: 10)
        }
        .opacity(dim)
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(open ? 0.14 : 0)))
        .padding(.horizontal, Metrics.pad - 8)
        .contentShape(Rectangle())
        .background(GeometryReader { g in Color.clear.preference(key: RowFrames.self, value: [target: g.frame(in: .named("panel"))]) })
        .onHover { model.onHoverRow(target, $0) }
        .onTapGesture { model.onOpenURL(url) }
    }
}

struct ActionPill: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12)).padding(.horizontal, 8).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.25)))
        }
        .buttonStyle(.plain)
    }
}

/// Progress: passed mid grey, failed red, running in the primary text colour with a slow fade, queued pale.
struct SegmentBar: View {
    let segments: [CheckStatus]
    @State private var faded = false
    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, status in
                RoundedRectangle(cornerRadius: 2).fill(status.segmentColor).opacity(status == .run && faded ? 0.45 : 1)
            }
        }
        .frame(height: 4).padding(.vertical, 2)
        .onAppear {
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.3).repeatForever(autoreverses: true)) { faded = true }
        }
    }
}

// MARK: - CI

struct CISection: View {
    @ObservedObject var model: PanelModel
    var body: some View {
        let rows = model.stable(model.board.ci) { $0.id }
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: Copy.sectionCI, trailing: "")
            ForEach(rows) { r in CIRowView(model: model, row: r) }
        }
    }
}

struct CIRowView: View {
    @ObservedObject var model: PanelModel
    let row: CIRow

    var icon: String {
        switch row.tone { case .fail: return "xmark.circle"; case .queue: return "clock"; default: return "arrow.triangle.2.circlepath" }
    }

    var body: some View {
        PanelRow(model: model, target: .ci(row.id), icon: icon, iconColor: row.tone == .fail && !row.stale ? Ink.fail : Ink.secondary,
                 title: row.title, time: row.elapsedText, status: row.rowStatus, url: row.runURL ?? row.prURL, dim: row.stale ? 0.65 : 1) {
            SegmentBar(segments: row.segments)
        }
    }
}

// MARK: - Merge train, runners

struct TrainSection: View {
    @ObservedObject var model: PanelModel
    var body: some View {
        let board = model.board
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: Copy.sectionTrain, trailing: board.trainRepo ?? "")
            ForEach(board.trainStatus) { r in TrainStatusRowView(model: model, row: r) }
            ForEach(board.train) { t in
                PanelRow(model: model, target: .train(t.id), icon: t.isOut ? "minus.circle" : (t.tone == .fail ? "xmark.circle" : "arrow.triangle.merge"),
                         iconColor: t.isOut ? Ink.attention : (t.tone == .fail ? Ink.fail : Ink.secondary),
                         title: t.title, time: t.timeText, status: t.statusText, url: t.url) {}
            }
        }
    }
}

/// One merge train repo: who drives, which stage, how many wait, the last release. Orange when the integrator seems to have stopped, grey when it cannot be read.
struct TrainStatusRowView: View {
    @ObservedObject var model: PanelModel
    let row: TrainStatusRow

    var icon: String { row.stalled ? "exclamationmark.triangle" : (row.unreadable ? "lock" : "list.bullet.indent") }
    var iconColor: Color {
        if row.stalled { return Ink.attention }
        switch row.tone { case .fail: return Ink.fail; case .neutral: return row.unreadable ? Ink.tertiary : Ink.secondary; default: return Ink.secondary }
    }

    var body: some View {
        PanelRow(model: model, target: .trainLine(row.id), icon: icon, iconColor: iconColor, title: row.name, status: row.text, url: row.url,
                 dim: row.unreadable ? 0.7 : 1, statusColor: row.stalled ? Ink.attention : (row.unreadable ? Ink.tertiary : Ink.secondary), statusLines: 2) {}
    }
}

/// One thin bar per architecture: one cell per runner, busy cells in the secondary colour, idle cells pale.
/// With `estimated` (the runner list is not readable) the cells are a guess from recent jobs: paler, idle ones dashed, and the bar says so.
struct CapacityBar: View {
    let label: String
    let busy: Int
    let total: Int
    var estimated = false
    var body: some View {
        HStack(spacing: 6) {
            Text(label).font(.system(size: 11)).foregroundColor(Ink.secondary).frame(width: 40, alignment: .leading)
            HStack(spacing: 2) {
                ForEach(0..<max(total, 1), id: \.self) { i in
                    if estimated {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(i < busy ? Ink.secondary.opacity(0.5) : Color.clear)
                            .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(Ink.tertiary, style: StrokeStyle(lineWidth: 0.75, dash: [2, 1.5])).opacity(i < busy ? 0 : 1))
                    } else {
                        RoundedRectangle(cornerRadius: 2).fill(i < busy ? Ink.secondary : Ink.faint)
                    }
                }
            }
            .frame(height: 4)
            if estimated { Text(L("estimated")).font(.system(size: 10)).foregroundColor(Ink.tertiary).fixedSize() }
        }
        .help(estimated ? L("Estimated from recent jobs: the larger of the runner names seen in the last hour and the most jobs running at once.") : "")
    }
}

/// One row per organization: its name, a queue badge only when jobs have waited too long, and a capacity bar per architecture.
struct RunnerSection: View {
    @ObservedObject var model: PanelModel
    var body: some View {
        let groups = RunnerSummary.sorted(model.board.runners)
        let orgs = groups.reduce(into: [String]()) { acc, g in if !acc.contains(orgOf(g)) { acc.append(orgOf(g)) } }
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: Copy.sectionRunner, trailing: "")
            ForEach(orgs, id: \.self) { org in
                let members = groups.filter { orgOf($0) == org }
                PanelRow(model: model, target: .runner(org), icon: "server.rack", iconColor: Ink.secondary, title: org,
                         badge: RunnerSummary.queueBadge(members), url: "https://github.com/organizations/\(org)/settings/actions/runners") {
                    VStack(spacing: 3) {
                        if members.contains(where: \.accessDenied) {
                            Text(L("No runner list access")).font(.system(size: 11)).foregroundColor(Ink.tertiary).frame(maxWidth: .infinity, alignment: .leading)
                            ForEach(model.board.runnerHistory[org]?.estimatedNow ?? [], id: \.arch) { e in
                                CapacityBar(label: e.arch, busy: e.busy, total: e.total, estimated: true)
                            }
                        }
                        if let stale = members.first(where: { $0.problem != nil }), let problem = stale.problem {
                            Text(stale.asOf.map { "\(LF("As of %@", $0.formatted(date: .omitted, time: .shortened))) · \(L(problem))" } ?? L(problem))
                                .font(.system(size: 11)).foregroundColor(Ink.tertiary).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        ForEach(members.filter { $0.total > 0 }) { g in CapacityBar(label: g.arch, busy: g.busy, total: g.total) }
                        if let util = model.board.runnerHistory[org]?.util, util.contains(where: { $0 != nil }) {
                            UtilStrip(values: util).padding(.leading, 46)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    func orgOf(_ g: RunnerGroupRow) -> String { g.org.isEmpty ? g.name : g.org }
}

struct FooterView: View {
    @ObservedObject var model: PanelModel
    var body: some View {
        VStack(spacing: 0) {
            Rule()
            HStack(spacing: 14) {
                Button(L("Settings…"), action: model.onSettings)
                Spacer()
                Button(action: model.onMute) {
                    Text(muteText).foregroundColor(model.mutedUntil == nil ? .primary : .secondary)
                }
                Spacer()
                Button(L("Quit"), action: model.onQuit)
            }
            .buttonStyle(.plain).font(.system(size: 12))
            .padding(.horizontal, Metrics.pad).padding(.bottom, 10).padding(.top, 2)
        }
    }

    var muteText: String {
        guard let u = model.mutedUntil, u > model.now else { return L("Pause notifications for 1 hour") }
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return LF("Notifications paused until %@", f.string(from: u))
    }
}

/// Counts from waitboard-agent. The agent sends no repo or PR names, so this is a summary, not rows.
struct AgentSection: View {
    let snapshot: AgentSnapshot
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: L("From the background agent"), trailing: "")
            line(LF("%d running · %d failed", snapshot.running, snapshot.failed), tone: snapshot.failed > 0 ? Ink.fail : Ink.primary)
            if snapshot.unseenFailures > 0 { line("\(L("Unseen failures")) \(snapshot.unseenFailures)", tone: Ink.fail) }
            line("\(L("Open PRs")) \(snapshot.prsOpen)", tone: Ink.primary)
            if snapshot.runnersTotal > 0 || snapshot.runnersQueued > 0 {
                line("\(L("Runners")) " + LF("%d/%d busy · %d queued", snapshot.runnersBusy, snapshot.runnersTotal, snapshot.runnersQueued),
                     tone: snapshot.runnersQueued > 0 ? Ink.attention : Ink.primary)
            }
            if let left = snapshot.restRemaining { line(LF("GitHub quota left: %d", left), tone: Ink.secondary) }
        }
    }

    private func line(_ text: String, tone: Color) -> some View {
        Text(text).font(.system(size: 12)).foregroundColor(tone)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Metrics.pad).padding(.vertical, 3)
    }
}

/// A change the agent did not accept, said in words: never a silent failure.
struct AgentNoticeView: View {
    let title: String
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 13, weight: .semibold))
            Text(text).font(.system(size: 12)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.12)))
        .padding(.horizontal, Metrics.pad - 4).padding(.top, 10)
    }
}
