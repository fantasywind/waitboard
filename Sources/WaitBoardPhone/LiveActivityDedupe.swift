// Layer 2 of the holder-change guard (relay DESIGN 7.5): two activities can exist when a push-to-start from the old and the new holder
// both arrive. The app keeps the newest and ends the rest.
import Foundation
import WaitBoardActivity
import WaitBoardCore

public enum LiveActivityDedupe {
    public struct Candidate<ID: Hashable> {
        public let id: ID
        public let state: LiveActivityState?
        public init(id: ID, state: LiveActivityState?) { self.id = id; self.state = state }
    }

    /// The ids to end: there is one summary card, so everything but the activity with the greatest `startedAt` (ties: the later `updatedAt`, then the later
    /// position). An activity whose state cannot be opened (a placeholder that draws nothing) is ended too once an openable card exists to keep; while no
    /// card can be opened at all (no enrollment, a key not in yet) nothing is ended, so a card that only cannot be read for now is not lost.
    public static func losers<ID: Hashable>(_ items: [Candidate<ID>]) -> [ID] {
        var best: (index: Int, state: LiveActivityState)?
        for (i, c) in items.enumerated() {
            guard let s = c.state else { continue }
            if let cur = best, !isNewer(s, i, than: cur.state, cur.index) { continue }
            best = (i, s)
        }
        guard let keep = best?.index else { return [] }
        return items.indices.filter { $0 != keep }.map { items[$0].id }
    }

    private static func isNewer(_ a: LiveActivityState, _ ai: Int, than b: LiveActivityState, _ bi: Int) -> Bool {
        if a.startedAt != b.startedAt { return a.startedAt > b.startedAt }
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        return ai > bi
    }
}
