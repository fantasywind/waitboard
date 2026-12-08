// The phone app's state and actions: enrollment (pairing by QR), the runtime loop, standalone polling, token, preferences. SwiftUI reads it; nothing here imports UIKit.
import Combine
import Foundation
import WaitBoardActivity
import WaitBoardCore
import WaitBoardEngineJS
import WaitBoardRelay

public struct PhoneDeviceRow: Identifiable, Equatable {
    public var id: String
    public var name: String
    public var kind: DeviceKind
    public var role: DeviceRole
    public var state: String
    public var isSelf: Bool
    public var canRevoke: Bool
    public var verified: Bool
    public var dependents: [String]
}

public enum PairingProgress: Equatable {
    case idle
    /// The scanned link is shown for the user to check against the Mac (fingerprint of the approver, relay, our own fingerprint).
    case confirm(PairingPreview)
    case waiting(PairingPreview, until: Date)
    case failed(String)
}

public struct PairingPreview: Equatable {
    public var relayHost: String
    public var approverFingerprint: String
    public var ownFingerprint: String
    public var link: String
}

public final class PhoneModel: ObservableObject {
    public struct Paths {
        public var container: URL
        public var accessGroup: String?
        public init(container: URL, accessGroup: String? = nil) { self.container = container; self.accessGroup = accessGroup }
    }

    // MARK: published state
    @Published public private(set) var board: BoardState?
    @Published public private(set) var boardAt: Date?
    @Published public private(set) var enrolled = false
    @Published public private(set) var status: PhoneStatus?
    @Published public private(set) var devices: [PhoneDeviceRow] = []
    @Published public private(set) var unconfirmed: [PhoneDeviceRow] = []
    @Published public private(set) var vault: PhoneRuntime.VaultLine?
    @Published public private(set) var missedRotation = false
    @Published public private(set) var relayHost = ""
    @Published public private(set) var deviceName = ""
    @Published public private(set) var ownFingerprint = ""
    @Published public private(set) var isOwner = true
    @Published public var pairing: PairingProgress = .idle
    @Published public private(set) var error: String?
    @Published public private(set) var offline = false
    @Published public private(set) var githubLogin: String?
    @Published public private(set) var hasToken = false
    @Published public private(set) var tokenChecking = false
    @Published public var marked: Set<String> = []
    @Published public var devicePrefs = DevicePrefs()
    @Published public var notifyOn: NotifyOn = .activeDevice
    @Published public var pollHere = true
    @Published public var extraRepos: [String] = []

    // MARK: hooks for the app
    /// A banner to show now (foreground).
    public var onNotice: (NoticeEvent, String) -> Void = { _, _ in }
    public var onAwaySummary: (Int, Int) -> Void = { _, _ in }
    /// The board changed; the app updates its Live Activity here.
    public var onBoard: (BoardState, Date) -> Void = { _, _ in }

    // MARK: internals
    private let paths: Paths
    private let store: KeyStore
    private let defaults: UserDefaults
    /// What the Live Activity widget last drew, in the app group defaults the widget reads.
    public lazy var liveLedger: LiveLedger = DefaultsLiveLedger(defaults)
    /// The widget key and this device's id, in files of the app group container the widget reads (it cannot read the keychain); see `RelaySession.ensureLiveKey`.
    public let liveFiles: LiveKeyFiles
    private let queue = DispatchQueue(label: "waitboard.phone")
    private let sensors = PhoneSensors()
    private let boardReader: PhoneBoard
    private let history: History
    public let rendered: RenderedCache
    private let engine: HolderEngine?
    private var runtime: PhoneRuntime?
    /// The shared preferences this phone has no screen for (poll intervals, hidden runners, train repos ...), kept as the relay last had them.
    private var sharedRest = SharedPrefs()
    private var session: RelaySession?
    private var config: RelayConfig?
    private var socket: PhoneSocket?
    private var timer: DispatchSourceTimer?
    private var standaloneNextAt = Date.distantPast
    private var standalonePolling = false
    private var standaloneWarm: EngineState?
    private var demo = false
    private var pendingPush: (token: String, environment: String)?
    private var liveStartToken: String?
    private var liveToken: String?
    private var pushSent = false

