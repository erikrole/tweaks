import AppKit
import XCTest
@testable import Tweaks

private final class StatusCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func record() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

@MainActor
final class StatusControlsTests: XCTestCase {
    private var domain: String!
    private var defaults: UserDefaults!
    override func setUp() async throws {
        domain = "TweaksStatusControls-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: domain)!
        defaults.set([String](), forKey: TweakSettings.shareURLsKey)
    }
    override func tearDown() async throws { defaults.removePersistentDomain(forName: domain) }

    func testStatusSeparatesIntentPausePermissionAndObservedActivity() {
        let active = FeatureRuntime(phase: .active, message: "Rendering")
        XCTAssertEqual(FeatureRuntime.resolve(enabled: false, runtime: active).phase, .off)
        XCTAssertEqual(FeatureRuntime.resolve(enabled: true, pausedUntil: Date(), runtime: active).phase, .paused)
        XCTAssertEqual(FeatureRuntime.resolve(enabled: true, needsAccess: true, hasAccess: false, runtime: active).phase, .blocked)
        XCTAssertEqual(FeatureRuntime.resolve(enabled: true, runtime: active), active)
    }

    func testPendingRecoveryRemainsVisibleWithSavedSwitchOff() {
        let recovery = FeatureRuntime(phase: .waiting, message: "Share restore pending", finishingRecovery: true)
        XCTAssertEqual(FeatureRuntime.resolve(enabled: false, runtime: recovery), recovery)
        XCTAssertEqual(FeatureRuntime.resolve(enabled: false, runtime: .init(phase: .ready, message: "Restored")).phase, .off)
    }

    func testAwayDoesNotDimWhileAnotherAppShowsVideo() {
        let video: [String: Any] = ["AssertType": "PreventUserIdleDisplaySleep", "AssertLevel": 255, "Process Name": "Safari"]
        XCTAssertTrue(IdleDimmer.holdsDisplayOn([42: [video]], excluding: 7))
        XCTAssertFalse(IdleDimmer.holdsDisplayOn([7: [video]], excluding: 7), "Tweaks' own Keep Awake hold")
        XCTAssertFalse(IdleDimmer.holdsDisplayOn([42: [["AssertType": "PreventUserIdleSystemSleep", "AssertLevel": 255]]], excluding: 7))
        XCTAssertFalse(IdleDimmer.holdsDisplayOn([120: [["AssertType": "InternalPreventDisplaySleep", "AssertLevel": 255]]], excluding: 7))
        XCTAssertFalse(IdleDimmer.holdsDisplayOn([42: [["AssertType": "PreventUserIdleDisplaySleep", "AssertLevel": 0]]], excluding: 7))
        XCTAssertFalse(IdleDimmer.holdsDisplayOn([42: [["AssertType": "PreventUserIdleDisplaySleep", "AssertLevel": 255, "Process Name": "caffeinate"]]], excluding: 7))
        XCTAssertTrue(IdleDimmer.holdsDisplayOn([42: [["AssertType": "NoDisplaySleepAssertion", "AssertLevel": 255]]], excluding: 7))
    }

    func testVideoStartingWhileDimmedWakesButDimNowDuringPlaybackHolds() {
        XCTAssertTrue(IdleDimmer.videoShouldWake(heldAtDim: false, heldNow: true))
        XCTAssertFalse(IdleDimmer.videoShouldWake(heldAtDim: true, heldNow: true))
        XCTAssertFalse(IdleDimmer.videoShouldWake(heldAtDim: false, heldNow: false))
    }

    func testLegacyKeyboardRestoreOnlyWritesToMatchingDarkKeyboard() {
        var current: [UInt64: Float] = [1: 0, 2: 0.7]
        var written: [UInt64: Float] = [:]
        let remaining = LegacyKeyboardBacklightRestore.recover(
            ["1": 0.4, "2": 0.3, "3": 0.6, "invalid": 0.8], present: [1, 2]
        ) { current[$0] ?? .nan } restore: { id, level in
            written[id] = level
            current[id] = level
            return true
        }
        XCTAssertEqual(written, [1: 0.4])
        XCTAssertEqual(remaining, ["3": 0.6])
    }

    func testLegacyKeyboardRestoreKeepsFailedAndUnverifiedWritesPending() {
        let levels: [String: Float] = ["1": 0.4, "2": 0.5]
        let remaining = LegacyKeyboardBacklightRestore.recover(
            levels, present: [1, 2], brightness: { _ in 0 }, restore: { id, _ in id == 2 }
        )
        XCTAssertEqual(remaining, levels)
    }

