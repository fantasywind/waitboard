import SwiftUI
import WaitBoardCore

extension Tone {
    var color: Color {
        switch self {
        case .fail: return Color(light: 0xD70015, dark: 0xFF6B63)
        case .pass: return Color(light: 0x1F7A35, dark: 0x3DD66B)
        case .run: return Color.accentColor
        case .queue: return Color(light: 0xA84B00, dark: 0xFFB340)
        case .warn: return Color(light: 0x8A5300, dark: 0xFFD60A)
        case .neutral: return .secondary
        }
    }
}

extension CheckStatus {
    var color: Color {
        switch self {
        case .pass: return Tone.pass.color
        case .fail: return Tone.fail.color
        case .run: return Tone.run.color
        case .queue: return Color(light: 0xFF9F0A, dark: 0xFF9F0A)
        case .cancelled: return Color(.systemFill)
        }
    }
}

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(UIColor { $0.userInterfaceStyle == .dark ? UIColor(rgb: dark) : UIColor(rgb: light) })
    }
}

extension UIColor {
    convenience init(rgb: UInt32) { self.init(red: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1) }
}

/// Status glyph as on the design: filled circle with a mark for fail, pass and warn, ring for running, dashed ring for queued.
struct ToneGlyph: View {
    let tone: Tone
    var size: CGFloat = 22
    var body: some View {
        ZStack {
            switch tone {
            case .fail: Circle().fill(tone.color); Text("✕").font(.system(size: size * 0.5, weight: .bold)).foregroundStyle(Color(.systemBackground))
            case .pass: Circle().fill(tone.color); Text("✓").font(.system(size: size * 0.5, weight: .bold)).foregroundStyle(Color(.systemBackground))
            case .warn: Circle().fill(Color(light: 0xFFCC00, dark: 0xFFD60A)); Text("!").font(.system(size: size * 0.55, weight: .bold)).foregroundStyle(.black)
            case .run: Circle().strokeBorder(tone.color, lineWidth: 2.5)
            case .queue: Circle().strokeBorder(tone.color, style: StrokeStyle(lineWidth: 2, dash: [3, 3]))
            case .neutral: Circle().strokeBorder(Color(.separator), lineWidth: 2)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The segmented bar of a row: one segment per check, passed first.
struct SegmentBar: View {
    let segments: [CheckStatus]
    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(segments.sorted { rank($0) < rank($1) }.enumerated()), id: \.offset) { _, s in
                RoundedRectangle(cornerRadius: 1.5).fill(s.color).frame(height: 4)
            }
        }
        .accessibilityHidden(true)
    }
    private func rank(_ s: CheckStatus) -> Int { switch s { case .pass: 0; case .fail: 1; case .run: 2; case .queue: 3; case .cancelled: 4 } }
}
