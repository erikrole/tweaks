import ApplicationServices
import XCTest
@testable import Tweaks

/// Regression tests for the independent 0.1.14 review (Accessibility group).
/// All are pure-predicate tests: none drives Accessibility, moves a window or touches
/// Notification Center.
final class ReviewAccessibilityTests: XCTestCase {
    // MARK: Finding 20 — green-button restore for size-capped windows

    private let original = CGRect(x: 200, y: 150, width: 900, height: 600)
    private let target = CGRect(x: 0, y: 25, width: 1728, height: 1055)
    /// An app that caps its windows at 1400×900.
    private let capped = CGRect(x: 0, y: 25, width: 1400, height: 900)

    @MainActor
    func testClickOnCappedFillRestoresTheOriginal() {
        XCTAssertEqual(GreenButtonFill.decision(frame: capped, target: target, saved: original, achieved: capped),
                       .restore(original))
        // Without the achieved frame the old behaviour would refill and overwrite.
        XCTAssertEqual(GreenButtonFill.decision(frame: capped, target: target, saved: nil, achieved: capped),
                       .fill(save: capped))
    }

    @MainActor
    func testRefillKeepsTheOriginalUntilRestored() {
        let movedByUser = CGRect(x: 50, y: 60, width: 700, height: 500)
        XCTAssertEqual(GreenButtonFill.decision(frame: movedByUser, target: target, saved: original, achieved: capped),
                       .fill(save: original))
    }

    @MainActor
    func testClickPassesThroughWhenNothingChanged() {
        XCTAssertFalse(GreenButtonFill.frameChanged(before: original, after: original, wrote: false), "failed write")
        XCTAssertFalse(GreenButtonFill.frameChanged(before: original, after: nil, wrote: false), "failed write and read")
        XCTAssertTrue(GreenButtonFill.frameChanged(before: original, after: capped, wrote: false), "partial write moved it")
        XCTAssertTrue(GreenButtonFill.frameChanged(before: original, after: original, wrote: true))
        XCTAssertTrue(GreenButtonFill.frameChanged(before: original, after: nil, wrote: true))
    }

    // MARK: Finding 36 — Shortcuts running banner

    func testOnlyTheRunningBannerCounts() {
        XCTAssertTrue(NotificationCloser.isShortcutRunning("Shortcuts, Morning Routine, Running…"))
        XCTAssertTrue(NotificationCloser.isShortcutRunning("Shortcuts, Morning Routine, Running..."))
        XCTAssertTrue(NotificationCloser.isShortcutRunning("Shortcuts, Running"))
        XCTAssertFalse(NotificationCloser.isShortcutRunning("Shortcuts, Morning Routine, There was a problem running the shortcut"))
        XCTAssertFalse(NotificationCloser.isShortcutRunning("Shortcuts, Morning Routine, Stopped running"))
        XCTAssertFalse(NotificationCloser.isShortcutRunning("Shortcuts, Morning Routine, Running failed"))
        XCTAssertFalse(NotificationCloser.isShortcutRunning("Shortcuts running"))
        XCTAssertFalse(NotificationCloser.isShortcutRunning("Messages, Katie, Running…"))
    }

    // MARK: Finding 37 — Clear Notifications reports what remains

    func testClearStopsWhenAPassClosesNothingAndReportsRemaining() {
        var calls = 0
        let result = NotificationCloser.clear(maxPasses: 8, visible: { calls += 1; return ["stuck", "stuck"] },
                                              close: { _ in false })
        XCTAssertEqual(result, .init(closed: 0, remaining: 2))
        XCTAssertEqual(calls, 1, "no repeated passes when nothing can be closed")
    }

    func testClearFollowsRevealedStacks() {
        var screens: [[String]] = [["stack"], ["a", "b"], []]
        let result = NotificationCloser.clear(maxPasses: 8, visible: { screens.isEmpty ? [] : screens.removeFirst() },
                                              close: { _ in true })
        XCTAssertEqual(result, .init(closed: 3, remaining: 0))
    }

    func testClearIsBoundedAndCountsRemaining() {
        var pass = 0
        let result = NotificationCloser.clear(maxPasses: 2, visible: { pass += 1; return ["n\(pass)"] },
                                              close: { _ in true })
        XCTAssertEqual(result, .init(closed: 2, remaining: 1))
    }

    func testFollowUpPassesAreBounded() {
        let cleared = NotificationCloser.ClearResult(closed: 1, remaining: 0)
        XCTAssertTrue(NotificationCloser.shouldFollowUp(after: cleared, attempt: 0))
        XCTAssertFalse(NotificationCloser.shouldFollowUp(after: cleared, attempt: NotificationCloser.followUpPasses))
        XCTAssertFalse(NotificationCloser.shouldFollowUp(after: .init(closed: 0, remaining: 3), attempt: 0))
    }

    // MARK: Finding 45 — window layouts need known window state

    func testUnsupportedStateReadsAsNotSetButFailuresAreUnknown() {
        XCTAssertEqual(AX.flagState(result: .success, value: kCFBooleanTrue), true)
        XCTAssertEqual(AX.flagState(result: .success, value: kCFBooleanFalse), false)
        XCTAssertNil(AX.flagState(result: .success, value: "yes" as CFString))
        XCTAssertEqual(AX.flagState(result: .attributeUnsupported, value: nil), false, "apps without AXFullScreen must still restore")
        XCTAssertEqual(AX.flagState(result: .noValue, value: nil), false)
        XCTAssertNil(AX.flagState(result: .cannotComplete, value: nil), "timeout")
        XCTAssertNil(AX.flagState(result: .failure, value: nil))
        XCTAssertNil(AX.flagState(result: .invalidUIElement, value: nil))
        XCTAssertNil(AX.flagState(result: .apiDisabled, value: nil))
    }

    func testLayoutsSkipWindowsWithUnknownState() {
        XCTAssertTrue(LayoutDisplay.canArrange(minimized: false, fullScreen: false))
        XCTAssertFalse(LayoutDisplay.canArrange(minimized: nil, fullScreen: false))
        XCTAssertFalse(LayoutDisplay.canArrange(minimized: false, fullScreen: nil))
        XCTAssertFalse(LayoutDisplay.canArrange(minimized: true, fullScreen: false))
        XCTAssertFalse(LayoutDisplay.canArrange(minimized: false, fullScreen: true))
    }
}
