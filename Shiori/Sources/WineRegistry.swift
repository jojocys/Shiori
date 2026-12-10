import Foundation

/// 读写 Wine Prefix 注册表的共用工具。
/// 字体兼容修复与 Wine Steam 兼容层都通过这里生成 .reg、调用 `wine reg`，并解析 `user.reg`。
enum WineRegistryError: LocalizedError, Equatable {
    case wineMissing
    case commandTimedOut
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .wineMissing:
            return AppLanguage.text("未找到当前 Shiori 使用的 Wine 执行文件。")
        case .commandTimedOut:
            return AppLanguage.text("Wine 注册表命令超时。请结束该 Prefix 中卡住的 Windows 程序后重试。")
        case .commandFailed(let detail):
            return AppLanguage.text("Wine 注册表命令失败：{1}", "\(detail)")
        }
    }
}

struct WineRegistryValue: Hashable, Sendable {
    let key: String
    let name: String
    /// nil 表示删除该值。
    let value: String?
}

enum WineRegistry {
    static let defaultTimeout: TimeInterval = 30

    // MARK: - 纯函数（可单元测试）

    /// 解析 `wine reg query` 输出。`includeEmptyValues` 为 false 时忽略空字符串值（保持字体模块的旧行为）。
    static func parseQuery(_ output: String, includeEmptyValues: Bool = false) -> [String: String] {
        var values: [String: String] = [:]
        for line in output.split(whereSeparator: \Character.isNewline) {
            let parts = line.split(whereSeparator: \Character.isWhitespace).map(String.init)
            guard let typeIndex = parts.firstIndex(where: { $0.hasPrefix("REG_") }), typeIndex > 0 else { continue }
            let name = parts[..<typeIndex].joined(separator: " ")
            if typeIndex + 1 < parts.count {
                values[name] = parts[(typeIndex + 1)...].joined(separator: " ")
            } else if includeEmptyValues {
                values[name] = ""
            }
        }
        return values
    }

