import CoreAudio
import XCTest
@testable import Tweaks

/// In-memory Core Audio stand-in: no real device's volume, mute or listeners change.
@MainActor
private final class FakeAudio {
    var defaultDevice: AudioDeviceID?
    var devices: [AudioDeviceID: AudioOutputDevice] = [:]
    var volumes: [AudioDeviceID: [UInt32: Float]] = [:]
    var muteSucceeds = true
    var volumeListenerStatus: OSStatus = noErr
    var systemListenerStatus: OSStatus = noErr
    private(set) var muted: [AudioDeviceID] = []
    private(set) var writes: [(AudioDeviceID, Float)] = []
    private(set) var systemListeners = 0
    private(set) var systemListenerAdds = 0

    func add(_ id: AudioDeviceID, uid: String, volume: Float) {
        devices[id] = AudioOutputDevice(device: id, id: uid, name: uid, supportsVolume: true)
        volumes[id] = [0: volume]
    }

    var backend: AudioLimitBackend {
        var backend = AudioLimitBackend()
        backend.defaultDevice = { MainActor.assumeIsolated { self.defaultDevice } }
        backend.describe = { id in MainActor.assumeIsolated { self.devices[id] } }
        backend.outputs = { MainActor.assumeIsolated { Array(self.devices.values) } }
        backend.volumeElements = { id in MainActor.assumeIsolated { self.volumes[id].map { Array($0.keys) } ?? [] } }
        backend.volumes = { id in MainActor.assumeIsolated { self.volumes[id] } }
        backend.capVolume = { limit, id in
            MainActor.assumeIsolated {
                self.writes.append((id, limit))
                self.volumes[id] = self.volumes[id]?.mapValues { min($0, limit) }
                return true
            }
        }
        backend.setMuted = { muted, id in
            MainActor.assumeIsolated {
                if muted { self.muted.append(id) }
                return self.muteSucceeds
            }
        }
        backend.addListener = { object, _, _, _ in
            MainActor.assumeIsolated {
                if object == AudioObjectID(kAudioObjectSystemObject) {
                    guard self.systemListenerStatus == noErr else { return self.systemListenerStatus }
                    self.systemListeners += 1
                    self.systemListenerAdds += 1
                    return noErr
                }
                return self.volumeListenerStatus
            }
        }
        backend.removeListener = { object, _, _, _ in
            MainActor.assumeIsolated {
                if object == AudioObjectID(kAudioObjectSystemObject) { self.systemListeners -= 1 }
                return noErr
            }
        }
        return backend
    }
}

/// In-memory output for MuteIndicator: keeps the registered listener blocks so tests
/// can deliver changes, and records icon visibility instead of adding a status item.
@MainActor
private final class FakeMuteOutput {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    var defaultDevice: AudioDeviceID? = 101
    var mutedDevices: Set<AudioDeviceID> = []
    var unmuteSucceeds = true
    private(set) var iconVisible = false
    private(set) var unmutes: [AudioDeviceID] = []
    private(set) var adds: [AudioObjectID] = []
    private(set) var listening: [AudioObjectID: AudioLimitBackend.Listener] = [:]

    func makeIndicator() -> MuteIndicator {
        var backend = AudioLimitBackend()
        backend.defaultDevice = { MainActor.assumeIsolated { self.defaultDevice } }
        backend.setMuted = { muted, id in
            MainActor.assumeIsolated {
                XCTAssertFalse(muted)
                self.unmutes.append(id)
                if self.unmuteSucceeds { self.mutedDevices.remove(id) }
                return self.unmuteSucceeds
            }
        }
        backend.addListener = { object, address, _, block in
            MainActor.assumeIsolated {
                XCTAssertEqual(address.mSelector, object == Self.system ? kAudioHardwarePropertyDefaultOutputDevice : kAudioDevicePropertyMute)
                XCTAssertNil(self.listening[object], "listeners must not stack")
                self.adds.append(object)
                self.listening[object] = block
                return noErr
            }
        }
        backend.removeListener = { object, _, _, block in
            MainActor.assumeIsolated {
                let registered = self.listening.removeValue(forKey: object)
                XCTAssertTrue(registered.map { $0 as AnyObject === block as AnyObject } == true,
                              "Core Audio must receive the registered block when removing it")
                return noErr
            }
        }
        return MuteIndicator(
            audio: backend,
            isMuted: { MainActor.assumeIsolated { self.defaultDevice.map(self.mutedDevices.contains) ?? false } },
            setIconVisible: { visible in MainActor.assumeIsolated { self.iconVisible = visible } }
        )
    }

