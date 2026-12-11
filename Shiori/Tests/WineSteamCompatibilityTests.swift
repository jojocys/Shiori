import Foundation
@testable import Shiori
import XCTest

final class WineSteamCompatibilityTests: XCTestCase {
    private let prefix = URL(fileURLWithPath: "/tmp/shiori-test-prefix", isDirectory: true)

    private func layer(_ backend: WineGraphicsBackend, root: URL = URL(fileURLWithPath: "/layers")) -> WineCompatLayerSource {
        let x64 = Dictionary(uniqueKeysWithValues: backend.dllNames.map {
            ($0, root.appendingPathComponent("\(backend.rawValue)/x64/\($0).dll"))
        })
        let x86 = Dictionary(uniqueKeysWithValues: backend.dllNames.map {
            ($0, root.appendingPathComponent("\(backend.rawValue)/x86/\($0).dll"))
        })
        return WineCompatLayerSource(backend: backend, x64: x64, x86: x86)
    }

    private func value(_ state: WineSteamCompatDesiredState, key: String, name: String) -> String? {
        state.registry.first { $0.key == key && $0.name == name }?.value
    }

    // MARK: 期望状态

    func testDefaultSettingsLeaveD3D12Available() {
        var settings = WineSteamCompatSettings()
        settings.d3d11Backend = .dxmt
        let state = WineSteamCompatibility.desiredState(settings: settings, prefix: prefix,
                                                        layers: [.dxmt: layer(.dxmt)], perGame: [])
        let overrides = WineSteamCompatibility.dllOverridesKey
        for dll in WineSteamCompatibility.vcRuntimeDLLs {
            XCTAssertEqual(value(state, key: overrides, name: dll), "native,builtin")
        }
        XCTAssertEqual(value(state, key: overrides, name: "d3d11"), "native,builtin")
        XCTAssertEqual(value(state, key: overrides, name: "dxgi"), "native,builtin")
        XCTAssertNil(value(state, key: overrides, name: "d3d12"))
        XCTAssertNil(value(state, key: overrides, name: "d3d12core"))
        XCTAssertEqual(value(state, key: WineSteamCompatibility.mediaFoundationKey,
                             name: WineSteamCompatibility.hardwareVideoOutputName), "N")
        for executable in WineSteamCompatibility.steamClientExecutables {
            XCTAssertEqual(value(state, key: WineSteamCompatibility.appDefaultsKey(executable: executable), name: "d3d11"), "builtin")
        }
        let destinations = Set(state.files.map { $0.destination.path })
        XCTAssertTrue(destinations.contains(prefix.appendingPathComponent("drive_c/windows/system32/d3d11.dll").path))
        XCTAssertTrue(destinations.contains(prefix.appendingPathComponent("drive_c/windows/syswow64/dxgi.dll").path))
        XCTAssertTrue(state.files.allSatisfy(\.replaceUnowned))
        XCTAssertTrue(state.unavailable.isEmpty)
    }

    func testMissingLayerFallsBackToWineD3DAndIsReported() {
        let state = WineSteamCompatibility.desiredState(settings: WineSteamCompatSettings(), prefix: prefix,
                                                        layers: [:], perGame: [])
        XCTAssertNil(value(state, key: WineSteamCompatibility.dllOverridesKey, name: "d3d11"))
        XCTAssertTrue(state.files.isEmpty)
        XCTAssertEqual(state.unavailable, [WineSteamCompatSettings.defaultBackend.title])
        // 与图形层无关的修复仍然生效。
        XCTAssertEqual(value(state, key: WineSteamCompatibility.dllOverridesKey, name: "msvcp140_2"), "native,builtin")
    }

