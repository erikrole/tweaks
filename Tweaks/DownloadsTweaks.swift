import AppKit
import Foundation

/// Main-actor facade: settings and Workspace calls only. Each start owns a fresh
/// session; directory state and blocking file operations belong to its worker queue.
@MainActor
final class DownloadsWatcher {
    var lowercaseExtensions = false { didSet { updateOptions() } }
    var openCalendarInvites = false { didSet { updateOptions() } }
    var unzipArchives = false { didSet { updateOptions() } }
    var detectDuplicates = false { didSet { updateOptions() } }
    var onDuplicate: (@MainActor @Sendable (DuplicateMatch) -> Void)?
    var onAction: (@MainActor @Sendable (String) -> Void)?

    var onStatus: ((FeatureRuntime) -> Void)?

    private let folder: URL
    private let queue: DispatchQueue?
    private let fileIsOpen: @Sendable (String) -> Bool
    private let inviteOpener: InviteOpener
    private var session: DownloadSession?
    private let activity = DownloadActivity()
    private let publications = DownloadPublications()
    nonisolated static let settleTime: TimeInterval = 2
    nonisolated static let fantasticalBundleID = "com.flexibits.fantastical2.mac"

    init(folder: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Downloads"),
         queue: DispatchQueue? = nil,
         fileIsOpen: @escaping @Sendable (String) -> Bool = OpenFiles.isOpen,
         inviteOpener: InviteOpener = .fantastical) {
        self.folder = folder
        self.queue = queue
        self.fileIsOpen = fileIsOpen
        self.inviteOpener = inviteOpener
    }

    /// Startup is asynchronous: watching begins after the existing-file snapshot.
    var isRunning: Bool { session?.isReady == true }
    var isBusy: Bool { activity.isBusy }

    private var options: DownloadSession.Options {
        .init(lowercase: lowercaseExtensions, invites: openCalendarInvites, archives: unzipArchives, duplicates: detectDuplicates)
    }

    private func updateOptions() { session?.update(options) }

    func start() {
        guard session == nil else { return }
        // A busy archive or cancelled old scan must not delay the next session's
        // initial snapshot. Discovery and extraction use independent serial queues.
        let worker = DownloadSession(folder: folder,
                                     queue: queue ?? DispatchQueue(label: "com.erole.Tweaks.downloads.\(UUID().uuidString)", qos: .utility),
                                     options: options, fileIsOpen: fileIsOpen, activity: activity, publications: publications,
                                     inviteOpener: inviteOpener, onDuplicate: onDuplicate, onAction: onAction)
        session = worker
        onStatus?(.init(phase: .working, message: "Preparing the Downloads watcher."))
        worker.start(onReady: { [weak self, weak worker] in
            guard let self, let worker, self.session === worker else { return }
            self.onStatus?(.init(phase: .ready, message: "Watching new arrivals in Downloads."))
        }) { [weak self, weak worker] in
            guard let self, let worker, self.session === worker else { return }
            self.session = nil
            self.onStatus?(.init(phase: .blocked, message: "Downloads could not be watched. Check folder access."))
            DownloadsAccessAlert.showOnce()
        }
    }

    func stop() {
        session?.cancel()
        session = nil
    }

    deinit { session?.cancel() }

    /// Allows deterministic callers to wait for the initial existing-file snapshot.
    func waitUntilReady() async { await session?.waitUntilReady() }

    func scan(now: Date = Date()) async { await session?.scan(now: now) }

