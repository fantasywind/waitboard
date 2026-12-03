// Localization: English source strings are the keys; Resources/<lang>.lproj/Localizable.strings translates them.
// Following the system language needs nothing else, because the app's main bundle resolves it.
import Foundation

public enum Loc {
    /// Where strings are looked up. The app uses its main bundle; tests point this at one `<lang>.lproj` directory to pin the language.
    public static var bundle: Bundle = .main

    /// Pin the language to the `.lproj` directory in `resources` (the repo's `Resources` folder); returns false when it does not exist.
    @discardableResult
    public static func pin(language: String, resources: URL) -> Bool {
        guard let b = Bundle(url: resources.appendingPathComponent("\(language).lproj")) else { return false }
        bundle = b
        return true
    }

    /// Release the pin and follow the system language again.
    public static func unpin() { bundle = .main }
}

/// The localized string for an English key.
public func L(_ key: String) -> String { Loc.bundle.localizedString(forKey: key, value: nil, table: nil) }

/// The localized format string for an English key, filled with `args`.
public func LF(_ key: String, _ args: CVarArg...) -> String { String(format: L(key), arguments: args) }

extension Array where Element == String {
    /// Items joined with the language's list separator (", " or "、").
    public func localizedList() -> String { joined(separator: L("list.separator")) }
}
