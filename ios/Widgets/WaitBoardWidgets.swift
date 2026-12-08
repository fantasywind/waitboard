import ActivityKit
import SwiftUI
import WidgetKit
import WaitBoardActivity
import WaitBoardCore

@main
struct WaitBoardWidgets: WidgetBundle {
    var body: some Widget { CILiveActivity() }
}

private extension LiveRow {
    var tone: Tone { switch phase { case .queued: .queue; case .running: .run; case .passed: .pass; case .failed: .fail } }

    /// The short sentence at the right of the row, in the language of the phone. Only what the row carries is said: an absent number is left out. A queued CI's wait
    /// is counted by the system from `queuedSince`, so the holder does not have to push a new minute every minute.
    func note(now: Date) -> Text {
        switch phase {
        case .failed:
            guard let name = failedName else { return Text(L("Failed")) }
            return Text(failedCount > 1 ? LF("failed %1$@ +%2$d", name, failedCount - 1) : LF("failed %@", name))
        case .passed: return Text(L("Passed"))
        case .running:
            let progress = "\(done)/\(total)"
            guard let eta = etaAt, eta > now else { return Text(progress) }
            return Text(progress + " · " + LF("about %@", eta.formatted(date: .omitted, time: .shortened)))
        case .queued:
            let head = runner.map { LF("waiting for %@ runner", $0) } ?? L("Queued")
            guard let since = queuedSince, since <= now else { return Text(head) }
            return Text("\(head) \(since, style: .relative)")
        }
    }
}

private extension LiveActivityState {
    /// The colour of the card as a whole: a failure first, then what is running, then what waits.
    var tone: Tone {
        if rows.contains(where: { $0.phase == .failed }) { return .fail }
        if rows.contains(where: { $0.phase == .running }) { return .run }
        if rows.contains(where: { $0.phase == .queued }) { return .queue }
        return .pass
    }
    /// "3 CI waiting", or "Nothing is waiting" once every row is over.
    var headline: String { waiting > 0 ? LF("%d CI waiting", waiting) : L("Nothing is waiting") }
    func fastest(now: Date) -> Date? { fastestEtaAt.flatMap { $0 > now ? $0 : nil } }
}

/// The sealed state opened with this phone's widget key from a file of the app group container (the widget cannot read the keychain or write the container); a
/// neutral placeholder when it cannot be (no key file, a card for another phone, activity or stage, expired, changed, an older build's body). Only a newer state of
/// the card is drawn; anything else keeps the last drawn one (relay replay): the floor is what this process drew and what the app recorded in the ledger.
#if DEBUG
nonisolated(unsafe) var debugLiveDiag = ""
#endif
private let appGroup = "group.io.github.fantasywind.waitboard"
private let ledger = DefaultsLiveLedger(UserDefaults(suiteName: appGroup) ?? .standard)
/// The same place the app writes (`PhoneModel.liveFiles`: `<group container>/WaitBoard/live`).
private let keyFiles: LiveKeyFiles = {
    let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) ?? FileManager.default.temporaryDirectory
    return LiveKeyFiles(directory: root.appendingPathComponent("WaitBoard", isDirectory: true).appendingPathComponent("live", isDirectory: true))
}()
private func resolve(_ ctx: ActivityViewContext<WaitBoardActivityAttributes>) -> LiveActivityState {
    if let s = LiveStateOpener.resolve(ctx.state, files: keyFiles, activityId: ctx.activityID, ledger: ledger) { return s }
    #if DEBUG
    debugLiveDiag = LiveStateOpener.diagnose(ctx.state, files: keyFiles)
    #endif
    return .placeholder
}

