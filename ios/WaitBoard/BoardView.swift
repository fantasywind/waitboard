import SwiftUI
import WaitBoardCore
import WaitBoardPhone

struct BoardView: View {
    @EnvironmentObject var model: PhoneModel
    @State private var filter = Filter.track
    @State private var showDone = false

    enum Filter: String, CaseIterable { case track, wait }

    private var board: BoardState { model.board ?? BoardState(updatedAt: Date()) }
    private var rows: [CIRow] { filter == .wait ? board.ci.filter { model.marked.contains($0.id) || $0.notifyOn } : board.ci }
    private var attention: [CIRow] { rows.filter { $0.tone == .fail } }
    private var active: [CIRow] { rows.filter { $0.tone != .fail } }
    private var stalled: [TrainStatusRow] { filter == .track ? board.trainStatus.filter(\.stalled) : [] }
    private var done: [CIResult] { board.results.filter { $0.outcome == .passed } }

    var body: some View {
        NavigationStack {
            List {
                Section { SourceRow() }
                ForEach(board.banners) { b in Section { InfoBanner(tone: b.kind == .githubLogin ? .fail : .warn, title: b.title, text: b.text) } }
                Section {
                    Picker(L("Filter"), selection: $filter) {
                        Text(LF("Tracking %d", board.ci.count + stalled.count)).tag(Filter.track)
                        Text(LF("Waiting %d", board.ci.filter { model.marked.contains($0.id) || $0.notifyOn }.count)).tag(Filter.wait)
                    }.pickerStyle(.segmented).listRowBackground(Color.clear).listRowInsets(.init())
                }
                if !attention.isEmpty || !stalled.isEmpty {
                    Section(L("Needs attention")) {
                        ForEach(attention) { CIRowView(row: $0) }
                        ForEach(stalled) { t in NavigationLink { TrainDetailView(id: t.id) } label: { TrainStatusRowView(row: t) } }
                    }
                }
                if !active.isEmpty { Section(L("In progress")) { ForEach(active) { CIRowView(row: $0) } } }
                if rows.isEmpty && stalled.isEmpty {
                    ContentUnavailableView(filter == .wait ? L("Nothing is waiting") : L("Nothing to watch"), systemImage: "bell",
                                           description: Text(filter == .wait ? L("Turn on “Notify me when done” in a CI's details") : L("Mac sessions and the repos you add show up here")))
                        .listRowBackground(Color.clear)
                }
                if !done.isEmpty {
                    Section {
                        DisclosureGroup(LF("Completed · %d", done.count), isExpanded: $showDone) {
                            ForEach(done, id: \.key) { r in
                                HStack { ToneGlyph(tone: .pass, size: 18); VStack(alignment: .leading) { Text(r.label); Text(r.sessionNames.first ?? "").font(.caption).foregroundStyle(.secondary) }
                                    Spacer(); if let t = r.finishedAt { Text(Fmt.duration(Date().timeIntervalSince(t))).font(.caption).foregroundStyle(.secondary) } }
                            }
                        }
                    }
                }
            }
            .navigationTitle("WaitBoard")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button { model.refreshNow() } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel(L("Refresh now")) } }
            .refreshable { model.refreshNow(); try? await Task.sleep(nanoseconds: 800_000_000) }
            .navigationDestination(for: String.self) { CIDetailView(id: $0) }
        }
    }
}

/// "Where the data comes from": who is polling, how fresh it is, or what is wrong.
struct SourceRow: View {
    @EnvironmentObject var model: PhoneModel
    @EnvironmentObject var env: AppEnv

    private var info: (icon: String, title: String, sub: String, tone: Tone) {
        var age = model.boardAt.map { Date().timeIntervalSince($0) < 5 ? L("just now") : LF("Updated %@ ago", Fmt.duration(Date().timeIntervalSince($0))) } ?? L("No data yet")
        if let q = model.board?.quota { age += " · " + LF("Quota left %@", "\(q.percentLeft)%") }
        if model.enrolled, let st = model.status {
            if st.degraded { return ("icloud.slash", L("This iPhone is polling for now"), L("Cannot reach the relay · ") + age, .warn) }
            if let q = model.board?.quota, q.percentLeft <= 10 { return ("gauge.with.dots.needle.0percent", L("GitHub API quota is low"), L("Relay · ") + age, .warn) }
            if st.holder == model.devices.first(where: \.isSelf)?.id { return ("iphone", L("This iPhone is polling"), L("Relay · ") + age, .neutral) }
            if st.holder != nil { return (st.holderKind?.icon ?? "laptopcomputer", LF("%@ is polling", st.holderName ?? L("Another device")), L("Relay · ") + age, .neutral) }
            return ("moon.zzz", L("Nobody is polling GitHub yet"), age, .warn)
        }
        if model.board == nil && !model.hasToken { return ("key", L("Add a GitHub token"), L("Settings › GitHub"), .warn) }
        return ("iphone", L("This iPhone is polling"), L("Standalone · ") + age, .neutral)
    }

