// Preferences persistence (UserDefaults, JSON) and small shared app helpers.
import AppKit
import WaitBoardCore

enum PrefsStore {
    static let key = "waitboard.prefs.v1"

    static func load() -> Prefs {
        guard let data = UserDefaults.standard.data(forKey: key) else { return Prefs() }
        return Prefs.decodeTolerant(data)
    }

    static func save(_ p: Prefs) {
        if let data = try? JSONEncoder().encode(p) { UserDefaults.standard.set(data, forKey: key) }
    }
}

func openURLString(_ s: String?) {
    guard let s, let url = URL(string: s) else { return }
    NSWorkspace.shared.open(url)
}

func copyToPasteboard(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

/// True when running inside an .app bundle (notifications and login items need one).
var isBundled: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundlePath.hasSuffix(".app") }
