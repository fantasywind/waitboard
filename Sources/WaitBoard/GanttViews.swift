// The runner Gantt chart (in the runner pop-up) and the one-line usage strip (on the panel row).
// Both are a single Canvas each: a chart has hundreds of segments, so one view per segment would be far too heavy.
import AppKit
import SwiftUI
import WaitBoardCore

/// Repo colours: low saturation, and different in lightness so neighbours stay apart. The last slot is the grey "other".
enum GanttPalette {
    static let slots: [Color] = [
        Color(red: 0.31, green: 0.56, blue: 0.55), Color(red: 0.79, green: 0.64, blue: 0.30), Color(red: 0.60, green: 0.48, blue: 0.65),
        Color(red: 0.56, green: 0.69, blue: 0.54), Color(red: 0.83, green: 0.60, blue: 0.49), Color(red: 0.49, green: 0.53, blue: 0.71),
        Color(red: 0.78, green: 0.78, blue: 0.80),
    ]
    static func color(_ slot: Int) -> Color { slots[min(max(slot, 0), slots.count - 1)] }
}

/// Where everything sits, in points: a 44pt label column, a 384pt plot, and per architecture a queue band above its lanes.
struct GanttLayout {
    static let labelWidth: CGFloat = 44
    static let plotWidth: CGFloat = 384
    static let width: CGFloat = labelWidth + plotWidth
    static let lane: CGFloat = 11
    static let bar: CGFloat = 8
    /// The queue area has a fixed ceiling: it shows that jobs wait, not how many, and never pushes the lanes around.
    static let queueHeight: CGFloat = 22
    static let head: CGFloat = queueHeight + 2
    static let spacing: CGFloat = 4
    static let tickHeight: CGFloat = 16

    let chart: GanttChart
    let tops: [CGFloat]
    let heights: [CGFloat]
    let plotHeight: CGFloat

    init(_ chart: GanttChart) {
        self.chart = chart
        var y: CGFloat = 0
        var tops: [CGFloat] = [], heights: [CGFloat] = []
        for g in chart.groups {
            let h = Self.head + CGFloat(g.lanes) * Self.lane + 6
            tops.append(y); heights.append(h)
            y += h + Self.spacing
        }
        self.tops = tops; self.heights = heights
        plotHeight = max(0, y - Self.spacing)
    }

    var totalHeight: CGFloat { plotHeight + Self.tickHeight }

    func x(_ d: Date) -> CGFloat {
        let span = chart.to.timeIntervalSince(chart.from)
        return Self.labelWidth + Self.plotWidth * CGFloat(max(0, min(1, d.timeIntervalSince(chart.from) / span)))
    }

    func rect(group gi: Int, seg: GanttSeg) -> CGRect {
        let x0 = x(seg.start), x1 = x(seg.end)
        return CGRect(x: x0, y: tops[gi] + Self.head + CGFloat(seg.lane) * Self.lane + 1, width: max(1.5, x1 - x0), height: Self.bar)
    }
}

struct GanttPick: Equatable { let group: Int; let seg: Int }

struct GanttChartView: View {
    let chart: GanttChart
    @State private var pick: GanttPick?

    init(chart: GanttChart, preview: GanttPick? = nil) {
        self.chart = chart
        _pick = State(initialValue: preview)
    }

    var body: some View {
        let layout = GanttLayout(chart)
        Canvas { ctx, _ in draw(ctx, layout) }
            .frame(width: GanttLayout.width, height: layout.totalHeight)
            .onContinuousHover { phase in
                switch phase {
                case .active(let p): let hit = hitTest(p, layout); if hit != pick { pick = hit }
                case .ended: if pick != nil { pick = nil }
                }
            }
            .overlay(alignment: .topLeading) { tooltip(layout) }
            .accessibilityElement()
            .accessibilityLabel(L("Runner activity"))
            .accessibilityValue(chart.rangeLine)
    }

    // MARK: drawing

