// Menu bar item: a fixed 3 x 4 grid of dots, one shape only. Running = solid, queued = same dot at 40%, empty slot = 15%.
// The width never changes. Offline draws everything at 35%. An unseen CI failure turns the first dot red, which needs a
// non-template image drawn with the bar's own ink colour.
import AppKit
import SwiftUI
import WaitBoardCore

enum StatusItemLabel {
    static let height: CGFloat = 18
    static let dot: CGFloat = 4
    static let gap: CGFloat = 2
    static let padding: CGFloat = 2
    static let queuedAlpha: CGFloat = 0.4
    static let emptyAlpha: CGFloat = 0.15
    static let offlineAlpha: CGFloat = 0.35

    /// Text for the tooltip and the accessibility label: the only place the item has words.
    static func description(_ s: MenuStatus) -> String {
        var parts: [String] = []
        if s.running > 0 { parts.append("\(Copy.running) \(s.running)") }
        if s.queued > 0 { parts.append("\(Copy.queued) \(s.queued)") }
        if s.unseenFailure { parts.append(L("Unseen CI failure")) }
        if s.offline { parts.append(L("GitHub unreachable")) }
        return parts.isEmpty ? Copy.calmDetail : parts.localizedList()
    }

    /// Constant: the grid is always full, so the item never changes width.
    static let size = NSSize(
        width: padding * 2 + CGFloat(MenuStatus.columns) * dot + CGFloat(MenuStatus.columns - 1) * gap,
        height: height
    )

    private static func alpha(_ c: MenuCell) -> CGFloat {
        switch c {
        case .running, .failure: return 1
        case .queued: return queuedAlpha
        case .empty: return emptyAlpha
        }
    }

    /// Draws the dots with `ink` for CI dots and `alert` for the failure dot.
    private static func draw(_ s: MenuStatus, ink: NSColor, alert: NSColor) {
        let gridHeight = CGFloat(MenuStatus.rows) * dot + CGFloat(MenuStatus.rows - 1) * gap
        let top = (height - gridHeight) / 2
        let tone = s.offline ? offlineAlpha : 1
        for (i, c) in s.cells.enumerated() {
            let col = CGFloat(i % MenuStatus.columns), row = CGFloat(i / MenuStatus.columns)
            let base = c == .failure ? alert : ink
            base.withAlphaComponent(base.alphaComponent * alpha(c) * tone).setFill()
            NSBezierPath(ovalIn: NSRect(x: padding + col * (dot + gap), y: top + row * (dot + gap), width: dot, height: dot)).fill()
        }
    }

    /// A template image (black, the menu bar tints it) for everything but the failure dot.
    static func templateImage(_ s: MenuStatus) -> NSImage {
        let img = NSImage(size: size, flipped: true) { _ in draw(s, ink: .black, alert: .black); return true }
        img.isTemplate = true
        return img
    }

    /// A coloured image: `ink` already resolved for the bar's appearance, the dot in `systemRed`.
    static func coloredImage(_ s: MenuStatus, ink: NSColor) -> NSImage {
        let img = NSImage(size: size, flipped: true) { _ in draw(s, ink: ink, alert: .systemRed); return true }
        img.isTemplate = false
        return img
    }

    static func apply(_ s: MenuStatus, to button: NSStatusBarButton) {
        if s.unseenFailure {
            var ink = NSColor.labelColor
            button.effectiveAppearance.performAsCurrentDrawingAppearance { ink = NSColor(cgColor: NSColor.labelColor.cgColor) ?? .labelColor }
            button.image = coloredImage(s, ink: ink)
        } else {
            button.image = templateImage(s)
        }
        button.imagePosition = .imageOnly
        button.attributedTitle = NSAttributedString(string: "")
        button.toolTip = description(s)
        button.setAccessibilityLabel(description(s))
    }
}

/// A stand-in for the menu bar item in snapshots: drawn at the menu bar's real height (24pt), shown at 2x.
struct StatusItemPreview: View {
    static let barHeight: CGFloat = 24
    static let scale: CGFloat = 2
    let status: MenuStatus
    let dark: Bool
    var body: some View {
        let ink: NSColor = dark ? .white : .black
        let img = StatusItemLabel.coloredImage(status, ink: ink)
        let s = StatusItemLabel.size
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 5 * Self.scale).fill(dark ? Color(white: 0.16) : Color(white: 0.93))
            Image(nsImage: img).resizable().frame(width: s.width * Self.scale, height: s.height * Self.scale).padding(.horizontal, 8 * Self.scale)
        }
        .frame(width: (s.width + 16) * Self.scale, height: Self.barHeight * Self.scale)
    }
}
