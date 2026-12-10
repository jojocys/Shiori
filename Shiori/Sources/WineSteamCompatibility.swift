import CryptoKit
import Foundation

// MARK: - 设置

enum WineGraphicsBackend: String, Codable, CaseIterable, Identifiable, Sendable {
    case dxmt
    case dxvk
    case wined3d

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dxmt: return "DXMT（Metal）"
        case .dxvk: return "DXVK（Vulkan/MoltenVK）"
        case .wined3d: return "WineD3D（关闭转换）"
        }
    }

    /// 该翻译层接管的 DLL。DXVK-macOS 只替换 d3d11/d3d10core，沿用 Wine 自带的 dxgi（与已验证的配置一致）。
    var dllNames: [String] {
        switch self {
        case .dxmt: return ["d3d11", "dxgi", "d3d10core"]
        case .dxvk: return ["d3d11", "d3d10core"]
        case .wined3d: return []
        }
    }

    static let allGraphicsDLLs = ["d3d11", "dxgi", "d3d10core"]
}

enum WineD3D12Policy: String, Codable, CaseIterable, Identifiable, Sendable {
    case preferD3D11
    case allow

    var id: String { rawValue }
}

struct WineSteamCompatSettings: Codable, Equatable, Sendable {
    /// 默认 DXMT：直接翻译到 Metal，在 Apple Silicon 上的性能与 D3D11 覆盖面都优于已停止更新的
    /// DXVK-macOS（经 MoltenVK）。DXMT 不可用时自动退到 DXVK，再退到 WineD3D。
    static let defaultBackend: WineGraphicsBackend = .dxmt

    var enabled = true
    var vcRuntimeNativeFirst = true
    var d3d11Backend: WineGraphicsBackend = Self.defaultBackend
    var d3d12Policy: WineD3D12Policy = .preferD3D11
    var cpuVideoOutput = true
    var diagnosticLogging = false
    /// Steam AppID → 单个游戏使用的图形后端；未列出的游戏跟随全局设置。
    var perGameBackend: [String: WineGraphicsBackend] = [:]

    init() {}

    private enum CodingKeys: String, CodingKey {
        case enabled, vcRuntimeNativeFirst, d3d11Backend, d3d12Policy, cpuVideoOutput, diagnosticLogging, perGameBackend
    }

    init(from decoder: Decoder) throws {
        let defaults = WineSteamCompatSettings()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? defaults.enabled
        vcRuntimeNativeFirst = try container.decodeIfPresent(Bool.self, forKey: .vcRuntimeNativeFirst) ?? defaults.vcRuntimeNativeFirst
        d3d11Backend = (try? container.decodeIfPresent(WineGraphicsBackend.self, forKey: .d3d11Backend)) ?? defaults.d3d11Backend
        d3d12Policy = (try? container.decodeIfPresent(WineD3D12Policy.self, forKey: .d3d12Policy)) ?? defaults.d3d12Policy
        cpuVideoOutput = try container.decodeIfPresent(Bool.self, forKey: .cpuVideoOutput) ?? defaults.cpuVideoOutput
        diagnosticLogging = try container.decodeIfPresent(Bool.self, forKey: .diagnosticLogging) ?? defaults.diagnosticLogging
        perGameBackend = (try? container.decodeIfPresent([String: WineGraphicsBackend].self, forKey: .perGameBackend)) ?? [:]
    }
}

// MARK: - 翻译层组件

struct WineCompatLayerSource: Equatable, Sendable {
    let backend: WineGraphicsBackend
    /// DLL 名（不含扩展名）→ 文件
    let x64: [String: URL]
    let x86: [String: URL]
}

