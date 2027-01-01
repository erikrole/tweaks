import AppKit
import SystemConfiguration

/// Reminds you once to reconnect GlobalProtect when you leave the dock with it turned off.
/// It only watches; it never connects, disconnects or reroutes the VPN.
struct VPNReminderState: Equatable, Sendable {
    /// Docked on wired Ethernet with the VPN off at some point since the last reminder.
    private(set) var dockedWithoutVPN = false

    /// Feed each network snapshot; true means remind now.
    mutating func update(wired: Bool, vpnUp: Bool) -> Bool {
        if vpnUp { dockedWithoutVPN = false; return false }
        if wired { dockedWithoutVPN = true; return false }
        guard dockedWithoutVPN else { return false }
        dockedWithoutVPN = false
        return true
    }
}

/// Why the reminder isn't watching. The text is shown in Settings.
enum VPNReminderFailure: Equatable, Sendable, CaseIterable {
    case notInstalled, session, notificationKeys, queue

    var status: FeatureRuntime {
        switch self {
        case .notInstalled:
            .init(phase: .blocked, message: "GlobalProtect isn't in Applications. Install it to use this reminder.")
        case .session, .notificationKeys, .queue:
            .init(phase: .blocked, message: "Couldn't watch for network changes, so no reminder will appear. Trying again every minute.")
        }
    }

    var retryDelay: TimeInterval { self == .notInstalled ? 300 : 60 }
}

/// The system calls behind the reminder. Tests replace all of them.
@MainActor
struct VPNReminderSystem {
    struct Store {
        let watchKeys: () -> Bool
        let setQueue: (DispatchQueue?) -> Bool
        let snapshot: () -> (wired: Bool, vpnUp: Bool)?
    }

    var installed: () -> Bool
    var createStore: (ShareConnectivityContext) -> Store?
    var requestPermission: () -> Void
    var remind: () -> Void
    var schedule: (TimeInterval, DispatchWorkItem) -> Void

    static let live = VPNReminderSystem(
        installed: { FileManager.default.fileExists(atPath: VPNReminder.globalProtect) },
        createStore: { owner in
            var context = owner.makeContext()
            let created = withExtendedLifetime(owner) {
                SCDynamicStoreCreate(nil, "Tweaks.vpn-reminder" as CFString, shareConnectivityNotify, &context)
            }
            guard let store = created else { return nil }
            return Store(watchKeys: {
                SCDynamicStoreSetNotificationKeys(store, ["State:/Network/Global/IPv4"] as CFArray,
                    ["State:/Network/Interface/en[0-9]+/Link", "State:/Network/Service/.*/IPv4"] as CFArray)
            }, setQueue: { SCDynamicStoreSetDispatchQueue(store, $0) }, snapshot: {
                guard let wired = VPNReminder.wiredActive(store) else { return nil }
                let vpnUp = SCDynamicStoreCopyValue(store, "State:/Network/Service/gpd.pan/IPv4" as CFString) != nil
                return (wired, vpnUp)
            })
        },
        requestPermission: { Notifier.requestPermission() },
        remind: {
            Notifier.post(title: "Reconnect GlobalProtect", body: "You left the wired network with the VPN off.")
            HUD.show("Reconnect GlobalProtect", symbol: "lock.shield", duration: 4)
        },
        schedule: { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) })
}

@MainActor
final class VPNReminder {
    private let system: VPNReminderSystem
    var onStatus: ((FeatureRuntime) -> Void)?
    private var store: VPNReminderSystem.Store?
    private var state = VPNReminderState()
    /// The settling check while watching, or the next attempt while not.
    private var pending: DispatchWorkItem?
    private var generation: UInt64 = 0
    nonisolated static let globalProtect = "/Applications/GlobalProtect.app"
    static let ready = FeatureRuntime(phase: .ready, message: "Watching for undocking with the VPN off.")

    init(system: VPNReminderSystem = .live) { self.system = system }

    /// Does nothing while already watching; otherwise tries now, replacing any scheduled retry.
    func start() {
        guard store == nil else { return }
        generation &+= 1
        pending?.cancel(); pending = nil
        if let failure = subscribe(session: generation) {
            after(failure.retryDelay) { $0.start() }
            onStatus?(failure.status)
            return
        }
        system.requestPermission()
        evaluate()
    }

    /// Keeps the store only once every step has worked, so a half-made one is never watched.
    private func subscribe(session: UInt64) -> VPNReminderFailure? {
        guard system.installed() else { return .notInstalled }
        let owner = ShareConnectivityContext { [weak self] in
            guard let self, self.generation == session, self.store != nil else { return }
            self.changed()
        }
        guard let created = system.createStore(owner) else { return .session }
        guard created.watchKeys() else { return .notificationKeys }
        guard created.setQueue(.main) else {
            _ = created.setQueue(nil)
            return .queue
        }
        store = created
        return nil
    }

    func stop() {
        generation &+= 1
        pending?.cancel(); pending = nil
        if let store { _ = store.setQueue(nil) }
        store = nil
        state = VPNReminderState()
    }

    /// Undocking sends a burst of changes; look once things settle.
    private func changed() {
        after(8) { $0.evaluate() }
    }

    private func after(_ delay: TimeInterval, _ action: @escaping @MainActor (VPNReminder) -> Void) {
        pending?.cancel()
        let session = generation
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == session else { return }
                action(self)
            }
        }
        pending = work
        system.schedule(delay, work)
    }

    private func evaluate() {
        guard let store else { return }
        // A failed preferences read is not an undock event.
        guard let now = store.snapshot() else {
            after(60) { $0.evaluate() }
            onStatus?(.init(phase: .waiting, message: "Couldn’t read the network configuration. Trying again in a minute.", quiet: true))
            return
        }
        onStatus?(Self.ready)
        if state.update(wired: now.wired, vpnUp: now.vpnUp) { system.remind() }
    }

    /// A wired Ethernet service (not phone tethering) with an address and a router.
    fileprivate static func wiredActive(_ store: SCDynamicStore) -> Bool? {
        guard let prefs = SCPreferencesCreate(nil, "Tweaks.vpn-reminder" as CFString, nil),
              let services = SCNetworkServiceCopyAll(prefs) as? [SCNetworkService] else { return nil }
        return services.contains { service in
            guard SCNetworkServiceGetEnabled(service), let interface = SCNetworkServiceGetInterface(service),
                  let type = SCNetworkInterfaceGetInterfaceType(interface) as String?,
                  let name = SCNetworkInterfaceGetBSDName(interface) as String?,
                  EthernetHandoffPolicy.isWired(type: type, name: name,
                                                displayName: SCNetworkInterfaceGetLocalizedDisplayName(interface) as String? ?? ""),
                  let id = SCNetworkServiceGetServiceID(service) as String?,
                  let link = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(name)/Link" as CFString) as? [String: Any],
                  link["Active"] as? Bool == true,
                  let ip = SCDynamicStoreCopyValue(store, "State:/Network/Service/\(id)/IPv4" as CFString) as? [String: Any],
                  ip["Router"] as? String != nil else { return false }
            return true
        }
    }
}
