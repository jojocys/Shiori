import CoreText
import Foundation

enum WineFontCompatibilityProfile: String, Codable, Sendable {
    case simplifiedChinese
    case japanese

    var title: String {
        switch self {
        case .simplifiedChinese: return AppLanguage.text("简体中文")
        case .japanese: return AppLanguage.text("日文")
        }
    }

    fileprivate var preferredFontFamilies: [String] {
        switch self {
        case .simplifiedChinese:
            return ["Hiragino Sans GB", "Heiti SC"]
        case .japanese:
            return ["Hiragino Sans", "Hiragino Kaku Gothic ProN"]
        }
    }
}

struct WineFontCompatibilityReport: Sendable {
    let summary: String
    let changedCount: Int
    let preservedCount: Int
}

struct WineFontRegistryChange: Codable, Hashable, Sendable {
    let key: String
    let name: String
    let previousValue: String?
    let appliedValue: String

    var identity: String { "\(key.lowercased())\u{0}\(name.lowercased())" }
}

struct WineFontRepairRecord: Codable, Sendable {
    static let currentVersion = 1

    let version: Int
    let updatedAt: Date
    let profile: WineFontCompatibilityProfile
    let targetFontFamily: String
    let changes: [WineFontRegistryChange]
}

struct WineFontRepairPlan: Sendable {
    let changes: [WineFontRegistryChange]
    let preservedNames: [String]
}

enum WineFontCompatibilityError: LocalizedError {
    case prefixMissing
    case wineMissing
    case compatibleFontMissing(WineFontCompatibilityProfile)
    case commandTimedOut
    case commandFailed(String)
    case recordReadFailed(String)
    case recordWriteFailed(String)

    var errorDescription: String? {
        switch self {
        case .prefixMissing:
            return AppLanguage.text("当前游戏没有可用的 Wine Prefix。")
        case .wineMissing:
            return AppLanguage.text("未找到当前 Shiori 使用的 Wine 执行文件。")
        case .compatibleFontMissing(let profile):
            return AppLanguage.text("macOS 中未找到可用于{1}的兼容字体。", "\(profile.title)")
        case .commandTimedOut:
            return AppLanguage.text("Wine 字体修复命令超时。请结束该 Prefix 中卡住的 Windows 程序后重试。")
        case .commandFailed(let detail):
            return AppLanguage.text("Wine 字体修复命令失败：{1}", "\(detail)")
        case .recordReadFailed(let detail):
            return AppLanguage.text("无法读取现有字体修复记录：{1}。未修改 Prefix。", "\(detail)")
        case .recordWriteFailed(let detail):
            return AppLanguage.text("字体映射已写入，但无法保存回滚记录：{1}", "\(detail)")
        }
    }
}

enum WineFontCompatibility {
    static let replacementsKey = "HKCU\\Software\\Wine\\Fonts\\Replacements"
    static let fontSubstitutesKey = "HKLM\\Software\\Microsoft\\Windows NT\\CurrentVersion\\FontSubstitutes"

    private static let repairRecordName = ".shiori-font-compatibility.json"
    private static let commandTimeout: TimeInterval = 30

    /// These aliases follow the current Winetricks fakechinese/fakejapanese verbs.
    /// Applying both groups makes a prefix resilient to translated games that retain
    /// Japanese font names while rendering Simplified Chinese text.
    static let cjkAliases = [
        "Dengxian", "FangSong", "KaiTi", "Microsoft YaHei", "Microsoft YaHei UI",
        "NSimSun", "SimHei", "SimKai", "SimSun", "SimSun-ExtB",
        "Meiryo", "Meiryo UI", "MS Gothic", "MS PGothic", "MS Mincho",
        "MS PMincho", "MS UI Gothic", "UD Digi KyoKasho N-R",
        "UD Digi KyoKasho NK-R", "UD Digi KyoKasho NP-R", "Yu Gothic",
        "Yu Gothic UI", "Yu Mincho", "メイリオ", "ＭＳ ゴシック",
        "ＭＳ Ｐゴシック", "ＭＳ 明朝", "ＭＳ Ｐ明朝"
    ]

