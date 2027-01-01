import Darwin
import os
import XCTest
@testable import Tweaks

final class EthernetHardeningTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "ethernet-hardening-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testMissingStateNeedsNoRestore() {
        let loaded = EthernetHandoffSavedState.load(from: directory.appending(path: "state.json"))
        XCTAssertFalse(loaded.state.wifiRestoreNeeded)
        XCTAssertFalse(loaded.damaged)
    }

    func testCorruptStateIsTreatedAsPendingRestore() throws {
        let url = directory.appending(path: "state.json")
        try Data("{\"wifiRestoreNee".utf8).write(to: url)
        let loaded = EthernetHandoffSavedState.load(from: url)
        XCTAssertTrue(loaded.state.wifiRestoreNeeded, "a truncated file must not leave Wi-Fi off")
        XCTAssertTrue(loaded.damaged)
    }

    func testOlderStateWithoutAttemptKeyStillDecodes() throws {
        let url = directory.appending(path: "state.json")
        try Data("{\"wifiRestoreNeeded\":true,\"lastAttempt\":12}".utf8).write(to: url)
        let loaded = EthernetHandoffSavedState.load(from: url)
        XCTAssertFalse(loaded.damaged)
        XCTAssertTrue(loaded.state.wifiRestoreNeeded)
        XCTAssertEqual(loaded.state.lastAttempt, 12)
        XCTAssertNil(loaded.state.lastAttemptKey)
    }

    func testUSBTetheringIsNotWiredEthernet() {
        XCTAssertFalse(EthernetHandoffPolicy.isWired(type: "Ethernet", name: "en9", displayName: "iPhone USB"))
        XCTAssertFalse(EthernetHandoffPolicy.isWired(type: "Ethernet", name: "en9", displayName: "iPad USB"))
        XCTAssertFalse(EthernetHandoffPolicy.isWired(type: "Ethernet", name: "en9", displayName: "Android RNDIS"))
        XCTAssertTrue(EthernetHandoffPolicy.isWired(type: "Ethernet", name: "en11", displayName: "USB 10/100/1000 LAN"))
        XCTAssertTrue(EthernetHandoffPolicy.isWired(type: "Ethernet", name: "en8", displayName: "Thunderbolt Ethernet Slot 1"))
        XCTAssertTrue(EthernetHandoffPolicy.isWired(type: "Ethernet", name: "en12", displayName: "CalDigit TS5 Plus"))
    }
}

final class ShareHelperIdentityTests: XCTestCase {
    private func ownStart() -> (UInt64, UInt64) {
        var info = proc_bsdinfo()
        _ = proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        return (info.pbi_start_tvsec, info.pbi_start_tvusec)
    }

    func testSameProcessHasNotExited() {
        let (seconds, micros) = ownStart()
        XCTAssertFalse(ShareHelperRecovery.hasExited(.init(pid: getpid(), startedSeconds: seconds, startedMicroseconds: micros)))
    }

    func testReusedPIDCountsAsExited() {
        let (seconds, micros) = ownStart()
        let earlier = ShareHelperIdentity(pid: getpid(), startedSeconds: seconds &- 1, startedMicroseconds: micros)
        XCTAssertTrue(ShareHelperRecovery.hasExited(earlier), "a different start time is a different process")
    }

    func testGoneProcessCountsAsExited() {
        XCTAssertTrue(ShareHelperRecovery.hasExited(.init(pid: 99_999_999, startedSeconds: 1, startedMicroseconds: 0)))
    }
}

@MainActor
final class ShareRetryCoalescingTests: XCTestCase {
    private var defaults: UserDefaults!
    private var domain = ""

    override func setUp() async throws {
        domain = "ShareRetryCoalescingTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: domain)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: domain)
        defaults = nil
    }

