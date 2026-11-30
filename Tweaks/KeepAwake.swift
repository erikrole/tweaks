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
/// for Away (awake, never locks, the screen dims when idle). Tap or hold again to stop. The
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
    var keepsDisplayOnByDefault: Bool {
        didSet { defaults.set(keepsDisplayOnByDefault, forKey: "keepAwakeDisplayOn") }
    }
    var onlyOnPowerByDefault: Bool {
        didSet { defaults.set(onlyOnPowerByDefault, forKey: "keepAwakeOnlyOnPower") }
    }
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
    private var screenLocked = false
    private var lockObservers: [(NotificationCenter, NSObjectProtocol)] = []

    /// What a relaunch (reinstall, update, crash) needs to pick a session back up.
    struct Saved: Codable, Equatable {
        var until: Until
        var keepsDisplayOn: Bool
        var onlyOnPower: Bool
        var dimsWhenIdle: Bool
    }
    static let savedSessionKey = "keepAwakeSavedSession"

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
        if dimsWhenIdle { dimmer.start() } else { dimmer.stop() }
        save()
        showStatusItem()
        if announce { HUD.show(statusLine, symbol: symbol) }
        onAction?(statusLine)
        startWatching()
    }

    /// Starts a choice from a link.
    func start(_ choice: Choice) {
        guard let until = choice.until(now: Date()) else { return }
        start(until)
    }

    /// Hyper+/ tap: Screen stays on; tap again to stop.
    func toggleDefault() {
        guard let session else { return startScreenOn() }
        // A timed session in its last five minutes: the heads-up says a tap adds an hour.
        if session.warned, case .date = session.until { return extend(by: 3600) }
        stop(reason: "Stopped.")
    }

    /// Hyper+/ hold: Away (or switch to it); hold again while Away to stop.
    func holdDefault() {
        if session?.dimsWhenIdle == true { stop(reason: "Stopped.") } else { startAway() }
    }

    /// Away: the Mac stays awake and never locks, so you (and agents) can always get in.
    /// The built-in screen dims after a couple of idle minutes and wakes on any input.
    func startAway(until: Until = .indefinitely, dimNow: Bool = false) {
        start(until, dimsWhenIdle: true, announce: !dimNow)
        dimmer.start(dimNow: dimNow)
    }

    /// Screen stays on, for renders and anything you want to watch.
    func startScreenOn(until: Until = .indefinitely) {
        start(until, keepsDisplayOn: true)
    }

    /// Dims the screen now and keeps the Mac awake and unlocked (Away mode).
    func sleepDisplayNow() {
        if session?.dimsWhenIdle == true { dimmer.start(dimNow: true) } else { startAway(dimNow: true) }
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

    func setKeepsDisplayOn(_ on: Bool) {
        keepsDisplayOnByDefault = on
        guard session != nil else { return }
        // Away always holds the display: without it the screen sleeps and the Mac locks.
        session?.keepsDisplayOn = on || session?.dimsWhenIdle == true
        applyAssertion()
        save()
        updateStatusItem()
    }

    func setOnlyOnPower(_ on: Bool) {
        onlyOnPowerByDefault = on
        guard session != nil else { return }
        session?.onlyOnPower = on
        save()
        check()
    }

    // MARK: - Assertion

    private func applyAssertion() {
        releaseAssertion()
        guard let session, !session.pausedOnBattery else { return }
        let type = Self.assertionType(keepsDisplayOn: session.keepsDisplayOn, dimsWhenIdle: session.dimsWhenIdle, locked: screenLocked)
        if IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                       "Keep Awake (Tweaks)" as CFString, &assertion) != kIOReturnSuccess {
            assertion = 0
        }
    }

    private func releaseAssertion() {
        if assertion != 0 { IOPMAssertionRelease(assertion) }
        assertion = 0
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
        }
        // Away can start (or resume after a relaunch) while the screen is already locked.
        screenLocked = Self.isScreenLocked()
    }

    private func setScreenLocked(_ locked: Bool) {
        guard locked != screenLocked else { return }
        screenLocked = locked
        if session?.dimsWhenIdle == true { applyAssertion() }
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
            if current.dimsWhenIdle { shouldPause ? dimmer.stop() : dimmer.start() }
            HUD.show(shouldPause ? "On battery · Keep Awake paused" : "Plugged in · Keep Awake resumed",
                     symbol: shouldPause ? "pause.circle.fill" : symbol)
        }

        // Heads-up before a timed session ends.
        if case let .date(end) = current.until, !current.warned, end.timeIntervalSince(now) <= Self.warningLead {
            session?.warned = true
            HUD.show("Sleeping in \(max(1, Int(end.timeIntervalSince(now) / 60))) min · tap ⌃⌥⇧⌘/ to add an hour",
                     symbol: "hourglass", duration: 4)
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

    /// The Keep Awake panel (hold Hyper+/, or click the menu bar cup).
    func showMenu() {
        KeepAwakePanelController.shared.toggle(self)
    }

    var statusLine: String {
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

    /// Times worth offering: the next two whole hours, 5 and 6 PM if still ahead, and midnight.
    static func suggestedEndTimes(from now: Date, calendar: Calendar = .current) -> [Date] {
        var times: [Date] = []
        if let nextHour = calendar.nextDate(after: now, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) {
            times.append(nextHour)
            if let following = calendar.date(byAdding: .hour, value: 1, to: nextHour) { times.append(following) }
        }
        for hour in [17, 18] {
            if let date = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: now), date > now { times.append(date) }
        }
        if let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) { times.append(midnight) }
        return Array(Set(times)).filter { $0.timeIntervalSince(now) >= 10 * 60 }.sorted()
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

    /// tweaks://awake?minutes=60 | ?hours=2 | ?until=18:30 | ?app=com.adobe.ame.application.26
    /// | ?done=render|downloads|upload|copy (&display=1&power=1), tweaks://awake/stop,
    /// tweaks://awake/toggle, tweaks://awake/menu
    func handle(_ url: URL) {
        guard url.scheme == "tweaks", url.host() == "awake" else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        func flag(_ name: String) -> Bool? { value(name).map { $0 == "1" || $0 == "true" } }
        let display = flag("display")
        let power = flag("power")

        switch url.path() {
        case "/stop": stop(reason: "Stopped.")
        case "/menu": showMenu()
        case "/toggle": toggleDefault()
        case "/screenoff": sleepDisplayNow()
        case "/dark": sleepDisplayNow()
        case "/away": startAway()
        case "/screenon": startScreenOn()
        default:
            if let until = Self.until(minutes: value("minutes"), hours: value("hours"), time: value("until"), now: Date()) {
                start(until, keepsDisplayOn: display, onlyOnPower: power)
            } else if let job = value("done").flatMap(JobCondition.init(linkName:)) {
                start(.done(job), keepsDisplayOn: display, onlyOnPower: power)
            } else if let bundleID = value("app"),
                      let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                start(.appQuits(pid: app.processIdentifier, name: app.localizedName ?? bundleID, launched: app.launchDate), keepsDisplayOn: display, onlyOnPower: power)
            } else {
                start(.date(Date().addingTimeInterval(Self.defaultDuration)), keepsDisplayOn: display, onlyOnPower: power)
            }
        }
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
            let parts = time.split(separator: ":").compactMap { Int($0) }
            guard parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]),
                  var date = calendar.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: now)
            else { return nil }
            if date <= now { date = calendar.date(byAdding: .day, value: 1, to: date) ?? date }
            return .date(date)
        }
        return nil
    }
}

/// A Keep Awake choice that can be remembered in Recent.
enum Choice: Codable, Hashable, Sendable {
    case hours(Double)
    case indefinitely
    case app(bundleID: String, name: String)
    case done(JobCondition)

    var title: String {
        switch self {
        case let .hours(hours): hours == 1 ? "1 hour" : "\(hours.formatted()) hours"
        case .indefinitely: "Indefinitely"
        case let .app(_, name): "Until \(name) quits"
        case let .done(job): job.title
        }
    }

    @MainActor
    func until(now: Date) -> KeepAwake.Until? {
        switch self {
        case let .hours(hours): .date(now.addingTimeInterval(hours * 3600))
        case .indefinitely: .indefinitely
        case let .done(job): .done(job)
        case let .app(bundleID, name):
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
                .map { .appQuits(pid: $0.processIdentifier, name: name, launched: $0.launchDate) }
        }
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
