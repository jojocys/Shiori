import Combine
import XCTest
@testable import Shiori

final class WineSteamAutoQuitPolicyTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    func testSteamQuitsOnlyAfterAFullIdleGracePeriod() {
        let first = WineSteamAutoQuitPolicy.decide(.idle, idleSince: nil, now: start)
        XCTAssertEqual(first, .keepWaiting(idleSince: start))
        let early = start.addingTimeInterval(WineSteamAutoQuitPolicy.idleGrace - 1)
        XCTAssertEqual(WineSteamAutoQuitPolicy.decide(.idle, idleSince: start, now: early), .keepWaiting(idleSince: start))
        let due = start.addingTimeInterval(WineSteamAutoQuitPolicy.idleGrace)
        XCTAssertEqual(WineSteamAutoQuitPolicy.decide(.idle, idleSince: start, now: due), .requestShutdown)
    }

    func testAGameOrAnUnreadableProcessTableRestartsTheGracePeriod() {
        let late = start.addingTimeInterval(600)
        XCTAssertEqual(WineSteamAutoQuitPolicy.decide(.gameRunning, idleSince: start, now: late), .keepWaiting(idleSince: nil))
        XCTAssertEqual(WineSteamAutoQuitPolicy.decide(.unknown, idleSince: start, now: late), .keepWaiting(idleSince: nil))
        XCTAssertEqual(WineSteamAutoQuitPolicy.decide(.steamBusy, idleSince: start, now: late), .keepWaiting(idleSince: nil))
    }

    func testMonitoringEndsWhenTheClientIsAlreadyGone() {
        XCTAssertEqual(WineSteamAutoQuitPolicy.decide(.clientGone, idleSince: start, now: start), .stopMonitoring)
    }
}

final class WineSteamProcessRoleTests: XCTestCase {
    func testSteamClientAndWineServicesAreNotGames() {
        let steam = "C:\\Program Files (x86)\\Steam\\steam.exe -no-cef-sandbox -foreground"
        let helper = "C:\\Program Files (x86)\\Steam\\bin\\cef\\cef.win64\\steamwebhelper.exe -steampath=C:\\Steam\\steam.exe"
        XCTAssertEqual(WineSteamProcessService.classify(steam), .steamClient)
        XCTAssertEqual(WineSteamProcessService.classify(helper), .steamClient)
        XCTAssertEqual(WineSteamProcessService.classify("C:\\windows\\system32\\winedevice.exe"), .runtimeService)
        XCTAssertEqual(WineSteamProcessService.classify("/opt/wine/bin/wineserver"), .runtimeService)
    }

    func testUnknownExecutablesKeepSteamAlive() {
        XCTAssertEqual(WineSteamProcessService.classify("C:\\Games\\Sample\\Sample.exe -windowed"), .other)
        XCTAssertEqual(WineSteamProcessService.classify("C:\\Games\\Sample\\launcher.exe"), .other)
    }
}

final class ProcessEnvironmentProbeTests: XCTestCase {
    private func process(_ args: [String], prefix: String?) -> ProcessEnvironmentProbe.DecodedProcess {
        ProcessEnvironmentProbe.DecodedProcess(arguments: args,
            environment: ["PATH=/bin"] + (prefix.map { ["WINEPREFIX=\($0)"] } ?? []))
    }

    func testOnlyProcessesWhoseWinePrefixResolvesToTheTargetAreReturned() throws {
        let table: [Int32: ProcessEnvironmentProbe.DecodedProcess] = [
            10: process(["C:\\Steam\\steam.exe", "-foreground"], prefix: "/data/steam-prefix/"),
            11: process(["C:\\Steam\\steamwebhelper.exe"], prefix: "/alias/steam-prefix"),
            12: process(["C:\\Game\\game.exe"], prefix: "/data/other-prefix"),
            13: process(["/usr/bin/vim"], prefix: nil),
            14: process(["C:\\Game\\game.exe"], prefix: "/data/steam-prefix-old"),
        ]
        let canonical: (String) -> String = { path in
            var value = path.hasSuffix("/") ? String(path.dropLast()) : path
            if value.hasPrefix("/alias/") { value = "/data/" + value.dropFirst("/alias/".count) }
            return value
        }
        let found = try XCTUnwrap(ProcessEnvironmentProbe.winePrefixProcesses(
            prefix: "/data/steam-prefix", pids: { Array(table.keys) + [99] },
            read: { table[$0] }, canonical: canonical))
        XCTAssertEqual(Set(found.keys), [10, 11])
        XCTAssertEqual(found[10], "C:\\Steam\\steam.exe -foreground")
    }

