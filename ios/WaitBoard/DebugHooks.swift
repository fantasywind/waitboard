#if DEBUG
// Scripted runs only (scripts/ios-sim-e2e.sh): join a pairing link without a tap, and write what the app is doing to a file.
import Combine
import Foundation
import UserNotifications
import WaitBoardCore
import WaitBoardPhone

@MainActor
final class DebugHooks {
    private var bag = Set<AnyCancellable>()
    private var timer: Timer?

    init(model: PhoneModel, args: [String], startLive: @escaping (Int) -> Void) {
        if let i = args.firstIndex(of: "--auto-join"), i + 1 < args.count {
            let name = args[i + 1]
            model.$pairing.sink { p in if case .confirm = p { DispatchQueue.main.async { model.join(name: name) } } }.store(in: &bag)
        }
        // the system prompt cannot be tapped from a script; provisional authorization is granted silently (banners go to the list)
        if args.contains("--provisional-notifications") {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .provisional]) { _, _ in }
        }
        // a summary card from sample states once the phone is enrolled (sealing needs the session): three CIs at once (failed, running, queued), then the running one
        // passes after the number of seconds given and the queued one after twice that, which ends the card
        if let i = args.firstIndex(of: "--debug-live"), i + 1 < args.count, let after = Double(args[i + 1]) {
            var started = false
            model.$enrolled.sink { e in
                guard e, !started else { return }
                started = true
                for step in 0...2 { DispatchQueue.main.asyncAfter(deadline: .now() + 3 + after * Double(step)) { startLive(step) } }
            }.store(in: &bag)
        }
        // simctl openurl asks "Open in WaitBoard?" first, so a script hands the link over as a file
        if let i = args.firstIndex(of: "--pair-link-file"), i + 1 < args.count, let link = try? String(contentsOfFile: args[i + 1], encoding: .utf8) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { model.preview(link: link) }
        }
        if let i = args.firstIndex(of: "--status-file"), i + 1 < args.count {
            let path = args[i + 1]
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                let rows = model.board?.ci.map { ["id": $0.id, "tone": "\($0.tone)", "notify": $0.notifyOn] as [String: Any] } ?? []
                let st = model.status
                let d: [String: Any] = ["enrolled": model.enrolled, "state": st.map { "\($0.state)" } ?? "", "holder": st?.holder ?? "", "holderKind": st?.holderKind.map { "\($0)" } ?? "",
                                        "leaseEpoch": st?.leaseEpoch ?? 0, "viewAt": st?.lastViewAt?.timeIntervalSince1970 ?? 0, "board": model.board != nil, "ci": rows, "at": Date().timeIntervalSince1970]
                if let data = try? JSONSerialization.data(withJSONObject: d) { try? data.write(to: URL(fileURLWithPath: path), options: .atomic) }
            }
        }
    }
}
#endif
