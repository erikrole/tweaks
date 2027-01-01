import Foundation
import Observation

/// Every tweak and whether it's on. Existing profiles retain the defaults from earlier releases.
enum Tweak: String, CaseIterable, Identifiable, Sendable {
    case capsLockNoDelay
    case wakeVolumeLimit
    case muteIcon
    case lowercaseExtensions
    case calendarInvites
    case dmgInstaller
    case blockMusicLaunch
    case clearNotificationsHotKey
    case dismissShortcutNotifications
    case greenButtonFills
    case ejectBeforeSleep
    case awakeWhileRendering
    case cleanCopiedLinks
    case unzipDownloads
    case quitOnLastWindow
    case unmountSharesBeforeSleep
    case autoConnectShares
    case preferEthernetForVPN
    case vpnReconnectReminder
    case keepAwakeHotKey
    case keepAwakeLinks
    case windowLayouts
    case deviceVolumeLimits
    case safeEjectHotKey
    case duplicateDownloads
    case menuBarBattery
    case menuBarWiFi
    case menuBarRefresh
    case menuBarCutdown
    case menuBarTimeMachine
    case menuBarMonitor
    case menuBarDisplays

    var id: String { rawValue }

    var defaultEnabled: Bool {
        switch self {
        case .windowLayouts, .deviceVolumeLimits, .safeEjectHotKey, .duplicateDownloads, .preferEthernetForVPN,
             .vpnReconnectReminder, .menuBarBattery, .menuBarWiFi, .menuBarRefresh, .menuBarCutdown,
             .menuBarTimeMachine, .menuBarMonitor, .menuBarDisplays: false
        default: true
        }
    }

    var title: String {
        switch self {
        case .capsLockNoDelay: "Caps Lock with no delay"
        case .wakeVolumeLimit: "Apply the default maximum after waking"
        case .muteIcon: "Show a menu bar icon only when muted"
        case .lowercaseExtensions: "Lowercase file extensions in Downloads"
        case .calendarInvites: "Open downloaded calendar invites in Fantastical"
        case .dmgInstaller: "Install apps from downloaded disk images"
        case .blockMusicLaunch: "Stop the play key from opening Music"
        case .clearNotificationsHotKey: "Shortcut clears all notifications"
        case .dismissShortcutNotifications: "Dismiss \u{201C}Shortcut is running\u{201D} notifications"
        case .greenButtonFills: "Green window button fills the screen"
        case .ejectBeforeSleep: "Eject external drives before sleep"
        case .awakeWhileRendering: "Stay awake while rendering"
        case .cleanCopiedLinks: "Clean copied links"
        case .unzipDownloads: "Unzip downloaded .zip files"
        case .quitOnLastWindow: "Quit apps when their last window closes"
        case .unmountSharesBeforeSleep: "Disconnect network shares before sleep"
        case .autoConnectShares: "Keep work shares connected"
        case .preferEthernetForVPN: "Move GlobalProtect to Ethernet"
        case .vpnReconnectReminder: "Remind me to reconnect GlobalProtect"
        case .keepAwakeHotKey: "Keep Awake shortcuts"
        case .keepAwakeLinks: "Allow Keep Awake links"
        case .windowLayouts: "Restore saved window layouts"
        case .deviceVolumeLimits: "Enforce device limits on switch and volume changes"
        case .safeEjectHotKey: "Safe-eject shortcut"
        case .duplicateDownloads: "Review duplicate downloads"
        case .menuBarBattery: "Hide the battery percentage when plugged in"
        case .menuBarWiFi: "Show Wi-Fi only when it’s the active connection"
        case .menuBarRefresh: "Show Refresh only when updates are available"
        case .menuBarCutdown: "Show Cutdown only when decisions are pending"
        case .menuBarTimeMachine: "Show Time Machine only while backing up or after an error"
        case .menuBarMonitor: "Expand Monitor during heavy CPU or GPU use"
        case .menuBarDisplays: "Show Displays only when an external display is attached"
        }
    }

