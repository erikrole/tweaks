import AppKit
import Foundation
import IOKit.pwr_mgt
import Observation
import UserNotifications

// MARK: - Eject drives before sleep

/// Ejects external drives as the Mac goes to sleep, so closing the lid with media
/// drives attached doesn't end in "Disk Not Ejected Properly". It runs the same checks
/// as the manual safe eject, and whatever stayed connected is reported after wake.
@MainActor
final class SleepEjector {
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var outcomes: [SafeEjectEngine.Outcome] = []
    private let backend: SafeEjectEngine.Backend

    init(backend: SafeEjectEngine.Backend = SafeEjectEngine.live) { self.backend = backend }

    func start() {
        guard sleepObserver == nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        sleepObserver = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.ejectAll() }
        }
        wakeObserver = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reportFailures() }
        }
    }

    func stop() {
        let center = NSWorkspace.shared.notificationCenter
        if let sleepObserver { center.removeObserver(sleepObserver) }
        if let wakeObserver { center.removeObserver(wakeObserver) }
        sleepObserver = nil
        wakeObserver = nil
    }

    /// Local, ejectable, non-internal volumes. Only decides whether a failed inventory
    /// is worth a notice; ejecting always goes through `SafeEjectEngine`.
    static func externalDrives() -> [URL] {
        let keys: [URLResourceKey] = [.volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsInternalKey, .volumeIsLocalKey, .volumeIsRootFileSystemKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.filter { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return false }
            return shouldEject(isLocal: values.volumeIsLocal, isRoot: values.volumeIsRootFileSystem,
                               isInternal: values.volumeIsInternal, isEjectable: values.volumeIsEjectable,
                               isRemovable: values.volumeIsRemovable)
        }
    }

    static func shouldEject(isLocal: Bool?, isRoot: Bool?, isInternal: Bool?, isEjectable: Bool?, isRemovable: Bool?) -> Bool {
        isLocal == true && isRoot != true && isInternal != true && (isEjectable == true || isRemovable == true)
    }

    /// Drives the engine could not map are never ejected by a looser rule: an unknown
    /// layout can hide a busy sibling volume.
    func ejectAll() {
        outcomes = SafeEjectEngine.outcomes(backend)
    }

    /// What to say after wake, or nil when nothing eligible stayed connected.
    static func wakeNotice(for outcomes: [SafeEjectEngine.Outcome], externalDrivesMounted: () -> Bool) -> (title: String, body: String)? {
        let kept = outcomes.filter { outcome in
            switch outcome.kind {
            case .ejected, .noDrives: false
            case .kept: true
            // Without an inventory there may be nothing to eject; stay quiet unless a drive is there.
            case .uninspected: externalDrivesMounted()
            }
        }
        guard !kept.isEmpty else { return nil }
        return ("External drives stayed connected through sleep",
                kept.map(\.message).joined(separator: "\n") + "\nEject them before unplugging.")
    }

    private func reportFailures() {
        defer { outcomes = [] }
        guard let notice = Self.wakeNotice(for: outcomes, externalDrivesMounted: { !Self.externalDrives().isEmpty }) else { return }
        Notifier.post(title: notice.title, body: notice.body)
    }
}

// MARK: - Stay awake while rendering

/// Keeps the Mac (not the display) awake while After Effects, aerender, Media Encoder or
/// Premiere is busy, so an overnight render isn't cut short by idle sleep. "Busy" means
/// using at least half a core; the hold is released two minutes after the work stops.
@MainActor
@Observable
final class RenderKeepAwake {
    struct Renderer: Sendable {
        let name: String
        let matches: @Sendable (String) -> Bool
    }

    nonisolated static let renderers: [Renderer] = [
        // aerender first: it lives in the After Effects folder but isn't inside the app.
        Renderer(name: "aerender") { $0.hasSuffix("/aerender") },
        Renderer(name: "After Effects") { $0.contains("/Adobe After Effects") && $0.contains(".app/") && !$0.contains("Helper") },
        Renderer(name: "Media Encoder") { $0.contains("/Adobe Media Encoder") && !$0.contains("Helper") },
        Renderer(name: "Premiere Pro") { $0.contains("/Adobe Premiere Pro") && !$0.contains("Helper") },
    ]

