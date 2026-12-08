import ActivityKit
import SwiftUI
import UserNotifications
import WaitBoardActivity
import WaitBoardCore
import WaitBoardPhone

enum Appearance: String, CaseIterable {
    case system, light, dark
    var scheme: ColorScheme? { self == .light ? .light : self == .dark ? .dark : nil }
}

/// Process-wide wiring: the model, notifications, the Live Activity, launch flags for screenshots.
@MainActor
final class AppEnv: ObservableObject {
    static let shared = AppEnv()
    static let appGroup = "group.io.github.fantasywind.waitboard"

    let model: PhoneModel
    @AppStorage("appearance") var appearanceRaw = Appearance.system.rawValue
    @Published var tab: Int = 0
    @Published var onboarded: Bool
    @Published var notifyAuthorized = false
    let args = ProcessInfo.processInfo.arguments
    private var activity: Activity<WaitBoardActivityAttributes>?
    private var activityState: LiveActivityState?
    /// Every CI the card follows, the ones beyond its rows included (see `LiveSummary.advance`).
    private var activityTracked: [LiveRow] = []
    private var liveTokenTask: Task<Void, Never>?
    #if DEBUG
    private var debug: DebugHooks?
    #endif
    private var background: UIBackgroundTaskIdentifier = .invalid

    var appearance: Appearance { Appearance(rawValue: appearanceRaw) ?? .system }

