import AppKit
import CoreAudio
import Observation

/// Shared by discovery, listeners and writes, including devices with no master scalar.
enum AudioVolumeChannels {
    static func elements(channelCount: UInt32, writable: (UInt32) -> Bool) -> [UInt32] {
        if writable(0) { return [0] }
        guard channelCount > 0 else { return [] }
        return (1...channelCount).filter(writable)
    }

    static func maximum(elements: [UInt32], read: (UInt32) -> Float?) -> Float? {
        snapshot(elements: elements, read: read)?.values.max()
    }

    static func snapshot(elements: [UInt32], read: (UInt32) -> Float?) -> [UInt32: Float]? {
        var values: [UInt32: Float] = [:]
        for element in elements {
            guard let value = read(element), value.isFinite else { return nil }
            values[element] = value
        }
        return values.isEmpty ? nil : values
    }

    static func cap(_ limit: Float, elements: [UInt32], read: (UInt32) -> Float?, write: (UInt32, Float) -> Bool) -> Bool {
        guard limit.isFinite, !elements.isEmpty else { return false }
        var success = true
        for element in elements {
            guard let value = read(element), value.isFinite else { success = false; continue }
            if let target = DeviceVolumeRule.target(current: value, maximum: limit), !write(element, target) { success = false }
        }
        return success
    }
}

struct AudioOutputDevice: Identifiable, Equatable, Sendable {
    let device: AudioDeviceID
    let id: String
    let name: String
    let supportsVolume: Bool
}

struct DeviceVolumeRule: Codable, Equatable, Sendable {
    var name: String
    var maximum: Float
    var muteOnSwitchAway: Bool = false

    static func target(current: Float, maximum: Float) -> Float? {
        guard current.isFinite, maximum.isFinite else { return nil }
        let limit = min(1, max(0, maximum))
        return current > limit ? limit : nil
    }
}

/// Hardware can round a requested scalar upward. Bound correction attempts and
/// suppress repeated notifications for a device that cannot meet the ceiling.
struct VolumeLimitEnforcer {
    enum Result: Equatable { case applied(Float), rounded(Float), failed, unverified }
    private var lastVolume: Float?
    private var lastMaximum: Float?

    mutating func reset() { lastVolume = nil; lastMaximum = nil }

    mutating func enforce(current: Float, maximum: Float, write: (Float) -> Bool, read: () -> Float?) -> Result? {
        guard let limit = DeviceVolumeRule.target(current: current, maximum: maximum) else { reset(); return nil }
        guard current != lastVolume || limit != lastMaximum else { return nil }
        lastVolume = current
        lastMaximum = limit
        var request = limit
        var observed = current
        for _ in 0..<3 {
            guard write(request) else { return .failed }
            guard let actual = read(), actual.isFinite else { return .unverified }
            observed = actual
            lastVolume = actual
            if actual <= limit { reset(); return .applied(actual) }
            guard request > 0 else { break }
            request = max(0, request - max(0.005, actual - limit + 0.001))
        }
        return .rounded(observed)
    }
}

/// Suppression must compare every channel: a second channel can rise above the
/// cap without changing the maximum of a hardware-rounded first channel.
struct ChannelVolumeLimitEnforcer {
    private(set) var verifiedWithinLimit = false
    private var scalar = VolumeLimitEnforcer()
    private var lastReadback: [UInt32: Float]?

    mutating func reset() { scalar.reset(); lastReadback = nil; verifiedWithinLimit = false }

    mutating func enforce(maximum: Float, read: () -> [UInt32: Float]?, write: (Float) -> Bool) -> VolumeLimitEnforcer.Result? {
        verifiedWithinLimit = false
        guard let values = read(), let current = values.values.max() else { return .unverified }
        verifiedWithinLimit = values.values.allSatisfy { $0.isFinite && $0 <= min(1, max(0, maximum)) }
        if values != lastReadback { scalar.reset() }
        var evaluated: [UInt32: Float]? = values
        defer { lastReadback = evaluated }
        return scalar.enforce(current: current, maximum: maximum, write: write, read: {
            evaluated = read()
            return evaluated?.values.max()
        })
    }
}

