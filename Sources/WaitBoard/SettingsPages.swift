// The three settings pages.
import AppKit
import ServiceManagement
import SwiftUI
import WaitBoardCore

private extension View {
    func settingsPage(_ tab: SettingsTab) -> some View {
        formStyle(.grouped).frame(width: SettingsTab.width, height: tab.height)
    }
    func caption() -> some View { font(.caption).foregroundStyle(.secondary) }
}

/// A row with a title, a smaller line under it and a control on the right.
private struct DetailRow<Control: View>: View {
    let title: String
    let detail: String
    @ViewBuilder var control: () -> Control
    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).caption().fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            control()
        }
    }
}

// MARK: 一般

/// Start-up, notifications and the quiet hours on one page (the former 通知 tab was merged in once the waiting-for-you settings left).
struct GeneralPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                Toggle(L("Open at login"), isOn: Binding(get: { SMAppService.mainApp.status == .enabled }, set: { on in
                    if on { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
                    model.objectWillChange.send()
                })).disabled(!isBundled)
            }
            Section(L("WaitBoard notifications")) {
                LabeledContent(L("System permission")) {
                    HStack(spacing: 8) {
                        Circle().fill(permission.color).frame(width: 8, height: 8)
                        Text(permission.text)
                        Button(L("Open System Settings…")) { model.openNotificationSettings() }.disabled(model.notifyPermission == .unsupported)
                    }
                }
                Text(L("Banner style and sound are set in System Settings › Notifications.")).caption()
            }
            Section(L("What to notify about")) {
                Toggle(L("CI failed"), isOn: $model.prefs.notifyCIFailed)
                Toggle(L("CI finished"), isOn: $model.prefs.notifyCIDone)
                if model.prefs.notifyCIDone {
                    Picker(L("Scope"), selection: $model.prefs.ciScope) {
                        Text(L("All CI")).tag(CIScope.all)
                        Text(L("Only the ones I marked \"Notify me when done\"")).tag(CIScope.marked)
                    }
                    .padding(.leading, 20)
                }
                Toggle(L("Runner queue too long"), isOn: $model.prefs.notifyRunnerQueue)
                if model.prefs.notifyRunnerQueue {
                    Stepper(LF("More than %d min", model.prefs.runnerQueueMinutes), value: $model.prefs.runnerQueueMinutes, in: 5...240, step: 5)
                        .padding(.leading, 20)
                }
            }
            Section(L("Notify Claude sessions")) {
                Toggle(L("Send results to the session that pushed the PR"), isOn: $model.prefs.notifySessions)
                if model.prefs.notifySessions {
                    Picker(L("Which results"), selection: $model.prefs.sessionNotifyScope) {
                        Text(L("Only failures and removals")).tag(SessionNotifyScope.failuresOnly)
                        Text(L("Also CI passed")).tag(SessionNotifyScope.all)
                    }
                    .padding(.leading, 20)
                    let info = model.sessionNotifyInfo()
                    LabeledContent(L("claude")) { Text(info.path ?? L("Not found: install Claude Code or add it to PATH")).foregroundStyle(info.path == nil ? .red : .secondary).textSelection(.enabled) }
                        .padding(.leading, 20)
                    LabeledContent(L("Last send")) { Text(info.last).foregroundStyle(.secondary) }
                        .padding(.leading, 20)
                }
                Text(L("A message goes to the local Claude Code session that opened the PR, through the claude command on this Mac. It uses a little Haiku usage.")).caption()
            }
            Section(L("Quiet hours")) {
                Toggle(L("Every day"), isOn: Binding(
                    get: { model.prefs.quietStartMinute != nil },
                    set: { on in
                        model.prefs.quietStartMinute = on ? 22 * 60 : nil
                        model.prefs.quietEndMinute = on ? 7 * 60 : nil
                    }))
                if model.prefs.quietStartMinute != nil {
                    DatePicker(L("From"), selection: minuteBinding(\.quietStartMinute), displayedComponents: .hourAndMinute)
                    DatePicker(L("To"), selection: minuteBinding(\.quietEndMinute), displayedComponents: .hourAndMinute)
                }
                Text(L("During quiet hours only \"CI failed\" gets through. macOS Focus applies separately.")).caption()
            }
        }
        .settingsPage(.general)
        .onAppear { model.refreshNotifyPermission() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refreshNotifyPermission() }
    }

    private var permission: (text: String, color: Color) {
        switch model.notifyPermission {
        case .allowed: return (L("Allowed"), .green)
        case .denied: return (L("Denied"), .red)
        case .notDetermined: return (L("Not asked yet"), .orange)
        case .unsupported: return (L("Notifications need the .app build"), .gray)
        }
    }

    private func minuteBinding(_ kp: WritableKeyPath<Prefs, Int?>) -> Binding<Date> {
        Binding(
            get: {
                let m = model.prefs[keyPath: kp] ?? 0
                return Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
            },
            set: { d in
                let c = Calendar.current.dateComponents([.hour, .minute], from: d)
                model.prefs[keyPath: kp] = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            })
    }
}