    /// Drops every VALARM block so an invite doesn't bring its sender's reminders along.
    nonisolated static func removingAlarms(from ics: String) -> String {
        var output: [Substring] = []
        var depth = 0
        // Split on CR, LF and CRLF (one Swift Character), not Unicode line separators that
        // can appear inside text. A folded continuation line starts with whitespace, so it
        // is never a component boundary even if its text reads "BEGIN:VALARM".
        for line in ics.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\r\n" || $0 == "\n" || $0 == "\r" }) {
            guard line.first?.isWhitespace != true else {
                if depth == 0 { output.append(line) }
                continue
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces).uppercased()
            if trimmed == "BEGIN:VALARM" { depth += 1; continue }
            if trimmed == "END:VALARM", depth > 0 { depth -= 1; continue }
            if depth == 0 { output.append(line) }
        }
        return output.joined(separator: "\r\n")
    }

    // MARK: - Zip archives

    /// Extracts next to the archive like Archive Utility (a single item comes out as is,
    /// several land in a folder named after the zip), then trashes the zip.
    static func unzip(_ archive: URL, expectedVersion: FileVersion? = nil,
                      archiveUtilityRunning: () -> Bool = {
                          NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "com.apple.archiveutility" }
                      },
                      shouldContinue: @escaping @Sendable () -> Bool = { true },
                      onDeferred: @escaping @Sendable () -> Void = {},
                      publications: DownloadPublications? = nil,
                      onAction: @escaping @Sendable (String) -> Void = { _ in }) async {
        // Workspace interaction stays on the main actor; all archive I/O stays off it.
        guard shouldContinue() else { return }
        guard !archiveUtilityRunning() else { onDeferred(); return }
        try? await FileWork.run {
            extractArchive(archive, expectedVersion: expectedVersion, shouldContinue: shouldContinue, onDeferred: onDeferred,
                           publications: publications, onAction: onAction)
        }
    }

    nonisolated private static func extractArchive(_ archive: URL, expectedVersion: FileVersion?,
                                                  shouldContinue: () -> Bool, onDeferred: () -> Void,
                                                  publications: DownloadPublications?, onAction: (String) -> Void) {
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard shouldContinue() else { return }
        guard let version = expectedVersion ?? FileVersion.read(archive),
              version.matches(archive), !OpenFiles.isOpen(archive.path), version.matches(archive)
        else { onDeferred(); return }
        let name = archive.lastPathComponent
        // The archive stays in Downloads and is not retried automatically, so say why.
        func failed(_ reason: String) { onAction("Could not unzip \(name): \(reason) The archive was kept.") }
        let folder = archive.deletingLastPathComponent()
        let staging = FileManager.default.temporaryDirectory.appending(path: "tweaks-unzip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        do { try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true) }
        catch { failed("a temporary folder could not be created."); return }
        let extraction = FileWork.runProcess("/usr/bin/ditto", ["-x", "-k", archive.path, staging.path], timeout: 120)
        guard shouldContinue() else { return }
        guard version.matches(archive) else { onDeferred(); return }
        guard let extraction else { failed("extraction failed to start or took longer than 2 minutes."); return }
        guard extraction.status == 0 else { failed("it is damaged or not a supported ZIP archive."); return }

        // Refuse unreadable trees and links escaping the extraction root.
        guard !containsEscapingSymlink(in: staging) else { failed("it contains a link that points outside the archive."); return }
        try? FileManager.default.removeItem(at: staging.appending(path: "__MACOSX"))
        try? FileManager.default.removeItem(at: staging.appending(path: ".DS_Store"))
        guard let items = try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
        else { failed("the extracted files could not be read."); return }
        guard !items.isEmpty else { failed("it is empty."); return }
        guard shouldContinue() else { return }
        // Reopened while extracting: timestamps may not show it, so ask again before publishing.
        guard version.matches(archive), !OpenFiles.isOpen(archive.path) else { onDeferred(); return }
        do {
            // Once the move starts, finish this transaction even if settings change.
            if items.count == 1 {
                // Register the output before it appears, so the watcher never treats it as a
                // new download (renaming, importing or extracting it again).
                let destination = uniqueURL(for: items[0].lastPathComponent, in: folder)
                publications?.willPublish(destination.lastPathComponent)
                do { try FileManager.default.moveItem(at: items[0], to: destination) }
                catch { publications?.forget(destination.lastPathComponent); throw error }
                publications?.didPublish(destination.lastPathComponent, as: FileVersion.read(destination))
            } else {
                try FileManager.default.moveItem(at: staging, to: uniqueURL(for: archive.deletingPathExtension().lastPathComponent, in: folder))
            }
            if version.matches(archive), OpenFiles.isOpen(archive.path) {
                // Already published; deferring would extract it a second time.
                onAction("Extracted \(archive.lastPathComponent). The archive is in use and was kept.")
            } else if version.matches(archive) {
                try FileManager.default.trashItem(at: archive, resultingItemURL: nil)
                onAction("Extracted \(archive.lastPathComponent) and moved its archive to the Trash.")
            } else { onDeferred() }
        } catch {
            onAction("Archive action could not finish for \(archive.lastPathComponent).")
            // Keep the original archive on failure. moveItem never replaces a destination.
        }
    }

    /// True if any symbolic link inside `root` resolves to somewhere outside it.
    nonisolated static func containsEscapingSymlink(in root: URL) -> Bool {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        var failed = false
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey], errorHandler: { _, _ in
            failed = true
            return false
        }) else { return true }
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]) else { return true }
            guard values.isSymbolicLink == true else { continue }
            let target = url.resolvingSymlinksInPath().standardizedFileURL.path
            if !(target == base || target.hasPrefix(base + "/")) { return true }
        }
        return failed
    }

    /// "Clip.mov" → "Clip 2.mov" when the name is taken.
    nonisolated static func uniqueURL(for name: String, in folder: URL) -> URL {
        let candidate = folder.appending(path: name)
        guard FileManager.default.fileExists(atPath: candidate.path) else { return candidate }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        for index in 2...999 {
            let next = folder.appending(path: ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)")
            if !FileManager.default.fileExists(atPath: next.path) { return next }
        }
        return folder.appending(path: "\(base) \(UUID().uuidString.prefix(6))\(ext.isEmpty ? "" : ".\(ext)")")
    }

    // MARK: - Extensions

    nonisolated static func isFinishedDownload(_ url: URL) -> Bool {
        isFinishedDownload(named: url.lastPathComponent)
    }

    nonisolated private static let inProgressExtensions: Set<String> = [
        "download", "crdownload", "part", "partial", "opdownload", "tmp",
    ]

    /// Names from a directory listing need no URL allocation or filesystem lookup.
    nonisolated static func isFinishedDownload(named name: String) -> Bool {
        !inProgressExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    /// "IMG_0001.JPG" → "IMG_0001.jpg"; nil when there's nothing to change.
    nonisolated static func lowercasedExtension(of url: URL) -> URL? {
        let ext = url.pathExtension
        guard !ext.isEmpty, ext != ext.lowercased(), !url.hasDirectoryPath,
              (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) != true
        else { return nil }
        return url.deletingPathExtension().appendingPathExtension(ext.lowercased())
    }

    /// Atomic case-only rename that cannot replace an existing distinct directory entry.
    /// APFS permits the case change with RENAME_EXCL. On unsupported volumes leave the
    /// original alone; a check followed by ordinary rename would still race other writers.
    nonisolated static func moveCaseOnly(from source: URL, to destination: URL) -> Bool {
        renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0
    }
}


