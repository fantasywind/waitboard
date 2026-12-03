// Hover-to-open pop-up logic: which target's pop-up is open, given where the pointer is.
// Rows and the pop-up report pointer enter/leave; this decides when to open, switch and close.
// Time is injected so the rules are testable without waiting.
import Foundation

/// Runs `work` after `delay` seconds and returns a closure that cancels it.
public typealias HoverSchedule = (_ delay: TimeInterval, _ work: @escaping () -> Void) -> () -> Void

public final class HoverIntent<Target: Hashable> {
    public static var openDelay: TimeInterval { 0.3 }
    public static var closeDelay: TimeInterval { 0.3 }

    /// The target whose pop-up is open (nil: none). Changed through `onShow`.
    public private(set) var shown: Target?
    private var overRow: Target?
    private var overPopup = false
    private var cancelOpen: (() -> Void)?
    private var cancelClose: (() -> Void)?
    private let schedule: HoverSchedule
    private let onShow: (Target?) -> Void

    public init(schedule: @escaping HoverSchedule, onShow: @escaping (Target?) -> Void) {
        self.schedule = schedule
        self.onShow = onShow
    }

    /// The pointer entered (`inside` true) or left a row. Rest on a row for `openDelay` to open its pop-up; while a pop-up is
    /// open, moving to another row switches at once.
    public func row(_ target: Target, inside: Bool) {
        if inside {
            overRow = target
            cancelClose?(); cancelClose = nil
            cancelOpen?(); cancelOpen = nil
            guard shown != target else { return }
            if shown != nil { present(target); return }
            cancelOpen = schedule(Self.openDelay) { [weak self] in
                guard let self, self.overRow == target else { return }
                self.cancelOpen = nil
                self.present(target)
            }
        } else if overRow == target {
            overRow = nil
            cancelOpen?(); cancelOpen = nil
            closeSoon()
        }
    }

    /// The pointer entered or left the pop-up itself. Staying inside keeps it open, so its buttons can be reached.
    public func popup(inside: Bool) {
        overPopup = inside
        if inside { cancelClose?(); cancelClose = nil } else { closeSoon() }
    }

    /// Close at once (panel closed, target gone) and forget where the pointer was.
    public func reset() {
        cancelOpen?(); cancelOpen = nil
        cancelClose?(); cancelClose = nil
        overRow = nil
        overPopup = false
        present(nil)
    }

    /// A pop-up opened by something other than hovering (a notification); it closes the usual way once the pointer touches and leaves.
    public func adopt(_ target: Target?) { shown = target }

    private func present(_ target: Target?) {
        shown = target
        onShow(target)
    }

    private func closeSoon() {
        guard shown != nil, overRow == nil, !overPopup else { return }
        cancelClose?()
        cancelClose = schedule(Self.closeDelay) { [weak self] in
            guard let self else { return }
            self.cancelClose = nil
            if self.overRow == nil && !self.overPopup { self.present(nil) }
        }
    }
}