    /// Network changes during a mount ask for another pass; they must not cancel the
    /// mount in flight or start overlapping attempts.
    func testNetworkChangesDuringMountDoNotCancelOrStack() async throws {
        let url = URL(string: "smb://example.invalid/a")!
        let entered = expectation(description: "mount entered")
        var mounts = 0
        var finish: CheckedContinuation<Bool, Never>?
        let queue = ShareRemountQueue(defaults: defaults, mounted: { [] }, reachable: { _ in true }, mount: { _ in
            mounts += 1
            return await withCheckedContinuation { continuation in finish = continuation; entered.fulfill() }
        }, wait: { _ in await Task.yield(); try Task.checkCancellation() }, watchConnectivity: false)
        defer { queue.suspend() }
        queue.enqueue([url]); queue.resume()
        await fulfillment(of: [entered], timeout: 3)
        for _ in 0..<5 { queue.retryNow() }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(mounts, 1, "no overlapping attempts while one is in flight")
        finish?.resume(returning: true)
        for _ in 0..<50 { await Task.yield(); if queue.pending.isEmpty { break } }
        XCTAssertTrue(queue.pending.isEmpty, "the in-flight mount was allowed to finish and count")
    }
}

final class OpenFilesBoundTests: XCTestCase {
    func testSlowLookupFallsBackSafely() {
        let start = Date()
        let answer = OpenFiles.bounded(fallback: true, timeout: 0.2) { Thread.sleep(forTimeInterval: 0.6); return false }
        XCTAssertTrue(answer, "a lookup that doesn't answer in time counts as open")
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        Thread.sleep(forTimeInterval: 0.6) // let the stuck lookup finish so it doesn't count against others
    }

    func testPromptLookupReturnsItsAnswer() {
        XCTAssertFalse(OpenFiles.bounded(fallback: true, timeout: 2) { false })
    }

    func testBoundedProcessRunnerTimesOutAndTerminatesChild() {
        let start = Date()
        let result = FileWork.runProcess("/bin/sleep", ["10"], timeout: 0.25)
        XCTAssertNil(result)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.5)
    }

    func testBoundedProcessRunnerCapturesOutput() {
        let result = FileWork.runProcess("/bin/echo", ["tweaks-ok"], timeout: 2)
        XCTAssertEqual(result?.status, 0)
        XCTAssertEqual(String(data: result?.output ?? Data(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), "tweaks-ok")
    }
}

final class EthernetStoreContextTests: XCTestCase {
    func testEthernetStoreContextRetainAndReleaseOnBackgroundThread() async throws {
        let called = OSAllocatedUnfairLock(initialState: 0)
        var box: EthernetStoreContext? = EthernetStoreContext { called.withLock { $0 += 1 } }
        weak var weakBox = box
        let retained = try await Task.detached { [owned = box!] in
            let context = owned.makeContext()
            let retain = try XCTUnwrap(context.retain)
            return UInt(bitPattern: retain(try XCTUnwrap(context.info)))
        }.value
        box = nil
        XCTAssertNotNil(weakBox)
        try await Task.detached {
            let raw = UnsafeRawPointer(bitPattern: retained)!
            let context = Unmanaged<EthernetStoreContext>.fromOpaque(raw).takeUnretainedValue().makeContext()
            try XCTUnwrap(context.release)(raw)
        }.value
        XCTAssertNil(weakBox)
        XCTAssertEqual(called.withLock { $0 }, 0)
    }
}

final class ShareChannelTests: XCTestCase {
    /// Trimmed from `smbutil multichannel` on 2026-10-21 (CalDigit TS5 Plus, VPN up).
    private let sample = """
    M     249  utun0  (tunnel  )   29             8 (RSS_0)  [session inactive     ]   10.131.62.40              445    990.0 Mb
    ALT   250  en8    (Ethernet)   28             9 (RSS_0)  [session active       ]   10.131.62.33              445    10.0 Gb
    ALT   252  en0    (wifi    )   16             9 (RSS_2)  [attempting to connect]   10.131.62.33              445    240.3 Mb
    Client NIC:
    \tname: en8, idx: 28, type: wired, speed 10.0 Gb, state connected
    Client NIC:
    \tname: utun0, idx: 29, type: tunnel, speed 990.0 Mb, state connected
    """

