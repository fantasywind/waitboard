// `--snapshot <dir>`: render the panel, pop-ups, settings and menu bar items to PNG (dark and light) and exit.
import AppKit
import SwiftUI
import WaitBoardAgentLink
import WaitBoardCore
import WaitBoardHost

final class FlippedView: NSView { override var isFlipped: Bool { true } }

enum Snapshot {
    static func png<V: View>(_ view: V, dark: Bool, margin: CGFloat = 18, to url: URL) {
        let scheme: ColorScheme = dark ? .dark : .light
        let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme))
        let size = host.fittingSize
        host.frame = NSRect(x: margin, y: margin, width: size.width, height: size.height)
        let container = FlippedView(frame: NSRect(x: 0, y: 0, width: size.width + margin * 2, height: size.height + margin * 2))
        container.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        container.wantsLayer = true
        container.addSubview(host)
        container.appearance?.performAsCurrentDrawingAppearance {
            container.layer?.backgroundColor = (dark ? NSColor(white: 0.10, alpha: 1) : NSColor(white: 0.86, alpha: 1)).cgColor
        }
        container.layoutSubtreeIfNeeded()
        guard let rep = container.bitmapImageRepForCachingDisplay(in: container.bounds) else { return }
        container.cacheDisplay(in: container.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    static func model(_ board: BoardState, selected: DetailTarget? = nil) -> PanelModel {
        let m = PanelModel(board: board)
        m.opaque = true
        m.selected = selected
        m.now = Date()
        if case .trainLine(let id)? = selected, let row = board.trainStatus.first(where: { $0.id == id }) {
            let runs = Demo.trainLog(now: m.now)
            m.dash.load = { _ in runs }
            m.dash.open(repo: row.repo)
            m.dash.reload(sync: true)
        }
        return m
    }

    static func detail(_ board: BoardState, _ target: DetailTarget, hours: Int = 12, pick: GanttPick? = nil) -> some View {
        let m = model(board, selected: target)
        m.ganttHours = hours
        return DetailView(model: m, previewPick: pick)
    }

    /// The train card with the log `runs` loaded: a range, an account, optionally a tooltip ("bin", "seg" or "heat") and a tab.
    static func trainCard(_ row: TrainStatusRow, runs: [TrainRun], range: TrainDashRange = .month, driver: String? = nil, tip: String? = nil, tab: DashTab = .onBoard,
                          selected: Int? = nil, now: Date = Date()) -> some View {
        let dash = TrainDashModel()
        dash.load = { _ in runs }
        dash.range = range
        dash.open(repo: row.repo)
        dash.reload(sync: true)
        dash.driver = driver
        dash.tab = tab
        dash.selectedRun = selected
        return TrainStatusDetail.preview(row: row, now: now, dash: dash, tip: tip)
            .frame(width: Metrics.trainCardWidth)
            .background(Color(nsColor: .windowBackgroundColor))
    }

    /// The first failed job of the first architecture, so the tooltip in the snapshot has something to say.
    static func tipPick(_ board: BoardState, org: String, hours: Int) -> GanttPick? {
        guard let h = board.runnerHistory[org], let g = Gantt.build(h, hours: hours).groups.first else { return nil }
        return g.segs.indices.last { g.segs[$0].job.isFailure }.map { GanttPick(group: 0, seg: $0) }
    }

    static func panel(_ board: BoardState, selected: DetailTarget? = nil, muted: Date? = nil) -> some View {
        let m = model(board, selected: selected)
        m.mutedUntil = muted
        return PanelView(model: m)
    }

    /// The menu bar item in each state at 2x; the captions exist only in this snapshot.
    static func menuItems(_ states: [(String, MenuStatus)], dark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(states.enumerated()), id: \.offset) { _, st in
                HStack(spacing: 16) {
                    StatusItemPreview(status: st.1, dark: dark).frame(width: 190, alignment: .leading)
                    Text(st.0).font(.system(size: 12)).foregroundColor(.secondary)
                    Text(StatusItemLabel.description(st.1)).font(.system(size: 11)).foregroundColor(.secondary.opacity(0.7))
                }
            }
        }
        .padding(16)
        .background(dark ? Color(white: 0.17) : Color(white: 0.95))
    }

    static let demoMenuStates: [(String, MenuStatus)] = [
        ("idle: 12 faint dots", .idle),
        ("1 running", MenuStatus(running: 1)),
        ("3 running", MenuStatus(running: 3)),
        ("3 running, 2 queued", MenuStatus(running: 3, queued: 2)),
        ("queued only (2)", MenuStatus(queued: 2)),
        ("full: 8 running, 4 queued", MenuStatus(running: 8, queued: 4)),
        ("20 running, scaled to 12", MenuStatus(running: 20)),
        ("6 running, 6 queued, scaled", MenuStatus(running: 6, queued: 6)),
        ("unseen failure only", MenuStatus(unseenFailure: true)),
        ("unseen failure, 3 running", MenuStatus(running: 3, unseenFailure: true)),
        ("unseen failure, 3 running, 2 queued", MenuStatus(running: 3, queued: 2, unseenFailure: true)),
        ("GitHub unreachable, idle", MenuStatus(offline: true)),
        ("GitHub unreachable, 2 running, 1 queued", MenuStatus(running: 2, queued: 1, offline: true)),
    ]

    /// The pop-up beside the panel, as it appears while the pointer rests on a row.
    static func hovering(_ board: BoardState, _ target: DetailTarget) -> some View {
        HStack(alignment: .top, spacing: 6) {
            detail(board, target)
            panel(board, selected: target)
        }
    }

    /// Real IPC against the agent at the default (or WB_IPC_SOCKET) socket: one panel with the agent, one without, one with a refused change.
    static func runAgent(dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let link = AgentLink { _ in }
        let box = SnapBox()
        let done = DispatchSemaphore(value: 0)
        Task {
            box.snap = try? await AgentLink.fetchOnce(socketPath: link.socketPath)
            if box.snap != nil { box.outcome = await link.ack() }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 8)
        for dark in [true, false] {
            let tone = dark ? "dark" : "light"
            if let snap = box.snap {
                let m = model(AgentBoardMapping.board(from: snap, updatedAt: Date()))
                m.agent = snap
                png(PanelView(model: m), dark: dark, to: dir.appendingPathComponent("with-agent-\(tone).png"))
                m.agentNotice = (box.outcome ?? .agentGone).notice
                png(PanelView(model: m), dark: dark, to: dir.appendingPathComponent("write-refused-\(tone).png"))
                png(menuItems([("menu bar with the agent", snap.menu)], dark: dark), dark: dark, to: dir.appendingPathComponent("menubar-with-agent-\(tone).png"))
            }
            png(panel(Demo.board()), dark: dark, to: dir.appendingPathComponent("no-agent-\(tone).png"))
        }
        print("ok agent=\(box.snap != nil) ack=\(String(describing: box.outcome))")
    }

    static func run(dir: URL, demo: Bool, network: Bool) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = NSApplication.shared
        func out(_ name: String, dark: Bool) -> URL { dir.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png") }
        var summary = ""
        for dark in [true, false] {
            if demo {
                let b = Demo.board()
                png(panel(b, selected: .ci(Demo.expandedID)), dark: dark, to: out("main", dark: dark))
                png(panel(Demo.calm()), dark: dark, to: out("calm", dark: dark))
                png(panel(Demo.loggedOut()), dark: dark, to: out("state-gh-login", dark: dark))
                png(panel(Demo.rateLimited()), dark: dark, to: out("state-rate-limited", dark: dark))
                png(panel(Demo.unreadable()), dark: dark, to: out("state-unreadable", dark: dark))
                png(detail(b, .ci(Demo.expandedID)), dark: dark, to: out("detail-ci", dark: dark))
                for t in b.train { png(detail(b, .train(t.id)), dark: dark, to: out("detail-train-\(t.isOut ? "removed" : "boarded")", dark: dark)) }
                png(detail(b, .runner("Acme")), dark: dark, to: out("detail-runner", dark: dark))
                png(detail(b, .runner("Acme"), hours: 24), dark: dark, to: out("detail-runner-24h", dark: dark))
                png(detail(b, .runner("Acme"), pick: tipPick(b, org: "Acme", hours: 12)), dark: dark, to: out("detail-runner-tip", dark: dark))
                png(menuItems(demoMenuStates, dark: dark), dark: dark, to: out("menubar-items", dark: dark))
                png(hovering(b, .ci(Demo.expandedID)), dark: dark, to: out("hover-ci", dark: dark))
                if let t = b.train.first { png(hovering(b, .train(t.id)), dark: dark, to: out("hover-train", dark: dark)) }
                for t in b.trainStatus where !t.unreadable { png(detail(b, .trainLine(t.id)), dark: dark, to: out("detail-train-line-\(t.stalled ? "stalled" : "running")", dark: dark)) }
                if let t = b.trainStatus.first { png(hovering(b, .trainLine(t.id)), dark: dark, to: out("hover-train-line", dark: dark)) }
                if let t = b.trainStatus.first(where: { !$0.unreadable }) {
                    let runs = Demo.trainLog(now: Date())
                    for (name, range) in [("24h", TrainDashRange.day), ("14d", .fortnight), ("30d", .month)] {
                        png(trainCard(t, runs: runs, range: range), dark: dark, to: out("train-card-\(name)", dark: dark))
                    }
                    png(trainCard(t, runs: runs, driver: "bob", tab: .waiting), dark: dark, to: out("train-card-account", dark: dark))
                    for kind in ["bin", "seg", "heat"] { png(trainCard(t, runs: runs, tip: kind), dark: dark, to: out("train-card-tip-\(kind)", dark: dark)) }
                }
                png(hovering(b, .runner("Acme")), dark: dark, to: out("hover-runner", dark: dark))
                png(hovering(b, .runner("Initech")), dark: dark, to: out("hover-runner-denied", dark: dark))
                SettingsSnapshots.render(dark: dark) { name, view in png(view, dark: dark, to: out(name, dark: dark)) }
                summary = "demo ci=\(b.ci.count)"
            } else {
                let history = History()
                let engine = Engine(client: .gh(usage: UsageMeter(history: history)), history: history)
                engine.reloadSessions()
                if network { engine.poll() }
                let b = engine.board()
                png(panel(b), dark: dark, to: out("real-main", dark: dark))
                png(menuItems([("this board", b.menu)] + demoMenuStates, dark: dark), dark: dark, to: out("real-menubar-items", dark: dark))
                if let c = b.ci.first { png(detail(b, .ci(c.id)), dark: dark, to: out("real-detail-ci", dark: dark)) }
                for (i, t) in b.train.prefix(2).enumerated() { png(detail(b, .train(t.id)), dark: dark, to: out("real-detail-train-\(i + 1)", dark: dark)) }
                if let g = b.runners.first { png(detail(b, .runner(g.org.isEmpty ? g.name : g.org)), dark: dark, to: out("real-detail-runner", dark: dark)) }
                for repo in history.trainLogRepos().prefix(2) {
                    let now = Date()
                    let runs = history.trainRuns(repo: repo, since: now.addingTimeInterval(-TimeInterval(TrainLog.retentionDays) * 86400))
                    let row = b.trainStatus.first { $0.repo.lowercased() == repo.lowercased() }
                        ?? TrainStatusBuilder.rows([TrainData(repo: repo, fetchedAt: now)], now: now, prefs: Prefs())[0]
                    let slug = repo.replacingOccurrences(of: "/", with: "-")
                    for (name, range) in [("24h", TrainDashRange.day), ("14d", .fortnight), ("30d", .month)] {
                        png(trainCard(row, runs: runs, range: range, now: now), dark: dark, to: out("real-train-card-\(slug)-\(name)", dark: dark))
                    }
                    for kind in ["bin", "seg", "heat"] { png(trainCard(row, runs: runs, tip: kind, now: now), dark: dark, to: out("real-train-card-\(slug)-tip-\(kind)", dark: dark)) }
                    if let top = TrainDashStats.drivers(runs).first(where: { !$0.isEmpty }) {
                        png(trainCard(row, runs: runs, driver: top, tab: .selected, now: now), dark: dark, to: out("real-train-card-\(slug)-account", dark: dark))
                    }
                }
                let sess = engine.sessionSummary
                summary = "real sessions=\(sess.total) ci=\(b.ci.count) train=\(b.train.count) runners=\(b.runners.count) menu=\(b.menu) github=\(String(describing: engine.githubFailure)) banners=\(b.banners.map(\.title))"
                if dark { print(summary); for r in b.ci { print("  CI", r.title, "|", r.statusText, "|", r.sessionText) }; for r in b.train { print("  TRAIN", r.title, r.posText, r.text.prefix(60)) }; for r in b.runners { print("  RUNNER", r.name, r.text) }; print("  MENU", b.menu) }
            }
        }
        print("ok", summary)
    }
}

private final class SnapBox: @unchecked Sendable { var snap: AgentSnapshot?; var outcome: AgentWriteOutcome? }