    static func value(named name: String, in values: [String: String]) -> String? {
        if let exact = values[name] { return exact }
        return values.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame })?.value
    }

    /// 生成可由 `wine reg import` 导入的 UTF-16LE（带 BOM）.reg 文件。
    static func makeImportData(_ values: [WineRegistryValue]) -> Data? {
        var lines = ["Windows Registry Editor Version 5.00", ""]
        let grouped = Dictionary(grouping: values) { $0.key }
        for key in grouped.keys.sorted() {
            lines.append("[\(expandedKey(key))]")
            for entry in (grouped[key] ?? []).sorted(by: { $0.name < $1.name }) {
                let name = escaped(entry.name)
                if let value = entry.value {
                    lines.append("\"\(name)\"=\"\(escaped(value))\"")
                } else {
                    lines.append("\"\(name)\"=-")
                }
            }
            lines.append("")
        }
        guard var data = lines.joined(separator: "\r\n").data(using: .utf16LittleEndian) else { return nil }
        data.insert(contentsOf: [0xff, 0xfe], at: 0)
        return data
    }

    static func expandedKey(_ key: String) -> String {
        if key.hasPrefix("HKCU\\") { return key.replacingOccurrences(of: "HKCU\\", with: "HKEY_CURRENT_USER\\") }
        if key.hasPrefix("HKLM\\") { return key.replacingOccurrences(of: "HKLM\\", with: "HKEY_LOCAL_MACHINE\\") }
        return key
    }

    static func escaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// 解析 Prefix 中的 `user.reg` 文本，只保留字符串值。
    /// 返回值以去掉 `HKCU\` 前缀、小写的键路径（单反斜杠）为键，值为 `名称(小写) -> 字符串`。
    /// 直接读取文件比逐个 `wine reg query` 快得多，适合每次启动 Steam 前的检查。
    static func parseUserRegistry(_ text: String) -> [String: [String: String]] {
        var result: [String: [String: String]] = [:]
        var currentKey: String?
        for rawLine in text.split(omittingEmptySubsequences: true, whereSeparator: \Character.isNewline) {
            let line = String(rawLine)
            if line.hasPrefix("[") {
                guard let close = line.lastIndex(of: "]") else { currentKey = nil; continue }
                let inner = String(line[line.index(after: line.startIndex)..<close])
                currentKey = unescapeRegistryText(inner).lowercased()
                if let currentKey, result[currentKey] == nil { result[currentKey] = [:] }
                continue
            }
            guard let key = currentKey, line.hasPrefix("\"") else { continue }
            guard let (name, rest) = parseQuotedPrefix(line) else { continue }
            guard rest.hasPrefix("=\"") else { continue } // 只处理 REG_SZ
            let valuePart = String(rest.dropFirst())
            guard let (value, _) = parseQuotedPrefix(valuePart) else { continue }
            result[key, default: [:]][name.lowercased()] = value
        }
        return result
    }

    /// 读取 `user.reg` 中某个 HKCU 键（如 `Software\Wine\DllOverrides`）的字符串值。
    static func userValues(_ parsed: [String: [String: String]], key: String) -> [String: String] {
        var normalized = key
        if normalized.hasPrefix("HKCU\\") { normalized = String(normalized.dropFirst(5)) }
        return parsed[normalized.lowercased()] ?? [:]
    }

    /// 解析行首的带引号字符串，返回内容与引号后的剩余部分。
    private static func parseQuotedPrefix(_ text: String) -> (String, String)? {
        guard text.first == "\"" else { return nil }
        var output = ""
        var index = text.index(after: text.startIndex)
        while index < text.endIndex {
            let character = text[index]
            if character == "\\" {
                let next = text.index(after: index)
                guard next < text.endIndex else { return nil }
                let escapedCharacter = text[next]
                switch escapedCharacter {
                case "n": output.append("\n")
                case "t": output.append("\t")
                case "x":
                    // \xNNNN：Wine 用于非 ASCII 字符的十六进制转义。
                    var hex = ""
                    var cursor = text.index(after: next)
                    while cursor < text.endIndex, hex.count < 4, text[cursor].isHexDigit {
                        hex.append(text[cursor])
                        cursor = text.index(after: cursor)
                    }
                    if let scalarValue = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(scalarValue) {
                        output.unicodeScalars.append(scalar)
                    }
                    index = cursor
                    continue
                default: output.append(escapedCharacter)
                }
                index = text.index(after: next)
                continue
            }
            if character == "\"" {
                return (output, String(text[text.index(after: index)...]))
            }
            output.append(character)
            index = text.index(after: index)
        }
        return nil
    }

    private static func unescapeRegistryText(_ text: String) -> String {
        text.replacingOccurrences(of: "\\\\", with: "\\")
    }

    // MARK: - Wine 命令

    static func query(
        key: String,
        wineBinary: String,
        prefixPath: String,
        timeout: TimeInterval = defaultTimeout
    ) throws -> [String: String] {
        let result = try run(wineBinary: wineBinary, arguments: ["reg", "query", key],
                             prefixPath: prefixPath, timeout: timeout)
        if result.status == 0 { return parseQuery(result.output) }
        let lower = result.output.lowercased()
        if lower.contains("unable to find") || lower.contains("not found") || lower.contains("找不到") {
            return [:]
        }
        throw WineRegistryError.commandFailed(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func importValues(
        _ values: [WineRegistryValue],
        wineBinary: String,
        prefixPath: String,
        timeout: TimeInterval = defaultTimeout
    ) throws {
        guard !values.isEmpty else { return }
        guard let data = makeImportData(values) else {
            throw WineRegistryError.commandFailed(AppLanguage.text("无法生成 Unicode 注册表文件"))
        }
        let registryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("shiori-registry-\(UUID().uuidString).reg")
        defer { try? FileManager.default.removeItem(at: registryURL) }
        do {
            try data.write(to: registryURL, options: .atomic)
        } catch {
            throw WineRegistryError.commandFailed(error.localizedDescription)
        }
        let result = try run(wineBinary: wineBinary, arguments: ["reg", "import", registryURL.path],
                             prefixPath: prefixPath, timeout: timeout)
        guard result.status == 0 else {
            throw WineRegistryError.commandFailed(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    static func run(
        wineBinary: String,
        arguments: [String],
        prefixPath: String,
        timeout: TimeInterval = defaultTimeout
    ) throws -> (status: Int32, output: String) {
        guard !wineBinary.isEmpty, FileManager.default.isExecutableFile(atPath: wineBinary) else {
            throw WineRegistryError.wineMissing
        }
        let process = Process()
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("shiori-wine-command-\(UUID().uuidString).log")
        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil),
              let outputHandle = try? FileHandle(forWritingTo: outputURL) else {
            throw WineRegistryError.commandFailed(AppLanguage.text("无法创建临时命令日志"))
        }
        defer {
            try? outputHandle.close()
            try? FileManager.default.removeItem(at: outputURL)
        }
        process.executableURL = URL(fileURLWithPath: wineBinary)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["WINEPREFIX"] = prefixPath
        environment["WINEDEBUG"] = "-all"
        environment["LANG"] = "C"
        environment["LC_ALL"] = "C"
        environment["MVK_CONFIG_LOG_LEVEL"] = "0"
        environment.removeValue(forKey: "WINEDLLOVERRIDES")
        process.environment = environment
        process.standardOutput = outputHandle
        process.standardError = outputHandle

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            throw WineRegistryError.commandFailed(error.localizedDescription)
        }
        guard finished.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            throw WineRegistryError.commandTimedOut
        }
        try? outputHandle.synchronize()
        let data = (try? Data(contentsOf: outputURL)) ?? Data()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}
