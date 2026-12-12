import XCTest
@testable import Tweaks

/// Regression tests for the independent 0.1.14 review (Downloads group).
@MainActor
final class ReviewDownloadsTests: XCTestCase {
    // MARK: Finding 2 — open-file scans

    func testOpenFileScanSkipsOnlyExitedClosedAndProtectedProcesses() {
        // Other users' and protected processes fail with EPERM on every scan; they must stay
        // skipped or every file would read as in use.
        for code in [0, ESRCH, EBADF, EPERM, EACCES] {
            XCTAssertTrue(OpenFiles.inspectionMaySkip(errno: code), "errno \(code)")
        }
        for code in [EIO, ENOMEM, EINVAL, EFAULT, EAGAIN] {
            XCTAssertFalse(OpenFiles.inspectionMaySkip(errno: code), "errno \(code)")
        }
    }

    func testUnreadableTargetCountsAsInUseButMissingFileDoesNot() throws {
        let folder = try fixture()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let file = folder.appending(path: "locked.txt")
        try Data("x".utf8).write(to: file)
        XCTAssertFalse(OpenFiles.isOpen(file.path), "an unopened readable file is idle")
        XCTAssertFalse(OpenFiles.isOpen(folder.appending(path: "missing.txt").path), "a missing file has no users")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        XCTAssertTrue(OpenFiles.isOpen(file.path), "a stat failure other than not-found is unknown, so in use")
    }

    // MARK: Finding 16 — extracted output is not a new download

    func testExtractedSingleItemIsNotProcessedAsANewDownload() async throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Built outside the watched folder so it arrives as a new download.
        let elsewhere = try fixture()
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        let archive = try makeArchive(named: "Pack.zip", containing: ["Photo.JPG": Data("image".utf8)], in: elsewhere)
        let log = ActionLog()
        let watcher = DownloadsWatcher(folder: folder, fileIsOpen: { _ in false })
        watcher.onAction = { log.messages.append($0) }
        watcher.lowercaseExtensions = true
        watcher.unzipArchives = true
        watcher.start()
        await watcher.waitUntilReady()
        defer { watcher.stop() }
        try FileManager.default.moveItem(at: archive, to: folder.appending(path: "Pack.zip"))
        let now = Date()
        await watcher.scan(now: now)
        await watcher.scan(now: now.addingTimeInterval(DownloadsWatcher.settleTime))
        try await waitFor { log.messages.contains { $0.hasPrefix("Extracted Pack.zip") } }
        XCTAssertEqual(try names(in: folder), ["Photo.JPG"])
        for step in 0..<4 { await watcher.scan(now: now.addingTimeInterval(10 + Double(step) * DownloadsWatcher.settleTime)) }
        XCTAssertEqual(try names(in: folder), ["Photo.JPG"], "Tweaks' own output must not be renamed or reprocessed")