    func testActiveChannelIsWiredEthernet() {
        XCTAssertEqual(ShareChannels.active(sample), [.init(interface: "en8", kind: "Ethernet", speed: "10.0 Gb")])
        XCTAssertTrue(ShareChannels.wiredAvailable(sample))
    }

    func testTunnelOnlySessionIsNotEthernet() {
        let tunnelOnly = sample.replacingOccurrences(of: "[session inactive     ]", with: "[session active       ]")
            .replacingOccurrences(of: "(Ethernet)   28             9 (RSS_0)  [session active       ]",
                                  with: "(Ethernet)   28             9 (RSS_0)  [session inactive     ]")
        let channels = ShareChannels.active(tunnelOnly)
        XCTAssertEqual(channels.map(\.interface), ["utun0"])
        XCTAssertFalse(channels.contains { $0.kind == "Ethernet" })
    }
}

final class VPNReminderStateTests: XCTestCase {
    func testRemindsOnceAfterLeavingTheDockWithVPNOff() {
        var state = VPNReminderState()
        XCTAssertFalse(state.update(wired: true, vpnUp: false))
        XCTAssertTrue(state.update(wired: false, vpnUp: false), "undocked with the VPN off")
        XCTAssertFalse(state.update(wired: false, vpnUp: false), "only once")
    }

    func testNoReminderWhenVPNWasOnOrComesBack() {
        var state = VPNReminderState()
        XCTAssertFalse(state.update(wired: true, vpnUp: true))
        XCTAssertFalse(state.update(wired: false, vpnUp: true))
        XCTAssertFalse(state.update(wired: true, vpnUp: false))
        XCTAssertFalse(state.update(wired: true, vpnUp: true), "reconnected at the desk")
        XCTAssertFalse(state.update(wired: false, vpnUp: false), "left with it on, then it dropped: not ours to nag")
    }

    func testNeverDockedNeverReminds() {
        var state = VPNReminderState()
        XCTAssertFalse(state.update(wired: false, vpnUp: false))
    }
}

/// Every system call is replaced: no network subscription, notification or GlobalProtect lookup.
@MainActor
final class VPNReminderStartTests: XCTestCase {
    @MainActor
    private final class FakeSystem {
        var failure: VPNReminderFailure?
        var network: (wired: Bool, vpnUp: Bool)? = (false, false)
        var owners: [ShareConnectivityContext] = []
        var liveStores = 0
        var permissionRequests = 0, reminders = 0
        var scheduled: [(delay: TimeInterval, work: DispatchWorkItem)] = []

        var system: VPNReminderSystem {
            VPNReminderSystem(
                installed: { self.failure != .notInstalled },
                createStore: { owner in
                    self.owners.append(owner)
                    guard self.failure != .session else { return nil }
                    var watching = false
                    return VPNReminderSystem.Store(watchKeys: { self.failure != .notificationKeys }, setQueue: { queue in
                        if queue != nil, self.failure == .queue { return false }
                        if watching != (queue != nil) {
                            watching = queue != nil
                            self.liveStores += watching ? 1 : -1
                        }
                        return true
                    }, snapshot: { self.network })
                },
                requestPermission: { self.permissionRequests += 1 },
                remind: { self.reminders += 1 },
                schedule: { self.scheduled.append(($0, $1)) })
        }
        /// Runs the newest scheduled item; a cancelled item does nothing, as on a real queue.
        func runLast() { scheduled.last?.work.perform() }
    }

