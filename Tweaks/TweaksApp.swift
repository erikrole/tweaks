import AppKit
import Carbon.HIToolbox
import FinderUtilitiesKit

@main
enum TweaksMain {
    static func main() {
        // The main thread is the main actor; NSApplication.delegate is weak.
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = AppDelegate()
            app.delegate = delegate
            withExtendedLifetime(delegate) {
                app.run()
            }
        }
    }
}

/// Runs in the background with no menu bar icon. Opening Tweaks again (from Finder,
/// Spotlight or Raycast) shows its settings window. AppKit only: SwiftUI stays unmapped
/// while Tweaks is idle.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    // The XCTest host returns before touching any user preference model, including
    // migrations performed by initializers.
    private lazy var settings = TweakSettings()
    private lazy var launchAtLogin = LaunchAtLoginController()
    private lazy var controller = TweakController()
    private var settingsWindow: SettingsWindowController?
    private var hasSettingsMenu = false
    /// False in a second copy that quits at once, so quitting it never builds a controller
    /// (which would undo the running copy's saved screen and keyboard levels).
    private var started = false

    /// Links that launched Tweaks arrive before `applicationDidFinishLaunching`; they wait here.
    private var pendingURLs: [URL] = []

    func applicationWillFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        installURLHandler()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        guard InstanceGuard.mayRun else {
            pendingURLs = []
            NSApp.terminate(nil)
            return
        }
        let firstLaunch = TweakSettings.prepareFirstLaunch(defaults: .standard)
        controller.settings = settings
        settings.onChange = { [weak self] tweak in
            self?.controller.apply(tweak)
            self?.settingsWindow?.sync()
        }
        controller.start()
        started = true
        controller.keepAwake.resumeSavedSession()
        // After resuming, so a launching tweaks://awake/stop wins over the saved session.
        let launchURLs = pendingURLs
        pendingURLs = []
        launchURLs.forEach(route)
        AppUpdate.busyReason = { [weak self] in self?.controller.updateBusyReason }
        AppUpdate.checkOnLaunch()

        if firstLaunch { showSettings() }
    }

    /// tweaks:// links, taken directly because there is no SwiftUI scene to claim them.
    private func installURLHandler() {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleURLEvent(_:withReply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL)
        )
    }

    @objc private func handleURLEvent(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: text) else { return }
        guard started else { return pendingURLs.append(url) }
        route(url)
    }

    enum Destination: Equatable {
        case reviewImages([URL]), reviewAudio([URL]), keepAwake
    }

    /// Both queued launch URLs and new events use the current permission.
    static func destination(for url: URL, settings: TweakSettings) -> Destination? {
        if let files = ImageActionRequest.files(from: url) { return .reviewImages(files) }
        if let files = OvercastUploadRequest.files(from: url) { return .reviewAudio(files) }
        guard url.scheme == "tweaks", url.host() == "awake", settings.isOn(.keepAwakeLinks) else { return nil }
        return .keepAwake
    }

    private func route(_ url: URL) {
        switch Self.destination(for: url, settings: settings) {
        case .reviewImages(let files): controller.imageActions.show(files)
        case .reviewAudio(let files): controller.overcastActions.show(files)
        case .keepAwake: controller.keepAwake.handle(url)
        case nil: break
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    @objc private func showSettings() {
        if !hasSettingsMenu {
            NSApp.mainMenu = SettingsMenus.make(target: self, settings: #selector(showSettings), quit: #selector(quitFromMenu), updates: #selector(checkForUpdates))
            hasSettingsMenu = true
        }
        if settingsWindow == nil {
            let window = SettingsWindowController(settings: settings, tweaks: controller, launchAtLogin: launchAtLogin)
            window.onClose = { [weak self] in
                self?.settingsWindow = nil
                NSApp.setActivationPolicy(.accessory)
            }
            settingsWindow = window
        }
        controller.refreshAccessibility()
        settingsWindow?.sync()
        // A normal app while the window is open: Dock icon, ⌘-Tab, its own menu bar.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        settingsWindow?.showWindow(nil)
    }

    @objc private func checkForUpdates() { AppUpdate.performMenuAction() }

    @objc private func quitFromMenu() {
        Self.reallyQuit = true
        NSApp.terminate(nil)
    }

    /// Closing Settings leaves background work running. Explicit Quit commands
    /// and the Quit Tweaks button use the guarded app termination path.
    /// Restore the display if Away had dimmed it.
    func applicationWillTerminate(_ notification: Notification) {
        guard started else { return }
        controller.stopMenuBarRules()
        // Keep the saved session so a reinstall, update or restart picks Away back up.
        controller.keepAwake.stop(forget: false)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard started else { return .terminateNow }
        let systemQuit = Self.isSystemQuit()
        if !systemQuit, AppUpdate.updater.isPreparingForApprovedQuit {
            Self.reallyQuit = false
            return .terminateCancel
        }
        if !systemQuit, controller.overcastActions.isUploading {
            Self.reallyQuit = false
            HUD.show("Wait for the Overcast upload to finish before quitting Tweaks.", symbol: "arrow.up.circle", duration: 4)
            return .terminateCancel
        }
        if !systemQuit, AppUpdate.updater.isAwaitingRelaunch, controller.updateBusyReason != nil {
            Self.reallyQuit = false
            return .terminateCancel
        }
        if !systemQuit, !Self.reallyQuit, !AppUpdate.updater.isAwaitingRelaunch, let window = settingsWindow?.window, window.isVisible {
            window.close()
            return .terminateCancel
        }
        // Logout, restart and shutdown must never be held up: Wi-Fi restore is attempted once
        // and the saved state finishes the job at the next launch.
        var replied = false
        let reply: @MainActor (Bool) -> Void = { restored in
            guard !replied else { return }
            replied = true
            if !restored && !systemQuit {
                Self.reallyQuit = false
                self.controller.apply(.preferEthernetForVPN)
                HUD.show("Restoring Wi-Fi; Tweaks will keep running", symbol: "wifi.exclamationmark", duration: 4)
            }
            let allowTerminate = restored || systemQuit
            if allowTerminate && !systemQuit &&
                UserDefaults.standard.bool(forKey: AppUpdate.installOnQuitKey) &&
                AppUpdate.updater.prepareForApprovedQuit(completion: { ready in
                    if !ready {
                        Self.reallyQuit = false
                        self.controller.apply(.preferEthernetForVPN)
                    }
                    sender.reply(toApplicationShouldTerminate: ready)
                }) {
                return
            }
            sender.reply(toApplicationShouldTerminate: allowTerminate)
        }
        controller.ethernetHandoff.prepareForTermination { restored in reply(restored) }
        // A handoff in progress can keep the network queue busy; don't wait on it forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.quitDeadline) {
            MainActor.assumeIsolated { reply(false) }
        }
        return .terminateLater
    }

    static let quitDeadline: TimeInterval = 8

    /// True when macOS is logging out, restarting or shutting down.
    static func isSystemQuit() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let reason = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue else { return false }
        return [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown]
            .map { OSType($0) }.contains(reason)
    }

    /// Set by the window's Quit button and by relaunch, which really mean quit.
    static var reallyQuit = false
}

