// Delivers Notice values as macOS notifications. Needs an .app bundle; from a bare binary it only logs.
import AppKit
import UserNotifications
import WaitBoardCore

enum NotifyPermission: Equatable {
    case allowed, denied, notDetermined, unsupported

    init(_ status: UNAuthorizationStatus) {
        switch status {
        case .denied: self = .denied
        case .notDetermined: self = .notDetermined
        default: self = .allowed   // authorized, provisional, ephemeral
        }
    }
}

final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    var onOpenPanel: ((String?) -> Void)?
    private var authorized = false
    private static let openAction = "wb.open"

    func start() {
        guard isBundled else { return }
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        c.requestAuthorization(options: [.alert, .sound]) { [weak self] ok, _ in self?.authorized = ok }
    }

    /// Current system permission, for the settings. Bare binaries have no notification center.
    func permission(_ done: @escaping (NotifyPermission) -> Void) {
        guard isBundled else { done(.unsupported); return }
        UNUserNotificationCenter.current().getNotificationSettings { s in
            done(NotifyPermission(s.authorizationStatus))
        }
    }

    /// Opens this app's page in System Settings > Notifications.
    func openSystemSettings() {
        guard let id = Bundle.main.bundleIdentifier,
              let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") else { return }
        NSWorkspace.shared.open(url)
    }

    func deliver(_ notices: [Notice]) {
        guard !notices.isEmpty else { return }
        // a second instance run for measuring (shadow mode) must not toast what the real app already announces
        guard ProcessInfo.processInfo.environment["WB_NO_NOTIFY"] != "1" else { return }
        guard isBundled else {
            notices.forEach { print("notify:", $0.title, "|", $0.body) }
            return
        }
        let c = UNUserNotificationCenter.current()
        for n in notices {
            let content = UNMutableNotificationContent()
            content.title = n.title
            content.body = n.body
            content.sound = n.kind == .ciFailed ? .default : nil
            var info: [String: String] = [:]
            if let r = n.rowKey { info["row"] = r }
            if let u = n.actionURL { info["url"] = u }
            content.userInfo = info
            if let t = n.actionTitle {
                let category = "wb.\(n.kind.rawValue)"
                let action = UNNotificationAction(identifier: Self.openAction, title: t, options: [.foreground])
                c.getNotificationCategories { existing in
                    c.setNotificationCategories(existing.union([UNNotificationCategory(identifier: category, actions: [action], intentIdentifiers: [])]))
                }
                content.categoryIdentifier = category
            }
            // the same identifier replaces the earlier banner: this is how merged notices update in place
            c.add(UNNotificationRequest(identifier: n.id, content: content, trigger: nil))
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .list, .sound] }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        if response.actionIdentifier == Self.openAction, let url = info["url"] as? String {
            await MainActor.run { openURLString(url) }
        } else {
            let row = info["row"] as? String
            await MainActor.run { onOpenPanel?(row) }
        }
    }
}