    func testUnreadableProcessTableOrRootPrefixIsReportedAsUnknown() {
        XCTAssertNil(ProcessEnvironmentProbe.winePrefixProcesses(prefix: "/data/p", pids: { nil }, read: { _ in nil }, canonical: { $0 }))
        XCTAssertNil(ProcessEnvironmentProbe.winePrefixProcesses(prefix: "/", pids: { [] }, read: { _ in nil }, canonical: { $0 }))
        XCTAssertNil(ProcessEnvironmentProbe.winePrefixProcesses(prefix: "", pids: { [] }, read: { _ in nil }, canonical: { $0 }))
    }

    /// Layout observed on real Wine processes: argc still counts the Unix
    /// argv, but Wine rewrote that area with the Windows command line and
    /// NUL padding, so the environment starts later than argc implies.
    func testWineRewrittenArgvPaddingStillReachesTheEnvironment() throws {
        var data = Data([4, 0, 0, 0])
        data.append(Data("/wine/lib/wine/x86_64-unix/wine\0\0\0\0".utf8))
        data.append(Data("C:\\Steam\\steam.exe\0-foreground\0\0\0\0\0\0\0".utf8))
        data.append(Data("PATH=/bin\0WINEPREFIX=/data/steam-prefix\0\0".utf8))
        let decoded = try XCTUnwrap(ProcessEnvironmentProbe.decode(data))
        XCTAssertEqual(decoded.arguments, ["C:\\Steam\\steam.exe", "-foreground"])
        XCTAssertEqual(decoded.environmentValue("WINEPREFIX"), "/data/steam-prefix")
        XCTAssertTrue(WineSteamDockReopenPolicy.isSteamMainClientCommandLine(decoded.commandLine))
    }

    func testPrefixIsFoundEvenWhenTheRewrittenCommandLineOverrunsArgc() {
        var data = Data([1, 0, 0, 0])
        data.append(Data("/wine\0\0C:\\Game\\game.exe\0-a\0-b\0\0\0WINEPREFIX=/data/p\0\0".utf8))
        XCTAssertEqual(ProcessEnvironmentProbe.anyStringValue(in: data, key: "WINEPREFIX"), "/data/p")
    }

    func testLiveProcessTableIncludesThisTestProcess() throws {
        let pids = try XCTUnwrap(ProcessEnvironmentProbe.currentUserPIDs())
        XCTAssertTrue(pids.contains(getpid()))
        let me = try XCTUnwrap(ProcessEnvironmentProbe.rawArguments(of: getpid()).flatMap(ProcessEnvironmentProbe.decode))
        XCTAssertFalse(me.arguments.isEmpty)
        XCTAssertNotNil(me.environmentValue("PATH"))
    }
}

final class SteamRefreshScheduleTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 5_000)

    func testNoBackgroundScanWhileShioriIsHidden() {
        XCTAssertFalse(SteamRefreshSchedule.shouldRefresh(now: now, lastRefresh: nil, isAppActive: true, isWindowVisible: false))
        XCTAssertFalse(SteamRefreshSchedule.shouldRefresh(now: now, lastRefresh: now.addingTimeInterval(-3600),
                                                          isAppActive: false, isWindowVisible: false))
    }

    func testInactiveVisibleWindowScansLessOften() {
        let recent = now.addingTimeInterval(-10)
        XCTAssertTrue(SteamRefreshSchedule.shouldRefresh(now: now, lastRefresh: recent, isAppActive: true, isWindowVisible: true))
        XCTAssertFalse(SteamRefreshSchedule.shouldRefresh(now: now, lastRefresh: recent, isAppActive: false, isWindowVisible: true))
        XCTAssertTrue(SteamRefreshSchedule.shouldRefresh(now: now, lastRefresh: now.addingTimeInterval(-30),
                                                         isAppActive: false, isWindowVisible: true))
    }
}

