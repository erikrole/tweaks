import AppKit
import ServiceManagement
import WebKit
import XCTest
@testable import Tweaks

/// Regression tests for the independent 0.1.14 review (Finder group).
@MainActor
final class ReviewFinderTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try FileManager.default.removeItem(at: directory) }

    // Offline stand-in for overcast.fm/uploads: a file input that records delivered
    // bytes and then lists a new episode link for each file, as Overcast does.
    private let fixture = #"""
    <!doctype html><title>Offline Overcast fixture</title>
    <input type="file" multiple>
    <script>
    window.receivedFiles = [];
    document.querySelector('input').onchange = async e => {
      for (const file of e.target.files) {
        window.receivedFiles.push({name: file.name, text: await file.text()});
        const a = document.createElement('a');
        a.href = 'https://overcast.fm/+fixture' + window.receivedFiles.length;
        a.textContent = file.name.replace(/\.[^.]+$/, '') + ' Nov 7';
        document.body.append(a);
      }
    };
    </script>
    """#

    private func waitFor(_ predicate: () -> Bool, timeout: TimeInterval = 15) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(predicate(), "Timed out waiting for the offline web fixture")
        if !predicate() { throw CocoaError(.coderValueNotFound) }
    }

    /// Holds file validation open until the test releases it.
    @MainActor private final class Gate {
        var entered = false
        private var continuation: CheckedContinuation<Void, Never>?
        func wait() async {
            entered = true
            await withCheckedContinuation { continuation = $0 }
        }
        func open() { continuation?.resume(); continuation = nil }
    }

    // Finding 10 (behavioural): a matching episode link that appears while the chosen
    // file is still being validated must not confirm the item. Only a file actually
    // handed to WebKit may be confirmed.
    func testMatchingLinkDuringValidationCannotConfirmAnUndeliveredFile() async throws {
        let file = directory.appending(path: "Episode.mp3")
        try Data("fixture audio bytes".utf8).write(to: file)
        let gate = Gate()
        let panel = OvercastUploadPanel(files: [file], loadPage: false, persistent: false, loadUploads: { _ in },
                                        validateFile: { snapshot in
                                            await gate.wait()
                                            try snapshot.validate()
                                        })
        defer { panel.close() }
        panel.webView.loadHTMLString(fixture, baseURL: OvercastPage.uploads)
        try await waitFor { panel.ready }
        var messages: [String] = []
        panel.onAction = { messages.append($0) }
        panel.upload()
        try await waitFor { gate.entered }

        // A new link whose title matches the selected file appears before delivery.
        _ = try await panel.webView.evaluateJavaScript(
            "const early = document.createElement('a'); early.href = 'https://overcast.fm/+early'; early.textContent = 'Episode Nov 7'; document.body.append(early); true")
        // Let several 1 s polls (and a direct probe) see it while validation is held.
        panel.checkPage()
        try await Task.sleep(for: .milliseconds(2500))
        XCTAssertTrue(panel.isUploading, panel.status)
        XCTAssertFalse(panel.status.hasPrefix("Uploaded"), panel.status)
        XCTAssertTrue(messages.isEmpty, "\(messages)")
        let before = try await panel.webView.evaluateJavaScript("window.receivedFiles.length") as? Int
        XCTAssertEqual(before, 0)

        // Releasing validation delivers the file, and only then is it confirmed.
        gate.open()
        try await waitFor { !panel.isUploading }
        let received = try await panel.webView.evaluateJavaScript("window.receivedFiles") as? [[String: String]]
        XCTAssertEqual(received, [["name": "Episode.mp3", "text": "fixture audio bytes"]])
        XCTAssertTrue(panel.status.hasPrefix("Uploaded 1"), panel.status)
        XCTAssertEqual(messages, ["Sent 1 audio file(s) to Overcast."])
    }

    // Finding 10 / 30 (behavioural): the request is parsed lexically, so two spellings
    // of one file are caught by identity in the host before anything is uploaded.
    func testSameFileUnderTwoSpellingsIsRefusedBeforeUpload() throws {
        let file = directory.appending(path: "a.mp3")
        try Data("x".utf8).write(to: file)
        let link = directory.appending(path: "b.mp3")
        try FileManager.default.linkItem(at: file, to: link)
        XCTAssertThrowsError(try OvercastAudioFile.readAll([file, link])) { error in
            XCTAssertTrue(error.localizedDescription.contains("more than once"), error.localizedDescription)
        }
        XCTAssertEqual(try OvercastAudioFile.readAll([file]).count, 1)
    }

    // Finding 32 (predicate-only: the controller's init skips SMAppService under XCTest).
    func testPendingLoginItemApprovalIsKeptOnFirstLaunch() {
        XCTAssertEqual(LaunchAtLoginPolicy.desiredEnabled(storedPreference: nil, serviceStatus: .requiresApproval), true)
        XCTAssertEqual(LaunchAtLoginPolicy.desiredEnabled(storedPreference: nil, serviceStatus: .enabled), true)
        XCTAssertEqual(LaunchAtLoginPolicy.desiredEnabled(storedPreference: nil, serviceStatus: .notRegistered), false)
        XCTAssertNil(LaunchAtLoginPolicy.desiredEnabled(storedPreference: nil, serviceStatus: .notFound))
        // An explicit choice still wins.
        XCTAssertEqual(LaunchAtLoginPolicy.desiredEnabled(storedPreference: false, serviceStatus: .requiresApproval), false)
        XCTAssertEqual(LaunchAtLoginPolicy.desiredEnabled(storedPreference: true, serviceStatus: .notRegistered), true)
    }
}