    /// Calls a listener, which queues its main-actor work; `settle()` runs that work.
    func fire(_ block: AudioLimitBackend.Listener?) throws {
        var address = AudioObjectPropertyAddress()
        try XCTUnwrap(block)(1, &address)
    }

    func fireOnWorker(_ block: AudioLimitBackend.Listener?) async throws {
        let callback = try XCTUnwrap(block)
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                var address = AudioObjectPropertyAddress()
                callback(1, &address)
                continuation.resume()
            }
        }
    }

    func settle() async {
        for _ in 0..<3 { await Task { @MainActor in }.value }
    }
}

/// Regression tests for the independent 0.1.14 review (Audio group).
@MainActor
final class ReviewAudioTests: XCTestCase {
    private var domain = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        domain = "TweaksReviewAudio-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: domain)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: domain)
        super.tearDown()
    }

    // MARK: Finding 22 — device-limit status

    func testDeviceAndWakeListenersRemoveTheOriginalBlocks() {
        let audio = FakeAudio()
        audio.add(101, uid: "Headphones", volume: 0.2)
        audio.defaultDevice = 101
        var backend = audio.backend
        var registrations: [AudioObjectID: [AudioLimitBackend.Listener]] = [:]
        backend.addListener = { id, _, _, block in
            registrations[id, default: []].append(block)
            return noErr
        }
        backend.removeListener = { id, _, _, block in
            guard let index = registrations[id]?.firstIndex(where: { $0 as AnyObject === block as AnyObject }) else {
                XCTFail("No matching block for this listener")
                return OSStatus(kAudioHardwareUnspecifiedError)
            }
            registrations[id]?.remove(at: index)
            return noErr
        }
        let limits = DeviceVolumeLimits(defaults: defaults, audio: backend)
        limits.start()
        XCTAssertEqual(registrations[101]?.count, 1)
        audio.defaultDevice = nil
        limits.applyWakeLimit(deviceLimitsEnabled: true)
        let system = AudioObjectID(kAudioObjectSystemObject)
        XCTAssertEqual(registrations[system]?.count, 2)
        limits.cancelWakeWait()
        XCTAssertEqual(registrations[system]?.count, 1)
        limits.stop()
        XCTAssertTrue(registrations.values.allSatisfy(\.isEmpty))
    }

    func testRemovingCurrentRuleRecomputesStatusWhileAnotherDeviceKeepsItsRule() {
        let audio = FakeAudio()
        audio.add(101, uid: "Speakers", volume: 0.2)
        audio.add(102, uid: "Headphones", volume: 0.2)
        audio.defaultDevice = 101
        let limits = DeviceVolumeLimits(defaults: defaults, audio: audio.backend)
        limits.setRule(DeviceVolumeRule(name: "Speakers", maximum: 0.5), for: "Speakers")
        limits.setRule(DeviceVolumeRule(name: "Headphones", maximum: 0.5), for: "Headphones")
        limits.start()
        XCTAssertEqual(limits.statusPhase, .ready)

        limits.setRule(nil, for: "Speakers")
        XCTAssertEqual(limits.statusPhase, .waiting)
        XCTAssertEqual(limits.status, "No enabled device limit for Speakers.")
        XCTAssertFalse(limits.rules.isEmpty)
        limits.stop()
    }

    func testFailedVolumeListenerKeepsDeviceLimitBlocked() {
        let audio = FakeAudio()
        audio.add(101, uid: "Speakers", volume: 0.2)
        audio.defaultDevice = 101
        audio.volumeListenerStatus = OSStatus(kAudioHardwareUnspecifiedError)
        let limits = DeviceVolumeLimits(defaults: defaults, audio: audio.backend)
        limits.setRule(DeviceVolumeRule(name: "Speakers", maximum: 0.5), for: "Speakers")
        limits.start()
        XCTAssertEqual(limits.statusPhase, .blocked, "a within-limit check must not read as Ready while unwatched")
        XCTAssertTrue(limits.status.contains("can't report Speakers's volume changes"), limits.status)
        limits.stop()
    }

    func testFailedDefaultOutputListenerIsBlocked() {
        let audio = FakeAudio()
        audio.add(101, uid: "Speakers", volume: 0.2)
        audio.defaultDevice = 101
        audio.systemListenerStatus = OSStatus(kAudioHardwareUnspecifiedError)
        let limits = DeviceVolumeLimits(defaults: defaults, audio: audio.backend)
        limits.setRule(DeviceVolumeRule(name: "Speakers", maximum: 0.5), for: "Speakers")
        limits.start()
        XCTAssertEqual(limits.statusPhase, .blocked)
        limits.stop()
    }

    func testFailedMuteOnSwitchIsSurfaced() {
        let audio = FakeAudio()
        audio.add(101, uid: "Headphones", volume: 0.2)
        audio.add(102, uid: "Speakers", volume: 0.2)
        audio.defaultDevice = 101
        audio.muteSucceeds = false
        let limits = DeviceVolumeLimits(defaults: defaults, audio: audio.backend)
        var actions: [String] = []
        limits.onAction = { actions.append($0) }
        limits.setRule(DeviceVolumeRule(name: "Headphones", maximum: 0.5, muteOnSwitchAway: true), for: "Headphones")
        limits.setRule(DeviceVolumeRule(name: "Speakers", maximum: 0.5), for: "Speakers")
        limits.start()
        XCTAssertTrue(audio.muted.isEmpty, "starting is not a switch")

        audio.defaultDevice = 102
        limits.deviceChanged()
        XCTAssertEqual(audio.muted, [102])
        XCTAssertEqual(limits.statusPhase, .blocked)
        XCTAssertTrue(limits.status.contains("Couldn't mute Speakers"), limits.status)
        XCTAssertEqual(actions, ["Couldn't mute Speakers after switching from Headphones."])

        // A verified mute on the next switch clears the problem.
        audio.muteSucceeds = true
        limits.setRule(DeviceVolumeRule(name: "Speakers", maximum: 0.5, muteOnSwitchAway: true), for: "Speakers")
        audio.defaultDevice = 101
        limits.deviceChanged()
        XCTAssertEqual(limits.statusPhase, .ready)
        limits.stop()
    }

    func testListenerOrMuteProblemNeverReadsAsReady() {
        XCTAssertEqual(DeviceVolumeLimits.status(phase: .ready, message: "Fine.", problem: nil).0, .ready)
        let combined = DeviceVolumeLimits.status(phase: .ready, message: "Fine.", problem: "Unwatched.")
        XCTAssertEqual(combined.0, .blocked)
        XCTAssertEqual(combined.1, "Fine. Unwatched.")
    }

    // MARK: Finding 23 — wake with no readable output

    func testWakeWithoutOutputWaitsAndRetriesOnceWhenOutputAppears() {
        let audio = FakeAudio()
        audio.add(101, uid: "Dock", volume: 0.9)
        audio.defaultDevice = nil
        let limits = DeviceVolumeLimits(defaults: defaults, audio: audio.backend)
        limits.report(.applied(0.3), name: "Old")   // a previous wake's result
        limits.applyWakeLimit(deviceLimitsEnabled: false)
        XCTAssertEqual(limits.wakeStatus?.phase, .waiting)
        XCTAssertTrue(limits.isWaitingForWakeOutput)
        XCTAssertEqual(audio.systemListeners, 1)

        // A second wake replaces the pending retry; nothing stacks.
        let stale = limits.wakeGeneration
        limits.applyWakeLimit(deviceLimitsEnabled: false)
        XCTAssertEqual(audio.systemListeners, 1)

        audio.defaultDevice = 101
        limits.wakeOutputChanged(generation: stale, deviceLimitsEnabled: false)
        XCTAssertTrue(audio.writes.isEmpty, "a stale wake's retry must not write")

        limits.wakeOutputChanged(generation: limits.wakeGeneration, deviceLimitsEnabled: false)
        XCTAssertEqual(audio.writes.count, 1)
        XCTAssertEqual(audio.writes.first?.1, WakeVolume.cap)
        XCTAssertEqual(limits.wakeStatus?.phase, .ready)
        XCTAssertFalse(limits.isWaitingForWakeOutput)
        XCTAssertEqual(audio.systemListeners, 0)

        // The retry is one-shot.
        limits.wakeOutputChanged(generation: limits.wakeGeneration, deviceLimitsEnabled: false)
        XCTAssertEqual(audio.writes.count, 1)
    }

    func testWakeOutputWaitEndsAfterWindowAndOnDisable() {
        let audio = FakeAudio()
        audio.defaultDevice = nil
        let limits = DeviceVolumeLimits(defaults: defaults, audio: audio.backend)
        limits.applyWakeLimit(deviceLimitsEnabled: false)
        limits.wakeOutputTimedOut(generation: limits.wakeGeneration)
        XCTAssertFalse(limits.isWaitingForWakeOutput)
        XCTAssertEqual(audio.systemListeners, 0)
        XCTAssertEqual(limits.wakeStatus?.phase, .waiting)
        XCTAssertTrue(limits.wakeStatus?.message.contains("next wake") == true)

        limits.applyWakeLimit(deviceLimitsEnabled: false)
        limits.cancelWakeWait()
        XCTAssertEqual(audio.systemListeners, 0)
        audio.add(101, uid: "Dock", volume: 0.9)
        audio.defaultDevice = 101
        limits.wakeOutputChanged(generation: limits.wakeGeneration, deviceLimitsEnabled: false)
        XCTAssertTrue(audio.writes.isEmpty)
    }

    func testWakeWithOutputAlreadyPresentDoesNotWait() {
        let audio = FakeAudio()
        audio.add(101, uid: "Speakers", volume: 0.9)
        audio.defaultDevice = 101
        let limits = DeviceVolumeLimits(defaults: defaults, audio: audio.backend)
        limits.applyWakeLimit(deviceLimitsEnabled: false)
        XCTAssertFalse(limits.isWaitingForWakeOutput)
        XCTAssertEqual(audio.systemListenerAdds, 0)
        XCTAssertEqual(audio.writes.count, 1)
    }

    // MARK: Mute icon

    func testMuteIconFollowsMuteChangesAndStops() async throws {
        let output = FakeMuteOutput()
        let indicator = output.makeIndicator()
        indicator.start()
        indicator.start()   // idempotent
        XCTAssertEqual(output.adds, [FakeMuteOutput.system, 101])
        XCTAssertFalse(output.iconVisible)

        output.mutedDevices = [101]
        try await output.fireOnWorker(output.listening[101])
        await output.settle()
        XCTAssertTrue(output.iconVisible)

        output.mutedDevices = []
        try output.fire(output.listening[101])
        await output.settle()
        XCTAssertFalse(output.iconVisible)

        output.mutedDevices = [101]
        try output.fire(output.listening[101])
        await output.settle()
        indicator.stop()
        XCTAssertFalse(output.iconVisible)
        XCTAssertTrue(output.listening.isEmpty)
    }

    func testMuteIconShowsAtStartAndUnmuteHidesItOnlyOnSuccess() {
        let output = FakeMuteOutput()
        output.mutedDevices = [101]
        let indicator = output.makeIndicator()
        indicator.start()
        XCTAssertTrue(output.iconVisible)

        output.unmuteSucceeds = false
        indicator.unmute()
        XCTAssertTrue(output.iconVisible, "still muted, so the icon stays")

        output.unmuteSucceeds = true
        indicator.unmute()
        XCTAssertFalse(output.iconVisible)
        XCTAssertEqual(output.unmutes, [101, 101])
        indicator.stop()
    }

    func testMuteIconMovesToCurrentDevice() async throws {
        let output = FakeMuteOutput()
        output.mutedDevices = [102]
        let indicator = output.makeIndicator()
        indicator.start()
        XCTAssertFalse(output.iconVisible)

        output.defaultDevice = 102
        try await output.fireOnWorker(output.listening[FakeMuteOutput.system])
        await output.settle()
        XCTAssertEqual(Set(output.listening.keys), [FakeMuteOutput.system, 102])
        XCTAssertTrue(output.iconVisible)
        indicator.unmute()
        XCTAssertEqual(output.unmutes, [102])

        output.defaultDevice = nil
        try output.fire(output.listening[FakeMuteOutput.system])
        await output.settle()
        XCTAssertEqual(Set(output.listening.keys), [FakeMuteOutput.system])
        XCTAssertFalse(output.iconVisible)
        indicator.stop()
    }

    func testQueuedChangesAfterStopDoNotReattachOrUnmute() async throws {
        let output = FakeMuteOutput()
        output.mutedDevices = [101]
        let indicator = output.makeIndicator()
        indicator.start()
        try output.fire(output.listening[FakeMuteOutput.system])
        try output.fire(output.listening[101])
        indicator.stop()   // before the queued work runs
        await output.settle()
        XCTAssertEqual(output.adds, [FakeMuteOutput.system, 101])
        XCTAssertTrue(output.listening.isEmpty)
        XCTAssertFalse(output.iconVisible)

        indicator.unmute()
        XCTAssertTrue(output.unmutes.isEmpty)
        XCTAssertFalse(output.iconVisible)
    }

    func testQueuedDeviceChangeFromBeforeRestartIsIgnored() async throws {
        let output = FakeMuteOutput()
        let indicator = output.makeIndicator()
        indicator.start()
        try output.fire(output.listening[FakeMuteOutput.system])
        indicator.stop()
        indicator.start()
        let adds = output.adds
        await output.settle()
        XCTAssertEqual(output.adds, adds, "the earlier session's change must not reattach")

        // The new session still follows device changes.
        output.defaultDevice = 102
        try output.fire(output.listening[FakeMuteOutput.system])
        await output.settle()
        XCTAssertEqual(output.adds, adds + [102])
        indicator.stop()
        XCTAssertTrue(output.listening.isEmpty)
    }

    // MARK: Finding 35 — Music launch callbacks after disable

    func testStoppingMusicBlockerInvalidatesQueuedCallbacks() {
        let blocker = MusicLaunchBlocker()
        let key = Date(timeIntervalSince1970: 1_000)
        let generation = blocker.currentGeneration
        blocker.playKeyPressed(at: key, generation: generation)
        XCTAssertTrue(blocker.launchObserved(at: key.addingTimeInterval(1), generation: generation))

        blocker.stop()   // never started: removes nothing real
        XCTAssertFalse(blocker.launchObserved(at: key.addingTimeInterval(1), generation: generation), "queued launch from before disable")
        XCTAssertFalse(blocker.launchObserved(at: key.addingTimeInterval(1), generation: blocker.currentGeneration), "key press forgotten")
        blocker.playKeyPressed(at: key, generation: generation)
        XCTAssertFalse(blocker.launchObserved(at: key.addingTimeInterval(1), generation: blocker.currentGeneration), "queued key from before disable")
    }

    // MARK: Finding 38 — Caps Lock writes

    func testCapsLockApplyReportsFailedKeyboards() {
        let failed = CapsLockTweak.apply(current: ["a": 100_000_000, "b": nil], boot: "boot", defaults: defaults) { id, _ in id == "a" }
        XCTAssertEqual(failed, ["b"])
        XCTAssertEqual(CapsLockTweak.originals(boot: "boot", defaults: defaults).keys.sorted(), ["a", "b"])
        XCTAssertEqual(CapsLockTweak.applyStatus(keyboards: 2, failed: 1).phase, .blocked)
        XCTAssertEqual(CapsLockTweak.applyStatus(keyboards: 2, failed: 0).phase, .ready)
        XCTAssertEqual(CapsLockTweak.applyStatus(keyboards: 0, failed: 0).phase, .waiting)
    }

    func testCapsLockFailedRestoreStaysVisibleAndRetrySucceedsLater() {
        CapsLockTweak.apply(current: ["a": 100_000_000, "b": 80_000_000], boot: "boot", defaults: defaults) { _, _ in true }
        let failed = CapsLockTweak.restore(ids: ["a", "b"], boot: "boot", defaults: defaults) { id, _ in id == "a" }
        XCTAssertEqual(failed, ["b"])
        let status = CapsLockTweak.restoreStatus(failed: failed.count)
        XCTAssertEqual(status.phase, .blocked)
        XCTAssertTrue(status.finishingRecovery)
        // Recovery stays visible while the switch is off.
        XCTAssertEqual(FeatureRuntime.resolve(enabled: false, runtime: status).phase, .blocked)

        // A disconnected keyboard is not counted as a failed write; its original stays saved.
        XCTAssertTrue(CapsLockTweak.restore(ids: [], boot: "boot", defaults: defaults) { _, _ in false }.isEmpty)
        XCTAssertEqual(CapsLockTweak.originals(boot: "boot", defaults: defaults), ["b": 80_000_000])

        // The retry after wake restores it once the write succeeds.
        var written: [String: Int] = [:]
        let retry = CapsLockTweak.restore(ids: ["b"], boot: "boot", defaults: defaults) { written[$0] = $1; return true }
        XCTAssertTrue(retry.isEmpty)
        XCTAssertEqual(written, ["b": 80_000_000])
        XCTAssertTrue(CapsLockTweak.originals(boot: "boot", defaults: defaults).isEmpty)
        XCTAssertEqual(FeatureRuntime.resolve(enabled: false, runtime: CapsLockTweak.restoreStatus(failed: 0)).phase, .off)
    }
}