    func testAFailedStartIsNeverShownAsReady() throws {
        for failure in VPNReminderFailure.allCases {
            let domain = "VPNReminderStart-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
            defer { defaults.removePersistentDomain(forName: domain) }
            defaults.set(true, forKey: Tweak.vpnReconnectReminder.rawValue)
            let settings = TweakSettings(defaults: defaults, mountedShares: { [] })
            let fake = FakeSystem()
            fake.failure = failure
            let controller = TweakController(defaults: defaults, vpnReminder: VPNReminder(system: fake.system))
            controller.settings = settings

            controller.apply(.vpnReconnectReminder)
            XCTAssertEqual(controller.featureStatus(for: .vpnReconnectReminder), failure.status, "\(failure)")
            XCTAssertEqual(controller.featureStatus(for: .vpnReconnectReminder).phase, .blocked, "\(failure)")
            XCTAssertEqual(fake.permissionRequests, 0, "\(failure)")
            XCTAssertEqual(fake.liveStores, 0, "\(failure)")

            fake.failure = nil
            fake.runLast()
            XCTAssertEqual(controller.featureStatus(for: .vpnReconnectReminder), VPNReminder.ready, "\(failure)")
            XCTAssertEqual(fake.liveStores, 1, "\(failure)")
            controller.vpnReminder.stop()
        }
    }

    func testAnUnreadableNetworkDoesNotTriggerAnUndockReminder() throws {
        let fake = FakeSystem()
        fake.network = (wired: true, vpnUp: false)
        let reminder = VPNReminder(system: fake.system)
        var status: FeatureRuntime?
        reminder.onStatus = { status = $0 }
        reminder.start()
        defer { reminder.stop() }
        fake.network = nil
        try XCTUnwrap(fake.owners.first).changed()
        fake.runLast()
        XCTAssertEqual(fake.reminders, 0)
        XCTAssertEqual(status?.phase, .waiting)
        fake.network = (wired: false, vpnUp: false)
        fake.runLast()
        XCTAssertEqual(status?.phase, .ready)
        XCTAssertEqual(fake.reminders, 1)
    }

    func testRepeatedFailureKeepsRetryingAndStopCancelsIt() {
        let fake = FakeSystem()
        fake.failure = .notificationKeys
        let reminder = VPNReminder(system: fake.system)
        reminder.start()
        fake.runLast()
        XCTAssertEqual(fake.scheduled.map(\.delay), [60, 60])
        reminder.stop()
        fake.failure = nil
        fake.runLast()
        XCTAssertEqual(fake.liveStores, 0, "a retry after stop must not start watching")
        XCTAssertEqual(fake.scheduled.count, 2)
    }

    func testStartingAgainReplacesThePendingRetry() {
        let fake = FakeSystem()
        fake.failure = .queue
        let reminder = VPNReminder(system: fake.system)
        reminder.start()
        fake.failure = nil
        reminder.start()
        XCTAssertEqual(fake.liveStores, 1)
        fake.runLast()
        reminder.start()
        XCTAssertEqual(fake.owners.count, 2, "neither the old retry nor another start makes a second watcher")
        XCTAssertEqual(fake.permissionRequests, 1)
        reminder.stop()
        XCTAssertEqual(fake.liveStores, 0)
    }

    func testChangesFromAFailedOrStoppedSessionAreIgnored() throws {
        let fake = FakeSystem()
        fake.failure = .queue
        let reminder = VPNReminder(system: fake.system)
        reminder.start()
        fake.failure = nil
        fake.network = (wired: true, vpnUp: false)
        fake.runLast()
        let scheduled = fake.scheduled.count
        XCTAssertEqual(fake.owners.count, 2)
        let failed = try XCTUnwrap(fake.owners.first)
        let active = try XCTUnwrap(fake.owners.last)
        failed.changed()
        XCTAssertEqual(fake.scheduled.count, scheduled, "the failed session's callback is stale")

        fake.network = (wired: false, vpnUp: false)
        active.changed()
        XCTAssertEqual(fake.scheduled.last?.delay, 8)
        fake.runLast()
        XCTAssertEqual(fake.reminders, 1)

        reminder.stop()
        active.changed()
        XCTAssertEqual(fake.scheduled.count, scheduled + 1)
    }
}