    static func profile(for game: GameEntry) -> WineFontCompatibilityProfile {
        GameLauncher.resolvedLocale(for: game).hasPrefix("zh_") ? .simplifiedChinese : .japanese
    }

    static func hasRepairRecord(prefixPath: String) -> Bool {
        guard !prefixPath.isEmpty else { return false }
        return FileManager.default.fileExists(atPath: recordURL(prefixPath: prefixPath).path)
    }

    static func repair(
        prefixPath: String,
        wineBinary: String,
        profile: WineFontCompatibilityProfile
    ) throws -> WineFontCompatibilityReport {
        guard !prefixPath.isEmpty else { throw WineFontCompatibilityError.prefixMissing }
        guard !wineBinary.isEmpty, FileManager.default.isExecutableFile(atPath: wineBinary) else {
            throw WineFontCompatibilityError.wineMissing
        }

        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: prefixPath, isDirectory: true),
            withIntermediateDirectories: true
        )

        let availableFamilies = Set(
            (CTFontManagerCopyAvailableFontFamilyNames() as? [String] ?? [])
                .map { $0.lowercased() }
        )
        guard let targetFamily = profile.preferredFontFamilies.first(where: {
            availableFamilies.contains($0.lowercased())
        }) else {
            throw WineFontCompatibilityError.compatibleFontMissing(profile)
        }

        let replacements = try queryRegistryKey(replacementsKey, wineBinary: wineBinary, prefixPath: prefixPath)
        let substitutes = try queryRegistryKey(fontSubstitutesKey, wineBinary: wineBinary, prefixPath: prefixPath)
        let existingRecord: WineFontRepairRecord?
        if hasRepairRecord(prefixPath: prefixPath) {
            do {
                existingRecord = try loadRecord(prefixPath: prefixPath)
            } catch {
                throw WineFontCompatibilityError.recordReadFailed(error.localizedDescription)
            }
        } else {
            existingRecord = nil
        }
        let plan = makePlan(
            targetFamily: targetFamily,
            replacements: replacements,
            fontSubstitutes: substitutes,
            ownedChanges: existingRecord?.changes ?? []
        )

        if plan.changes.isEmpty {
            let preserved = plan.preservedNames.count
            let suffix = preserved == 0 ? "" : AppLanguage.text("；保留了 {1} 项已有自定义映射", "\(preserved)")
            return WineFontCompatibilityReport(
                summary: AppLanguage.text("中日文字体兼容已经就绪（{1}）{2}。", "\(targetFamily)", "\(suffix)"),
                changedCount: 0,
                preservedCount: preserved
            )
        }

        do {
            try importRegistryValues(
                plan.changes.map { ($0.key, $0.name, Optional($0.appliedValue)) },
                wineBinary: wineBinary,
                prefixPath: prefixPath
            )
        } catch {
            // A .reg import can theoretically stop after a partial write.
            try? importRegistryValues(
                plan.changes.map { ($0.key, $0.name, $0.previousValue) },
                wineBinary: wineBinary,
                prefixPath: prefixPath
            )
            throw error
        }

        let mergedChanges = merge(existing: existingRecord?.changes ?? [], applied: plan.changes)
        let record = WineFontRepairRecord(
            version: WineFontRepairRecord.currentVersion,
            updatedAt: Date(),
            profile: profile,
            targetFontFamily: targetFamily,
            changes: mergedChanges
        )
        do {
            try saveRecord(record, prefixPath: prefixPath)
        } catch {
            // Keep the prefix reversible even when persistence fails.
            try? importRegistryValues(
                plan.changes.map { ($0.key, $0.name, $0.previousValue) },
                wineBinary: wineBinary,
                prefixPath: prefixPath
            )
            throw WineFontCompatibilityError.recordWriteFailed(error.localizedDescription)
        }

        let preserved = plan.preservedNames.count
        let suffix = preserved == 0 ? "" : AppLanguage.text("；保留了 {1} 项已有自定义映射", "\(preserved)")
        return WineFontCompatibilityReport(
            summary: AppLanguage.text("已写入 {1} 项中日文字体映射（{2}）{3}。请重启游戏验证。", "\(plan.changes.count)", "\(targetFamily)", "\(suffix)"),
            changedCount: plan.changes.count,
            preservedCount: preserved
        )
    }

    static func restore(prefixPath: String, wineBinary: String) throws -> WineFontCompatibilityReport {
        guard !prefixPath.isEmpty else { throw WineFontCompatibilityError.prefixMissing }
        guard !wineBinary.isEmpty, FileManager.default.isExecutableFile(atPath: wineBinary) else {
            throw WineFontCompatibilityError.wineMissing
        }
        let record = try loadRecord(prefixPath: prefixPath)
        let replacements = try queryRegistryKey(replacementsKey, wineBinary: wineBinary, prefixPath: prefixPath)
        let substitutes = try queryRegistryKey(fontSubstitutesKey, wineBinary: wineBinary, prefixPath: prefixPath)
        let snapshots = [replacementsKey: replacements, fontSubstitutesKey: substitutes]

        var restoreValues: [(String, String, String?)] = []
        var preservedCount = 0
        for change in record.changes.reversed() {
            let current = snapshots[change.key].flatMap { registryValue(named: change.name, in: $0) }
            guard current == change.appliedValue else {
                preservedCount += 1
                continue
            }
            restoreValues.append((change.key, change.name, change.previousValue))
        }
        try importRegistryValues(restoreValues, wineBinary: wineBinary, prefixPath: prefixPath)

        try? FileManager.default.removeItem(at: recordURL(prefixPath: prefixPath))
        let suffix = preservedCount == 0 ? "" : AppLanguage.text("；保留了 {1} 项后来被修改的设置", "\(preservedCount)")
        return WineFontCompatibilityReport(
            summary: AppLanguage.text("已撤销 {1} 项 Shiori 字体映射{2}。请重启游戏验证。", "\(restoreValues.count)", "\(suffix)"),
            changedCount: restoreValues.count,
            preservedCount: preservedCount
        )
    }

    static func makePlan(
        targetFamily: String,
        replacements: [String: String],
        fontSubstitutes: [String: String],
        ownedChanges: [WineFontRegistryChange]
    ) -> WineFontRepairPlan {
        let owned = Dictionary(uniqueKeysWithValues: ownedChanges.map { ($0.identity, $0) })
        var changes: [WineFontRegistryChange] = []
        var preserved: [String] = []

        for alias in cjkAliases {
            appendPlannedChange(
                key: replacementsKey,
                name: alias,
                target: targetFamily,
                current: registryValue(named: alias, in: replacements),
                allowedDefaults: [],
                owned: owned,
                changes: &changes,
                preserved: &preserved
            )
        }

        appendPlannedChange(
            key: fontSubstitutesKey,
            name: "MS Shell Dlg",
            target: targetFamily,
            current: registryValue(named: "MS Shell Dlg", in: fontSubstitutes),
            allowedDefaults: ["SimSun", "Tahoma"],
            owned: owned,
            changes: &changes,
            preserved: &preserved
        )
        appendPlannedChange(
            key: fontSubstitutesKey,
            name: "MS Shell Dlg 2",
            target: targetFamily,
            current: registryValue(named: "MS Shell Dlg 2", in: fontSubstitutes),
            allowedDefaults: ["Tahoma", "SimSun"],
            owned: owned,
            changes: &changes,
            preserved: &preserved
        )

        return WineFontRepairPlan(changes: changes, preservedNames: preserved)
    }

    static func parseRegistryQuery(_ output: String) -> [String: String] {
        WineRegistry.parseQuery(output)
    }

    private static func appendPlannedChange(
        key: String,
        name: String,
        target: String,
        current: String?,
        allowedDefaults: Set<String>,
        owned: [String: WineFontRegistryChange],
        changes: inout [WineFontRegistryChange],
        preserved: inout [String]
    ) {
        if let current, current.caseInsensitiveCompare(target) == .orderedSame { return }

        let identity = "\(key.lowercased())\u{0}\(name.lowercased())"
        let previousOwned = owned[identity]
        let isOwnedCurrentValue = previousOwned?.appliedValue.caseInsensitiveCompare(current ?? "") == .orderedSame
        let isAllowedDefault = current.map { currentValue in
            allowedDefaults.contains { $0.caseInsensitiveCompare(currentValue) == .orderedSame }
        } ?? false
        let mayReplace = current == nil || isAllowedDefault || isOwnedCurrentValue
        guard mayReplace else {
            preserved.append(name)
            return
        }

        changes.append(WineFontRegistryChange(
            key: key,
            name: name,
            previousValue: previousOwned == nil ? current : previousOwned?.previousValue,
            appliedValue: target
        ))
    }

    private static func merge(
        existing: [WineFontRegistryChange],
        applied: [WineFontRegistryChange]
    ) -> [WineFontRegistryChange] {
        var values = Dictionary(uniqueKeysWithValues: existing.map { ($0.identity, $0) })
        for change in applied { values[change.identity] = change }
        return values.values.sorted {
            "\($0.key)\u{0}\($0.name)".localizedStandardCompare("\($1.key)\u{0}\($1.name)") == .orderedAscending
        }
    }

    private static func registryValue(named name: String, in values: [String: String]) -> String? {
        WineRegistry.value(named: name, in: values)
    }

    private static func queryRegistryKey(
        _ key: String,
        wineBinary: String,
        prefixPath: String
    ) throws -> [String: String] {
        try mappingRegistryErrors {
            try WineRegistry.query(key: key, wineBinary: wineBinary, prefixPath: prefixPath, timeout: commandTimeout)
        }
    }

    private static func importRegistryValues(
        _ values: [(key: String, name: String, value: String?)],
        wineBinary: String,
        prefixPath: String
    ) throws {
        try mappingRegistryErrors {
            try WineRegistry.importValues(
                values.map { WineRegistryValue(key: $0.key, name: $0.name, value: $0.value) },
                wineBinary: wineBinary,
                prefixPath: prefixPath,
                timeout: commandTimeout
            )
        }
    }

    static func makeRegistryData(
        _ values: [(key: String, name: String, value: String?)]
    ) throws -> Data {
        guard let data = WineRegistry.makeImportData(
            values.map { WineRegistryValue(key: $0.key, name: $0.name, value: $0.value) }
        ) else {
            throw WineFontCompatibilityError.commandFailed(AppLanguage.text("无法生成 Unicode 注册表文件"))
        }
        return data
    }

    private static func mappingRegistryErrors<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as WineRegistryError {
            switch error {
            case .wineMissing: throw WineFontCompatibilityError.wineMissing
            case .commandTimedOut: throw WineFontCompatibilityError.commandTimedOut
            case .commandFailed(let detail): throw WineFontCompatibilityError.commandFailed(detail)
            }
        }
    }

    private static func recordURL(prefixPath: String) -> URL {
        URL(fileURLWithPath: prefixPath, isDirectory: true).appendingPathComponent(repairRecordName)
    }

    private static func loadRecord(prefixPath: String) throws -> WineFontRepairRecord {
        let data = try Data(contentsOf: recordURL(prefixPath: prefixPath))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(WineFontRepairRecord.self, from: data)
        guard record.version == WineFontRepairRecord.currentVersion else {
            throw WineFontCompatibilityError.recordReadFailed(AppLanguage.text("不支持的记录版本 {1}", "\(record.version)"))
        }
        return record
    }

    private static func saveRecord(_ record: WineFontRepairRecord, prefixPath: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(record).write(to: recordURL(prefixPath: prefixPath), options: .atomic)
    }
}
