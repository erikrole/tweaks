import AppKit
import IOKit.ps
import Network

/// Only the presentation of these Control Center modules is changed. Never
/// change a radio, route, display configuration or charging setting.
enum MenuBarModule: String, CaseIterable {
    case percentage = "BatteryShowPercentage", wifi = "WiFi", display = "Display"

    var rule: Tweak {
        switch self {
        case .percentage: .menuBarBattery
        case .wifi: .menuBarWiFi
        case .display: .menuBarDisplays
        }
    }

    // Current-host values verified with the native macOS 27 menu extras.
    func value(shown: Bool) -> NSNumber {
        switch self {
        case .percentage: NSNumber(value: shown)
        case .wifi: NSNumber(value: shown ? 2 : 8)
        case .display: NSNumber(value: shown ? 18 : 8)
        }
    }

    static func wifiInUse(connected: Bool, usesWiFi: Bool, usesWired: Bool,
                          ordered: [NWInterface.InterfaceType]) -> Bool {
        guard connected else { return false }
        if usesWiFi || usesWired { return usesWiFi }
        // A VPN can report only utun as the route. NWPath orders available
        // interfaces by preference. Ignore other tunnel interfaces.
        return ordered.first { $0 == .wifi || $0 == .wiredEthernet || $0 == .cellular } == .wifi
    }

    static func externalDisplay() -> Bool? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success, count > 0 else { return nil }
        return displays.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
    }
}

/// Save the original (including absent keys) before writing. Only undo a
/// value still owned by us. The journal also survives an unexpected exit.
struct MenuBarPreferences {
    var defaults = UserDefaults.standard
    var read: (String) -> NSNumber? = { key in
        CFPreferencesCopyValue(key as CFString, "com.apple.controlcenter" as CFString,
                               kCFPreferencesCurrentUser, kCFPreferencesCurrentHost) as? NSNumber
    }
    var write: (String, NSNumber?) -> Bool = { key, value in
        let domain = "com.apple.controlcenter" as CFString
        CFPreferencesSetValue(key as CFString, value, domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        return CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
    }

    func update(_ module: MenuBarModule, shown: Bool?) {
        let key = module.rawValue
        let journal = "menuBarRestore." + key
        let current = read(key)
        var saved = defaults.dictionary(forKey: journal)
        if let last = saved?["last"] as? NSNumber, last != current {
            saved = nil
            defaults.removeObject(forKey: journal)
        }
        guard let shown else {
            if let saved, write(key, saved["original"] as? NSNumber) {
                defaults.removeObject(forKey: journal)
            }
            return
        }
        let value = module.value(shown: shown)
        guard current != value else { return }
        var record = saved ?? [:]
        if saved == nil { record["original"] = current }
        record["last"] = value
        defaults.set(record, forKey: journal)
        if !write(key, value) {
            NSLog("Tweaks could not synchronize menu bar preference %@", key)
        }
    }
}

private func menuBarPowerChanged(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let bits = UInt(bitPattern: context)
    MainActor.assumeIsolated {
        guard let address = UnsafeMutableRawPointer(bitPattern: bits) else { return }
        Unmanaged<MenuBarRules>.fromOpaque(address).takeUnretainedValue().refreshPower()
    }
}

@MainActor
final class MenuBarRules: NSObject {
    private var enabled: Set<Tweak>?
    private let preferences = MenuBarPreferences()
    private var power: CFRunLoopSource?
    private var path: NWPathMonitor?
    private let backup = BackupMenuIndicator()

    func apply(_ rules: Set<Tweak>) {
        guard rules != enabled else { return }
        enabled = rules
        for module in MenuBarModule.allCases where !rules.contains(module.rule) {
            preferences.update(module, shown: nil)
        }
        if rules.contains(.menuBarBattery) {
            if power == nil, let source = IOPSNotificationCreateRunLoopSource(
                menuBarPowerChanged, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue() {
                power = source
                CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            }
            refreshPower()
        } else if let power {
            CFRunLoopSourceInvalidate(power)
            self.power = nil
        }
        if rules.contains(.menuBarWiFi) {
            startPath()
        } else {
            path?.cancel()
            path = nil
        }
        NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if rules.contains(.menuBarDisplays) {
            NotificationCenter.default.addObserver(self, selector: #selector(refreshDisplays),
                name: NSApplication.didChangeScreenParametersNotification, object: nil)
            refreshDisplays()
        }
        if rules.contains(.menuBarTimeMachine) { backup.start() } else { backup.stop() }
        // The three companion apps render their own state, even while Tweaks
        // isn't running. Send no settings over the distributed notification.
        UserDefaults.standard.synchronize()
        DistributedNotificationCenter.default().postNotificationName(
            .init("com.erole.Tweaks.menuBarRulesChanged"), object: nil, userInfo: nil, deliverImmediately: true)
    }

    func stop() {
        guard enabled != nil else { return }
        apply([])
        enabled = nil
    }

    fileprivate func refreshPower() {
        guard enabled?.contains(.menuBarBattery) == true, let battery = Battery.current() else { return }
        preferences.update(.percentage, shown: !battery.pluggedIn)
    }

    @objc private func refreshDisplays() {
        guard enabled?.contains(.menuBarDisplays) == true, let external = MenuBarModule.externalDisplay() else { return }
        preferences.update(.display, shown: external)
    }

    private func startPath() {
        guard path == nil else { return }
        let monitor = NWPathMonitor()
        path = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] route in
            let shown = MenuBarModule.wifiInUse(connected: route.status == .satisfied,
                usesWiFi: route.usesInterfaceType(.wifi), usesWired: route.usesInterfaceType(.wiredEthernet),
                ordered: route.availableInterfaces.map(\.type))
            Task { @MainActor in
                guard let self, let monitor, self.path === monitor else { return }
                self.preferences.update(.wifi, shown: shown)
            }
        }
        monitor.start(queue: DispatchQueue(label: "Tweaks.menuBar.path", qos: .utility))
    }
}
