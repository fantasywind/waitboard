// Small shared app helpers that need AppKit.
import AppKit
import WaitBoardCore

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
