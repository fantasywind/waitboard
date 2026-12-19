// What the agent answers on the control socket, kept free of sockets, threads and the manager so it can be tested with plain closures.
import Foundation
import WaitBoardCore

/// The notices addressed to this Mac that the agent has produced and the app has not fetched yet (the app, not the agent, shows notifications).
/// Bounded: with no app around the oldest entries fall off.
public struct NoticeRing {
    public static let capacity = 50
    private(set) var items: [(seq: Int, notice: RemoteNotice)] = []
    public private(set) var lastSeq = 0
    public init() {}

    public mutating func append(_ notices: [Notice]) {
        for n in notices {
            lastSeq += 1
            items.append((lastSeq, RemoteNotice(n)))
        }
        if items.count > Self.capacity { items.removeFirst(items.count - Self.capacity) }
    }

    /// Everything after `seq`; nil asks for "from now on" (a first read must not replay what happened before the app was looking).
    public func since(_ seq: Int?) -> (notices: [RemoteNotice], last: Int) {
        guard let seq else { return ([], lastSeq) }
        return (items.filter { $0.seq > seq }.map(\.notice), lastSeq)
    }
}

/// Whether the app (the only thing that shows notices) is looking: it asks for notices every two seconds, so a fetch within `window` seconds means it is there.
public struct NoticeConsumerTracker {
    public static let window: TimeInterval = 15
    private var lastFetch: Date?
    public init() {}
    public mutating func fetched(at now: Date = Date()) { lastFetch = now }
    public func isPresent(now: Date = Date(), window: TimeInterval = NoticeConsumerTracker.window) -> Bool {
        lastFetch.map { now.timeIntervalSince($0) <= window } ?? false
    }
}

public final class RelayControlService {
    public struct Hooks {
        public var state: () -> AgentRelayState
        public var model: () -> RelayModelSnapshot?
        public var perform: (String, [String: String]) -> Bool
        public var setViewing: (Bool) -> Void
        public var adopt: () -> Void
        public var notices: (Int?) -> (notices: [RemoteNotice], last: Int)
        public var prefsRevision: () -> Int
        /// Why the agent is `waiting`, as a localization key; nil when it has nothing to say.
        public var reason: () -> String?
        public init(state: @escaping () -> AgentRelayState, model: @escaping () -> RelayModelSnapshot?, perform: @escaping (String, [String: String]) -> Bool,
                    setViewing: @escaping (Bool) -> Void, adopt: @escaping () -> Void, notices: @escaping (Int?) -> (notices: [RemoteNotice], last: Int),
                    prefsRevision: @escaping () -> Int, reason: @escaping () -> String? = { nil }) {
            self.state = state; self.model = model; self.perform = perform; self.setViewing = setViewing; self.adopt = adopt; self.notices = notices; self.prefsRevision = prefsRevision
            self.reason = reason
        }
    }

    private let hooks: Hooks
    private let version: String
    private let pid: Int32
    private let epoch: String
    public init(_ hooks: Hooks, version: String = waitBoardVersion, pid: Int32 = ProcessInfo.processInfo.processIdentifier, epoch: String = UUID().uuidString) {
        self.hooks = hooks; self.version = version; self.pid = pid; self.epoch = epoch
    }

    public func handle(_ r: RelayControlRequest) -> RelayControlReply {
        switch r.op {
        case "hello":
            let state = hooks.state()
            return RelayControlReply(ok: true, state: state, version: version, pid: pid, reason: state == .waiting ? hooks.reason() : nil)
        case "adopt":
            hooks.adopt()
            let state = hooks.state()
            return RelayControlReply(ok: true, state: state, version: version, pid: pid, reason: state == .waiting ? hooks.reason() : nil)
        case "viewing":
            hooks.setViewing(r.flag ?? false)
            return RelayControlReply(ok: true, state: hooks.state())
        case "model":
            let state = hooks.state()
            guard state == .owner, let snapshot = hooks.model() else { return RelayControlReply(ok: false, error: "the agent does not run the relay", state: state) }
            hooks.setViewing(r.flag ?? false)
            let n = hooks.notices(r.after)
            return RelayControlReply(ok: true, state: state, model: snapshot, notices: n.notices, noticeSeq: n.last, prefsRevision: hooks.prefsRevision(), epoch: epoch)
        case "act":
            let state = hooks.state()
            guard state == .owner else { return RelayControlReply(ok: false, error: "the agent does not run the relay", state: state) }
            guard let name = r.name, hooks.perform(name, r.args ?? [:]) else { return RelayControlReply(ok: false, error: "unknown action", state: state) }
            return RelayControlReply(ok: true, state: state)
        default:
            return RelayControlReply(ok: false, error: "unknown operation")
        }
    }
}