// MARK: GitHub

/// A list with a +/- bar under it, in the style of a macOS settings list.
struct SelectableList: View {
    struct Row: Identifiable { let id: String; let title: String; let tag: String }
    let rows: [Row]
    @Binding var selection: String?
    let canRemove: Bool
    let removeHelp: String?
    let onAdd: () -> Void
    let onRemove: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(rows) { row in
                        HStack {
                            Text(row.title)
                            Spacer()
                            Text(row.tag).foregroundStyle(.secondary).font(.callout)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(selection == row.id ? Color.accentColor.opacity(0.22) : .clear)
                        .contentShape(Rectangle())
                        .onTapGesture { selection = row.id }
                    }
                }
            }
            .frame(height: min(CGFloat(max(rows.count, 1)) * 28, 140))
            Divider()
            HStack(spacing: 0) {
                Button(action: onAdd) { Image(systemName: "plus").frame(width: 24, height: 20) }.help(L("Add"))
                Divider().frame(height: 14)
                Button(action: onRemove) { Image(systemName: "minus").frame(width: 24, height: 20) }
                    .disabled(!canRemove)
                    .help(removeHelp ?? L("Remove"))
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 2).padding(.vertical, 2)
        }
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.35)))
    }
}

struct GitHubPage: View {
    @ObservedObject var model: SettingsModel
    @State private var selection: String?
    @State private var showAdd = false
    @State private var confirmRemove: WatchedRepoEntry?

    var body: some View {
        let entries = model.repoEntries
        let selected = entries.first { $0.id == selection }
        Form {
            Section(L("Account")) {
                LabeledContent("GitHub", value: LF("%@ · uses your gh login", model.account))
            }
            Section(L("Watched repos")) {
                SelectableList(rows: entries.map { .init(id: $0.id, title: $0.slug, tag: $0.origin == .auto ? L("Automatic · has a session") : L("Added by hand")) },
                               selection: $selection, canRemove: selected != nil, removeHelp: nil,
                               onAdd: { showAdd = true },
                               onRemove: { if let s = selected { remove(s) } })
                Text(L("Repos with a session are added automatically; once removed they are not added back.")).caption()
            }
            Section("Runner") {
                ForEach(model.runnerCatalog(), id: \.org) { entry in
                    let orgShown = !model.prefs.hiddenRunnerOrgs.contains(entry.org)
                    Toggle(entry.org, isOn: Binding(get: { orgShown }, set: { model.toggle(\.hiddenRunnerOrgs, entry.org, shown: $0) }))
                    if entry.archs.isEmpty {
                        Text(L("No self-hosted runners")).caption().padding(.leading, 20)
                    } else if orgShown {
                        HStack(spacing: 16) {
                            ForEach(entry.archs, id: \.self) { arch in
                                Toggle(arch, isOn: Binding(get: { !model.prefs.isRunnerArchHidden(org: entry.org, arch: arch) },
                                                           set: { model.prefs.setRunnerArch(org: entry.org, arch: arch, shown: $0) }))
                                    .toggleStyle(.checkbox)
                            }
                            Spacer()
                        }
                        .padding(.leading, 20)
                    }
                }
                Text(L("Unchecking an organization stops querying it. Unchecking an architecture still queries it but hides it.")).caption()
            }
        }
        .settingsPage(.github)
        .sheet(isPresented: $showAdd) { AddRepoSheet(model: model) { showAdd = false } }
        .alert(LF("Remove %@?", confirmRemove?.slug ?? ""), isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } })) {
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Remove"), role: .destructive) { if let c = confirmRemove { model.removeRepo(c.slug); selection = nil } }
        } message: {
            Text(RemoveRepoConfirm.message)
        }
    }

    private func remove(_ entry: WatchedRepoEntry) {
        if entry.origin == .auto { confirmRemove = entry } else { model.removeRepo(entry.slug); selection = nil }
    }
}