/// Shared by current and draining sessions, so pause/restart cannot hide an active file transaction.
private final class DownloadActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var isBusy: Bool { lock.withLock { count > 0 } }
    func begin() { lock.withLock { count += 1 } }
    func end() { lock.withLock { count -= 1 } }
}

/// Files Tweaks itself puts into Downloads (an archive's single extracted item). Shared by
/// current and later sessions so the output is never handled as a new download. A name is
/// registered before the item appears; afterwards only that same file is excluded.
final class DownloadPublications: @unchecked Sendable {
    enum State { case none, publishing, published(FileVersion?) }
    private let lock = NSLock()
    private var entries: [String: FileVersion?] = [:]
    private var pending: Set<String> = []

    func willPublish(_ name: String) { lock.withLock { _ = pending.insert(name); entries[name] = nil } }
    func didPublish(_ name: String, as version: FileVersion?) {
        lock.withLock { pending.remove(name); entries[name] = .some(version) }
    }
    func forget(_ name: String) { lock.withLock { pending.remove(name); entries[name] = nil } }
    func state(of name: String) -> State {
        lock.withLock {
            if pending.contains(name) { return .publishing }
            if let entry = entries[name] { return .published(entry) }
            return .none
        }
    }
}

/// How a calendar invite is opened. Tests inject this; the app uses Fantastical.
struct InviteOpener: Sendable {
    var application: @MainActor @Sendable () -> URL?
    var open: @MainActor @Sendable (_ file: URL, _ application: URL, _ completion: @escaping @Sendable ((any Error)?) -> Void) -> Void

