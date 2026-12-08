import SwiftUI
import WaitBoardCore
import WaitBoardPhone

/// First run: mode, relay (scan), GitHub token, notification permission (design: Onboarding).
struct OnboardingView: View {
    @EnvironmentObject var env: AppEnv
    @EnvironmentObject var model: PhoneModel
    @State private var step = 0
    @State private var relayMode = true
    @State private var token = ""
    @State private var showPairing = false

    var body: some View {
        VStack(spacing: 0) {
            ProgressView(value: Double(step + 1), total: 4).padding(.horizontal).padding(.top)
            Group {
                switch step {
                case 0: mode
                case 1: relay
                case 2: github
                default: notifications
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .fullScreenCover(isPresented: $showPairing) { PairingFlow(isPresented: $showPairing) }
        .onChange(of: model.enrolled) { _, e in if e && step < 2 { step = 2 } }
        .onChange(of: model.pairing) { _, p in if case .confirm = p { showPairing = true } }
    }

    private func page<C: View>(_ title: String, _ subtitle: String, primary: String, action: @escaping () -> Void, secondary: (String, () -> Void)? = nil, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Spacer(minLength: 24)
            Text(title).font(.largeTitle.bold()); Text(subtitle).font(.body).foregroundStyle(.secondary)
            content()
            Spacer()
            Button(action: action) { Text(primary).frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("onboarding-primary")
            if let s = secondary { Button(s.0, action: s.1).frame(maxWidth: .infinity) }
        }.padding(24)
    }

    private func choice(_ title: String, _ sub: String, _ on: Bool, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            HStack { VStack(alignment: .leading, spacing: 3) { Text(title).font(.headline); Text(sub).font(.footnote).foregroundStyle(.secondary) }.foregroundStyle(.primary).multilineTextAlignment(.leading); Spacer(); if on { Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor) } }
                .padding().background(RoundedRectangle(cornerRadius: 12).strokeBorder(on ? Color.accentColor : Color(.separator), lineWidth: on ? 2 : 1))
        }.buttonStyle(.plain)
    }

    private var mode: some View {
        page(L("Welcome to WaitBoard"), L("Keep an eye on CI, PRs and merge trains."), primary: L("Continue"), action: { step = relayMode ? 1 : 2 }) {
            choice(L("Relay · sync with other devices"), L("Reads what your Mac or an agent fetched; push also arrives while the Mac sleeps."), relayMode) { relayMode = true }
            choice(L("Standalone · this iPhone only"), L("Queries only while the app is open, with no background push. Change it later in Settings."), !relayMode) { relayMode = false }
        }
    }

    private var relay: some View {
        page(L("Join a relay"), L("Scan the pairing QR shown by your Mac."), primary: L("Scan pairing QR"), action: { showPairing = true }, secondary: (L("Back"), { step = 0 })) {
            Text(L("Mac: Settings › Devices › Add device")).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var github: some View {
        page(L("Connect GitHub"), L("A fine-grained personal access token with read access to Actions, pull requests and runners."), primary: L("Continue"),
             action: { if !token.isEmpty { model.setToken(token) }; step = 3 }, secondary: (L("Later"), { step = 3 })) {
            SecureField(L("Token"), text: $token).textFieldStyle(.roundedBorder).textInputAutocapitalization(.never).autocorrectionDisabled()
            Text(L("It is stored in the keychain of this iPhone and sent only to api.github.com. Sign-in with GitHub comes later.")).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var notifications: some View {
        page(L("Turn on notifications"), L("Only what you care about."), primary: L("Allow notifications"),
             action: { Task { _ = await env.requestAuthorization(); env.finishOnboarding() } }, secondary: (L("Later"), { env.finishOnboarding() })) {
            VStack(alignment: .leading, spacing: 14) {
                kind("xmark.circle.fill", Tone.fail, L("CI failed"), L("Sound, delivered during quiet hours"))
                kind("exclamationmark.circle.fill", Tone.warn, L("Merge train stalled"), L("Over 20 minutes without activity"))
                kind("checkmark.circle.fill", Tone.pass, L("CI done"), L("Only the ones marked “Notify me when done”, silent"))
            }
        }
    }

    private func kind(_ icon: String, _ tone: Tone, _ t: String, _ s: String) -> some View {
        HStack(spacing: 12) { Image(systemName: icon).font(.title2).foregroundStyle(tone.color); VStack(alignment: .leading) { Text(t).font(.headline); Text(s).font(.footnote).foregroundStyle(.secondary) } }
    }
}
