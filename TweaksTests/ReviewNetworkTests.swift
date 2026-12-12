import XCTest
import os
@testable import Tweaks

/// Records commands and answers Wi-Fi power reads with a fixed state. Never touches a
/// real interface.
private final class PowerRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var commands: [[String]] = []
    private let power: String
    init(power: String) { self.power = power }
    var calls: [[String]] { lock.lock(); defer { lock.unlock() }; return commands }
    func run(_ path: String, _ arguments: [String], _ timeout: TimeInterval) -> EthernetHandoffCommandResult {
        lock.lock(); commands.append([path] + arguments); lock.unlock()
        guard path == "/usr/sbin/networksetup", arguments.first == "-getairportpower" else {
            return .init(status: 1, text: "Unexpected command")
        }
        return .init(status: 0, text: "Wi-Fi Power (en0): \(power)")
    }
}

/// Regression tests for the independent 0.1.14 review (Network group).
final class ReviewNetworkTests: XCTestCase {
    private let url = URL(string: "smb://nas.example.edu/users")!

    // MARK: Finding 46 (predicate-only: no connection is opened)

    func testReachabilityUsesAnExplicitPortAndOtherwiseTheProtocolPort() {
        func port(_ text: String) -> UInt16 { NetworkShares.reachabilityPort(for: URL(string: text)!) }
        XCTAssertEqual(port("smb://nas.example.edu:8445/users"), 8445)
        XCTAssertEqual(port("https://dav.example.edu:8443/share"), 8443)
        XCTAssertEqual(port("smb://nas.example.edu/users"), 445)
        XCTAssertEqual(port("cifs://nas.example.edu/users"), 445)
        XCTAssertEqual(port("afp://nas.example.edu/users"), 548)
        XCTAssertEqual(port("nfs://nas.example.edu/export/users"), 2049)
        XCTAssertEqual(port("https://dav.example.edu/share"), 443)
        XCTAssertEqual(port("smb://nas.example.edu:0/users"), 445, "port 0 is not a usable port")
    }

    // MARK: Finding 27 (behavioural, injected mounter and connectors)

    func testCooldownRefusalIsDistinctAndMakesNoRequest() async {
        let state = OSAllocatedUnfairLock(initialState: (now: 1000.0, attempts: 0, starts: 0))
        let mounter = ShareMounter(safety: ShareMountSafety(), mounted: { [] }, attempt: { _, _, terminal in
            defer { terminal() }
            state.withLock { $0.attempts += 1 }; return .failed(EAUTH)
        }, recover: { _ in XCTFail("an authentication failure must not reset the helper"); return false },
           directory: { _ in nil }, reachable: { _ in true }, clock: { state.withLock { $0.now } },
           resetDate: { 0 }, saveResetDate: { _ in }, log: { _ in })
        let starting: @MainActor @Sendable () -> Void = { state.withLock { $0.starts += 1 } }

        let first = await mounter.connect(url, starting: starting)
        XCTAssertEqual(first, .failed)
        XCTAssertEqual(state.withLock { $0.attempts }, 1)
        XCTAssertEqual(state.withLock { $0.starts }, 1)

        state.withLock { $0.now = 1010 }
        let cooling = await mounter.connect(url, starting: starting)
        XCTAssertEqual(cooling, .coolingDown(until: Date(timeIntervalSinceReferenceDate: 1300)))
        XCTAssertEqual(state.withLock { $0.attempts }, 1, "no request during the cooldown")
        XCTAssertEqual(state.withLock { $0.starts }, 1, "no Connecting during the cooldown")
        let legacy = await mounter.mount(url)
        XCTAssertFalse(legacy)

        state.withLock { $0.now = 1300 }
        let retried = await mounter.connect(url, starting: starting)
        XCTAssertEqual(retried, .failed)
        XCTAssertEqual(state.withLock { $0.attempts }, 2, "the five-minute cooldown still ends")
        XCTAssertEqual(state.withLock { $0.starts }, 2)
    }

    @MainActor
    func testAutoConnectShowsWaitingWithoutConnectingDuringCooldown() async throws {
        var states: [FeatureRuntime] = [], calls = 0
        let until = Date(timeIntervalSinceReferenceDate: 1300)
        let connector = ShareAutoConnect(mounted: { [] }, reachable: { _ in true },
                                         connect: { _, _ in calls += 1; return .coolingDown(until: until) },
                                         wait: { _ in }, watchConnectivity: false)
        connector.shares = [url]; connector.onStatus = { states.append($0) }
        connector.start()
        for _ in 0..<200 where calls < 5 { try await Task.sleep(for: .milliseconds(2)) }
        connector.stop()
        XCTAssertEqual(calls, 5)
        XCTAssertFalse(states.isEmpty)
        XCTAssertFalse(states.contains { $0.phase == .working || $0.message.contains("Connecting") })
        XCTAssertFalse(states.contains { $0.phase == .blocked })
        XCTAssertEqual(states.last?.phase, .waiting)
        XCTAssertEqual(states.last, ShareAutoConnect.status(after: .coolingDown(until: until)))
    }

