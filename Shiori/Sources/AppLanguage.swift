import Foundation

enum AppLanguage: String, CaseIterable, Identifiable {
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case japanese = "ja"
    case english = "en"

    static let preferenceKey = "ui.language"
    static let defaultLanguage = Self.english

    static var current: Self {
        UserDefaults.standard.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? defaultLanguage
    }

    var id: String { rawValue }
    var locale: Locale { Locale(identifier: rawValue) }
    var menuTitle: String { localized("language-picker." + rawValue) }

    static func text(_ key: String, _ arguments: String...) -> String {
        current.formatted(key, arguments)
    }

    /// Run before AppStore creates either of the data directories. Older releases
    /// used Simplified Chinese for both an unset preference and an unknown value.
    static func initializePreference(in defaults: UserDefaults, priorDataDirectories: [URL]) {
        let savedPreference = defaults.object(forKey: preferenceKey)
        if let rawValue = savedPreference as? String, Self(rawValue: rawValue) != nil {
            return
        }

        let hasPriorData = priorDataDirectories.contains { url in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
        let language: Self = savedPreference != nil || hasPriorData ? .simplifiedChinese : defaultLanguage
        defaults.set(language.rawValue, forKey: preferenceKey)
    }

    func localized(_ key: String, in bundle: Bundle = .main) -> String {
        if let translation = translation(for: key, in: bundle) {
            return translation
        }
        if self != .english, let translation = Self.english.translation(for: key, in: bundle) {
            return translation
        }
        return key
    }

    func formatted(_ key: String, _ arguments: [String], in bundle: Bundle = .main) -> String {
        let template = localized(key, in: bundle)
        guard !arguments.isEmpty else { return template }
        var result = ""
        var index = template.startIndex
        while index < template.endIndex {
            if template[index] == "{",
               let end = template[index...].firstIndex(of: "}"),
               let position = Int(template[template.index(after: index)..<end]),
               (1...arguments.count).contains(position) {
                result += arguments[position - 1]
                index = template.index(after: end)
            } else {
                result.append(template[index])
                template.formIndex(after: &index)
            }
        }
        return result
    }

    private func translation(for key: String, in bundle: Bundle) -> String? {
        guard !key.isEmpty,
              let url = bundle.resourceURL?.appendingPathComponent(rawValue + ".lproj"),
              let localization = Bundle(url: url) else { return nil }
        let missing = "\u{0}"
        let value = localization.localizedString(forKey: key, value: missing, table: nil)
        return value == missing ? nil : value
    }
}

/// A message held in view state so changing languages can render it anew.
struct AppMessage {
    private let key: String
    private let arguments: [String]
    private var suffix = ""

    init(_ key: String, _ arguments: String...) {
        self.key = key
        self.arguments = arguments
    }

    var isEmpty: Bool { key.isEmpty && suffix.isEmpty }

    mutating func append(verbatim text: String) {
        suffix += text
    }

    func localized(in language: AppLanguage) -> String {
        language.formatted(key, arguments) + suffix
    }
}
