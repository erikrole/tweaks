import AppKit
import FinderSync
import FinderUtilitiesKit
import OSLog

private let log = Logger(subsystem: "com.erole.Tweaks.FinderSync", category: "menu")

/// Thin Finder Sync adapter. `menu(for:)` does no file I/O: it only builds strings.
final class FinderSyncExtension: FIFinderSync {
    private enum MenuRequest {
        case selection([URL])
        case open(URL)
    }

    // Finder proxies menu items across processes. Carry only an integer tag in
    // that copy; retain what it meant when the menu was built in this extension's
    // memory, so a later menu cannot change an earlier menu's action.
    private var requests = MenuRequestTags<MenuRequest>()
    /// File attributes always; AVFoundation and ImageIO only after the first real inspect,
    /// via a bundle that is not linked into this process.
    private let metadata = MetadataService(providers: [FileAttributeProvider(), BundledMediaProvider()])
    private let formatter = MetadataFormatter()

    override init() {
        super.init()
        // "/" alone does not reliably cover network volumes; ScopeController adds each volume root.
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/")]
        Task { @MainActor in ScopeController.shared.start() }
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard menuKind == .contextualMenuForItems || menuKind == .contextualMenuForContainer else { return nil }
        let controller = FIFinderSyncController.default()
        let selection = controller.selectedItemURLs() ?? controller.targetedURL().map { [$0] } ?? []
        guard !selection.isEmpty else { return nil }

        let menu = NSMenu(title: "")
        let copyTag = requests.remember(.selection(selection))
        let item = NSMenuItem(title: selection.count > 1 ? "Copy \(selection.count) Paths" : "Copy Path",
                              action: #selector(copyCleanPath(_:)), keyEquivalent: "")
        item.target = self
        item.tag = copyTag
        menu.addItem(item)

        let original = NSMenuItem(title: "Copy Original Path", action: #selector(copyOriginalPath(_:)), keyEquivalent: "")
        original.target = self
        original.tag = copyTag
        menu.addItem(original)

        // Never wait for metadata while Finder is constructing a menu. The same cached
        // result serves the top-level line and submenu; cold reads show Loading….
        var state: MetadataState?
        if selection.count == 1, let url = selection.first, !url.hasDirectoryPath {
            state = metadata.menuState(for: url)
            log.info("inspect \(VolumeInfo.classify(path: url.path).key, privacy: .public): \(String(describing: state), privacy: .public)")
        }
        for line in quickInfo(state) { menu.addItem(line) }
        menu.addItem(inspectItem(state, selection: selection))
        if let request = ImageActionRequest.url(for: selection) {
            let images = NSMenuItem(title: "Quick Image Actions…", action: #selector(openImageActions(_:)), keyEquivalent: "")
            images.target = self
            images.tag = requests.remember(.open(request))
            menu.addItem(images)
        }
        if let request = OvercastUploadRequest.url(for: selection) {
            let audio = NSMenuItem(title: "Send to Overcast…", action: #selector(openOvercast(_:)), keyEquivalent: "")
            audio.target = self
            audio.tag = requests.remember(.open(request))
            menu.addItem(audio)
        }
        return menu
    }

    /// Frame size and other quick facts shown directly on the main menu for a single file.
    private func quickInfo(_ state: MetadataState?) -> [NSMenuItem] {
        guard let state, let text = formatter.summary(for: state) else { return [] }
        let row = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        row.isEnabled = false
        return [row]
    }

    /// Lines from the cache `menu(for:)` just read. First open shows "Loading…"; the next one has the values.
    private func inspectItem(_ state: MetadataState?, selection: [URL]) -> NSMenuItem {
        let item = NSMenuItem(title: "Inspect Media", action: nil, keyEquivalent: "")
        let sub = NSMenu(title: "Inspect Media")
        if selection.count == 1, let url = selection.first, url.hasDirectoryPath {
            // Finder marks folders in the URL itself, so no I/O is needed to tell.
            let row = NSMenuItem(title: "Folder (select a media file)", action: nil, keyEquivalent: "")
            row.isEnabled = false
            sub.addItem(row)
        } else if selection.count == 1, let state {
            for line in formatter.lines(for: state) {
                let row = NSMenuItem(title: line, action: nil, keyEquivalent: "")
                row.isEnabled = false
                sub.addItem(row)
            }
        } else {
            let row = NSMenuItem(title: "Select one item", action: nil, keyEquivalent: "")
            row.isEnabled = false
            sub.addItem(row)
        }
        item.submenu = sub
        return item
    }

    @objc private func copyCleanPath(_ sender: NSMenuItem) {
        guard let selection = snapshot(for: sender) else { return }
        write(PathCleaner().clean(selection))
    }

    @objc private func copyOriginalPath(_ sender: NSMenuItem) {
        guard let selection = snapshot(for: sender) else { return }
        write(selection.map { $0.path(percentEncoded: false) }.joined(separator: "\n"))
    }

    @objc private func openImageActions(_ sender: NSMenuItem) {
        guard case .open(let request)? = requests.value(for: sender.tag) else { return }
        NSWorkspace.shared.open(request)
    }

    @objc private func openOvercast(_ sender: NSMenuItem) {
        guard case .open(let request)? = requests.value(for: sender.tag) else { return }
        NSWorkspace.shared.open(request)
    }

    /// The selection the menu was built for. An expired tag copies nothing rather than
    /// whatever another menu selected since.
    private func snapshot(for sender: NSMenuItem) -> [URL]? {
        guard case .selection(let urls)? = requests.value(for: sender.tag), !urls.isEmpty else {
            log.error("copy request expired")
            NSSound.beep()
            return nil
        }
        return urls
    }

    private func write(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        if !pb.setString(text.replacingOccurrences(of: "\0", with: ""), forType: .string) {
            log.error("pasteboard write failed")
            NSSound.beep()
        }
    }
}