    func testMissingDXMTFallsBackToDXVKBeforeWineD3D() {
        var settings = WineSteamCompatSettings()
        settings.d3d11Backend = .dxmt
        let state = WineSteamCompatibility.desiredState(settings: settings, prefix: prefix,
                                                        layers: [.dxvk: layer(.dxvk)], perGame: [])
        let overrides = WineSteamCompatibility.dllOverridesKey
        XCTAssertEqual(value(state, key: overrides, name: "d3d11"), "native,builtin")
        XCTAssertNil(value(state, key: overrides, name: "dxgi"))
        XCTAssertEqual(state.unavailable, [WineGraphicsBackend.dxmt.title])
        XCTAssertTrue(state.files.allSatisfy { $0.source.path.contains("/dxvk/") })
        XCTAssertEqual(WineSteamCompatibility.effectiveBackend(for: .wined3d, layers: [.dxmt: layer(.dxmt)]), .wined3d)
    }

    func testDisabledSettingsProduceNothing() {
        var settings = WineSteamCompatSettings()
        settings.enabled = false
        let state = WineSteamCompatibility.desiredState(settings: settings, prefix: prefix,
                                                        layers: [.dxmt: layer(.dxmt)], perGame: [])
        XCTAssertTrue(state.registry.isEmpty)
        XCTAssertTrue(state.files.isEmpty)
    }

    func testPerGameWineD3DForcesBuiltinForThatExecutableOnly() {
        var settings = WineSteamCompatSettings()
        settings.d3d11Backend = .dxmt
        let exe = WineSteamCompatExecutable(url: URL(fileURLWithPath: "/games/A/Binaries/Win64/A-Win64-Shipping.exe"), is64Bit: true)
        let state = WineSteamCompatibility.desiredState(
            settings: settings, prefix: prefix, layers: [.dxmt: layer(.dxmt)],
            perGame: [WineSteamCompatPerGameTarget(appID: "1", backend: .wined3d, executables: [exe])])
        let key = WineSteamCompatibility.appDefaultsKey(executable: "A-Win64-Shipping.exe")
        for dll in WineGraphicsBackend.allGraphicsDLLs {
            XCTAssertEqual(value(state, key: key, name: dll), "builtin")
        }
        XCTAssertFalse(state.files.contains { $0.destination.path.hasPrefix("/games/") })
    }

    func testPerGameAlternativeLayerCopiesMatchingArchitectureIntoGameDirectory() {
        var settings = WineSteamCompatSettings()
        settings.d3d11Backend = .dxmt
        let exe = WineSteamCompatExecutable(url: URL(fileURLWithPath: "/games/B/B.exe"), is64Bit: false)
        let state = WineSteamCompatibility.desiredState(
            settings: settings, prefix: prefix, layers: [.dxmt: layer(.dxmt), .dxvk: layer(.dxvk)],
            perGame: [WineSteamCompatPerGameTarget(appID: "2", backend: .dxvk, executables: [exe])])
        let key = WineSteamCompatibility.appDefaultsKey(executable: "B.exe")
        XCTAssertEqual(value(state, key: key, name: "d3d11"), "native")
        XCTAssertEqual(value(state, key: key, name: "d3d10core"), "native")
        // DXVK 不提供 dxgi：该游戏改用 Wine 自带的，避免与全局 DXMT 的 dxgi 混用。
        XCTAssertEqual(value(state, key: key, name: "dxgi"), "builtin")
        let gameFile = state.files.first { $0.destination.path == "/games/B/d3d11.dll" }
        XCTAssertEqual(gameFile?.source.path, "/layers/dxvk/x86/d3d11.dll")
        XCTAssertEqual(gameFile?.replaceUnowned, false)
    }

    func testPerGameTargetMatchingGlobalBackendAddsNoOverrides() {
        var settings = WineSteamCompatSettings()
        settings.d3d11Backend = .dxmt
        let exe = WineSteamCompatExecutable(url: URL(fileURLWithPath: "/games/C/C.exe"), is64Bit: true)
        let state = WineSteamCompatibility.desiredState(
            settings: settings, prefix: prefix, layers: [.dxmt: layer(.dxmt)],
            perGame: [WineSteamCompatPerGameTarget(appID: "3", backend: .dxmt, executables: [exe])])
        XCTAssertFalse(state.registry.contains { $0.key == WineSteamCompatibility.appDefaultsKey(executable: "C.exe") })
    }

