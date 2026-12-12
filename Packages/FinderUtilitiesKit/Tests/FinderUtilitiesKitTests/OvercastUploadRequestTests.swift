import Foundation
import XCTest
@testable import FinderUtilitiesKit

final class OvercastUploadRequestTests: XCTestCase {
    func testRoundTripPreservesUnicodePunctuationAndSelectionOrder() throws {
        let files = [URL(fileURLWithPath: "/tmp/Press conference ｜ Nov. 06, 2026.mp3"),
                     URL(fileURLWithPath: "/tmp/second # & ? = + %.M4A")]
        XCTAssertEqual(OvercastUploadRequest.files(from: try XCTUnwrap(OvercastUploadRequest.url(for: files))), files)
    }

    // Review finding 30: Finder's menu path serializes through `files(from:)`; it must not
    // consult the filesystem. A real directory named like audio would be detected (and the
    // URL marked as a directory) only if the parser had looked at the disk.
    func testParsingIsLexicalAndNeverInspectsTheDisk() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let folder = root.appending(path: "looks like audio.mp3")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let request = try XCTUnwrap(URL(string: "tweaks://overcast?file=" + folder.path(percentEncoded: true)))
        let parsed = try XCTUnwrap(OvercastUploadRequest.files(from: request))
        XCTAssertEqual(parsed.map(\.path), [folder.path])
        XCTAssertFalse(parsed[0].hasDirectoryPath)
        // `/private` is kept as written; only the host may resolve aliases on disk.
        let file = root.appending(path: "a.mp3")
        try Data("x".utf8).write(to: file)
        let privatePath = "/private" + file.resolvingSymlinksInPath().path.replacingOccurrences(of: "/private", with: "")
        let aliased = try XCTUnwrap(OvercastUploadRequest.files(from: XCTUnwrap(URL(string: "tweaks://overcast?file=" + privatePath))))
        XCTAssertEqual(aliased.map(\.path), [privatePath])
    }

    func testRejectsMalformedRequestsAndNonAudio() {
        for text in ["tweaks://overcast", "tweaks://overcast?file=relative.mp3", "tweaks://overcast?file=/tmp/a.mp3&url=https://evil.example",
                     "tweaks://user@overcast?file=/tmp/a.mp3", "tweaks://overcast:443?file=/tmp/a.mp3",
                     "tweaks://overcast/else?file=/tmp/a.mp3", "tweaks://overcast?file=/tmp/a.mp3#fragment",
                     "tweaks://overcast?file=/tmp/a.mp3%00.txt", "tweaks://overcast?file=/tmp/a.txt",
                     "tweaks://overcast?file=/tmp/a.mp3&file=/tmp/../tmp/a.mp3"] {
            XCTAssertNil(OvercastUploadRequest.files(from: URL(string: text)!), text)
        }
        XCTAssertNil(OvercastUploadRequest.url(for: [URL(string: "https://example.com/a.mp3")!]))
        XCTAssertNil(OvercastUploadRequest.url(for: [URL(fileURLWithPath: "/tmp/folder.mp3", isDirectory: true)]))
        XCTAssertNil(OvercastUploadRequest.url(for: (0...20).map { URL(fileURLWithPath: "/tmp/\($0).mp3") }))
    }
}