    public init(paths: Paths, defaults: UserDefaults = .standard, store: KeyStore? = nil, engine: HolderEngine? = nil) {
        self.paths = paths; self.defaults = defaults
        liveFiles = LiveKeyFiles(directory: paths.container.appendingPathComponent("live", isDirectory: true))
        try? FileManager.default.createDirectory(at: paths.container, withIntermediateDirectories: true)
        self.store = store ?? SecureStore(accessGroup: paths.accessGroup)
        history = History(path: paths.container.appendingPathComponent("history.sqlite").path)
        rendered = RenderedCache(directory: paths.container.appendingPathComponent("rendered"))
        boardReader = PhoneBoard(historyPath: paths.container.appendingPathComponent("board.sqlite").path)
        var token: () -> String? = { [store = self.store] in (try? store.read(PhoneModel.tokenName)).flatMap { String(data: $0, encoding: .utf8) } }
        var apiBase: URL?
        #if DEBUG
        // end-to-end runs: a fake GitHub on this machine and a token for it (never compiled into a release)
        let env = ProcessInfo.processInfo.environment
        apiBase = env["WB_GITHUB_API"].flatMap(URL.init(string:))
        if apiBase != nil, let t = env["WB_GITHUB_TOKEN"] { let real = token; token = { real() ?? t } }
        #endif
        let tokenFn = token
        #if canImport(JavaScriptCore)
        self.engine = engine ?? JSHolderEngine(http: JSHolderEngine.githubHandler(token: tokenFn, apiBase: apiBase))
        #else
        self.engine = engine
        #endif
        marked = Set(defaults.stringArray(forKey: "marked") ?? [])
        extraRepos = defaults.stringArray(forKey: "extraRepos") ?? []
        pollHere = defaults.object(forKey: "pollHere") as? Bool ?? true
        notifyOn = NotifyOn(rawValue: defaults.string(forKey: "notifyOn") ?? "") ?? .activeDevice
        if let d = defaults.data(forKey: "devicePrefs"), let p = try? JSONDecoder().decode(DevicePrefs.self, from: d) { devicePrefs = p } else { devicePrefs.ciScope = .marked }
        if let d = defaults.data(forKey: "sharedPrefs"), let v = try? JSONDecoder().decode(SharedPrefs.self, from: d) { sharedRest = v }
        hasToken = tokenFn() != nil
        sensors.userAllowsPolling = pollHere
        sensors.hasToken = hasToken
        sensors.onChange = { [weak self] in self?.queue.async { self?.runtime?.conditionsChanged() } }
    }

    static let tokenName = "github.token"

    // MARK: lifecycle

    public func start() {
        guard timer == nil else { return }
        sensors.start()
        queue.async { self.restoreEnrollment() }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume(); timer = t
    }

    public func setForeground(_ fg: Bool) {
        sensors.setForeground(fg)
        queue.async {
            if fg { self.runtime?.pokePoll(); self.standaloneNextAt = .distantPast }
            else { self.runtime?.shutdown() }          // release with a hand-over; the sensors already report `background`
        }
    }

    /// The system gave a few seconds of background time: run `finish` once the hand-over is out.
    public func releaseForBackground(then finish: @escaping () -> Void) {
        queue.async { self.runtime?.shutdown(); DispatchQueue.main.async(execute: finish) }
    }

    private func restoreEnrollment() {
        do {
            guard runtime == nil, let device = try Enrollment.restore(store: store) else { return }
            try open(device)
        } catch { publish(error: Self.text(error)) }
    }

    private func open(_ device: EnrolledDevice) throws {
        let s = try device.session(store: store)
        closeRelay()
        session = s; config = device.config
        let b = boardReader, h = history, r = rendered, sensors = self.sensors
        guard let engine else { return }
        let rt = PhoneRuntime(session: s, engine: engine, board: b, history: h, conditions: { sensors.conditions() })
        // a device that was revoked loses what lets a card be opened, and what the card drew
        rt.queue = queue; rt.delegate = self; rt.onSelfRevoked = { [weak self] in self?.dropLive(s) }; rt.rendered = r
        rt.liveFiles = liveFiles
        _ = try? s.ensureLiveKey(files: liveFiles)
        rt.prefs = devicePrefs
        rt.sharedPrefs.seed(sharedSnapshot())
        rt.onSharedPrefs = { [weak self] s, fields in self?.receiveShared(s, fields) }
        rt.log = { FileHandle.standardError.write(Data(("[phone] " + $0 + "\n").utf8)) }
        runtime = rt
        let sock = PhoneSocket(client: RelayHTTPClient(baseURL: device.config.relayURL, identity: s.identity), onMessage: { [weak self] m in self?.queue.async { self?.runtime?.serverMessage(m) } })
        socket = sock; sock.start()
        rt.start()
        let host = URL(string: device.config.relayURL)?.host ?? device.config.relayURL
        DispatchQueue.main.async { self.enrolled = true; self.relayHost = host; self.isOwner = device.config.role == .owner; self.ownFingerprint = s.identity.fingerprint }
        sendPushToken()
    }

