// Who gets which notification in relay mode (relay DESIGN 7.2 and 7.4). The holder finds every candidate with `NotifyEngine.events`;
// the planner applies each device's own preferences, time zone and mute, and picks the targets.
import Foundation

/// The notification preferences that stay on one device (relay DESIGN 8.5).
public struct DevicePrefs: Codable, Equatable {
    public var notifyCIFailed = true
    public var notifyCIDone = true
    public var notifyRunnerQueue = true
    public var notifyTrainStall = true
    public var ciScope: CIScope = .all
    public var quietStartMinute: Int?
    public var quietEndMinute: Int?
    public var mutedUntil: Date?
    public var timeZone: String = TimeZone.current.identifier
    /// `false`: this device runs without anything that can show a notice (an agent with no app attached), so the planner leaves it out and the notice goes to the
    /// next device. Absent means "can show" (older builds never wrote it).
    public var canDisplay: Bool?
    public init() {}

    public init(_ p: Prefs, timeZone: TimeZone = .current) {
        notifyCIFailed = p.notifyCIFailed; notifyCIDone = p.notifyCIDone; notifyRunnerQueue = p.notifyRunnerQueue; notifyTrainStall = p.notifyTrainStall
        ciScope = p.ciScope; quietStartMinute = p.quietStartMinute; quietEndMinute = p.quietEndMinute; mutedUntil = p.mutedUntil; self.timeZone = timeZone.identifier
    }

    var asPrefs: Prefs {
        var p = Prefs()
        p.notifyCIFailed = notifyCIFailed; p.notifyCIDone = notifyCIDone; p.notifyRunnerQueue = notifyRunnerQueue; p.notifyTrainStall = notifyTrainStall
        p.ciScope = ciScope; p.quietStartMinute = quietStartMinute; p.quietEndMinute = quietEndMinute; p.mutedUntil = mutedUntil
        return p
    }
}

public enum NotifyOn: String, Codable { case activeDevice, allDevices }

public struct PlannerDevice: Equatable {
    public var id: String
    /// Agents are never targets.
    public var isHuman: Bool
    public var prefs: DevicePrefs
    /// Mac input within 120 s, or the iPhone in the foreground
    public var userActive: Bool
    /// An iPhone: the only kind of device that can show a Live Activity (relay DESIGN 7.5).
    public var isPhone: Bool
    public init(id: String, isHuman: Bool, prefs: DevicePrefs, userActive: Bool, isPhone: Bool = false) {
        self.id = id; self.isHuman = isHuman; self.prefs = prefs; self.userActive = userActive; self.isPhone = isPhone
    }
}

public struct PlannedEvent: Codable, Equatable {
    public var event: NoticeEvent
    public var targets: [String]
}

public struct PlannerState: Codable, Equatable {
    /// Per device: what was held back while muted, and whether it was muted at the last look
    public var held: [String: Held]
    public struct Held: Codable, Equatable { public var pass = 0; public var fail = 0; public var wasMuted = false }
}

public final class DeliveryPlanner {
    public var state = PlannerState(held: [:])
    public init() {}

    public func plan(events: [NoticeEvent], devices: [PlannerDevice], notifyOn: NotifyOn, markedTargets: Set<String> = [], now: Date) -> [PlannedEvent] {
        var out: [PlannedEvent] = []
        let humans = devices.filter { $0.isHuman && $0.prefs.canDisplay != false }
        // Devices that cannot show a notice are only a last resort: with nobody else to take it, the notice still goes to their ring.
        let fallback = devices.filter { $0.isHuman && $0.prefs.canDisplay == false }
        var summaries: [PlannedEvent] = []

        for d in humans {
            var held = state.held[d.id] ?? .init()
            let muted = d.prefs.mutedUntil.map { $0 > now } ?? false
            if !muted, held.wasMuted, held.pass + held.fail > 0 {
                summaries.append(PlannedEvent(event: NoticeEvent(id: "summary-\(d.id)-\(Int(now.timeIntervalSince1970))", kind: .summary, rowKey: nil, passCount: held.pass, failCount: held.fail), targets: [d.id]))
                held.pass = 0; held.fail = 0
            }
            held.wasMuted = muted
            state.held[d.id] = held
        }
        state.held = state.held.filter { id, _ in humans.contains { $0.id == id } }

        for e in events {
            // devices whose own settings let this event through
            func eligible(_ list: [PlannerDevice], holdWhileMuted: Bool) -> [PlannerDevice] {
                var allowed: [PlannerDevice] = []
                for d in list where Self.allows(e, d.prefs, markedTargets: markedTargets) {
                    let tz = TimeZone(identifier: d.prefs.timeZone)
                    if d.prefs.mutedUntil.map({ $0 > now }) ?? false {
                        if holdWhileMuted {
                            state.held[d.id, default: .init()].pass += e.passCount
                            state.held[d.id, default: .init()].fail += e.failCount
                        }
                        continue
                    }
                    if d.prefs.asPrefs.inQuietHours(now, timeZone: tz) && !e.hasFailure { continue }
                    allowed.append(d)
                }
                return allowed
            }
            // Only when no device can show a notice at all; a displayable device that is muted or opted out keeps its decision.
            let allowed = humans.isEmpty ? eligible(fallback, holdWhileMuted: false) : eligible(humans, holdWhileMuted: true)
            let chosen: [PlannerDevice]
            switch notifyOn {
            case .allDevices: chosen = allowed
            case .activeDevice:
                let active = allowed.filter(\.userActive)
                chosen = active.isEmpty ? allowed : active
            }
            if !chosen.isEmpty { out.append(PlannedEvent(event: e, targets: chosen.map(\.id))) }
        }
        return summaries + out
    }

    /// Whether a device's switches and scope allow this event at all (mute and quiet hours come after).
    static func allows(_ e: NoticeEvent, _ p: DevicePrefs, markedTargets: Set<String>) -> Bool {
        let passOK = p.notifyCIDone && (p.ciScope == .all || e.entries.contains { !$0.failed && markedTargets.contains($0.key) })
        switch e.kind {
        case .ciFailed: return p.notifyCIFailed
        case .ciPassed: return passOK
        case .ciMixed: return (e.failCount > 0 && p.notifyCIFailed) || (e.passCount > 0 && passOK)
        case .runnerQueue: return p.notifyRunnerQueue
        case .trainStalled: return p.notifyTrainStall
        case .summary: return true
        }
    }
}