    var detail: String {
        switch self {
        case .capsLockNoDelay: "A normal tap toggles Caps Lock instantly instead of needing a short hold."
        case .wakeVolumeLimit: "Lowers loud output to the default maximum below. An enabled device limit can lower it further. Never raises volume or unmutes."
        case .muteIcon: "A speaker icon appears in the menu bar while sound is muted; click it to unmute."
        case .lowercaseExtensions: "Renames IMG_0001.JPG to IMG_0001.jpg as downloads land."
        case .calendarInvites: "Strips alarms, opens the invite in Fantastical, then moves the file to the Trash."
        case .dmgInstaller: "When a downloaded disk image with one app mounts, offers to copy it to Applications, eject and trash the image, then open the app. Apps that fail the Gatekeeper check, are older than the installed copy, come from a different developer or are a different app with the same name are not installed."
        case .blockMusicLaunch: "Quits Music when the play/pause key launches it. Opening Music yourself still works."
        case .clearNotificationsHotKey: "Closes every notification on screen. Set the keys under Shortcuts."
        case .dismissShortcutNotifications: "Closes the banner Shortcuts shows while a shortcut runs."
        case .greenButtonFills: "Click the green button to fill the screen without full-screen mode; click again to restore. Hold ⌥ for normal full screen."
        case .ejectBeforeSleep: "Tries to eject idle external drives before sleep. Drives in use, and every drive while a render engine is running, stay connected; you are told after waking which ones and why."
        case .awakeWhileRendering: "Keeps the Mac awake while After Effects, aerender, Media Encoder or Premiere is busy (half a core or more) or a render engine such as aerender is running, until two minutes after it stops. The display can still sleep."
        case .cleanCopiedLinks: "Removes tracking (utm_, fbclid, YouTube si=…) from plain copied links within a few seconds. Wait briefly before pasting."
        case .unzipDownloads: "Extracts new .zip downloads next to the archive, then moves the zip to the Trash."
        case .quitOnLastWindow: "For the apps listed below."
        case .unmountSharesBeforeSleep: "Unmounts NAS shares as the Mac sleeps so waking on another network doesn't stall, then reconnects them once the server is reachable. A share with an open file, and every share while a render engine is running, stays connected."
        case .keepAwakeHotKey: "Tap the Keep Awake shortcut to keep the screen on; hold it for Away (awake and unlocked, the screen dims when idle). Tap again to stop (in the last five minutes of a timed session a tap adds an hour); hold while Away to stop. Click the menu bar icon for the panel. Stops itself at 15% battery. Turning this off removes the shortcuts only; a running session continues until you stop it."
        case .keepAwakeLinks: "Allow tweaks://awake links from other apps and scripts to start or stop sessions, dim the display or keep this Mac awake and unlocked in Away mode."
        case .windowLayouts: "Save a layout for each monitor arrangement. Matching open windows return when that setup reconnects; closed and ambiguous windows stay untouched."
        case .deviceVolumeLimits: "Apply your chosen limits when changing output devices or raising the volume. Devices with hardware-only volume controls are left alone."
        case .safeEjectHotKey: "Set a shortcut to eject idle external drives. Drives in use stay connected, and the processes using them are listed below."
        case .duplicateDownloads: "Compare new downloads with existing files in Downloads. Duplicate copies are kept for review instead of being unzipped or imported. Empty files and links are skipped."
        case .autoConnectShares: "Reconnects the shares below after dock or VPN changes using your keychain. Leave passwords out of the address. Recovers verified stuck connection attempts when no network shares are mounted. VPN sign-in may still be needed."
        case .vpnReconnectReminder: "If you leave the wired network with GlobalProtect turned off, one notification reminds you to reconnect it. Tweaks never connects, disconnects or reroutes the VPN."
        case .menuBarBattery: "The battery percentage appears in the menu bar while the Mac runs on battery and hides on power."
        case .menuBarWiFi: "The Wi-Fi icon appears only while Wi-Fi is the active network route, such as when the Mac is undocked."
        case .menuBarRefresh: "Refresh's menu bar icon appears only while updates are waiting."
        case .menuBarCutdown: "Cutdown's menu bar icon appears only while decisions are waiting for you."
        case .menuBarTimeMachine: "The Time Machine icon appears while a backup runs or after one fails."
        case .menuBarMonitor: "Monitor shows CPU and GPU after 15 seconds at 75% or higher. It returns to the icon after 30 seconds below 50%."
        case .menuBarDisplays: "The Displays icon appears only while an external display is connected."
        case .preferEthernetForVPN: "Moves a Wi-Fi-bound GlobalProtect connection to usable wired Ethernet, such as a USB or Thunderbolt dock. Wi-Fi briefly reconnects and stays available afterward. VPN sign-in rules still apply."
        }
    }