    private func draw(_ ctx: GraphicsContext, _ layout: GanttLayout) {
        let line = Color.primary.opacity(0.07)
        for k in 1...3 {
            let x = (GanttLayout.labelWidth + GanttLayout.plotWidth * CGFloat(k) / 4).rounded()
            ctx.fill(Path(CGRect(x: x, y: 0, width: 1, height: layout.plotHeight)), with: .color(line))
        }
        let stepW = GanttLayout.plotWidth / CGFloat(chart.steps)
        for (gi, g) in chart.groups.enumerated() {
            let top = layout.tops[gi]
            ctx.draw(ctx.resolve(Text(L(g.arch)).font(.system(size: 10, weight: .semibold)).foregroundColor(.secondary)),
                     at: CGPoint(x: 0, y: top + GanttLayout.head + 1), anchor: .topLeading)
            // runners available: a pale staircase behind the lanes, its lower edge marks the capacity
            // a guessed capacity (runner list not readable) is fainter and its edge dashed
            var edge = Path()
            for (k, cap) in g.capacity.enumerated() {
                guard let cap, cap > 0 else { continue }
                let x = GanttLayout.labelWidth + CGFloat(k) * stepW
                let h = CGFloat(cap) * GanttLayout.lane
                ctx.fill(Path(CGRect(x: x, y: top + GanttLayout.head, width: stepW + 0.3, height: h)), with: .color(Color.primary.opacity(g.estimated ? 0.025 : 0.05)))
                edge.move(to: CGPoint(x: x, y: top + GanttLayout.head + h)); edge.addLine(to: CGPoint(x: x + stepW, y: top + GanttLayout.head + h))
            }
            ctx.stroke(edge, with: .color(Color.primary.opacity(g.estimated ? 0.22 : 0.3)),
                       style: StrokeStyle(lineWidth: 1, dash: g.estimated ? [3, 2] : []))
            // jobs waiting beyond what the runners could take
            for (k, q) in g.queue.enumerated() where q > 0 {
                let h = min(GanttLayout.queueHeight, CGFloat(3 + q * 2))
                ctx.fill(Path(CGRect(x: GanttLayout.labelWidth + CGFloat(k) * stepW, y: top + GanttLayout.queueHeight - h, width: stepW + 0.3, height: h)),
                         with: .color(Ink.attention.opacity(0.6)))
            }
            for (si, seg) in g.segs.enumerated() {
                let r = layout.rect(group: gi, seg: seg)
                let path = Path(roundedRect: r, cornerRadius: 1.5)
                ctx.fill(path, with: .color(GanttPalette.color(seg.slot)))
                if seg.job.isRunning { ctx.stroke(path, with: .color(Color(nsColor: .systemBlue)), lineWidth: 1) }
                else if seg.job.isFailure { ctx.stroke(path, with: .color(Ink.fail), lineWidth: 1) }
                if pick == GanttPick(group: gi, seg: si) { ctx.stroke(Path(roundedRect: r.insetBy(dx: -1, dy: -1), cornerRadius: 2), with: .color(.primary), lineWidth: 1.5) }
            }
        }
        for gap in chart.gaps { drawGap(ctx, layout, gap) }
        drawTicks(ctx, layout)
    }

    /// No runner reading in this span (the app was closed): diagonal hatching over the plot.
    private func drawGap(_ ctx: GraphicsContext, _ layout: GanttLayout, _ gap: DateInterval) {
        let x0 = layout.x(gap.start), x1 = layout.x(gap.end)
        guard x1 - x0 > 1 else { return }
        let rect = CGRect(x: x0, y: 0, width: x1 - x0, height: layout.plotHeight)
        ctx.drawLayer { l in
            l.clip(to: Path(rect))
            var hatch = Path()
            var o = -rect.height
            while o < rect.width { hatch.move(to: CGPoint(x: x0 + o, y: 0)); hatch.addLine(to: CGPoint(x: x0 + o + rect.height, y: rect.height)); o += 5 }
            l.stroke(hatch, with: .color(Color.primary.opacity(0.09)), lineWidth: 1.5)
        }
        ctx.fill(Path(CGRect(x: x0, y: 0, width: 1, height: rect.height)), with: .color(Color.primary.opacity(0.08)))
        ctx.fill(Path(CGRect(x: x1 - 1, y: 0, width: 1, height: rect.height)), with: .color(Color.primary.opacity(0.08)))
        let busy = chart.groups.contains { $0.segs.contains { $0.end > gap.start && $0.start < gap.end } }
        if x1 - x0 >= 56, !busy {
            let label = ctx.resolve(Text(L("No data")).font(.system(size: 10)).foregroundColor(.secondary))
            ctx.draw(label, at: CGPoint(x: (x0 + x1) / 2, y: 6), anchor: .top)
        }
    }

