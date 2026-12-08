// What the holder posts for a Live Activity and when (relay DESIGN 7.5): start, update and end, with updates throttled. The TypeScript twin is
// packages/engine/src/live.ts (`LivePlanner`); packages/engine/test/live/scenarios.json drives both. `LiveActivityPlanner` stays what the phone's own
// foreground activity uses; this one belongs to whoever holds the lease and drives the activities of the user's other iPhones through the relay.
import Foundation
import WaitBoardCore

public enum LiveStage: String, Codable, Equatable { case start, update, end }

public struct LiveStep: Equatable {
    public var stage: LiveStage
    public var liveId: String
    public var state: LiveActivityState
    /// Together with the collapse id they make the event id: unique per stage and second, shows nothing about the row.
    public var dedupeKey: String { "\(liveId):\(stage.rawValue):\(Int64(state.updatedAt.timeIntervalSince1970 * 1000))" }
}

/// What one phone is sent: the planned step, its stage turned into `start` for a phone that was never sent this activity's start.
public struct LiveDelivery: Equatable {
    public var target: String
    public var step: LiveStep
}

public final class LiveStagePlanner {
    /// Updates are at most this far apart (the first update comes this long after the start). Starts and ends are never held back.
    public static let updateEvery: TimeInterval = 60
    public private(set) var track: LiveTrack?
    /// False after a handoff that did not say whether an activity runs: the first row seen is then continued with an update, not started.
    public private(set) var isKnown = true

    /// GitHub Enterprise hosts (lower case) a row may link to besides github.com.
    private let hosts: Set<String>
    public init(hosts: Set<String> = SafeURL.configuredHosts()) { self.hosts = hosts }

    public func reset() { track = nil; isKnown = true }
    public func restore(_ t: LiveTrack?) { track = t; isKnown = true }
    /// Takes over from the previous holder; nil (a handoff of an older build, which has no `liveSummary`) means the previous holder's activity is not known.
    public func restore(handoff h: LiveHandoff?) { track = h?.track; isKnown = h != nil }
    /// What to put in the handoff this device uploads; nil when it does not know either, so the next holder does not take "nothing" for "none".
    public var handoff: LiveHandoff? { isKnown ? LiveHandoff(track: track) : nil }

    /// The next step for this board, or nil. Advances its own memory only for a step it returns.
    public func plan(board: BoardState, now: Date) -> LiveStep? {
        guard let cur = track else {
            let wasKnown = isKnown
            // not knowing is settled by the first look: a card found now is taken to be the previous holder's activity
            isKnown = true
            // a CI that is already over when it is first seen is not worth an activity (`advance` only takes in one that runs or waits)
            guard let first = LiveSummary.advance(prev: nil, board: board, now: now, hosts: hosts), !first.ended else { return nil }
            let liveId = "live-" + String(Int64((now.timeIntervalSince1970 * 1000).rounded()), radix: 36)
            track = LiveTrack(liveId: liveId, state: first.state, tracked: first.tracked, pushedAt: now, started: wasKnown ? [] : nil)
            // an update goes only to phones that registered an activity token, so a phone that has no activity of this card gets nothing from it
            return LiveStep(stage: wasKnown ? .start : .update, liveId: liveId, state: first.state)
        }
        // the widget accepts a state only if `updatedAt` is strictly greater than the one it shows, and the wire keeps whole seconds
        let stamp = max(now, Date(timeIntervalSince1970: cur.state.updatedAt.timeIntervalSince1970.rounded(.down) + 1))
        guard let next = LiveSummary.advance(prev: cur.state, tracked: cur.tracked, board: board, now: stamp, hosts: hosts) else { track = nil; return nil }
        if next.ended {
            track = nil
            return LiveStep(stage: .end, liveId: cur.liveId, state: next.state)
        }
        if LiveSummary.sameContent(next.state, cur.state) || now.timeIntervalSince(cur.pushedAt) < Self.updateEvery {
            // nothing to send, but what the board says about the CIs that are not on the card is kept (a result that came in while hidden has its time from now)
            track = LiveTrack(liveId: cur.liveId, state: cur.state, tracked: next.tracked, pushedAt: cur.pushedAt, started: cur.started)
            return nil
        }
        track = LiveTrack(liveId: cur.liveId, state: next.state, tracked: next.tracked, pushedAt: now, started: cur.started)
        return LiveStep(stage: .update, liveId: cur.liveId, state: next.state)
    }

    /// What each of `targets` is sent for `step` (nil: nothing planned this round). A phone that was never sent this activity's `start` (it joined, or published its
    /// key, while the activity ran) gets the current card as a `start` instead of an `update` (an update goes only to a phone that has an activity), also when
    /// nothing else is planned. An `end` goes to everyone. Advances the memory of who was sent a start, so a round that did not reach the relay is rolled back with
    /// `restore`. Twin of `LivePlanner.deliveries`.
    public func deliveries(step: LiveStep?, targets: [String]) -> [LiveDelivery] {
        if let step, step.stage == .end { return targets.map { LiveDelivery(target: $0, step: step) } }
        guard let cur = track else { return [] }
        let started = cur.started
        func has(_ t: String) -> Bool { started?.contains(t) ?? true }
        var out: [LiveDelivery] = []
        for t in targets {
            if var s = step {
                if s.stage == .update && !has(t) { s.stage = .start }
                out.append(LiveDelivery(target: t, step: s))
            } else if !has(t) {
                out.append(LiveDelivery(target: t, step: LiveStep(stage: .start, liveId: cur.liveId, state: cur.state)))
            }
        }
        if !out.isEmpty {
            var next = cur
            next.started = Array(Set((started ?? []) + out.map(\.target))).sorted()
            track = next
        }
        return out
    }

    /// The devices that get a live stage: iPhones of the user that have "notify when done" on and are not muted, never the holder itself (an iPhone that holds
    /// draws its own activity). Quiet hours do not apply: the activity makes no sound and the lock screen is where one looks for it.
    public static func targets(devices: [PlannerDevice], holderId: String, now: Date) -> [String] {
        devices.filter { $0.isHuman && $0.isPhone && $0.id != holderId && $0.prefs.notifyCIDone && !($0.prefs.mutedUntil.map { $0 > now } ?? false) }.map(\.id).sorted()
    }
}
