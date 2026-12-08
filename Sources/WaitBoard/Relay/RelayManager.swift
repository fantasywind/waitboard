// The Mac side of relay mode (relay DESIGN 12.1): enrollment, the runtime loop, the WebSocket, `state.json` and `relay.json`.
// Everything that touches the engine runs on the controller's `work` queue.
import AppKit
import Foundation
import SwiftUI
import WaitBoardCore
import WaitBoardHost
import WaitBoardRelay

/// One row of the device list.
struct RelayDeviceRow: Identifiable, Equatable {
    var id: String
    var name: String
    var kind: String
    var state: String
    var isSelf: Bool
    var canRevoke: Bool
    /// Names of the devices that lose access as well when this one is revoked (they are trusted only through it).
    var dependents: [String] = []
}

struct PendingClaim: Equatable { var name: String; var kind: String; var fingerprint: String }

/// What the Devices page shows of the relay's cloud agent (DESIGN 8.3).
struct CloudAgentRow: Equatable {
    /// The relay runs a cloud agent at all (`features.cloudAgent` of `/v1/info`).
    var offered: Bool
    var enabled: Bool
    var state: CloudAgentState
    var failed: Bool { state == .failed }
    var stateText: String {
        switch state {
        case .off: return L("Idle, starts when no device is polling")
        case .starting: return L("Starting")
        case .running: return L("Running")
        case .linger: return L("Finishing up")
        case .stopping: return L("Stopping")
        case .failed: return L("Cloud agent failed to start")
        case .unknown: return L("Unknown")
        }
    }
}

final class RelayModel: ObservableObject {
    @Published var configured = false
    @Published var syncing = true
    @Published var statusLine = ""
    @Published var devices: [RelayDeviceRow] = []
    /// Devices the relay reports as revoked without anything that proves it (DESIGN 2.7): untrusted for now, the owner decides.
    @Published var unconfirmed: [RelayDeviceRow] = []
    @Published var vaultLine = ""
    /// This Mac missed a vault key update (L-4): the relay is ahead and has no wrap for it.
    @Published var missedRotation = false
    @Published var pollHere = true
    @Published var notifyOn: NotifyOn = .activeDevice
    @Published var error: String?
    @Published var busy = false
    @Published var pairingLink: String?
    @Published var pairingFingerprint = ""
    @Published var pairingExpires: Date?
    @Published var pendingClaim: PendingClaim?
    @Published var isOwner = true
    /// Nil until the relay has answered.
    @Published var cloud: CloudAgentRow?

    var setUp: (String, String, String) -> Void = { _, _, _ in }
    var join: (String, String) -> Void = { _, _ in }
    var setSyncing: (Bool) -> Void = { _ in }
    var setPollHere: (Bool) -> Void = { _ in }
    var setNotifyOn: (NotifyOn) -> Void = { _ in }
    var revoke: (String) -> Void = { _ in }
    var confirmRevocation: (String) -> Void = { _ in }
    var leave: () -> Void = {}
    var startPairing: () -> Void = {}
    var cancelPairing: () -> Void = {}
    var approvePairing: () -> Void = {}
    var rejectPairing: () -> Void = {}
    /// The GitHub token the user typed, after they accepted the trust statement. Never stored.
    var enableCloudAgent: (String) -> Void = { _ in }
    var disableCloudAgent: () -> Void = {}
}

final class RelayManager: NSObject, RelayRuntimeDelegate {
    var model = RelayModel()
    weak var controller: Controller?
    let sensors = MacSensors()
    private(set) var runtime: RelayRuntime?
    private var session: RelaySession?
    private var store: KeyStore?
    private var config: RelayConfig?
    private var timer: DispatchSourceTimer?
    private var socket: RelaySocket?
    private var host: PairingHost?
    private var forwarded = Set<String>()
    private var lastPolledAt: Date?
    private var viewApplied = false
    private let defaults = Defaults.store

    /// True while the runtime owns polling (the controller's own poll loop stays out of the way).
    var active: Bool { runtime != nil && model.syncing }
    var degraded: Bool { runtime?.status.degraded ?? false }

    private var work: DispatchQueue { controller?.work ?? .main }

