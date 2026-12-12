import AppKit
import Darwin
import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import Observation

/// IOPS signals this on the main run loop, which is where `KeepAwake` runs.
/// The pointer isn't Sendable, so only its bits cross into the main-actor closure.
private func keepAwakePowerChanged(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let bits = UInt(bitPattern: context)
    MainActor.assumeIsolated {
        guard let context = UnsafeMutableRawPointer(bitPattern: bits) else { return }
        Unmanaged<KeepAwake>.fromOpaque(context).takeUnretainedValue().check()
    }
}

/// A smarter caffeinate with two modes. Tap Hyper+/ (⌃⌥⇧⌘/) to keep the screen on; hold it
/// for Away (awake, never locks, the screen dims when idle). Tap again to stop; hold while
/// Away to stop, or while the screen stays on to switch to Away with the same end. The
/// menu bar icon shows the mode and opens the panel. Timed and job-based sessions remain
/// for tweaks://awake links and the render tweak.
@MainActor
@Observable
final class KeepAwake {
    enum Until: Equatable, Codable {
        case indefinitely
        case date(Date)
        case appQuits(pid: pid_t, name: String, launched: Date? = nil)
        case done(JobCondition)
    }

    struct Session: Equatable {
        var until: Until
        var keepsDisplayOn: Bool
        var onlyOnPower: Bool
        /// Away mode: the display never sleeps (so no lock) but dims when idle.
        var dimsWhenIdle = false
        let startedAt: Date
        var warned = false
        var pausedOnBattery = false
    }

    @ObservationIgnored private let defaults: UserDefaults
    private(set) var clockNow = Date()
    private(set) var session: Session?
    var onAction: ((String) -> Void)?
    /// Values saved by releases that had these switches. Nothing writes them now; they
    /// still apply to timed and job links that don't pass `display` or `power`.
    let keepsDisplayOnByDefault: Bool
    let onlyOnPowerByDefault: Bool
    var showsCountdown: Bool {
        didSet {
            defaults.set(showsCountdown, forKey: "keepAwakeCountdown")
            updateStatusItem()
            armCountdown()
        }
    }

    /// Ends a session on battery at or below this, so a forgotten one can't drain the Mac.
    static let batteryFloor = 15
    /// The heads-up comes this long before a timed session ends.
    static let warningLead: TimeInterval = 5 * 60
    static let defaultDuration: TimeInterval = 12 * 3600

    /// How often a render, upload, or NAS-copy session samples the job. Those quiet
    /// periods are one to three minutes, so a tighter loop only costs wakeups.
    /// Tolerance is wide on purpose: a late sample ends the session late, not early.
    static let watchInterval: TimeInterval = 60
    static let watchTolerance: TimeInterval = 30
    /// Downloads-folder events arrive in bursts. One look a few seconds later is enough.
    static let downloadDebounce: TimeInterval = 5

    /// How a running session is followed. Timed and open-ended sessions wait on the
    /// clock, power-source changes, or the app quitting. Downloads wait on the folder.
    enum Follow: Equatable {
        case events
        /// Samples at `watchInterval`, with `watchTolerance` of slop.
        case samples
    }

    static func follow(_ until: Until) -> Follow {
        switch until {
        case .done(.render), .done(.upload), .done(.nasCopy):
            .samples
        case .done(.downloads), .indefinitely, .date, .appQuits:
            .events
        }
    }

    private var assertion: IOPMAssertionID = 0
    private var statusItem: NSStatusItem?
    private var deadlineTimer: Timer?
    private var warningTimer: Timer?
    private var countdownTimer: Timer?
    private var jobTimer: Timer?
    private var jobTimerInterval: TimeInterval?
    private var downloadSource: DispatchSourceFileSystemObject?
    private var downloadDebounceWork: DispatchWorkItem?
    /// Removed in `deinit`. `stop()` can run from the IOPS callback, so the source stays in place until this object is released.
    @ObservationIgnored nonisolated(unsafe) private var powerSource: CFRunLoopSource?
    private var launchObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?
    private var watcher = JobWatcher()
    @ObservationIgnored private let dimmer = IdleDimmer()
    /// Locked or switched away: Away lets the display sleep but keeps the Mac awake.
    /// The one record of lock and sleep state; the dimmer is told, never asked.
    private var screenLocked = false
    private var systemAsleep = false
    private var lockObservers: [(NotificationCenter, NSObjectProtocol)] = []
    /// macOS refused the power assertion for the running session, so nothing holds the Mac awake.
    private(set) var holdFailed = false

