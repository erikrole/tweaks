import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Tweaks

/// Temporary folders, private pasteboards and an in-memory preference only.
@MainActor
final class ScreenshotTests: XCTestCase {
    private var folder: URL!
    private var pasteboard: NSPasteboard!
    private var defaults: UserDefaults!
    private var suite: String!
    private var copier: ScreenshotCopier!
    private var presented: [String] = []
    private var thumbnailShown: NSNumber?
    private var ready = false

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "tweaks-shots-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        pasteboard = .withUniqueName()
        suite = "shot-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        presented = []
        thumbnailShown = nil
        ready = false
    }

    override func tearDown() async throws {
        copier?.stop()
        copier = nil
        pasteboard.releaseGlobally()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private var preference: ScreenshotThumbnailPreference {
        .init(defaults: defaults, read: { self.thumbnailShown }, write: { self.thumbnailShown = $0; return true })
    }

    private func start() async throws {
        copier = ScreenshotCopier(locate: { self.folder }, pasteboard: pasteboard, preference: preference,
                                  present: { self.presented.append($0.url.lastPathComponent) })
        copier.onStatus = { self.ready = $0.phase == .ready }
        copier.start()
        try await wait { self.ready }
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    private func image(width: Int, type: UTType = .png) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func mark(_ url: URL) {
        XCTAssertEqual(setxattr(url.path, Screenshot.captureAttribute, [1] as [UInt8], 1, 0, 0), 0)
    }

    /// Like screencapture: finished under a hidden name, then renamed into place.
    private func capture(_ name: String, _ data: Data) throws {
        let hidden = folder.appending(path: "." + name)
        try data.write(to: hidden)
        mark(hidden)
        try FileManager.default.moveItem(at: hidden, to: folder.appending(path: name))
    }

    private var copiedWidth: Int? { pasteboard.data(forType: .png).flatMap(NSBitmapImageRep.init(data:))?.pixelsWide }

    func testCopiesOnlyNewCaptures() async throws {
        try capture("Existing.png", image(width: 10))
        try await start()
        let shot = try image(width: 20)
        try image(width: 30).write(to: folder.appending(path: "Download.png"))
        try capture("Shot.png", shot)
        try await wait { !self.presented.isEmpty }
        XCTAssertEqual(presented, ["Shot.png"])
        XCTAssertEqual(pasteboard.data(forType: .png), shot, "the saved bytes are copied unchanged")

        // A renamed capture and other displays' files leave the clipboard alone.
        try FileManager.default.moveItem(at: folder.appending(path: "Shot.png"), to: folder.appending(path: "Renamed.png"))
        try capture("Shot (2).png", image(width: 40))
        try capture("Next.jpg", image(width: 50, type: .jpeg))
        try await wait { self.presented.count > 1 }
        XCTAssertEqual(presented, ["Shot.png", "Next.jpg"])
        XCTAssertEqual(copiedWidth, 50, "other formats are copied as PNG")
    }

    func testWaitsForALateCaptureMark() async throws {
        try await start()
        let url = folder.appending(path: "Late.png")
        try image(width: 12).write(to: url)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(presented.isEmpty)
        mark(url)
        try await wait { self.presented == ["Late.png"] }
    }

    func testOldCapturesMovedInAreIgnored() throws {
        try capture("Old.png", image(width: 10))
        let url = folder.appending(path: "Old.png")
        guard case .ready = Screenshot.read(url) else { return XCTFail("a new capture is read") }
        guard case .ignored = Screenshot.read(url, now: Date().addingTimeInterval(60)) else { return XCTFail("an old one is not") }
    }

    func testMissingFolderKeepsAppleThumbnail() async throws {
        try FileManager.default.removeItem(at: folder)
        copier = ScreenshotCopier(locate: { self.folder }, pasteboard: pasteboard, preference: preference, present: { _ in })
        var blocked = false
        copier.onStatus = { blocked = $0.phase == .blocked }
        copier.start()
        try await wait { blocked }
        XCTAssertNil(thumbnailShown)
    }

    func testThumbnailPreferenceIsRestoredAcrossRestart() async throws {
        try await start()
        XCTAssertEqual(thumbnailShown, false)
        preference.takeOver() // Relaunched after an unexpected exit.
        copier.stop()
        XCTAssertNil(thumbnailShown, "an absent key is absent again")

        thumbnailShown = true
        preference.takeOver()
        XCTAssertEqual(thumbnailShown, false)
        preference.restore()
        XCTAssertEqual(thumbnailShown, true)

        thumbnailShown = false // Already off by choice.
        preference.takeOver()
        preference.restore()
        XCTAssertEqual(thumbnailShown, false)
    }

    func testNamesAndSizes() {
        XCTAssertEqual(Screenshot.mainDisplayName(for: "Screenshot 2026-12-22 at 9.15.55\u{202F}AM (2).png"), "Screenshot 2026-12-22 at 9.15.55\u{202F}AM.png")
        XCTAssertNil(Screenshot.mainDisplayName(for: "Screenshot 2026-12-22 at 9.15.55\u{202F}AM.png"))
        XCTAssertEqual(ScreenshotThumbnailView.size(for: NSSize(width: 520, height: 260)), NSSize(width: 240, height: 120))
        XCTAssertEqual(ScreenshotThumbnailView.size(for: NSSize(width: 13, height: 7)), NSSize(width: 96, height: 64))
        XCTAssertFalse(Tweak.copyScreenshots.defaultEnabled)
        XCTAssertTrue(SettingsTab.files.matches("screenshot"))
    }
}
