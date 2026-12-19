// The app's view of a relay that the agent runs (docs/design/relay-in-agent.md 3.2): the Devices page keeps its `RelayModel`, this class feeds it from
// the control socket and turns every action into a request. It holds no identity and never talks to the relay itself.
#if canImport(Darwin)
import Foundation
import WaitBoardCore

public protocol RemoteRelayControl: AnyObject {
    /// `noticesAfter`: the sequence number to read the agent's notice ring from. nil means "from now on" (the agent has been the owner for a while and what happened before
    /// the app looked is not replayed); a hand over passes the agent's starting point (0) so nothing the new owner produced before the first read is lost.
    func start(noticesAfter: Int?)
    func stop()
    func setViewing(_ on: Bool)
}

public final class RelayRemote: RemoteRelayControl {
    private let client: RelayControlClient
    private let model: RelayModel
    private let queue = DispatchQueue(label: "waitboard.relay-remote")
    private var timer: DispatchSourceTimer?
    private var noticeSeq: Int?
    private var prefsRevision: Int?
    private var epoch: String?
    /// While the app mirrors the agent it is the only reader of the notice ring: App Nap must not stretch the two-second read, or the agent would see no consumer and call this Mac blind.
    private var activity: NSObjectProtocol?
    var holdsActivity: Bool { queue.sync { activity != nil } }
    private var viewing = false
    public var interval: TimeInterval = 2
    /// Notices of the agent's ring that are new (any queue).
    public var onNotices: ([Notice]) -> Void = { _ in }
    /// The agent saved the preferences itself (shared preferences from another device): reload them (main queue).
    public var onPrefsChanged: () -> Void = {}

    public init(client: RelayControlClient = RelayControlClient(), model: RelayModel) { self.client = client; self.model = model }

    public func start(noticesAfter: Int? = nil) {
        queue.sync {
            noticeSeq = noticesAfter; prefsRevision = nil; epoch = nil
            timer?.cancel()
            if activity == nil { activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Reading notices from the WaitBoard agent") }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: interval)
            t.setEventHandler { [weak self] in self?.poll() }
            t.resume()
            timer = t
        }
        installActions()
        DispatchQueue.main.async { self.model.managedByAgent = true }
    }

    public func stop() {
        queue.sync {
            timer?.cancel(); timer = nil
            if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        }
        DispatchQueue.main.async { self.model.managedByAgent = false }
    }

    public func setViewing(_ on: Bool) {
        queue.async { self.viewing = on; if on { self.poll() } }
    }

    /// One read (the queue). A failed read changes nothing on the page: whether the agent is gone is the coordinator's question, it asks `hello` itself.
    func poll() {
        guard let reply = try? client.send(RelayControlRequest(op: "model", after: noticeSeq, flag: viewing)), reply.ok, let snapshot = reply.model else { return }
        let prefsMoved = prefsRevision != nil && reply.prefsRevision != prefsRevision
        // The agent restarted inside the coordinator's grace period: its ring starts again at 0. A new epoch says so for certain (the new ring may already be past the old
        // cursor); an agent that sends none is still caught when its sequence number goes backwards.
        let restarted: Bool
        if noticeSeq == nil { restarted = false }      // no cursor yet: the read means "from now on" whatever ring answers
        else {
            let newEpoch = reply.epoch.flatMap { e in epoch.map { $0 != e } } ?? false
            let wentBack = reply.noticeSeq.flatMap { last in noticeSeq.map { last < $0 } } ?? false
            restarted = newEpoch || wentBack
        }
        if let e = reply.epoch { epoch = e }
        prefsRevision = reply.prefsRevision
        DispatchQueue.main.async {
            snapshot.apply(to: self.model)
            if prefsMoved { self.onPrefsChanged() }
        }
        if restarted {
            // what this reply carried was cut from the old cursor: read the new ring from its first entry instead
            noticeSeq = 0
            poll()
            return
        }
        noticeSeq = reply.noticeSeq ?? noticeSeq
        let fresh = (reply.notices ?? []).compactMap(\.notice)
        if !fresh.isEmpty { onNotices(fresh) }
    }

    /// Runs `name` on the agent. The page shows the agent's error text for a refusal and its own sentence when the agent cannot be reached.
    func act(_ name: String, _ args: [String: String] = [:]) {
        queue.async {
            do {
                let reply = try self.client.send(RelayControlRequest(op: "act", name: name, args: args))
                if !reply.ok { DispatchQueue.main.async { self.model.error = reply.error ?? L("The background service refused this.") } }
            } catch {
                DispatchQueue.main.async { self.model.error = L("The background service did not answer.") }
            }
            self.poll()
        }
    }

    private func installActions() {
        let m = model
        DispatchQueue.main.async {
            m.setUp = { [weak self] url, secret, name in self?.act("setUp", ["url": url, "secret": secret, "name": name]) }
            m.join = { [weak self] link, name in self?.act("join", ["link": link, "name": name]) }
            m.setSyncing = { [weak self] on in self?.act("setSyncing", ["on": on ? "1" : "0"]) }
            m.setPollHere = { [weak self] on in self?.act("setPollHere", ["on": on ? "1" : "0"]) }
            m.setNotifyOn = { [weak self] v in self?.act("setNotifyOn", ["value": v.rawValue]) }
            m.revoke = { [weak self] id in self?.act("revoke", ["id": id]) }
            m.confirmRevocation = { [weak self] id in self?.act("confirmRevocation", ["id": id]) }
            m.leave = { [weak self] in self?.act("leave") }
            m.startPairing = { [weak self] in self?.act("startPairing") }
            m.cancelPairing = { [weak self] in self?.act("cancelPairing") }
            m.approvePairing = { [weak self] fingerprint in self?.act("approvePairing", ["fingerprint": fingerprint]) }
            m.rejectPairing = { [weak self] in self?.act("rejectPairing") }
            m.enableCloudAgent = { [weak self] token in self?.act("enableCloudAgent", ["token": token]) }
            m.disableCloudAgent = { [weak self] in self?.act("disableCloudAgent") }
        }
    }
}
#endif
