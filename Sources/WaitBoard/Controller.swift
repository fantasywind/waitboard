// Status item, panel lifecycle, polling loop and notification hand-off.
import AppKit
import Combine
import SwiftUI
import WaitBoardAgentLink
import WaitBoardCore
import WaitBoardEngineJS
import WaitBoardHost
import WaitBoardRelay

final class PanelWindow: NSPanel {
    init(width: CGFloat, interactive: Bool) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: width, height: 100), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        ignoresMouseEvents = !interactive
        collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        let fx = NSVisualEffectView()
        fx.material = .menu
        fx.state = .active
        fx.blendingMode = .behindWindow
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 10
        fx.layer?.masksToBounds = true
        contentView = fx
    }
    override var canBecomeKey: Bool { true }
}

final class Controller: NSObject {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let panel = PanelWindow(width: Metrics.panelWidth, interactive: true)
    let detail = PanelWindow(width: Metrics.detailWidth, interactive: true)
    let model = PanelModel(board: BoardState(updatedAt: .distantPast))
    let history = History()
    let engine: Engine
    let notifyEngine: NotifyEngine
    let notifier = Notifier()
    let work = DispatchQueue(label: "waitboard.engine")
    var prefs: Prefs
    var watcher: DirectoryWatcher?
    var pollItem: DispatchWorkItem?
    var lastPoll = Date.distantPast
    let gate = RefreshGate()
    var monitors: [Any] = []
    var clock: Timer?
    var bag = Set<AnyCancellable>()
    var menuStatus: MenuStatus?
    /// What the status item shows right now; the appearance only matters for the non-template failure image
    var drawnStatus: (status: MenuStatus, appearance: NSAppearance.Name?)?
    /// Bumped for each visible refresh so a stale spinner timeout cannot hide a newer one
    var spinnerEpoch = 0
    var appearanceObservation: NSKeyValueObservation?
    /// Selftest only: a board that polling does not replace
    var pinnedBoard: BoardState?
    lazy var hover = HoverIntent<DetailTarget>(
        schedule: { delay, work in
            let item = DispatchWorkItem(block: work)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            return { item.cancel() }
        },
        onShow: { [weak self] target in self?.show(target) })
    var detailHost: NSHostingView<DetailView>?
    var settingsModel: SettingsModel
    var usageLogger: HourlyUsageLogger?
    let requests = WaitRequestStore()
    var waitObserver: NSObjectProtocol?
    let relay = RelayManager(sensors: MacSensors(), makeKeyStore: makeRelayKeyStore, hostName: { Host.current().localizedName })
    /// Who runs the relay: this app (as before) or waitboard-agent, with this app as its UI (docs/design/relay-in-agent.md).
    lazy var relayRemote = RelayRemote(model: settingsModel.relay)
    lazy var relayCoordinator = RelayCoordinator(local: relay, remote: relayRemote, keychain: makeKeychainRelayStore,
                                                          agentHoldsIdentity: { AgentIdentityStore.standard(supportDir: MacHost.supportDir, log: { _ in }).heldByAgent })
    /// Shadow mode (docs/engine/DESIGN.md 7): nil unless `WB_ENGINE=shadow` or the `WBEngine` default says so.
    var shadow: ShadowRunner?
    /// The link to waitboard-agent. While `agentLink.snapshot` is non-nil the app only listens; otherwise it works as it always did.
    let agentHub = AgentLinkHub()
    var agentLink: AgentLink { agentHub.link }
    /// The agent's board, only while the agent is looking at GitHub for this Mac. An agent that waits for the app's lock or for the identity move polls nothing:
    /// its board is frozen, so the app falls back to its own polling (docs/design/relay-in-agent.md 3.2).
    var agentSnapshot: AgentSnapshot? { AgentRelayState.agentPolls(relayCoordinator.agentState) ? agentLink.snapshot : nil }