enum WineCompatLayers {
    /// 发布包内：Contents/Resources/CompatLayers/{dxmt,dxvk}/{x64,x86}/*.dll
    static var bundledRoot: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("CompatLayers", isDirectory: true)
    }

    /// 由 wine 可执行文件推出 `lib/wine` 目录（bin/wine → ../lib/wine）。
    static func wineLibraryDirectory(wineBinary: String) -> URL {
        URL(fileURLWithPath: wineBinary).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("lib/wine", isDirectory: true)
    }

    static let wineBuiltinMarker = Data("Wine builtin DLL".utf8)

    /// Wine recognises its own builtin PE DLLs by this text at offset 0x40.
    static func isWineBuiltinDLL(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 0x40 + wineBuiltinMarker.count),
              head.count == 0x40 + wineBuiltinMarker.count else { return false }
        return head.prefix(2) == Data("MZ".utf8) && head.suffix(wineBuiltinMarker.count) == wineBuiltinMarker
    }

    static func locate(_ backend: WineGraphicsBackend, root: URL?, wineLibraryDirectory: URL?,
                       fileManager fm: FileManager = .default) -> WineCompatLayerSource? {
        guard backend != .wined3d, let root else { return nil }
        let base = root.appendingPathComponent(backend.rawValue, isDirectory: true)
        func files(_ arch: String) -> [String: URL]? {
            let dir = base.appendingPathComponent(arch, isDirectory: true)
            var result: [String: URL] = [:]
            for name in backend.dllNames {
                let url = dir.appendingPathComponent("\(name).dll")
                // A builtin-marked copy is useless here: Wine loads its own
                // WineD3D instead of one in system32, and refuses one beside a
                // game exe under a "native" override, so the game cannot start.
                guard fm.fileExists(atPath: url.path), !isWineBuiltinDLL(url) else { return nil }
                result[name] = url
            }
            return result
        }
        guard let x64 = files("x64") else { return nil }
        if backend == .dxmt {
            // DXMT 的 PE DLL 依赖内置 Wine 里的 winemetal.so；缺失时视为不可用。
            guard let libDir = wineLibraryDirectory,
                  fm.fileExists(atPath: libDir.appendingPathComponent("x86_64-unix/winemetal.so").path) else {
                return nil
            }
        }
        return WineCompatLayerSource(backend: backend, x64: x64, x86: files("x86") ?? [:])
    }
}

// MARK: - 记录与报告

struct WineSteamCompatRegistryChange: Codable, Hashable, Sendable {
    let key: String
    let name: String
    let previousValue: String?
    let appliedValue: String

    var identity: String { WineSteamCompatibility.identity(key: key, name: name) }
}

struct WineSteamCompatFileChange: Codable, Hashable, Sendable {
    let path: String
    let appliedSHA256: String
    let backupPath: String?
}

struct WineSteamCompatRecord: Codable, Sendable {
    static let currentVersion = 1

    var version: Int
    var updatedAt: Date
    var fingerprint: String
    var registry: [WineSteamCompatRegistryChange]
    var files: [WineSteamCompatFileChange]
    var preserved: [String]
    var unavailable: [String]
}

struct WineSteamCompatReport: Sendable {
    var summary: String
    var appliedCount: Int
    var revertedCount: Int
    var preserved: [String]
    var unavailable: [String]
    var upToDate: Bool
}

enum WineSteamCompatError: LocalizedError {
    case prefixNotInitialized
    case recordReadFailed(String)
    case fileOperationFailed(String)
    case registry(WineRegistryError)

    var errorDescription: String? {
        switch self {
        case .prefixNotInitialized:
            return AppLanguage.text("Wine Steam Prefix 尚未初始化（缺少 user.reg）。首次启动 Steam 后会自动应用。")
        case .recordReadFailed(let detail):
            return AppLanguage.text("无法读取兼容层记录：{1}。未修改 Prefix。", "\(detail)")
        case .fileOperationFailed(let detail):
            return AppLanguage.text("复制兼容层文件失败：{1}", "\(detail)")
        case .registry(let error):
            return error.errorDescription
        }
    }
}

/// 单个游戏覆盖的目标：游戏 exe 及其架构。
struct WineSteamCompatExecutable: Hashable, Sendable {
    let url: URL
    let is64Bit: Bool
}

struct WineSteamCompatPerGameTarget: Hashable, Sendable {
    let appID: String
    let backend: WineGraphicsBackend
    let executables: [WineSteamCompatExecutable]
}

struct WineSteamCompatDesiredFile: Hashable, Sendable {
    let destination: URL
    let source: URL
    /// system32 中原有的 Wine 占位 DLL 可以备份后替换；游戏目录中别人放的文件则保留。
    let replaceUnowned: Bool
}

struct WineSteamCompatDesiredState: Sendable {
    var registry: [WineRegistryValue] = []
    var files: [WineSteamCompatDesiredFile] = []
    var unavailable: [String] = []
}

