import Foundation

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
