import SwiftUI
import WaitBoardCore
import WaitBoardPhone

struct TrainListView: View {
    @EnvironmentObject var model: PhoneModel
    #if DEBUG
    @EnvironmentObject var env: AppEnv
    @State private var debugStatus: String?
    @State private var debugPassenger: String?
    #endif
    var body: some View {
        NavigationStack {
            List {
                let rows = model.board?.trainStatus ?? []
                let mine = model.board?.train ?? []
                if rows.isEmpty && mine.isEmpty { ContentUnavailableView(L("No merge train"), systemImage: "list.bullet.indent", description: Text(L("Repos with a .github/merge-train.json show up here"))).listRowBackground(Color.clear) }
                ForEach(rows) { r in NavigationLink { TrainDetailView(id: r.id) } label: { TrainStatusRowView(row: r) } }
                if !mine.isEmpty {
                    Section(L("Your PRs on the train")) {
                        ForEach(mine) { t in NavigationLink { TrainPassengerDetailView(id: t.id) } label: { TrainPassengerRowView(row: t) } }
                    }
                }
            }
            .navigationTitle(Copy.sectionTrain)
            #if DEBUG
            // scripted screenshots: `--train-detail <status row id>` or `--train-pr <row id>`
            .navigationDestination(item: $debugStatus) { TrainDetailView(id: $0) }
            .navigationDestination(item: $debugPassenger) { TrainPassengerDetailView(id: $0) }
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    let a = env.args
                    if let i = a.firstIndex(of: "--train-detail"), i + 1 < a.count { debugStatus = a[i + 1] }
                    if let i = a.firstIndex(of: "--train-pr"), i + 1 < a.count { debugPassenger = a[i + 1] }
                }
            }
            #endif
        }
    }
}

struct TrainStatusRowView: View {
    let row: TrainStatusRow
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ToneGlyph(tone: row.tone).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack { Text(row.repo).font(.caption).foregroundStyle(.secondary); Spacer(); if let d = row.driver { Text(LF("Driver %@", d)).font(.caption).foregroundStyle(.secondary) } }
                Text(row.trainTitle.isEmpty ? row.name : row.trainTitle).font(.body.weight(.semibold))
                Text(row.text).font(.footnote).foregroundStyle(row.tone.color)
            }
        }
    }
}

/// One of your PRs on a train: boarded, or removed with the train's reason.
struct TrainPassengerRowView: View {
    let row: TrainRow
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ToneGlyph(tone: row.isOut ? .warn : row.tone).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack { Text(row.title).font(.caption).foregroundStyle(.secondary); Spacer(); Text(row.timeText).font(.caption).foregroundStyle(.secondary) }
                if !row.prTitle.isEmpty { Text(row.prTitle).font(.body.weight(.semibold)).lineLimit(2) }
                Text(row.statusText).font(.footnote).foregroundStyle(row.isOut ? Tone.warn.color : row.tone.color).lineLimit(2)
            }
        }
    }
}

struct TrainPassengerDetailView: View {
    @EnvironmentObject var model: PhoneModel
    @Environment(\.openURL) private var openURL
    let id: String
    var body: some View {
        if let t = model.board?.train.first(where: { $0.id == id }) {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(t.title).font(.footnote).foregroundStyle(.secondary)
                        Text(t.prTitle.isEmpty ? t.title : t.prTitle).font(.title3.weight(.semibold))
                        Text(t.statusText).font(.subheadline).foregroundStyle(t.isOut ? Tone.warn.color : t.tone.color)
                    }
                }
                let note = t.note.trimmingCharacters(in: .whitespacesAndNewlines)
                if !note.isEmpty {
                    Section(t.isOut ? L("Why it was removed (the train comment)") : L("Train comment (original)")) { Text(note).font(.footnote).textSelection(.enabled) }
                }
                if !t.sessionNames.isEmpty {
                    Section(L("Related sessions")) { ForEach(Array(NSOrderedSet(array: t.sessionNames)) as? [String] ?? t.sessionNames, id: \.self) { Text($0).font(.subheadline) } }
                }
                if let u = SafeURL.check(t.url) { Section { Button(L("Open PR")) { openURL(u) } } }
            }
            .navigationTitle(t.title).navigationBarTitleDisplayMode(.inline)
        } else { ContentUnavailableView(L("No merge train"), systemImage: "list.bullet.indent") }
    }
}

struct TrainDetailView: View {
    @EnvironmentObject var model: PhoneModel
    @Environment(\.openURL) private var openURL
    let id: String
    var body: some View {
        if let t = model.board?.trainStatus.first(where: { $0.id == id }) {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(t.repo).font(.footnote).foregroundStyle(.secondary)
                        Text(t.trainTitle.isEmpty ? t.name : t.trainTitle).font(.title3.weight(.semibold))
                        if t.stalled { InfoBanner(tone: .warn, title: L("The integrator may have stopped"), text: t.text) } else { Text(t.text).font(.subheadline).foregroundStyle(t.tone.color) }
                    }
                    if let d = t.driver { LabeledContent(L("Driver"), value: d) }
                    if let n = t.trainNumber { LabeledContent(L("Train PR"), value: "#\(n) \(t.trainTitle)") }
                    if t.lastRelease != nil { LabeledContent(t.releaseLabel, value: t.releaseText) }
                    if let a = t.lastActivity {
                        LabeledContent(L("Last activity")) {
                            Text(TrainText.clock(a, now: nil) + " · " + TrainText.ago(Date().timeIntervalSince(a))).foregroundStyle(t.stalled ? Tone.warn.color : .secondary)
                        }
                    }
                }
                lines(L("Members"), t.members, marksMerged: true)
                // with a train out the members are listed above: here only those that have not boarded
                let onTrain = Set(t.members.map(\.number))
                lines(onTrain.isEmpty ? L("Waiting PRs") : L("Not on the train yet"), t.waiting.filter { !onTrain.contains($0.number) })
                lines(L("Removed PRs"), t.removed)
                if let u = SafeURL.check(t.url) { Section { Button(L("Open train PR")) { openURL(u) } } }
            }
            .navigationTitle(t.repo).navigationBarTitleDisplayMode(.inline)
        } else { ContentUnavailableView(L("No merge train"), systemImage: "list.bullet.indent") }
    }

    @ViewBuilder private func lines(_ title: String, _ items: [TrainLine], marksMerged: Bool = false) -> some View {
        if !items.isEmpty {
            Section(title) {
                ForEach(items) { m in
                    Button { if let u = SafeURL.check(m.url) { openURL(u) } } label: {
                        HStack { Text("#\(m.number)").font(.footnote.monospacedDigit()).foregroundStyle(.secondary); Text(m.title).font(.subheadline).foregroundStyle(.primary); Spacer(); if marksMerged && m.merged { Text(L("Merged")).font(.caption).foregroundStyle(Tone.pass.color) } }
                    }
                }
            }
        }
    }
}