    /// Stop the current runtime (lease, holder state) and socket, if any. Only ever one of each exists: every path that builds a new one goes through here first. Queue only.
    func closeRelay() {
        runtime?.stop(); runtime = nil
        socket?.stop(); socket = nil
    }

    var tickTimersForTesting: Int { queue.sync { timer == nil ? 0 : 1 } }
    var runtimeForTesting: PhoneRuntime? { queue.sync { runtime } }
    func openForTesting(_ device: EnrolledDevice) throws { try queue.sync { try open(device) } }

    private func tick() {
        if demo { return }
        if let rt = runtime { rt.tick(); refreshPublished(rt) } else { standaloneStep() }
    }

    // MARK: standalone (no relay): foreground only, no lease

    private func standaloneStep() {
        guard sensors.isForeground, pollHere, hasToken, let engine, !standalonePolling, Date() >= standaloneNextAt else { return }
        standalonePolling = true
        let now = Date(), warm = standaloneWarm
        standaloneWarm = nil
        var prefs = Prefs(); prefs.extraRepos = extraRepos; prefs.markedTargets = Array(marked)
        Task { [weak self] in
            let result: Result<PhoneRound, Error>
            do { result = .success(try await engine.round(now: now, inputs: RoundInputs(prefs: prefs), warmStart: warm)) } catch { result = .failure(error) }
            self?.queue.async {
                guard let self else { return }
                self.standalonePolling = false
                switch result {
                case .failure(let e): self.standaloneNextAt = Date().addingTimeInterval(30); self.publish(error: "\(e)")
                case .success(let round):
                    self.standaloneNextAt = Date().addingTimeInterval(round.nextInterval)
                    self.boardReader.apply(round.view, manifests: [], now: now)
                    self.publishBoard(at: now)
                }
            }
        }
    }

    public func refreshNow() {
        queue.async { self.runtime?.pokePoll(); self.standaloneNextAt = .distantPast }
    }

    // MARK: publishing to the UI

    private func publishBoard(at: Date) {
        let b = boardReader.board(now: Date())
        DispatchQueue.main.async { self.board = b; self.boardAt = at; self.offline = false; self.onBoard(b, at) }
    }

    private func publish(error: String?) { DispatchQueue.main.async { self.error = error } }

    private func refreshPublished(_ rt: PhoneRuntime) {
        let st = rt.status, v = rt.vault, miss = rt.missedRotation, me = session?.deviceId
        let all = rt.devices.filter { $0.record.revoked != true }
        let trusted = session?.trustedDevices ?? []
        let rows = all.map { d -> PhoneDeviceRow in
            let isHolder = d.record.deviceId == st.holder
            let state = isHolder ? L("Polling") : (d.record.eligible == false ? L("Not eligible") : L("Standby"))
            let lost = isOwner ? (session?.devicesLosingTrust(ifRevoking: d.record.deviceId, devices: all.map(\.record)).subtracting([d.record.deviceId]) ?? []) : []
            return PhoneDeviceRow(id: d.record.deviceId, name: d.meta?.name ?? String(d.record.deviceId.prefix(8)) + "…", kind: d.record.kind, role: d.record.role,
                                  state: state, isSelf: d.record.deviceId == me, canRevoke: isOwner && d.record.deviceId != me, verified: trusted.contains(d.record.deviceId),
                                  dependents: all.filter { lost.contains($0.record.deviceId) }.map { $0.meta?.name ?? "?" }.sorted())
        }
        let unc = isOwner ? rt.unconfirmedRevocations.map { d in
            PhoneDeviceRow(id: d.record.deviceId, name: d.meta?.name ?? String(d.record.deviceId.prefix(8)) + "…", kind: d.record.kind, role: d.record.role, state: L("Not confirmed"),
                           isSelf: false, canRevoke: true, verified: false, dependents: [])
        } : []
        DispatchQueue.main.async {
            if self.status != st { self.status = st }
            if self.devices != rows { self.devices = rows }
            if self.unconfirmed != unc { self.unconfirmed = unc }
            self.vault = v; self.missedRotation = miss
            self.offline = st.degraded
        }
    }