    nonisolated static let busyCores = 0.5
    static let releaseAfter: TimeInterval = 120
    /// While nothing is rendering. Launch notifications cover an app starting in between.
    static let idleInterval: TimeInterval = 45
    static let busyInterval: TimeInterval = 15

    private var timer: Timer?
    private var timerInterval: TimeInterval?
    private var launchObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?
    private var sampler = CPUSampler()
    private var assertion: IOPMAssertionID = 0
    private var lastBusy: Date?
    private(set) var holdingFor: String?

    func start() {
        guard launchObserver == nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        launchObserver = center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        terminateObserver = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        schedule(idle: true)
        check()
    }

    func stop() {
        let center = NSWorkspace.shared.notificationCenter
        if let launchObserver { center.removeObserver(launchObserver) }
        if let terminateObserver { center.removeObserver(terminateObserver) }
        launchObserver = nil
        terminateObserver = nil
        timer?.invalidate()
        timer = nil
        timerInterval = nil
        release()
    }

    private func schedule(idle: Bool) {
        let interval = idle ? Self.idleInterval : Self.busyInterval
        guard timerInterval != interval else { return }
        timer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        timer.tolerance = idle ? 15 : 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        timerInterval = interval
    }

    private func check() {
        let busy = Self.sampleBusyRenderer(using: &sampler)
        let now = Date()
        // Same floor as Keep Awake: a render never drains a forgotten laptop flat.
        if let battery = Battery.current(), !battery.pluggedIn, battery.percent <= KeepAwake.batteryFloor {
            if assertion != 0 { HUD.show("Battery low · render no longer keeps the Mac awake", symbol: "battery.25") }
            release()
            lastBusy = nil
            schedule(idle: busy == nil)
            return
        }
        if let busy {
            lastBusy = now
            hold(for: busy)
        } else if let lastBusy, now.timeIntervalSince(lastBusy) >= Self.releaseAfter {
            release()
            self.lastBusy = nil
        }
        schedule(idle: busy == nil && self.lastBusy == nil)
    }

    nonisolated static func sampleBusyRenderer(using sampler: inout CPUSampler) -> String? {
        let usage = sampler.sample()
        // aerender waiting on footage from the NAS can sit near 0% CPU; it still counts.
        return busyRenderer(in: usage) ?? (sampler.hasRenderProcess ? "aerender" : nil)
    }

    /// The first renderer using at least `busyCores`, from per-executable CPU in percent.
    nonisolated static func busyRenderer(in usage: [String: Double]) -> String? {
        for renderer in renderers {
            let cpu = usage.filter { renderer.matches($0.key) }.values.reduce(0, +)
            if cpu >= busyCores * 100 { return renderer.name }
        }
        return nil
    }

    private func hold(for name: String) {
        guard assertion == 0 else {
            holdingFor = name
            return
        }
        let reason = "Rendering in \(name)" as CFString
        if IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString,
                                       IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &assertion) == kIOReturnSuccess {
            holdingFor = name
        } else {
            assertion = 0
        }
    }

    private func release() {
        if assertion != 0 { IOPMAssertionRelease(assertion) }
        assertion = 0
        holdingFor = nil
    }
}

/// Samples only render-related executables. The same process enumeration also detects
/// idle render engines, so each render poll needs one scan instead of two.
struct CPUSampler {
    struct Reading {
        let pid: pid_t
        let path: String
        let ticks: UInt64?
        let startedAt: UInt64
    }

    private let readProcesses: () -> [Reading]
    private let clock: () -> UInt64
    private var previous: [pid_t: Reading] = [:]
    private var previousAt: UInt64 = 0
    private(set) var hasRenderProcess = false

    init(readProcesses: @escaping () -> [Reading] = Self.readRenderProcesses,
         clock: @escaping () -> UInt64 = mach_absolute_time) {
        self.readProcesses = readProcesses
        self.clock = clock
    }