enum RemoveRepoConfirm {
    static let message = L("This repo was added automatically because of a session. Once removed it is not added back, and its CI and runners are no longer shown; add it again later with +.")
}

// MARK: 進階

struct AdvancedPage: View {
    @ObservedObject var model: SettingsModel
    @State private var selection: String?
    @State private var showAdd = false
    @State private var confirmClear = false

    var body: some View {
        let info = model.sessionInfo()
        let usage = model.usage()
        let entries = model.trainEntries
        let selected = entries.first { $0.id == selection }
        Form {
            Section(L("Refresh rate")) {
                Picker(L("While CI is running"), selection: $model.prefs.activePollSeconds) {
                    ForEach([15, 30, 60], id: \.self) { Text(LF("Every %d sec", $0)).tag($0) }
                }
                Picker(L("While only queued or idle"), selection: $model.prefs.idlePollSeconds) {
                    ForEach([60, 120, 300], id: \.self) { Text($0 < 120 ? LF("Every %d sec", $0) : LF("Every %d min", $0 / 60)).tag($0) }
                }
                DetailRow(title: L("API usage this hour"), detail: L("Session state files refresh on every change and are not counted")) {
                    Text("\(usage.graphql + usage.rest) / 700").monospacedDigit()
                }
            }
            Section(L("Merge train")) {
                SelectableList(rows: entries.map { .init(id: $0.id, title: $0.repo, tag: $0.origin == .detected ? L("Detected from .github/merge-train.json") : L("Added by hand")) },
                               selection: $selection, canRemove: selected?.removable ?? false,
                               removeHelp: selected.map { $0.removable ? L("Remove") : L("A repo detected from its config file cannot be removed; delete .github/merge-train.json in the repo and it goes away") },
                               onAdd: { showAdd = true },
                               onRemove: { if let s = selected, s.removable { model.removeTrain(s.repo); selection = nil } })
                Text(L("A repo with .github/merge-train.json appears on its own, with the labels from that file; repos added by hand use the default labels. See merge-train/ADOPTING.md to adopt it.")).caption()
            }
            Section(L("Data")) {
                Picker(L("Keep history for"), selection: $model.prefs.historyDays) {
                    ForEach([7, 30, 90], id: \.self) { Text(LF("%d days", $0)).tag($0) }
                }
                HStack {
                    Spacer()
                    Button(L("Clear history…")) { confirmClear = true }
                }
                LabeledContent(L("Session source"), value: "~/.claude/jobs · " + (info.versions.last.map { LF("Claude Code %@ compatible", $0) } ?? L("no session read yet")))
                Text(L("History is only used to estimate queue and run times. It stays on this Mac and is never uploaded.")).caption()
            }
        }
        .settingsPage(.advanced)
        .sheet(isPresented: $showAdd) { AddTrainSheet(model: model) { showAdd = false } }
        .alert(L("Clear history?"), isPresented: $confirmClear) {
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Clear"), role: .destructive) { model.clearHistory() }
        } message: {
            Text(ClearHistoryConfirm.message)
        }
    }
}

enum ClearHistoryConfirm {
    static let message = L("Only the data used to estimate queue and run times is cleared. Estimates are less accurate until it builds up again. This cannot be undone.")
}
