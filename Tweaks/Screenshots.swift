import AppKit
import ImageIO
import UniformTypeIdentifiers

/// macOS either saves a screenshot or copies it, and holds the file back while its floating
/// thumbnail shows. This copies each saved screenshot as it lands and shows its own thumbnail.
struct Screenshot: Sendable {
    let url: URL
    let png: Data
    let thumbnail: CGImage

    static let captureAttribute = "com.apple.metadata:kMDItemIsScreenCapture"
    /// Only a file created this recently is a new capture; older ones were moved into the folder.
    static let freshness: TimeInterval = 30
    static let thumbnailPixels = 520

    enum Reading { case ready(Screenshot), notYet, ignored }

    /// `notYet` means an image that may still be receiving its contents or capture mark.
    static func read(_ url: URL, now: Date = Date()) -> Reading {
        guard let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .creationDateKey]),
              values.isRegularFile == true, let created = values.creationDate,
              abs(now.timeIntervalSince(created)) < freshness else { return .ignored }
        guard getxattr(url.path, captureAttribute, nil, 0, 0, 0) > 0,
              let data = try? Data(contentsOf: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: thumbnailPixels,
              ] as CFDictionary),
              let png = type == .png ? data : converted(source) else { return .notYet }
        return .ready(Screenshot(url: url, png: png, thumbnail: thumbnail))
    }

    private static func converted(_ source: CGImageSource) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImageFromSource(destination, source, 0, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    /// A full-screen capture saves one file per display: "Shot.png", "Shot (2).png". Returns
    /// the main display's name for an extra one, so it doesn't replace the main one's copy.
    static func mainDisplayName(for name: String) -> String? {
        guard let match = name.firstMatch(of: /^(.+) \(\d+\)(\.[^.]+)$/) else { return nil }
        return String(match.1) + String(match.2)
    }
}

/// Turns Apple's floating thumbnail off while Tweaks shows its own. The original (including
/// an absent key) is saved first, so it also survives an unexpected exit.
struct ScreenshotThumbnailPreference {
    static let domain = "com.apple.screencapture"
    private static let key = "show-thumbnail"
    private static let journal = "screenshotThumbnailRestore"

    var defaults = UserDefaults.standard
    var read: () -> NSNumber? = {
        CFPreferencesAppSynchronize(domain as CFString)
        return CFPreferencesCopyAppValue(key as CFString, domain as CFString) as? NSNumber
    }
    var write: (NSNumber?) -> Bool = { value in
        CFPreferencesSetAppValue(key as CFString, value, domain as CFString)
        return CFPreferencesAppSynchronize(domain as CFString)
    }

    @discardableResult
    func takeOver() -> Bool {
        let current = read()
        guard current?.boolValue != false else { return true }
        var record: [String: Any] = [:]
        if let current { record["original"] = current }
        defaults.set(record, forKey: Self.journal)
        return write(false)
    }

    func restore() {
        guard let record = defaults.dictionary(forKey: Self.journal) else { return }
        // Turned back on by hand in the meantime: leave it.
        guard read()?.boolValue == false else { return defaults.removeObject(forKey: Self.journal) }
        if write(record["original"] as? NSNumber) { defaults.removeObject(forKey: Self.journal) }
    }
}

@MainActor
final class ScreenshotCopier: NSObject {
    var onStatus: ((FeatureRuntime) -> Void)?
    var onAction: ((String) -> Void)?

    private let locate: () -> URL
    private let pasteboard: NSPasteboard
    private let preference: ScreenshotThumbnailPreference
    private let present: (Screenshot) -> Void
    private let captureDefaults = UserDefaults(suiteName: ScreenshotThumbnailPreference.domain)
    private var session: ScreenshotSession?
    nonisolated private static let locationKeys = ["location-screenshot", "location"]

    init(locate: @escaping () -> URL = ScreenshotCopier.saveFolder, pasteboard: NSPasteboard = .general,
         preference: ScreenshotThumbnailPreference = .init(),
         present: @escaping (Screenshot) -> Void = { ScreenshotThumbnail.show($0) }) {
        self.locate = locate
        self.pasteboard = pasteboard
        self.preference = preference
        self.present = present
    }

    /// The folder chosen in the ⇧⌘5 options. macOS 27 keeps screenshots separate from recordings.
    nonisolated static func saveFolder() -> URL {
        let domain = ScreenshotThumbnailPreference.domain as CFString
        let path = locationKeys.lazy.compactMap { CFPreferencesCopyAppValue($0 as CFString, domain) as? String }.first { !$0.isEmpty }
        return URL(filePath: ((path ?? "~/Desktop") as NSString).expandingTildeInPath, directoryHint: .isDirectory)
    }

    var isRunning: Bool { session != nil }

    func start() {
        guard session == nil else { return }
        for key in Self.locationKeys { captureDefaults?.addObserver(self, forKeyPath: key, context: nil) }
        watch(locate())
    }