    mutating func sample() -> [String: Double] {
        let now = clock()
        let elapsed = previousAt == 0 || now < previousAt ? 0 : now - previousAt
        var current: [pid_t: Reading] = [:]
        var usage: [String: Double] = [:]
        hasRenderProcess = false
        for reading in readProcesses() {
            if RenderProcesses.isRenderer(reading.path) { hasRenderProcess = true }
            guard let ticks = reading.ticks else { continue }
            current[reading.pid] = reading
            guard elapsed > 0, let before = previous[reading.pid],
                  before.startedAt == reading.startedAt, before.path == reading.path,
                  let previousTicks = before.ticks, ticks >= previousTicks else { continue }
            // rusage times share mach_absolute_time's units, so the ratio needs no conversion.
            usage[reading.path, default: 0] += Double(ticks - previousTicks) / Double(elapsed) * 100
        }
        previous = current
        previousAt = now
        return usage
    }

    static func shouldMeasure(_ path: String) -> Bool {
        RenderKeepAwake.renderers.contains { $0.matches(path) } || RenderProcesses.isRenderer(path)
    }

    /// Must stay a superset of `shouldMeasure`: every renderer path contains one of these fragments.
    static func mightBeRenderer(_ path: UnsafePointer<CChar>) -> Bool {
        strstr(path, "/Adobe") != nil || strstr(path, "/aerender") != nil
    }

    private static func readRenderProcesses() -> [Reading] {
        var pids = [pid_t](repeating: 0, count: 8192)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        var readings: [Reading] = []
        for pid in pids.prefix(max(0, count)) where pid > 0 {
            let length = proc_pidpath(pid, &path, UInt32(path.count))
            guard length > 0 else { continue }
            // All supported renderer names contain one of these ASCII fragments.
            // Check the reusable C buffer first: ordinary processes need neither a
            // Swift path allocation nor four Unicode substring searches.
            guard path.withUnsafeBufferPointer({ mightBeRenderer($0.baseAddress!) }) else { continue }
            let executable = path.withUnsafeBytes {
                String(decoding: $0.prefix(Int(length)).prefix { $0 != 0 }, as: UTF8.self)
            }
            guard shouldMeasure(executable) else { continue }
            var info = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            // Presence still counts when the CPU read fails: never treat a waiting or
            // unreadable aerender as finished work merely because it used no CPU.
            readings.append(Reading(pid: pid, path: executable,
                                    ticks: status == 0 ? info.ri_user_time + info.ri_system_time : nil,
                                    startedAt: info.ri_proc_start_abstime))
        }
        return readings
    }
}

// MARK: - Clean copied links

/// Strips tracking parameters from links as you copy them. Only touches the clipboard
/// when it holds nothing but a single http(s) link, and never touches concealed items
/// from password managers.
@MainActor
@Observable
final class LinkCleaner {
    /// Clipboard checks wake the process. Two seconds is soon enough for a paste, and the
    /// tolerance lets the system coalesce the wakeup.
    static let pollInterval: TimeInterval = 2

    private var timer: Timer?
    private var lastChangeCount: Int
    private let pasteboard: NSPasteboard
    private let defaults: UserDefaults
    private let writeItems: (NSPasteboard, [NSPasteboardItem]) -> Bool
    private(set) var excludedHosts: [String]
    private(set) var status = "Clean a single copied link now, or restore the last cleaned link."
    var onAction: ((String) -> Void)?
    private var originalItems: [[NSPasteboard.PasteboardType: Data]]?
    private var cleanedChangeCount: Int?

    var canRestore: Bool { originalItems != nil && cleanedChangeCount == pasteboard.changeCount }

    init(defaults: UserDefaults = .standard, pasteboard: NSPasteboard = .general,
         writeItems: @escaping (NSPasteboard, [NSPasteboardItem]) -> Bool = { $0.writeObjects($1) }) {
        self.defaults = defaults
        self.pasteboard = pasteboard
        self.writeItems = writeItems
        lastChangeCount = pasteboard.changeCount
        excludedHosts = defaults.stringArray(forKey: "linkCleanerExcludedHosts") ?? []
    }

