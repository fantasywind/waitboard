// Settings › Devices (relay DESIGN 12.1): this Mac only, or sync with other devices through a relay.
import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import WaitBoardCore
import WaitBoardRelay

private func qrImage(_ text: String) -> NSImage? {
    let f = CIFilter.qrCodeGenerator()
    f.message = Data(text.utf8)
    f.correctionLevel = "M"
    guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 6, y: 6)) else { return nil }
    let rep = NSCIImageRep(ciImage: out)
    let img = NSImage(size: rep.size)
    img.addRepresentation(rep)
    return img
}

struct DevicesPage: View {
    @ObservedObject var model: RelayViewModel
    @State private var url = ""
    @State private var secret = ""
    @State private var link = ""
    @State private var name = ""
    @State private var mode = 0
    @State private var confirmLeave = false
    @State private var revokeTarget: RelayDeviceRow?
    @State private var confirmTarget: RelayDeviceRow?
    @State private var showCloudSheet = false
    @State private var confirmCloudDisable = false

    var body: some View {
        Form {
            if model.agentUnavailable { agentDownSection } else if !model.configured { setupSections } else { configuredSections }
            if let e = model.error {
                Section { Text(e).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            }
        }
        .formStyle(.grouped).frame(width: SettingsTab.width, height: SettingsTab.devices.height)
        .alert(L("Leave the relay?"), isPresented: $confirmLeave) {
            Button(L("Leave relay"), role: .destructive) { model.leave() }
            Button(L("Cancel"), role: .cancel) {}
        } message: { Text(L("This Mac is removed from the relay, its keys are deleted and it goes back to polling on its own.")) }
        .alert(L("Confirm this revocation?"), isPresented: Binding(get: { confirmTarget != nil }, set: { if !$0 { confirmTarget = nil } }), presenting: confirmTarget) { d in
            Button(L("Confirm revocation"), role: .destructive) { model.confirmRevocation(d.id) }
            Button(L("Cancel"), role: .cancel) {}
        } message: { d in
            Text(d.dependents.isEmpty ? L("It loses access to the relay for good and a new vault key is made without it. Devices added through it lose access too.")
                 : LF("It loses access to the relay and a new vault key is made without it. These devices were added through it and lose access too: %@", d.dependents.joined(separator: ", ")))
        }
        .sheet(isPresented: $showCloudSheet) { CloudAgentEnableSheet(model: model, isPresented: $showCloudSheet) }
        .alert(L("Turn off the cloud agent?"), isPresented: $confirmCloudDisable) {
            Button(L("Turn off"), role: .destructive) { model.disableCloudAgent() }
            Button(L("Cancel"), role: .cancel) {}
        } message: { Text(L("The agent's keys and GitHub token are deleted from your relay, the agent is revoked and a new vault key is made without it.")) }
        .alert(L("Revoke this device?"), isPresented: Binding(get: { revokeTarget != nil }, set: { if !$0 { revokeTarget = nil } }), presenting: revokeTarget) { d in
            Button(L("Revoke"), role: .destructive) { model.revoke(d.id) }
            Button(L("Cancel"), role: .cancel) {}
        } message: { d in
            Text(d.dependents.isEmpty ? L("It loses access to the relay and a new vault key is made without it.")
                 : LF("It loses access to the relay and a new vault key is made without it. These devices were added through it and lose access too: %@", d.dependents.joined(separator: ", ")))
        }
    }

    /// The relay keys live in the background service. Nothing is offered here that could make a second identity. A service that answers but waits (its Keychain is locked) is
    /// not "not running": the page says what the service says and offers no restart, which would change nothing.
    @ViewBuilder private var agentDownSection: some View {
        Section {
            if let reason = model.agentWaitingReason {
                Label(L("The background service is waiting."), systemImage: "hourglass").foregroundStyle(.orange)
                Text(L(reason)).font(.caption).foregroundStyle(.secondary)
            } else {
                Label(L("The background service is not running."), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(L("This Mac's relay keys are held by the background service (waitboard-agent), so the relay is paused until it runs again. WaitBoard keeps checking.")).font(.caption).foregroundStyle(.secondary)
                Button(L("Restart background service")) { model.restartAgent() }
            }
        }
    }

    @ViewBuilder private var setupSections: some View {
        Section {
            Picker(L("Mode"), selection: .constant(0)) { Text(L("This Mac only")).tag(0); Text(L("Sync with other devices")).tag(1) }.disabled(true)
            Text(L("WaitBoard works on its own. To follow CI from your iPhone or a server, set up a relay or join one.")).font(.caption).foregroundStyle(.secondary)
        }
        Section {
            Picker("", selection: $mode) { Text(L("Set up a relay")).tag(0); Text(L("Join with a pairing link")).tag(1) }.pickerStyle(.segmented).labelsHidden()
            TextField(L("Device name"), text: $name, prompt: Text(Host.current().localizedName ?? "Mac"))
            if mode == 0 {
                TextField(L("Relay URL"), text: $url, prompt: Text("https://relay.example.com"))
                SecureField(L("Setup secret"), text: $secret)
                Button(L("Set up")) { model.setUp(url, secret, name) }.disabled(url.isEmpty || secret.isEmpty || model.busy)
            } else {
                TextField(L("Pairing link"), text: $link, prompt: Text("waitboard://pair?…"))
                Button(L("Join")) { model.join(link, name) }.disabled(link.isEmpty || model.busy)
                Text(L("Ask an owner device to show a pairing link, then approve this Mac there.")).font(.caption).foregroundStyle(.secondary)
            }
            if model.busy { ProgressView().controlSize(.small) }
        }
    }

    @ViewBuilder private var configuredSections: some View {
        Section {
            Toggle(L("Sync with other devices"), isOn: Binding(get: { model.syncing }, set: { model.setSyncing($0) }))
            Text(model.statusLine).font(.caption).foregroundStyle(.secondary)
            if model.managedByAgent { Text(L("Runs in the background service (waitboard-agent). It keeps going when WaitBoard is quit.")).font(.caption).foregroundStyle(.secondary) }
        }
        Section(L("Devices")) {
            ForEach(model.devices) { d in
                HStack {
                    VStack(alignment: .leading) {
                        Text(d.name + (d.isSelf ? " (\(L("this Mac")))" : ""))
                        Text("\(d.kind) · \(d.state)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if d.canRevoke { Button(L("Revoke"), role: .destructive) { revokeTarget = d }.disabled(model.busy) }
                }
            }
            if model.devices.isEmpty { Text(L("No devices yet")).foregroundStyle(.secondary) }
            if model.missedRotation { Label(L("Missed a key update. Pair this device again."), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout) }
            LabeledContent(L("Vault key"), value: model.vaultLine).font(.caption).textSelection(.enabled)
            Text(L("Compare the code on each device. A different code means one of them was not told about a revocation.")).font(.caption).foregroundStyle(.secondary)
        }
        if !model.unconfirmed.isEmpty {
            Section(L("Not confirmed")) {
                ForEach(model.unconfirmed) { d in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(d.name)
                            Text("\(d.kind) · " + L("The relay reports this device as revoked. Not confirmed.")).font(.caption).foregroundStyle(.orange)
                        }
                        Spacer()
                        Button(L("Confirm revocation"), role: .destructive) { confirmTarget = d }.disabled(model.busy)
                    }
                }
                Text(L("The relay says these devices are revoked, but nothing signed by them or by an owner backs it. They are not trusted for now. Confirm only if you know they should be removed.")).font(.caption).foregroundStyle(.secondary)
            }
        }
        if model.isOwner { addDeviceSection }
        if model.isOwner, let cloud = model.cloud { cloudAgentSection(cloud) }
        Section {
            Toggle(L("Poll GitHub from this device"), isOn: Binding(get: { model.pollHere }, set: { model.pollHere = $0; model.setPollHere($0) }))
            Picker(L("Notify on"), selection: Binding(get: { model.notifyOn }, set: { model.notifyOn = $0; model.setNotifyOn($0) })) {
                Text(L("The device you are using")).tag(NotifyOn.activeDevice)
                Text(L("All devices")).tag(NotifyOn.allDevices)
            }
        }
        Section { Button(L("Leave relay"), role: .destructive) { confirmLeave = true } }
    }

    @ViewBuilder private func cloudAgentSection(_ cloud: CloudAgentRow) -> some View {
        Section(L("Cloud agent")) {
            if !cloud.offered {
                Text(L("This relay does not run a cloud agent.")).font(.caption).foregroundStyle(.secondary)
            } else if cloud.enabled {
                LabeledContent(L("Status"), value: cloud.stateText).foregroundStyle(cloud.failed ? Color.red : Color.primary)
                Button(L("Turn off cloud agent"), role: .destructive) { confirmCloudDisable = true }.disabled(model.busy)
            } else {
                Text(L("A Cloudflare Durable Object of your relay polls GitHub for you while no device does.")).font(.caption).foregroundStyle(.secondary)
                Button(L("Turn on cloud agent…")) { showCloudSheet = true }.disabled(model.busy)
            }
        }
    }

    @ViewBuilder private var addDeviceSection: some View {
        Section(L("Add device")) {
            if let l = model.pairingLink {
                if let img = qrImage(l) { Image(nsImage: img).interpolation(.none).resizable().frame(width: 180, height: 180).frame(maxWidth: .infinity) }
                HStack {
                    Text(l).font(.system(.caption, design: .monospaced)).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    Button(L("Copy")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(l, forType: .string) }
                }
                LabeledContent(L("Fingerprint"), value: model.pairingFingerprint)
                if let end = model.pairingExpires {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        let left = max(0, Int(end.timeIntervalSince(ctx.date)))
                        Text(String(format: "%d:%02d", left / 60, left % 60)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let c = model.pendingClaim {
                    Text(LF("Add '%1$@'? Kind: %2$@. Fingerprint: %3$@", c.name, c.kind, c.fingerprint))
                    HStack { Button(L("Add")) { model.approvePairing(c.fingerprint) }; Button(L("Reject"), role: .cancel) { model.rejectPairing() } }
                } else {
                    Button(L("Cancel"), role: .cancel) { model.cancelPairing() }
                }
            } else {
                Button(L("Add device")) { model.startPairing() }
            }
        }
    }
}

/// The trust statement (DESIGN 8.3, verbatim), its confirmation and the GitHub token. The token lives in this view's state until it is handed over, and is cleared first.
struct CloudAgentEnableSheet: View {
    @ObservedObject var model: RelayViewModel
    @Binding var isPresented: Bool
    @State private var accepted = false
    @State private var token = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Turn on the cloud agent")).font(.headline)
            // the whole statement, no scrolling: nothing of it can sit below the fold when the user accepts
            Text(L(CloudAgentTrust.statement)).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                .padding(10).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
            Toggle(L("I have read this and accept it"), isOn: $accepted)
            SecureField(L("GitHub token (fine-grained, read-only)"), text: $token).disabled(!accepted)
            Text(L("Paste a new token made for this. WaitBoard does not reuse the one from gh, and does not keep this one on this Mac.")).font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(L("Cancel"), role: .cancel) { token = ""; isPresented = false }
                Button(L("Turn on")) {
                    let t = token
                    token = ""
                    isPresented = false
                    model.enableCloudAgent(t)
                }
                .keyboardShortcut(.defaultAction).disabled(!accepted || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.busy)
            }
        }
        .padding(20).frame(width: 460)
        .onDisappear { token = "" }
    }
}