struct CILiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WaitBoardActivityAttributes.self) { ctx in
            LockScreenView(state: resolve(ctx)).activityBackgroundTint(Color(.systemBackground).opacity(0.9))
        } dynamicIsland: { wireCtx in
            let state = resolve(wireCtx), now = Date()
            return DynamicIsland {
                DynamicIslandExpandedRegion(.center) { if !state.isPlaceholder { SummaryHeader(state: state) } }
                DynamicIslandExpandedRegion(.bottom) {
                    if state.isPlaceholder { Text(L("CI update")).font(.headline) }
                    else { VStack(spacing: 6) { ForEach(state.rows, id: \.rowId) { LiveRowView(row: $0, compact: true) } } }
                }
            } compactLeading: {
                if state.isPlaceholder { Image(systemName: "circle.dotted") }
                else { HStack(spacing: 2) { Image(systemName: state.tone == .fail ? "xmark.circle.fill" : "circle.dotted"); Text("\(state.waiting)").font(.caption.monospacedDigit()) }.foregroundStyle(state.tone.color) }
            } compactTrailing: {
                if let eta = state.fastest(now: now) { Text(timerInterval: now...eta, countsDown: true).font(.caption.monospacedDigit()).frame(maxWidth: 44) }
                else if !state.isPlaceholder { Image(systemName: state.waiting == 0 ? "checkmark.circle.fill" : "ellipsis").foregroundStyle(state.tone.color) }
            } minimal: {
                if state.isPlaceholder { Image(systemName: "circle.dotted") }
                else { Text("\(state.waiting)").font(.caption2.monospacedDigit()).foregroundStyle(state.tone.color) }
            }
        }
    }
}

/// "3 CI waiting · fastest 2:05" (the time counts down on its own, the system keeps it current between pushes, and it stops at 0:00 instead of counting up
/// once the estimate is past; with an estimate that is already past when drawn, nothing is shown).
struct SummaryHeader: View {
    let state: LiveActivityState
    var body: some View {
        let now = Date()
        HStack(spacing: 6) {
            Text(state.headline).font(.subheadline.weight(.semibold)).foregroundStyle(state.tone.color)
            if let eta = state.fastest(now: now) {
                Text("·").foregroundStyle(.secondary)
                Text(L("fastest")).font(.caption).foregroundStyle(.secondary)
                Text(timerInterval: now...eta, countsDown: true).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }.lineLimit(1)
    }
}

struct LiveRowView: View {
    let row: LiveRow
    var compact = false
    var body: some View {
        let content = HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 2).fill(row.tone.color).frame(width: 4, height: compact ? 22 : 26)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("\(row.repo) \(row.ref)").font(.subheadline.weight(.semibold)).lineLimit(1)
                    if row.train {
                        Text(L("Train")).font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 1).background(Capsule().fill(Color.secondary.opacity(0.25)))
                    }
                    Spacer(minLength: 4)
                    row.note(now: Date()).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if !compact { ProgressView(value: Double(row.done), total: Double(max(row.total, 1))).tint(row.tone.color) }
            }
        }
        // checked again here: a state that came through the relay is not trusted to name where a tap goes
        if let url = LiveSummary.prURL(row.url, hosts: SafeURL.configuredHosts()).flatMap(URL.init(string:)) { Link(destination: url) { content } } else { content }
    }
}

struct LockScreenView: View {
    let state: LiveActivityState
    var body: some View {
        if state.isPlaceholder {
            #if DEBUG
            VStack(alignment: .leading) { Text(L("CI update")).font(.headline); Text(debugLiveDiag).font(.caption2) }.padding(.horizontal, 20).padding(.vertical, 18)
            #else
            Text(L("CI update")).font(.headline).padding(.horizontal, 20).padding(.vertical, 18)
            #endif
        } else { content }
    }

    private var content: some View {
        // the lock screen gives a Live Activity about 160 pt: three rows with their bars fit with room around them, a fourth row drops the bars
        let dense = state.rows.count >= 4
        return VStack(alignment: .leading, spacing: dense ? 5 : 8) {
            SummaryHeader(state: state)
            ForEach(state.rows, id: \.rowId) { LiveRowView(row: $0, compact: dense) }
        }.padding(.horizontal, 20).padding(.vertical, dense ? 14 : 22)
    }
}

private extension Tone {
    var color: Color {
        switch self { case .fail: .red; case .pass: .green; case .run: .blue; case .queue: .orange; case .warn: .yellow; case .neutral: .secondary }
    }
}
