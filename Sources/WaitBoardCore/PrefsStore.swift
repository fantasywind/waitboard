// Preferences persistence (UserDefaults, JSON).
import Foundation

public enum PrefsStore {
    public static let key = "waitboard.prefs.v1"

    public static func load() -> Prefs {
        guard let data = Defaults.store.data(forKey: key) else { return Prefs() }
        return Prefs.decodeTolerant(data)
    }

    public static func save(_ p: Prefs) {
        if let data = try? JSONEncoder().encode(p) { Defaults.store.set(data, forKey: key) }
    }
}