@MainActor
final class SteamSnapshotPublishingTests: XCTestCase {
    func testAnUnchangedSnapshotDoesNotRepublishTheLibrary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Shiori-Publish-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AppStore(appDataDirectory: root.appendingPathComponent("data"), initializeRuntime: false,
                             homeDirectory: root.appendingPathComponent("home"))
        let game = SteamLibraryGame(id: "wine:1", appID: "1", name: "Sample", installDir: "Sample",
            libraryPath: "/lib", steamappsPath: "/lib/steamapps", installPath: "/lib/steamapps/common/Sample",
            manifestPath: "/lib/steamapps/appmanifest_1.acf", sizeOnDisk: 1, buildID: "", stateFlags: "4",
            source: .wine, hasManifest: true, isPreloadOnly: false)
        let snapshot = SteamLibrarySnapshot(macGames: [], wineGames: [game], installStatuses: [:],
                                            isRunning: false, libraries: [], bindings: [])
        store.applySteamSnapshot(snapshot)
        XCTAssertEqual(store.wineSteamGames, [game])

        var changes = 0
        let subscription = store.objectWillChange.sink { changes += 1 }
        store.applySteamSnapshot(snapshot)
        subscription.cancel()
        XCTAssertEqual(changes, 0)
    }

    func testAutoQuitSettingPersistsAndDefaultsOn() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Shiori-AutoQuit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = root.appendingPathComponent("data")
        let store = AppStore(appDataDirectory: data, initializeRuntime: false, homeDirectory: root.appendingPathComponent("home"))
        XCTAssertTrue(store.autoQuitWineSteamAfterGame)
        store.autoQuitWineSteamAfterGame = false
        let reloaded = AppStore(appDataDirectory: data, initializeRuntime: false, homeDirectory: root.appendingPathComponent("home"))
        XCTAssertFalse(reloaded.autoQuitWineSteamAfterGame)
    }
}