    // MARK: 注册表计划

    func testRegistryPlanWritesMissingValuesAndPreservesUserValues() {
        let key = WineSteamCompatibility.dllOverridesKey
        let desired = [
            WineRegistryValue(key: key, name: "msvcp140", value: "native,builtin"),
            WineRegistryValue(key: key, name: "d3d11", value: "native,builtin"),
            WineRegistryValue(key: key, name: "vcomp140", value: "native,builtin")
        ]
        let plan = WineSteamCompatibility.makeRegistryPlan(
            desired: desired,
            current: { _ in ["d3d11": "builtin", "vcomp140": "Native,Builtin"] },
            owned: [])
        XCTAssertEqual(plan.apply.map(\.name), ["msvcp140"])
        XCTAssertNil(plan.apply.first?.previousValue)
        XCTAssertEqual(plan.preserved, ["DllOverrides\\d3d11"])
        XCTAssertTrue(plan.revert.isEmpty)
        // 已经是目标值但不是 Shiori 写入的：不认领，也就不会在还原时删除。
        XCTAssertFalse(plan.owned.contains { $0.name == "vcomp140" })
    }

    func testRegistryPlanUpdatesOwnedValueKeepingOriginalRollback() {
        let key = WineSteamCompatibility.dllOverridesKey
        let owned = [WineSteamCompatRegistryChange(key: key, name: "d3d11", previousValue: "builtin", appliedValue: "native,builtin")]
        let plan = WineSteamCompatibility.makeRegistryPlan(
            desired: [WineRegistryValue(key: key, name: "d3d11", value: "native")],
            current: { _ in ["d3d11": "native,builtin"] },
            owned: owned)
        XCTAssertEqual(plan.apply.first?.appliedValue, "native")
        XCTAssertEqual(plan.apply.first?.previousValue, "builtin")
    }

    func testRegistryPlanRevertsOnlyValuesStillHoldingShioriWrites() {
        let key = WineSteamCompatibility.dllOverridesKey
        let owned = [
            WineSteamCompatRegistryChange(key: key, name: "d3d11", previousValue: nil, appliedValue: "native,builtin"),
            WineSteamCompatRegistryChange(key: key, name: "dxgi", previousValue: "builtin", appliedValue: "native,builtin"),
            WineSteamCompatRegistryChange(key: key, name: "d3d10core", previousValue: nil, appliedValue: "native,builtin")
        ]
        let plan = WineSteamCompatibility.makeRegistryPlan(
            desired: [],
            current: { _ in ["d3d11": "native,builtin", "dxgi": "native,builtin", "d3d10core": "disabled-by-user"] },
            owned: owned)
        let reverted = Dictionary(uniqueKeysWithValues: plan.revert.map { ($0.name, $0.value) })
        XCTAssertEqual(reverted.count, 2)
        XCTAssertEqual(reverted["d3d11"], .some(nil))
        XCTAssertEqual(reverted["dxgi"], .some("builtin"))
        XCTAssertNil(reverted["d3d10core"])
        XCTAssertTrue(plan.owned.isEmpty)
    }

    // MARK: user.reg 与持久化

    func testUserRegistryParserReadsSectionsEscapesAndEmptyValues() {
        let text = """
        WINE REGISTRY Version 2
        ;; All keys relative to \\\\User\\\\S-1-5-21

        [Software\\\\Wine\\\\DllOverrides] 1796832119
        #time=1dd87f69f4ea744
        "d3d12"=""
        "MSVCP140"="native,builtin"
        "*autorun.exe"=dword:00000001

        [Software\\\\Wine\\\\AppDefaults\\\\Game.exe\\\\DllOverrides] 1796830628
        "path"="C:\\\\Games\\\\\\x65e5\\x672c"
        """
        let parsed = WineRegistry.parseUserRegistry(text)
        let overrides = WineRegistry.userValues(parsed, key: "HKCU\\Software\\Wine\\DllOverrides")
        XCTAssertEqual(overrides["d3d12"], "")
        XCTAssertEqual(WineRegistry.value(named: "msvcp140", in: overrides), "native,builtin")
        XCTAssertNil(overrides["*autorun.exe"])
        let app = WineRegistry.userValues(parsed, key: WineSteamCompatibility.appDefaultsKey(executable: "game.exe"))
        XCTAssertEqual(app["path"], "C:\\Games\\日本")
    }

