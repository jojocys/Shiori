import Foundation

enum WineSteamGameRenderer: String, Codable, Sendable {
    case gameDefault, directX11

    var arguments: [String] { self == .directX11 ? ["-dx11"] : [] }
}

struct WineSteamGameProfile: Codable, Equatable {
    var renderer: WineSteamGameRenderer?
    var confirmed: Signature?

    struct Signature: Codable, Equatable {
        let gameBuild: String
        let wineRuntime: String
        var renderer: WineSteamGameRenderer
        let d3d11Backend: WineGraphicsBackend
        let compatibilityEnabled: Bool
        let nativeVCRuntime: Bool
        let cpuVideoOutput: Bool
    }

    func resolve(_ proposed: Signature) -> Signature {
        guard renderer == nil, let confirmed else { return proposed }
        var validated = proposed
        validated.renderer = confirmed.renderer
        return validated == confirmed ? confirmed : proposed
    }

    static func key(appID: String, prefix: String) -> String {
        "\(SteamLibraryPathSafety.canonical(URL(fileURLWithPath: prefix)).path)\n\(appID)"
    }

    // The title is verified to support DX11. Its DXVK preset uses Wine's own DXGI.
    static let knownDX11AppIDs: Set<String> = ["4150720"]

    static func renderer(manual: WineSteamGameRenderer?, appID: String, compatibilityEnabled: Bool) -> WineSteamGameRenderer {
        if let manual { return manual }
        return compatibilityEnabled && knownDX11AppIDs.contains(appID) ? .directX11 : .gameDefault
    }

    static func backend(manual: WineGraphicsBackend?, appID: String) -> WineGraphicsBackend? {
        manual ?? (knownDX11AppIDs.contains(appID) ? .dxvk : nil)
    }
}

enum WineSteamStartupDiagnostic: Equatable, Sendable {
    case d3d12
    case missingWindowsLibrary

    static func classify(_ crashReport: String) -> Self? {
        guard let start = crashReport.range(of: "<ErrorMessage>"),
              let end = crashReport.range(of: "</ErrorMessage>", range: start.upperBound..<crashReport.endIndex) else { return nil }
        let message = crashReport[start.upperBound..<end.lowerBound].lowercased()
        let missing = message.contains("0xc06d007e") || message.contains("module not found")
        if (missing && message.contains("d3d12")) || message.contains("unable to launch with rhi 'd3d12'")
            || (message.contains("d3d12") && message.contains("failed to initialize")) {
            return .d3d12
        }
        return missing ? .missingWindowsLibrary : nil
    }

    // Look only at recent Unreal crash reports for this install name in this prefix.
    // A missing or ambiguous report is not evidence to try a renderer.
    static func recent(installDir: String, prefix: String, since: Date, fileManager: FileManager = .default) -> Self? {
        guard !installDir.isEmpty, installDir != ".", installDir != "..",
              !installDir.contains("/"), !installDir.contains("\\") else { return nil }
        let users = URL(fileURLWithPath: prefix).appendingPathComponent("drive_c/users", isDirectory: true)
        let homes = (try? fileManager.contentsOfDirectory(at: users, includingPropertiesForKeys: nil,
                                                         options: [.skipsHiddenFiles])) ?? []
        let reports = homes.flatMap { home in
            let folder = home.appendingPathComponent("AppData/Local").appendingPathComponent(installDir)
                .appendingPathComponent("Saved/Crashes")
            return (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                         options: [.skipsHiddenFiles])) ?? []
        }.compactMap { directory -> (url: URL, date: Date)? in
            let url = directory.appendingPathComponent("CrashContext.runtime-xml")
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let date = values.contentModificationDate, date >= since,
                  let size = values.fileSize, size < 1_000_000 else { return nil }
            return (url, date)
        }
        guard let latest = reports.max(by: { $0.date < $1.date }),
              let data = try? String(contentsOf: latest.url, encoding: .utf8) else { return nil }
        return classify(data)
    }

    var messageKey: String {
        switch self {
        case .d3d12: return "检测到 D3D12 启动错误。如果游戏支持 DX11，可以在该游戏的设置中试用 DX11。"
        case .missingWindowsLibrary: return "游戏启动时无法加载 Windows 组件。请查看游戏崩溃报告。"
        }
    }
}