    func setExcludedHosts(_ text: String) {
        excludedHosts = Array(Set(text.components(separatedBy: CharacterSet(charactersIn: ", \n\t"))
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() }
            .filter { !$0.isEmpty && !$0.contains(where: { "/:?@#".contains($0) }) })).sorted()
        defaults.set(excludedHosts, forKey: "linkCleanerExcludedHosts")
    }

    func isExcluded(_ host: String) -> Bool {
        excludedHosts.contains { host.lowercased() == $0.lowercased() || host.lowercased().hasSuffix("." + $0.lowercased()) }
    }

    static let trackingParameters: Set<String> = [
        "fbclid", "gclid", "gclsrc", "dclid", "gbraid", "wbraid", "msclkid", "yclid", "twclid", "ttclid",
        "mc_cid", "mc_eid", "igshid", "igsh", "_hsenc", "_hsmi", "__hssc", "__hstc", "__hsfp", "hsctatracking",
        "vero_id", "vero_conv", "mkt_tok", "oly_anon_id", "oly_enc_id", "rb_clickid", "s_cid", "ref_src", "ref_url",
    ]
    /// Parameters that only mean tracking on particular sites.
    static let siteParameters: [String: Set<String>] = [
        "x.com": ["s", "t"], "twitter.com": ["s", "t"],
        "instagram.com": ["utm_source", "img_index"],
        "linkedin.com": ["trackingId", "refId", "lipi", "midToken", "midSig", "trk"],
        "amazon.com": ["ref_", "pf_rd_r", "pf_rd_p", "pd_rd_r", "pd_rd_w", "pd_rd_wg", "content-id", "psc"],
        "youtube.com": ["si", "feature", "pp"], "youtu.be": ["si", "feature"],
        "spotify.com": ["si"],
    ]
    /// Parameters kept even though they look like tracking, because the page needs them.
    static let keepOnSites: [String: Set<String>] = [
        "youtube.com": ["t", "v", "list", "index"], "youtu.be": ["t"],
    ]

    func start() {
        guard timer == nil else { return }
        lastChangeCount = pasteboard.changeCount
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        timer.tolerance = 0.75
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func check() {
        guard pasteboard.changeCount != lastChangeCount else { return }
        lastChangeCount = pasteboard.changeCount
        refreshClipboardState()
        _ = cleanNow(automatic: true)
    }

    func refreshClipboardState() {
        if originalItems != nil, cleanedChangeCount != pasteboard.changeCount {
            originalItems = nil
            cleanedChangeCount = nil
            status = "The clipboard changed. Its newer contents were left alone."
        }
    }

    /// Manual and automatic cleaning share the same protected-item and race guards.
    @discardableResult
    func cleanNow(automatic: Bool = false) -> Bool {
        refreshClipboardState()
        let observed = pasteboard.changeCount
        let types = Set(pasteboard.types ?? [])
        // Only a single plain link: never rich text, files, several items, password
        // manager secrets or a clipboard manager's own temporary writes.
        let skip: Set<NSPasteboard.PasteboardType> = [
            .init("org.nspasteboard.ConcealedType"), .init("org.nspasteboard.TransientType"),
            .fileURL, .rtf, .html, .init("public.rtf"), .init("public.html"),
        ]
        guard pasteboard.pasteboardItems?.count == 1, types.isDisjoint(with: skip),
              let text = pasteboard.string(forType: .string), Self.clean(text) != nil else {
            if !automatic { status = "Copy one plain http or https link first. Protected and rich clipboard items are left alone." }
            return false
        }
        if let host = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines))?.host, isExcluded(host) {
            if !automatic { status = "This site is excluded. The copied link is unchanged." }
            return false
        }
        guard let cleaned = Self.replacement(for: text) else {
            if !automatic { status = "This link has no tracking parameters to remove." }
            return false
        }
        let original = pasteboard.pasteboardItems?.map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in item.data(forType: type).map { (type, $0) } })
        }
        guard pasteboard.changeCount == observed else { return false }
        let item = NSPasteboardItem()
        item.setString(cleaned, forType: .string)
        item.setString(cleaned, forType: .URL)
        // Lets clipboard managers know this rewrite isn't a new copy.
        item.setString("", forType: .init("org.nspasteboard.AutoGeneratedType"))
        let owned = pasteboard.clearContents()
        guard pasteboard.changeCount == owned, writeItems(pasteboard, [item]), pasteboard.changeCount == owned else {
            originalItems = nil
            cleanedChangeCount = nil
            // Clearing emptied the clipboard. If nothing newer arrived, the copy must not be lost.
            let putBack = pasteboard.changeCount == owned && original.map { writeItems(pasteboard, Self.items(from: $0)) } == true
            // The put-back copy is the one already judged; don't retry it every poll.
            if putBack { lastChangeCount = owned }
            status = putBack ? "macOS couldn't write the cleaned link. The copied link is unchanged."
                             : "Clipboard ownership changed or macOS couldn't write the link. Restore is unavailable."
            return false
        }
        lastChangeCount = owned
        originalItems = original
        cleanedChangeCount = lastChangeCount
        status = "Copied the cleaned link. Restore Original is available until the clipboard changes."
        onAction?(automatic ? "Automatically cleaned a copied link." : "Cleaned a copied link.")
        return true
    }

    @discardableResult
    func restoreOriginal() -> Bool {
        guard canRestore, let originalItems else {
            self.originalItems = nil
            cleanedChangeCount = nil
            status = "The clipboard changed. Its newer contents were left alone."
            return false
        }
        let items = Self.items(from: originalItems)
        // Building pasteboard items can request data; check ownership once more.
        guard canRestore else { return false }
        let cleaned = pasteboard.string(forType: .string)
        let owned = pasteboard.clearContents()
        let written = pasteboard.changeCount == owned && writeItems(pasteboard, items) && pasteboard.changeCount == owned
        lastChangeCount = owned
        if written {
            self.originalItems = nil
            cleanedChangeCount = nil
            status = "Restored the original copied link."
            onAction?("Restored the original copied link.")
            return true
        }
        // Clearing emptied the clipboard. If nothing newer arrived, put the cleaned link
        // back and keep the original for another try.
        if pasteboard.changeCount == owned, let cleaned {
            let item = NSPasteboardItem()
            item.setString(cleaned, forType: .string)
            item.setString(cleaned, forType: .URL)
            item.setString("", forType: .init("org.nspasteboard.AutoGeneratedType"))
            if writeItems(pasteboard, [item]), pasteboard.changeCount == owned {
                cleanedChangeCount = owned
                status = "macOS couldn't restore the original link. The cleaned link is still copied; try Restore Original again."
                return false
            }
        }
        self.originalItems = nil
        cleanedChangeCount = nil
        status = "macOS couldn't restore the original link."
        return false
    }

    private static func items(from saved: [[NSPasteboard.PasteboardType: Data]]) -> [NSPasteboardItem] {
        saved.map { values in
            let item = NSPasteboardItem()
            for (type, data) in values { item.setData(data, forType: type) }
            return item
        }
    }

    /// The cleaned link when cleaning removes a parameter, else nil. Surrounding
    /// whitespace alone never counts as a change, so such a copy is left untouched.
    static func replacement(for text: String) -> String? {
        guard let cleaned = clean(text), cleaned != text.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return cleaned
    }

    /// The link without tracking parameters, or nil if the text isn't a single http(s) link.
    static func clean(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(where: \.isWhitespace),
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(),
              // The encoded items: rebuilding from decoded ones turns a kept "%2B" into "+".
              let items = components.percentEncodedQueryItems, !items.isEmpty
        else { return nil }
        let site = siteKey(for: host)
        let keep = keepOnSites[site] ?? []
        let extra = siteParameters[site] ?? []
        let filtered = items.filter { item in
            let name = item.name.removingPercentEncoding ?? item.name
            if keep.contains(name) { return true }
            if name.lowercased().hasPrefix("utm_") { return false }
            if trackingParameters.contains(name) || extra.contains(name) { return false }
            if site == "amazon.com" && name.hasPrefix("ref") { return false }
            return true
        }
        guard filtered.count != items.count else { return trimmed }
        components.percentEncodedQueryItems = filtered.isEmpty ? nil : filtered
        return components.string
    }

    /// "www.youtube.com" → "youtube.com", "smile.amazon.co.uk" → "amazon.com" family.
    static func siteKey(for host: String) -> String {
        let parts = host.split(separator: ".")
        if parts.contains("amazon") { return "amazon.com" }
        guard parts.count >= 2 else { return host }
        return parts.suffix(2).joined(separator: ".")
    }
}

