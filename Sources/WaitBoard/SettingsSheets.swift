// Sheets of the settings: add a watched repo, add a merge train repo (and how to adopt trains), manage hidden sessions.
// Sheets for adding a repo, adding a train repo and managing hidden items.
import AppKit
import SwiftUI
import WaitBoardCore

private let sheetWidth: CGFloat = 460

private struct SheetFrame<Content: View, Buttons: View>: View {
    let title: String
    var subtitle: String?
    var leading: AnyView?
    @ViewBuilder var content: () -> Content
    @ViewBuilder var buttons: () -> Buttons
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                if let subtitle { Text(subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            content()
            HStack(spacing: 8) { leading; Spacer(); buttons() }.padding(.top, 4)
        }
        .padding(20)
        .frame(width: sheetWidth)
    }
}

/// A check result line: icon, bold title, detail lines.
private struct CheckBox: View {
    enum Tone { case ok, info, bad, busy }
    let tone: Tone
    let title: String
    let lines: [String]
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Group {
                switch tone {
                case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .info: Image(systemName: "info.circle.fill").foregroundStyle(.secondary)
                case .bad: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                case .busy: ProgressView().controlSize(.small)
                }
            }
            .frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                ForEach(lines, id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.10)))
    }
}

// MARK: add a watched repo

final class AddRepoModel: ObservableObject {
    enum Check: Equatable {
        case idle
        case checking(String)
        case ok(RepoProbeInfo)
        case failed(title: String, detail: String)
    }

    @Published var query = ""
    @Published var candidates: [RepoCandidate] = []
    @Published var loading = false
    @Published var loadError: String?
    @Published var check: Check = .idle
    let settings: SettingsModel
    private var probed = ""
    private var generation = 0

    init(settings: SettingsModel) { self.settings = settings }

    var watched: [String] { settings.repoEntries.map(\.slug) }
    var typedSlug: String? { let q = query.trimmingCharacters(in: .whitespaces); return RepoRef(slug: q) == nil ? nil : q }
    var visible: [RepoCandidate] { RepoDiscovery.filter(candidates, query: query, excluding: watched) }

    var alreadyWatched: Bool { typedSlug.map { s in watched.contains { $0.lowercased() == s.lowercased() } } ?? false }
    var canAdd: Bool {
        if case .ok = check, !alreadyWatched { return true }
        return false
    }

    func load() {
        loading = true
        DispatchQueue.global().async {
            let result = self.settings.fetchRepoCandidates()
            DispatchQueue.main.async {
                self.loading = false
                switch result {
                case .success(let list): self.candidates = list
                case .failure(let f): self.loadError = RepoDiscovery.failureText(f, slug: "", account: self.settings.account).title
                }
            }
        }
    }

    /// Show a check result without running it (snapshots).
    func seed(query: String, check: Check) { self.query = query; probed = query.lowercased(); self.check = check }

    func pick(_ c: RepoCandidate) { query = c.slug; queryChanged() }

    /// Called as the text changes: a full owner/repo gets checked, anything else clears the result.
    func queryChanged() {
        guard let slug = typedSlug else { probed = ""; generation += 1; check = .idle; return }
        guard slug.lowercased() != probed else { return }
        probed = slug.lowercased()
        generation += 1
        let gen = generation
        check = .checking(slug)
        DispatchQueue.global().async {
            let outcome = self.settings.probeRepo(slug)
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                self.apply(outcome, slug: slug)
            }
        }
    }

    func apply(_ outcome: RepoProbeOutcome, slug: String) {
        switch outcome {
        case .ok(let info): check = .ok(info)
        case .notFound: check = failed(nil, slug)
        case .failed(let f): check = failed(f, slug)
        }
    }

    private func failed(_ f: GitHubFailure?, _ slug: String) -> Check {
        let t = RepoDiscovery.failureText(f, slug: slug, account: settings.account)
        return .failed(title: t.title, detail: t.detail)
    }

    func commit() {
        guard canAdd, case .ok(let info) = check else { return }
        settings.addRepo(info.slug)
    }

    /// Lines under the check mark.
    func details(_ info: RepoProbeInfo) -> [String] {
        let org = info.slug.split(separator: "/").first.map(String.init) ?? ""
        let train = info.trainConfig == nil ? L("Merge train: not adopted (no .github/merge-train.json)") : L("Merge train: .github/merge-train.json found, it appears in the train list on its own")
        let runner = settings.runnerOrgsWatched.contains(org.lowercased()) ? LF("Runners: %@ is already watched", org) : LF("Runners: %@ is not watched yet; adding the repo queries it too (needs admin access to the organization)", org)
        return [LF("Default branch %@ · %@", info.defaultBranch, info.canPush ? L("you can push") : L("read-only for you")), train, runner]
    }
}

struct AddRepoSheet: View {
    @StateObject private var m: AddRepoModel
    let close: () -> Void

    init(model: SettingsModel, close: @escaping () -> Void) {
        _m = StateObject(wrappedValue: AddRepoModel(settings: model))
        self.close = close
    }
    /// For snapshots: a model that is already in the state to draw.
    init(prepared: AddRepoModel, close: @escaping () -> Void = {}) {
        _m = StateObject(wrappedValue: prepared)
        self.close = close
    }

