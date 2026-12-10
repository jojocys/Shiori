import Foundation
import XCTest
@testable import Shiori

final class AppLanguageTests: XCTestCase {
    func testFreshInstallStaysEnglishAfterTheDataDirectoryIsCreated() throws {
        try withIsolatedStorage { defaults, directories in
            AppLanguage.initializePreference(in: defaults, priorDataDirectories: directories)
            XCTAssertEqual(defaults.string(forKey: AppLanguage.preferenceKey), "en")
            try FileManager.default.createDirectory(at: directories[0], withIntermediateDirectories: true)
            AppLanguage.initializePreference(in: defaults, priorDataDirectories: directories)
            XCTAssertEqual(defaults.string(forKey: AppLanguage.preferenceKey), "en")
        }
    }

    func testOldDataDirectoriesPreserveTheImplicitSimplifiedChineseDefault() throws {
        for directoryIndex in 0..<2 {
            try withIsolatedStorage { defaults, directories in
                try FileManager.default.createDirectory(at: directories[directoryIndex], withIntermediateDirectories: true)
                AppLanguage.initializePreference(in: defaults, priorDataDirectories: directories)
                XCTAssertEqual(defaults.string(forKey: AppLanguage.preferenceKey), "zh-Hans")
                defaults.set("en", forKey: AppLanguage.preferenceKey)
                AppLanguage.initializePreference(in: defaults, priorDataDirectories: directories)
                XCTAssertEqual(defaults.string(forKey: AppLanguage.preferenceKey), "en")
            }
        }
    }

    func testExplicitChoiceSurvivesWithoutDataAndUnknownLegacyChoiceRetainsOldDefault() throws {
        try withIsolatedStorage { defaults, directories in
            for language in AppLanguage.allCases {
                defaults.set(language.rawValue, forKey: AppLanguage.preferenceKey)
                AppLanguage.initializePreference(in: defaults, priorDataDirectories: directories)
                XCTAssertEqual(defaults.string(forKey: AppLanguage.preferenceKey), language.rawValue)
            }
            defaults.set("unknown", forKey: AppLanguage.preferenceKey)
            AppLanguage.initializePreference(in: defaults, priorDataDirectories: directories)
            XCTAssertEqual(defaults.string(forKey: AppLanguage.preferenceKey), "zh-Hans")
        }
    }

    func testResourceLookupFallsBackToEnglish() throws {
        try withIsolatedStorage { _, directories in
            let bundleURL = directories[0].deletingLastPathComponent().appendingPathComponent("Test.bundle")
            let resources = bundleURL.appendingPathComponent("Contents/Resources")
            for (identifier, strings) in [
                ("en", #""title" = "english-title"; "english-only" = "fallback";"#),
                ("zh-Hans", #""title" = "simplified-title";"#),
                ("zh-Hant", #""title" = "traditional-title";"#),
                ("ja", #""title" = "japanese-title"; "message" = "{2} / {1} / {2}";"#)
            ] {
                let directory = resources.appendingPathComponent(identifier + ".lproj")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try strings.write(to: directory.appendingPathComponent("Localizable.strings"),
                                  atomically: true, encoding: .utf8)
            }
            let bundle = try XCTUnwrap(Bundle(url: bundleURL))
            XCTAssertEqual(AppLanguage.simplifiedChinese.localized("title", in: bundle), "simplified-title")
            XCTAssertEqual(AppLanguage.traditionalChinese.localized("title", in: bundle), "traditional-title")
            XCTAssertEqual(AppLanguage.japanese.localized("title", in: bundle), "japanese-title")
            XCTAssertEqual(AppLanguage.english.localized("title", in: bundle), "english-title")
            XCTAssertEqual(AppLanguage.simplifiedChinese.localized("english-only", in: bundle), "fallback")
            XCTAssertEqual(AppLanguage.japanese.formatted("message", ["folder", "{1}"], in: bundle),
                           "{1} / folder / {1}")
            XCTAssertEqual(AppLanguage.english.localized("unknown", in: bundle), "unknown")
        }
    }

    private func withIsolatedStorage(_ body: (UserDefaults, [URL]) throws -> Void) throws {
        let identifier = "Shiori-AppLanguageTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: identifier))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(identifier)
        defer {
            defaults.removePersistentDomain(forName: identifier)
            try? FileManager.default.removeItem(at: root)
        }
        try body(defaults, [root.appendingPathComponent(".shiori"), root.appendingPathComponent(".vnlauncher")])
    }
}
