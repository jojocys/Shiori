import CryptoKit
import Darwin
import Foundation

/// Display names and configuration IDs may change or duplicate. Runtime identity
/// is the actual executable in its Wine Prefix, including filesystem aliases.
struct IndependentGameIdentity: Hashable, Sendable {
    let executable: String
    let prefix: String

    init?(_ game: GameEntry) {
        guard game.platform == .windows, !game.exePath.isEmpty, !game.prefixDir.isEmpty else { return nil }
        executable = SteamLibraryPathSafety.canonical(URL(fileURLWithPath: game.exePath)).path
        prefix = SteamLibraryPathSafety.canonical(URL(fileURLWithPath: game.prefixDir)).path
    }

    static let environmentKey = "SHIORI_GAME_INSTANCE"
    var token: String {
        let value = "\(prefix.utf8.count):\(prefix)\(executable.utf8.count):\(executable)"
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct GameLaunchResult {
    let logURL: URL
    let process: Process
}

enum IndependentGameProbeError: LocalizedError {
    case unavailable
    var errorDescription: String? { AppLanguage.text("暂时无法确认应用是否已在运行，请稍后重试。") }
}

enum IndependentGameProcessProbe {
    /// The launch token is inherited by children, so a short-lived Wine loader
    /// exiting does not release the game. It also survives a Shiori restart.
    /// Read only the required environment value; never log process environments.
    static func isRunning(_ identity: IndependentGameIdentity) throws -> Bool {
        let snapshot = WineSteamProcessService.execute(executable: "/bin/ps",
            args: ["-U", String(getuid()), "-o", "pid="])
        guard snapshot.exitCode == 0, !snapshot.timedOut, !snapshot.outputTruncated else {
            throw IndependentGameProbeError.unavailable
        }
        let token = identity.token
        for line in snapshot.output.split(whereSeparator: \.isNewline) {
            guard let pid = Int32(line.trimmingCharacters(in: .whitespaces)), pid > 0 else {
                throw IndependentGameProbeError.unavailable
            }
            if pid != getpid(), let data = arguments(of: pid),
               environmentValue(in: data, key: IndependentGameIdentity.environmentKey) == token,
               !isRuntimeService(in: data) {
                return true
            }
        }
        // Older launches have no token. Inspect their executable and Prefix
        // together; another game merely sharing the Prefix must not block this one.
        guard let existing = WineSteamProcessService.independentGamePIDsResult(
            executable: identity.executable, prefix: identity.prefix) else {
            throw IndependentGameProbeError.unavailable
        }
        return !existing.isEmpty
    }

    static func environmentValue(in data: Data, key: String) -> String? {
        decodedArguments(data)?.environment.first(where: { $0.hasPrefix(key + "=") })
            .map { String($0.dropFirst(key.utf8.count + 1)) }
    }

    static func isRuntimeService(in data: Data) -> Bool {
        guard let arguments = decodedArguments(data)?.arguments else { return false }
        let services: Set<String> = ["wineserver", "services.exe", "winedevice.exe", "wineboot.exe",
                                     "explorer.exe", "plugplay.exe", "svchost.exe", "rpcss.exe", "conhost.exe"]
        for argument in arguments {
            let path = argument.replacingOccurrences(of: "\\", with: "/").lowercased()
            if let end = path.range(of: ".exe")?.upperBound {
                let name = String(path[..<end]).split(separator: "/").last.map(String.init) ?? ""
                return services.contains(name.trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
            }
        }
        return arguments.first.map { services.contains(URL(fileURLWithPath: $0).lastPathComponent) } ?? false
    }

    private static func arguments(of pid: Int32) -> Data? {
        ProcessEnvironmentProbe.rawArguments(of: pid)
    }

    private static func decodedArguments(_ data: Data) -> (arguments: [String], environment: [String])? {
        ProcessEnvironmentProbe.decode(data).map { ($0.arguments, $0.environment) }
    }
}