    /// What a relaunch (reinstall, update, crash) needs to pick a session back up.
    struct Saved: Codable, Equatable {
        var until: Until
        var keepsDisplayOn: Bool
        var onlyOnPower: Bool
        var dimsWhenIdle: Bool
    }
    static let savedSessionKey = "keepAwakeSavedSession"

    /// The Keep Awake shortcut as the user set it, or nil when a tap can't extend a session.
    var extendHint: () -> String? = { nil }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        keepsDisplayOnByDefault = defaults.bool(forKey: "keepAwakeDisplayOn")
        onlyOnPowerByDefault = defaults.bool(forKey: "keepAwakeOnlyOnPower")
        showsCountdown = defaults.object(forKey: "keepAwakeCountdown") as? Bool ?? true
    }

    deinit {
        guard let source = powerSource else { return }
        CFRunLoopSourceInvalidate(source)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        powerSource = nil
    }

    // MARK: - Control

    func start(_ until: Until, keepsDisplayOn: Bool? = nil, onlyOnPower: Bool? = nil, dimsWhenIdle: Bool = false,
               announce: Bool = true) {
        let display = dimsWhenIdle || (keepsDisplayOn ?? keepsDisplayOnByDefault)
        let power = onlyOnPower ?? onlyOnPowerByDefault
        session = Session(until: until, keepsDisplayOn: display, onlyOnPower: power, dimsWhenIdle: dimsWhenIdle, startedAt: Date())
        if case .done = until { watcher = JobWatcher() }
        observeLock()
        applyAssertion()
        syncDimmer()
        save()
        showStatusItem()
        if announce { HUD.show(statusLine, symbol: symbol) }
        onAction?(statusLine)
        startWatching()
    }

    /// What the Keep Awake shortcut does for the session that is running.
    enum ShortcutResponse: Equatable {
        case startScreenOn
        /// Away with this end. Switching modes keeps a timer or an app condition.
        case startAway(Until)
        case extend(TimeInterval)
        case stop
    }

    /// Tap: Screen stays on; tap again to stop. A timed session in its last five
    /// minutes has shown the heads-up, which says a tap adds an hour.
    static func tapResponse(to session: Session?) -> ShortcutResponse {
        guard let session else { return .startScreenOn }
        if session.warned, case .date = session.until { return .extend(3600) }
        return .stop
    }

    /// Hold: Away, or switch the running session to it; hold again while Away to stop.
    static func holdResponse(to session: Session?) -> ShortcutResponse {
        guard let session else { return .startAway(.indefinitely) }
        return session.dimsWhenIdle ? .stop : .startAway(session.until)
    }

    /// Where a switch to Away should end: the running session's end, if there is one.
    static func awayEnd(switchingFrom session: Session?) -> Until { session?.until ?? .indefinitely }

    private func perform(_ response: ShortcutResponse) {
        switch response {
        case .startScreenOn: startScreenOn()
        case let .startAway(until): startAway(until: until)
        case let .extend(seconds): extend(by: seconds)
        case .stop: stop(reason: "Stopped.")
        }
    }

    func toggleDefault() { perform(Self.tapResponse(to: session)) }

    func holdDefault() { perform(Self.holdResponse(to: session)) }

    /// Away: the Mac stays awake and never locks, so you (and agents) can always get in.
    /// The built-in screen dims after a couple of idle minutes and wakes on any input.
    /// A switch from a running session keeps its "only while plugged in" choice.
    func startAway(until: Until = .indefinitely, dimNow: Bool = false) {
        start(until, onlyOnPower: session?.onlyOnPower, dimsWhenIdle: true, announce: !dimNow)
        // `start` may already have ended the session (battery floor) or paused it on battery.
        if dimNow { syncDimmer(dimNow: true) }
    }

    /// The dimmer belongs to a live Away session that isn't paused on battery; its
    /// activity declarations would otherwise keep a stopped or paused Mac awake.
    static func dimmerMayRun(for session: Session?) -> Bool {
        guard let session else { return false }
        return session.dimsWhenIdle && !session.pausedOnBattery
    }

    /// A running dimmer stands down (no dimming, no activity declarations) while the
    /// screen is locked, the session is switched away, or the Mac is asleep.
    static func dimmerPaused(locked: Bool, asleep: Bool) -> Bool { locked || asleep }

    /// Every dimmer start, stop and pause goes through here, from the current session
    /// and the one lock/sleep record.
    private func syncDimmer(dimNow: Bool = false) {
        guard Self.dimmerMayRun(for: session) else { return dimmer.stop() }
        dimmer.start(paused: Self.dimmerPaused(locked: screenLocked, asleep: systemAsleep), dimNow: dimNow)
    }

    /// Screen stays on, for renders and anything you want to watch.
    func startScreenOn(until: Until = .indefinitely) {
        start(until, keepsDisplayOn: true)
    }

    /// Dims the screen now and keeps the Mac awake and unlocked (Away mode).
    func sleepDisplayNow() {
        if session?.dimsWhenIdle == true {
            syncDimmer(dimNow: true)
        } else { startAway(until: Self.awayEnd(switchingFrom: session), dimNow: true) }
    }

    /// `forget` is false only when Tweaks quits, so the next launch can resume the session.
    func stop(reason: String? = nil, forget: Bool = true) {
        dimmer.stop()
        guard session != nil else { return }
        if forget { defaults.removeObject(forKey: Self.savedSessionKey) }
        releaseAssertion()
        session = nil
        stopSessionTimers()
        hideStatusItem()
        onAction?(reason.map { "Keep Awake stopped: \($0)" } ?? "Keep Awake stopped.")
        if let reason { HUD.show(reason == "Stopped." ? "Keep Awake off" : reason, symbol: "moon.zzz") }
    }

    func extend(by seconds: TimeInterval) {
        guard let session else { return start(.date(Date().addingTimeInterval(seconds))) }
        let base: Date = if case let .date(end) = session.until, end > Date() { end } else { Date() }
        start(.date(base.addingTimeInterval(seconds)), keepsDisplayOn: session.keepsDisplayOn, onlyOnPower: session.onlyOnPower,
              dimsWhenIdle: session.dimsWhenIdle)
    }

    // MARK: - Assertion

    private func applyAssertion() {
        releaseAssertion()
        guard let session, !session.pausedOnBattery else { return }
        let type = Self.assertionType(keepsDisplayOn: session.keepsDisplayOn, dimsWhenIdle: session.dimsWhenIdle, locked: screenLocked)
        if IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                       "Keep Awake (Tweaks)" as CFString, &assertion) != kIOReturnSuccess {
            assertion = 0
            // Tried again on the next lock, unlock, wake or power change, and on a restart.
            holdFailed = true
            onAction?("Keep Awake: macOS refused the power assertion; the Mac can sleep.")
        }
    }

    /// Also clears a failure: a released or paused session holds nothing on purpose.
    private func releaseAssertion() {
        if assertion != 0 { IOPMAssertionRelease(assertion) }
        assertion = 0
        holdFailed = false
    }

    /// Settings status for a running session. A refused power assertion is Blocked,
    /// never Active; a session paused on battery holds nothing on purpose.
    static func runtime(for session: Session, holdFailed: Bool, statusLine: String) -> FeatureRuntime {
        if session.pausedOnBattery { return .init(phase: .paused, message: statusLine) }
        if holdFailed { return .init(phase: .blocked, message: statusLine) }
        return .init(phase: .active, message: statusLine)
    }

    /// The ending-soon heads-up names the shortcut only when the switch is on and the
    /// shortcut actually registered; a saved but unregistered one can't add an hour.
    static func extendHintLabel(switchOn: Bool, shortcutLabel: String?, registered: Bool) -> String? {
        guard switchOn, registered else { return nil }
        return shortcutLabel
    }

    /// Away at the lock screen holds only the Mac awake, so the lit lock screen can go
    /// dark instead of burning all night. Agents keep running; unlocking takes the display back.
    static func assertionType(keepsDisplayOn: Bool, dimsWhenIdle: Bool, locked: Bool) -> String {
        guard keepsDisplayOn, !(dimsWhenIdle && locked) else { return kIOPMAssertPreventUserIdleSystemSleep }
        return kIOPMAssertPreventUserIdleDisplaySleep
    }

    private func observeLock() {
        if lockObservers.isEmpty {
            let distributed = DistributedNotificationCenter.default()
            let workspace = NSWorkspace.shared.notificationCenter
            for (center, name, locked) in [
                (distributed as NotificationCenter, Notification.Name("com.apple.screenIsLocked"), true),
                (distributed, Notification.Name("com.apple.screenIsUnlocked"), false),
                (workspace, NSWorkspace.sessionDidResignActiveNotification, true),
                (workspace, NSWorkspace.sessionDidBecomeActiveNotification, false),
            ] {
                let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.setScreenLocked(locked) }
                }
                lockObservers.append((center, token))
            }
            for (name, asleep) in [(NSWorkspace.willSleepNotification, true), (NSWorkspace.didWakeNotification, false)] {
                let token = workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.setSystemAsleep(asleep) }
                }
                lockObservers.append((workspace, token))
            }
        }
        // Away can start (or resume after a relaunch) while the screen is already locked.
        screenLocked = Self.isScreenLocked()
        systemAsleep = false
    }

    private func setScreenLocked(_ locked: Bool) {
        guard locked != screenLocked else { return }
        screenLocked = locked
        if session?.dimsWhenIdle == true { applyAssertion() }
        syncDimmer()
    }

    /// A wake can land at the lock screen, so the lock is read again before the dimmer resumes.
    private func setSystemAsleep(_ asleep: Bool) {
        systemAsleep = asleep
        if asleep { return syncDimmer() }
        let locked = Self.isScreenLocked()
        if locked != screenLocked { setScreenLocked(locked) } else { syncDimmer() }
    }

    static func isScreenLocked() -> Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return info["CGSSessionScreenIsLocked"] as? Bool == true || info[kCGSessionOnConsoleKey] as? Bool == false
    }

    // MARK: - Relaunch

    private func save() {
        guard let session else { return }
        let saved = Saved(until: session.until, keepsDisplayOn: session.keepsDisplayOn, onlyOnPower: session.onlyOnPower,
                          dimsWhenIdle: session.dimsWhenIdle)
        if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: Self.savedSessionKey) }
    }

    /// The saved session if it should still be running, or nil (an elapsed time, an app that
    /// quit or relaunched). Never resumes dimmed.
    static func resumable(_ saved: Saved, now: Date, isRunning: (pid_t) -> Bool, launchDate: (pid_t) -> Date?) -> Saved? {
        endReason(for: saved.until, now: now, isRunning: isRunning, battery: nil, launchDate: launchDate) == nil ? saved : nil
    }

    /// Called once from app launch (never from tests or a second copy).
    func resumeSavedSession() {
        guard session == nil, let data = defaults.data(forKey: Self.savedSessionKey) else { return }
        guard let saved = try? JSONDecoder().decode(Saved.self, from: data),
              let resume = Self.resumable(saved, now: Date(), isRunning: { NSRunningApplication(processIdentifier: $0) != nil },
                                          launchDate: { NSRunningApplication(processIdentifier: $0)?.launchDate })
        else {
            defaults.removeObject(forKey: Self.savedSessionKey)
            return
        }
        start(resume.until, keepsDisplayOn: resume.keepsDisplayOn, onlyOnPower: resume.onlyOnPower,
              dimsWhenIdle: resume.dimsWhenIdle, announce: false)
        onAction?("Keep Awake resumed after Tweaks relaunched.")
    }

    // MARK: - Watching

    /// No repeating poll for a timed, indefinite, or "until this app quits" session.
    /// The end and the five-minute warning are one-shot timers. Battery and plug
    /// changes arrive from IOPS. Downloads watch the folder. Render, upload, and
    /// NAS copy still sample, slowly, because CPU, byte counters, and open files
    /// don't post an event when they go idle.
    private func startWatching() {
        observePower()
        observeWorkspace()
        armSessionClocks()
        armJobWatch()
        check()
    }

    private func stopSessionTimers() {
        deadlineTimer?.invalidate()
        deadlineTimer = nil
        warningTimer?.invalidate()
        warningTimer = nil
        countdownTimer?.invalidate()
        countdownTimer = nil
        stopJobSampling()
    }

    private func observePower() {
        guard powerSource == nil else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        // The source is added to the main run loop below, so the callback is already on this actor.
        guard let created = IOPSNotificationCreateRunLoopSource(keepAwakePowerChanged, context) else { return }
        let source = created.takeRetainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        powerSource = source
    }

    private func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        if terminateObserver == nil {
            terminateObserver = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let until = self.session?.until else { return }
                    switch until {
                    case .appQuits, .done(.render): self.check()
                    default: break
                    }
                }
            }
        }
        if launchObserver == nil {
            // aerender is not always an application launch. The sample timer still sees it.
            // Notification and NSRunningApplication aren't Sendable; the path string is.
            launchObserver = center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] notification in
                let path = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.executableURL?.path ?? ""
                guard CPUSampler.shouldMeasure(path) else { return }
                MainActor.assumeIsolated {
                    guard let self, case .done(.render) = self.session?.until else { return }
                    self.check()
                }
            }
        }
    }

    private func armSessionClocks() {
        deadlineTimer?.invalidate()
        deadlineTimer = nil
        warningTimer?.invalidate()
        warningTimer = nil
        countdownTimer?.invalidate()
        countdownTimer = nil
        guard let session, case let .date(end) = session.until else { return }
        let now = Date()
        if !session.warned {
            let warnAt = end.addingTimeInterval(-Self.warningLead)
            if warnAt > now { warningTimer = oneShot(at: warnAt, tolerance: 0) }
        }
        if end > now { deadlineTimer = oneShot(at: end, tolerance: 0) }
        armCountdown()
    }

    /// One-shots can arrive a moment early. Arm again if the moment they guard is still ahead,
    /// so a session can't miss its warning or run on past the time you set.
    private func ensureDateClocks() {
        guard let session, case let .date(end) = session.until else { return }
        let now = Date()
        if end > now, deadlineTimer?.isValid != true {
            deadlineTimer = oneShot(at: end, tolerance: 0)
        }
        if !session.warned {
            let warnAt = end.addingTimeInterval(-Self.warningLead)
            if warnAt > now, warningTimer?.isValid != true {
                warningTimer = oneShot(at: warnAt, tolerance: 0)
            }
        }
    }

    /// The cup shows minutes, so it only needs to move about once a minute.
    private func armCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        guard showsCountdown, let session, case .date = session.until else { return }
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateStatusItem() }
        }
        timer.tolerance = 10
        let intoMinute = Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 60)
        timer.fireDate = Date().addingTimeInterval(max(1, 60 - intoMinute))
        RunLoop.main.add(timer, forMode: .common)
        countdownTimer = timer
    }

    private func oneShot(at date: Date, tolerance: TimeInterval) -> Timer {
        let timer = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        timer.tolerance = tolerance
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func armJobWatch() {
        guard let until = session?.until else {
            stopJobSampling()
            return
        }
        switch until {
        case .done(.downloads):
            startDownloadSourceIfNeeded()
        case .done:
            stopDownloadSource()
        default:
            stopJobSampling()
        }
    }

    private func armJobFollowUp() {
        guard let until = session?.until else { return }
        switch Self.follow(until) {
        case .samples:
            armSampleTimer()
        case .events:
            guard case .done(.downloads) = until else { return }
            if downloadSource != nil {
                armDownloadQuietDeadline()
            } else {
                armSampleTimer()
            }
        }
    }

    private func armSampleTimer() {
        guard jobTimerInterval != Self.watchInterval else { return }
        jobTimer?.invalidate()
        let timer = Timer(timeInterval: Self.watchInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        timer.tolerance = Self.watchTolerance
        RunLoop.main.add(timer, forMode: .common)
        jobTimer = timer
        jobTimerInterval = Self.watchInterval
    }

    /// One wake when the quiet period is up. Folder events cover the job starting again before then.
    private func armDownloadQuietDeadline() {
        jobTimer?.invalidate()
        jobTimer = nil
        jobTimerInterval = nil
        guard let since = watcher.quietSince else { return }
        let fire = since.addingTimeInterval(JobCondition.downloads.quietPeriod)
        guard fire > Date() else { return }
        jobTimer = oneShot(at: fire, tolerance: 0)
    }

    private func startDownloadSourceIfNeeded() {
        guard downloadSource == nil else { return }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Downloads")
        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else {
            DownloadsAccessAlert.showOnce()
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.scheduleDownloadCheck() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        downloadSource = source
    }

    private func scheduleDownloadCheck() {
        guard case .done(.downloads) = session?.until else { return }
        downloadDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.check() }
        }
        downloadDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.downloadDebounce, execute: work)
    }

    private func stopDownloadSource() {
        downloadDebounceWork?.cancel()
        downloadDebounceWork = nil
        downloadSource?.cancel()
        downloadSource = nil
    }

    private func stopJobSampling() {
        jobTimer?.invalidate()
        jobTimer = nil
        jobTimerInterval = nil
        stopDownloadSource()
    }

    /// File-visible: the IOPS callback sits above this type, and `private` stops at the type.
    fileprivate func check() {
        guard var current = session else { return }
        let now = Date()
        let battery = Battery.current()

        var reason = Self.endReason(for: current.until, now: now,
                                    isRunning: { NSRunningApplication(processIdentifier: $0) != nil }, battery: battery,
                                    launchDate: { NSRunningApplication(processIdentifier: $0)?.launchDate })
        if reason == nil, case let .done(job) = current.until, watcher.isDone(job, now: now) {
            reason = job.finishedMessage
        }
        if let reason { return stop(reason: reason) }

        // Only while plugged in: let go on battery, take hold again on power.
        let shouldPause = current.onlyOnPower && battery.map { !$0.pluggedIn } == true
        if shouldPause != current.pausedOnBattery {
            current.pausedOnBattery = shouldPause
            session = current
            applyAssertion()
            // Away's activity declarations would also keep a paused Mac awake on battery.
            syncDimmer()
            HUD.show(shouldPause ? "On battery · Keep Awake paused" : "Plugged in · Keep Awake resumed",
                     symbol: shouldPause ? "pause.circle.fill" : symbol)
        }

        // Heads-up before a timed session ends.
        if case let .date(end) = current.until, !current.warned, end.timeIntervalSince(now) <= Self.warningLead {
            session?.warned = true
            let hint = extendHint().map { " · tap \($0) to add an hour" } ?? ""
            HUD.show("Sleeping in \(max(1, Int(end.timeIntervalSince(now) / 60))) min\(hint)", symbol: "hourglass", duration: 4)
        }
        updateStatusItem()
        ensureDateClocks()
        armJobFollowUp()
    }

    /// Why a session should end now, or nil to keep going. Job conditions are judged
    /// separately by `JobWatcher`.
    static func endReason(for until: Until, now: Date, isRunning: (pid_t) -> Bool, battery: Battery?, launchDate: (pid_t) -> Date? = { _ in nil }) -> String? {
        if let battery, !battery.pluggedIn, battery.percent <= batteryFloor {
            return "battery is at \(battery.percent)%."
        }
        switch until {
        case .indefinitely, .done:
            return nil
        case let .date(end):
            return now >= end ? "the time you set is up." : nil
        case let .appQuits(pid, name, launched):
            return isRunning(pid) && (launched == nil || launchDate(pid) == launched) ? nil : "\(name) quit."
        }
    }

    // MARK: - Labels

    /// The Keep Awake panel (its own shortcut, the menu bar icon, or tweaks://awake/menu).
    func showMenu() {
        KeepAwakePanelController.shared.toggle(self)
    }

    var statusLine: String {
        guard session != nil, holdFailed else { return sessionLine }
        return "\(sessionLine) · macOS refused the hold, so the Mac can sleep"
    }

    private var sessionLine: String {
        guard let session else { return "Not keeping awake" }
        if session.until == .indefinitely {
            let mode = session.dimsWhenIdle ? "Away" : (session.keepsDisplayOn ? "Screen stays on" : "Awake")
            return session.pausedOnBattery ? "\(mode) · paused on battery" : mode
        }
        let mode = session.dimsWhenIdle ? "Away" : (session.keepsDisplayOn ? "Screen on" : "Awake")
        let base: String = switch session.until {
        case .indefinitely: "Awake until you stop it"
        case let .date(end): "\(mode) until \(end.formatted(date: .omitted, time: .shortened))"
        case let .appQuits(_, name, _): "\(mode) until \(name) quits"
        case let .done(job): "Awake until \(job.untilPhrase)"
        }
        let remaining = Self.countdown(until: session.until, now: clockNow)
        let text = remaining.map { "\(base) · \($0) remaining" } ?? base
        return session.pausedOnBattery ? "\(text) · paused on battery" : text
    }

    private var symbol: String {
        guard let session else { return "cup.and.saucer.fill" }
        if session.dimsWhenIdle { return "moon.fill" }
        return session.keepsDisplayOn ? "sun.max.fill" : "cup.and.saucer.fill"
    }

    /// "3h 12m", "45m", or a short word for open-ended sessions.
    static func countdown(until: Until, now: Date) -> String? {
        switch until {
        case let .date(end):
            let remaining = end.timeIntervalSince(now) / 60
            // Saved or computed dates are clamped before the integer conversion, which traps.
            let minutes = remaining.isFinite ? Int(min(max(0, remaining), maximumLinkDuration / 60)) : 0
            return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
        case let .done(job):
            return job.shortLabel
        case .indefinitely, .appQuits:
            return nil
        }
    }

    // MARK: - Status item

    private func showStatusItem() {
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item.button?.target = self
            item.button?.action = #selector(statusItemClicked)
            item.button?.imagePosition = .imageLeading
            item.button?.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            statusItem = item
        }
        updateStatusItem()
    }

    /// Visible surfaces refresh this even when the menu-bar countdown is hidden.
    func refreshClock(now: Date = Date()) {
        if Int(now.timeIntervalSince1970 / 60) != Int(clockNow.timeIntervalSince1970 / 60) { clockNow = now }
    }

    private func updateStatusItem() {
        clockNow = Date()
        guard let button = statusItem?.button, let session else { return }
        let image = NSImage(systemSymbolName: session.pausedOnBattery ? "pause.circle" : symbol, accessibilityDescription: statusLine)
        image?.isTemplate = true
        button.image = image
        let text = showsCountdown ? Self.countdown(until: session.until, now: Date()) : nil
        button.title = text.map { " \($0)" } ?? ""
        button.imagePosition = text == nil ? .imageOnly : .imageLeading
        button.toolTip = statusLine
    }

    private func hideStatusItem() {
        guard let statusItem else { return }
        NSStatusBar.system.removeStatusItem(statusItem)
        self.statusItem = nil
    }

    @objc private func statusItemClicked() {
        showMenu()
    }

    // MARK: - tweaks://awake links

    /// tweaks://awake/away | /screenon | /screenoff (or /dark) | /stop | /toggle | /menu, and
    /// tweaks://awake?minutes=60 | ?hours=2 | ?until=18:30 | ?app=<bundle id>
    /// | ?done=render|downloads|upload|copy. Timed and job links keep the Mac awake but let
    /// the display sleep unless &display=1 is added; &power=1 pauses them on battery.
    func handle(_ url: URL) {
        guard url.scheme == "tweaks", url.host() == "awake" else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { Self.linkValue(name, in: items) }
        // A flag named without a value keeps the default.
        func flag(_ name: String) -> Bool? { items.first { $0.name == name }?.value.map { $0 == "1" || $0 == "true" } }
        let display = flag("display")
        let power = flag("power")

        switch Self.linkRequest(path: url.path(), value: value, now: Date()) {
        case .stop: stop(reason: "Stopped.")
        case .menu: showMenu()
        case .toggle: toggleDefault()
        case .screenOff: sleepDisplayNow()
        case .away: startAway()
        case .screenOn: startScreenOn()
        case let .start(until): start(until, keepsDisplayOn: display, onlyOnPower: power)
        case let .app(bundleID):
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
                return HUD.show("Keep Awake link ignored · that app isn't running", symbol: "exclamationmark.triangle")
            }
            start(.appQuits(pid: app.processIdentifier, name: app.localizedName ?? bundleID, launched: app.launchDate), keepsDisplayOn: display, onlyOnPower: power)
        case .invalid:
            HUD.show("Keep Awake link ignored · check its time or name", symbol: "exclamationmark.triangle")
        }
    }

    /// A parameter named without a value (`?minutes`) is present and empty, so the
    /// link is refused instead of being read as a bare `tweaks://awake`.
    static func linkValue(_ name: String, in items: [URLQueryItem]) -> String? {
        items.first { $0.name == name }.map { $0.value ?? "" }
    }

    enum LinkRequest: Equatable {
        case stop, menu, toggle, screenOff, away, screenOn
        case start(Until)
        /// A bundle identifier; the caller resolves it to a running app.
        case app(String)
        /// Unknown path or an unusable value. The running session is left alone,
        /// as Settings and the panel do for the same input.
        case invalid
    }

    /// What a link asks for. A bare `tweaks://awake` starts the default duration; a
    /// link that names a time, job or app but gets it wrong starts nothing.
    static func linkRequest(path: String, value: (String) -> String?, now: Date, calendar: Calendar = .current) -> LinkRequest {
        var path = path
        while path.hasSuffix("/") { path.removeLast() }
        switch path {
        case "/stop": return .stop
        case "/menu": return .menu
        case "/toggle": return .toggle
        case "/screenoff", "/dark": return .screenOff
        case "/away": return .away
        case "/screenon": return .screenOn
        case "": break
        default: return .invalid
        }
        if value("minutes") != nil || value("hours") != nil || value("until") != nil {
            return until(minutes: value("minutes"), hours: value("hours"), time: value("until"), now: now, calendar: calendar)
                .map(LinkRequest.start) ?? .invalid
        }
        if let name = value("done") { return JobCondition(linkName: name).map { .start(.done($0)) } ?? .invalid }
        if let bundleID = value("app") { return bundleID.isEmpty ? .invalid : .app(bundleID) }
        return .start(.date(now.addingTimeInterval(defaultDuration)))
    }

    /// The longest duration a link may request. `Double` accepts "inf" and "1e300",
    /// and an unbounded end date traps the countdown's integer conversion.
    static let maximumLinkDuration: TimeInterval = 366 * 24 * 3600

    static func until(minutes: String?, hours: String?, time: String?, now: Date, calendar: Calendar = .current) -> Until? {
        func duration(_ value: String?, unit: TimeInterval) -> TimeInterval? {
            guard let amount = value.flatMap(Double.init), amount.isFinite, amount > 0 else { return nil }
            let seconds = amount * unit
            return seconds <= maximumLinkDuration ? seconds : nil
        }
        if minutes.flatMap(Double.init).map({ $0 > 0 }) == true {
            return duration(minutes, unit: 60).map { .date(now.addingTimeInterval($0)) }
        }
        if hours.flatMap(Double.init).map({ $0 > 0 }) == true {
            return duration(hours, unit: 3600).map { .date(now.addingTimeInterval($0)) }
        }
        if let time {
            // Every field must be a number: "12:bad:30" is not 12:30.
            let fields = time.split(separator: ":", omittingEmptySubsequences: false)
            let parts = fields.compactMap { Int($0) }
            guard fields.count == 2, parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]),
                  var date = calendar.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: now)
            else { return nil }
            if date <= now { date = calendar.date(byAdding: .day, value: 1, to: date) ?? date }
            return .date(date)
        }
        return nil
    }
}

struct Battery: Equatable, Sendable {
    let percent: Int
    let pluggedIn: Bool

    static func current() -> Battery? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  (description[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType,
                  let current = description[kIOPSCurrentCapacityKey] as? Int,
                  let max = description[kIOPSMaxCapacityKey] as? Int, max > 0
            else { continue }
            let state = description[kIOPSPowerSourceStateKey] as? String
            return Battery(percent: current * 100 / max, pluggedIn: state == kIOPSACPowerValue)
        }
        return nil
    }
}
