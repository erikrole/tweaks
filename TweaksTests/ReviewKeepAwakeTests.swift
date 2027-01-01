import XCTest
@testable import Tweaks

/// Regression tests for the independent 0.1.14 review (KeepAwake group). Every test
/// goes through pure seams or `PanelModel` state: none starts a session, takes a power
/// assertion or starts the dimmer.
@MainActor
final class ReviewKeepAwakeTests: XCTestCase {
    private func session(away: Bool = true, paused: Bool = false) -> KeepAwake.Session {
        var session = KeepAwake.Session(until: .indefinitely, keepsDisplayOn: true, onlyOnPower: false,
                                        dimsWhenIdle: away, startedAt: Date())
        session.pausedOnBattery = paused
        return session
    }

    private func isolatedKeepAwake() -> (KeepAwake, () -> Void) {
        let domain = "TweaksReviewKeepAwake-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        return (KeepAwake(defaults: defaults), { defaults.removePersistentDomain(forName: domain) })
    }

    func testUnregisteringDuringAPressCancelsThePendingHold() async throws {
        let domain = "TweaksPendingHold-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        XCTAssertTrue(TweakSettings.prepareFirstLaunch(defaults: defaults))
        let controller = TweakController(defaults: defaults)
        controller.settings = TweakSettings(defaults: defaults)
        var events: [String] = []
        let gesture = TapOrHold(onTap: { events.append("tap") }, onHold: { events.append("hold") })
        controller.awakeTapOrHold = gesture
        gesture.pressed()
        // No shortcut is assigned, so this only runs the unregister path.
        controller.apply(.keepAwakeHotKey)
        try await Task.sleep(for: .seconds(TapOrHold.holdDelay + 0.1))
        gesture.released()
        XCTAssertTrue(events.isEmpty, "Cancelled press fired \(events)")
        XCTAssertNil(controller.awakeTapOrHold)
        XCTAssertNil(controller.keepAwake.session)
    }

    func testOnlyCompletedPressesProduceOneTapOrHold() async throws {
        var events: [String] = []
        let gesture = TapOrHold(onTap: { events.append("tap") }, onHold: { events.append("hold") })
        gesture.pressed()
        gesture.released()
        gesture.released()
        XCTAssertEqual(events, ["tap"])
        gesture.pressed()
        try await Task.sleep(for: .seconds(TapOrHold.holdDelay + 0.2))
        gesture.released()
        XCTAssertEqual(events, ["tap", "hold"])
    }

    func testLinkSwitchGatesAwakeCommandsButLeavesFinderReviewsAvailable() throws {
        let domain = "TweaksLinkRouting-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        XCTAssertTrue(TweakSettings.prepareFirstLaunch(defaults: defaults))
        let model = TweakSettings(defaults: defaults)
        func route(_ path: String) throws -> AppDelegate.Destination? {
            AppDelegate.destination(for: try XCTUnwrap(URL(string: "tweaks://" + path)), settings: model)
        }
        for allowed in [false, true, false] {
            model.set(.keepAwakeHotKey, on: !allowed)
            model.set(.keepAwakeLinks, on: allowed)
            for path in ["awake/away", "awake/stop", "awake/screenoff", "awake?minutes=5"] {
                XCTAssertEqual(try route(path), allowed ? .keepAwake : nil)
            }
            XCTAssertEqual(try route("images?file=/tmp/sample.png"), .reviewImages([URL(fileURLWithPath: "/tmp/sample.png")]))
            XCTAssertEqual(try route("overcast?file=/tmp/sample.mp3"), .reviewAudio([URL(fileURLWithPath: "/tmp/sample.mp3")]))
            XCTAssertNil(try route("overcast?file=/tmp/sample.png"))
            XCTAssertNil(try route("other/away"))
        }
    }

    /// Finding 14: a locked, switched-away or sleeping Mac keeps the dimmer paused, so a
    /// relaunch or wake at the lock screen neither declares activity nor dims.
    func testDimmerStaysPausedWhileLockedOrAsleep() {
        XCTAssertFalse(KeepAwake.dimmerPaused(locked: false, asleep: false))
        XCTAssertTrue(KeepAwake.dimmerPaused(locked: true, asleep: false), "relaunch into a locked Away session")
        XCTAssertTrue(KeepAwake.dimmerPaused(locked: true, asleep: false), "woke but still locked")
        XCTAssertTrue(KeepAwake.dimmerPaused(locked: false, asleep: true))
        XCTAssertTrue(KeepAwake.dimmerPaused(locked: true, asleep: true))
        // The lock gate never lets a stopped or battery-paused session run the dimmer.
        XCTAssertFalse(KeepAwake.dimmerMayRun(for: nil))
        XCTAssertFalse(KeepAwake.dimmerMayRun(for: session(paused: true)))
        XCTAssertTrue(KeepAwake.dimmerMayRun(for: session()))
    }

    /// Finding 24: a refused power assertion shows as Blocked, never Active.
    func testRefusedPowerAssertionIsBlockedNotActive() {
        XCTAssertEqual(KeepAwake.runtime(for: session(), holdFailed: false, statusLine: "Away").phase, .active)
        XCTAssertEqual(KeepAwake.runtime(for: session(away: false), holdFailed: true, statusLine: "x").phase, .blocked)
        XCTAssertEqual(KeepAwake.runtime(for: session(), holdFailed: true, statusLine: "x").phase, .blocked)
        XCTAssertEqual(KeepAwake.runtime(for: session(paused: true), holdFailed: false, statusLine: "x").phase, .paused)
        XCTAssertEqual(KeepAwake.runtime(for: session(), holdFailed: true, statusLine: "Away · refused").message, "Away · refused")

        let (keepAwake, cleanup) = isolatedKeepAwake()
        defer { cleanup() }
        XCTAssertFalse(keepAwake.holdFailed)
        XCTAssertEqual(keepAwake.statusLine, "Not keeping awake")
    }

    /// Finding 44: the ending-soon heads-up names the shortcut only when it registered.
    func testEndingSoonHintNeedsARegisteredShortcut() {
        XCTAssertEqual(KeepAwake.extendHintLabel(switchOn: true, shortcutLabel: "⌃⌥⇧⌘/", registered: true), "⌃⌥⇧⌘/")
        XCTAssertNil(KeepAwake.extendHintLabel(switchOn: true, shortcutLabel: "⌃⌥⇧⌘/", registered: false),
                     "saved but taken by another app")
        XCTAssertNil(KeepAwake.extendHintLabel(switchOn: false, shortcutLabel: "⌃⌥⇧⌘/", registered: true))
        XCTAssertNil(KeepAwake.extendHintLabel(switchOn: true, shortcutLabel: nil, registered: true))
    }

    /// Finding 47: the mode cards carry no action of their own; `run` starts them with the
    /// panel's chosen end. Stop keeps its action.
    func testModeCardsHaveNoDeadActions() {
        let (keepAwake, cleanup) = isolatedKeepAwake()
        defer { cleanup() }
        let model = PanelModel(keepAwake: keepAwake)
        XCTAssertEqual(model.modes.map(\.id), ["away", "screen-on"])
        XCTAssertTrue(model.modes.allSatisfy { $0.run == nil })
        XCTAssertNil(model.stopItem, "no session, no Stop")
        let stop = PanelItem(id: "stop", title: "Stop", key: "S") { $0.stop(reason: "Stopped.") }
        XCTAssertNotNil(stop.run)
    }
}