    /// What the user sees for a failed relay call: our own sentence for the error's code, never text the relay sent (DESIGN 12.1).
    static func text(_ error: Error) -> String { L(RelayErrorMessage.key(for: error)) }

    // MARK: setup

    private func makeStore() -> KeyStore {
        if ProcessInfo.processInfo.environment["WB_KEYSTORE"] == "file" { return FileKeyStore(path: Paths.dataDir + "/relay-identity.json") }
        return KeychainKeyStore(service: Defaults.keychainPrefix() + "WaitBoard Relay")
    }

    func attach(_ c: Controller) {
        controller = c
        model = c.settingsModel.relay
        model.pollHere = defaults.object(forKey: "relay.pollHere") as? Bool ?? true
        model.syncing = defaults.object(forKey: "relay.syncing") as? Bool ?? true
        model.notifyOn = NotifyOn(rawValue: defaults.string(forKey: "relay.notifyOn") ?? "") ?? .activeDevice
        sensors.userAllowsPolling = model.pollHere
        sensors.onChange = { [weak self] in self?.work.async { self?.runtime?.conditionsChanged() } }
        sensors.start()
        model.setUp = { [weak self] url, secret, name in self?.setUp(url: url, secret: secret, name: name) }
        model.join = { [weak self] link, name in self?.join(link: link, name: name) }
        model.setSyncing = { [weak self] on in self?.setSyncing(on) }
        model.setPollHere = { [weak self] on in
            guard let self else { return }
            self.defaults.set(on, forKey: "relay.pollHere"); self.sensors.userAllowsPolling = on
            self.work.async { self.runtime?.conditionsChanged() }
        }
        model.setNotifyOn = { [weak self] v in self?.defaults.set(v.rawValue, forKey: "relay.notifyOn"); self?.work.async { self?.runtime?.setNotifyOn(v) } }
        model.revoke = { [weak self] id in self?.revoke(id) }
        model.confirmRevocation = { [weak self] id in self?.confirmRevocation(id) }
        model.leave = { [weak self] in self?.leave() }
        model.startPairing = { [weak self] in self?.startPairing() }
        model.cancelPairing = { [weak self] in self?.endPairing(reject: false) }
        model.approvePairing = { [weak self] in self?.approvePending() }
        model.rejectPairing = { [weak self] in self?.endPairing(reject: true) }
        model.enableCloudAgent = { [weak self] token in self?.enableCloudAgent(token) }
        model.disableCloudAgent = { [weak self] in self?.disableCloudAgent() }
        let store = makeStore()
        self.store = store
        restoreLeftoverBackup()
        do {
            if let device = try Enrollment.restore(store: store) { try open(device) }
        } catch { model.error = L("Could not open the relay enrollment: ") + Self.text(error) }
    }

    private func open(_ device: EnrolledDevice) throws {
        guard let store else { return }
        let session = try device.session(store: store)
        self.session = session; config = device.config
        model.configured = true
        model.isOwner = device.config.role == .owner
        refreshCloud()
        if model.syncing { startRuntime(session: session, config: device.config) } else { model.statusLine = L("Not syncing") }
    }

    private func startRuntime(session: RelaySession, config: RelayConfig) {
        guard let c = controller else { return }
        let rt = RelayRuntime(session: session, engine: c.engine, kind: config.kind, conditions: { [weak self] in self?.sensors.conditions() ?? DeviceConditions() },
                              sessionManifest: { [weak c] in
                                  guard let c else { return nil }
                                  let load = c.engine.loadedSessions()
                                  return SessionManifest.of(load, contexts: c.engine.contexts(for: load.sessions), now: Date())
                              },
                              localPrefs: { [weak c] in DevicePrefs(c?.engine.prefs ?? Prefs()) })
        rt.delegate = self
        rt.log = { FileHandle.standardError.write(Data(("[relay] " + $0 + "\n").utf8)) }
        rt.notifyOn = model.notifyOn
        backUpLocalPrefs(c.prefs)
        rt.onSharedPrefs = { [weak self] shared, fields in self?.receiveShared(shared, fields) }
        rt.localWaiters = { [weak c] in c?.requests.loadActive() ?? [] }
        runtime = rt
        work.async {
            rt.start()
            self.startTimer()
        }
        socket = RelaySocket(client: RelayHTTPClient(baseURL: config.relayURL, identity: session.identity), onMessage: { [weak self] m in self?.work.async { self?.runtime?.serverMessage(m) } })
        socket?.start()
        refreshModel()
    }

