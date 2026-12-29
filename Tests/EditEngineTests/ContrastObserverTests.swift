import AppKit
import Combine
import os
import XCTest
@testable import PhotoApp

/// The plumbing of `ContrastObserver`: notification -> flag re-read -> windows nudged only on a real change. (Whether the real system posts it
/// and whether the nudge repaints is a live check, not made here.)
@MainActor
final class ContrastObserverTests: XCTestCase {
    private func make(_ flag: OSAllocatedUnfairLock<Bool>, center: NotificationCenter, refreshes: OSAllocatedUnfairLock<Int>,
                      delays: [TimeInterval] = []) -> ContrastObserver {
        ContrastObserver(read: { flag.withLock { $0 } }, refresh: { refreshes.withLock { $0 += 1 } }, center: center, rereadDelays: delays)
    }

    func testReadsTheFlagAtStartAndFollowsRealChangesOnly() {
        let center = NotificationCenter()
        let flag = OSAllocatedUnfairLock(initialState: false), refreshes = OSAllocatedUnfairLock(initialState: 0)
        let observer = make(flag, center: center, refreshes: refreshes)
        observer.start()
        defer { observer.stop() }
        XCTAssertFalse(observer.highContrast)

        flag.withLock { $0 = true }
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(observer.highContrast)
        XCTAssertEqual(refreshes.withLock { $0 }, 1)

        // Another display option changed (flag the same): re-read, but nothing to repaint.
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(refreshes.withLock { $0 }, 1)

        flag.withLock { $0 = false }
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(observer.highContrast)
        XCTAssertEqual(refreshes.withLock { $0 }, 2)
    }

    func testObjectWillChangeFiresOnlyWhenTheFlagReallyChanges() {
        let center = NotificationCenter()
        let flag = OSAllocatedUnfairLock(initialState: false), refreshes = OSAllocatedUnfairLock(initialState: 0)
        let observer = make(flag, center: center, refreshes: refreshes)
        var announced = 0
        var valueSeenInsideTheAnnouncement: Bool?
        let sub = observer.objectWillChange.sink { announced += 1; valueSeenInsideTheAnnouncement = observer.highContrast }
        defer { sub.cancel() }
        observer.systemSettingChanged()
        XCTAssertEqual(announced, 0, "unchanged flag: no announcement")
        flag.withLock { $0 = true }
        observer.systemSettingChanged()
        XCTAssertEqual(announced, 1)
        XCTAssertEqual(valueSeenInsideTheAnnouncement, false, "announced BEFORE the flag flips (willChange), like @Published")
        XCTAssertTrue(observer.highContrast, "the new value is in place by the time a view re-reads it")
        observer.systemSettingChanged()
        XCTAssertEqual(announced, 1, "a second read of the same value announces nothing")
    }

    func testTwoNudgesBeforeTheRestoreStillEndOnTheRealAppearance() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.appearance = NSAppearance(named: .darkAqua)
        ContrastObserver.nudgeWindows()
        ContrastObserver.nudgeWindows()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(window.appearance?.name, .darkAqua, "a second nudge must not save the temporary appearance as the real one")
    }

    func testAFlagThatStillReadsOldAtNotificationTimeIsPickedUpByTheDelayedReread() {
        let center = NotificationCenter()
        let flag = OSAllocatedUnfairLock(initialState: true), refreshes = OSAllocatedUnfairLock(initialState: 0)
        let observer = make(flag, center: center, refreshes: refreshes, delays: [0.05])
        observer.start()
        defer { observer.stop() }
        XCTAssertTrue(observer.highContrast)
        // The system posts the change while the flag still reads true; it flips a moment later.
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        XCTAssertEqual(refreshes.withLock { $0 }, 0)
        flag.withLock { $0 = false }
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(observer.highContrast)
        XCTAssertEqual(refreshes.withLock { $0 }, 1, "the delayed re-read saw the real value and repainted")
    }

    func testStartRereadsTheFlagInCaseItChangedBeforeLaunchFinished() {
        let center = NotificationCenter()
        let flag = OSAllocatedUnfairLock(initialState: false), refreshes = OSAllocatedUnfairLock(initialState: 0)
        let observer = make(flag, center: center, refreshes: refreshes)   // the first read: off
        flag.withLock { $0 = true }                                        // the user flips it before start()
        observer.start()
        defer { observer.stop() }
        XCTAssertTrue(observer.highContrast)
        XCTAssertEqual(refreshes.withLock { $0 }, 1)
    }

    func testStartTwiceListensOnceAndStopStopsListening() {
        let center = NotificationCenter()
        let flag = OSAllocatedUnfairLock(initialState: false), refreshes = OSAllocatedUnfairLock(initialState: 0)
        let observer = make(flag, center: center, refreshes: refreshes)
        observer.start(); observer.start()
        flag.withLock { $0 = true }
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(refreshes.withLock { $0 }, 1, "a second start() must not add a second observer")

        observer.stop()
        flag.withLock { $0 = false }
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(observer.highContrast, "stopped: no further reads")
        XCTAssertEqual(refreshes.withLock { $0 }, 1)
    }

    func testNudgeLeavesEveryWindowsAppearanceAsItWas() {
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 50, height: 50), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        ContrastObserver.nudgeWindows()
        XCTAssertEqual(window.appearance?.name, .vibrantDark, "changed for one turn, so SwiftUI sees a real change")
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(window.appearance?.name, .darkAqua)
        let bare = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 50, height: 50), styleMask: [.borderless], backing: .buffered, defer: false)
        bare.orderFrontRegardless()
        defer { bare.orderOut(nil) }
        ContrastObserver.nudgeWindows()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNil(bare.appearance, "a window that follows the app keeps following it")
    }

    func testThemeAndLaunchUseTheObserver() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let theme = try String(contentsOf: root.appendingPathComponent("Sources/UI/Theme.swift"), encoding: .utf8)
        let delegate = try String(contentsOf: root.appendingPathComponent("Sources/App/AppDelegate.swift"), encoding: .utf8)
        XCTAssertTrue(theme.contains("ContrastObserver.shared.highContrast"))
        let code = delegate.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        XCTAssertTrue(code.contains("ContrastObserver.shared.start()"), "wired in code, not only in a comment")
    }
}