/// Starts and stops each tweak to match its switch.
@MainActor
@Observable
final class TweakController {
    var settings: TweakSettings?
    private(set) var hasAccessibility = AX.isTrusted
    private(set) var runtimeStatuses: [Tweak: FeatureRuntime] = [:]
    private var recordedRuntime: [Tweak: FeatureRuntime] = [:]

    private let mute = MuteIndicator()
    private let menuBarRules = MenuBarRules()
    private let music = MusicLaunchBlocker()
    private let downloads: DownloadsWatcher
    private let dmg = DMGInstaller()
    private let shortcutBanners = ShortcutBannerDismisser()
    private let greenButton = GreenButtonFill()
    private let ejector = SleepEjector()
    let renderAwake = RenderKeepAwake()
    let linkCleaner: LinkCleaner
    let recentActions = RecentActions()
    let automationPause: AutomationPause
    private let quitter = LastWindowQuitter()
    private var keyboardRecoveryTimer: Timer?
    private let shareSleep: ShareSleepManager
    private let shareConnect = ShareAutoConnect()
    let ethernetHandoff = EthernetVPNHandoff()
    let vpnReminder: VPNReminder

    let windowLayouts: WindowLayouts
    let volumeLimits: DeviceVolumeLimits
    let safeEject = SafeEject()
    let imageActions = ImageActions()
    let overcastActions = OvercastActions()
    let duplicates = DuplicateReview()

