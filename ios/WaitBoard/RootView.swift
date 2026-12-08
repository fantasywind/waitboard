import SwiftUI
import WaitBoardCore
import WaitBoardPhone
import WaitBoardRelay

struct RootView: View {
    @EnvironmentObject var env: AppEnv
    @EnvironmentObject var model: PhoneModel

    var body: some View {
        if !env.onboarded {
            OnboardingView()
        } else {
            TabView(selection: $env.tab) {
                BoardView().tabItem { Label(L("Home"), systemImage: "house") }.tag(0)
                TrainListView().tabItem { Label(Copy.sectionTrain, systemImage: "list.bullet.indent") }.tag(1)
                RunnerListView().tabItem { Label(Copy.sectionRunner, systemImage: "server.rack") }.tag(2)
                DevicesView().tabItem { Label(L("Devices"), systemImage: "laptopcomputer.and.iphone") }.badge(model.missedRotation || !model.unconfirmed.isEmpty ? Text("!") : nil).tag(3)
                SettingsView().tabItem { Label(L("Settings"), systemImage: "slider.horizontal.3") }.tag(4)
            }
        }
    }
}

/// Section header text in the grouped lists.
struct Caption: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View { Text(text).font(.footnote).foregroundStyle(.secondary) }
}

struct InfoBanner: View {
    let tone: Tone
    let title: String
    let text: String
    var action: (title: String, run: () -> Void)?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(tone.color)
            Text(text).font(.footnote).foregroundStyle(.primary)
            if let a = action { Button(a.title, action: a.run).font(.subheadline.weight(.semibold)) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension DeviceKind {
    var icon: String { self == .mac ? "laptopcomputer" : self == .ios ? "iphone" : "server.rack" }
    var label: String {
        switch self { case .mac: "Mac"; case .ios: "iPhone"; case .agentVM: L("Agent (VM)"); case .agentCF: L("Agent (cloud)") }
    }
}

extension DeviceRole { var label: String { self == .owner ? L("Owner") : L("Agent") } }

extension Section where Parent == Text, Content: View, Footer: View {
    /// A titled section with a footer (SwiftUI has the pair only as header + footer views).
    init(_ title: String, @ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
        self.init(content: content, header: { Text(title) }, footer: footer)
    }
}
