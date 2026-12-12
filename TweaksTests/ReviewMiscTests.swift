import AppKit
import IOKit.pwr_mgt
import UserNotifications
import XCTest
@testable import Tweaks

/// Regression tests for the independent 0.1.14 review (Misc group).
@MainActor
final class ReviewMiscTests: XCTestCase {
    private var defaults: UserDefaults!
    private var pasteboard: NSPasteboard!
    private var domain = ""

    override func setUp() async throws {
        domain = "ReviewMiscTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: domain)!
        pasteboard = NSPasteboard.withUniqueName()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: domain)
        pasteboard.releaseGlobally()
    }

    // MARK: 24 · a refused render hold is Blocked, never Ready

    func testRefusedRenderHoldIsBlockedAndRetriedOnTheNextCheck() {
        var attempts = 0
        var succeed = false
        var released: [IOPMAssertionID] = []
        // Injected: never takes a real power assertion.
        let render = RenderKeepAwake(createAssertion: { _ in attempts += 1; return succeed ? 42 : nil },
                                     releaseAssertion: { released.append($0) })
        render.hold(for: "aerender")
        XCTAssertNil(render.holdingFor)
        XCTAssertEqual(render.holdFailedFor, "aerender")
        let blocked = RenderKeepAwake.runtime(holdingFor: render.holdingFor, holdFailedFor: render.holdFailedFor)
        XCTAssertEqual(blocked.phase, .blocked)
        XCTAssertTrue(blocked.message.contains("aerender"))

        succeed = true
        render.hold(for: "aerender")
        XCTAssertEqual(attempts, 2, "each check retries once")
        XCTAssertEqual(render.holdingFor, "aerender")
        XCTAssertNil(render.holdFailedFor)
        XCTAssertEqual(RenderKeepAwake.runtime(holdingFor: render.holdingFor, holdFailedFor: nil).phase, .active)
        render.release()
        XCTAssertEqual(released, [42])
        XCTAssertEqual(RenderKeepAwake.runtime(holdingFor: render.holdingFor, holdFailedFor: render.holdFailedFor).phase, .ready)
    }

    // MARK: 28 · sleep eject has one overall deadline and fails closed

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var devices: [String] = []
        private var count = 0
        func eject(_ device: String) { lock.withLock { devices.append(device) } }
        var ejected: [String] { lock.withLock { devices } }
        func next() -> Int { lock.withLock { count += 1; return count } }
    }

    nonisolated private static func drive(_ n: Int) -> EjectDrive {
        EjectDrive(device: "disk\(n)", name: "Drive \(n)", volumes: [URL(fileURLWithPath: "/Volumes/Drive\(n)")], identity: "\(n)")
    }

    func testSleepEjectWaitsOnlyForItsBudgetAndEjectsNothingAfterIt() {
        let recorder = Recorder()
        let drives = [Self.drive(1), Self.drive(2)]
        // A process scan that outlasts the whole budget.
        let backend = SafeEjectEngine.Backend(drives: { drives }, users: { _ in Thread.sleep(forTimeInterval: 0.6); return [] },
                                              rendering: { false }, eject: { recorder.eject($0) })
        let ejector = SleepEjector(backend: backend)
        let started = Date()
        ejector.ejectAll(budget: 0.3)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.55, "the main thread waits at most the budget")
        XCTAssertEqual(ejector.outcomes.map(\.kind), [.kept, .kept])
        XCTAssertEqual(ejector.outcomes.map(\.message), drives.map { "\($0.name): \(SafeEjectEngine.outOfTime)" })
        // Let the worker finish: it must not eject after the deadline.
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertEqual(recorder.ejected, [])
        XCTAssertEqual(ejector.outcomes.map(\.kind), [.kept, .kept])
    }

    func testSleepEjectStillEjectsWithinTheBudget() {
        let recorder = Recorder()
        let backend = SafeEjectEngine.Backend(drives: { [Self.drive(1)] }, users: { _ in [] }, rendering: { false },
                                              eject: { recorder.eject($0) })
        let ejector = SleepEjector(backend: backend)
        ejector.ejectAll(budget: 5)
        XCTAssertEqual(recorder.ejected, ["disk1"])
        XCTAssertEqual(ejector.outcomes.map(\.kind), [.ejected])
    }

    func testExpiredBudgetBeforeInventoryInspectsNothing() {
        let outcomes = SafeEjectEngine.outcomes(.init(drives: { XCTFail("no inventory after the deadline"); return [] },
                                                      users: { _ in [] }, rendering: { false }, eject: { _ in XCTFail() }),
                                                expired: { true })
        XCTAssertEqual(outcomes.map(\.kind), [.uninspected])
    }

    // MARK: 29 · every drive gets a named outcome

    func testRenderAtStartKeepsEveryDriveByName() {
        let drives = [Self.drive(1), Self.drive(2)]
        let outcomes = SafeEjectEngine.outcomes(.init(drives: { drives }, users: { _ in [] }, rendering: { true }, eject: { _ in XCTFail() }))
        XCTAssertEqual(outcomes.map(\.kind), [.kept, .kept])
        XCTAssertEqual(outcomes.map(\.message), ["Drive 1: a render engine is running; left connected.",
                                                 "Drive 2: a render engine is running; left connected."])
    }

    func testRenderStartingMidwayKeepsEarlierResultsAndNamesTheRest() {
        let recorder = Recorder()
        let drives = [Self.drive(1), Self.drive(2), Self.drive(3)]
        let backend = SafeEjectEngine.Backend(drives: { drives }, users: { _ in [] },
                                              rendering: { !recorder.ejected.isEmpty }, eject: { recorder.eject($0) })
        let outcomes = SafeEjectEngine.outcomes(backend)
        XCTAssertEqual(recorder.ejected, ["disk1"])
        XCTAssertEqual(outcomes.map(\.message), ["Ejected Drive 1.",
                                                 "Drive 2: a render engine started; left connected.",
                                                 "Drive 3: a render engine started; left connected."])
    }

    func testLaterInventoryFailureKeepsEarlierResultsAndNamesTheRest() {
        let recorder = Recorder()
        let drives = [Self.drive(1), Self.drive(2)]
        // Calls 1–3 succeed (initial list and drive 1's two re-checks); later ones throw.
        let backend = SafeEjectEngine.Backend(drives: {
            guard recorder.next() <= 3 else { throw CocoaError(.fileReadUnknown) }
            return drives
        }, users: { _ in [] }, rendering: { false }, eject: { recorder.eject($0) })
        let outcomes = SafeEjectEngine.outcomes(backend)
        XCTAssertEqual(recorder.ejected, ["disk1"])
        XCTAssertEqual(outcomes.map(\.kind), [.ejected, .kept])
        XCTAssertEqual(outcomes.first?.message, "Ejected Drive 1.")
        XCTAssertEqual(outcomes.last?.message.hasPrefix("Drive 2: couldn't re-check drives"), true)
        let notice = SleepEjector.wakeNotice(for: outcomes, externalDrivesMounted: { true })
        XCTAssertEqual(notice?.body.contains("Drive 2"), true)
    }

    // MARK: 33 · foreground presentation and delivery problems (predicate-only)

    func testNotifierShowsNoticesInTheForegroundButNeverInstallsInTheTestHost() {
        XCTAssertTrue(Notifier.foregroundOptions.contains(.banner))
        XCTAssertTrue(Notifier.foregroundOptions.contains(.list))
        XCTAssertFalse(Notifier.shouldInstall(environment: ["XCTestConfigurationFilePath": "/tmp/x"]))
        XCTAssertTrue(Notifier.shouldInstall(environment: [:]))
        XCTAssertFalse(Notifier.shouldInstall(), "this XCTest host must not install the delegate")
    }

    func testNotifierDescribesAuthorizationAndDeliveryProblems() {
        let error = NSError(domain: UNErrorDomain, code: UNError.notificationsNotAllowed.rawValue,
                            userInfo: [NSLocalizedDescriptionKey: "Not allowed"])
        XCTAssertNil(Notifier.authorizationProblem(granted: true, error: nil))
        XCTAssertNotNil(Notifier.authorizationProblem(granted: false, error: nil))
        XCTAssertEqual(Notifier.authorizationProblem(granted: false, error: error)?.contains("Not allowed"), true)
        XCTAssertNil(Notifier.deliveryProblem(title: "Safe eject", error: nil))
        XCTAssertEqual(Notifier.deliveryProblem(title: "Safe eject", error: error), "Couldn't show the notice “Safe eject”: Not allowed")
    }

    // MARK: 39 · explicit Amazon domains, documented keys, trailing dots

    func testAmazonRulesApplyOnlyToAmazonStorefronts() {
        XCTAssertEqual(LinkCleaner.siteKey(for: "www.amazon.com"), "amazon.com")
        XCTAssertEqual(LinkCleaner.siteKey(for: "smile.amazon.co.uk"), "amazon.com")
        XCTAssertEqual(LinkCleaner.siteKey(for: "www.amazon.de."), "amazon.com")
        XCTAssertNotEqual(LinkCleaner.siteKey(for: "amazon.example.org"), "amazon.com")
        XCTAssertNotEqual(LinkCleaner.siteKey(for: "shop.amazon.evil.com"), "amazon.com")
        XCTAssertNil(LinkCleaner.replacement(for: "https://amazon.example.org/p?ref_=abc&pf_rd_r=1"),
                     "a non-Amazon host keeps Amazon-only keys")
    }

    func testAmazonRemovesOnlyDocumentedReferralKeys() {
        XCTAssertEqual(LinkCleaner.clean("https://www.amazon.com/s?k=drive&refinements=p_85&ref_=nav&ref=sr_1&pf_rd_r=X"),
                       "https://www.amazon.com/s?k=drive&refinements=p_85")
        XCTAssertNil(LinkCleaner.replacement(for: "https://www.amazon.com/s?k=drive&referrer=me&refresh=1"))
    }

    func testTrailingDotHostIsStillExcluded() {
        let cleaner = LinkCleaner(defaults: defaults, pasteboard: pasteboard)
        cleaner.setExcludedHosts("example.com")
        XCTAssertTrue(cleaner.isExcluded("example.com."))
        XCTAssertTrue(cleaner.isExcluded("www.Example.com."))
        let link = "https://www.example.com./a?utm_source=mail"
        pasteboard.clearContents()
        pasteboard.setString(link, forType: .string)
        XCTAssertFalse(cleaner.cleanNow())
        XCTAssertEqual(pasteboard.string(forType: .string), link)
    }

    // MARK: 40 · an unreadable advertised format leaves the copy alone

    private final class EmptyProvider: NSObject, NSPasteboardItemDataProvider {
        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {}
    }

    func testUnreadableFormatIsNeverCleared() {
        let link = "https://example.com/a?id=1&utm_source=mail"
        let provider = EmptyProvider()
        let item = NSPasteboardItem()
        item.setString(link, forType: .string)
        XCTAssertTrue(item.setDataProvider(provider, forTypes: [.init("com.example.lazy")]))
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([item]))
        let before = pasteboard.changeCount
        var writes = 0
        let cleaner = LinkCleaner(defaults: defaults, pasteboard: pasteboard, writeItems: { board, items in
            writes += 1
            return board.writeObjects(items)
        })
        XCTAssertFalse(cleaner.cleanNow())
        XCTAssertEqual(pasteboard.changeCount, before, "the clipboard was not cleared")
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(pasteboard.string(forType: .string), link)
        XCTAssertTrue(cleaner.status.contains("can't read"))
        XCTAssertFalse(cleaner.canRestore)
        withExtendedLifetime(provider) {}
    }

    func testCompleteSnapshotKeepsEveryReadableFormat() {
        let item = NSPasteboardItem()
        item.setString("https://example.com", forType: .string)
        item.setString("https://example.com", forType: .URL)
        let snapshot = LinkCleaner.completeSnapshot(of: [item])
        XCTAssertEqual(snapshot?.first?.keys.count, 2)
    }
}