// MARK: - Quit apps when their last window closes

/// Quits the apps you pick once their last window is closed, as Windows apps do.
@MainActor
final class LastWindowQuitter {
    var bundleIDs: Set<String> = []
    static let pollInterval: TimeInterval = 2.5

    private var timer: Timer?
    private var launchObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?
    private var hadWindows: Set<pid_t> = []
    private var emptyPolls: [pid_t: Int] = [:]

    func start() {
        guard launchObserver == nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        launchObserver = center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.armTimerIfNeeded() }
        }
        terminateObserver = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.armTimerIfNeeded() }
        }
        armTimerIfNeeded()
    }

    /// The chosen apps changed while the tweak is already running.
    func appsChanged() {
        guard launchObserver != nil else { return }
        armTimerIfNeeded()
    }

    func stop() {
        let center = NSWorkspace.shared.notificationCenter
        if let launchObserver { center.removeObserver(launchObserver) }
        if let terminateObserver { center.removeObserver(terminateObserver) }
        launchObserver = nil
        terminateObserver = nil
        timer?.invalidate()
        timer = nil
        hadWindows = []
        emptyPolls = [:]
    }

    /// No Accessibility queries unless one of the chosen apps is actually running.
    private func armTimerIfNeeded() {
        let running = watchedApplications()
        guard !running.isEmpty else {
            timer?.invalidate()
            timer = nil
            hadWindows = []
            emptyPolls = [:]
            return
        }
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        timer.tolerance = 0.8
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func watchedApplications() -> [NSRunningApplication] {
        guard !bundleIDs.isEmpty else { return [] }
        return NSWorkspace.shared.runningApplications.filter { app in
            app.bundleIdentifier.map(bundleIDs.contains) == true && !app.isTerminated
        }
    }

    private func check() {
        guard AX.isTrusted, !bundleIDs.isEmpty else { return }
        let running = watchedApplications()
        if running.isEmpty {
            armTimerIfNeeded()
            return
        }
        let livePIDs = Set(running.map(\.processIdentifier))
        hadWindows.formIntersection(livePIDs)
        emptyPolls = emptyPolls.filter { livePIDs.contains($0.key) }
        for app in running {
            let pid = app.processIdentifier
            let element = AXUIElementCreateApplication(pid)
            // A busy app shouldn't stall Tweaks (or the clicks its event tap sees).
            AXUIElementSetMessagingTimeout(element, 0.25)
            var value: AnyObject?
            // Only a successful answer counts: a timed-out query is not "no windows".
            guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
                  let windows = value as? [AXUIElement]
            else {
                emptyPolls[pid] = 0
                continue
            }
            // A window whose kind can't be read is unknown, not closed.
            guard let standardCount = Self.standardWindowCount(subroles: windows.map(Self.subrole)) else {
                emptyPolls[pid] = 0
                continue
            }
            if standardCount == 0 {
                emptyPolls[pid, default: 0] += 1
            } else {
                emptyPolls[pid] = 0
                hadWindows.insert(pid)
            }
            if Self.shouldQuit(hadWindows: hadWindows.contains(pid), windowCount: standardCount, emptyPolls: emptyPolls[pid] ?? 0) {
                app.terminate()
                hadWindows.remove(pid)
                emptyPolls[pid] = nil
            }
        }
    }

    /// Only after the app had a window and now has none, so launching an app to the
    /// background (or one still opening its first window) isn't quit.
    /// Two empty answers in a row (3 s) so a window being replaced isn't mistaken for the last one closing.
    /// A window's subrole; "" when it has none (so it isn't a standard window), nil
    /// when the read itself failed or timed out.
    private static func subrole(of window: AXUIElement) -> String? {
        var value: AnyObject?
        switch AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &value) {
        case .success: return value as? String ?? ""
        case .attributeUnsupported, .noValue: return ""
        default: return nil
        }
    }

    /// How many standard windows there are, or nil when any window's subrole is unreadable.
    static func standardWindowCount(subroles: [String?]) -> Int? {
        guard !subroles.contains(where: { $0 == nil }) else { return nil }
        return subroles.count(where: { $0 == kAXStandardWindowSubrole })
    }

    static func shouldQuit(hadWindows: Bool, windowCount: Int, emptyPolls: Int = 2) -> Bool {
        hadWindows && windowCount == 0 && emptyPolls >= 2
    }
}

// MARK: - Notifications

enum Notifier {
    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
    }

    static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