    // MARK: pairing (this phone scans the QR)

    /// A scanned or pasted link: parse it and show what the user must compare. Nothing is sent yet.
    public func preview(link text: String) {
        do {
            let l = try PairingLink.parse(text)
            let id = try store.identity()
            pairing = .confirm(PairingPreview(relayHost: URL(string: l.relayURL)?.host ?? l.relayURL, approverFingerprint: l.approverFingerprint, ownFingerprint: id.fingerprint, link: text))
        } catch { pairing = .failed(Self.text(error)) }
    }

    public func join(name: String) {
        guard case .confirm(let p) = pairing else { return }
        pairing = .waiting(p, until: Date().addingTimeInterval(300))
        let store = self.store
        DispatchQueue.global().async {
            do {
                let link = try PairingLink.parse(p.link)
                let meta = DeviceMeta(name: name.isEmpty ? "iPhone" : name, model: "iPhone")
                let device = try Enrollment.join(link: link, kind: .ios, meta: meta, store: store)
                self.queue.async {
                    do { try self.open(device); DispatchQueue.main.async { self.pairing = .idle; self.deviceName = meta.name } } catch { DispatchQueue.main.async { self.pairing = .failed(Self.text(error)) } }
                }
            } catch { DispatchQueue.main.async { self.pairing = .failed(Self.text(error)) } }
        }
    }

    public func cancelPairing() { pairing = .idle }

    // MARK: devices

    public func revoke(_ id: String) {
        guard let s = session, let c = config else { return }
        DispatchQueue.global().async {
            do { try s.revoke(deviceId: id, client: RelayHTTPClient(baseURL: c.relayURL, identity: s.identity)) } catch { self.publish(error: Self.text(error)) }
        }
    }

    public func confirmRevocation(_ id: String) {
        queue.async {
            do { try self.runtime?.confirmRevocation(id) } catch { self.publish(error: Self.text(error)) }
        }
    }

    public func leaveRelay() {
        guard let s = session, let c = config else { return }
        queue.async {
            self.closeRelay()
            _ = try? s.leaveRelay(client: RelayHTTPClient(baseURL: c.relayURL, identity: s.identity), store: self.store)
            self.dropLive(s)
            self.session = nil; self.config = nil
            DispatchQueue.main.async { self.enrolled = false; self.devices = []; self.status = nil; self.vault = nil }
        }
    }

    // MARK: push token (DESIGN 7.5)

    /// `didRegisterForRemoteNotificationsWithDeviceToken`: the relay needs it in clear to address the push.
    public func registerPush(token: Data, sandbox: Bool) {
        queue.async {
            self.pendingPush = (token.map { String(format: "%02x", $0) }.joined(), sandbox ? "sandbox" : "production")
            self.pushSent = false
            self.sendPushToken()
        }
    }

    /// The Live Activity tokens (nil clears one). The relay replaces the whole registration on every PUT, so the three tokens always go together.
    public func registerLiveActivity(startToken: Data?, updateToken: Data?) {
        let hex: (Data?) -> String? = { $0.map { $0.map { String(format: "%02x", $0) }.joined() } }
        queue.async {
            self.liveStartToken = hex(startToken) ?? self.liveStartToken
            if updateToken != nil || startToken == nil { self.liveToken = hex(updateToken) }
            self.pushSent = false
            self.sendPushToken()
        }
    }

    /// Seals the state the activity shows for this phone's own widget (`{v,id,c,s,w}`): the widget never gets plaintext. nil without a widget key (not enrolled).
    public func sealLive(_ s: LiveActivityState, stage: LiveStage) -> LiveActivityWire? { LiveStateOpener.seal(s, stage: stage, files: liveFiles) }

    /// Opens the state of a running activity (sent by a push or sealed locally). nil without a widget key or when it does not open.
    public func openLive(_ w: LiveActivityWire) -> LiveActivityState? { LiveStateOpener.open(w, files: liveFiles) }

