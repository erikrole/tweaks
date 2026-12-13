import AppKit

enum BackupMenuState: Equatable, Sendable {
    case idle, running, failed

    static func status(_ data: Data) -> Self? {
        guard let status = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let running = status["Running"] as? Bool else { return nil }
        if running { return .running }
        if let error = status["ErrorCode"] as? Int, error != 0 { return .failed }
        return .idle
    }

    /// tmutil drops the result when a session ends. Only consider explicit
    /// backupd terminal messages. A cancelled backup is not a failure.
    static func terminal(_ output: String) -> Self? {
        for line in output.split(separator: "\n").reversed() {
            if line.contains("Backup failed") { return .failed }
            if line.contains("Backup succeeded") || line.contains("Backup cancelled") { return .idle }
        }
        return nil
    }

    static func read(previous: Self, checkResult: Bool) -> Self? {
        guard let probe = FileWork.runProcess("/usr/bin/tmutil", ["status", "-X"], timeout: 4),
              probe.status == 0, let state = status(probe.output) else { return nil }
        guard state == .idle else { return state }
        // Catch quick failures between samples too. No continuous log stream,
        // no destination names in preferences, and no access to backup disks.
        if checkResult || previous == .running {
            let predicate = """
            process == "backupd" AND (eventMessage BEGINSWITH "Backup failed" OR \
            eventMessage BEGINSWITH "Backup succeeded" OR eventMessage BEGINSWITH "Backup cancelled")
            """
            if let result = FileWork.runProcess("/usr/bin/log",
                ["show", "--last", "6m", "--style", "compact", "--info", "--predicate", predicate], timeout: 5),
               result.status == 0, let terminal = terminal(String(decoding: result.output, as: UTF8.self)) {
                return terminal
            }
        }
        return previous == .failed ? .failed : .idle
    }
}

@MainActor
final class BackupMenuIndicator: NSObject {
    private var task: Task<Void, Never>?
    private var item: NSStatusItem?
    private let queue = DispatchQueue(label: "Tweaks.menuBar.backup", qos: .utility)
    private static let failureKey = "menuBarLastBackupFailed"

    func start() {
        guard task == nil else { return }
        let queue = self.queue
        task = Task { [weak self] in
            var state: BackupMenuState = UserDefaults.standard.bool(forKey: Self.failureKey) ? .failed : .idle
            var nextResultCheck = Date.distantPast
            while !Task.isCancelled {
                let previous = state
                let due = Date() >= nextResultCheck
                let sample = try? await FileWork.run(on: queue) {
                    BackupMenuState.read(previous: previous, checkResult: due)
                }
                guard !Task.isCancelled, self != nil else { return }
                if let sample {
                    if due { nextResultCheck = Date().addingTimeInterval(300) }
                    if sample != state || sample != .idle && self?.item == nil {
                        state = sample
                        self?.present(state)
                    }
                }
                do { try await Task.sleep(for: .seconds(state == .running ? 15 : 45), tolerance: .seconds(3)) }
                catch { return }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
    }

    private func present(_ state: BackupMenuState) {
        if state != .running { UserDefaults.standard.set(state == .failed, forKey: Self.failureKey) }
        if state == .idle {
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        if item == nil {
            let icon = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            icon.autosaveName = "TweaksBackup"
            icon.button?.target = self
            icon.button?.action = #selector(openSettings)
            item = icon
        }
        let label = state == .failed ? "Time Machine backup failed" : "Time Machine is backing up"
        let image = NSImage(systemSymbolName: state == .failed ? "exclamationmark.triangle.fill" : "clock.arrow.circlepath",
                            accessibilityDescription: label) ?? NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: label)
        image?.isTemplate = true
        item?.button?.image = image
        item?.button?.toolTip = label + ". Open Time Machine settings."
    }

    @objc private func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Time-Machine-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}
