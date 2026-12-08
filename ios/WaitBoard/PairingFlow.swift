import SwiftUI
import VisionKit
import WaitBoardCore
import WaitBoardPhone

/// Scan the pairing QR, compare the fingerprints, wait for the approving device (relay DESIGN 2.5).
struct PairingFlow: View {
    @EnvironmentObject var model: PhoneModel
    @Binding var isPresented: Bool
    @State private var pasted = ""
    @State private var name = UIDevice.current.name

    var body: some View {
        NavigationStack {
            Group {
                switch model.pairing {
                case .idle: scan
                case .confirm(let p): confirm(p)
                case .waiting(let p, let until): waiting(p, until)
                case .failed(let msg): failed(msg)
                }
            }
            .navigationTitle(L("Join a relay")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L("Cancel")) { model.cancelPairing(); isPresented = false } } }
        }
        .onChange(of: model.enrolled) { _, e in if e { isPresented = false } }
        // the sheet can appear after enrollment finished (a fast approval): close it then too
        .onAppear { if model.enrolled { isPresented = false } }
        .onChange(of: model.pairing) { _, p in if p == .idle && model.enrolled { isPresented = false } }
    }

    private var scan: some View {
        VStack(spacing: 16) {
            if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                QRScanner { model.preview(link: $0) }.clipShape(RoundedRectangle(cornerRadius: 16)).padding(.horizontal)
                Text(L("Point the camera at the pairing QR on the owner device")).font(.subheadline)
                Text(L("Mac: Settings › Devices › Add device")).font(.footnote).foregroundStyle(.secondary)
            } else {
                Image(systemName: "qrcode.viewfinder").font(.system(size: 56)).foregroundStyle(.secondary)
                Text(L("The camera is not available here. Paste the pairing link instead.")).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            TextField(L("Pairing link"), text: $pasted).textFieldStyle(.roundedBorder).textInputAutocapitalization(.never).autocorrectionDisabled().padding(.horizontal)
                .accessibilityIdentifier("pairing-link-field")
            Button(L("Continue")) { model.preview(link: pasted) }.buttonStyle(.borderedProminent).disabled(pasted.isEmpty).accessibilityIdentifier("pairing-continue")
            Spacer()
        }.padding(.top)
    }

    private func confirm(_ p: PairingPreview) -> some View {
        List {
            Section(L("Confirm the approver")) {
                LabeledContent(L("Relay"), value: p.relayHost)
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("Its fingerprint")).font(.caption).foregroundStyle(.secondary)
                    Text(p.approverFingerprint).font(.title3.monospaced().weight(.semibold)).accessibilityIdentifier("approver-fingerprint")
                    Label(L("It is checked against the QR when the Mac approves; a mismatch stops the pairing."), systemImage: "checkmark.shield").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section(L("This device")) {
                TextField(L("Name"), text: $name)
                LabeledContent(L("Fingerprint"), value: p.ownFingerprint).font(.footnote.monospaced())
            } footer: { Caption(L("The Mac shows this fingerprint when it asks to approve. Approve only if they are the same.")) }
            Section { Button(L("Join")) { model.join(name: name) }.accessibilityIdentifier("join-button") }
        }
    }

    private func waiting(_ p: PairingPreview, _ until: Date) -> some View {
        VStack(spacing: 14) {
            ProgressView()
            Text(L("Waiting for the Mac to approve…")).font(.headline)
            Text(p.ownFingerprint).font(.title3.monospaced().weight(.semibold))
            TimelineView(.periodic(from: .now, by: 1)) { c in
                let left = max(0, Int(until.timeIntervalSince(c.date))); Text(LF("%d:%02d left", left / 60, left % 60)).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer()
        }.padding(.top, 40)
    }

    private func failed(_ msg: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(Tone.fail.color)
            Text(msg).multilineTextAlignment(.center).accessibilityIdentifier("pairing-error")
            Button(L("Try again")) { model.cancelPairing() }.buttonStyle(.borderedProminent)
            Spacer()
        }.padding(.top, 40).padding(.horizontal)
    }
}

struct QRScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced, recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: false, isHighlightingEnabled: true)
        vc.delegate = context.coordinator
        try? vc.startScanning()
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Void
        private var done = false
        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }
        func dataScanner(_ s: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !done else { return }
            for case .barcode(let b) in items { if let v = b.payloadStringValue, v.hasPrefix("waitboard://pair") { done = true; s.stopScanning(); onCode(v); return } }
        }
    }
}