    @MainActor
    func testAutoConnectStillShowsConnectingForARealRequest() async throws {
        var states: [FeatureRuntime] = [], calls = 0
        let connector = ShareAutoConnect(mounted: { [] }, reachable: { _ in true },
                                         connect: { _, starting in calls += 1; starting(); return .failed },
                                         wait: { _ in }, watchConnectivity: false)
        connector.shares = [url]; connector.onStatus = { states.append($0) }
        connector.start()
        for _ in 0..<200 where calls < 5 { try await Task.sleep(for: .milliseconds(2)) }
        connector.stop()
        XCTAssertTrue(states.contains { $0.phase == .working && $0.message == "Connecting a missing work share." })
        XCTAssertEqual(states.last?.phase, .blocked)
    }

    @MainActor
    func testSleepRestoreShowsNoRestoringDuringCooldown() async throws {
        let domain = "ReviewNetwork-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set([url.absoluteString], forKey: ShareRemountQueue.key)
        var states: [FeatureRuntime] = [], calls = 0
        let queue = ShareRemountQueue(defaults: defaults, mounted: { [] }, reachable: { _ in true },
                                      connect: { _, _ in calls += 1; return .coolingDown(until: .distantFuture) },
                                      wait: { _ in try await Task.sleep(for: .milliseconds(2)) }, watchConnectivity: false)
        queue.onStatus = { states.append($0) }
        queue.resume()
        for _ in 0..<500 where calls < 2 { try await Task.sleep(for: .milliseconds(2)) }
        queue.suspend()
        XCTAssertGreaterThanOrEqual(calls, 2)
        XCTAssertFalse(states.contains { $0.phase == .working })
        XCTAssertEqual(states.last?.phase, .waiting)
        XCTAssertEqual(queue.pending, [url])
    }

    // MARK: Finding 28, network-share half (helper-level; live sleep not exercised)

    private func shares(_ count: Int) -> [NetworkShares.Share] {
        (0..<count).map {
            NetworkShares.Share(mountPoint: URL(filePath: "/Volumes/fixture-\($0)"),
                                serverURL: URL(string: "smb://fixture.invalid/share\($0)")!)
        }
    }

    func testSleepPlanLeavesSharesWithoutAnAnswerByTheDeadlineConnected() {
        let all = shares(3)
        let release = DispatchSemaphore(value: 0)
        let checked = OSAllocatedUnfairLock(initialState: [String]())
        let started = DispatchTime.now()
        let plan = ShareSleepManager.sleepPlan(all, budget: 0.3, rendering: { false }, inUse: { path in
            checked.withLock { $0.append(path) }
            if path.hasSuffix("-1") { _ = release.wait(timeout: .now() + 5) } // a stalled scan
            return false
        }, queue: DispatchQueue(label: "ReviewNetwork.sleep-plan"))
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
        release.signal()
        XCTAssertLessThan(elapsed, 2, "the main thread waits only for the overall deadline")
        XCTAssertEqual(plan.unmount, [all[0]])
        XCTAssertEqual(plan.skipped, [all[1], all[2]], "unanswered shares are left connected")
        XCTAssertFalse(checked.withLock { $0 }.contains(all[2].mountPoint.path), "no check starts after the deadline")
    }

    func testSleepPlanSkipsEverythingWhileRenderingOrWhenTheRenderCheckStalls() {
        let all = shares(2)
        let rendering = ShareSleepManager.sleepPlan(all, budget: 1, rendering: { true },
                                                    inUse: { _ in XCTFail("no volume check while rendering"); return false },
                                                    queue: DispatchQueue(label: "ReviewNetwork.render"))
        XCTAssertEqual(rendering.unmount, [])
        XCTAssertEqual(rendering.skipped, all)

        let release = DispatchSemaphore(value: 0)
        let stalled = ShareSleepManager.sleepPlan(all, budget: 0.2, rendering: { _ = release.wait(timeout: .now() + 5); return false },
                                                  inUse: { _ in false }, queue: DispatchQueue(label: "ReviewNetwork.stall"))
        release.signal()
        XCTAssertEqual(stalled.unmount, [])
        XCTAssertEqual(stalled.skipped, all)
    }

    func testSleepPlanUnmountsIdleSharesAndKeepsBusyOnes() {
        let all = shares(3)
        let plan = ShareSleepManager.sleepPlan(all, budget: 5, rendering: { false },
                                               inUse: { $0.hasSuffix("-1") }, queue: DispatchQueue(label: "ReviewNetwork.idle"))
        XCTAssertEqual(plan.unmount, [all[0], all[2]])
        XCTAssertEqual(plan.skipped, [all[1]])
    }

    // MARK: Finding 9 (behavioural for the claim step, injected command runner)