/// The Core Audio calls the limits make. Tests inject one, so no real device's
/// volume, mute state or listeners change.
struct AudioLimitBackend {
    // Core Audio matches removals by block identity. Keep the Objective-C block
    // through both calls. A Swift closure gets bridged to a new block each time.
    typealias Listener = @convention(block) @Sendable (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void
    private typealias ListenerCall = @convention(c) (AudioObjectID, UnsafePointer<AudioObjectPropertyAddress>,
                                                    DispatchQueue?, @escaping Listener) -> OSStatus
    private static let addBlock: ListenerCall = AudioObjectAddPropertyListenerBlock
    private static let removeBlock: ListenerCall = AudioObjectRemovePropertyListenerBlock
    typealias Listen = (AudioObjectID, AudioObjectPropertyAddress, DispatchQueue, @escaping Listener) -> OSStatus
    var defaultDevice: () -> AudioDeviceID? = { OutputAudio.defaultDevice() }
    var describe: (AudioDeviceID) -> AudioOutputDevice? = { AudioDeviceAccess.describe($0) }
    var outputs: () -> [AudioOutputDevice] = { AudioDeviceAccess.outputs() }
    var volumeElements: (AudioDeviceID) -> [UInt32] = { OutputAudio.volumeElements($0) }
    var volumes: (AudioDeviceID) -> [UInt32: Float]? = { OutputAudio.volumes(device: $0) }
    var capVolume: (Float, AudioDeviceID) -> Bool = { OutputAudio.capVolume($0, device: $1) }
    /// True only when the mute state reads back as requested.
    var setMuted: (Bool, AudioDeviceID) -> Bool = { OutputAudio.setMuted($0, device: $1) }
    var addListener: Listen = { object, address, queue, block in
        var address = address
        return Self.addBlock(object, &address, queue, block)
    }
    var removeListener: Listen = { object, address, queue, block in
        var address = address
        return Self.removeBlock(object, &address, queue, block)
    }
}

@MainActor
@Observable
final class DeviceVolumeLimits {
    private(set) var devices: [AudioOutputDevice] = []
    private(set) var rules: [String: DeviceVolumeRule]
    private(set) var wakeStatus: FeatureRuntime?
    private(set) var statusPhase = FeatureRuntime.Phase.ready
    private(set) var status = "Set a limit for each output device you use."
    private(set) var wakeMaximum: Float
    var onAction: ((String) -> Void)?
    /// How long after waking without an output a newly available one still gets the wake limit.
    static let wakeOutputWindow: TimeInterval = 30
    private let defaults: UserDefaults
    @ObservationIgnored private let audio: AudioLimitBackend
    private let queue = DispatchQueue(label: "Tweaks.audio-limits")
    private var active = false
    private var current: AudioOutputDevice?
    private var listenedDevice: AudioDeviceID?
    private var listenedElements: [UInt32] = []
    private var enforcer = ChannelVolumeLimitEnforcer()
    /// A failed default-output listener (until stop) or a failed per-device
    /// listener/mute (until the next device change). Never shown as Ready.
    private var systemProblem: String?
    private var deviceProblem: String?
    /// Bumped by every wake and cancellation; a stale wake retry does nothing.
    private(set) var wakeGeneration = 0
    @ObservationIgnored private var wakeWait: AudioLimitBackend.Listener?
    @ObservationIgnored private lazy var defaultListener: AudioLimitBackend.Listener = { [weak self] _, _ in
        Task { @MainActor in self?.deviceChanged() }
    }
    @ObservationIgnored private lazy var volumeListener: AudioLimitBackend.Listener = { [weak self] _, _ in
        Task { @MainActor in self?.enforce() }
    }

    init(defaults: UserDefaults = .standard, audio: AudioLimitBackend = AudioLimitBackend()) {
        self.defaults = defaults
        self.audio = audio
        let saved = defaults.object(forKey: "audioWakeMaximum") as? Float ?? WakeVolume.cap
        wakeMaximum = saved.isFinite ? min(1, max(0, saved)) : WakeVolume.cap
        rules = defaults.data(forKey: "deviceVolumeRules").flatMap { try? JSONDecoder().decode([String: DeviceVolumeRule].self, from: $0) } ?? [:]
    }

    func setWakeMaximum(_ value: Float) {
        guard value.isFinite else { return }
        wakeMaximum = min(1, max(0, value))
        defaults.set(wakeMaximum, forKey: "audioWakeMaximum")
    }

    /// Keeps the previous wake behavior: the wake cap and an enabled device cap
    /// both apply, so the stricter ceiling wins. Never enables device limits.
    static func wakeLimit(defaultMaximum: Float, deviceMaximum: Float?) -> Float {
        min(defaultMaximum, deviceMaximum ?? defaultMaximum)
    }

