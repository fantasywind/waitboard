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

    /// The entries of Resources/en.lproj whose English text differs from the key (a test keeps this in step with the file).
    static let englishFallback: [String: String] = [
        "fmt.clauseSeparator": ", ", "fmt.paren": " (%@)", "list.separator": ", ", "queue.wait": "%@", "runner.count": "%1$@ %2$@",
        "legend.hours": "%@ h", "tip.times": "%1$@ started · %2$@ · waited %3$@", "tip.runner": "%1$@ · %2$d runners then",
    ]

    /// Release the pin and follow the system language again.
    public static func unpin() { bundle = .main }
}

/// The localized string for an English key.
public func L(_ key: String) -> String {
    let text = Loc.bundle.localizedString(forKey: key, value: nil, table: nil)
    #if os(Linux)
    // A SwiftPM executable on Linux has no .lproj: the few keys that are not their own English text would come back as the key.
    if text == key, let english = Loc.englishFallback[key] { return english }
    #endif
    return text
}

/// The localized format string for an English key, filled with `args`.
public func LF(_ key: String, _ args: CVarArg...) -> String { String(format: L(key), arguments: args) }

extension Array where Element == String {
    /// Items joined with the language's list separator (", " or "、").
    public func localizedList() -> String { joined(separator: L("list.separator")) }
}