    private func worker(_ runner: PowerRecorder) throws -> (EthernetHandoffWorker, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ReviewNetwork-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (EthernetHandoffWorker(directory: directory, commandRunner: runner.run, wifiProvider: { "en0" }), directory)
    }

    func testHandoffIsNotClaimedWhenWifiWasTurnedOffDuringTheProbes() throws {
        let runner = PowerRecorder(power: "Off")
        let (worker, directory) = try worker(runner)
        defer { try? FileManager.default.removeItem(at: directory) }
        let claimed = worker.queue.sync { worker.claimHandoff(wifi: "en0", attemptKey: "key", stillDue: { true }) }
        XCTAssertFalse(claimed)
        XCTAssertFalse(runner.calls.contains { $0.contains("-setairportpower") }, "Wi-Fi power is never changed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("state.json").path),
                       "no restore is recorded, so Wi-Fi is never turned back on")
    }

    func testHandoffIsNotClaimedWhenRoutesOrTheDockChangedDuringTheProbes() throws {
        let runner = PowerRecorder(power: "On")
        let (worker, directory) = try worker(runner)
        defer { try? FileManager.default.removeItem(at: directory) }
        let claimed = worker.queue.sync { worker.claimHandoff(wifi: "en0", attemptKey: "key", stillDue: { false }) }
        XCTAssertFalse(claimed)
        XCTAssertTrue(runner.calls.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("state.json").path))
    }

    func testHandoffClaimRecordsRecoveryBeforeAnyPowerChange() throws {
        let runner = PowerRecorder(power: "On")
        let (worker, directory) = try worker(runner)
        defer { try? FileManager.default.removeItem(at: directory) }
        let claimed = worker.queue.sync { worker.claimHandoff(wifi: "en0", attemptKey: "key", stillDue: { true }) }
        XCTAssertTrue(claimed)
        XCTAssertEqual(runner.calls, [["/usr/sbin/networksetup", "-getairportpower", "en0"]], "Wi-Fi power is read last, never written here")
        let saved = try JSONDecoder().decode(EthernetHandoffSavedState.self,
                                             from: Data(contentsOf: directory.appendingPathComponent("state.json")))
        XCTAssertTrue(saved.wifiRestoreNeeded)
        XCTAssertEqual(saved.lastAttemptKey, "key")
    }

    // MARK: Finding 25 (predicate-only)

    func testAttemptIdentityIsForgottenOnlyAfterEthernetStaysAway() {
        XCTAssertFalse(EthernetHandoffPolicy.forgetsAttempt(missingSince: nil, now: 1000), "Ethernet present")
        XCTAssertFalse(EthernetHandoffPolicy.forgetsAttempt(missingSince: 1000, now: 1000), "first sighting of a missing link")
        XCTAssertFalse(EthernetHandoffPolicy.forgetsAttempt(missingSince: 1000, now: 1000 + EthernetHandoffPolicy.attemptResetDelay - 1),
                       "a link bounce or DHCP renewal keeps the attempt")
        XCTAssertTrue(EthernetHandoffPolicy.forgetsAttempt(missingSince: 1000, now: 1000 + EthernetHandoffPolicy.attemptResetDelay))
        // The cooldown is independent of the forgotten identity.
        let tunnel = EthernetVPNRoute("interface: utun4\n")
        let pinned = EthernetVPNRoute("destination: 192.0.2.10\ninterface: en0\nflags: <UP,HOST,DONE,STATIC>\n")
        XCTAssertFalse(EthernetHandoffPolicy.shouldHandoff(ethernetReady: true, wifiOn: true, attempted: false, secondsSinceAttempt: 120,
                                                           defaultRoute: tunnel, gatewayRoute: pinned, wifiInterface: "en0",
                                                           globalProtectConnected: true))
        XCTAssertTrue(EthernetHandoffPolicy.shouldHandoff(ethernetReady: true, wifiOn: true, attempted: false, secondsSinceAttempt: 300,
                                                          defaultRoute: tunnel, gatewayRoute: pinned, wifiInterface: "en0",
                                                          globalProtectConnected: true))
    }

    // MARK: Finding 26 (behavioural, private defaults domain)

    @MainActor
    func testVPNReminderIsOptInAndAnExplicitChoiceIsKept() throws {
        let domain = "ReviewNetwork-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        XCTAssertFalse(Tweak.vpnReconnectReminder.defaultEnabled)
        let fresh = TweakSettings(defaults: defaults, mountedShares: { [] })
        XCTAssertFalse(fresh.isOn(.vpnReconnectReminder))
        XCTAssertNil(defaults.object(forKey: Tweak.vpnReconnectReminder.rawValue), "no preference is written as a migration")
        defaults.set(true, forKey: Tweak.vpnReconnectReminder.rawValue)
        XCTAssertTrue(TweakSettings(defaults: defaults, mountedShares: { [] }).isOn(.vpnReconnectReminder))
    }
}
