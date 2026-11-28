import Foundation

/// Localized text. Keys are the English text; German is in Localization/de.lproj, copied into the
/// app by build-app.sh. macOS picks the language from the system settings, English is the fallback.
/// Every visible string goes through L(), so check-strings.py can find the keys. A key with
/// arguments is a format string: write a literal percent sign as %%.
func L(_ key: String) -> String { NSLocalizedString(key, comment: "") }

func L(_ key: String, _ args: CVarArg...) -> String {
    String(format: NSLocalizedString(key, comment: ""), locale: Locale.current, arguments: args)
}
