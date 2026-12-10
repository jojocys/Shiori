import Darwin
import Foundation

/// Reads the current user's processes in-process (proc_listpids + KERN_PROCARGS2)
/// so frequent probes need no ps/pgrep/lsof child processes. Only argument
/// lists and the single environment value asked for are decoded; environments
/// are never logged.
enum ProcessEnvironmentProbe {
    struct DecodedProcess: Sendable {
        var arguments: [String]
        var environment: [String]

        func environmentValue(_ key: String) -> String? {
            environment.first(where: { $0.hasPrefix(key + "=") }).map { String($0.dropFirst(key.utf8.count + 1)) }
        }

        /// Matches what `ps -o args=` prints: argv joined by single spaces.
        var commandLine: String { arguments.joined(separator: " ") }
    }

    /// nil when the process table cannot be read.
    static func currentUserPIDs() -> [Int32]? {
        var capacity = 1024
        while capacity <= 65_536 {
            var pids = [Int32](repeating: 0, count: capacity)
            let bytes = pids.withUnsafeMutableBytes {
                proc_listpids(UInt32(PROC_UID_ONLY), UInt32(getuid()), $0.baseAddress, Int32($0.count))
            }
            guard bytes >= 0 else { return nil }
            let count = Int(bytes) / MemoryLayout<Int32>.size
            // A full buffer may have been truncated: retry larger.
            if count < capacity {
                return pids.prefix(count).filter { $0 > 0 }
            }
            capacity *= 4
        }
        return nil
    }

    static func rawArguments(of pid: Int32) -> Data? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size >= 4, size <= 2_097_152 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        let result = bytes.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }
        guard result == 0 else { return nil }
        return Data(bytes.prefix(size))
    }

    static func decode(_ data: Data) -> DecodedProcess? {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return nil }
        let argc = bytes.prefix(4).enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << ($1.offset * 8) }
        guard argc > 0, argc <= 65_536 else { return nil }
        var offset = 4
        func skipString() -> Bool {
            guard offset < bytes.count, let end = bytes[offset...].firstIndex(of: 0) else { return false }
            offset = end + 1
            return true
        }
        guard skipString() else { return nil } // executable path
        while offset < bytes.count, bytes[offset] == 0 { offset += 1 }
        var arguments: [String] = []
        for _ in 0..<argc {
            let start = offset
            guard skipString() else { return nil }
            let argument = String(decoding: bytes[start..<(offset - 1)], as: UTF8.self)
            if !argument.isEmpty { arguments.append(argument) }
        }
        // Wine rewrites argv in place with the Windows command line and fills
        // the rest of the original argv area with NULs, so argc no longer
        // ends exactly at the environment. Skip that padding.
        while offset < bytes.count, bytes[offset] == 0 { offset += 1 }
        var environment: [String] = []
        while offset < bytes.count, bytes[offset] != 0 {
            let start = offset
            guard skipString() else { return nil }
            environment.append(String(decoding: bytes[start..<(offset - 1)], as: UTF8.self))
        }
        return DecodedProcess(arguments: arguments, environment: environment)
    }

    /// Processes whose inherited `WINEPREFIX` resolves to `prefix`, mapped to
    /// their command line. Wine passes the launcher's environment on to every
    /// process it creates in the Prefix (Steam, its web helpers and games), so
    /// this finds them without reading open-file tables. Processes started
    /// without `WINEPREFIX` are not found: callers keep an lsof fallback.
    static func winePrefixProcesses(prefix rawPrefix: String,
                                    pids: () -> [Int32]? = currentUserPIDs,
                                    read: (Int32) -> DecodedProcess? = readForPrefixMatch,
                                    canonical: (String) -> String = canonicalPath) -> [Int32: String]? {
        guard !rawPrefix.isEmpty else { return nil }
        let prefix = canonical(rawPrefix)
        guard prefix != "/" else { return nil }
        guard let all = pids() else { return nil }
        let own = getpid()
        var resolved: [String: String] = [:]
        var result: [Int32: String] = [:]
        for pid in all where pid != own {
            guard let process = read(pid), let value = process.environmentValue("WINEPREFIX"), !value.isEmpty else { continue }
            let path: String
            if let cached = resolved[value] { path = cached } else {
                path = canonical(value)
                resolved[value] = path
            }
            if path == prefix { result[pid] = process.commandLine }
        }
        return result
    }

    /// Like `decode`, but when Wine's rewritten command line holds more
    /// strings than the original argc the environment cannot be located
    /// exactly; then look for `WINEPREFIX=` among all strings after the
    /// executable path. A false match only makes Shiori more careful (it
    /// treats the process as part of the Prefix).
    static func readForPrefixMatch(_ pid: Int32) -> DecodedProcess? {
        // Most of the user's processes have no WINEPREFIX at all: skip them
        // before decoding every argument and environment string.
        guard let data = rawArguments(of: pid), data.range(of: winePrefixMarker) != nil,
              var process = decode(data) else { return nil }
        if process.environmentValue("WINEPREFIX") == nil,
           let value = anyStringValue(in: data, key: "WINEPREFIX") {
            process.environment.append("WINEPREFIX=" + value)
        }
        return process
    }

    private static let winePrefixMarker = Data("WINEPREFIX=".utf8)

    static func anyStringValue(in data: Data, key: String) -> String? {
        let marker = key + "="
        return data.dropFirst(4).split(separator: 0, omittingEmptySubsequences: true).dropFirst()
            .lazy.map { String(decoding: $0, as: UTF8.self) }
            .first(where: { $0.hasPrefix(marker) })
            .map { String($0.dropFirst(marker.utf8.count)) }
    }

    static func canonicalPath(_ path: String) -> String {
        SteamLibraryPathSafety.canonical(URL(fileURLWithPath: path)).path
    }
}