    /// With no readable output at wake, reports Waiting and retries once when the
    /// default output changes within `wakeOutputWindow`. A later wake or
    /// `cancelWakeWait()` replaces the pending retry; retries never stack.
    func applyWakeLimit(deviceLimitsEnabled: Bool) {
        cancelWakeWait()
        guard let id = audio.defaultDevice(), let device = audio.describe(id) else {
            waitForWakeOutput(deviceLimitsEnabled: deviceLimitsEnabled)
            return
        }
        limitAfterWake(id, device: device, deviceLimitsEnabled: deviceLimitsEnabled)
    }

    func cancelWakeWait() {
        wakeGeneration += 1
        guard let block = wakeWait else { return }
        wakeWait = nil
        _ = audio.removeListener(AudioObjectID(kAudioObjectSystemObject), Self.defaultAddress, queue, block)
    }

    var isWaitingForWakeOutput: Bool { wakeWait != nil }

    private func waitForWakeOutput(deviceLimitsEnabled: Bool) {
        let generation = wakeGeneration
        let block: AudioLimitBackend.Listener = { [weak self] _, _ in
            Task { @MainActor in self?.wakeOutputChanged(generation: generation, deviceLimitsEnabled: deviceLimitsEnabled) }
        }
        guard audio.addListener(AudioObjectID(kAudioObjectSystemObject), Self.defaultAddress, queue, block) == noErr else {
            wakeStatus = .init(phase: .blocked, message: "No output device was available after wake, and macOS couldn't report a new one.")
            return
        }
        wakeWait = block
        wakeStatus = .init(phase: .waiting, message: "Waiting for an output device after wake.")
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.wakeOutputWindow) { [weak self] in
            MainActor.assumeIsolated { self?.wakeOutputTimedOut(generation: generation) }
        }
        // The output may have appeared before the listener was registered.
        wakeOutputChanged(generation: generation, deviceLimitsEnabled: deviceLimitsEnabled)
    }

    func wakeOutputChanged(generation: Int, deviceLimitsEnabled: Bool) {
        guard generation == wakeGeneration, wakeWait != nil,
              let id = audio.defaultDevice(), let device = audio.describe(id) else { return }
        cancelWakeWait()
        limitAfterWake(id, device: device, deviceLimitsEnabled: deviceLimitsEnabled)
    }

    func wakeOutputTimedOut(generation: Int) {
        guard generation == wakeGeneration, wakeWait != nil else { return }
        cancelWakeWait()
        wakeStatus = .init(phase: .waiting, message: "No output device appeared after wake; the limit applies at the next wake.")
    }

    private func limitAfterWake(_ id: AudioDeviceID, device: AudioOutputDevice, deviceLimitsEnabled: Bool) {
        guard device.supportsVolume else {
            // Nothing to lower: the same devices the per-device limits leave alone.
            wakeStatus = .init(phase: .ready, message: "\(device.name) uses its own hardware volume control; left alone after wake.")
            return
        }
        let limit = Self.wakeLimit(defaultMaximum: wakeMaximum, deviceMaximum: deviceLimitsEnabled ? rules[device.id]?.maximum : nil)
        var wakeEnforcer = ChannelVolumeLimitEnforcer()
        if let result = wakeEnforcer.enforce(maximum: limit, read: { [audio] in audio.volumes(id) },
                                             write: { [audio] in audio.capVolume($0, id) }) {
            report(result, name: device.name)
        } else if wakeEnforcer.verifiedWithinLimit {
            wakeStatus = .init(phase: .ready, message: "After wake, \(device.name) was already within the volume limit.")
        }
    }

    func refreshDevices() { devices = audio.outputs() }

    func setRule(_ rule: DeviceVolumeRule?, for uid: String) {
        rules[uid] = rule.map { DeviceVolumeRule(name: $0.name, maximum: min(1, max(0, $0.maximum)), muteOnSwitchAway: $0.muteOnSwitchAway) }
        defaults.set(try? JSONEncoder().encode(rules), forKey: "deviceVolumeRules")
        enforcer.reset()
        enforce()
    }

    func start() {
        guard !active else { return }
        active = true
        systemProblem = audio.addListener(AudioObjectID(kAudioObjectSystemObject), Self.defaultAddress, queue, defaultListener) == noErr
            ? nil : "macOS can't report output changes; limits apply only when Tweaks checks."
        // Starting is not a device transition, so it must not mute a current output.
        current = nil
        deviceChanged()
    }

    func stop() {
        guard active else { return }
        active = false
        if systemProblem == nil {
            _ = audio.removeListener(AudioObjectID(kAudioObjectSystemObject), Self.defaultAddress, queue, defaultListener)
        }
        detach()
        current = nil
        systemProblem = nil
        deviceProblem = nil
    }