    static let fantastical = InviteOpener(
        application: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: DownloadsWatcher.fantasticalBundleID) },
        open: { file, application, completion in
            NSWorkspace.shared.open([file], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                completion(error)
            }
        })
}

/// Mutable directory state is confined to `queue`. Only options/cancellation cross
/// queues, protected by `lock`; no filesystem operation runs while that lock is held.
private final class DownloadSession: @unchecked Sendable {
    struct Options: Sendable {
        var lowercase: Bool
        var invites: Bool
        var archives: Bool
        var duplicates: Bool
    }

    private let folder: URL
    private let queue: DispatchQueue
    private let fileIsOpen: @Sendable (String) -> Bool
    private let onDuplicate: (@MainActor @Sendable (DuplicateMatch) -> Void)?
    private let onAction: (@MainActor @Sendable (String) -> Void)?
    private let lock = NSLock()
    private var configuration: Options?
    private var ready = false
    private let activity: DownloadActivity
    private let publications: DownloadPublications
    private let opener: InviteOpener
    private var source: DispatchSourceFileSystemObject?
    private var pendingScan: DispatchWorkItem?
    private var seen: Set<String> = []
    private var candidates: [String: (version: FileVersion, since: Date)] = [:]

    init(folder: URL, queue: DispatchQueue, options: Options,
         fileIsOpen: @escaping @Sendable (String) -> Bool,
         activity: DownloadActivity,
         publications: DownloadPublications,
         inviteOpener: InviteOpener,
         onDuplicate: (@MainActor @Sendable (DuplicateMatch) -> Void)?,
         onAction: (@MainActor @Sendable (String) -> Void)?) {
        self.activity = activity
        self.publications = publications
        self.opener = inviteOpener
        self.onDuplicate = onDuplicate
        self.onAction = onAction
        self.folder = folder
        self.queue = queue
        self.configuration = options
        self.fileIsOpen = fileIsOpen
    }

    private var options: Options? { lock.withLock { configuration } }
    var isReady: Bool { lock.withLock { ready && configuration != nil } }
    private func beginWork() { activity.begin() }
    private func endWork() { activity.end() }
    func update(_ options: Options) { lock.withLock { if configuration != nil { configuration = options } } }

    func cancel() {
        lock.withLock { configuration = nil; ready = false }
        queue.async { self.tearDown() }
    }

    private func tearDown() {
        source?.cancel()
        source = nil
        pendingScan?.cancel()
        pendingScan = nil
        candidates.removeAll()
    }

