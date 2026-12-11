import XCTest
@testable import Shiori

final class WineSteamLaunchRequestTests: XCTestCase {
    func testUsesApplaunchWithoutClientStartupFlagsForRunningSteam() throws {
        for id in ["4704690", "1230140"] {
            let request = try XCTUnwrap(WineSteamLaunchRequest(gameAppID: id))
            XCTAssertEqual(request.arguments(clientPIDs: [42]), ["-applaunch", id])
            XCTAssertTrue(request.relaysGame(toRunningClient: true))
            XCTAssertEqual(request.arguments(clientPIDs: []), ["-no-cef-sandbox", "-foreground", "-applaunch", id])
            XCTAssertFalse(request.relaysGame(toRunningClient: false))
        }
    }

    func testPreparingForAGameNeverReopensAnExistingClient() {
        let request = WineSteamLaunchRequest.prepareClientForGame
        XCTAssertNil(request.arguments(clientPIDs: [42]))
        XCTAssertEqual(request.arguments(clientPIDs: []), ["-no-cef-sandbox", "-foreground"])
    }

    func testManualClientReopenAndInstallURLsKeepTheirArguments() {
        let startup = ["-no-cef-sandbox", "-foreground"]
        let open = WineSteamLaunchRequest.openClient
        XCTAssertEqual(open.arguments(clientPIDs: []), startup)
        XCTAssertEqual(open.arguments(clientPIDs: [42]), startup + ["steam://open/main"])
        XCTAssertEqual(WineSteamLaunchRequest.clientURL("steam://install/1").arguments(clientPIDs: [42]),
                       startup + ["steam://install/1"])
    }

    func testRejectsInvalidAppIDs() {
        for id in ["", "0", "4294967296", "１２３", "12a", "-shutdown", "1 2"] {
            XCTAssertNil(WineSteamLaunchRequest(gameAppID: id), id)
        }
    }

    func testLegacySettingsDecodeWithoutKeepingRemovedPreference() throws {
        for legacyValue in [true, false] {
            let data = try JSONSerialization.data(withJSONObject: [
                "games": [],
                "preferredWineBinaryPath": "/example/wine",
                "preferredWineAppPath": "",
                "autoQuitWineSteamAfterGame": legacyValue,
                "launchedWineSteamAppIDs": ["4704690"]
            ])
            let config = try JSONDecoder().decode(GameStoreFile.self, from: data)
            XCTAssertEqual(config.preferredWineBinaryPath, "/example/wine")
            XCTAssertEqual(config.launchedWineSteamAppIDs, ["4704690"])
            let encoded = try JSONEncoder().encode(config)
            let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            XCTAssertNil(saved["autoQuitWineSteamAfterGame"])
        }
    }
}
