import XCTest
@testable import Tweaks

final class MenuBarTests: XCTestCase {
    func testPrimaryAndTunneledRoutes() {
        XCTAssertTrue(MenuBarModule.wifiInUse(connected: true, usesWiFi: true, usesWired: false, ordered: []))
        XCTAssertFalse(MenuBarModule.wifiInUse(connected: true, usesWiFi: false, usesWired: true, ordered: [.wifi]))
        XCTAssertTrue(MenuBarModule.wifiInUse(connected: true, usesWiFi: false, usesWired: false, ordered: [.other,.wifi]))
        XCTAssertFalse(MenuBarModule.wifiInUse(connected: true, usesWiFi: false, usesWired: false, ordered: [.other,.wiredEthernet,.wifi]))
        XCTAssertFalse(MenuBarModule.wifiInUse(connected: false, usesWiFi: false, usesWired: false, ordered: [.wifi]))
    }

    func testModulesRestoreAbsentAndExistingPreferencesAcrossRestart() throws {
        let name = "menu-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var values: [String: NSNumber] = ["BatteryShowPercentage": true]
        var writes = 0
        func store() -> MenuBarPreferences {
            MenuBarPreferences(defaults: defaults, read: { values[$0] }, write: { values[$0] = $1; writes += 1; return true })
        }
        let prefs = store()
        prefs.update(.percentage, shown: false)
        prefs.update(.percentage, shown: false)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(values["BatteryShowPercentage"], false)
        prefs.update(.wifi, shown: false)
        prefs.update(.display, shown: true)
        XCTAssertEqual(values["WiFi"], 8)
        XCTAssertEqual(values["Display"], 18)
        prefs.update(.wifi, shown: true)
        XCTAssertEqual(values["WiFi"], 2)
        let restarted = store()
        values["Display"] = 42
        for module in MenuBarModule.allCases { restarted.update(module, shown: nil) }
        XCTAssertEqual(values, ["BatteryShowPercentage": true, "Display": 42])
    }

    func testBackupSnapshotsAndOutcomes() throws {
        for (running, code, expected) in [(true, 0, BackupMenuState.running), (false, 0, .idle), (false, 2, .failed)] {
            let data = try PropertyListSerialization.data(fromPropertyList: ["Running": running, "ErrorCode": code], format: .xml, options: 0)
            XCTAssertEqual(BackupMenuState.status(data), expected)
        }
        XCTAssertNil(BackupMenuState.status(Data()))
        XCTAssertNil(BackupMenuState.terminal("connection failed"))
        XCTAssertEqual(BackupMenuState.terminal("Backup failed with unexpected error"), .failed)
        XCTAssertEqual(BackupMenuState.terminal("Backup failed\nBackup succeeded"), .idle)
        XCTAssertEqual(BackupMenuState.terminal("Backup cancelled"), .idle)
    }
}