struct WineSteamCompatRegistryPlan: Equatable, Sendable {
    var apply: [WineSteamCompatRegistryChange] = []
    var revert: [WineRegistryValue] = []
    var owned: [WineSteamCompatRegistryChange] = []
    var preserved: [String] = []
}

// MARK: - 兼容层

enum WineSteamCompatibility {
    static let dllOverridesKey = "HKCU\\Software\\Wine\\DllOverrides"
    static let mediaFoundationKey = "HKCU\\Software\\Wine\\Shiori\\MediaFoundation"
    static let hardwareVideoOutputName = "HardwareVideoOutput"

    static let vcRuntimeDLLs = [
        "msvcp140", "msvcp140_1", "msvcp140_2", "msvcp140_atomic_wait",
        "vcruntime140", "vcruntime140_1", "concrt140", "vcomp140"
    ]
    static let d3d12DLLs = ["d3d12", "d3d12core"]
    /// Steam 客户端自身的进程不使用翻译层，避免影响商店、好友等内嵌网页界面。
    static let steamClientExecutables = ["steam.exe", "steamwebhelper.exe", "steamservice.exe", "gameoverlayui.exe"]

    static let recordName = ".shiori-steam-compat.json"
    static let backupDirectoryName = ".shiori-steam-compat-backup"
    static let registryTimeout: TimeInterval = 60

    static func appDefaultsKey(executable: String) -> String {
        "HKCU\\Software\\Wine\\AppDefaults\\\(executable)\\DllOverrides"
    }

    static func identity(key: String, name: String) -> String {
        "\(key.lowercased())\u{0}\(name.lowercased())"
    }

    // MARK: 期望状态（纯函数）

    static func desiredState(
        settings: WineSteamCompatSettings,
        prefix: URL,
        layers: [WineGraphicsBackend: WineCompatLayerSource],
        perGame: [WineSteamCompatPerGameTarget]
    ) -> WineSteamCompatDesiredState {
        var state = WineSteamCompatDesiredState()
        guard settings.enabled else { return state }

        if settings.vcRuntimeNativeFirst {
            for dll in vcRuntimeDLLs {
                state.registry.append(WineRegistryValue(key: dllOverridesKey, name: dll, value: "native,builtin"))
            }
        }

        let effectiveGlobal = effectiveBackend(for: settings.d3d11Backend, layers: layers)
        if settings.d3d11Backend != .wined3d, effectiveGlobal != settings.d3d11Backend {
            state.unavailable.append(settings.d3d11Backend.title)
        }
        if effectiveGlobal != .wined3d {
            if let source = layers[effectiveGlobal] {
                let windows = prefix.appendingPathComponent("drive_c/windows", isDirectory: true)
                for dll in effectiveGlobal.dllNames {
                    state.registry.append(WineRegistryValue(key: dllOverridesKey, name: dll, value: "native,builtin"))
                    if let file = source.x64[dll] {
                        state.files.append(WineSteamCompatDesiredFile(
                            destination: windows.appendingPathComponent("system32/\(dll).dll"),
                            source: file, replaceUnowned: true))
                    }
                    if let file = source.x86[dll] {
                        state.files.append(WineSteamCompatDesiredFile(
                            destination: windows.appendingPathComponent("syswow64/\(dll).dll"),
                            source: file, replaceUnowned: true))
                    }
                }
                for executable in steamClientExecutables {
                    for dll in effectiveGlobal.dllNames {
                        state.registry.append(WineRegistryValue(
                            key: appDefaultsKey(executable: executable), name: dll, value: "builtin"))
                    }
                }
            }
        }

        if settings.d3d12Policy == .preferD3D11 {
            // 空字符串表示禁用：引擎检测不到 D3D12 后改走 D3D11。
            for dll in d3d12DLLs {
                state.registry.append(WineRegistryValue(key: dllOverridesKey, name: dll, value: ""))
            }
        }

        state.registry.append(WineRegistryValue(
            key: mediaFoundationKey, name: hardwareVideoOutputName,
            value: settings.cpuVideoOutput ? "N" : "Y"))

        for target in perGame where target.backend != effectiveGlobal {
            let source = target.backend == .wined3d ? nil : layers[target.backend]
            if target.backend != .wined3d, source == nil {
                if !state.unavailable.contains(target.backend.title) { state.unavailable.append(target.backend.title) }
                continue
            }
            for executable in target.executables {
                let key = appDefaultsKey(executable: executable.url.lastPathComponent)
                for dll in WineGraphicsBackend.allGraphicsDLLs {
                    if let source, target.backend.dllNames.contains(dll) {
                        state.registry.append(WineRegistryValue(key: key, name: dll, value: "native"))
                        let files = executable.is64Bit ? source.x64 : source.x86
                        if let file = files[dll] {
                            state.files.append(WineSteamCompatDesiredFile(
                                destination: executable.url.deletingLastPathComponent().appendingPathComponent("\(dll).dll"),
                                source: file, replaceUnowned: false))
                        }
                    } else {
                        state.registry.append(WineRegistryValue(key: key, name: dll, value: "builtin"))
                    }
                }
            }
        }

        // 同一键值出现多次时，以最后一次为准。
        var seen: [String: Int] = [:]
        var deduped: [WineRegistryValue] = []
        for value in state.registry {
            let id = identity(key: value.key, name: value.name)
            if let index = seen[id] { deduped[index] = value } else { seen[id] = deduped.count; deduped.append(value) }
        }
        state.registry = deduped
        var seenFiles = Set<String>()
        state.files = state.files.filter { seenFiles.insert($0.destination.standardizedFileURL.path.lowercased()).inserted }
        return state
    }