    /// The app, in the foreground: remembers the card an activity shows now in the ledger the widget reads, so the widget keeps refusing an older card the relay replays.
    public func recordLive(_ w: LiveActivityWire, activityId: String) { LiveStateOpener.record(w, files: liveFiles, activityId: activityId, ledger: liveLedger) }

    /// Leave and revoke: the widget key and what the card drew are deleted (queue only).
    private func dropLive(_ s: RelaySession) {
        s.dropLiveKey(files: liveFiles)
        liveLedger.removeAll()
    }

    private func sendPushToken() {
        guard let p = pendingPush, !pushSent, let s = session, let c = config else { return }
        let start = liveStartToken, live = liveToken
        DispatchQueue.global().async {
            do { try RelayHTTPClient(baseURL: c.relayURL, identity: s.identity).putPushToken(p.token, environment: p.environment, liveActivityStartToken: start, liveActivityToken: live); self.queue.async { self.pushSent = true } }
            catch { self.publish(error: Self.text(error)) }
        }
    }

    // MARK: GitHub token (a fine-grained PAT; the device flow is phase 3)

    public func setToken(_ token: String) {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        queue.async {
            do { if t.isEmpty { try self.store.remove(Self.tokenName) } else { try self.store.write(Self.tokenName, Data(t.utf8)) } } catch { self.publish(error: "\(error)"); return }
            self.sensors.githubState = .ok
            self.sensors.hasToken = !t.isEmpty
            self.standaloneNextAt = .distantPast
            DispatchQueue.main.async { self.hasToken = !t.isEmpty; self.githubLogin = nil }
            self.runtime?.conditionsChanged()
            if !t.isEmpty { self.verifyToken() }
        }
    }

    /// GET /user with the stored token: the login for the settings page, and `authFailed` for the election when GitHub says 401.
    public func verifyToken() {
        guard let t = (try? store.read(Self.tokenName)).flatMap({ String(data: $0, encoding: .utf8) }) else { return }
        DispatchQueue.main.async { self.tokenChecking = true }
        var r = URLRequest(url: URL(string: "https://api.github.com/user")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        r.setValue("Bearer " + t, forHTTPHeaderField: "Authorization"); r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept"); r.setValue("WaitBoard", forHTTPHeaderField: "User-Agent")
        URLSession(configuration: .ephemeral).dataTask(with: r) { data, resp, _ in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let login = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })?["login"] as? String
            self.queue.async {
                if status == 401 { self.sensors.githubState = .authFailed } else if status == 200 { self.sensors.githubState = .ok }
                self.runtime?.conditionsChanged()
            }
            DispatchQueue.main.async { self.tokenChecking = false; self.githubLogin = login }
        }.resume()
    }

    // MARK: preferences

    public func toggleNotify(_ rowId: String) {
        DispatchQueue.main.async {
            if self.marked.contains(rowId) { self.marked.remove(rowId) } else { self.marked.insert(rowId) }
            self.defaults.set(Array(self.marked), forKey: "marked")
            let m = self.marked
            let shared = self.sharedSnapshot()
            self.queue.async {
                self.runtime?.sharedPrefsChanged(shared)
                var p = self.boardReader.prefs; p.markedTargets = Array(m); self.boardReader.prefs = p
                if !self.demo { self.publishBoard(at: self.boardAt ?? Date()) }
            }
            if self.demo { self.demoRefresh() }
        }
    }

    /// What this phone holds of the shared preferences, assembled from the screens' values (main thread).
    private func sharedSnapshot() -> SharedPrefs {
        var s = sharedRest
        s.markedTargets = marked.sorted(); s.extraRepos = extraRepos; s.notifyOn = notifyOn
        return s
    }

    /// A shared preference that came from another device (the runtime's queue): put it where the screens and the board read it.
    private func receiveShared(_ s: SharedPrefs, _ fields: Set<SharedPrefs.Field>) {
        sharedRest = s
        defaults.set(try? JSONEncoder().encode(s), forKey: "sharedPrefs")
        var p = boardReader.prefs; s.apply(to: &p, fields: fields); boardReader.prefs = p
        DispatchQueue.main.async {
            if fields.contains(.markedTargets) { self.marked = Set(s.markedTargets); self.defaults.set(Array(self.marked), forKey: "marked") }
            if fields.contains(.extraRepos) { self.extraRepos = s.extraRepos; self.defaults.set(self.extraRepos, forKey: "extraRepos") }
            if fields.contains(.notifyOn) { self.notifyOn = s.notifyOn; self.defaults.set(self.notifyOn.rawValue, forKey: "notifyOn") }
            self.queue.async { if !self.demo { self.publishBoard(at: self.boardAt ?? Date()) } }
        }
    }

    public func savePrefs() {
        defaults.set(try? JSONEncoder().encode(devicePrefs), forKey: "devicePrefs")
        defaults.set(notifyOn.rawValue, forKey: "notifyOn"); defaults.set(pollHere, forKey: "pollHere"); defaults.set(extraRepos, forKey: "extraRepos")
        let p = devicePrefs, poll = pollHere, shared = sharedSnapshot()
        queue.async {
            self.sensors.userAllowsPolling = poll
            self.runtime?.prefs = p; self.runtime?.sharedPrefsChanged(shared)
            self.runtime?.conditionsChanged(); self.runtime?.manifestChanged()
            self.standaloneNextAt = .distantPast
        }
    }

    // MARK: demo (screenshots and previews without a relay or GitHub)

    private var demoBoard: BoardState?
    public func loadDemo(now: Date = Date()) {
        demo = true
        var b = Demo.board(now: now)
        b.trainStatus = Demo.trainStatus(now: now)
        demoBoard = b
        demoRefresh()
        DispatchQueue.main.async { self.hasToken = true; self.githubLogin = "alice" }
    }

    private func demoRefresh() {
        guard let b = demoBoard else { return }
        DispatchQueue.main.async { self.board = b; self.boardAt = Date(); self.onBoard(b, Date()) }
    }

    public static func text(_ error: Error) -> String { L(RelayErrorMessage.key(for: error)) }
}