    private init() {
        let fm = FileManager.default
        let container = fm.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroup) ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let defaults = UserDefaults(suiteName: Self.appGroup) ?? .standard
        model = PhoneModel(paths: .init(container: container.appendingPathComponent("WaitBoard", isDirectory: true)), defaults: defaults)
        onboarded = defaults.bool(forKey: "onboarded") || ProcessInfo.processInfo.arguments.contains("--demo") || ProcessInfo.processInfo.arguments.contains("--skip-onboarding")
        model.onNotice = { [weak self] e, id in self?.notify(e, id: id) }
        model.onAwaySummary = { [weak self] pass, fail in self?.awaySummary(pass, fail) }
        model.onBoard = { [weak self] b, at in self?.boardChanged(b, at: at) }
        UIDevice.current.isBatteryMonitoringEnabled = true
        model.start()
        watchLiveActivityTokens()
        #if DEBUG
        debug = DebugHooks(model: model, args: args) { [weak self] step in self?.debugLive(step: step) }
        #endif
        if let i = args.firstIndex(of: "--tab"), i + 1 < args.count, let t = Int(args[i + 1]) { tab = t }
        if args.contains("--demo") {
            if args.contains("--mark-running") { model.marked = ["Acme/widget#25"] }
            model.loadDemo()
        }
        if let i = args.firstIndex(of: "--appearance"), i + 1 < args.count { appearanceRaw = args[i + 1] }
        refreshAuthorization()
    }

    func finishOnboarding() {
        onboarded = true
        (UserDefaults(suiteName: Self.appGroup) ?? .standard).set(true, forKey: "onboarded")
    }

    // MARK: foreground and background

    func scenePhaseChanged(_ p: ScenePhase) {
        switch p {
        case .active: model.setForeground(true); refreshAuthorization(); Task { await dedupeLiveActivities() }
        case .inactive: break
        case .background:
            // the hand-over upload needs a few seconds the system only grants through a background task
            background = UIApplication.shared.beginBackgroundTask(withName: "waitboard.release") { [weak self] in self?.endBackground() }
            model.setForeground(false)
            model.releaseForBackground { [weak self] in self?.endBackground() }
        @unknown default: break
        }
    }

    private func endBackground() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background); background = .invalid
    }

    func open(url: URL) { if url.scheme == "waitboard" { tab = 3; model.preview(link: url.absoluteString) } }

    // MARK: notifications

    func refreshAuthorization() {
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let ok = s.authorizationStatus == .authorized || s.authorizationStatus == .provisional
            DispatchQueue.main.async { self.notifyAuthorized = ok }
        }
    }

    func requestAuthorization() async -> Bool {
        let ok = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        notifyAuthorized = ok
        if ok { UIApplication.shared.registerForRemoteNotifications() }
        return ok
    }

    /// The same content the extension renders for a push, as a local banner for an event that reached the app first (socket or catch-up fetch).
    private func notify(_ e: NoticeEvent, id: String) {
        let c = PushContent.make(event: e, eventId: id)
        let content = UNMutableNotificationContent()
        content.title = c.title; content.body = c.body
        content.sound = c.sound ? .default : nil
        content.interruptionLevel = c.level == .active ? .active : .passive
        if let t = c.threadId { content.threadIdentifier = t }
        content.userInfo = ["wb": ["id": id]]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: c.collapseId, content: content, trigger: nil))
    }

    private func awaySummary(_ pass: Int, _ fail: Int) {
        var parts: [String] = []
        if pass > 0 { parts.append(LF("%d passed", pass)) }
        if fail > 0 { parts.append(LF("%d failed", fail)) }
        let content = UNMutableNotificationContent()
        content.title = L("While you were away"); content.body = LF("While you were away: %@", parts.localizedList())
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "away-\(Int(Date().timeIntervalSince1970))", content: content, trigger: nil))
    }

    // MARK: Live Activity (starts with "Notify me when done", ends with the CI's final state)

    private func boardChanged(_ b: BoardState, at: Date) {
        #if DEBUG
        // the scripted sample card is not on the board: planning from the board would replace it
        if args.contains("--debug-live") { return }
        #endif
        let planned = LiveActivityPlanner.plan(board: b, current: activityState, tracked: activityTracked, now: Date())
        switch planned.action {
        case .none: break
        case .start(let s): start(s)
        case .update(let s): update(s, final: false)
        case .end(let s): update(s, final: true)
        }
        activityTracked = activityState == nil ? [] : planned.tracked
    }

    private func start(_ s: LiveActivityState) {
        let enabled = ActivityAuthorizationInfo().areActivitiesEnabled
        guard enabled, let wire = model.sealLive(s, stage: .start) else { NSLog("WB live activity not started: enabled=%d sealed=%d", enabled, model.sealLive(s, stage: .start) != nil); return }
        do {
            let a = try Activity.request(attributes: WaitBoardActivityAttributes(), content: .init(state: wire, staleDate: nil), pushType: .token)
            activityState = s
            model.recordLive(wire, activityId: a.id)
            adopt(a)
            NSLog("WB live activity started %@", a.id)
        } catch { NSLog("WB live activity request failed: %@", "\(error)"); activity = nil }
    }

    private func update(_ s: LiveActivityState, final: Bool) {
        activityState = final ? nil : s
        guard let a = activity, let wire = model.sealLive(s, stage: final ? .end : .update) else { return }
        Task {
            if final { await a.end(.init(state: wire, staleDate: nil), dismissalPolicy: .after(Date().addingTimeInterval(LiveActivityPlanner.lingerAfterEnd))); await MainActor.run { self.model.liveLedger.remove(a.id); self.activity = nil; self.liveTokenTask?.cancel(); self.model.registerLiveActivity(startToken: nil, updateToken: nil) } }
            else { await a.update(.init(state: wire, staleDate: Date().addingTimeInterval(8 * 3600))); await MainActor.run { self.model.recordLive(wire, activityId: a.id) } }
        }
    }

    /// Follows an activity (started here or by a push-to-start) and keeps its update token registered with the relay.
    private func adopt(_ a: Activity<WaitBoardActivityAttributes>) {
        activity = a
        Task { await dedupeLiveActivities() }
        liveTokenTask?.cancel()
        liveTokenTask = Task { [weak self] in for await t in a.pushTokenUpdates { self?.model.registerLiveActivity(startToken: nil, updateToken: t) } }
    }

    /// iOS 17.2: the token the relay uses to start the activity while the app is not running. Registered whenever it changes.
    private func watchLiveActivityTokens() {
        if #available(iOS 17.2, *) {
            Task { [weak self] in for await t in Activity<WaitBoardActivityAttributes>.pushToStartTokenUpdates { self?.model.registerLiveActivity(startToken: t, updateToken: nil) } }
        }
        Task { [weak self] in for await a in Activity<WaitBoardActivityAttributes>.activityUpdates { self?.adopt(a) } }
    }

    /// A holder change can leave two activities for one CI row (both holders pushed a start): keep the newest, end the others.
    func dedupeLiveActivities() async {
        let all = Activity<WaitBoardActivityAttributes>.activities
        // what each activity shows now goes into the ledger the widget reads (it can only remember in memory), so it keeps refusing an older card a relay replays
        for a in all { model.recordLive(a.content.state, activityId: a.id) }
        guard all.count > 1 else { return }
        let items = all.map { a in LiveActivityDedupe.Candidate(id: a.id, state: model.openLive(a.content.state)) }
        let losers = Set(LiveActivityDedupe.losers(items))
        for a in all where losers.contains(a.id) { await a.end(nil, dismissalPolicy: .immediate) }
        if let keep = all.first(where: { !losers.contains($0.id) }), losers.contains(activity?.id ?? "") { adopt(keep) }
    }

    #if DEBUG
    /// Scripted runs: the same path as a real start and end, with a sample card of three CIs. Step 0 starts it (one failed, one running, one queued),
    /// step 1 lets the running one pass, step 2 lets the queued one pass and ends the card.
    func debugLive(step: Int) {
        let now = Date()
        let pr = { (n: Int) in "https://github.com/acme/app/pull/\(n)" }
        let failed = LiveRow(rowId: "acme/api#219", repo: "api", ref: "#219", phase: .failed, done: 4, total: 5, failedName: "lint", failedCount: 2, url: pr(219), finishedAt: now)
        var running = LiveRow(rowId: "acme/web#7", repo: "web", ref: "#7", phase: .running, done: 8, total: 12, etaAt: now.addingTimeInterval(10 * 60), train: true, url: pr(7))
        var queued = LiveRow(rowId: "acme/app#3", repo: "app", ref: "#3", phase: .queued, done: 0, total: 2, runner: "ARM64", queuedSince: now.addingTimeInterval(-4 * 60), url: pr(3))
        let started = activityState?.startedAt ?? now
        func card(_ rows: [LiveRow]) -> LiveActivityState {
            let active = rows.filter { !$0.isFinal }
            return LiveActivityState(rows: rows, waiting: active.count, fastestEtaAt: active.compactMap(\.etaAt).min(), startedAt: started, updatedAt: now)
        }
        switch step {
        case 0: start(card([failed, running, queued]))
        case 1:
            running.phase = .passed; running.done = running.total; running.etaAt = nil; running.finishedAt = now
            update(card([failed, running, queued]), final: false)
        default:
            running.phase = .passed; running.done = running.total; running.etaAt = nil; running.finishedAt = now
            queued.phase = .passed; queued.done = queued.total; queued.runner = nil; queued.queuedSince = nil; queued.finishedAt = now
            update(card([failed, running, queued]), final: true)
        }
    }
    #endif
}
