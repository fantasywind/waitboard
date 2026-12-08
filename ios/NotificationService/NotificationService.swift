import UserNotifications
import WaitBoardCore
import WaitBoardPhone
import WaitBoardRelay

/// Decrypts the event of a push with the vault key from the shared keychain group, renders it in the device language and remembers the id (relay DESIGN 7.5).
/// The relay's placeholder ("CI update") stays when anything fails, and it says nothing about the content.
final class NotificationService: UNNotificationServiceExtension {
    private var handler: ((UNNotificationContent) -> Void)?
    private var best: UNMutableNotificationContent?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        handler = contentHandler
        let content = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        best = content
        let group = "group.io.github.fantasywind.waitboard"
        let fm = FileManager.default
        let dir = (fm.containerURL(forSecurityApplicationGroupIdentifier: group) ?? fm.temporaryDirectory).appendingPathComponent("WaitBoard", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let decryptor = PushDecryptor(store: SecureStore(), history: History(path: dir.appendingPathComponent("history.sqlite").path), cache: RenderedCache(directory: dir.appendingPathComponent("rendered")))
        // the plaintext part of the push is the relay's: a tap never uses its `url` (the app looks the URL up by event id in the rendered cache)
        content.userInfo.removeValue(forKey: "url")
        switch decryptor.handle(userInfo: request.content.userInfo) {
        case .rendered(let c), .duplicate(let c):
            content.title = c.title; content.body = c.body
            content.sound = c.sound ? .default : nil
            content.interruptionLevel = c.level == .active ? .active : .passive
            if let t = c.threadId { content.threadIdentifier = t }
        case .placeholder: break
        }
        contentHandler(content)
    }

    override func serviceExtensionTimeWillExpire() { if let h = handler, let b = best { h(b) } }
}