    /// 所选翻译层缺失时的退路：另一个翻译层优先，最后才是 WineD3D。
    static func effectiveBackend(
        for requested: WineGraphicsBackend,
        layers: [WineGraphicsBackend: WineCompatLayerSource]
    ) -> WineGraphicsBackend {
        guard requested != .wined3d else { return .wined3d }
        if layers[requested] != nil { return requested }
        let alternative: WineGraphicsBackend = requested == .dxmt ? .dxvk : .dxmt
        return layers[alternative] != nil ? alternative : .wined3d
    }

    // MARK: 注册表计划（纯函数）

    static func makeRegistryPlan(
        desired: [WineRegistryValue],
        current: (String) -> [String: String],
        owned: [WineSteamCompatRegistryChange]
    ) -> WineSteamCompatRegistryPlan {
        var plan = WineSteamCompatRegistryPlan()
        let ownedByID = Dictionary(owned.map { ($0.identity, $0) }, uniquingKeysWith: { _, last in last })
        var desiredIDs = Set<String>()

        for entry in desired {
            guard let target = entry.value else { continue }
            let id = identity(key: entry.key, name: entry.name)
            desiredIDs.insert(id)
            let currentValue = WineRegistry.value(named: entry.name, in: current(entry.key))
            let previous = ownedByID[id]

            if let currentValue, currentValue.caseInsensitiveCompare(target) == .orderedSame {
                if let previous {
                    plan.owned.append(WineSteamCompatRegistryChange(
                        key: entry.key, name: entry.name, previousValue: previous.previousValue, appliedValue: target))
                }
                continue
            }
            let ownsCurrent = previous.map { owner in
                currentValue.map { owner.appliedValue.caseInsensitiveCompare($0) == .orderedSame } ?? false
            } ?? false
            if currentValue == nil || ownsCurrent {
                let change = WineSteamCompatRegistryChange(
                    key: entry.key, name: entry.name,
                    previousValue: ownsCurrent ? previous?.previousValue : nil,
                    appliedValue: target)
                plan.apply.append(change)
                plan.owned.append(change)
            } else {
                plan.preserved.append("\(shortKey(entry.key))\\\(entry.name)")
            }
        }

        for change in owned where !desiredIDs.contains(change.identity) {
            let currentValue = WineRegistry.value(named: change.name, in: current(change.key))
            guard let currentValue, currentValue.caseInsensitiveCompare(change.appliedValue) == .orderedSame else {
                continue // 已被用户或其他工具改动：不再归 Shiori 管理，也不回滚。
            }
            plan.revert.append(WineRegistryValue(key: change.key, name: change.name, value: change.previousValue))
        }
        return plan
    }

    static func shortKey(_ key: String) -> String {
        key.replacingOccurrences(of: "HKCU\\Software\\Wine\\", with: "")
    }