    var updateBusyReason: String? {
        if dmg.activeOperations > 0 { return "Wait for the app installer to finish before updating Tweaks." }
        if downloads.isBusy { return "Wait for Downloads processing to finish before updating Tweaks." }
        if imageActions.isExporting { return "Wait for image exports to finish before updating Tweaks." }
        if overcastActions.isUploading { return "Wait for the Overcast upload to finish before updating Tweaks." }
        if safeEject.busy { return "Wait for drive ejection to finish before updating Tweaks." }
        if duplicates.busy { return "Wait for the duplicate download to move to the Trash before updating Tweaks." }
        return nil
    }

    let shortcuts: ShortcutStore
    @ObservationIgnored private var hotKeys: [ShortcutAction: HotKey] = [:]
    private(set) var shortcutErrors: [ShortcutAction: String] = [:]
    @ObservationIgnored var awakeTapOrHold: TapOrHold?
    let keepAwake: KeepAwake
    private var capsLockTimer: Timer?
    private var accessibilityTimer: Timer?

    init(defaults: UserDefaults = .standard, vpnReminder: VPNReminder = VPNReminder(),
         downloads: DownloadsWatcher = DownloadsWatcher(), pasteboard: NSPasteboard = .general) {
        self.vpnReminder = vpnReminder
        self.downloads = downloads
        keepAwake = KeepAwake(defaults: defaults)
        shareSleep = ShareSleepManager(defaults: defaults)
        windowLayouts = WindowLayouts(defaults: defaults)
        volumeLimits = DeviceVolumeLimits(defaults: defaults)
        shortcuts = ShortcutStore(defaults: defaults)
        linkCleaner = LinkCleaner(defaults: defaults, pasteboard: pasteboard)
        automationPause = AutomationPause(defaults: defaults)
        downloads.onStatus = { [weak self] status in
            for tweak in [Tweak.lowercaseExtensions, .calendarInvites, .unzipDownloads, .duplicateDownloads] {
                self?.updateRuntime(tweak, status: status, record: tweak == Self.pausableTweaks.first(where: { self?.settings?.isOn($0) == true }))
            }
        }
        shareConnect.onStatus = { [weak self] in self?.updateRuntime(.autoConnectShares, status: $0) }
        shareSleep.onStatus = { [weak self] in self?.updateRuntime(.unmountSharesBeforeSleep, status: $0) }
        ethernetHandoff.onStatus = { [weak self] in self?.updateRuntime(.preferEthernetForVPN, status: $0) }
        vpnReminder.onStatus = { [weak self] in self?.updateRuntime(.vpnReconnectReminder, status: $0) }
        keepAwake.onAction = { [weak self] in self?.recentActions.record($0) }
        keepAwake.extendHint = { [weak self] in
            guard let self else { return nil }
            return KeepAwake.extendHintLabel(switchOn: settings?.isOn(.keepAwakeHotKey) == true,
                                             shortcutLabel: shortcuts.shortcut(for: .keepAwake)?.label,
                                             registered: hotKeys[.keepAwake]?.registrationStatus == noErr && shortcutErrors[.keepAwake] == nil)
        }
        linkCleaner.onAction = { [weak self] in self?.recentActions.record($0) }
        volumeLimits.onAction = { [weak self] in self?.recentActions.record($0) }
        downloads.onAction = { [weak self] in self?.recentActions.record($0) }
        dmg.onAction = { [weak self] in self?.recentActions.record($0) }
        Notifier.onFailure = { [weak self] in self?.recentActions.record($0) }
        duplicates.onAction = { [weak self] in self?.recentActions.record($0) }
        imageActions.onAction = { [weak self] in self?.recentActions.record($0) }
        overcastActions.onAction = { [weak self] in self?.recentActions.record($0) }
        automationPause.onChange = { [weak self] in
            guard let self else { return }
            self.recentActions.record(self.automationPause.isPaused ? "Paused automatic file and link actions." : "Resumed automatic file and link actions.")
            Self.pausableTweaks.forEach(self.apply)
        }
    }

