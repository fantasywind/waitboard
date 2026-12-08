import SwiftUI
import WaitBoardCore
import WaitBoardPhone

struct SettingsView: View {
    @EnvironmentObject var model: PhoneModel
    @EnvironmentObject var env: AppEnv
    @State private var token = ""
    @State private var newRepo = ""
    @State private var leaving = false

    var body: some View {
        NavigationStack {
            Form {
                Section(L("Mode")) {
                    LabeledContent(L("Mode"), value: model.enrolled ? L("Relay · sync with other devices") : L("Standalone · this iPhone only"))
                } footer: { Caption(model.enrolled ? L("The poller is chosen among your devices. While the app is in the background it does not query; a Mac or an agent takes over.") : L("Queries GitHub only while the app is open, with no background push. Join a relay under Devices.")) }
                if model.enrolled {
                    Section(L("Relay")) {
                        LabeledContent(L("Address"), value: model.relayHost)
                        Toggle(L("Poll GitHub from this device"), isOn: $model.pollHere).onChange(of: model.pollHere) { _, _ in model.savePrefs() }
                        Picker(L("Send notifications to"), selection: $model.notifyOn) { Text(L("The device in use")).tag(NotifyOn.activeDevice); Text(L("All devices")).tag(NotifyOn.allDevices) }
                            .onChange(of: model.notifyOn) { _, _ in model.savePrefs() }
                    } footer: { Caption(L("The app does not query in the background; a Mac or an agent takes over.")) }
                } else {
                    Section(L("Watched repos")) {
                        ForEach(model.extraRepos, id: \.self) { Text($0) }.onDelete { model.extraRepos.remove(atOffsets: $0); model.savePrefs() }
                        HStack {
                            TextField("owner/name", text: $newRepo).textInputAutocapitalization(.never).autocorrectionDisabled()
                            Button(L("Add")) { let r = newRepo.trimmingCharacters(in: .whitespaces); if r.contains("/"), !model.extraRepos.contains(r) { model.extraRepos.append(r); model.savePrefs() }; newRepo = "" }
                                .disabled(!newRepo.contains("/"))
                        }
                    }
                }
                Section("GitHub") {
                    LabeledContent(L("Account"), value: model.githubLogin ?? (model.hasToken ? (model.tokenChecking ? L("Checking…") : L("Token saved")) : L("Not signed in")))
                    if let q = model.board?.quota {
                        LabeledContent(L("Usage this hour"), value: LF("WaitBoard %@ · %@ left", "\(q.usedThisHour)", "\(q.percentLeft)%")).accessibilityIdentifier("quota-line")
                    }
                    SecureField(L("Fine-grained personal access token"), text: $token).textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("token-field")
                    Button(model.hasToken ? L("Replace token") : L("Save token")) { model.setToken(token); token = "" }.disabled(token.isEmpty)
                    if model.hasToken { Button(L("Remove token"), role: .destructive) { model.setToken("") } }
                } footer: { Caption(L("Read-only access to Actions, pull requests and runners is enough. Sign-in with GitHub (device flow) comes later.")) }
                Section(L("Notifications")) {
                    LabeledContent(L("System permission"), value: env.notifyAuthorized ? L("Allowed") : L("Not allowed"))
                    if !env.notifyAuthorized { Button(L("Allow notifications")) { Task { _ = await env.requestAuthorization() } } }
                    kindToggle(L("CI failed"), L("Sound; delivered during quiet hours"), $model.devicePrefs.notifyCIFailed)
                    kindToggle(L("Merge train stalled"), L("Over 20 minutes without activity"), $model.devicePrefs.notifyTrainStall)
                    kindToggle(L("CI done"), L("Only the ones marked “Notify me when done”, silent"), $model.devicePrefs.notifyCIDone)
                    kindToggle(L("Runner queue"), L("A queue longer than the threshold"), $model.devicePrefs.notifyRunnerQueue)
                }
                Section(L("Appearance")) {
                    Picker(L("Appearance"), selection: Binding(get: { env.appearance }, set: { env.appearanceRaw = $0.rawValue })) {
                        Text(L("System")).tag(Appearance.system); Text(L("Light")).tag(Appearance.light); Text(L("Dark")).tag(Appearance.dark)
                    }.pickerStyle(.segmented)
                }
                if model.enrolled { Section { Button(L("Leave the relay"), role: .destructive) { leaving = true } } }
                Section { Text("WaitBoard \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")").font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity) }.listRowBackground(Color.clear)
            }
            .navigationTitle(L("Settings"))
            .confirmationDialog(L("Leave the relay?"), isPresented: $leaving, titleVisibility: .visible) { Button(L("Leave the relay"), role: .destructive) { model.leaveRelay() } } message: { Text(L("This device forgets its keys and the other devices stop trusting it.")) }
        }
    }

    private func kindToggle(_ title: String, _ sub: String, _ b: Binding<Bool>) -> some View {
        Toggle(isOn: b.animation()) { VStack(alignment: .leading) { Text(title); Text(sub).font(.caption).foregroundStyle(.secondary) } }.onChange(of: b.wrappedValue) { _, _ in model.savePrefs() }
    }
}
