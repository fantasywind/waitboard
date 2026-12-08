import SwiftUI
import WaitBoardCore
import WaitBoardPhone
import WaitBoardRelay

struct DevicesView: View {
    @EnvironmentObject var model: PhoneModel
    @EnvironmentObject var env: AppEnv
    @State private var selected: PhoneDeviceRow?
    @State private var confirming: PhoneDeviceRow?
    @State private var showScanner = false

    var body: some View {
        NavigationStack {
            List {
                if !model.enrolled { standalone } else { relay }
            }
            .navigationTitle(L("Devices"))
            .sheet(item: $selected) { DeviceSheet(row: $0) }
            .sheet(item: $confirming) { ConfirmRevocationSheet(row: $0) }
            .fullScreenCover(isPresented: $showScanner) { PairingFlow(isPresented: $showScanner) }
            .onChange(of: model.pairing) { _, p in if case .confirm = p { showScanner = true } }
        }
    }

    private var standalone: some View {
        Section {
            VStack(spacing: 12) {
                Image(systemName: "iphone").font(.largeTitle).foregroundStyle(.secondary)
                Text(L("Standalone")).font(.headline)
                Text(L("Only this iPhone, and it queries GitHub only while the app is open. Join a relay to sync with your Mac and agents; push keeps working while the Mac sleeps.")).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button(L("Scan pairing QR")) { showScanner = true }.buttonStyle(.borderedProminent)
            }.frame(maxWidth: .infinity).padding(.vertical, 8)
        } footer: { Caption(L("The relay is created on the Mac: show the pairing QR in Settings › Devices.")) }
    }

    @ViewBuilder private var relay: some View {
        if model.missedRotation {
            Section { InfoBanner(tone: .fail, title: L("Missed a key update, pair again"), text: L("This device stopped at an older vault key. It cannot read new data until it is paired again."), action: (L("Pair again"), { model.leaveRelay() })) }
        }
        if let e = model.error { Section { InfoBanner(tone: .fail, title: L("Something went wrong"), text: e) } }
        Section(L("Devices")) {
            ForEach(model.devices) { d in
                Button { selected = d } label: {
                    HStack(spacing: 12) {
                        Image(systemName: d.kind.icon).frame(width: 36, height: 36).background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.name + (d.isSelf ? " (" + L("this device") + ")" : "")).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                            Text("\(d.kind.label) · \(d.role.label)" + (d.verified ? "" : " · " + L("Not verified"))).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(); Text(d.state).font(.caption).foregroundStyle(d.state == L("Polling") ? Tone.pass.color : .secondary)
                    }
                }
            }
        } footer: { Caption(L("The poller is chosen automatically: a device that is plugged in and in use goes first.")) }
        if !model.unconfirmed.isEmpty {
            Section(L("Not confirmed")) {
                ForEach(model.unconfirmed) { d in
                    VStack(alignment: .leading, spacing: 6) {
                        Label(L("The relay reports it revoked, with no proof"), systemImage: "exclamationmark.triangle.fill").font(.subheadline.weight(.semibold)).foregroundStyle(Tone.warn.color)
                        Text(d.name).font(.subheadline)
                        Text(L("No record signed by the device itself or by an owner backs this, so it is not trusted for now. Confirm only if you know it should be removed; until then no device can be added.")).font(.footnote).foregroundStyle(.secondary)
                        Button(L("Confirm revocation…")) { confirming = d }
                    }
                }
            }
        }
        if let v = model.vault {
            Section(L("Vault key")) {
                LabeledContent(L("Epoch"), value: LF("Epoch %d", Int(v.epoch)))
                LabeledContent(L("Issued by"), value: v.issuer ?? L("unknown"))
                LabeledContent(L("Check code"), value: v.code).monospacedDigit()
            } footer: { Caption(L("The check code should be the same on every device; a different one means a device missed a revocation.")) }
        }
    }
}

struct DeviceSheet: View {
    @EnvironmentObject var model: PhoneModel
    @Environment(\.dismiss) private var dismiss
    let row: PhoneDeviceRow
    @State private var asking = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent(L("Name"), value: row.name); LabeledContent(L("Kind"), value: row.kind.label); LabeledContent(L("Role"), value: row.role.label)
                    LabeledContent(L("Status"), value: row.state); LabeledContent(L("Trust"), value: row.verified ? L("Verified") : L("Not verified"))
                }
                if row.canRevoke { Section { Button(L("Revoke…"), role: .destructive) { asking = true } } }
            }
            .navigationTitle(row.name).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L("Done")) { dismiss() } } }
            .confirmationDialog(LF("Revoke “%@”?", row.name), isPresented: $asking, titleVisibility: .visible) {
                Button(L("Revoke"), role: .destructive) { model.revoke(row.id); dismiss() }
            } message: {
                Text(L("It loses access to the relay and a new vault key without it is made.") + (row.dependents.isEmpty ? "" : "\n" + L("Devices that joined through it lose access too:") + " " + row.dependents.joined(separator: ", ")) + "\n" + L("A GitHub authorization on it is not revoked by this; revoke it in your GitHub authorization settings."))
            }
        }.presentationDetents([.medium])
    }
}

struct ConfirmRevocationSheet: View {
    @EnvironmentObject var model: PhoneModel
    @Environment(\.dismiss) private var dismiss
    let row: PhoneDeviceRow
    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text(L("Confirm this revocation?")).font(.title3.weight(.semibold))
                Text(LF("“%@” loses its access to the relay for good, and a new vault key without it is made. Devices that joined through it lose access too.", row.name)).font(.subheadline)
                Button(L("Confirm revocation"), role: .destructive) { model.confirmRevocation(row.id); dismiss() }.buttonStyle(.borderedProminent)
                Button(L("Cancel")) { dismiss() }
                Spacer()
            }.padding()
        }.presentationDetents([.medium])
    }
}