    var body: some View {
        Button { env.tab = model.enrolled ? 3 : 4 } label: {
            HStack(spacing: 12) {
                Image(systemName: info.icon).frame(width: 36, height: 36).background(info.tone == .warn ? Tone.warn.color.opacity(0.15) : Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                    .foregroundStyle(info.tone == .warn ? Tone.warn.color : Color.accentColor)
                VStack(alignment: .leading, spacing: 2) { Text(info.title).font(.subheadline.weight(.semibold)); Text(info.sub).font(.caption).foregroundStyle(.secondary) }
                Spacer()
            }
        }.buttonStyle(.plain)
    }
}

struct CIRowView: View {
    @EnvironmentObject var model: PhoneModel
    let row: CIRow
    var body: some View {
        NavigationLink(value: row.id) {
            HStack(alignment: .top, spacing: 12) {
                ToneGlyph(tone: row.tone).padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    HStack { Text(row.title).font(.caption).foregroundStyle(.secondary); Spacer(); Text(row.elapsedText).font(.caption).foregroundStyle(.secondary) }
                    Text(row.subtitle).font(.body.weight(.semibold)).lineLimit(2)
                    Text(row.rowStatus).font(.footnote).foregroundStyle(row.tone.color).lineLimit(2)
                    SegmentBar(segments: row.segments).padding(.top, 2)
                }
                if model.marked.contains(row.id) || row.notifyOn { Image(systemName: "bell").font(.footnote).foregroundStyle(Color.accentColor).accessibilityLabel(L("Notify me when done")) }
            }
            .opacity(row.stale ? 0.55 : 1)
        }
    }
}

struct CIDetailView: View {
    @EnvironmentObject var model: PhoneModel
    let id: String
    @State private var showPassed = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        if let row = model.board?.ci.first(where: { $0.id == id }) {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(row.title).font(.footnote).foregroundStyle(.secondary)
                        Text(row.subtitle).font(.title3.weight(.semibold))
                        HStack(spacing: 10) { ToneGlyph(tone: row.tone, size: 26); VStack(alignment: .leading) { Text(row.statusText).font(.subheadline.weight(.semibold)).foregroundStyle(row.tone.color); Text(row.elapsedText).font(.caption).foregroundStyle(.secondary) } }
                        SegmentBar(segments: row.segments)
                        if let eta = row.etaText { Text(eta).font(.footnote) }
                    }
                }
                let failed = row.checks.filter { $0.status == .fail }, running = row.checks.filter { $0.status == .run || $0.status == .queue }, passed = row.checks.filter { $0.status == .pass || $0.status == .cancelled }
                if !failed.isEmpty { Section(Copy.failed) { ForEach(failed) { CheckLine(check: $0) } } }
                if !running.isEmpty { Section(Copy.running) { ForEach(running) { CheckLine(check: $0) } } }
                if !passed.isEmpty {
                    Section { DisclosureGroup(LF("%d passed", passed.count), isExpanded: $showPassed) { ForEach(passed) { CheckLine(check: $0) } } }
                }
                Section {
                    if let pr = row.prLinkURL, let u = SafeURL.check(pr) { Button(L("Open PR")) { openURL(u) } }
                    if let run = row.runURL, let u = SafeURL.check(run) { Button(row.tone == .fail ? L("Open the failed run") : L("Open run")) { openURL(u) } }
                    Toggle(L("Notify me when done"), isOn: Binding(get: { model.marked.contains(id) || row.notifyOn }, set: { _ in model.toggleNotify(id) }))
                } footer: { if !row.sessionText.isEmpty { Caption(row.sessionText) } }
            }
            .navigationTitle(row.title).navigationBarTitleDisplayMode(.inline)
        } else {
            ContentUnavailableView(L("This CI is no longer on the board"), systemImage: "checkmark.circle")
        }
    }
}

struct CheckLine: View {
    let check: CheckRow
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            ToneGlyph(tone: check.status == .pass ? .pass : check.status == .fail ? .fail : check.status == .run ? .run : check.status == .queue ? .queue : .neutral, size: 16)
            Text(check.name).font(.subheadline)
            Spacer()
            Text(check.timeText).font(.caption).foregroundStyle(.secondary)
        }
    }
}