    // MARK: 游戏 exe

    private static let ignoredExecutableHints = [
        "vc_redist", "vcredist", "dxsetup", "dxwebsetup", "crashreport", "crashhandler", "unitycrashhandler",
        "prereqsetup", "dotnet", "ndp4", "physx", "oalinst", "uninstall", "unins000"
    ]

    /// 列出游戏安装目录内需要覆盖的主程序，跳过运行库安装器与崩溃报告器。
    static func executableTargets(installPath: String) -> [WineSteamCompatExecutable] {
        guard !installPath.isEmpty else { return [] }
        return WineDockIcons.executables(in: [URL(fileURLWithPath: installPath, isDirectory: true)])
            .filter { url in
                let name = url.lastPathComponent.lowercased()
                return !ignoredExecutableHints.contains { name.contains($0) }
            }
            .compactMap { url in
                peMachineIs64Bit(url).map { WineSteamCompatExecutable(url: url, is64Bit: $0) }
            }
    }

    /// 读取 PE 头的 Machine 字段：0x8664 → 64 位，0x14c → 32 位；不是 PE 时返回 nil。
    static func peMachineIs64Bit(_ url: URL) -> Bool? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 64), header.count == 64,
              header[0] == 0x4d, header[1] == 0x5a else { return nil }
        let peOffset = UInt64(header[0x3c]) | UInt64(header[0x3d]) << 8 | UInt64(header[0x3e]) << 16 | UInt64(header[0x3f]) << 24
        guard (try? handle.seek(toOffset: peOffset)) != nil,
              let pe = try? handle.read(upToCount: 6), pe.count == 6,
              pe[0] == 0x50, pe[1] == 0x45, pe[2] == 0, pe[3] == 0 else { return nil }
        let machine = UInt16(pe[4]) | UInt16(pe[5]) << 8
        switch machine {
        case 0x8664, 0xaa64: return true
        case 0x014c: return false
        default: return nil
        }
    }

    // MARK: 应用 / 还原

    static func recordURL(prefix: URL) -> URL { prefix.appendingPathComponent(recordName) }

    static func loadRecord(prefix: URL) throws -> WineSteamCompatRecord? {
        let url = recordURL(prefix: prefix)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let record = try decoder.decode(WineSteamCompatRecord.self, from: Data(contentsOf: url))
            guard record.version == WineSteamCompatRecord.currentVersion else {
                throw WineSteamCompatError.recordReadFailed(AppLanguage.text("不支持的记录版本 {1}", "\(record.version)"))
            }
            return record
        } catch let error as WineSteamCompatError {
            throw error
        } catch {
            throw WineSteamCompatError.recordReadFailed(error.localizedDescription)
        }
    }

    private static func saveRecord(_ record: WineSteamCompatRecord, prefix: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(record).write(to: recordURL(prefix: prefix), options: .atomic)
    }

    static func fingerprint(desired: WineSteamCompatDesiredState, sourceDigests: [String: String]) -> String {
        var lines = ["v\(WineSteamCompatRecord.currentVersion)"]
        lines += desired.registry.map { "r|\($0.key)|\($0.name)|\($0.value ?? "-")" }.sorted()
        lines += desired.files.map { "f|\($0.destination.path)|\(sourceDigests[$0.source.path] ?? "?")" }.sorted()
        lines += desired.unavailable.map { "u|\($0)" }.sorted()
        let digest = SHA256.hash(data: Data(lines.joined(separator: "\n").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 幂等地把 Prefix 调整到设置所描述的状态。`force` 为 false 且记录指纹一致时直接返回。
    @discardableResult
    static func ensure(
        prefix: URL,
        wineBinary: String,
        settings: WineSteamCompatSettings,
        layers: [WineGraphicsBackend: WineCompatLayerSource],
        perGame: [WineSteamCompatPerGameTarget],
        force: Bool = false
    ) throws -> WineSteamCompatReport {
        let desired = desiredState(settings: settings, prefix: prefix, layers: layers, perGame: perGame)
        return try apply(desired: desired, prefix: prefix, wineBinary: wineBinary, force: force, removeRecordWhenEmpty: !settings.enabled)
    }

    /// 撤销 Shiori 写入的全部兼容设置（只回滚仍保持 Shiori 写入值的项）。
    @discardableResult
    static func restoreAll(prefix: URL, wineBinary: String) throws -> WineSteamCompatReport {
        try apply(desired: WineSteamCompatDesiredState(), prefix: prefix, wineBinary: wineBinary,
                  force: true, removeRecordWhenEmpty: true)
    }

    private static func apply(
        desired: WineSteamCompatDesiredState,
        prefix: URL,
        wineBinary: String,
        force: Bool,
        removeRecordWhenEmpty: Bool
    ) throws -> WineSteamCompatReport {
        let fm = FileManager.default
        let userRegURL = prefix.appendingPathComponent("user.reg")
        guard fm.fileExists(atPath: userRegURL.path) else { throw WineSteamCompatError.prefixNotInitialized }

        let existing = try loadRecord(prefix: prefix)
        var digests: [String: String] = [:]
        for file in desired.files where digests[file.source.path] == nil {
            digests[file.source.path] = sha256(file.source) ?? "missing"
        }
        let print = fingerprint(desired: desired, sourceDigests: digests)

        if !force, let existing, existing.fingerprint == print,
           existing.files.allSatisfy({ sha256(URL(fileURLWithPath: $0.path)) == $0.appliedSHA256 }) {
            return WineSteamCompatReport(summary: AppLanguage.text("Wine Steam 兼容层已就绪。"), appliedCount: 0, revertedCount: 0,
                                         preserved: existing.preserved, unavailable: existing.unavailable, upToDate: true)
        }
        if desired.registry.isEmpty, desired.files.isEmpty, existing == nil {
            return WineSteamCompatReport(summary: AppLanguage.text("Wine Steam 兼容层未启用。"), appliedCount: 0, revertedCount: 0,
                                         preserved: [], unavailable: [], upToDate: true)
        }

        // 1. 文件
        var fileOutcome = try applyFiles(desired.files, owned: existing?.files ?? [], digests: digests, prefix: prefix)

        // 2. 注册表（直接解析 user.reg 读取当前值，一次 reg import 写入）
        let userRegText = (try? String(contentsOf: userRegURL, encoding: .utf8)) ?? ""
        let parsed = WineRegistry.parseUserRegistry(userRegText)
        let plan = makeRegistryPlan(desired: desired.registry,
                                    current: { WineRegistry.userValues(parsed, key: $0) },
                                    owned: existing?.registry ?? [])
        let writes = plan.apply.map { WineRegistryValue(key: $0.key, name: $0.name, value: $0.appliedValue) } + plan.revert
        var registryError: WineRegistryError?
        do {
            try WineRegistry.importValues(writes, wineBinary: wineBinary, prefixPath: prefix.path, timeout: registryTimeout)
        } catch let error as WineRegistryError {
            registryError = error
        }

        // 3. 记录：注册表写入失败时，保留旧的注册表归属，避免误认为已写入。
        let ownedRegistry: [WineSteamCompatRegistryChange]
        if registryError == nil {
            ownedRegistry = plan.owned
        } else {
            ownedRegistry = existing?.registry ?? []
        }
        let preserved = (plan.preserved + fileOutcome.preserved).sorted()
        let record = WineSteamCompatRecord(
            version: WineSteamCompatRecord.currentVersion,
            updatedAt: Date(),
            fingerprint: registryError == nil ? print : "",
            registry: ownedRegistry,
            files: fileOutcome.owned,
            preserved: preserved,
            unavailable: desired.unavailable)
        if removeRecordWhenEmpty, record.registry.isEmpty, record.files.isEmpty {
            try? fm.removeItem(at: recordURL(prefix: prefix))
            try? fm.removeItem(at: prefix.appendingPathComponent(backupDirectoryName))
        } else {
            do { try saveRecord(record, prefix: prefix) } catch {
                throw WineSteamCompatError.fileOperationFailed(AppLanguage.text("无法保存回滚记录：{1}", "\(error.localizedDescription)"))
            }
        }
        if let registryError { throw WineSteamCompatError.registry(registryError) }

        fileOutcome.applied += plan.apply.count
        fileOutcome.reverted += plan.revert.count
        var parts: [String] = []
        if fileOutcome.applied > 0 { parts.append(AppLanguage.text("写入 {1} 项", "\(fileOutcome.applied)")) }
        if fileOutcome.reverted > 0 { parts.append(AppLanguage.text("撤销 {1} 项", "\(fileOutcome.reverted)")) }
        if !preserved.isEmpty { parts.append(AppLanguage.text("保留 {1} 项用户设置", "\(preserved.count)")) }
        if !desired.unavailable.isEmpty { parts.append(AppLanguage.text("缺少组件：{1}", "\(desired.unavailable.joined(separator: "、"))")) }
        let summary = parts.isEmpty ? AppLanguage.text("Wine Steam 兼容层已就绪。") : AppLanguage.text("Wine Steam 兼容层：{1}。", "\(parts.joined(separator: "，"))")
        return WineSteamCompatReport(summary: summary, appliedCount: fileOutcome.applied, revertedCount: fileOutcome.reverted,
                                     preserved: preserved, unavailable: desired.unavailable, upToDate: false)
    }

    private struct FileOutcome {
        var owned: [WineSteamCompatFileChange] = []
        var preserved: [String] = []
        var applied = 0
        var reverted = 0
    }

    private static func applyFiles(
        _ desired: [WineSteamCompatDesiredFile],
        owned: [WineSteamCompatFileChange],
        digests: [String: String],
        prefix: URL
    ) throws -> FileOutcome {
        let fm = FileManager.default
        var outcome = FileOutcome()
        let ownedByPath = Dictionary(owned.map { ($0.path.lowercased(), $0) }, uniquingKeysWith: { _, last in last })
        var desiredPaths = Set<String>()
        let backupDir = prefix.appendingPathComponent(backupDirectoryName, isDirectory: true)

        for file in desired {
            let destination = file.destination.standardizedFileURL
            let key = destination.path.lowercased()
            desiredPaths.insert(key)
            guard fm.fileExists(atPath: destination.deletingLastPathComponent().path) else { continue }
            guard let sourceSHA = digests[file.source.path], sourceSHA != "missing" else { continue }
            let previous = ownedByPath[key]
            let currentSHA = fm.fileExists(atPath: destination.path) ? sha256(destination) : nil

            if currentSHA == sourceSHA {
                if let previous { outcome.owned.append(previous) }
                continue
            }
            var backupPath = previous?.backupPath
            if let currentSHA {
                if let previous, previous.appliedSHA256 == currentSHA {
                    // 由 Shiori 放置的旧版本：直接更新。
                } else if file.replaceUnowned {
                    do {
                        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
                        let backup = backupDir.appendingPathComponent("\(UUID().uuidString)-\(destination.lastPathComponent)")
                        try fm.copyItem(at: destination, to: backup)
                        backupPath = backup.path
                    } catch {
                        throw WineSteamCompatError.fileOperationFailed(error.localizedDescription)
                    }
                } else {
                    outcome.preserved.append(destination.path)
                    continue
                }
            }
            do {
                let staged = destination.deletingLastPathComponent()
                    .appendingPathComponent(".shiori-\(UUID().uuidString).tmp")
                try fm.copyItem(at: file.source, to: staged)
                _ = try fm.replaceItemAt(destination, withItemAt: staged)
            } catch {
                throw WineSteamCompatError.fileOperationFailed(error.localizedDescription)
            }
            outcome.owned.append(WineSteamCompatFileChange(path: destination.path, appliedSHA256: sourceSHA, backupPath: backupPath))
            outcome.applied += 1
        }

        for change in owned where !desiredPaths.contains(change.path.lowercased()) {
            let url = URL(fileURLWithPath: change.path)
            let exists = fm.fileExists(atPath: url.path)
            if exists, sha256(url) != change.appliedSHA256 { continue } // 已被替换：不动。
            do {
                if let backup = change.backupPath, fm.fileExists(atPath: backup) {
                    if exists {
                        _ = try fm.replaceItemAt(url, withItemAt: URL(fileURLWithPath: backup))
                    } else {
                        try fm.moveItem(at: URL(fileURLWithPath: backup), to: url)
                    }
                } else if exists {
                    try fm.removeItem(at: url)
                }
                outcome.reverted += 1
            } catch {
                throw WineSteamCompatError.fileOperationFailed(error.localizedDescription)
            }
        }
        return outcome
    }
}