    func stop() {
        guard session != nil else { return preference.restore() }
        for key in Self.locationKeys { captureDefaults?.removeObserver(self, forKeyPath: key) }
        session?.cancel()
        session = nil
        preference.restore()
        ScreenshotThumbnail.dismiss()
    }

    private func watch(_ folder: URL) {
        session?.cancel()
        let worker = ScreenshotSession(folder: folder)
        session = worker
        onStatus?(.init(phase: .working, message: "Preparing to watch for screenshots."))
        worker.start(onReady: { [weak self, weak worker] ready in
            guard let self, let worker, self.session === worker else { return }
            guard ready else {
                // Without a working watcher, Apple's own thumbnail should come back.
                self.preference.restore()
                self.onStatus?(.init(phase: .blocked, message: "The screenshot folder could not be watched. Check folder access."))
                return
            }
            self.preference.takeOver()
            self.onStatus?(.init(phase: .ready, message: "Copies new screenshots saved to \(folder.lastPathComponent)."))
        }, onScreenshot: { [weak self, weak worker] shot in
            guard let self, let worker, self.session === worker else { return }
            self.copy(shot)
        })
    }

    private func copy(_ shot: Screenshot) {
        pasteboard.clearContents()
        let copied = pasteboard.setData(shot.png, forType: .png)
        onAction?(copied ? "Copied a screenshot." : "A screenshot was saved but could not be copied.")
        present(shot)
    }

    /// Follows a new save location without a relaunch.
    nonisolated override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                                           change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        Task { @MainActor [weak self] in
            guard let self, let session = self.session else { return }
            let folder = self.locate()
            if folder.path != session.folder.path { self.watch(folder) }
        }
    }
}

/// Directory state is confined to `queue`; only cancellation crosses queues, under `lock`.
final class ScreenshotSession: @unchecked Sendable {
    let folder: URL
    private let queue = DispatchQueue(label: "com.erole.Tweaks.screenshots", qos: .userInitiated)
    private let lock = NSLock()
    private var cancelled = false
    private var source: DispatchSourceFileSystemObject?
    private var seen: Set<String> = []
    private var attempts: [String: Int] = [:]
    /// The last few captures, so renaming one doesn't copy it again.
    private var recent: [(name: String, version: FileVersion)] = []
    private var retryPending = false
    static let retryDelay: TimeInterval = 0.1
    static let maximumAttempts = 20

    init(folder: URL) { self.folder = folder }

    private var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        lock.withLock { cancelled = true }
        queue.async { self.tearDown() }
    }

    private func tearDown() {
        source?.cancel()
        source = nil
    }

    func start(onReady: @escaping @MainActor @Sendable (Bool) -> Void,
               onScreenshot: @escaping @MainActor @Sendable (Screenshot) -> Void) {
        queue.async { [self] in
            guard !isCancelled else { return }
            let descriptor = open(folder.path, O_EVTONLY)
            guard descriptor >= 0 else { return DispatchQueue.main.async { onReady(false) } }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: queue)
            source.setCancelHandler { close(descriptor) }
            source.setEventHandler { [weak self] in self?.scan(onScreenshot) }
            self.source = source
            // Open the event source before the snapshot so arrivals afterwards are seen.
            let names = DownloadDirectory.names(in: folder)
            source.resume()
            guard let names else {
                tearDown()
                return DispatchQueue.main.async { onReady(false) }
            }
            seen = Set(names)
            DispatchQueue.main.async { onReady(true) }
        }
    }

    private func scan(_ deliver: @escaping @MainActor @Sendable (Screenshot) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isCancelled, let listed = DownloadDirectory.names(in: folder) else { return }
        let names = Set(listed)
        seen.formIntersection(names)
        attempts = attempts.filter { names.contains($0.key) }
        // Shorter names first: the main display's file is handled before its " (2)" sibling.
        for name in names.subtracting(seen).sorted(by: { ($0.count, $0) < ($1.count, $1) }) where !name.hasPrefix(".") {
            let url = folder.appendingPathComponent(name, isDirectory: false)
            guard let version = FileVersion.read(url), !recent.contains(where: { $0.version.isSameFile(as: version) }) else {
                seen.insert(name)
                continue
            }
            switch Screenshot.read(url) {
            case .ignored: seen.insert(name)
            case .notYet:
                attempts[name, default: 0] += 1
                if attempts[name, default: 0] >= Self.maximumAttempts { seen.insert(name) } else { retry(deliver) }
            case .ready(let shot):
                seen.insert(name)
                let main = Screenshot.mainDisplayName(for: name)
                let isExtraDisplay = main.map { main in recent.contains { $0.name == main } } ?? false
                recent = Array((recent + [(name, version)]).suffix(10))
                guard !isExtraDisplay, !isCancelled else { continue }
                DispatchQueue.main.async { deliver(shot) }
            }
        }
    }

    private func retry(_ deliver: @escaping @MainActor @Sendable (Screenshot) -> Void) {
        guard !retryPending else { return }
        retryPending = true
        queue.asyncAfter(deadline: .now() + Self.retryDelay) { [weak self] in
            self?.retryPending = false
            self?.scan(deliver)
        }
    }
}
