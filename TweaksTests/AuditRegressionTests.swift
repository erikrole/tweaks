import AppKit
import XCTest
@testable import Tweaks

/// Regressions for the defects found in the 2026-12-11 per-tweak audit.
@MainActor
final class AuditRegressionTests: XCTestCase {
    private var domain: String!
    private var defaults: UserDefaults!
    private var pasteboard: NSPasteboard!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        domain = "TweaksAudit-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: domain)!
        pasteboard = NSPasteboard.withUniqueName()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: domain)
        pasteboard.releaseGlobally()
    }

    // MARK: Copied links

    func testCleaningLeavesKeptParametersByteForByte() {
        XCTAssertEqual(LinkCleaner.clean("https://example.com/search?q=c%2B%2B&utm_source=x"), "https://example.com/search?q=c%2B%2B")
        XCTAssertEqual(LinkCleaner.clean("https://example.com/p?sig=ab%2Bcd%3D%3D&fbclid=1&next=%2Fa%3Fb"),
                       "https://example.com/p?sig=ab%2Bcd%3D%3D&next=%2Fa%3Fb")
        XCTAssertEqual(LinkCleaner.clean("https://example.com/?a=1+2&utm_medium=x#frag"), "https://example.com/?a=1+2#frag")
        // Stray percent signs are normalised by URLComponents, never a trap on the clipboard poll.
        XCTAssertEqual(LinkCleaner.clean("https://example.com/?q=100%&utm_source=x"), "https://example.com/?q=100%25")
        XCTAssertEqual(LinkCleaner.clean("https://example.com/?a=%zz&fbclid=1"), "https://example.com/?a=%25zz")
        XCTAssertEqual(LinkCleaner.clean("https://example.com/?%=1&utm_a=b"), "https://example.com/?%25=1")
        // An encoded parameter name is still recognised.
        XCTAssertEqual(LinkCleaner.clean("https://example.com/?a=1&utm%5Fsource=x"), "https://example.com/?a=1")
    }

    func testFailedCleanWritePutsTheCopiedLinkBack() {
        let link = "https://example.com/?id=1&utm_source=x"
        pasteboard.setString(link, forType: .string)
        var writes = 0
        let cleaner = LinkCleaner(defaults: defaults, pasteboard: pasteboard, writeItems: { board, items in
            writes += 1
            return writes == 1 ? false : board.writeObjects(items)
        })
        XCTAssertFalse(cleaner.cleanNow())
        XCTAssertEqual(pasteboard.string(forType: .string), link, "a failed rewrite must not leave an empty clipboard")
        XCTAssertFalse(cleaner.canRestore)
        XCTAssertTrue(cleaner.status.contains("unchanged"))
    }

    func testFailedRestoreKeepsTheCleanedLinkAndCanBeRetried() {
        let link = "https://example.com/?id=1&utm_source=x"
        pasteboard.setString(link, forType: .string)
        var writes = 0
        let cleaner = LinkCleaner(defaults: defaults, pasteboard: pasteboard, writeItems: { board, items in
            writes += 1
            return writes == 2 ? false : board.writeObjects(items) // the first restore attempt fails
        })
        XCTAssertTrue(cleaner.cleanNow())
        XCTAssertFalse(cleaner.restoreOriginal())
        XCTAssertEqual(pasteboard.string(forType: .string), "https://example.com/?id=1", "a failed restore must not empty the clipboard")
        XCTAssertTrue(cleaner.canRestore, "the original stays available")
        XCTAssertTrue(cleaner.restoreOriginal())
        XCTAssertEqual(pasteboard.string(forType: .string), link)
    }

    func testAWindowOfUnknownKindIsNotCountedAsClosed() {
        XCTAssertEqual(LastWindowQuitter.standardWindowCount(subroles: []), 0)
        XCTAssertEqual(LastWindowQuitter.standardWindowCount(subroles: [kAXStandardWindowSubrole, kAXDialogSubrole]), 1)
        XCTAssertNil(LastWindowQuitter.standardWindowCount(subroles: [nil]))
        XCTAssertNil(LastWindowQuitter.standardWindowCount(subroles: [kAXDialogSubrole, nil]))
    }

    func testAFileWithAnotherHardLinkIsNeverOfferedAsADuplicate() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "tweaks-audit-links-\(UUID().uuidString)")
        let folder = root.appending(path: "Downloads"), elsewhere = root.appending(path: "Elsewhere")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = folder.appending(path: "Old.txt"), new = folder.appending(path: "New.txt")
        try Data("same content".utf8).write(to: old)
        try Data("same content".utf8).write(to: new)
        XCTAssertNotNil(DuplicateFiles.find(for: new, in: folder))
        try FileManager.default.linkItem(at: new, to: elsewhere.appending(path: "New link.txt"))
        XCTAssertNil(DuplicateFiles.find(for: new, in: folder), "trashing the new copy would leave its other name behind")
        try FileManager.default.removeItem(at: elsewhere.appending(path: "New link.txt"))
        try FileManager.default.linkItem(at: old, to: elsewhere.appending(path: "Old link.txt"))
        XCTAssertNil(DuplicateFiles.find(for: new, in: folder))
    }

    func testAnImageReplacedAtItsPathIsNotTheSameFile() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "tweaks-audit-image-\(UUID().uuidString).dmg")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("first".utf8).write(to: file)
        let version = try XCTUnwrap(FileVersion.read(file))
        XCTAssertTrue(version.identifies(file))
        try Data("another download".utf8).write(to: file, options: .atomic)
        XCTAssertFalse(version.identifies(file))
    }

    // MARK: Keep Awake links

    private func request(_ link: String) -> KeepAwake.LinkRequest {
        let url = URL(string: link)!
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return KeepAwake.linkRequest(path: url.path(), value: { KeepAwake.linkValue($0, in: items) }, now: now)
    }

    func testLinksThatNameSomethingUnusableStartNothing() {
        for link in ["tweaks://awake?minutes=abc", "tweaks://awake?minutes=0", "tweaks://awake?minutes=-5",
                     "tweaks://awake?minutes=1e9", "tweaks://awake?hours=inf", "tweaks://awake?until=25:00",
                     "tweaks://awake?until=2026-12-12T08:00", "tweaks://awake?done=nope", "tweaks://awake?app=",
                     "tweaks://awake/unknown", "tweaks://awake?minutes=abc&done=render",
                     // Named without a value, or with a field that isn't a number.
                     "tweaks://awake?minutes", "tweaks://awake?hours", "tweaks://awake?until", "tweaks://awake?done",
                     "tweaks://awake?app", "tweaks://awake?until=12:bad:30", "tweaks://awake?until=12::30",
                     "tweaks://awake?until=:30"] {
            XCTAssertEqual(request(link), .invalid, link)
        }
    }

    func testDocumentedLinksStillResolveWithOrWithoutATrailingSlash() {
        XCTAssertEqual(request("tweaks://awake/away"), .away)
        XCTAssertEqual(request("tweaks://awake/away/"), .away)
        XCTAssertEqual(request("tweaks://awake/screenon"), .screenOn)
        XCTAssertEqual(request("tweaks://awake/screenoff/"), .screenOff)
        XCTAssertEqual(request("tweaks://awake/stop"), .stop)
        XCTAssertEqual(request("tweaks://awake/toggle"), .toggle)
        XCTAssertEqual(request("tweaks://awake/menu"), .menu)
        XCTAssertEqual(request("tweaks://awake?minutes=45"), .start(.date(now.addingTimeInterval(2700))))
        XCTAssertEqual(request("tweaks://awake/?hours=1.5"), .start(.date(now.addingTimeInterval(5400))))
        XCTAssertEqual(request("tweaks://awake?done=render"), .start(.done(.render)))
        XCTAssertEqual(request("tweaks://awake?done=copy"), .start(.done(.nasCopy)))
        XCTAssertEqual(request("tweaks://awake?app=com.example.app"), .app("com.example.app"))
        XCTAssertEqual(request("tweaks://awake"), .start(.date(now.addingTimeInterval(KeepAwake.defaultDuration))))
    }

    // MARK: Eject before sleep

    private final class Ejected: @unchecked Sendable {
        private let lock = NSLock()
        private var devices: [String] = []
        func add(_ device: String) { lock.withLock { devices.append(device) } }
        var all: [String] { lock.withLock { devices } }
    }

    func testSleepEjectNeverFallsBackWhenDrivesCannotBeInspected() {
        let ejected = Ejected()
        let ejector = SleepEjector(backend: .init(drives: { throw CocoaError(.fileReadUnknown) }, users: { _ in [] },
                                                 rendering: { false }, eject: { ejected.add($0) }))
        ejector.ejectAll()
        XCTAssertEqual(ejected.all, [])
    }

    func testSleepEjectLeavesTheWholeDriveWhenASiblingVolumeIsBusy() {
        let ejected = Ejected()
        let busy = URL(fileURLWithPath: "/Volumes/B")
        let drive = EjectDrive(device: "disk9", name: "A / B", volumes: [URL(fileURLWithPath: "/Volumes/A"), busy], identity: "a|b")
        let idle = EjectDrive(device: "disk8", name: "Card", volumes: [URL(fileURLWithPath: "/Volumes/Card")], identity: "c")
        let backend = SafeEjectEngine.Backend(drives: { [idle, drive] }, users: { $0 == busy ? ["Premiere"] : [] },
                                              rendering: { false }, eject: { ejected.add($0) })
        SleepEjector(backend: backend).ejectAll()
        XCTAssertEqual(ejected.all, ["disk8"])
        let outcomes = SafeEjectEngine.outcomes(backend)
        XCTAssertEqual(outcomes.map(\.kind), [.ejected, .kept])
        let notice = SleepEjector.wakeNotice(for: outcomes, externalDrivesMounted: { true })
        XCTAssertEqual(notice?.body.contains("A / B: in use by Premiere."), true)
        XCTAssertEqual(notice?.body.contains("Card"), false, "an ejected drive is not reported")
    }

    func testWakeNoticeGivesTheRealReasonAndStaysQuietWhenNothingWasLeft() {
        let drive = EjectDrive(device: "disk9", name: "Media", volumes: [URL(fileURLWithPath: "/Volumes/Media")], identity: "m")
        let rendering = SafeEjectEngine.outcomes(.init(drives: { [drive] }, users: { _ in [] }, rendering: { true }, eject: { _ in }))
        XCTAssertEqual(SleepEjector.wakeNotice(for: rendering, externalDrivesMounted: { true })?.body.contains("render engine"), true)

        let none = SafeEjectEngine.outcomes(.init(drives: { [] }, users: { _ in [] }, rendering: { false }, eject: { _ in }))
        XCTAssertNil(SleepEjector.wakeNotice(for: none, externalDrivesMounted: { true }))

        let unknown = SafeEjectEngine.outcomes(.init(drives: { throw CocoaError(.fileReadUnknown) }, users: { _ in [] },
                                                      rendering: { false }, eject: { _ in }))
        XCTAssertEqual(unknown.map(\.kind), [.uninspected])
        XCTAssertNil(SleepEjector.wakeNotice(for: unknown, externalDrivesMounted: { false }))
        XCTAssertNotNil(SleepEjector.wakeNotice(for: unknown, externalDrivesMounted: { true }))
        XCTAssertNil(SleepEjector.wakeNotice(for: [], externalDrivesMounted: { true }))
    }

    // MARK: Green button

    func testGreenButtonLeavesDisabledButtonsAndFullScreenWindowsToMacOS() {
        XCTAssertTrue(GreenButtonFill.shouldHandle(enabled: true, fullScreen: false, optionDown: false))
        XCTAssertTrue(GreenButtonFill.shouldHandle(enabled: nil, fullScreen: nil, optionDown: false), "apps that don't report either still fill")
        XCTAssertFalse(GreenButtonFill.shouldHandle(enabled: false, fullScreen: false, optionDown: false), "fixed-size window")
        XCTAssertFalse(GreenButtonFill.shouldHandle(enabled: false, fullScreen: false, optionDown: true))
        XCTAssertFalse(GreenButtonFill.shouldHandle(enabled: true, fullScreen: true, optionDown: false), "a plain click must leave full screen")
        XCTAssertTrue(GreenButtonFill.shouldHandle(enabled: true, fullScreen: true, optionDown: true), "Option still toggles full screen")
    }

    // MARK: Volume status

    func testWakeResultDoesNotReplaceTheDeviceLimitStatus() {
        let limits = DeviceVolumeLimits(defaults: defaults)
        let status = limits.status
        let phase = limits.statusPhase
        var recorded: [String] = []
        limits.onAction = { recorded.append($0) }
        limits.report(.unverified, name: "Display")
        XCTAssertEqual(limits.status, status)
        XCTAssertEqual(limits.statusPhase, phase)
        XCTAssertEqual(limits.wakeStatus?.phase, .blocked)
        XCTAssertEqual(recorded, ["Could not verify the wake volume limit for Display."])
    }

    // MARK: Pause

    func testPauseEndingAnotherDayShowsItsDate() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        let today = now.addingTimeInterval(1800)
        let later = now.addingTimeInterval(3 * 86400)
        XCTAssertEqual(AutomationPause.describe(today, now: now, calendar: calendar), today.formatted(date: .omitted, time: .shortened))
        XCTAssertEqual(AutomationPause.describe(later, now: now, calendar: calendar), later.formatted(date: .abbreviated, time: .shortened))
        XCTAssertNotEqual(AutomationPause.describe(later, now: now, calendar: calendar), later.formatted(date: .omitted, time: .shortened))
    }

    func testExpiredPauseDeadlineIsRemovedAtLaunch() {
        defaults.set(now.addingTimeInterval(-60), forKey: "fileAutomationPausedUntil")
        let pause = AutomationPause(defaults: defaults, now: now)
        XCTAssertFalse(pause.isPaused)
        XCTAssertNil(defaults.object(forKey: "fileAutomationPausedUntil"))
    }
}