    func testAwayLetsTheLockScreenSleepButKeepsTheMacAwake() {
        let display = "PreventUserIdleDisplaySleep", system = "PreventUserIdleSystemSleep"
        XCTAssertEqual(KeepAwake.assertionType(keepsDisplayOn: true, dimsWhenIdle: true, locked: false), display)
        XCTAssertEqual(KeepAwake.assertionType(keepsDisplayOn: true, dimsWhenIdle: true, locked: true), system)
        XCTAssertEqual(KeepAwake.assertionType(keepsDisplayOn: true, dimsWhenIdle: false, locked: true), display, "Screen on is explicit")
        XCTAssertEqual(KeepAwake.assertionType(keepsDisplayOn: false, dimsWhenIdle: false, locked: false), system)
    }

    func testSavedSessionResumesOnlyWhileStillValid() throws {
        let now = Date()
        let away = KeepAwake.Saved(until: .indefinitely, keepsDisplayOn: true, onlyOnPower: false, dimsWhenIdle: true)
        let data = try JSONEncoder().encode(away)
        XCTAssertEqual(try JSONDecoder().decode(KeepAwake.Saved.self, from: data), away)
        XCTAssertNotNil(KeepAwake.resumable(away, now: now, isRunning: { _ in true }, launchDate: { _ in nil }))
        var timed = away; timed.until = .date(now.addingTimeInterval(-1))
        XCTAssertNil(KeepAwake.resumable(timed, now: now, isRunning: { _ in true }, launchDate: { _ in nil }))
        let launched = Date(timeIntervalSince1970: 1_000)
        var app = away; app.until = .appQuits(pid: 42, name: "Media Encoder", launched: launched)
        XCTAssertNotNil(KeepAwake.resumable(app, now: now, isRunning: { _ in true }, launchDate: { _ in launched }))
        XCTAssertNil(KeepAwake.resumable(app, now: now, isRunning: { _ in true }, launchDate: { _ in launched.addingTimeInterval(5) }))
    }

    func testChosenAppSessionEndsWhenPIDIsReused() {
        let launched = Date().addingTimeInterval(-100)
        let until = KeepAwake.Until.appQuits(pid: 42, name: "Selected", launched: launched)
        XCTAssertNil(KeepAwake.endReason(for: until, now: Date(), isRunning: { _ in true }, battery: nil, launchDate: { _ in launched }))
        XCTAssertNotNil(KeepAwake.endReason(for: until, now: Date(), isRunning: { _ in true }, battery: nil, launchDate: { _ in launched.addingTimeInterval(10) }))
        XCTAssertNotNil(KeepAwake.endReason(for: until, now: Date(), isRunning: { _ in false }, battery: nil))
    }

    func testAudioFailuresCannotBePresentedAsReady() {
        XCTAssertEqual(VolumeLimitEnforcer.Result.failed.phase, .blocked)
        XCTAssertEqual(VolumeLimitEnforcer.Result.unverified.phase, .blocked)
        XCTAssertEqual(VolumeLimitEnforcer.Result.rounded(0.8).phase, .blocked)
        XCTAssertEqual(VolumeLimitEnforcer.Result.applied(0.4).phase, .ready)
        var enforcer = ChannelVolumeLimitEnforcer()
        _ = enforcer.enforce(maximum: 0.4, read: { [0: 0.8] }, write: { _ in false })
        XCTAssertFalse(enforcer.verifiedWithinLimit)
        XCTAssertNil(enforcer.enforce(maximum: 0.4, read: { [0: 0.2, 1: 0.3] }, write: { _ in XCTFail("Quiet channels must not be written"); return false }))
        XCTAssertTrue(enforcer.verifiedWithinLimit)
    }

    func testVisibleClockRefreshDoesNotDependOnMenuBarCountdownPreference() {
        defaults.set(false, forKey: "keepAwakeCountdown")
        let before = defaults.persistentDomain(forName: domain)! as NSDictionary
        let awake = KeepAwake(defaults: defaults)
        XCTAssertFalse(awake.showsCountdown)
        let nextMinute = awake.clockNow.addingTimeInterval(65)
        awake.refreshClock(now: nextMinute)
        XCTAssertEqual(awake.clockNow, nextMinute)
        XCTAssertNil(awake.session)
        XCTAssertEqual(defaults.persistentDomain(forName: domain)! as NSDictionary, before)
    }