    func testSettingsDecodeLegacyAndPartialData() throws {
        let partial = try JSONDecoder().decode(WineSteamCompatSettings.self,
            from: Data(#"{"d3d11Backend":"dxvk","futureOption":1,"perGameBackend":{"1":"wined3d"}}"#.utf8))
        XCTAssertTrue(partial.enabled)
        XCTAssertEqual(partial.d3d11Backend, .dxvk)
        XCTAssertEqual(partial.perGameBackend["1"], .wined3d)
        let unknownBackend = try JSONDecoder().decode(WineSteamCompatSettings.self,
            from: Data(#"{"d3d11Backend":"vkd3d"}"#.utf8))
        XCTAssertEqual(unknownBackend.d3d11Backend, WineSteamCompatSettings.defaultBackend)
    }

    func testPEMachineDetection() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func pe(_ machine: UInt16) -> Data {
            var bytes = [UInt8](repeating: 0, count: 0x90)
            bytes[0] = 0x4d; bytes[1] = 0x5a; bytes[0x3c] = 0x80
            bytes[0x80] = 0x50; bytes[0x81] = 0x45
            bytes[0x84] = UInt8(machine & 0xff); bytes[0x85] = UInt8(machine >> 8)
            return Data(bytes)
        }
        let x64 = dir.appendingPathComponent("a.exe"); try pe(0x8664).write(to: x64)
        let x86 = dir.appendingPathComponent("b.exe"); try pe(0x14c).write(to: x86)
        let text = dir.appendingPathComponent("c.exe"); try Data("hello".utf8).write(to: text)
        XCTAssertEqual(WineSteamCompatibility.peMachineIs64Bit(x64), true)
        XCTAssertEqual(WineSteamCompatibility.peMachineIs64Bit(x86), false)
        XCTAssertNil(WineSteamCompatibility.peMachineIs64Bit(text))
    }

    // MARK: 应用与还原（使用假 wine）

    func testEnsureReplacesPlaceholdersRecordsAndRestoresExactly() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("shiori-compat-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let prefix = root.appendingPathComponent("prefix", isDirectory: true)
        let system32 = prefix.appendingPathComponent("drive_c/windows/system32", isDirectory: true)
        try fm.createDirectory(at: system32, withIntermediateDirectories: true)
        try "WINE REGISTRY Version 2\n".write(to: prefix.appendingPathComponent("user.reg"), atomically: true, encoding: .utf8)
        let placeholder = Data("wine builtin placeholder".utf8)
        try placeholder.write(to: system32.appendingPathComponent("d3d11.dll"))

        let layerRoot = root.appendingPathComponent("layers", isDirectory: true)
        let layerDir = layerRoot.appendingPathComponent("dxvk/x64", isDirectory: true)
        try fm.createDirectory(at: layerDir, withIntermediateDirectories: true)
        for dll in WineGraphicsBackend.dxvk.dllNames {
            try Data("dxvk \(dll)".utf8).write(to: layerDir.appendingPathComponent("\(dll).dll"))
        }
        let source = try XCTUnwrap(WineCompatLayers.locate(.dxvk, root: layerRoot, wineLibraryDirectory: nil))
        XCTAssertTrue(source.x86.isEmpty)

        // 假 wine：把导入的 .reg 复制出来以便检查。
        let wine = root.appendingPathComponent("wine")
        try "#!/bin/sh\ncp \"$3\" \"$WINEPREFIX/last-import-$$.reg\"\nexit 0\n"
            .write(to: wine, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wine.path)

        var settings = WineSteamCompatSettings()
        settings.d3d11Backend = .dxvk
        let first = try WineSteamCompatibility.ensure(prefix: prefix, wineBinary: wine.path, settings: settings,
                                                      layers: [.dxvk: source], perGame: [])
        XCTAssertFalse(first.upToDate)
        XCTAssertEqual(try Data(contentsOf: system32.appendingPathComponent("d3d11.dll")), Data("dxvk d3d11".utf8))
        XCTAssertEqual(try Data(contentsOf: system32.appendingPathComponent("d3d10core.dll")), Data("dxvk d3d10core".utf8))
        let record = try XCTUnwrap(try WineSteamCompatibility.loadRecord(prefix: prefix))
        XCTAssertEqual(record.files.count, 2)
        XCTAssertNotNil(record.files.first { $0.path.hasSuffix("d3d11.dll") }?.backupPath)
        XCTAssertTrue(record.registry.contains { $0.name == "msvcp140" && $0.appliedValue == "native,builtin" })

        let imports = try fm.contentsOfDirectory(atPath: prefix.path).filter { $0.hasPrefix("last-import") }
        XCTAssertEqual(imports.count, 1)
        let importData = try Data(contentsOf: prefix.appendingPathComponent(imports[0]))
        let importText = try XCTUnwrap(String(data: importData.dropFirst(2), encoding: .utf16LittleEndian))
        XCTAssertTrue(importText.contains("[HKEY_CURRENT_USER\\Software\\Wine\\DllOverrides]"))
        XCTAssertFalse(importText.contains("\"d3d12\"=\"\""))

        let second = try WineSteamCompatibility.ensure(prefix: prefix, wineBinary: wine.path, settings: settings,
                                                       layers: [.dxvk: source], perGame: [])
        XCTAssertTrue(second.upToDate)

        _ = try WineSteamCompatibility.restoreAll(prefix: prefix, wineBinary: wine.path)
        XCTAssertEqual(try Data(contentsOf: system32.appendingPathComponent("d3d11.dll")), placeholder)
        XCTAssertFalse(fm.fileExists(atPath: system32.appendingPathComponent("d3d10core.dll").path))
        XCTAssertFalse(fm.fileExists(atPath: WineSteamCompatibility.recordURL(prefix: prefix).path))
    }

    func testBuiltinMarkedTranslationLayerIsUnavailable() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("shiori-builtin-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let layerDir = root.appendingPathComponent("dxvk/x64", isDirectory: true)
        try fm.createDirectory(at: layerDir, withIntermediateDirectories: true)
        func pe(builtin: Bool) -> Data {
            var data = Data("MZ".utf8) + Data(count: 0x3e)
            data += builtin ? WineCompatLayers.wineBuiltinMarker : Data(count: 16)
            return data + Data("payload".utf8)
        }
        for dll in WineGraphicsBackend.dxvk.dllNames {
            try pe(builtin: false).write(to: layerDir.appendingPathComponent("\(dll).dll"))
        }
        XCTAssertNotNil(WineCompatLayers.locate(.dxvk, root: root, wineLibraryDirectory: nil))
        try pe(builtin: true).write(to: layerDir.appendingPathComponent("d3d11.dll"))
        XCTAssertTrue(WineCompatLayers.isWineBuiltinDLL(layerDir.appendingPathComponent("d3d11.dll")))
        XCTAssertNil(WineCompatLayers.locate(.dxvk, root: root, wineLibraryDirectory: nil))
    }

    func testEnsureRequiresInitializedPrefix() {
        let prefix = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertThrowsError(try WineSteamCompatibility.ensure(prefix: prefix, wineBinary: "/usr/bin/true",
            settings: WineSteamCompatSettings(), layers: [:], perGame: [])) { error in
            guard case WineSteamCompatError.prefixNotInitialized = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
    }
}