    func updateRuntime(_ tweak: Tweak, status: FeatureRuntime, record: Bool = true) {
        guard runtimeStatuses[tweak] != status else { return }
        runtimeStatuses[tweak] = status
        // Poll/check progress is visible, but never fills the action history.
        guard record, !status.quiet, settings?.isOn(tweak) == true || status.finishingRecovery,
              [.active, .ready, .waiting, .blocked].contains(status.phase),
              recordedRuntime[tweak] != status else { return }
        recordedRuntime[tweak] = status
        recentActions.record("\(tweak.title): \(status.text)")
    }

    func toggleAutomationPause() {
        if automationPause.isPaused { automationPause.resume() }
        else { automationPause.pause(for: 1800) }
    }

    static let pausableTweaks: [Tweak] = [.lowercaseExtensions, .calendarInvites, .unzipDownloads, .duplicateDownloads, .dmgInstaller, .cleanCopiedLinks]

    func shouldRun(_ tweak: Tweak) -> Bool {
        settings?.isOn(tweak) == true && !(automationPause.isPaused && Self.pausableTweaks.contains(tweak))
    }

    /// The menu bar rules currently switched on, as one set for `MenuBarRules.apply`.
    static func enabledMenuBarRules(_ isOn: (Tweak) -> Bool) -> Set<Tweak> {
        Set(Tweak.menuBarRules.filter(isOn))
    }

    /// Restores every menu bar item a rule hid; called once at quit.
    func stopMenuBarRules() {
        menuBarRules.stop()
    }

