import SwiftUI
import UserNotifications
import WaitBoardCore
import WaitBoardPhone

@main
struct WaitBoardApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase
    @StateObject private var env = AppEnv.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(env.model)
                .environmentObject(env)
                .preferredColorScheme(env.appearance.scheme)
                .onOpenURL { url in env.open(url: url) }
        }
        .onChange(of: phase) { _, p in env.scenePhaseChanged(p) }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        #if DEBUG
        let sandbox = true
        #else
        let sandbox = false
        #endif
        AppEnv.shared.model.registerPush(token: token, sandbox: sandbox)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {}

    /// A banner for an event while the app is open: the runtime already shows it through `AppEnv.notify`, so a push of the same id is not shown a second time.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .list, .sound] }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        // the plaintext `url` of a push belongs to the relay: only a URL from content this device decrypted (found by event id) is opened
        if let u = AppEnv.shared.model.rendered.tapURL(userInfo: r.notification.request.content.userInfo) { await UIApplication.shared.open(u) }
    }
}