extension PhoneModel: PhoneRuntimeDelegate {
    public func phoneRuntime(_ r: PhoneRuntime, didUpdate board: BoardState, at: Date) { DispatchQueue.main.async { self.board = board; self.boardAt = at; self.offline = false; self.onBoard(board, at) } }
    public func phoneRuntime(_ r: PhoneRuntime, deliver event: NoticeEvent, eventId: String) { DispatchQueue.main.async { self.onNotice(event, eventId) } }
    public func phoneRuntime(_ r: PhoneRuntime, awaySummary pass: Int, fail: Int) { DispatchQueue.main.async { self.onAwaySummary(pass, fail) } }
}

/// The relay's push channel (relay DESIGN 7.1): hints only, everything it announces is fetched and verified over HTTP.
final class PhoneSocket {
    private let client: RelayHTTPClient
    private let onMessage: ([String: Any]) -> Void
    private var task: URLSessionWebSocketTask?
    private var stopped = false
    private var backoff: TimeInterval = 1
    private var pingTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "waitboard.phone.socket")

    init(client: RelayHTTPClient, onMessage: @escaping ([String: Any]) -> Void) { self.client = client; self.onMessage = onMessage }
    func start() { queue.async { self.connect() } }
    func stop() { queue.sync { stopped = true; pingTimer?.cancel(); task?.cancel(with: .goingAway, reason: nil) } }

    private func connect() {
        guard !stopped, let req = try? client.webSocketRequest() else { return }
        let t = URLSession.shared.webSocketTask(with: req)
        task = t; t.resume(); receive(t)
        pingTimer?.cancel()
        let p = DispatchSource.makeTimerSource(queue: queue)
        p.schedule(deadline: .now() + 30, repeating: 30)
        p.setEventHandler { t.send(.string("{\"t\":\"ping\"}")) { _ in } }
        p.resume(); pingTimer = p
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self, !self.stopped else { return }
            switch result {
            case .success(let m):
                self.backoff = 1
                var data: Data?
                switch m { case .string(let s): data = Data(s.utf8); case .data(let d): data = d; @unknown default: break }
                if let data, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], (o["t"] as? String) != "pong" { self.onMessage(o) }
                self.receive(t)
            case .failure:
                self.queue.asyncAfter(deadline: .now() + self.backoff) { self.backoff = min(self.backoff * 2, 60); self.connect() }
            }
        }
    }
}