/// Opt-in, read-only timing of one background Steam library scan against the
/// real home folder: SHIORI_MEASURE_SCAN=1 swift test --filter SteamScanCostMeasurement
final class SteamScanCostMeasurement: XCTestCase {
    func testMeasureRealScanCost() throws {
        guard ProcessInfo.processInfo.environment["SHIORI_MEASURE_SCAN"] == "1" else {
            throw XCTSkip("set SHIORI_MEASURE_SCAN=1 to measure")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let prefixes = [".shiori", ".vnlauncher", ".vnlauncher-zero"].map {
            home.appendingPathComponent($0).appendingPathComponent("steam-prefix")
        }.filter { FileManager.default.fileExists(atPath: $0.path) }
        let contexts = prefixes.map {
            WineSteamEntryContext(steamExePath: $0.appendingPathComponent("drive_c/Program Files (x86)/Steam/steam.exe").path,
                                  prefixPath: $0.path, sourceLabel: "measure")
        }
        let input = SteamLibraryScanInput(home: home, appDataDirectory: home.appendingPathComponent(".shiori"), contexts: contexts)
        var timings: [Double] = []
        var snapshot: SteamLibrarySnapshot?
        for _ in 0..<5 {
            let start = Date()
            snapshot = SteamLibrarySnapshot.load(input)
            timings.append(Date().timeIntervalSince(start) * 1000)
        }
        var fsOnly: [Double] = []
        for _ in 0..<5 {
            let start = Date()
            _ = SteamLibrarySnapshot.load(input, mainClientProbe: { _ in [] })
            fsOnly.append(Date().timeIntervalSince(start) * 1000)
        }
        print("SCAN filesystem-only ms=\(fsOnly.map { String(format: "%.1f", $0) }.joined(separator: ","))")
        for context in contexts {
            let start = Date()
            let tagged = ProcessEnvironmentProbe.winePrefixProcesses(prefix: context.prefixPath)
            let envMs = Date().timeIntervalSince(start) * 1000
            let mains = tagged?.filter { WineSteamDockReopenPolicy.isSteamMainClientCommandLine($0.value) }.count ?? -1
            let start2 = Date()
            let viaService = WineSteamProcessService.mainClientPIDs(in: context.prefixPath)
            print("SCAN probe prefix=\(context.prefixPath) envMs=\(String(format: "%.1f", envMs)) tagged=\(tagged?.count ?? -1) "
                  + "envMains=\(mains) serviceMs=\(String(format: "%.1f", Date().timeIntervalSince(start2) * 1000)) serviceMains=\(viaService.count)")
        }
        for context in contexts {
            let start = Date()
            let busy = WineSteamActivity.isBusy(context: context)
            print("SCAN activity prefix=\(context.prefixPath) busy=\(busy) ms=\(String(format: "%.1f", Date().timeIntervalSince(start) * 1000))")
        }
        let usage = rusage_self()
        print("SCAN contexts=\(contexts.count) macGames=\(snapshot?.macGames.count ?? 0) wineGames=\(snapshot?.wineGames.count ?? 0) "
              + "ms=\(timings.map { String(format: "%.1f", $0) }.joined(separator: ",")) cpu_s=\(usage)")
    }

    private func rusage_self() -> String {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return String(format: "%.2f", Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                      + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6)
    }
}

final class WineSteamActivityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 10_000)

    func testRecentCloudOrContentLogWritesMeanSteamIsBusy() {
        XCTAssertTrue(WineSteamActivity.isBusy(logModificationDates: [now.addingTimeInterval(-5), nil], stateFlags: ["4"], now: now))
        XCTAssertFalse(WineSteamActivity.isBusy(logModificationDates: [now.addingTimeInterval(-WineSteamActivity.logQuietPeriod), nil],
                                                stateFlags: ["4"], now: now))
        XCTAssertFalse(WineSteamActivity.isBusy(logModificationDates: [nil, nil], stateFlags: [], now: now))
    }

    func testContentWorkStateFlagsKeepSteamOpenButPausedOrInstalledDoNot() {
        for busy in ["1026", "1028", "260", "1048580", "4194308", "131076"] {
            XCTAssertTrue(WineSteamActivity.isBusy(logModificationDates: [], stateFlags: ["4", busy], now: now), busy)
        }
        for quiet in ["4", "6", "1542", "", "garbage"] {
            XCTAssertFalse(WineSteamActivity.isBusy(logModificationDates: [], stateFlags: [quiet], now: now), quiet)
        }
    }

    func testStateFlagsAreReadFromTabSeparatedManifests() {
        let manifest = "\"AppState\"\n{\n\t\"appid\"\t\t\"4150720\"\n\t\"StateFlags\"\t\t\"1026\"\n}\n"
        XCTAssertEqual(WineSteamActivity.stateFlagValues(in: manifest), ["1026"])
    }

    func testIsolatedSteamFolderFixture() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("shiori-activity-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let steam = root.appendingPathComponent("drive_c/Program Files (x86)/Steam")
        let logs = steam.appendingPathComponent("logs")
        let apps = steam.appendingPathComponent("steamapps")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
        let cloudLog = logs.appendingPathComponent("cloud_log.txt")
        try Data("upload".utf8).write(to: cloudLog)
        let manifest = apps.appendingPathComponent("appmanifest_1.acf")
        try Data("\"AppState\"\n{\n\t\"StateFlags\"\t\t\"4\"\n}\n".utf8).write(to: manifest)
        let context = WineSteamEntryContext(steamExePath: steam.appendingPathComponent("steam.exe").path,
                                            prefixPath: root.path, sourceLabel: "test")

        let written = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: cloudLog.path)[.modificationDate] as? Date)
        XCTAssertTrue(WineSteamActivity.isBusy(context: context, now: written.addingTimeInterval(3)))
        XCTAssertFalse(WineSteamActivity.isBusy(context: context, now: written.addingTimeInterval(60)))

        try Data("\"AppState\"\n{\n\t\"StateFlags\"\t\t\"1048580\"\n}\n".utf8).write(to: manifest)
        XCTAssertTrue(WineSteamActivity.isBusy(context: context, now: written.addingTimeInterval(60)))
    }
}

final class ProcessProbePrefilterTests: XCTestCase {
    func testProcessesWithoutWinePrefixAreSkippedBeforeDecoding() throws {
        // This test process normally has no WINEPREFIX in its environment.
        try XCTSkipIf(ProcessInfo.processInfo.environment["WINEPREFIX"] != nil)
        XCTAssertNil(ProcessEnvironmentProbe.readForPrefixMatch(getpid()))
    }
}
