// `--snapshot --demo`: the three settings pages and every sheet / confirmation, with demo data.
import SwiftUI
import WaitBoardCore

enum SettingsSnapshots {
    static func demoModel() -> SettingsModel {
        var prefs = Prefs()
        prefs.extraRepos = ["globex/portal"]
        prefs.quietStartMinute = 22 * 60
        prefs.quietEndMinute = 7 * 60
        let m = SettingsModel(prefs: prefs)
        m.account = "demo-user"
        m.notifyPermission = .allowed
        m.sessionInfo = { (43, 9, ["2.1.334"]) }
        m.usage = { (212, 100) }
        m.repos = { ["acme/widget", "acme/gadget", "globex/portal", "initech/pipeline"] }
        m.runnerCatalog = { [("acme", ["ARM64", "x64"]), ("globex", ["Linux x64", "x64"]), ("initech", [])] }
        m.detectedTrains = { ["acme/widget"] }
        return m
    }

    static let candidates: [RepoCandidate] = {
        let now = Date()
        return [("acme/sprocket", -7200), ("globex/portal-mobile", -100_000), ("acme/gizmo", -3 * 86400), ("globex/atlas", -5 * 86400)]
            .map { RepoCandidate(slug: $0.0, pushedAt: now.addingTimeInterval(TimeInterval($0.1))) }
    }()

    static func info(_ slug: String, config: TrainConfig? = nil) -> RepoProbeInfo {
        RepoProbeInfo(slug: slug, defaultBranch: "main", canPush: true, trainConfig: config)
    }

    /// A sheet drawn the way it floats over a window.
    static func card<V: View>(_ v: V) -> some View {
        v.background(Color(nsColor: .windowBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.4)))
    }

    static func render(dark: Bool, _ emit: (String, AnyView) -> Void) {
        let sm = demoModel()
        let bg = Color(nsColor: .windowBackgroundColor)
        for tab in SettingsTab.allCases {
            emit("settings-\(tab.rawValue + 1)-\(tab.slug)", AnyView(tab.page(sm).background(bg)))
        }
        let denied = demoModel()
        denied.notifyPermission = .denied
        emit("settings-1-general-notifications-denied", AnyView(GeneralPage(model: denied).background(bg)))

        // add a watched repo
        let pick = AddRepoModel(settings: sm)
        pick.candidates = candidates
        emit("sheet-add-repo-1-pick", AnyView(card(AddRepoSheet(prepared: pick))))
        let checked = AddRepoModel(settings: sm)
        checked.candidates = candidates
        checked.seed(query: "acme/sprocket", check: .ok(info("acme/sprocket")))
        emit("sheet-add-repo-2-checked", AnyView(card(AddRepoSheet(prepared: checked))))
        let bad = AddRepoModel(settings: sm)
        bad.candidates = candidates
        bad.seed(query: "globex/nope", check: .checking("globex/nope"))
        bad.apply(.notFound, slug: "globex/nope")
        emit("sheet-add-repo-3-unreadable", AnyView(card(AddRepoSheet(prepared: bad))))
        emit("confirm-remove-auto-repo", AnyView(card(ConfirmCard(title: LF("Remove %@?", "acme/widget"), message: RemoveRepoConfirm.message, confirm: L("Remove")))))

        // add a merge train repo
        let withConfig = AddTrainModel(settings: sm)
        withConfig.choice = "acme/gadget"
        withConfig.seed(.ok(info("acme/gadget", config: TrainConfig(repo: "acme/gadget"))))
        emit("sheet-add-train-1-has-config", AnyView(card(AddTrainSheet(prepared: withConfig))))
        let noConfig = AddTrainModel(settings: sm)
        noConfig.choice = AddTrainModel.other
        noConfig.otherSlug = "globex/atlas"
        noConfig.seed(.ok(info("globex/atlas")))
        emit("sheet-add-train-2-no-config", AnyView(card(AddTrainSheet(prepared: noConfig))))
        emit("sheet-add-train-3-adopt", AnyView(card(AdoptSheet(repo: "globex/atlas", back: {}))))

        // clear history
        emit("confirm-clear-history", AnyView(card(ConfirmCard(title: L("Clear history?"), message: ClearHistoryConfirm.message, confirm: L("Clear")))))
    }
}