    func start() {
        shareSleep.recoverPending()
        ethernetHandoff.recoverPending()
        LegacyKeyboardBacklightRestore.recover()
        if LegacyKeyboardBacklightRestore.hasPendingRecovery {
            // A keyboard can reconnect without a wake or a display change.
            let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.recoverLegacyKeyboardBacklight() }
            }
            keyboardRecoveryTimer = timer
            timer.tolerance = 5
            RunLoop.main.add(timer, forMode: .common)
        }
        shortcuts.onChange = { [weak self] action in self?.register(action) }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recoverLegacyKeyboardBacklight()
                self?.didWake()
            }
        }
        Tweak.allCases.forEach(apply)
        register(.cleanLink)
        register(.toggleAutomationPause)
        // If any tweak needs Accessibility and it's missing, ask once at launch so the
        // system adds a fresh, correctly signed Tweaks entry to the list.
        if !AX.isTrusted, Tweak.allCases.contains(where: { $0.needsAccessibility && settings?.isOn($0) == true }) {
            AX.requestTrust()
        }
        refreshAccessibility()
        // Accessibility can be granted while Tweaks runs; pick it up without a relaunch.
        // macOS posts this when the Accessibility list changes. The timer is only a backup
        // while permission is still missing, so a trusted idle process doesn't wake for it.
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"), object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                MainActor.assumeIsolated { self?.refreshAccessibility() }
            }
        }
    }

    private func recoverLegacyKeyboardBacklight() {
        LegacyKeyboardBacklightRestore.recover()
        if !LegacyKeyboardBacklightRestore.hasPendingRecovery {
            keyboardRecoveryTimer?.invalidate()
            keyboardRecoveryTimer = nil
        }
    }

    /// Backup poll, only while Accessibility is still off.
    static let accessibilityInterval: TimeInterval = 30

    func refreshAccessibility() {
        let trusted = AX.isTrusted
        UserDefaults.standard.set(trusted, forKey: "accessibilityTrusted")
        if trusted != hasAccessibility {
            hasAccessibility = trusted
            Tweak.allCases.filter(\.needsAccessibility).forEach(apply)
        }
        armAccessibilityTimer()
    }

    private func armAccessibilityTimer() {
        if hasAccessibility || settings?.enabled.contains(where: \.needsAccessibility) != true {
            accessibilityTimer?.invalidate()
            accessibilityTimer = nil
            return
        }
        guard accessibilityTimer == nil else { return }
        let timer = Timer(timeInterval: Self.accessibilityInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAccessibility() }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        accessibilityTimer = timer
    }

    func apply(_ tweak: Tweak) {
        if tweak.needsAccessibility { armAccessibilityTimer() }
        let on = shouldRun(tweak)
        switch tweak {
        case .capsLockNoDelay:
            capsLockTimer?.invalidate()
            capsLockTimer = nil
            if on {
                applyCapsLock()
                // Reapply now and then: plugging in a keyboard resets it.
                let timer = Timer(timeInterval: CapsLockTweak.reapplyInterval, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.applyCapsLock() }
                }
                timer.tolerance = 60
                RunLoop.main.add(timer, forMode: .common)
                capsLockTimer = timer
            } else {
                restoreCapsLock()
            }
        case .wakeVolumeLimit:
            if !on { volumeLimits.cancelWakeWait() } // Applied in didWake.
        case .muteIcon:
            on ? mute.start() : mute.stop()
        case .menuBarBattery, .menuBarWiFi, .menuBarRefresh, .menuBarCutdown,
             .menuBarTimeMachine, .menuBarMonitor, .menuBarDisplays:
            // MenuBarRules owns every rule and always receives the full enabled set.
            menuBarRules.apply(Self.enabledMenuBarRules(shouldRun))
        case .lowercaseExtensions, .calendarInvites, .unzipDownloads, .duplicateDownloads:
            downloads.lowercaseExtensions = shouldRun(.lowercaseExtensions)
            downloads.openCalendarInvites = shouldRun(.calendarInvites)
            downloads.unzipArchives = shouldRun(.unzipDownloads)
            downloads.onDuplicate = { [weak self] match in self?.duplicates.add(match) }
            downloads.detectDuplicates = shouldRun(.duplicateDownloads)
            if tweak == .duplicateDownloads {
                if on { Notifier.requestPermission() }
                else if settings?.isOn(.duplicateDownloads) != true { duplicates.clear() }
            }
            let needed = downloads.lowercaseExtensions || downloads.openCalendarInvites || downloads.unzipArchives || downloads.detectDuplicates
            if needed, !downloads.isRunning { downloads.start() }
            if !needed { downloads.stop() }
        case .dmgInstaller:
            on ? dmg.start() : dmg.stop()
        case .windowLayouts:
            on && hasAccessibility ? windowLayouts.start() : windowLayouts.stop()
            register(.saveWindowLayout)
            register(.restoreWindowLayout)
        case .deviceVolumeLimits:
            on ? volumeLimits.start() : volumeLimits.stop()
        case .safeEjectHotKey:
            if on { Notifier.requestPermission() }
            register(.safeEject)
        case .blockMusicLaunch:
            on && hasAccessibility ? music.start() : music.stop()
        case .clearNotificationsHotKey:
            register(.clearNotifications)
        case .dismissShortcutNotifications:
            on && hasAccessibility ? shortcutBanners.start() : shortcutBanners.stop()
        case .greenButtonFills:
            greenButton.stop()
            if on && hasAccessibility { greenButton.start() }
        case .ejectBeforeSleep:
            if on { Notifier.requestPermission() }
            on ? ejector.start() : ejector.stop()
        case .awakeWhileRendering:
            on ? renderAwake.start() : renderAwake.stop()
        case .cleanCopiedLinks:
            on ? linkCleaner.start() : linkCleaner.stop()
        case .quitOnLastWindow:
            quitter.bundleIDs = Set(settings?.quitApps ?? [])
            if on && hasAccessibility {
                quitter.start()
                quitter.appsChanged()
            } else {
                quitter.stop()
            }
        case .preferEthernetForVPN:
            on ? ethernetHandoff.start() : ethernetHandoff.stop()
        case .vpnReconnectReminder:
            on ? vpnReminder.start() : vpnReminder.stop()
        case .unmountSharesBeforeSleep:
            on ? shareSleep.start() : shareSleep.stop()
        case .keepAwakeLinks: break // Checked when a URL arrives.
        case .keepAwakeHotKey:
            register(.keepAwake)
            register(.keepAwakePanel)
            register(.screenOff)
            // The switch owns the shortcuts only. A session, however it was started,
            // runs until it is stopped from the panel, Settings, a link or its own end.
        case .autoConnectShares:
            shareConnect.shares = (settings?.autoShares ?? []).compactMap(URL.init(string:))
            shareConnect.stop()
            if on { shareConnect.start() }
        }
    }

    /// (Re)registers one action's global shortcut from the store, if its tweak is on.
    func register(_ action: ShortcutAction) {
        if action == .keepAwake {
            awakeTapOrHold?.cancel()
            awakeTapOrHold = nil
        }
        hotKeys[action]?.unregister()
        hotKeys[action] = nil
        shortcutErrors[action] = nil
        let tweak: Tweak
        switch action {
        case .toggleAutomationPause:
            guard let shortcut = shortcuts.shortcut(for: action) else { return }
            hotKeys[action] = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) { [weak self] in self?.toggleAutomationPause() }
            shortcutErrors[action] = hotKeys[action].flatMap { HotKey.failureMessage(status: $0.registrationStatus) }
            return
        case .cleanLink:
            guard let shortcut = shortcuts.shortcut(for: action) else { return }
            hotKeys[action] = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) { [weak self] in self?.cleanLink() }
            shortcutErrors[action] = hotKeys[action].flatMap { HotKey.failureMessage(status: $0.registrationStatus) }
            return
        default: break
        }
        switch action {
        case .clearNotifications: tweak = .clearNotificationsHotKey
        case .saveWindowLayout, .restoreWindowLayout: tweak = .windowLayouts
        case .safeEject: tweak = .safeEjectHotKey
        default: tweak = .keepAwakeHotKey
        }
        guard settings?.isOn(tweak) == true, let shortcut = shortcuts.shortcut(for: action) else { return }
        switch action {
        case .keepAwake:
            let tapOrHold = TapOrHold(
                onTap: { [weak self] in self?.keepAwake.toggleDefault() },
                onHold: { [weak self] in self?.keepAwake.holdDefault() }
            )
            awakeTapOrHold = tapOrHold
            hotKeys[action] = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers,
                                     onPress: { tapOrHold.pressed() }, onRelease: { tapOrHold.released() })
        case .keepAwakePanel:
            hotKeys[action] = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) { [weak self] in self?.keepAwake.showMenu() }
        case .screenOff:
            hotKeys[action] = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) { [weak self] in self?.keepAwake.sleepDisplayNow() }
        case .saveWindowLayout:
            hotKeys[action] = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) { [weak self] in
                Task { await self?.windowLayouts.save() }
            }
        case .restoreWindowLayout:
            hotKeys[action] = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) { [weak self] in
                Task { await self?.windowLayouts.restore() }
            }
        case .safeEject:
            hotKeys[action] = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) { [weak self] in
                Task { await self?.safeEject.ejectIdleDrives(notify: true) }
            }
        case .clearNotifications:
            hotKeys[action] = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) { [weak self] in self?.clearNotifications() }
        case .cleanLink, .toggleAutomationPause: break // Registered above; manual actions work even while automatic cleaning is off.
        }
        if let hotKey = hotKeys[action] {
            shortcutErrors[action] = HotKey.failureMessage(status: hotKey.registrationStatus)
        }
    }

    func clearNotifications() {
        guard AX.isTrusted else {
            AX.requestTrust()
            return
        }
        NotificationCloser.closeAll()
    }

    private func didWake() {
        automationPause.expireIfNeeded()
        if settings?.isOn(.wakeVolumeLimit) == true {
            volumeLimits.applyWakeLimit(deviceLimitsEnabled: settings?.isOn(.deviceVolumeLimits) == true)
        }
        if settings?.isOn(.capsLockNoDelay) == true { applyCapsLock() }
        else if CapsLockTweak.hasPendingOriginals() { restoreCapsLock() }
    }

    func cleanLink() {
        _ = linkCleaner.cleanNow()
        HUD.show(linkCleaner.status, symbol: "link", duration: 3)
    }
}


/// Keeps a second copy from watching the same folders or claiming login-item and
/// privacy grants under a different signature (a build-folder copy next to the installed app).
enum InstanceGuard {
    static var mayRun: Bool {
        let me = ProcessInfo.processInfo.processIdentifier
        let id = Bundle.main.bundleIdentifier ?? "com.erole.Tweaks"
        if NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != me }) {
            return false
        }
        let installed = URL(filePath: "/Applications/Tweaks.app").resolvingSymlinksInPath()
        let current = Bundle.main.bundleURL.resolvingSymlinksInPath()
        if current.path != installed.path, FileManager.default.fileExists(atPath: installed.path) { return false }
        return true
    }
}