    var body: some View {
        SheetFrame(title: L("Add a repo to watch"), subtitle: L("Once added, a repo without a session is watched for CI and runners all the time.")) {
            VStack(alignment: .leading, spacing: 8) {
                TextField(L("owner/repo, or type to filter"), text: $m.query)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: m.query) { _ in m.queryChanged() }
                    .onSubmit { if m.canAdd { commit() } }
                Text(L("Repos you can access (most recently pushed first)")).font(.caption).foregroundStyle(.secondary)
                candidateList
            }
            result.frame(minHeight: 96, alignment: .top)
        } buttons: {
            Button(L("Cancel"), role: .cancel) { close() }.keyboardShortcut(.cancelAction)
            Button(L("Add")) { commit() }.keyboardShortcut(.defaultAction).disabled(!m.canAdd)
        }
        .onAppear { if m.candidates.isEmpty { m.load() } }
    }

    private func commit() { m.commit(); close() }

    private var candidateList: some View {
        ScrollView {
            VStack(spacing: 0) {
                if m.loading { ProgressView().controlSize(.small).padding(10) }
                if let e = m.loadError { Text(e).font(.callout).foregroundStyle(.secondary).padding(10).frame(maxWidth: .infinity, alignment: .leading) }
                if !m.loading, m.loadError == nil, m.visible.isEmpty {
                    Text(m.candidates.isEmpty ? L("No candidate repos") : L("No matching repo; type the full owner/repo")).font(.callout).foregroundStyle(.secondary).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(m.visible.prefix(60)) { c in
                    HStack {
                        Text(c.slug)
                        Spacer()
                        Text(RepoDiscovery.pushedText(c.pushedAt)).font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(c.slug.lowercased() == m.query.lowercased() ? Color.accentColor.opacity(0.22) : .clear)
                    .contentShape(Rectangle())
                    .onTapGesture { m.pick(c) }
                }
            }
        }
        .frame(height: 132)
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.35)))
    }

    @ViewBuilder private var result: some View {
        switch m.check {
        case .idle: EmptyView()
        case .checking(let slug): CheckBox(tone: .busy, title: LF("Checking %@…", slug), lines: [])
        case .ok(let info):
            if m.alreadyWatched { CheckBox(tone: .info, title: LF("%@ is already watched", info.slug), lines: []) }
            else { CheckBox(tone: .ok, title: LF("Found %@", info.slug), lines: m.details(info)) }
        case .failed(let title, let detail): CheckBox(tone: .bad, title: title, lines: [detail])
        }
    }
}

// MARK: add a merge train repo

final class AddTrainModel: ObservableObject {
    static let other = "\u{0}other"

    @Published var choice: String
    @Published var otherSlug = ""
    @Published var member = TrainConfig(repo: "").memberLabel
    @Published var failedLabel = TrainConfig(repo: "").failedLabel
    @Published var prefix = TrainConfig(repo: "").trainTitlePrefix
    @Published var check: AddRepoModel.Check = .idle
    @Published var showAdopt = false
    let settings: SettingsModel
    let choices: [String]
    private var probed = ""
    private var generation = 0

    init(settings: SettingsModel) {
        self.settings = settings
        let listed = settings.trainEntries.map(\.repo)
        choices = settings.repoEntries.map(\.slug).filter { s in !listed.contains { $0.lowercased() == s.lowercased() } }
        choice = choices.first ?? AddTrainModel.other
    }

    var slug: String? {
        let s = (choice == AddTrainModel.other ? otherSlug : choice).trimmingCharacters(in: .whitespaces)
        return RepoRef(slug: s) == nil ? nil : s
    }
    var info: RepoProbeInfo? { if case .ok(let i) = check { return i }; return nil }
    var hasConfig: Bool { info?.trainConfig != nil }
    var listed: Bool { slug.map { TrainList.isListed($0, detected: settings.detectedTrains(), manual: settings.prefs.trainRepos) } ?? false }
    var watched: Bool { slug.map { s in settings.repoEntries.contains { $0.slug.lowercased() == s.lowercased() } } ?? false }
    var manualConfig: TrainConfig? { slug.flatMap { TrainList.config(repo: $0, member: member, failed: failedLabel, prefix: prefix) } }
    var canAdd: Bool { info != nil && !hasConfig && !listed && manualConfig != nil }

    /// Show a check result without running it (snapshots).
    func seed(_ check: AddRepoModel.Check) { probed = (slug ?? "").lowercased(); self.check = check }

