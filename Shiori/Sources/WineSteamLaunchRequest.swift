enum WineSteamLaunchRequest: Equatable {
    case openClient
    case prepareClientForGame
    case installedGame(UInt32, WineSteamGameRenderer)
    case clientURL(String)

    init?(gameAppID: String, renderer: WineSteamGameRenderer = .gameDefault) {
        guard gameAppID.utf8.allSatisfy({ (48...57).contains($0) }),
              let appID = UInt32(gameAppID), appID > 0 else { return nil }
        self = .installedGame(appID, renderer)
    }

    // nil means the game flow can reuse the existing client silently.
    func arguments(clientPIDs: Set<Int32>) -> [String]? {
        let startup = ["-no-cef-sandbox", "-foreground"]
        switch self {
        case .openClient:
            return startup + WineSteamDockReopenPolicy.clientEntryArguments(steamMainClientPIDs: clientPIDs)
        case .prepareClientForGame:
            return clientPIDs.isEmpty ? startup : nil
        case .installedGame(let appID, let renderer):
            let launch = ["-applaunch", String(appID)] + renderer.arguments
            return clientPIDs.isEmpty ? startup + launch : launch
        case .clientURL(let url):
            return startup + [url]
        }
    }

    func relaysGame(toRunningClient clientRunning: Bool) -> Bool {
        guard clientRunning, case .installedGame = self else { return false }
        return true
    }
}
