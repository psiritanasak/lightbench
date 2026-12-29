import AppKit
import SwiftUI
import XCTest
@testable import PhotoApp

/// A transparent AppKit view under the chip that records the clicks that reach it: what the image pane would receive.
private final class ClickRecorderView: NSView {
    var downs = 0
    override func mouseDown(with event: NSEvent) { downs += 1 }
}
private struct ClickRecorder: NSViewRepresentable {
    let view: ClickRecorderView
    func makeNSView(context: Context) -> ClickRecorderView { view }
    func updateNSView(_ nsView: ClickRecorderView, context: Context) {}
}

/// The zoom chip is a button that runs its action, only the chip itself takes clicks (the margin around it and a chip without an action
/// let them through to the image pane underneath). Real SwiftUI hit testing, through synthesized mouse events.
@MainActor
final class ZoomHUDButtonTests: XCTestCase {
    private let size = NSSize(width: 300, height: 200)

    /// The chip sits bottom-right of a pane (like the app's overlay), over a recorder that fills the pane.
    private func host(onToggle: (() -> Void)?) -> (window: NSWindow, recorder: ClickRecorderView) {
        let recorder = ClickRecorderView()
        let root = ZStack(alignment: .bottomTrailing) {
            ClickRecorder(view: recorder)
            ZoomPercentageHUD(zoomScale: 6, oneToOne: 3, onToggle: onToggle)
        }
        .frame(width: size.width, height: size.height)
        .environment(\.colorScheme, .dark)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        window.orderFrontRegardless()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        return (window, recorder)
    }

    private func click(_ window: NSWindow, at point: NSPoint) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return XCTFail("no event") }
            window.sendEvent(event)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }

    /// Window coordinates (origin bottom-left) of the chip's centre: the HUD's own margin is Theme.Space.m, the chip is about 54 x 24.
    private var chipCentre: NSPoint { NSPoint(x: size.width - Theme.Space.m - 27, y: Theme.Space.m + 12) }
    private var marginPoint: NSPoint { NSPoint(x: size.width - 3, y: 3) }
    private var elsewhere: NSPoint { NSPoint(x: 40, y: 150) }

    func testClickOnTheChipRunsTheActionAndDoesNotReachThePane() {
        var taps = 0
        let (window, recorder) = host(onToggle: { taps += 1 })
        defer { window.orderOut(nil) }
        click(window, at: chipCentre)
        XCTAssertEqual(taps, 1)
        XCTAssertEqual(recorder.downs, 0, "the pane must not also get that click")
    }

    func testClicksOutsideTheChipStillReachThePane() {
        var taps = 0
        let (window, recorder) = host(onToggle: { taps += 1 })
        defer { window.orderOut(nil) }
        click(window, at: marginPoint)
        click(window, at: elsewhere)
        XCTAssertEqual(taps, 0)
        XCTAssertEqual(recorder.downs, 2, "the margin around the chip and the rest of the pane keep panning / zooming the image")
    }

    func testWithoutAnActionTheChipIsClickThrough() {
        let (window, recorder) = host(onToggle: nil)
        defer { window.orderOut(nil) }
        click(window, at: chipCentre)
        XCTAssertEqual(recorder.downs, 1, "a plain readout never takes the click away from the image")
    }
}