    func recheck() {
        guard let slug else { probed = ""; generation += 1; check = .idle; return }
        guard slug.lowercased() != probed else { return }
        probed = slug.lowercased()
        generation += 1
        let gen = generation
        check = .checking(slug)
        DispatchQueue.global().async {
            let outcome = self.settings.probeRepo(slug)
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                switch outcome {
                case .ok(let i): self.check = .ok(i)
                case .notFound, .failed:
                    let f: GitHubFailure? = { if case .failed(let f) = outcome { return f }; return nil }()
                    let t = RepoDiscovery.failureText(f, slug: slug, account: self.settings.account)
                    self.check = .failed(title: t.title, detail: t.detail)
                }
            }
        }
    }

    /// L("Add") for a repo without a config file.
    func add() {
        guard canAdd, let c = manualConfig else { return }
        settings.addTrain(c)
    }

    /// L("Done") for a repo with a config file: it appears on its own once watched, so watch it if it is not yet.
    func finishDetected() {
        if hasConfig, !watched, let s = info?.slug { settings.addRepo(s) }
    }
}

struct AddTrainSheet: View {
    @StateObject private var m: AddTrainModel
    let close: () -> Void

    init(model: SettingsModel, close: @escaping () -> Void) {
        _m = StateObject(wrappedValue: AddTrainModel(settings: model))
        self.close = close
    }
    init(prepared: AddTrainModel, close: @escaping () -> Void = {}) {
        _m = StateObject(wrappedValue: prepared)
        self.close = close
    }

    var body: some View {
        Group {
            if m.showAdopt, let slug = m.slug {
                AdoptSheet(repo: slug) { m.showAdopt = false }
            } else {
                form
            }
        }
        .onAppear { m.recheck() }
    }

    private var form: some View {
        SheetFrame(title: L("Add a merge train repo"), leading: m.info != nil && !m.hasConfig ? AnyView(Button(L("How to adopt…")) { m.showAdopt = true }) : nil) {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Repo", selection: $m.choice) {
                    ForEach(m.choices, id: \.self) { Text($0).tag($0) }
                    if !m.choices.isEmpty { Divider() }
                    Text(L("Other…")).tag(AddTrainModel.other)
                }
                .onChange(of: m.choice) { _ in m.recheck() }
                if m.choice == AddTrainModel.other {
                    TextField("owner/repo", text: $m.otherSlug)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: m.otherSlug) { _ in m.recheck() }
                }
                Text(L("The list is the repos you watch; choose \"Other…\" to type an owner/repo.")).font(.caption).foregroundStyle(.secondary)
            }
            result
        } buttons: {
            if m.hasConfig {
                Button(L("Done")) { m.finishDetected(); close() }.keyboardShortcut(.defaultAction)
            } else {
                Button(L("Cancel"), role: .cancel) { close() }.keyboardShortcut(.cancelAction)
                Button(L("Add")) { m.add(); close() }.keyboardShortcut(.defaultAction).disabled(!m.canAdd)
            }
        }
    }

    @ViewBuilder private var result: some View {
        switch m.check {
        case .idle: EmptyView()
        case .checking(let s): CheckBox(tone: .busy, title: LF("Checking %@…", s), lines: [])
        case .failed(let title, let detail): CheckBox(tone: .bad, title: title, lines: [detail])
        case .ok(let info):
            if let c = info.trainConfig {
                CheckBox(tone: .ok, title: LF("%@ has .github/merge-train.json", info.slug),
                         lines: [LF("It appears in the list on its own; no need to add it. Labels: %1$@ / %2$@, title prefix %3$@", c.memberLabel, c.failedLabel, c.trainTitlePrefix)]
                            + (m.watched ? [] : [L("This repo is not watched yet; \"Done\" also starts watching it.")]))
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    CheckBox(tone: .info, title: LF("%@ has no .github/merge-train.json", info.slug),
                             lines: [L("WaitBoard only displays trains. If this repo uses other labels, enter them below; if it has no train yet, see \"How to adopt\".")]
                                + (m.listed ? [L("This repo is already in the train list.")] : []))
                    Form {
                        TextField(L("Boarding label"), text: $m.member)
                        TextField(L("Failed label"), text: $m.failedLabel)
                        TextField(L("Train PR title prefix"), text: $m.prefix)
                    }
                    .formStyle(.columns)
                }
            }
        }
    }
}

enum AdoptGuide {
    static let command = "/adopt-merge-train"
}

struct AdoptSheet: View {
    let repo: String
    let back: () -> Void
    @State private var copied = false

    var body: some View {
        SheetFrame(title: LF("Adopt a merge train in %@", repo),
                   subtitle: L("A merge train stacks several PRs into one train that runs CI once; when it is green they merge one by one and deploy once. A good fit for repos whose runners are often queued.")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("In a Claude Code session in this repo, enter:"))
                Text(AdoptGuide.command)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.14)))
                Text(L("It checks the prerequisites, adds the integrator script and config file, adjusts the CI conditions, asks before creating labels, and finally opens a PR.")).font(.callout).foregroundStyle(.secondary)
            }
        } buttons: {
            Button(copied ? L("Copied") : L("Copy command")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(AdoptGuide.command, forType: .string)
                copied = true
            }
            Button(L("Done")) { back() }.keyboardShortcut(.defaultAction)
        }
    }
}

// MARK: confirmations (snapshot stand-ins for the system alerts)

struct ConfirmCard: View {
    let title: String
    let message: String
    let confirm: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 30)).foregroundStyle(.orange)
            Text(title).font(.headline)
            Text(message).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(L("Cancel")) {}
                Button(confirm) {}.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 300)
    }
}