    /// Opt-in menu bar visibility rules applied together by `MenuBarRules`.
    static let menuBarRules: [Tweak] = [
        .menuBarBattery, .menuBarWiFi, .menuBarRefresh, .menuBarCutdown,
        .menuBarTimeMachine, .menuBarMonitor, .menuBarDisplays,
    ]

    /// Tweaks that need Accessibility permission to read or click other apps' windows.
    var needsAccessibility: Bool {
        switch self {
        case .clearNotificationsHotKey, .dismissShortcutNotifications, .greenButtonFills, .blockMusicLaunch, .quitOnLastWindow, .windowLayouts: true
        default: false
        }
    }
}

@MainActor
@Observable
final class TweakSettings {
    private(set) var enabled: Set<Tweak>
    private let defaults: UserDefaults

    /// Called with the tweak whose switch changed.
    var onChange: ((Tweak) -> Void)?

    static let shareURLsKey = "autoConnectShareURLs"

    /// Run before either lazy preference model is created. Older installs rely on
    /// implicit on values, so changing their fallback would disable saved workflows.
    static func prepareFirstLaunch(defaults: UserDefaults) -> Bool {
        guard defaults.object(forKey: "hasLaunched") == nil else { return false }
        for tweak in Tweak.allCases where defaults.object(forKey: tweak.rawValue) == nil {
            defaults.set(false, forKey: tweak.rawValue)
        }
        if defaults.object(forKey: shareURLsKey) == nil,
           defaults.stringArray(forKey: Tweak.autoConnectShares.rawValue) == nil {
            defaults.set([String](), forKey: shareURLsKey)
        }
        ShortcutStore.prepareFirstLaunch(defaults: defaults)
        defaults.set(true, forKey: "hasLaunched")
        return true
    }

    init(defaults: UserDefaults = .standard,
         mountedShares: () -> [String] = { NetworkShares.mounted().map(\.serverURL.absoluteString) }) {
        self.defaults = defaults
        // Older releases stored both the switch and the URLs under one key. An
        // array meant the default (enabled); a Boolean is explicit user intent.
        let legacyShares = defaults.stringArray(forKey: Tweak.autoConnectShares.rawValue)
        let shareURLs = defaults.stringArray(forKey: Self.shareURLsKey) ?? legacyShares ?? mountedShares()
        autoShares = shareURLs
        defaults.set(shareURLs, forKey: Self.shareURLsKey)
        if legacyShares != nil {
            defaults.set(true, forKey: Tweak.autoConnectShares.rawValue)
        }
        var enabled: Set<Tweak> = []
        for tweak in Tweak.allCases where defaults.object(forKey: tweak.rawValue) as? Bool ?? tweak.defaultEnabled {
            enabled.insert(tweak)
        }
        self.enabled = enabled
        quitApps = defaults.stringArray(forKey: "quitOnLastWindowApps") ?? Self.defaultQuitApps
    }

    func isOn(_ tweak: Tweak) -> Bool { enabled.contains(tweak) }

    /// Apps quit when their last window closes.
    private(set) var quitApps: [String] = []

    static let defaultQuitApps = ["com.apple.Preview", "com.apple.TextEdit"]

    /// Network shares kept connected; new profiles start empty.
    private(set) var autoShares: [String] = []

    func setAutoShares(_ urls: [String]) {
        autoShares = urls
        defaults.set(urls, forKey: Self.shareURLsKey)
        onChange?(.autoConnectShares)
    }

    func setQuitApps(_ bundleIDs: [String]) {
        quitApps = bundleIDs
        defaults.set(bundleIDs, forKey: "quitOnLastWindowApps")
        onChange?(.quitOnLastWindow)
    }

    func set(_ tweak: Tweak, on: Bool) {
        guard on != isOn(tweak) else { return }
        if on { enabled.insert(tweak) } else { enabled.remove(tweak) }
        defaults.set(on, forKey: tweak.rawValue)
        onChange?(tweak)
    }
}
