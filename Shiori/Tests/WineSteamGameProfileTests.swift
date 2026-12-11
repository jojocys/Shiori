import XCTest
@testable import Shiori

final class WineSteamGameProfileTests: XCTestCase {
    func testKnownPresetAndExplicitUserRenderer() {
        XCTAssertEqual(WineSteamGameProfile.renderer(manual: nil, appID: "4150720", compatibilityEnabled: true), .directX11)
        XCTAssertEqual(WineSteamGameProfile.backend(manual: nil, appID: "4150720"), .dxvk)
        XCTAssertEqual(WineSteamGameProfile.backend(manual: .wined3d, appID: "4150720"), .wined3d)
        XCTAssertEqual(WineSteamGameProfile.renderer(manual: .gameDefault, appID: "4150720", compatibilityEnabled: true), .gameDefault)
        XCTAssertEqual(WineSteamGameProfile.renderer(manual: nil, appID: "4150720", compatibilityEnabled: false), .gameDefault)
        XCTAssertEqual(WineSteamGameProfile.renderer(manual: nil, appID: "999", compatibilityEnabled: true), .gameDefault)
        XCTAssertNil(WineSteamGameProfile.backend(manual: nil, appID: "999"))
    }

    func testRendererArgumentsAndProfilesAreScoped() {
        XCTAssertEqual(WineSteamLaunchRequest(gameAppID: "4150720", renderer: .directX11)?
            .arguments(clientPIDs: [42]), ["-applaunch", "4150720", "-dx11"])
        XCTAssertNotEqual(WineSteamGameProfile.key(appID: "4150720", prefix: "/example/a"),
                          WineSteamGameProfile.key(appID: "4150720", prefix: "/example/b"))
    }

    func testOnlyRecentGameSpecificReportsAndKnownErrorsAreDiagnosed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let report = root.appendingPathComponent("drive_c/users/user/AppData/Local/Example/Saved/Crashes/123/CrashContext.runtime-xml")
        try FileManager.default.createDirectory(at: report.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("<ErrorMessage>Unhandled Exception: 0xc06d007e</ErrorMessage>".utf8).write(to: report)
        XCTAssertEqual(WineSteamStartupDiagnostic.recent(installDir: "Example", prefix: root.path,
                                                         since: .distantPast), .missingWindowsLibrary)
        XCTAssertNil(WineSteamStartupDiagnostic.recent(installDir: "Another", prefix: root.path, since: .distantPast))
        XCTAssertNil(WineSteamStartupDiagnostic.recent(installDir: "Example", prefix: root.path, since: .distantFuture))
        XCTAssertEqual(WineSteamStartupDiagnostic.classify("<ErrorMessage>D3D12 failed to initialize</ErrorMessage>"), .d3d12)
        XCTAssertNil(WineSteamStartupDiagnostic.classify("<ErrorMessage>unknown</ErrorMessage><RHI>D3D12</RHI>"))
    }

    func testConfirmedModeIsReusedOnlyForTheSameEnvironment() throws {
        let settings = WineSteamGameProfile.Signature(gameBuild: "7", wineRuntime: "/wine|10", renderer: .directX11,
            d3d11Backend: .dxvk, compatibilityEnabled: true, nativeVCRuntime: true, cpuVideoOutput: true)
        let profile = WineSteamGameProfile(confirmed: settings)
        let data = try JSONEncoder().encode(profile)
        let saved = try JSONDecoder().decode(WineSteamGameProfile.self, from: data)
        var proposed = settings
        proposed.renderer = .gameDefault
        XCTAssertEqual(saved.resolve(proposed), settings)
        let explicit = WineSteamGameProfile(renderer: .gameDefault, confirmed: settings)
        XCTAssertEqual(explicit.resolve(proposed), proposed)
        let newBuild = WineSteamGameProfile.Signature(gameBuild: "8", wineRuntime: settings.wineRuntime,
            renderer: .gameDefault, d3d11Backend: .dxvk, compatibilityEnabled: true, nativeVCRuntime: true, cpuVideoOutput: true)
        XCTAssertEqual(saved.resolve(newBuild), newBuild)
    }

    func testMigrationRevertsOwnedGlobalD3D12BlocksAndKeepsUserChanges() throws {
        let settings = try JSONDecoder().decode(WineSteamCompatSettings.self,
            from: Data("{\"d3d12Policy\":\"preferD3D11\",\"cpuVideoOutput\":false}".utf8))
        XCTAssertFalse(settings.cpuVideoOutput)
        let key = WineSteamCompatibility.dllOverridesKey
        let state = WineSteamCompatibility.desiredState(settings: settings, prefix: URL(fileURLWithPath: "/example/prefix"),
                                                        layers: [:], perGame: [])
        let owned = ["d3d12", "d3d12core"].map {
            WineSteamCompatRegistryChange(key: key, name: $0, previousValue: nil, appliedValue: "")
        }
        let plan = WineSteamCompatibility.makeRegistryPlan(desired: state.registry,
            current: { _ in ["d3d12": "", "d3d12core": "builtin"] }, owned: owned)
        XCTAssertEqual(plan.revert, [WineRegistryValue(key: key, name: "d3d12", value: nil)])
        XCTAssertFalse(plan.apply.contains { $0.name == "d3d12" || $0.name == "d3d12core" })
    }
}