    private func drawTicks(_ ctx: GraphicsContext, _ layout: GanttLayout) {
        let span = chart.to.timeIntervalSince(chart.from)
        for k in 0...4 {
            let t = chart.from.addingTimeInterval(span * Double(k) / 4)
            let text = ctx.resolve(Text(k == 4 ? L("now") : Gantt.clockText(t)).font(.system(size: 10)).foregroundColor(Ink.tertiary))
            let x = GanttLayout.labelWidth + GanttLayout.plotWidth * CGFloat(k) / 4
            ctx.draw(text, at: CGPoint(x: x, y: layout.plotHeight + 3), anchor: k == 0 ? .topLeading : (k == 4 ? .topTrailing : .top))
        }
    }

    // MARK: hover

    private func hitTest(_ p: CGPoint, _ layout: GanttLayout) -> GanttPick? {
        var best: (pick: GanttPick, distance: CGFloat)?
        for (gi, g) in chart.groups.enumerated() {
            for (si, seg) in g.segs.enumerated() {
                let r = layout.rect(group: gi, seg: seg)
                guard p.y >= r.minY - 1, p.y <= r.maxY + 1, p.x >= r.minX - 2, p.x <= r.maxX + 2 else { continue }
                let d = abs(p.x - r.midX)
                if best == nil || d < best!.distance { best = (GanttPick(group: gi, seg: si), d) }
            }
        }
        return best?.pick
    }

    @ViewBuilder private func tooltip(_ layout: GanttLayout) -> some View {
        if let pick, pick.group < chart.groups.count, pick.seg < chart.groups[pick.group].segs.count {
            let g = chart.groups[pick.group]
            let seg = g.segs[pick.seg]
            let r = layout.rect(group: pick.group, seg: seg)
            let tip = Gantt.tip(seg, in: g, now: chart.to)
            let left = min(max(r.minX - 100, 0), GanttLayout.width - 220)
            let below = r.minY < 96
            GanttTipView(tip: tip, running: seg.job.isRunning, failed: seg.job.isFailure)
                .frame(width: 220)
                .offset(x: left, y: below ? r.maxY + 6 : r.minY - 104)
                .allowsHitTesting(false)
        }
    }
}

struct GanttTipView: View {
    let tip: GanttTip
    let running: Bool
    let failed: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(tip.repo).font(.system(size: 11, weight: .semibold))
                Spacer(minLength: 6)
                Text(tip.conclusion).font(.system(size: 11)).foregroundColor(running ? Color(red: 0.39, green: 0.71, blue: 1) : failed ? Color(red: 1, green: 0.41, blue: 0.38) : .white.opacity(0.7))
            }
            line(tip.workflow)
            line(tip.branch)
            line(tip.times)
            if !tip.runner.isEmpty { line(tip.runner, 0.55) }
        }
        .lineLimit(1)
        .foregroundColor(.white)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(white: 0.16).opacity(0.96)))
        .shadow(color: .black.opacity(0.25), radius: 6, y: 3)
    }

    private func line(_ s: String, _ opacity: Double = 0.78) -> some View {
        Text(s).font(.system(size: 11)).foregroundColor(.white.opacity(opacity)).frame(height: 16, alignment: .leading)
    }
}

/// The last day of an organization's usage on its panel row: one pale bar per 15 minutes, as tall as the share of runners that were busy.
struct UtilStrip: View {
    let values: [Double?]
    static let height: CGFloat = 12

    var body: some View {
        Canvas { ctx, size in
            guard !values.isEmpty else { return }
            let w = size.width / CGFloat(values.count)
            for (i, v) in values.enumerated() {
                let x = CGFloat(i) * w
                if let v {
                    let h = max(1, CGFloat(v) * size.height)
                    ctx.fill(Path(CGRect(x: x, y: size.height - h, width: max(0.5, w - 0.5), height: h)), with: .color(Color.primary.opacity(0.4)))
                } else {
                    ctx.fill(Path(CGRect(x: x, y: 0, width: max(0.5, w - 0.5), height: size.height)), with: .color(Color.primary.opacity(0.05)))
                }
            }
        }
        .frame(height: Self.height)
        .accessibilityHidden(true)
    }
}
