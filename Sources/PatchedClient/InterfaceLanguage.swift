import Foundation
import SwiftUI
import UpdateSources

/// Whether Patched shows its Simplified Chinese translation. It is off unless the user turns it on: the
/// translation has not been checked by a fluent reader, and some of the text is about security and admin rights.
///
/// The app contains `zh-Hans.lproj`, so on a Mac set to Chinese macOS would pick it by itself. `apply()` therefore
/// sets Patched's own `AppleLanguages` preference, the one macOS uses for a per-app language, before any text is
/// looked up. A process keeps the language it started with, so a change shows after Patched is reopened.
public enum InterfaceLanguage {
    static let optInKey = "im.patched.simplifiedChineseInterface"
    static let languagesKey = "AppleLanguages"
    static let english = "en", simplifiedChinese = "zh-Hans"

    /// The per-app languages Patched should set, or nil to follow the Mac. Only a Mac that would otherwise get the
    /// unchecked translation needs English set.
    @_spi(Testing) public static func languages(optedIn: Bool, macLanguages: [String]) -> [String]? {
        if optedIn { return [simplifiedChinese] }
        let automatic = Bundle.preferredLocalizations(from: [english, simplifiedChinese], forPreferences: macLanguages).first
        return automatic == simplifiedChinese ? [english] : nil
    }

    /// Settings offers the translation on a Mac that lists any Chinese among its languages, or while it is on.
    @_spi(Testing) public static func isOffered(optedIn: Bool, macLanguages: [String]) -> Bool {
        optedIn || macLanguages.contains { $0 == "zh" || $0.hasPrefix("zh-") }
    }

    /// The Mac's own language list, without Patched's per-app preference.
    static var macLanguages: [String] {
        UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?[languagesKey] as? [String] ?? []
    }

    static var isOptedIn: Bool {
        RealStateTripwire.isActive ? false : UserDefaults.standard.bool(forKey: optInKey)
    }

    /// Call first in `main`, before anything reads the main bundle's text. This replaces a language chosen for Patched
    /// in System Settings, on purpose: the switch is the only way to the unchecked translation.
    public static func apply() {
        guard !RealStateTripwire.isActive else { return }
        if let languages = languages(optedIn: isOptedIn, macLanguages: macLanguages) {
            UserDefaults.standard.set(languages, forKey: languagesKey)
        } else {
            UserDefaults.standard.removeObject(forKey: languagesKey)
        }
    }
}

/// The switch in Settings > General.
@MainActor public final class InterfaceLanguageSettings: ObservableObject {
    /// Always in Chinese, so its reader can find it whatever language Patched is in.
    static let chineseTitle = "简体中文（测试版）"
    static let detailText = String(localized: "A fluent reader hasn't checked this translation yet, so some wording may be wrong. Quit Patched and open it again to see a change.")
    @Published public private(set) var usesChinese: Bool
    public let isOffered: Bool
    private let save: (Bool) -> Void

    public init(usesChinese: Bool, isOffered: Bool, save: @escaping (Bool) -> Void) {
        self.usesChinese = usesChinese; self.isOffered = isOffered; self.save = save
    }

    public static func system() -> InterfaceLanguageSettings {
        let on = InterfaceLanguage.isOptedIn
        return InterfaceLanguageSettings(
            usesChinese: on, isOffered: InterfaceLanguage.isOffered(optedIn: on, macLanguages: InterfaceLanguage.macLanguages),
            save: { value in
                guard !RealStateTripwire.isActive else { return }
                UserDefaults.standard.set(value, forKey: InterfaceLanguage.optInKey)
            })
    }

    public func setUsesChinese(_ value: Bool) {
        guard value != usesChinese else { return }
        usesChinese = value
        save(value)
    }
}

/// Settings > General > Language. Shown only where the translation is offered.
struct InterfaceLanguageSection: View {
    @ObservedObject var settings: InterfaceLanguageSettings

    var body: some View {
        Section(header: Text("Language")) {
            Toggle(isOn: Binding(get: { settings.usesChinese }, set: { settings.setUsesChinese($0) })) {
                Text("Show Patched in Simplified Chinese (beta)")
                Text(verbatim: InterfaceLanguageSettings.chineseTitle).font(.callout).foregroundStyle(.secondary)
            }
            Text(verbatim: InterfaceLanguageSettings.detailText).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
