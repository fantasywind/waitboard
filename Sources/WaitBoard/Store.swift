// Preferences persistence (UserDefaults, JSON) and small shared app helpers.
import AppKit
import WaitBoardCore

enum PrefsStore {
    static let key = "waitboard.prefs.v1"

    static func load() -> Prefs {
        guard let data = Defaults.store.data(forKey: key) else { return Prefs() }
        return Prefs.decodeTolerant(data)
    }

    static func save(_ p: Prefs) {
        if let data = try? JSONEncoder().encode(p) { Defaults.store.set(data, forKey: key) }
    }
}

/// Opens a link from GitHub data or a relay view, but only if `SafeURL` allows it (https on github.com or a configured GitHub Enterprise host).
func openURLString(_ s: String?) {
    guard let url = SafeURL.open(s) else { return }
    NSWorkspace.shared.open(url)
}

func copyToPasteboard(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

/// True when running inside an .app bundle (notifications and login items need one).
var isBundled: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundlePath.hasSuffix(".app") }