/// Keep Awake decisions that must not need a real power assertion to check.
@MainActor
final class KeepAwakeDecisionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func session(_ until: KeepAwake.Until, away: Bool = false, warned: Bool = false) -> KeepAwake.Session {
        .init(until: until, keepsDisplayOn: true, onlyOnPower: false, dimsWhenIdle: away, startedAt: now, warned: warned)
    }

    func testTapStartsStopsOrExtendsOnlyAfterTheHeadsUp() {
        let end = KeepAwake.Until.date(now.addingTimeInterval(240))
        XCTAssertEqual(KeepAwake.tapResponse(to: nil), .startScreenOn)
        XCTAssertEqual(KeepAwake.tapResponse(to: session(.indefinitely)), .stop)
        XCTAssertEqual(KeepAwake.tapResponse(to: session(.indefinitely, away: true)), .stop)
        XCTAssertEqual(KeepAwake.tapResponse(to: session(end)), .stop, "no heads-up shown yet, so a tap still stops")
        XCTAssertEqual(KeepAwake.tapResponse(to: session(end, warned: true)), .extend(3600))
        XCTAssertEqual(KeepAwake.tapResponse(to: session(.done(.render), warned: true)), .stop)
    }

    func testHoldSwitchesToAwayWithoutDroppingTheEnd() {
        let end = KeepAwake.Until.date(now.addingTimeInterval(7200))
        let app = KeepAwake.Until.appQuits(pid: 42, name: "Media Encoder", launched: now)
        XCTAssertEqual(KeepAwake.holdResponse(to: nil), .startAway(.indefinitely))
        XCTAssertEqual(KeepAwake.holdResponse(to: session(.indefinitely)), .startAway(.indefinitely))
        XCTAssertEqual(KeepAwake.holdResponse(to: session(end)), .startAway(end))
        XCTAssertEqual(KeepAwake.holdResponse(to: session(app)), .startAway(app))
        XCTAssertEqual(KeepAwake.holdResponse(to: session(end, away: true)), .stop)
        XCTAssertEqual(KeepAwake.awayEnd(switchingFrom: session(.done(.upload))), .done(.upload), "Dim now keeps the end too")
        XCTAssertEqual(KeepAwake.awayEnd(switchingFrom: nil), .indefinitely)
    }

    func testTheDimmerOnlyRunsForALiveUnpausedAwaySession() {
        XCTAssertFalse(KeepAwake.dimmerMayRun(for: nil), "a session stopped at the battery floor must not dim")
        XCTAssertFalse(KeepAwake.dimmerMayRun(for: session(.indefinitely)))
        XCTAssertTrue(KeepAwake.dimmerMayRun(for: session(.indefinitely, away: true)))
        var paused = session(.indefinitely, away: true)
        paused.pausedOnBattery = true
        XCTAssertFalse(KeepAwake.dimmerMayRun(for: paused))
    }

    func testPanelDimNowKeepsARunningEndUnlessOneWasPicked() {
        XCTAssertTrue(PanelModel.dimNowKeepsEnd(sessionRunning: true, userChoseEnd: false))
        XCTAssertFalse(PanelModel.dimNowKeepsEnd(sessionRunning: true, userChoseEnd: true))
        XCTAssertFalse(PanelModel.dimNowKeepsEnd(sessionRunning: false, userChoseEnd: false))
    }

    func testPanelArrowsOnlyReachTheVisibleCards() {
        let ids = ["away", "screen-on"]
        XCTAssertEqual(PanelModel.selection(after: "away", step: 1, in: ids), "screen-on")
        XCTAssertEqual(PanelModel.selection(after: "screen-on", step: 1, in: ids), "away")
        XCTAssertEqual(PanelModel.selection(after: "away", step: -1, in: ids), "screen-on")
        XCTAssertEqual(PanelModel.selection(after: "stop", step: 1, in: ids), "away")

        let domain = "TweaksPanel-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let model = PanelModel(keepAwake: KeepAwake(defaults: defaults))
        XCTAssertEqual(model.modes.map(\.id), ids)
        XCTAssertNil(model.stopItem)
        for keyCode: UInt16 in [124, 125, 123, 126, 124, 124, 126] {
            XCTAssertTrue(model.handleKey("", keyCode: keyCode))
            XCTAssertTrue(ids.contains(model.selection), "arrow \(keyCode) left the cards")
        }
        XCTAssertEqual(model.selection, "screen-on")
    }
}