    func start(onReady: @escaping @Sendable @MainActor () -> Void = {}, onFailure: @escaping @Sendable @MainActor () -> Void) {
        queue.async { [self] in
            guard self.options != nil else { return }
            let descriptor = open(self.folder.path, O_EVTONLY)
            guard descriptor >= 0 else {
                Task { @MainActor in onFailure() }
                return
            }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename], queue: self.queue)
            source.setCancelHandler { close(descriptor) }
            source.setEventHandler { [weak self] in self?.scheduleScan() }
            self.source = source
            // Open the event source before the snapshot so arrivals afterwards are seen.
            let names = self.currentNames()
            source.resume()
            guard let names, self.options != nil else {
                self.tearDown()
                Task { @MainActor in onFailure() }
                return
            }
            self.seen = Set(names)
            self.lock.withLock { self.ready = self.configuration != nil }
            Task { @MainActor in onReady() }
        }
    }

    func waitUntilReady() async { try? await FileWork.run(on: queue) {} }
    func scan(now: Date) async { try? await FileWork.run(on: queue) { self.scanOnQueue(now: now) } }

    private func scheduleScan() {
        guard options != nil else { return }
        pendingScan?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.scanOnQueue(now: Date()) }
        pendingScan = work
        queue.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func currentNames() -> [String]? {
        DownloadDirectory.names(in: folder)?.filter { !$0.hasPrefix(".") }
    }

    private func scanOnQueue(now: Date) {
        dispatchPrecondition(condition: .onQueue(queue))
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard options != nil, source != nil, let listed = currentNames() else { return }
        beginWork()
        defer { endWork() }
        let names = Set(listed)
        seen.formIntersection(names)
        candidates = candidates.filter { names.contains($0.key) }
        var needsAnotherScan = false
        for name in names where !seen.contains(name) {
            guard options != nil else { return }
            guard DownloadsWatcher.isFinishedDownload(named: name) else { continue }
            let url = folder.appendingPathComponent(name, isDirectory: false)
            switch publications.state(of: name) {
            case .publishing:
                needsAnotherScan = true
                continue
            case .published(let output):
                // Tweaks' own extracted output is not a download. A different file that
                // later takes the name is handled normally.
                publications.forget(name)
                if let output, output.identifies(url) { seen.insert(name); continue }
            case .none: break
            }
            guard let values = try? url.resourceValues(forKeys: [
                .isDirectoryKey, .isHiddenKey,
            ]), values.isHidden != true, values.isDirectory != true,
                  let version = FileVersion.read(url)
            else { continue }
            if let candidate = candidates[name], candidate.version == version {
                if now.timeIntervalSince(candidate.since) >= DownloadsWatcher.settleTime, !fileIsOpen(url.path) {
                    // Cancellation/options may change during the expensive open-file check.
                    guard options != nil else { return }
                    guard version.matches(url) else { needsAnotherScan = true; continue }
                    candidates[name] = nil
                    seen.insert(name)
                    handle(url, version: version)
                } else { needsAnotherScan = true }
            } else {
                candidates[name] = (version, now)
                needsAnotherScan = true
            }
        }
        if needsAnotherScan { scheduleScan() }
    }

    private func handle(_ original: URL, version: FileVersion) {
        var url = original
        if options?.lowercase == true, let renamed = DownloadsWatcher.lowercasedExtension(of: url),
           options?.lowercase == true, DownloadsWatcher.moveCaseOnly(from: url, to: renamed) {
            seen.insert(renamed.lastPathComponent)
            url = renamed
            report("Lowercased the extension of \(renamed.lastPathComponent).")
        }
        guard let currentVersion = FileVersion.read(url), version.sameContents(as: currentVersion) else { return }
        if options?.duplicates == true,
           let duplicate = DuplicateFiles.find(for: url, in: folder, shouldContinue: { self.options?.duplicates == true }) {
            Task { @MainActor in
                guard self.options?.duplicates == true else { return }
                self.onDuplicate?(duplicate)
                self.onAction?("Found a duplicate download: \(duplicate.newFile.lastPathComponent). Both copies were kept for review.")
            }
            // Keep both copies available for review; don't auto-unzip or import the new one.
            return
        }
        if options?.invites == true, url.pathExtension.lowercased() == "ics" {
            prepareInvite(url, version: currentVersion)
        }
        if options?.archives == true, url.pathExtension.lowercased() == "zip" {
            let archive = url
            beginWork()
            Task { @MainActor in
                defer { self.endWork() }
                await DownloadsWatcher.unzip(archive, expectedVersion: currentVersion,
                                             shouldContinue: { self.options?.archives == true },
                                             onDeferred: { self.retryArchive(archive) },
                                             publications: self.publications,
                                             onAction: { self.report($0) })
            }
        }
    }

    private func retryArchive(_ archive: URL) { settleAgain(archive) { $0.archives } }

    /// A changed or reopened source must settle again; do not forget it permanently
    /// just because it changed while queued or the extraction queue was busy.
    private func settleAgain(_ url: URL, while wanted: @escaping @Sendable (Options) -> Bool) {
        queue.async {
            guard let options = self.options, wanted(options) else { return }
            self.seen.remove(url.lastPathComponent)
            self.candidates[url.lastPathComponent] = nil
            self.scheduleScan()
        }
    }

    private func prepareInvite(_ original: URL, version: FileVersion) {
        let name = original.lastPathComponent
        let opener = opener
        beginWork()
        // Workspace lookups stay on the main actor; file reads stay on this queue.
        Task { @MainActor in
            guard self.options?.invites == true else { self.endWork(); return }
            guard let application = opener.application() else {
                self.report("Could not open \(name): Fantastical isn\u{2019}t installed. The invite was left in Downloads.")
                self.endWork()
                return
            }
            self.queue.async { self.openInvite(original, version: version, with: application) }
        }
    }

    private func openInvite(_ original: URL, version: FileVersion, with application: URL) {
        let name = original.lastPathComponent
        let opener = opener
        guard options?.invites == true else { endWork(); return }
        func changed() { settleAgain(original) { $0.invites }; endWork() }
        func failed(_ reason: String) {
            report("Could not open \(name): \(reason) The invite was left in Downloads.")
            endWork()
        }
        guard version.matches(original) else { return changed() }
        let text: String
        do { text = try String(contentsOf: original, encoding: .utf8) } catch {
            return version.matches(original) ? failed("it isn\u{2019}t a readable text calendar file.") : changed()
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: "tweaks-invite-\(UUID().uuidString)")
        let copy = directory.appending(path: name)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try DownloadsWatcher.removingAlarms(from: text).write(to: copy, atomically: true, encoding: .utf8)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            return failed("a temporary copy could not be made.")
        }
        // The unique directory prevents simultaneous same-named invites from colliding.
        queue.asyncAfter(deadline: .now() + 60) { try? FileManager.default.removeItem(at: directory) }
        // Never open a copy of contents that changed while it was being prepared.
        guard version.matches(original) else { return changed() }
        Task { @MainActor in
            guard self.options?.invites == true else { self.endWork(); return }
            opener.open(copy, application) { error in
                guard error == nil else {
                    self.report("Could not open \(name): Fantastical didn\u{2019}t open it. The invite was left in Downloads.")
                    self.endWork()
                    return
                }
                self.queue.async {
                    defer { self.endWork() }
                    guard self.options?.invites == true else { return }
                    guard version.matches(original) else {
                        // Keep the changed original and open its new contents once it settles.
                        self.report("\(name) changed as it opened. It was left in Downloads and will open again once it settles.")
                        self.settleAgain(original) { $0.invites }
                        return
                    }
                    do {
                        try FileManager.default.trashItem(at: original, resultingItemURL: nil)
                        self.report("Opened \(original.lastPathComponent) in Fantastical without alarms; original moved to the Trash.")
                    } catch {
                        self.report("Opened \(original.lastPathComponent) in Fantastical; could not move the original to the Trash.")
                    }
                }
            }
        }
    }

    private func report(_ message: String) {
        guard let onAction else { return }
        Task { @MainActor in onAction(message) }
    }
}

/// A name-only directory snapshot. Foundation's URL/resource machinery is unnecessary
/// when checking known names or browser partial-download suffixes in a large folder.
enum DownloadDirectory {
    static func names(in folder: URL) -> [String]? {
        guard let directory = opendir(folder.path) else { return nil }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else { return errno == 0 ? names : nil }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(validatingCString: $0)
                }
            }
            // Unrepresentable names are left untouched; never replace invalid bytes
            // with another valid filename and accidentally operate on that file.
            if let name, name != ".", name != ".." { names.append(name) }
        }
    }
}


/// Explains a refused Downloads folder instead of failing silently. Shown once per launch.
@MainActor
enum DownloadsAccessAlert {
    private static var shown = false

    static func showOnce() {
        guard !shown, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        shown = true
        let alert = NSAlert()
        alert.messageText = "Tweaks can\u{2019}t read your Downloads folder"
        alert.informativeText = "Download tweaks are paused. Allow Tweaks under Privacy & Security \u{25B8} Files & Folders, then toggle a Downloads tweak to resume."
        alert.addButton(withTitle: "Open Privacy Settings")
        alert.addButton(withTitle: "Not Now")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
            NSWorkspace.shared.open(url)
        }
    }
}