        // A different file that later takes the name is a real download.
        try FileManager.default.removeItem(at: folder.appending(path: "Photo.JPG"))
        await watcher.scan(now: now.addingTimeInterval(30))
        try Data("new".utf8).write(to: folder.appending(path: "Photo.JPG"))
        await watcher.scan(now: now.addingTimeInterval(40))
        await watcher.scan(now: now.addingTimeInterval(40 + DownloadsWatcher.settleTime))
        XCTAssertEqual(try names(in: folder), ["Photo.jpg"])
    }

    // MARK: Finding 17 — archive failures are reported

    func testDamagedArchiveIsReportedAndKept() async throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = folder.appending(path: "Broken.zip")
        let bytes = Data((0..<256).map { UInt8($0 % 251) })
        try bytes.write(to: archive)
        let messages = try await unzipMessages(archive)
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages.first?.hasPrefix("Could not unzip Broken.zip:") == true, "\(messages)")
        XCTAssertEqual(try Data(contentsOf: archive), bytes)
        XCTAssertEqual(try names(in: folder), ["Broken.zip"])
    }

    func testEmptyArchiveIsReportedAndKept() async throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Only Finder metadata, which extraction discards.
        let archive = try makeArchive(named: "Empty.zip", containing: [".DS_Store": Data("meta".utf8)], in: folder)
        let messages = try await unzipMessages(archive)
        XCTAssertEqual(messages, ["Could not unzip Empty.zip: it is empty. The archive was kept."])
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
    }

    func testEscapingLinkArchiveIsReportedAndKept() async throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "link-source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: source.appending(path: "escape").path, withDestinationPath: "/etc")
        let archive = folder.appending(path: "Links.zip")
        try runZip(["-qy", archive.path, "escape"], in: source)
        try FileManager.default.removeItem(at: source)
        let messages = try await unzipMessages(archive)
        XCTAssertEqual(messages, ["Could not unzip Links.zip: it contains a link that points outside the archive. The archive was kept."])
        XCTAssertEqual(try names(in: folder), ["Links.zip"])
    }

    func testCancelledArchiveStaysQuiet() async throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = folder.appending(path: "Broken.zip")
        try Data("not a zip".utf8).write(to: archive)
        let calls = Counter()
        let log = SendableLog()
        // Cancelled after extraction: settings changed, so no failure is reported.
        await DownloadsWatcher.unzip(archive, archiveUtilityRunning: { false },
                                     shouldContinue: { calls.increment() < 3 },
                                     onAction: { log.append($0) })
        XCTAssertEqual(log.values, [])
    }

    // MARK: Finding 18 — calendar invites

    func testMissingFantasticalIsReported() async throws {
        let messages = try await runInvite(contents: Data("BEGIN:VCALENDAR\r\nEND:VCALENDAR".utf8),
                                           opener: InviteOpener(application: { nil }, open: { _, _, _ in
                                               XCTFail("must not open without an application")
                                           }))
        XCTAssertEqual(messages, ["Could not open invite.ics: Fantastical isn\u{2019}t installed. The invite was left in Downloads."])
    }

    func testUnreadableInviteIsReported() async throws {
        let messages = try await runInvite(contents: Data([0xFF, 0xFE, 0xC0, 0x80]),
                                           opener: InviteOpener(application: { Self.fakeApplication }, open: { _, _, _ in
                                               XCTFail("an unreadable invite must not open")
                                           }))
        XCTAssertEqual(messages, ["Could not open invite.ics: it isn\u{2019}t a readable text calendar file. The invite was left in Downloads."])
    }

    func testFailedLaunchIsReported() async throws {
        let messages = try await runInvite(contents: Data("BEGIN:VCALENDAR\r\nEND:VCALENDAR".utf8),
                                           opener: InviteOpener(application: { Self.fakeApplication }, open: { _, _, done in
                                               done(CocoaError(.fileReadUnknown))
                                           }))
        XCTAssertEqual(messages, ["Could not open invite.ics: Fantastical didn\u{2019}t open it. The invite was left in Downloads."])
    }

    func testInviteChangedAsItOpensIsKeptAndOpenedAgain() async throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let invite = folder.appending(path: "invite.ics")
        let opened = OpenLog()
        let opener = InviteOpener(application: { Self.fakeApplication }, open: { copy, _, done in
            opened.contents.append((try? String(contentsOf: copy, encoding: .utf8)) ?? "")
            if opened.contents.count == 1 {
                // The download changes just as the first copy opens.
                try? Data("BEGIN:VCALENDAR\r\nSUMMARY:v2\r\nEND:VCALENDAR".utf8).write(to: invite)
            }
            done(nil)
        })
        let log = ActionLog()
        let watcher = DownloadsWatcher(folder: folder, fileIsOpen: { _ in false }, inviteOpener: opener)
        watcher.onAction = { log.messages.append($0) }
        watcher.openCalendarInvites = true
        watcher.start()
        await watcher.waitUntilReady()
        defer { watcher.stop() }
        try Data("BEGIN:VCALENDAR\r\nSUMMARY:v1\r\nEND:VCALENDAR".utf8).write(to: invite)
        let now = Date()
        await watcher.scan(now: now)
        await watcher.scan(now: now.addingTimeInterval(DownloadsWatcher.settleTime))
        try await waitFor { log.messages.contains { $0.contains("changed as it opened") } }
        XCTAssertTrue(FileManager.default.fileExists(atPath: invite.path), "the changed original is kept")
        try await waitFor { !watcher.isBusy }
        await watcher.scan(now: now.addingTimeInterval(100))
        await watcher.scan(now: now.addingTimeInterval(100 + DownloadsWatcher.settleTime))
        try await waitFor { opened.contents.count == 2 }
        XCTAssertTrue(opened.contents[1].contains("SUMMARY:v2"), "the new contents open once they settle")
    }

    // MARK: Finding 19 — review capacity

    func testFullDuplicateReviewReportsTheUnlistedFile() throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "a.bin")
        try Data("x".utf8).write(to: file)
        let version = try XCTUnwrap(FileVersion.read(file))
        var notifications = 0
        var actions: [String] = []
        let review = DuplicateReview(notify: { _, _ in notifications += 1 })
        review.onAction = { actions.append($0) }
        func match(_ index: Int) -> DuplicateMatch {
            DuplicateMatch(newFile: folder.appending(path: "copy \(index).bin"), existingFile: file,
                           newVersion: version, existingVersion: version, bytes: 1)
        }
        for index in 0..<DuplicateReview.capacity { review.add(match(index)) }
        XCTAssertEqual(actions, [])
        review.add(match(DuplicateReview.capacity))
        XCTAssertEqual(review.matches.count, DuplicateReview.capacity)
        XCTAssertEqual(notifications, DuplicateReview.capacity)
        XCTAssertEqual(actions.count, 1)
        XCTAssertTrue(actions[0].contains("copy \(DuplicateReview.capacity).bin was kept in Downloads but not listed"), actions[0])
        XCTAssertEqual(review.status, actions[0])
    }

    // MARK: Helpers

    nonisolated private static let fakeApplication = URL(filePath: "/Applications/Not Fantastical.app")

    private func runInvite(contents: Data, opener: InviteOpener) async throws -> [String] {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = ActionLog()
        let watcher = DownloadsWatcher(folder: folder, fileIsOpen: { _ in false }, inviteOpener: opener)
        watcher.onAction = { log.messages.append($0) }
        watcher.openCalendarInvites = true
        watcher.start()
        await watcher.waitUntilReady()
        defer { watcher.stop() }
        try contents.write(to: folder.appending(path: "invite.ics"))
        let now = Date()
        await watcher.scan(now: now)
        await watcher.scan(now: now.addingTimeInterval(DownloadsWatcher.settleTime))
        try await waitFor { !log.messages.isEmpty && !watcher.isBusy }
        XCTAssertEqual(try names(in: folder), ["invite.ics"], "the invite stays in Downloads")
        return log.messages
    }

    private func unzipMessages(_ archive: URL) async throws -> [String] {
        let log = SendableLog()
        await DownloadsWatcher.unzip(archive, archiveUtilityRunning: { false }, onAction: { log.append($0) })
        return log.values
    }

    private func waitFor(timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("condition not met in \(timeout) s") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func makeArchive(named name: String, containing files: [String: Data], in folder: URL) throws -> URL {
        let source = folder.appending(path: "source-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: source) }
        for (file, data) in files { try data.write(to: source.appending(path: file)) }
        let archive = folder.appending(path: name)
        try runZip(["-q", archive.path] + files.keys.sorted(), in: source)
        return archive
    }

    private func runZip(_ arguments: [String], in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/zip")
        process.currentDirectoryURL = directory
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func names(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    private func fixture() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "review-downloads-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

@MainActor private final class ActionLog { var messages: [String] = [] }
@MainActor private final class OpenLog { var contents: [String] = [] }

private final class SendableLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    var values: [String] { lock.withLock { items } }
    func append(_ value: String) { lock.withLock { items.append(value) } }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() -> Int { lock.withLock { value += 1; return value } }
}