    private func startTimer() {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: work)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        guard let rt = runtime, let c = controller else { return }
        sensors.githubState = c.engine.githubFailure == .notLoggedIn ? .authFailed : .ok
        rt.tick()
        let polled = c.engine.polledAtDate
        if polled != lastPolledAt || viewApplied {
            lastPolledAt = polled; viewApplied = false
            c.writeState()
            c.publish()
        }
        writeRelayJSON()
        ticks += 1
        if ticks % 15 == 0 { refreshCloud() }
        DispatchQueue.main.async { self.refreshModel() }
    }

    private var ticks = 0

    // MARK: actions

    private func deviceMeta(_ name: String) -> DeviceMeta { DeviceMeta(name: name.isEmpty ? (Host.current().localizedName ?? "Mac") : name, model: "Mac") }

    private func setUp(url: String, secret: String, name: String) {
        guard let store else { return }
        model.busy = true; model.error = nil
        DispatchQueue.global().async {
            do {
                let device = try Enrollment.setUp(relayURL: url.trimmingCharacters(in: .whitespaces), setupSecret: secret, meta: self.deviceMeta(name), store: store)
                DispatchQueue.main.async { self.finishEnrollment(device) }
            } catch { DispatchQueue.main.async { self.model.busy = false; self.model.error = Self.text(error) } }
        }
    }

    private func join(link: String, name: String) {
        guard let store else { return }
        model.busy = true; model.error = nil
        DispatchQueue.global().async {
            do {
                let l = try PairingLink.parse(link.trimmingCharacters(in: .whitespacesAndNewlines))
                let device = try Enrollment.join(link: l, kind: .mac, meta: self.deviceMeta(name), store: store)
                DispatchQueue.main.async { self.finishEnrollment(device) }
            } catch { DispatchQueue.main.async { self.model.busy = false; self.model.error = Self.text(error) } }
        }
    }

    private func finishEnrollment(_ device: EnrolledDevice) {
        model.busy = false
        defaults.set(true, forKey: "relay.syncing"); model.syncing = true
        do { try open(device) } catch { model.error = Self.text(error) }
    }

    private func setSyncing(_ on: Bool) {
        defaults.set(on, forKey: "relay.syncing")
        model.syncing = on
        if on, let s = session, let c = config { startRuntime(session: s, config: c) } else { stopRuntime(); model.statusLine = L("Not syncing") }
    }

    private func stopRuntime() {
        socket?.stop(); socket = nil
        let rt = runtime
        runtime = nil
        work.async {
            self.timer?.cancel(); self.timer = nil
            rt?.shutdown(); rt?.stop()
            self.controller?.schedulePoll(after: 0)
        }
        restoreLocalPrefs()
    }

    // MARK: shared preferences (relay DESIGN 8.5)

    /// The shared preferences this Mac had before it joined the relay, kept while it is in relay mode and put back when it leaves. A relay that holds none takes these values
    /// as its first; one that holds some replaces them here.
    private struct PrefsBackup: Codable { var prefs: Prefs; var notifyOn: NotifyOn }
    private static let backupKey = "relay.prefsBackup"

    private func backUpLocalPrefs(_ prefs: Prefs) {
        guard defaults.data(forKey: Self.backupKey) == nil else { return }       // still in relay mode from an earlier run: that copy is the original
        if let d = try? JSONEncoder().encode(PrefsBackup(prefs: prefs, notifyOn: model.notifyOn)) { defaults.set(d, forKey: Self.backupKey) }
    }

    private func restoreLocalPrefs() {
        guard let d = defaults.data(forKey: Self.backupKey), let backup = try? JSONDecoder().decode(PrefsBackup.self, from: d) else { return }
        defaults.removeObject(forKey: Self.backupKey)
        let original = SharedPrefs(backup.prefs, notifyOn: backup.notifyOn)
        DispatchQueue.main.async {
            self.controller?.update { original.apply(to: &$0) }
            self.model.notifyOn = backup.notifyOn
            self.defaults.set(backup.notifyOn.rawValue, forKey: "relay.notifyOn")
        }
    }

    /// A relay session that was cut short (a crash, a force quit) with syncing off: the preferences go back to what they were.
    private func restoreLeftoverBackup() {
        if !model.syncing || (try? Enrollment.restore(store: store!)) == nil { restoreLocalPrefs() }
    }

    /// Another device changed a shared preference and it is already in the engine (the `work` queue): store it and redraw.
    private func receiveShared(_ shared: SharedPrefs, _ fields: Set<SharedPrefs.Field>) {
        DispatchQueue.main.async {
            self.controller?.update { shared.apply(to: &$0, fields: fields) }
            if fields.contains(.notifyOn) {
                self.model.notifyOn = shared.notifyOn
                self.defaults.set(shared.notifyOn.rawValue, forKey: "relay.notifyOn")
            }
        }
    }

    /// The user changed a preference on this Mac (any thread).
    func localPrefsChanged(_ p: Prefs) { work.async { self.runtime?.localPrefsChanged(p) } }

    func shutdown() { if let rt = runtime { work.sync { rt.shutdown() } } }

    private func revoke(_ id: String) {
        guard let s = session, let c = config else { return }
        model.busy = true
        DispatchQueue.global().async {
            do { try s.revoke(deviceId: id, client: RelayHTTPClient(baseURL: c.relayURL, identity: s.identity)) }
            catch { DispatchQueue.main.async { self.model.error = Self.text(error) } }
            DispatchQueue.main.async { self.model.busy = false; self.refreshModel() }
        }
    }

    /// The owner confirms a revocation the relay reported without proof: the ordinary owner revocation from here on (chain, rotation).
    private func confirmRevocation(_ id: String) {
        guard let rt = runtime else { return }
        model.busy = true
        work.async {
            let result = Result { try rt.confirmRevocation(id) }
            DispatchQueue.main.async {
                if case .failure(let error) = result { self.model.error = Self.text(error) }
                self.model.busy = false; self.refreshModel()
            }
        }
    }

    private func leave() {
        guard let s = session, let c = config, let store else { return }
        stopRuntime()
        DispatchQueue.global().async {
            _ = try? s.leaveRelay(client: RelayHTTPClient(baseURL: c.relayURL, identity: s.identity), store: store)
            DispatchQueue.main.async {
                self.session = nil; self.config = nil
                self.model.configured = false; self.model.devices = []; self.model.statusLine = ""; self.model.cloud = nil
                self.controller?.schedulePoll(after: 0)
            }
        }
    }

    // MARK: cloud agent (relay DESIGN 8.3)

    private var cloudRefreshing = false

    /// Ask the relay whether it runs a cloud agent and in what state (any thread; one call at a time, a failed call keeps what the page shows).
    func refreshCloud() {
        guard let s = session, let c = config, s.config.role == .owner else { return }
        DispatchQueue.main.async {
            guard !self.cloudRefreshing else { return }
            self.cloudRefreshing = true
            DispatchQueue.global().async {
                let client = RelayHTTPClient(baseURL: c.relayURL, identity: s.identity)
                let row: CloudAgentRow? = (try? client.info()).flatMap { info in
                    guard info.features?.cloudAgent == true else { return CloudAgentRow(offered: false, enabled: false, state: .off) }
                    return (try? client.cloudAgentStatus()).map { CloudAgentRow(offered: true, enabled: $0.enabled, state: $0.state) }
                }
                DispatchQueue.main.async { self.cloudRefreshing = false; if let row { self.model.cloud = row } }
            }
        }
    }

    /// The token only lives in this call: it goes into the request body (no redirect is followed) and is not kept anywhere.
    private func enableCloudAgent(_ token: String) {
        guard let s = session, let c = config else { return }
        model.busy = true; model.error = nil
        DispatchQueue.global().async {
            do { try s.enableCloudAgent(githubToken: token, acceptedTrustStatement: true, client: RelayHTTPClient(baseURL: c.relayURL, identity: s.identity, transport: NoRedirectTransport())) }
            catch { DispatchQueue.main.async { self.model.error = Self.text(error) } }
            DispatchQueue.main.async { self.model.busy = false; self.refreshCloud(); self.refreshModel() }
        }
    }

    private func disableCloudAgent() {
        guard let s = session, let c = config else { return }
        model.busy = true; model.error = nil
        DispatchQueue.global().async {
            do { try s.disableCloudAgent(client: RelayHTTPClient(baseURL: c.relayURL, identity: s.identity)) }
            catch { DispatchQueue.main.async { self.model.error = Self.text(error) } }
            DispatchQueue.main.async { self.model.busy = false; self.refreshCloud(); self.refreshModel() }
        }
    }

    // MARK: pairing (this Mac shows the QR)

    private var pairingTimer: Timer?

    private func startPairing() {
        guard let s = session, let c = config else { return }
        do {
            let h = try PairingHost(session: s, client: RelayHTTPClient(baseURL: c.relayURL, identity: s.identity))
            host = h
            model.pairingLink = h.link.url
            model.pairingFingerprint = s.identity.fingerprint
            model.pairingExpires = Date().addingTimeInterval(300)
            model.error = nil
            pairingTimer?.invalidate()
            pairingTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.pollPairing() }
        } catch { model.error = Self.text(error) }
    }

    private func pollPairing() {
        guard let h = host else { return }
        if let end = model.pairingExpires, Date() > end { endPairing(reject: false); return }
        guard model.pendingClaim == nil else { return }
        DispatchQueue.global().async {
            if let p = try? h.pending() {
                self.pendingClaimValue = p
                DispatchQueue.main.async { self.model.pendingClaim = PendingClaim(name: p.meta?.name ?? L("Unnamed device"), kind: p.kind.rawValue, fingerprint: p.fingerprint) }
            }
        }
    }

    private var pendingClaimValue: PairingHost.Pending?

    private func approvePending() {
        guard let h = host, let p = pendingClaimValue else { return }
        DispatchQueue.global().async {
            do { try h.approve(p) } catch { DispatchQueue.main.async { self.model.error = Self.text(error) } }
            DispatchQueue.main.async { self.endPairing(reject: false) }
        }
    }

    private func endPairing(reject: Bool) {
        if reject { host?.reject() }
        pairingTimer?.invalidate(); pairingTimer = nil
        host = nil; pendingClaimValue = nil
        model.pairingLink = nil; model.pendingClaim = nil; model.pairingExpires = nil
        work.async { self.runtime?.manifestChanged() }
    }

    // MARK: model

    private func dependents(of id: String, in devices: [(record: DeviceRecord, meta: DeviceMeta?)]) -> [String] {
        guard let s = session, model.isOwner, id != config?.deviceId else { return [] }
        let lost = s.devicesLosingTrust(ifRevoking: id, devices: devices.map(\.record)).subtracting([id])
        return devices.filter { lost.contains($0.record.deviceId) }.map { $0.meta?.name ?? String($0.record.deviceId.prefix(8)) + "…" }.sorted()
    }

    func refreshModel() {
        guard let rt = runtime, let c = config else { return }
        let st = rt.status
        let name: (String?) -> String = { id in id.flatMap { id in rt.devices.first { $0.record.deviceId == id } }.flatMap { $0.meta?.name } ?? L("another device") }
        var line: String
        if st.degraded { line = L("Relay unreachable · polling locally for your requests only") }
        else if st.holder == c.deviceId { line = L("Polling GitHub: this Mac") }
        else if st.holder != nil { line = LF("Polling GitHub: %@", name(st.holder)) }
        else { line = L("Nobody is polling GitHub yet") }
        model.statusLine = line
        model.missedRotation = rt.missedRotation
        let v = rt.vaultStatus
        model.vaultLine = LF("Epoch %1$d, issued by %2$@, code %3$@", Int(v.epoch), v.issuerName ?? v.issuerId.map { String($0.prefix(8)) + "…" } ?? L("unknown"), v.code)
        model.unconfirmed = model.isOwner ? rt.unconfirmedRevocations.map { d in
            RelayDeviceRow(id: d.record.deviceId, name: d.meta?.name ?? d.record.deviceId.prefix(8) + "…", kind: d.record.kind.rawValue, state: L("Not confirmed"),
                           isSelf: false, canRevoke: true, dependents: dependents(of: d.record.deviceId, in: rt.devices))
        } : []
        let nameOf: (DeviceRecord, DeviceMeta?) -> String = { r, meta in meta?.name ?? (r.kind == .agentCF ? L("Cloud agent") : r.deviceId.prefix(8) + "…") }
        model.devices = rt.devices.filter { $0.record.revoked != true }.map { d in
            let isHolder = d.record.deviceId == st.holder
            let state = d.record.deviceId == c.deviceId ? (isHolder ? L("Polling") : L("Standby")) : (isHolder ? L("Polling") : (d.record.eligible == false ? L("Not eligible") : L("Standby")))
            return RelayDeviceRow(id: d.record.deviceId, name: nameOf(d.record, d.meta), kind: d.record.kind.rawValue, state: state,
                                  isSelf: d.record.deviceId == c.deviceId, canRevoke: model.isOwner && d.record.deviceId != c.deviceId,
                                  dependents: dependents(of: d.record.deviceId, in: rt.devices))
        }
    }

    // MARK: state.json and relay.json

    /// The `source` and, for a follower, what it knows about forwarded waits (relay DESIGN 5.3).
    func decorate(_ state: inout WaitState) {
        guard active, let rt = runtime, let c = config else { return }
        let st = rt.status
        let holderName = rt.devices.first { $0.record.deviceId == st.holder }?.meta?.name
        state.source = WaitState.Source(mode: st.degraded || st.holder == nil ? "local" : "relay", holder: st.holder == c.deviceId ? Host.current().localizedName : holderName,
                                        holderKind: st.holderKind?.rawValue, degraded: st.degraded)
        if st.state != .holder {
            state.pid = ProcessInfo.processInfo.processIdentifier
            if let at = st.lastViewAt { state.updatedAt = at }
            for id in forwarded where !state.waits.contains(where: { $0.id == id }) { state.waits.append(WaitState.Ack(id: id, status: "tracking")) }
        }
    }

    private func writeRelayJSON() {
        guard let rt = runtime, let c = config else { return }
        let st = rt.status
        let o: [String: Any] = ["mode": "relay", "device": c.deviceId, "relay": c.relayURL, "state": st.state.rawValue, "holder": st.holder as Any, "leaseEpoch": st.leaseEpoch,
                                "lastViewAt": st.lastViewAt.map { ISO8601DateFormatter().string(from: $0) } as Any, "degraded": st.degraded]
        if let d = try? JSONSerialization.data(withJSONObject: o.compactMapValues { $0 is NSNull ? nil : $0 }, options: [.sortedKeys]) {
            try? WaitJSON.writeAtomically(d, to: WaitFiles.supportDir + "/relay.json")
        }
    }

    // MARK: waits (5.2)

    /// Engine queue. Forward new request files, cancel the ones that are gone, and return what the engine should track.
    func waiters(local: [WaitRequest]) -> [WaitRequest] {
        guard active, let rt = runtime else { return local }
        let ids = Set(local.map(\.id))
        for r in local where !forwarded.contains(r.id) { if rt.forward(r) { forwarded.insert(r.id) } }
        for id in forwarded.subtracting(ids) { rt.cancelWait(id: id); forwarded.remove(id) }
        return rt.mergedWaiters(local: local)
    }

    func poke() { work.async { self.runtime?.pokePoll() } }

    // MARK: headless (end-to-end runs)

    /// `--relay-setup <url> <secret>`, `--relay-join <link>`, `--relay-add-device <file>` (writes the pairing link there and approves the first claim), `--relay-enable-cloud <token file> --relay-accept-cloud-trust`, `--relay-disable-cloud-on <file>`. For scripted runs only.
    func runHeadless(_ args: [String]) {
        func value(_ flag: String, _ n: Int = 1) -> [String]? { args.firstIndex(of: flag).flatMap { $0 + n < args.count ? Array(args[($0 + 1)...($0 + n)]) : nil } }
        func say(_ s: String) { FileHandle.standardError.write(Data(("[relay-headless] " + s + "\n").utf8)) }
        if let v = value("--relay-setup", 2), !model.configured { say("setting up"); model.setUp(v[0], v[1], value("--relay-name")?.first ?? "E2E Mac") }
        if let v = value("--relay-join"), !model.configured { say("joining"); model.join(v[0], value("--relay-name")?.first ?? "E2E Mac") }
        // scripted runs only, with a fake token in a file: the app has no other way to enable the cloud agent without the dialog
        if let file = value("--relay-enable-cloud")?.first, args.contains("--relay-accept-cloud-trust") {
            let waiter = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t in
                guard self.model.configured, self.model.cloud?.offered == true else { return }
                t.invalidate()
                guard let token = try? String(contentsOfFile: file, encoding: .utf8) else { say("token file unreadable"); return }
                say("enabling the cloud agent"); self.model.enableCloudAgent(token)
            }
            _ = waiter
        }
        // `--relay-disable-cloud-on <file>`: turn the cloud agent off once that file exists
        if let file = value("--relay-disable-cloud-on")?.first {
            let waiter = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t in
                guard FileManager.default.fileExists(atPath: file), self.model.cloud?.enabled == true else { return }
                t.invalidate()
                say("turning the cloud agent off"); self.model.disableCloudAgent()
            }
            _ = waiter
        }
        guard let out = value("--relay-add-device")?.first else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            let waiter = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t in
                guard self.model.configured else { return }
                t.invalidate()
                self.model.startPairing()
                if let l = self.model.pairingLink { try? l.write(toFile: out, atomically: true, encoding: .utf8); say("pairing link written") }
                Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t2 in
                    if let c = self.model.pendingClaim { say("approving \(c.name) (\(c.kind))"); self.model.approvePairing(); t2.invalidate() }
                }
            }
            _ = waiter
        }
    }

    // MARK: RelayRuntimeDelegate

    func runtime(_ r: RelayRuntime, didApply view: EngineView, receivedAt: Date) { viewApplied = true }

    func runtime(_ r: RelayRuntime, deliver event: NoticeEvent) {
        let notice = NoticeRenderer.render(event)
        DispatchQueue.main.async { self.controller?.notifier.deliver([notice]) }
    }

    func runtime(_ r: RelayRuntime, awaySummary pass: Int, fail: Int) {
        var parts: [String] = []
        if pass > 0 { parts.append(LF("%d passed", pass)) }
        if fail > 0 { parts.append(LF("%d failed", fail)) }
        let n = Notice(id: "away-\(Int(Date().timeIntervalSince1970))", kind: .summary, title: L("While you were away"), body: LF("While you were away: %@", parts.localizedList()),
                       actionTitle: L("Open panel"), actionURL: nil, rowKey: nil, passCount: 0, failCount: 0)
        DispatchQueue.main.async { self.controller?.notifier.deliver([n]) }
    }
}

/// The relay's push channel (7.1). Only hints: everything it announces is fetched and verified over HTTP.
final class RelaySocket {
    private let client: RelayHTTPClient
    private let onMessage: ([String: Any]) -> Void
    private var task: URLSessionWebSocketTask?
    private var stopped = false
    private var backoff: TimeInterval = 1
    private var pingTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "waitboard.relaysocket")

    init(client: RelayHTTPClient, onMessage: @escaping ([String: Any]) -> Void) { self.client = client; self.onMessage = onMessage }

    func start() { queue.async { self.connect() } }
    func stop() { stopped = true; pingTimer?.cancel(); task?.cancel(with: .goingAway, reason: nil) }

    private func connect() {
        guard !stopped, let req = try? client.webSocketRequest() else { return }
        let t = URLSession.shared.webSocketTask(with: req)
        task = t
        t.resume()
        receive(t)
        pingTimer?.cancel()
        let p = DispatchSource.makeTimerSource(queue: queue)
        p.schedule(deadline: .now() + 30, repeating: 30)
        p.setEventHandler { t.send(.string("{\"t\":\"ping\"}")) { _ in } }
        p.resume()
        pingTimer = p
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
