// Where the phone's widget key lives: two small files in the app group container (relay DESIGN 7.5). The app writes them, the widget extension only reads them:
// it cannot read the keychain and cannot write the container while a Live Activity renders, but it can read files, also while the device is locked.
//   live-key.bin  the 32 byte widget key, file protection "until first user authentication" (readable once the phone has been unlocked after a restart)
//   device-id     this device's relay id, not secret: the target the card was sealed for
// The directory and both files are excluded from backups (`isExcludedFromBackup`): the key never leaves the phone, not even into an iCloud or computer backup.
import Foundation

public struct LiveKeyFiles {
    public static let keyName = "live-key.bin", deviceIdName = "device-id"
    public let directory: URL
    public init(directory: URL) { self.directory = directory }

    private var keyURL: URL { directory.appendingPathComponent(Self.keyName) }
    private var deviceIdURL: URL { directory.appendingPathComponent(Self.deviceIdName) }

    /// The key, or nil when there is none or it is not exactly 32 bytes (the widget then draws the placeholder).
    public func readKey() -> Data? { (try? Data(contentsOf: keyURL)).flatMap { $0.count == LiveSeal.keyBytes ? $0 : nil } }

    /// The device id, or nil when it is missing, empty or implausibly long.
    public func readDeviceId() -> String? {
        guard let d = try? Data(contentsOf: deviceIdURL), let s = String(data: d, encoding: .utf8), !s.isEmpty, s.utf8.count <= 64 else { return nil }
        return s
    }

    /// App only. Atomic, and protected until first user authentication, so it can be read while locked but not before the first unlock after a restart.
    public func write(key: Data, deviceId: String) throws {
        guard key.count == LiveSeal.keyBytes, !deviceId.isEmpty else { throw LiveSealError.badKeyOrNonce }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.excludeFromBackup(directory)
        try put(Data(deviceId.utf8), to: deviceIdURL)
        try put(key, to: keyURL)
    }

    /// The key must not be copied into an iCloud or computer backup (it would leave the phone, and a restored phone is another device that makes its own key).
    /// An atomic write makes a new file, so the flag is set again after every write.
    private static func excludeFromBackup(_ url: URL) throws {
        var u = url
        var v = URLResourceValues(); v.isExcludedFromBackup = true
        try u.setResourceValues(v)
    }

    /// Whether the directory and both files are excluded from backups (the key file only when it is there).
    public func isExcludedFromBackup() -> Bool {
        func flag(_ u: URL) -> Bool? { (try? u.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup }
        return flag(directory) == true && [keyURL, deviceIdURL].allSatisfy { !FileManager.default.fileExists(atPath: $0.path) || flag($0) == true }
    }

    /// App only: on leave and on revoke the key and the id are deleted, so a card sealed for this phone can no longer be opened.
    public func remove() {
        try? FileManager.default.removeItem(at: keyURL)
        try? FileManager.default.removeItem(at: deviceIdURL)
    }

    private func put(_ data: Data, to url: URL) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #else
        try data.write(to: url, options: [.atomic])
        #endif
        try Self.excludeFromBackup(url)
    }

    /// Debug builds: the protection class of the key file as a word, nil where the platform has none.
    public func keyProtection() -> String? {
        #if os(iOS)
        return (try? FileManager.default.attributesOfItem(atPath: keyURL.path))?[.protectionKey].flatMap { ($0 as? FileProtectionType)?.rawValue }
        #else
        return nil
        #endif
    }
}
