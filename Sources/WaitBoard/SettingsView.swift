// Settings window: toolbar tabs 一般 / GitHub / 進階, each page a grouped Form.
// The add and manage flows are sheets (SettingsSheets.swift).
import AppKit
import SwiftUI
import WaitBoardCore
import WaitBoardHost

final class SettingsModel: ObservableObject {
    @Published var prefs: Prefs { didSet { if prefs != oldValue { onChange(prefs) } } }
    @Published var account = "…"
    @Published var notifyPermission: NotifyPermission = .unsupported
    let relay = RelayViewModel()

    var onChange: (Prefs) -> Void = { _ in }
    var sessionInfo: () -> (total: Int, running: Int, versions: [String]) = { (0, 0, []) }
    var usage: () -> (graphql: Int, rest: Int) = { (0, 0) }
    var repos: () -> [String] = { [] }
    var runnerCatalog: () -> [(org: String, archs: [String])] = { [] }
    var detectedTrains: () -> [String] = { [] }
    var queryNotifyPermission: (@escaping (NotifyPermission) -> Void) -> Void = { $0(.unsupported) }
    var openNotificationSettings: () -> Void = {}
    var clearHistoryData: () -> Void = {}
    var fetchRepoCandidates: () -> Result<[RepoCandidate], GitHubFailure> = { .success([]) }
    var probeRepo: (String) -> RepoProbeOutcome = { _ in .notFound }

    init(prefs: Prefs) { self.prefs = prefs }

    // MARK: notifications, history

    func refreshNotifyPermission() {
        queryNotifyPermission { p in DispatchQueue.main.async { self.notifyPermission = p } }
    }
    func clearHistory() { clearHistoryData() }

    // MARK: repos

    var repoEntries: [WatchedRepoEntry] { WatchedRepoList.entries(watched: repos(), extra: prefs.extraRepos) }
    func addRepo(_ slug: String) { prefs = WatchedRepoList.adding(slug, to: prefs) }
    func removeRepo(_ slug: String) { prefs = WatchedRepoList.removing(slug, from: prefs) }

    /// Orgs whose runners are fetched, i.e. the ones a newly added repo would not open a new lookup for
    var runnerOrgsWatched: Set<String> {
        Set(runnerCatalog().map(\.org).filter { !prefs.hiddenRunnerOrgs.contains($0) }.map { $0.lowercased() })
    }

    // MARK: trains

    var trainEntries: [TrainEntry] { TrainList.entries(detected: detectedTrains(), manual: prefs.trainRepos) }
    func addTrain(_ config: TrainConfig) {
        guard !TrainList.isListed(config.repo, detected: detectedTrains(), manual: prefs.trainRepos) else { return }
        prefs.trainRepos.append(config)
    }
    func removeTrain(_ repo: String) { prefs.trainRepos.removeAll { $0.id == repo.lowercased() } }

    func toggle(_ list: WritableKeyPath<Prefs, [String]>, _ item: String, shown: Bool) {
        prefs[keyPath: list].removeAll { $0 == item }
        if !shown { prefs[keyPath: list].append(item) }
    }

    func loadAccount() {
        DispatchQueue.global().async {
            let r = Shell.run("gh api user --jq .login", timeout: 6)
            DispatchQueue.main.async { self.account = r.status == 0 && !r.output.isEmpty ? r.output : L("Not logged in (run gh auth login)") }
        }
    }
}

enum SettingsTab: Int, CaseIterable {
    case general, github, devices, advanced

    static let width: CGFloat = 560

    var title: String {
        switch self {
        case .general: return L("General")
        case .github: return "GitHub"
        case .devices: return L("Devices")
        case .advanced: return L("Advanced")
        }
    }
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .github: return "chevron.left.forwardslash.chevron.right"
        case .devices: return "laptopcomputer.and.iphone"
        case .advanced: return "slider.horizontal.3"
        }
    }
    /// A grouped Form scrolls and has no height of its own: without a fixed one the window opens as a bare title bar.
    var height: CGFloat {
        switch self {
        case .general: return 840
        case .github: return 660
        case .devices: return 700
        case .advanced: return 610
        }
    }
    var slug: String {
        switch self {
        case .general: return "general"
        case .github: return "github"
        case .devices: return "devices"
        case .advanced: return "advanced"
        }
    }

    @ViewBuilder func page(_ model: SettingsModel) -> some View {
        switch self {
        case .general: GeneralPage(model: model)
        case .github: GitHubPage(model: model)
        case .devices: DevicesPage(model: model.relay)
        case .advanced: AdvancedPage(model: model)
        }
    }
}

final class SettingsWindow {
    static let shared = SettingsWindow()
    private(set) var window: NSWindow?
    private var tabs: NSTabViewController?
    var model: SettingsModel?

    func show() {
        guard let model else { return }
        if window == nil {
            let tabs = NSTabViewController()
            tabs.tabStyle = .toolbar
            tabs.transitionOptions = []
            for tab in SettingsTab.allCases {
                let host = NSHostingController(rootView: tab.page(model))
                host.sizingOptions = []
                host.title = tab.title
                host.preferredContentSize = NSSize(width: SettingsTab.width, height: tab.height)
                let item = NSTabViewItem(viewController: host)
                item.label = tab.title
                item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
                tabs.addTabViewItem(item)
            }
            let w = NSWindow(contentViewController: tabs)
            w.styleMask = [.titled, .closable]
            w.toolbarStyle = .preference
            w.isReleasedWhenClosed = false
            w.title = SettingsTab.general.title
            self.tabs = tabs
            window = w
        }
        model.loadAccount()
        model.refreshNotifyPermission()
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    /// For `--selftest`: visit every tab and report the window and content size and title of each.
    func visitTabs(then done: @escaping () -> Void) {
        guard let tabs, let window else { done(); return }
        func visit(_ i: Int) {
            guard i < SettingsTab.allCases.count else { done(); return }
            tabs.selectedTabViewItemIndex = i
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                let content = window.contentView?.frame.size ?? .zero
                print("settings tab=\(SettingsTab.allCases[i].title) windowTitle=\(window.title) window=\(Int(window.frame.width))x\(Int(window.frame.height)) content=\(Int(content.width))x\(Int(content.height))")
                if let dir = ProcessInfo.processInfo.environment["WB_SELFTEST_SHOTS"], let view = window.contentView {
                    SelfTestShot.write(view, to: dir + "/settings-\(SettingsTab.allCases[i].rawValue).png")
                }
                visit(i + 1)
            }
        }
        visit(0)
    }
}

/// `--selftest` with `WB_SELFTEST_SHOTS=<dir>`: a PNG of a view, drawn by the view itself (no screen recording permission involved).
enum SelfTestShot {
    static func write(_ view: NSView, to path: String) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: path))
        print("shot \(path)")
    }
}