    private static var defaultAddress: AudioObjectPropertyAddress {
        .init(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private func detach() {
        if let listenedDevice {
            for element in listenedElements {
                _ = audio.removeListener(listenedDevice, OutputAudio.volumeAddress(element: element), queue, volumeListener)
            }
        }
        listenedDevice = nil
        listenedElements = []
    }

    /// Called from the default-output listener; internal so tests can drive a switch.
    func deviceChanged() {
        guard active else { return }
        let previous = current
        detach()
        refreshDevices()
        deviceProblem = nil
        guard let id = audio.defaultDevice(), let next = audio.describe(id) else { publish(.waiting, "Waiting for an output device."); return }
        current = next
        publish(.working, "Checking \(next.name).")
        enforcer.reset()
        if let previous, previous.id != next.id, rules[previous.id]?.muteOnSwitchAway == true, !audio.setMuted(true, id) {
            let message = "Couldn't mute \(next.name) after switching from \(previous.name)."
            deviceProblem = message
            onAction?(message)
        }
        if next.supportsVolume {
            listenedDevice = id
            for element in audio.volumeElements(id) {
                if audio.addListener(id, OutputAudio.volumeAddress(element: element), queue, volumeListener) == noErr {
                    listenedElements.append(element)
                } else if deviceProblem == nil {
                    deviceProblem = "macOS can't report \(next.name)'s volume changes; its limit applies only when Tweaks checks."
                }
            }
        }
        enforce()
    }

    /// Recomputes the current output's status on every call, including after a
    /// rule change, so another device's earlier result never stays visible.
    private func enforce() {
        guard active, let current, audio.defaultDevice() == current.device else { return }
        guard let rule = rules[current.id] else {
            publish(.waiting, "No enabled device limit for \(current.name).")
            return
        }
        guard current.supportsVolume else {
            publish(.blocked, "\(current.name) uses its own hardware volume control.")
            return
        }
        guard let result = enforcer.enforce(maximum: rule.maximum,
                                           read: { [audio] in audio.volumes(current.device) },
                                           write: { [audio] in audio.capVolume($0, current.device) }) else {
            if enforcer.verifiedWithinLimit {
                publish(.ready, "\(current.name) is within its volume limit; no change needed.")
            }
            return
        }
        let message = switch result {
        case .applied(let value): "Set \(current.name) to \(Int(value * 100))%, within its limit."
        case .rounded(let value): "\(current.name) reported \(Int(value * 100))%, above its limit. Use its hardware control."
        case .failed: "macOS couldn't change \(current.name)'s volume. Use its hardware control."
        case .unverified: "Could not verify \(current.name)'s volume after setting its limit."
        }
        publish(result.phase, message)
        onAction?(message)
    }

    private func publish(_ phase: FeatureRuntime.Phase, _ message: String) {
        (statusPhase, status) = Self.status(phase: phase, message: message, problem: systemProblem ?? deviceProblem)
    }

    /// A failed listener or mute keeps the feature Blocked, whatever the volume check found.
    static func status(phase: FeatureRuntime.Phase, message: String, problem: String?) -> (FeatureRuntime.Phase, String) {
        guard let problem else { return (phase, message) }
        return (.blocked, "\(message) \(problem)")
    }

    /// A wake result belongs to the wake limit alone; the device-limit status keeps
    /// describing the device rule.
    func report(_ result: VolumeLimitEnforcer.Result, name: String) {
        let message = switch result {
        case .applied(let value): "After wake, limited \(name) to \(Int(value * 100))%."
        case .rounded: "After wake, \(name) rounded above its volume limit. Use its hardware control."
        case .failed: "Could not apply the wake volume limit to \(name)."
        case .unverified: "Could not verify the wake volume limit for \(name)."
        }
        wakeStatus = .init(phase: result.phase, message: message)
        onAction?(message)
    }
}

enum AudioDeviceAccess {
    static func outputs() -> [AudioOutputDevice] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                     mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var bytes: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &bytes) == noErr, bytes > 0 else { return nil }
            return describe(id)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func describe(_ device: AudioDeviceID) -> AudioOutputDevice? {
        guard let uid = string(device, selector: kAudioDevicePropertyDeviceUID) else { return nil }
        let supported = !OutputAudio.volumeElements(device).isEmpty
        return AudioOutputDevice(device: device, id: uid, name: string(device, selector: kAudioObjectPropertyName) ?? uid, supportsVolume: supported)
    }

    private static func string(_ device: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let result = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(device, &address, 0, nil, &size, $0) }
        return result == noErr ? value as String : nil
    }
}