    override init() {
        prefs = PrefsStore.load()
        engine = Engine(client: .gh(usage: UsageMeter(history: history)), history: history, prefs: prefs)
        let recorder = TrainLogRecorder(client: engine.client, history: history)
        recorder.canFetch = { [weak engine] in engine?.canRequestGitHub ?? false }
        // shadow mode compares the request tape with the TypeScript engine, which does not read the departure log: no recorder then
        engine.trainLog = ShadowRunner.isEnabled() ? nil : recorder
        notifyEngine = NotifyEngine(store: history)
        settingsModel = SettingsModel(prefs: prefs)
        super.init()
        installKeychainAccessLog()
        agentHub.onChange { [weak self] _ in self?.work.async { self?.publish() } }
        if ShadowRunner.isEnabled() { shadow = ShadowRunner(client: engine.client, history: history) }
    }

    // MARK: lifecycle

    func start() {
        notifier.start()
        notifier.onOpenPanel = { [weak self] row in
            guard let self else { return }
            if !self.panel.isVisible { self.toggle() }
            if let row, let target = DetailTarget.resolve(rowKey: row, in: self.model.board) { self.hover.adopt(target); self.show(target) }
        }
        model.onRefresh = { [weak self] in self?.pollNow(force: true) }
        model.onSettings = { [weak self] in self?.close(); SettingsWindow.shared.show() }
        engine.trainLog?.onChange = { [weak self] in DispatchQueue.main.async { self?.model.dash.reload() } }
        model.dash.load = { [weak self] repo in self?.history.trainRuns(repo: repo, since: Date().addingTimeInterval(-TimeInterval(TrainLog.retentionDays) * 86400)) ?? [] }
        // the card follows its content: more rows or a finished read change its height
        model.dash.objectWillChange.sink { [weak self] _ in DispatchQueue.main.async { self?.refreshDetail() } }.store(in: &bag)
        model.onQuit = { [weak self] in self?.relay.shutdown(); NSApp.terminate(nil) }
        model.onMute = { [weak self] in self?.toggleMute() }
        model.onToggleNotify = { [weak self] id in self?.toggleMark(id) }
        model.onHoverRow = { [weak self] t, inside in self?.hover.row(t, inside: inside) }
        model.onHoverPopup = { [weak self] inside in self?.hover.popup(inside: inside) }
        model.onOpenURL = { openURLString($0) }
        model.objectWillChange.sink { [weak self] _ in DispatchQueue.main.async { self?.fit(); self?.refreshDetail() } }.store(in: &bag)

        settingsModel.onChange = { [weak self] p in self?.update(replacing: p) }
        settingsModel.sessionInfo = { [weak self] in self?.work.sync { self?.engine.sessionSummary } ?? (0, 0, []) }
        settingsModel.usage = { [weak self] in
            guard let u = self?.engine.client.usage.hourly() else { return (0, 0) }
            return (u.graphqlPoints, u.restCalls)
        }
        settingsModel.repos = { [weak self] in
            guard let self else { return [] }
            return self.work.sync { self.engine.watchedRepos(sessions: self.engine.tracked, contexts: self.engine.contexts(for: self.engine.tracked)).map(\.slug) }
        }
        settingsModel.runnerCatalog = { [weak self] in
            guard let self else { return [] }
            return self.work.sync { self.engine.runnerCatalog() }
        }
        settingsModel.detectedTrains = { [weak self] in
            guard let self else { return [] }
            return self.work.sync { self.engine.detectedTrainRepos }
        }
        settingsModel.queryNotifyPermission = { [weak self] done in self?.notifier.permission(done) ?? done(.unsupported) }
        settingsModel.openNotificationSettings = { [weak self] in self?.notifier.openSystemSettings() }
        settingsModel.clearHistoryData = { [weak self] in
            guard let self else { return }
            self.work.async { self.history.clearAll() }
        }
        settingsModel.fetchRepoCandidates = { [weak self] in
            guard let client = self?.engine.client else { return .success([]) }
            return RepoDiscovery.fetchCandidates(client: client)
        }
        settingsModel.probeRepo = { [weak self] slug in
            guard let client = self?.engine.client else { return .notFound }
            return RepoDiscovery.probe(slug: slug, client: client)
        }
        SettingsWindow.shared.model = settingsModel

        statusItem.button?.target = self
        statusItem.button?.action = #selector(toggle)
        if let button = statusItem.button {
            showStatus(.idle)
            // the failure image is not a template, so redraw it when the bar's light/dark appearance changes.
            // Setting the image itself also fires this, so showStatus ignores a repeat of what is already drawn.
            appearanceObservation = button.observe(\.effectiveAppearance) { [weak self] _, _ in
                DispatchQueue.main.async { self?.showStatus(self?.menuStatus ?? .idle) }
            }
        }

        work.async { [weak self] in self?.engine.reloadSessions(); self?.publish() }
        watcher = DirectoryWatcher(path: homeDirectory + "/.claude/jobs", queue: work, matches: SessionLoader.reads) { [weak self] in
            // the timers publish what only time changes
            if self?.engine.reloadSessions() == true { self?.publish() }
        }
        let tick = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            self?.work.async { self?.engine.reloadSessions(); self?.publish() }
        }
        RunLoop.main.add(tick, forMode: .common)
        schedulePoll(after: 0)
        startUsageLog()
        startWaitSupport()
        relay.attach(self, model: settingsModel.relay)
        relayRemote.onNotices = { [weak self] notices in DispatchQueue.main.async { self?.notifier.deliver(notices) } }
        relayRemote.onPrefsChanged = { [weak self] in self?.reloadPrefs() }
        relayCoordinator.log = { FileHandle.standardError.write(Data(("[relay] " + $0 + "\n").utf8)) }
        relayCoordinator.onAgentState = { [weak self] _ in self?.work.async { self?.schedulePoll(after: 0) } }
        relayCoordinator.onAgentUnavailable = { [weak self] why in DispatchQueue.main.async { self?.settingsModel.relay.apply(why) } }
        settingsModel.relay.restartAgent = { [weak self] in
            DispatchQueue.global().async {
                do { try DaemonCLI.restart(.current()) }
                catch { DispatchQueue.main.async { self?.settingsModel.relay.error = L("The background service could not be restarted. Run `waitboard daemon install` in a terminal.") } }
            }
        }
        relayCoordinator.start()
        agentLink.start()
    }

    /// `waitboard wait` hands targets over as files plus a notification.
    func startWaitSupport() {
        startWaitFastLane()
        waitObserver = DistributedNotificationCenter.default().addObserver(forName: WaitFiles.notificationName, object: nil, queue: nil) { [weak self] _ in
            self?.work.async {
                self?.applyCLIRequests()
                guard self?.agentSnapshot == nil else { return }
                self?.serveWaiters()
            }
        }
    }

    /// Fast lane: every 5 s check whether an unfinished wait target has gone 30 s without a look, and if so look at just those targets.
    func startWaitFastLane() {
        let tick = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            // the background service saves `watch add|remove` to the shared preferences: take them over, or the next save here would undo them
            if self?.agentSnapshot != nil { self?.reloadPrefs() }
            self?.work.async {
                guard let self else { return }
                self.applyCLIRequests()
                guard self.agentSnapshot == nil else { return }
                self.engine.waiters = self.relay.waiters(local: self.requests.loadActive())
                guard self.engine.waitersDue() else { return }
                self.pollWaiters()
                self.writeState()
            }
        }
        RunLoop.main.add(tick, forMode: .common)
    }

    /// Engine queue: pick up new requests, look at their targets right away, publish state.json.
    func serveWaiters() {
        engine.waiters = relay.waiters(local: requests.loadActive())
        pollWaiters()
        writeState()
    }

    /// `waitboard ack`, `watch` and `notify-session` hand over request files; apply what is waiting and is this app's to apply.
    /// Notices are shown here even while the background service polls: it has no way to show them itself.
    func applyCLIRequests() {
        let mine = RequestOwnership.ofApp(relayActive: relay.active)
        guard mine.notices else { return }
        let notices = NotifySessionCLI.pending().map {
            Notice(id: "session-\($0.session)", kind: .summary, title: $0.title, body: $0.message, actionTitle: nil, actionURL: nil, rowKey: nil, passCount: 0, failCount: 0)
        }
        if !notices.isEmpty { notifier.deliver(notices) }
        guard mine.board else { return }
        let acked = AckCLI.pendingKeys()
        if !acked.isEmpty { engine.seenFailures.formUnion(acked); writeState() }
        let changes = RunCLI.pending()
        if !changes.isEmpty {
            changes.forEach(engine.runChanged)
            writeState()
            // GitHub takes a moment to show the new status
            if relay.active { relay.poke() } else { schedulePoll(after: 3) }
        }
        let watch = WatchCLI.pending()
        if !watch.isEmpty {
            DispatchQueue.main.async { [weak self] in self?.update { WatchCLI.apply(watch, to: &$0) } }
        }
    }

    /// The fast lane for `waitboard wait`: a shadow round of its own, since it moves the engine's state too.
    func pollWaiters() {
        let now = Date()
        shadow?.begin(.waiters, engine: engine, now: now)
        engine.pollWaiters(now: now)
        shadow?.end(.waiters, engine: engine, now: now)
    }

    func writeState() {
        var state = engine.waitState()
        relay.decorate(&state)
        try? state.write()
        try? engine.boardSummary(previous: BoardSummary.read()).write()
    }

    /// One line per whole hour in ~/Library/Logs/WaitBoard/usage.log.
    func startUsageLog() {
        let logger = HourlyUsageLogger(history: history, rates: { [weak self] in (self?.engine.client.restRate, self?.engine.client.graphqlRate) })
        usageLogger = logger
        let tick = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.work.async { logger.tick() } }
        RunLoop.main.add(tick, forMode: .common)
    }

    // MARK: data

    /// Runs on the engine queue.
    func publish() {
        let now = Date()
        // an agent is answering: the screen shows its numbers and nothing else (no local engine, no notices)
        if let snap = agentSnapshot {
            DispatchQueue.main.async { self.applyAgent(snap, now: now) }
            return
        }
        let board = engine.board(now: now)
        // in relay mode the holder plans and delivers notices (7.6); the local engine only speaks again when the relay is out of reach
        let notices = relay.active && !relay.degraded ? [] : notifyEngine.evaluate(board: board, now: now, prefs: engine.prefs)
        DispatchQueue.main.async { self.apply(board, notices) }
    }

    func applyAgent(_ snap: AgentSnapshot, now: Date) {
        guard agentSnapshot == snap else { return }
        let board = AgentBoardMapping.board(from: snap, updatedAt: now)
        model.agent = snap
        model.board = board
        model.mutedUntil = prefs.mutedUntil
        menuStatus = board.menu
        showStatus(board.menu)
    }

    func apply(_ board: BoardState, _ notices: [Notice]) {
        let board = pinnedBoard ?? board
        if model.agent != nil { model.agent = nil; model.agentNotice = nil }
        model.board = board
        model.mutedUntil = prefs.mutedUntil
        menuStatus = board.menu
        showStatus(board.menu)
        notifier.deliver(notices)
    }

    /// Touches the menu bar button only when the picture would differ: every set of `image` makes AppKit redraw the item.
    func showStatus(_ status: MenuStatus) {
        guard let button = statusItem.button else { return }
        let appearance = status.unseenFailure ? button.effectiveAppearance.name : nil
        if let drawn = drawnStatus, drawn.status == status, drawn.appearance == appearance { return }
        drawnStatus = (status, appearance)
        StatusItemLabel.apply(status, to: button)
    }

    func schedulePoll(after delay: TimeInterval) {
        pollItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let started = Date()
            // Only a requested refresh or the first poll after the panel opened is shown; background polls stay silent.
            let visible = self.gate.take()
            if visible {
                DispatchQueue.main.async {
                    self.spinnerEpoch += 1
                    let epoch = self.spinnerEpoch
                    self.model.isPolling = true
                    // a slow poll keeps going in the background, but the spinner does not turn forever
                    DispatchQueue.main.asyncAfter(deadline: .now() + RefreshGate.maximumVisible) {
                        if self.spinnerEpoch == epoch { self.model.isPolling = false }
                    }
                }
            }
            if self.agentSnapshot != nil {
                // waitboard-agent polls and holds the relay lease for this Mac: this loop only keeps the screen fresh
                self.publish()
                if visible { DispatchQueue.main.async { self.spinnerEpoch += 1; self.model.isPolling = false } }
                self.schedulePoll(after: 5)
                return
            }
            self.engine.waiters = self.relay.waiters(local: self.requests.loadActive())
            if self.relay.active {
                // the relay runtime decides who polls; this loop only keeps the screen fresh. While the relay is unreachable
                // (degraded) the board stays as the holder last published it: only the wait fast lane looks at GitHub, for this Mac's
                // own `waitboard wait` targets, so several Macs cut off at once do not each poll the whole board.
                self.publish()
                self.schedulePoll(after: 5)
                return
            }
            if AgentLock.isHeld() {
                // the waitboard-agent LaunchAgent polls for this Mac (one poller at a time): this loop only keeps the screen fresh
                self.publish()
                self.schedulePoll(after: 5)
                return
            }
            let roundNow = Date()
            self.shadow?.begin(.board, engine: self.engine, now: roundNow)
            self.engine.poll(now: roundNow)
            self.shadow?.end(.board, engine: self.engine, now: roundNow)
            self.writeState()
            self.lastPoll = Date()
            self.publish()
            if visible {
                let shown = RefreshGate.remainingVisible(elapsed: Date().timeIntervalSince(started))
                DispatchQueue.main.asyncAfter(deadline: .now() + shown) { self.spinnerEpoch += 1; self.model.isPolling = false }
            }
            self.schedulePoll(after: self.engine.nextInterval())
        }
        pollItem = item
        work.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func pollNow(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastPoll) > 5 else { return }
        if agentSnapshot != nil { Task { await agentLink.refresh() }; return }
        if relay.active { relay.poke(); return }
        gate.arm()
        schedulePoll(after: 0)
    }

    // MARK: preferences

    func update(_ change: (inout Prefs) -> Void) {
        var p = prefs
        change(&p)
        update(replacing: p)
    }

    func update(replacing p: Prefs) {
        prefs = p
        PrefsStore.save(p)
        if settingsModel.prefs != p { settingsModel.prefs = p }
        work.async { [weak self] in self?.engine.prefs = p; self?.publish() }
        relay.localPrefsChanged(p)
    }

    /// The background service saved preferences (shared ones from another device): take them over without writing them back.
    func reloadPrefs() {
        let p = PrefsStore.load()
        guard p != prefs else { return }
        prefs = p
        if settingsModel.prefs != p { settingsModel.prefs = p }
        work.async { [weak self] in self?.engine.prefs = p; self?.publish() }
    }

    func toggleMute() {
        update { $0.mutedUntil = $0.isMuted(Date()) ? nil : Date().addingTimeInterval(3600) }
    }

    func toggleMark(_ id: String) {
        update { p in
            if let i = p.markedTargets.firstIndex(of: id) { p.markedTargets.remove(at: i) } else { p.markedTargets.append(id) }
        }
    }

    // MARK: panel

    @objc func toggle() {
        if panel.isVisible { close(); return }
        guard let button = statusItem.button, let win = button.window else { return }
        if let snap = agentSnapshot {
            // the agent owns the failure list: ask it to mark them seen, and say so when it refuses
            model.agentNotice = nil
            if snap.unseenFailures > 0, snap.canAck {
                Task { [weak self] in
                    guard let self else { return }
                    let outcome = await self.agentLink.ack()
                    await MainActor.run { self.model.agentNotice = outcome.notice }
                }
            }
        } else {
            let seen = Set(model.board.failureKeys)
            work.async { [weak self] in self?.engine.seenFailures.formUnion(seen); self?.publish() }
        }
        pollNow()
        model.now = Date()
        model.mutedUntil = prefs.mutedUntil
        model.freezeOrder()
        let host = NSHostingView(rootView: PanelView(model: model))
        panel.contentView?.subviews.forEach { $0.removeFromSuperview() }
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        panel.contentView?.addSubview(host)
        let size = host.fittingSize
        let anchor = win.frame
        let screen = win.screen?.visibleFrame ?? NSScreen.main!.visibleFrame
        let x = min(max(anchor.maxX - size.width, screen.minX + 6), screen.maxX - size.width - 6)
        panel.setFrame(NSRect(x: x, y: anchor.minY - size.height - 4, width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
        relay.sensors.viewing = true
        relayCoordinator.setViewing(true)
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in self?.close() } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] e in
            if e.keyCode == 53 { self?.close(); return nil }
            return e
        } as Any)
        clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.model.now = Date() }
    }

    func close() {
        panel.orderOut(nil)
        relay.sensors.viewing = false
        relayCoordinator.setViewing(false)
        // Drop the hosted views: SwiftUI keeps running their animations (the running-segment fade) while the panel is hidden.
        panel.contentView?.subviews.forEach { $0.removeFromSuperview() }
        hover.reset()
        closeDetail()
        clock?.invalidate()
        clock = nil
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
    }

    /// Re-measure after the content changed (a row expanded, rows added) keeping the top edge in place.
    func fit() {
        guard panel.isVisible, let host = panel.contentView?.subviews.first else { return }
        let size = host.fittingSize
        guard abs(size.height - panel.frame.height) > 0.5 else { return }
        let top = panel.frame.maxY
        host.frame = NSRect(origin: .zero, size: size)
        panel.setFrame(NSRect(x: panel.frame.minX, y: top - size.height, width: size.width, height: size.height), display: true)
    }

    // MARK: detail pop-up

    /// Open the pop-up of `target` beside the panel, lined up with its row; nil closes it. Called by `hover`, never by a click.
    func show(_ target: DetailTarget?) {
        guard let target, target.exists(in: model.board), panel.isVisible else { closeDetail(); return }
        guard target != model.selected else { return }
        let screen = panel.screen?.visibleFrame ?? NSScreen.main!.visibleFrame
        if case .trainLine(let id) = target, let row = model.board.trainStatus.first(where: { $0.id == id }) {
            model.dash.maxHeight = screen.height - 12
            model.dash.open(repo: row.repo)
            updateTrainLog(repo: row.repo)
        }
        model.selected = target
        let host = NSHostingView(rootView: DetailView(model: model))
        detail.contentView?.subviews.forEach { $0.removeFromSuperview() }
        let size = host.fittingSize
        guard size.height > 40 else { closeDetail(); return }
        host.frame = NSRect(origin: .zero, size: size)
        detail.contentView?.addSubview(host)
        detailHost = host
        var x = panel.frame.minX - size.width - 6
        if x < screen.minX + 6 { x = panel.frame.maxX + 6 }
        let rowTop = panel.frame.maxY - (model.rowFrames[target]?.minY ?? 0)
        let top = max(min(rowTop, panel.frame.maxY), screen.minY + size.height + 6)
        detail.setFrame(NSRect(x: x, y: top - size.height, width: size.width, height: size.height), display: true)
        detail.orderFrontRegardless()
    }

    func closeDetail() {
        detail.orderOut(nil)
        detail.contentView?.subviews.forEach { $0.removeFromSuperview() }
        detailHost = nil
        if model.selected != nil { model.selected = nil }
        hover.adopt(nil)
    }

    /// The board changed under an open pop-up: close it when its row is gone, otherwise follow its height.
    func refreshDetail() {
        guard let target = model.selected else { return }
        guard target.exists(in: model.board) else { closeDetail(); return }
        guard let host = detailHost else { return }
        let size = host.fittingSize
        guard abs(size.height - detail.frame.height) > 0.5 else { return }
        let screen = (detail.screen ?? panel.screen ?? NSScreen.main)?.visibleFrame
        // the top edge stays put, unless the card grew past the bottom of the screen
        let top = max(detail.frame.maxY, (screen?.minY ?? 0) + size.height + 6)
        host.frame = NSRect(origin: .zero, size: size)
        detail.setFrame(NSRect(x: detail.frame.minX, y: top - size.height, width: size.width, height: size.height), display: true)
    }

    /// A device that holds the lease brings the saved departure log of the repo up to date in the background (at most every 15 minutes); the card shows the saved log at once.
    func updateTrainLog(repo: String) {
        work.async { [weak self] in
            guard let self, let c = self.engine.trainConfigs.values.first(where: { $0.repo.lowercased() == repo.lowercased() }) else { return }
            self.engine.trainLog?.windowOpened(config: c, openTrain: self.engine.openTrain(repo: c.repo), now: Date())
        }
    }
}