/// What the agent does at start-up and every two seconds about the relay (docs/design/relay-in-agent.md 3.1). Pure, so the table can be tested.
public enum AgentRelayIntent: Equatable {
    /// The identity file holds an enrollment: take `relay-owner.lock` and run the relay (the state is `waiting` while somebody else has the lock).
    case runRelay
    /// An app enrolled a relay and the identity is still in its Keychain: poll nothing, wait for the app to move it.
    case idleUnmigrated
    case standalone

    public static func decide(identityEnrolled: Bool, enrolledElsewhere: Bool, noRelay: Bool) -> AgentRelayIntent {
        if noRelay { return .standalone }
        if identityEnrolled { return .runRelay }
        return enrolledElsewhere ? .idleUnmigrated : .standalone
    }

    /// The same table with what the agent's own identity store can say. `unknown` (a Keychain that cannot be asked, no file to look at) is not "nothing enrolled": when
    /// `relay.json` says a relay runs on this Mac the agent tries to run it (and reports why it cannot, then asks again), otherwise polling alone is the safe answer.
    public static func decide(identity: AgentIdentityStore.Presence, relayJSONSaysRelay: Bool, enrolledElsewhere: Bool, noRelay: Bool) -> AgentRelayIntent {
        switch identity {
        case .enrolled: return decide(identityEnrolled: true, enrolledElsewhere: enrolledElsewhere, noRelay: noRelay)
        case .none: return decide(identityEnrolled: false, enrolledElsewhere: enrolledElsewhere, noRelay: noRelay)
        case .unknown: return decide(identityEnrolled: relayJSONSaysRelay, enrolledElsewhere: enrolledElsewhere, noRelay: noRelay)
        }
    }

    /// `relay.json` is written by whoever runs a relay and removed when the Mac leaves it: `mode == relay` there while the identity file holds nothing means
    /// "enrolled somewhere the agent cannot read". Written by the app at least once a second while it runs the relay.
    public static func relayJSONSaysRelay(supportDir: String = MacHost.supportDir) -> Bool {
        guard let d = FileManager.default.contents(atPath: RelayPaths.relayJSON(supportDir: supportDir)),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return false }
        return (o["mode"] as? String) == "relay"
    }

    /// How long `relay.json` still counts as "somebody runs a relay": an app writes it at least once a second, so a file older than this is a leftover (a crash, a quit
    /// app) and must not keep the agent idle for ever.
    public static let enrolledElsewhereFreshness: TimeInterval = 300

    /// `relay.json` says relay **and** was written recently: an app that still holds the identity in the Keychain is running the relay right now.
    public static func enrolledElsewhere(supportDir: String = MacHost.supportDir, now: Date = Date()) -> Bool {
        relayJSONSaysRelay(supportDir: supportDir) && relayJSONIsFresh(within: enrolledElsewhereFreshness, supportDir: supportDir, now: now)
    }

    /// True when the relay status file was written within `seconds`: somebody is running a relay right now.
    public static func relayJSONIsFresh(within seconds: TimeInterval = 60, supportDir: String = MacHost.supportDir, now: Date = Date()) -> Bool {
        guard let at = (try? FileManager.default.attributesOfItem(atPath: RelayPaths.relayJSON(supportDir: supportDir)))?[.modificationDate] as? Date else { return false }
        return now.timeIntervalSince(at) < seconds
    }
}