    func testDurationChoicesResolveFromStartTimeWithoutChangingDefaults() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for (choice, seconds) in [(SessionEndChoice.halfHour, 1800.0), (.oneHour, 3600), (.twoHours, 7200), (.fourHours, 14400)] {
            XCTAssertEqual(choice.resolve(now: now, date: .distantPast, app: nil), .date(now.addingTimeInterval(seconds)))
        }
        XCTAssertEqual(SessionEndChoice.indefinitely.resolve(now: now, date: .distantPast, app: nil), .indefinitely)
        XCTAssertNil(SessionEndChoice.time.resolve(now: now, date: now, app: nil))
        XCTAssertNil(SessionEndChoice.time.resolve(now: now, date: Date(timeIntervalSinceReferenceDate: .infinity), app: nil))
        XCTAssertEqual(SessionEndChoice.time.resolve(now: now, date: now.addingTimeInterval(1234), app: nil), .date(now.addingTimeInterval(1234)))
        XCTAssertNil(SessionEndChoice.appQuits.resolve(now: now, date: now, app: nil))
        let app = SessionApp(pid: 42, name: "Test App", launched: now)
        XCTAssertEqual(SessionEndChoice.appQuits.resolve(now: now, date: now, app: app), .appQuits(pid: 42, name: "Test App", launched: now))
    }

    func testCustomPauseRejectsInvalidDatesAndPreservesAllOtherPreferences() {
        defaults.set(false, forKey: "cleanCopiedLinks")
        defaults.set(Data([1, 2, 3]), forKey: "shortcut.keepAwake")
        let before = defaults.persistentDomain(forName: domain)!
        let pause = AutomationPause(defaults: defaults)
        let now = Date()
        for seconds in [900.0, 1800, 3600] {
            XCTAssertTrue(pause.pause(until: now.addingTimeInterval(seconds), now: now))
            XCTAssertEqual(pause.until, now.addingTimeInterval(seconds))
        }
        XCTAssertFalse(pause.pause(until: now, now: now))
        XCTAssertFalse(pause.pause(until: Date(timeIntervalSinceReferenceDate: .infinity), now: now))
        XCTAssertEqual(pause.until, now.addingTimeInterval(3600))
        pause.resume()
        XCTAssertEqual(defaults.persistentDomain(forName: domain)! as NSDictionary, before as NSDictionary)
    }

    func testNewShortcutIsUnassignedAndExistingAssignmentsStayByteIdentical() throws {
        let stored = try JSONEncoder().encode(Shortcut(keyCode: 10, modifiers: Shortcut.hyperModifiers, key: "X"))
        defaults.set(stored, forKey: "shortcut.keepAwake")
        defaults.set(Data(), forKey: "shortcut.clearNotifications")
        let before = defaults.persistentDomain(forName: domain)! as NSDictionary
        let store = ShortcutStore(defaults: defaults)
        XCTAssertNil(store.shortcut(for: .toggleAutomationPause))
        XCTAssertNil(store.shortcut(for: .clearNotifications))
        XCTAssertEqual(defaults.data(forKey: "shortcut.keepAwake"), stored)
        XCTAssertEqual(defaults.persistentDomain(forName: domain)! as NSDictionary, before)
    }

    func testStatusNavigationDoesNotActivateFeaturesOrWriteSettings() {
        defaults.set(false, forKey: Tweak.unzipDownloads.rawValue)
        let settings = TweakSettings(defaults: defaults)
        let controller = TweakController(defaults: defaults); controller.settings = settings
        let before = defaults.persistentDomain(forName: domain)! as NSDictionary
        let window = SettingsWindowController(settings: settings, tweaks: controller, launchAtLogin: LaunchAtLoginController())
        defer { window.close() }
        for pane in SettingsTab.allCases { window.selectPane(pane); window.sync() }
        XCTAssertEqual(window.activityStatusLabels.count, Tweak.allCases.count)
        XCTAssertEqual(controller.featureStatus(for: .unzipDownloads).phase, .off)
        XCTAssertEqual(controller.featureStatus(for: .autoConnectShares).phase, .waiting)
        XCTAssertEqual(defaults.persistentDomain(forName: domain)! as NSDictionary, before)
        XCTAssertNil(controller.keepAwake.session)
    }

    func testSettingsSearchFiltersCategoriesAndRowsWithoutWritingPreferences() {
        let settings = TweakSettings(defaults: defaults)
        let controller = TweakController(defaults: defaults); controller.settings = settings
        let before = defaults.persistentDomain(forName: domain)! as NSDictionary
        let window = SettingsWindowController(settings: settings, tweaks: controller, launchAtLogin: LaunchAtLoginController())
        defer { window.close() }
        window.filterSettings("fantastical")
        XCTAssertEqual(window.selectedPane, .files)
        XCTAssertEqual(window.toggleRows[.calendarInvites]?.isHidden, false)
        XCTAssertEqual(window.toggleRows[.lowercaseExtensions]?.isHidden, true)
        window.filterSettings("")
        XCTAssertEqual(window.toggleRows[.lowercaseExtensions]?.isHidden, false)
        XCTAssertEqual(defaults.persistentDomain(forName: domain)! as NSDictionary, before)
    }

    func testExpandedSessionControlsScheduleDocumentMeasurement() async throws {
        let settings = TweakSettings(defaults: defaults)
        let controller = TweakController(defaults: defaults); controller.settings = settings
        let window = SettingsWindowController(settings: settings, tweaks: controller, launchAtLogin: LaunchAtLoginController())
        defer { window.close() }
        window.window?.alphaValue = 0
        window.window?.ignoresMouseEvents = true
        window.showWindow(nil); window.selectPane(.sleep)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let scroll = try XCTUnwrap(descendants(window.window!.contentView!).compactMap { $0 as? NSScrollView }.first { $0.identifier?.rawValue == "settings-content" })
        let page = try XCTUnwrap(scroll.documentView as? SettingsPage)
        let original = page.frame.height
        window.awakeEnd.choice.selectItem(at: SessionEndChoice.time.rawValue)
        window.awakeEnd.changed()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertGreaterThan(page.frame.height, original)
        XCTAssertGreaterThanOrEqual(page.frame.height + 0.5, page.column.fittingSize.height)
    }

    func testRoutineProgressAndRepeatedFailuresDoNotFloodHistory() {
        let controller = TweakController(defaults: defaults)
        controller.settings = TweakSettings(defaults: defaults)
        let waiting = FeatureRuntime(phase: .waiting, message: "Share server unavailable")
        for _ in 0..<20 {
            controller.updateRuntime(.autoConnectShares, status: .init(phase: .working, message: "Checking"))
            controller.updateRuntime(.autoConnectShares, status: waiting)
        }
        XCTAssertEqual(controller.recentActions.entries.count, 1)
        controller.updateRuntime(.autoConnectShares, status: .init(phase: .ready, message: "Connected"))
        controller.updateRuntime(.autoConnectShares, status: waiting)
        XCTAssertEqual(controller.recentActions.entries.count, 3)
        controller.settings?.set(.autoConnectShares, on: false)
        controller.updateRuntime(.autoConnectShares, status: .init(phase: .ready, message: "Old result"))
        XCTAssertEqual(controller.recentActions.entries.count, 3)
    }

    func testLateReachabilityFailureCannotOverwriteRestartedStatus() async throws {
        var continuation: CheckedContinuation<Bool, Never>?
        var states: [FeatureRuntime] = []
        var mounted = false
        let url = URL(string: "smb://fixture.invalid/share")!
        let connector = ShareAutoConnect(mounted: { mounted ? [url] : [] }, reachable: { _ in
            await withCheckedContinuation { continuation = $0 }
        }, mount: { _ in XCTFail("No real mount"); return false }, wait: { _ in }, watchConnectivity: false)
        connector.shares = [url]; connector.onStatus = { states.append($0) }; connector.start()
        for _ in 0..<100 where continuation == nil { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertNotNil(continuation)
        connector.stop(); mounted = true; connector.start()
        try await Task.sleep(for: .milliseconds(20))
        continuation?.resume(returning: false)
        try await Task.sleep(for: .milliseconds(20))
        connector.stop()
        XCTAssertEqual(states.last?.phase, .ready)
        XCTAssertFalse(states.contains { $0.phase == .waiting })
    }

    func testEthernetStatusCannotBeRestampedOrSuppressedAcrossGenerations() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let worker = EthernetHandoffWorker(directory: directory, commandRunner: { _, _, _ in
            XCTFail("Status verification must not change the network"); return .init(status: -1, text: "")
        })
        defer { worker.queue.sync {}; try? FileManager.default.removeItem(at: directory) }
        let calls = StatusCount()
        worker.onStatus = { _, _ in calls.record() }
        worker.publish(.ready, "Same status", session: 0)
        worker.stop()
        worker.publish(.ready, "Old proof", session: 0)
        worker.publish(.ready, "Same status", session: 1)
        XCTAssertEqual(calls.value, 2)
        XCTAssertFalse(worker.acceptsStatus(0))
        XCTAssertTrue(worker.acceptsStatus(1))
    }

    func testOldSleepRestoreFailureCannotOverwriteNewRecoveryStatus() async throws {
        let url = URL(string: "smb://fixture.invalid/share")!
        defaults.set([url.absoluteString], forKey: ShareRemountQueue.key)
        var continuation: CheckedContinuation<Bool, Never>?
        var mounted = false, states: [FeatureRuntime] = []
        let queue = ShareRemountQueue(defaults: defaults, mounted: { mounted ? [url] : [] }, reachable: { _ in
            await withCheckedContinuation { continuation = $0 }
        }, mount: { _ in XCTFail("No real mounts"); return false },
                                     wait: { _ in try await Task.sleep(for: .milliseconds(5)) }, watchConnectivity: false)
        queue.onStatus = { states.append($0) }; queue.resume()
        for _ in 0..<100 where continuation == nil { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertNotNil(continuation)
        queue.suspend(); mounted = true; queue.resume()
        try await Task.sleep(for: .milliseconds(20))
        let count = states.count
        continuation?.resume(returning: false)
        try await Task.sleep(for: .milliseconds(20))
        queue.suspend()
        XCTAssertEqual(states.count, count)
        XCTAssertEqual(states.last?.phase, .ready)
    }

    func testShareStatusReportsUnavailableAndConnectedWithoutRealMounts() async throws {
        var states: [FeatureRuntime] = [], checks = 0
        let url = URL(string: "smb://fixture.invalid/share")!
        let connector = ShareAutoConnect(mounted: { checks > 1 ? [url] : [] }, reachable: { _ in false },
                                         mount: { _ in XCTFail("An unavailable server must not be mounted"); return false },
                                         wait: { _ in checks += 1 }, watchConnectivity: false)
        connector.onStatus = { states.append($0) }; connector.shares = [url]
        connector.start()
        try await Task.sleep(for: .milliseconds(30))
        connector.stop()
        XCTAssertEqual(states.last?.phase, .ready)
        XCTAssertTrue(states.contains { $0.phase == .waiting })
    }

    /// All switches off, no shortcuts, no shares. `onChange` only records: wiring it to
    /// `TweakController.apply` would start the real features.
    private func switchPanel() -> (settings: TweakSettings, controller: TweakController, window: SettingsWindowController) {
        XCTAssertTrue(TweakSettings.prepareFirstLaunch(defaults: defaults))
        let settings = TweakSettings(defaults: defaults, mountedShares: { XCTFail("Unexpected discovery"); return [] })
        let controller = TweakController(defaults: defaults); controller.settings = settings
        let window = SettingsWindowController(settings: settings, tweaks: controller, launchAtLogin: LaunchAtLoginController())
        return (settings, controller, window)
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }

    func testEverySwitchTogglesOnlyItselfPersistsAndReturnsToOff() throws {
        let (settings, controller, window) = switchPanel()
        defer { window.close() }
        var changes: [Tweak] = []
        settings.onChange = { changes.append($0) }
        // Explicit, so a changed permission flag or status cannot pass as its own oracle.
        let needsAccess: Set<Tweak> = [.blockMusicLaunch, .clearNotificationsHotKey, .dismissShortcutNotifications,
                                       .greenButtonFills, .quitOnLastWindow, .windowLayouts]
        let needsSetup: Set<Tweak> = [.clearNotificationsHotKey, .keepAwakeHotKey, .safeEjectHotKey, .windowLayouts,
                                      .deviceVolumeLimits, .autoConnectShares]
        let root = try XCTUnwrap(window.window?.contentView)
        let bannerTitle = try XCTUnwrap(descendants(root).compactMap { $0 as? NSTextField }
            .first { $0.stringValue == "Accessibility permission needed" })
        let baseline = try XCTUnwrap(defaults.persistentDomain(forName: domain))
        var visited: [Tweak] = []

        for tab in SettingsTab.allCases {
            window.selectPane(tab)
            for tweak in tab.tweaks {
                visited.append(tweak)
                let name = tweak.rawValue
                let toggle = try XCTUnwrap(window.toggles[tweak], name)
                let note = try XCTUnwrap(window.accessNotes[tweak], name)
                let activity = try XCTUnwrap(window.activityStatusRows[tweak], name)
                XCTAssertTrue(toggle.isDescendant(of: root), "\(name) is not on the \(tab.title) page")
                XCTAssertEqual(toggle.identifier?.rawValue, name)
                XCTAssertEqual(toggle.title, tweak.title)
                XCTAssertTrue(toggle.isEnabled, name)

                changes = []
                toggle.performClick(nil)
                window.sync()
                XCTAssertEqual(changes, [tweak], name)
                XCTAssertEqual(settings.enabled, [tweak], name)
                XCTAssertEqual(Set(window.toggles.filter { $0.value.state == .on }.keys), [tweak], name)
                var expected = baseline
                expected[name] = true
                XCTAssertEqual(defaults.persistentDomain(forName: domain) as NSDictionary?, expected as NSDictionary, name)
                XCTAssertEqual(TweakSettings(defaults: defaults).enabled, [tweak], "\(name) after reload")

                let blocked = needsAccess.contains(tweak) && !controller.hasAccessibility
                let phase: FeatureRuntime.Phase = blocked ? .blocked : (needsSetup.contains(tweak) ? .waiting : .ready)
                let status = controller.featureStatus(for: tweak)
                XCTAssertEqual(status.phase, phase, name)
                XCTAssertFalse(note.isHidden, name)
                XCTAssertEqual(note.stringValue, status.text, name)
                XCTAssertEqual(window.activityStatusLabels[tweak]?.stringValue, status.text, name)
                XCTAssertEqual(activity.isHidden, phase == .ready, name)
                XCTAssertEqual(bannerTitle.isHiddenOrHasHiddenAncestor, !blocked, name)

                changes = []
                toggle.performClick(nil)
                window.sync()
                XCTAssertEqual(changes, [tweak], name)
                XCTAssertEqual(toggle.state, .off, name)
                XCTAssertTrue(settings.enabled.isEmpty, name)
                XCTAssertEqual(defaults.persistentDomain(forName: domain) as NSDictionary?, baseline as NSDictionary, name)
                XCTAssertTrue(TweakSettings(defaults: defaults).enabled.isEmpty, "\(name) after reload")
                XCTAssertEqual(controller.featureStatus(for: tweak).phase, .off, name)
                XCTAssertTrue(note.isHidden && activity.isHidden, name)
                XCTAssertTrue(bannerTitle.isHiddenOrHasHiddenAncestor, name)
            }
        }
        XCTAssertEqual(visited.count, Tweak.allCases.count, "each switch is on exactly one page")
        XCTAssertEqual(Set(visited), Set(Tweak.allCases))
        XCTAssertNil(controller.keepAwake.session)
        XCTAssertTrue(controller.recentActions.entries.isEmpty)
    }

    func testSwitchesStayIndependentWhenCombinedAndOnlyAutomationPauses() throws {
        // A saved pause is loaded before the controller installs its callback, so no feature is applied.
        defaults.set(Date().addingTimeInterval(3600), forKey: "fileAutomationPausedUntil")
        let (settings, controller, window) = switchPanel()
        defer { window.close() }
        var on: Set<Tweak> = []
        for tweak in Tweak.allCases {
            try XCTUnwrap(window.toggles[tweak]).performClick(nil)
            on.insert(tweak)
            XCTAssertEqual(settings.enabled, on, tweak.rawValue)
            XCTAssertEqual(TweakSettings(defaults: defaults).enabled, on, tweak.rawValue)
        }
        window.sync()
        let pausable: Set<Tweak> = [.lowercaseExtensions, .calendarInvites, .unzipDownloads, .duplicateDownloads,
                                    .dmgInstaller, .cleanCopiedLinks]
        for tweak in Tweak.allCases {
            XCTAssertEqual(window.toggles[tweak]?.state, .on, "\(tweak) keeps its saved switch while paused")
            XCTAssertEqual(controller.featureStatus(for: tweak).phase == .paused, pausable.contains(tweak), tweak.rawValue)
            XCTAssertEqual(controller.shouldRun(tweak), !pausable.contains(tweak), tweak.rawValue)
        }
        for tweak in Tweak.allCases {
            try XCTUnwrap(window.toggles[tweak]).performClick(nil)
            on.remove(tweak)
            XCTAssertEqual(settings.enabled, on, tweak.rawValue)
            XCTAssertEqual(TweakSettings(defaults: defaults).enabled, on, tweak.rawValue)
            XCTAssertEqual(controller.featureStatus(for: tweak).phase, .off, tweak.rawValue)
        }
        XCTAssertTrue(controller.automationPause.isPaused, "switches never end a pause")
        XCTAssertNil(controller.keepAwake.session)
    }
}
