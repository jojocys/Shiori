import Foundation

/// Decides when a Wine Steam client that Shiori started only to run a game
/// may be asked to quit. Steam is never quit while any game process remains,
/// and only after a grace period so it can finish cloud-save sync.
enum WineSteamAutoQuitPolicy {
    static let pollInterval: Duration = .seconds(5)
    /// Time without any game process before Steam is asked to quit.
    static let idleGrace: TimeInterval = 20
    /// How long a graceful `-shutdown` may take before Shiori gives up and
    /// leaves Steam running (it never force-kills a syncing client).
    static let shutdownTimeout: TimeInterval = 60
    static let shutdownArgument = "-shutdown"

    enum Observation: Equatable, Sendable {
        /// The Steam main client is gone (user quit it, or it exited).
        case clientGone
        /// A process other than Steam or Wine infrastructure is running.
        case gameRunning
        /// Only Steam and Wine infrastructure remain.
        case idle
        /// No game, but Steam is still syncing cloud saves or working on
        /// content (download, update, validation).
        case steamBusy
        /// The process table could not be read reliably.
        case unknown
    }

    enum Decision: Equatable, Sendable {
        case stopMonitoring
        case keepWaiting(idleSince: Date?)
        case requestShutdown
    }

    static func decide(_ observation: Observation, idleSince: Date?, now: Date) -> Decision {
        switch observation {
        case .clientGone:
            return .stopMonitoring
        case .gameRunning, .steamBusy, .unknown:
            return .keepWaiting(idleSince: nil)
        case .idle:
            guard let idleSince else { return .keepWaiting(idleSince: now) }
            return now.timeIntervalSince(idleSince) >= idleGrace ? .requestShutdown : .keepWaiting(idleSince: idleSince)
        }
    }
}

/// Signs that an idle-looking Steam client is still working. Seen in a real
/// session: the game exited at 16:40:39 and Steam's exit-time cloud upload
/// finished at 16:40:50, writing cloud_log.txt until then.
enum WineSteamActivity {
    /// cloud_log.txt / content_log.txt written this recently means sync or
    /// download work is still going on.
    static let logQuietPeriod: TimeInterval = 15
    static let logNames = ["cloud_log.txt", "content_log.txt"]

    /// EAppState bits for content work in progress (update running/started,
    /// uninstalling, backup, reconfiguring, validating, adding files,
    /// preallocating, downloading, staging, committing).
    static let busyStateMask: UInt64 = 256 | 1024 | 2048 | 4096 | 65_536 | 131_072 | 262_144
        | 524_288 | 1_048_576 | 2_097_152 | 4_194_304
    /// UpdatePaused: a paused download does not need Steam to stay open.
    static let pausedState: UInt64 = 512

    static func isBusy(logModificationDates: [Date?], stateFlags: [String], now: Date) -> Bool {
        if logModificationDates.contains(where: { date in
            date.map { now.timeIntervalSince($0) < logQuietPeriod } ?? false
        }) { return true }
        return stateFlags.contains { raw in
            guard let flags = UInt64(raw.trimmingCharacters(in: .whitespaces)) else { return false }
            return flags & busyStateMask != 0 && flags & pausedState == 0
        }
    }

    /// Reads only file dates and the small appmanifest files of this Steam.
    static func isBusy(context: WineSteamEntryContext, now: Date = Date(),
                       fileManager fm: FileManager = .default) -> Bool {
        let steamRoot = URL(fileURLWithPath: context.steamExePath).deletingLastPathComponent()
        let dates = logNames.map { name -> Date? in
            let url = steamRoot.appendingPathComponent("logs", isDirectory: true).appendingPathComponent(name)
            return (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
        let root = SteamLibraryManager.wineSteamappsURL(for: context)
        let libraries = [root] + SteamLibraryManager.steamappsURLsFromLibraryFolders(
            steamappsURL: root, winePrefixURL: URL(fileURLWithPath: context.prefixPath), fileManager: fm)
        var flags: [String] = []
        for library in libraries {
            let manifests = (try? fm.contentsOfDirectory(at: library, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]))?.filter {
                $0.lastPathComponent.hasPrefix("appmanifest_") && $0.pathExtension.lowercased() == "acf"
            } ?? []
            for manifest in manifests {
                guard let text = try? String(contentsOf: manifest, encoding: .utf8) else { continue }
                flags.append(contentsOf: stateFlagValues(in: text))
            }
        }
        return isBusy(logModificationDates: dates, stateFlags: flags, now: now)
    }

    static func stateFlagValues(in manifest: String) -> [String] {
        manifest.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "\"").map(String.init)
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            guard parts.count >= 2, parts[0] == "StateFlags" else { return nil }
            return parts[1]
        }
    }
}

/// How often the Steam library may be rescanned in the background. Scans
/// only matter while the user can see the result: none while Shiori is hidden
/// (for example behind a full-screen game), fewer while it is not frontmost.
enum SteamRefreshSchedule {
    static let tick: TimeInterval = 5
    static let activeInterval: TimeInterval = 5
    static let inactiveInterval: TimeInterval = 30

    static func interval(isAppActive: Bool, isWindowVisible: Bool) -> TimeInterval? {
        guard isWindowVisible else { return nil }
        return isAppActive ? activeInterval : inactiveInterval
    }

    static func shouldRefresh(now: Date, lastRefresh: Date?, isAppActive: Bool, isWindowVisible: Bool) -> Bool {
        guard let interval = interval(isAppActive: isAppActive, isWindowVisible: isWindowVisible) else { return false }
        guard let lastRefresh else { return true }
        // Timer ticks drift slightly; allow half a second of slack.
        return now.timeIntervalSince(lastRefresh) >= interval - 0.5
    }
}
