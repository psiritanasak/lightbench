import AppKit
import Combine
import os

/// Follows macOS "Increase contrast" while the app runs. `Theme`'s contrast-aware greys are dynamic colours that read the flag when they are
/// resolved, but a flipped setting needs two things nothing else does: the flag re-read when the system says it changed (the cached copy
/// here, lock-protected because colours can be resolved off the main thread), and the windows told to re-resolve their colours. It is also an
/// `ObservableObject` that announces a real change, for SwiftUI views that read the flag themselves (the Library grid cell's dimmed chrome).
///
/// Measured live (scratch Release build, a REAL toggle in System Settings, no relaunch, no forced redraw): Cull hint line / caption text
/// luminance 115 / 158 with the setting off, 187 / 204 on, back to 115 / 158 off again. Only the main window was looked at. NOT checked:
/// sheets, the Settings and shortcuts windows, popovers and panels during a nudge, HDR, a second display. See IMPROVEMENTS.md D132.
final class ContrastObserver: ObservableObject, @unchecked Sendable {
    static let shared = ContrastObserver()

    /// Announced (on the main actor, just BEFORE the cached flag changes) when the flag really changes, so a SwiftUI view that observes this
    /// object and reads `highContrast` in its body is re-evaluated. A plain read of the flag in a view body does not do that on its own.
    let objectWillChange = ObservableObjectPublisher()

    private let state: OSAllocatedUnfairLock<Bool>
    private let read: @Sendable () -> Bool
    private let refresh: @MainActor () -> Void
    private let center: NotificationCenter
    /// Extra re-reads after each notification. Measured live with a temporary log: when the setting was turned OFF, the first read after the
    /// notification still returned the OLD value and a later re-read returned the new one (the app had stayed bright). The delays
    /// themselves are a convention, not measured. A re-read that finds no change does nothing.
    private let rereadDelays: [TimeInterval]
    /// Touched only from the `@MainActor` methods below (which is what makes `@unchecked Sendable` sound together with the lock).
    private var token: NSObjectProtocol?

    init(read: @escaping @Sendable () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast },
         refresh: @escaping @MainActor () -> Void = ContrastObserver.nudgeWindows,
         center: NotificationCenter = NSWorkspace.shared.notificationCenter,
         rereadDelays: [TimeInterval] = [0.3, 1.5]) {
        self.read = read
        self.refresh = refresh
        self.center = center
        self.rereadDelays = rereadDelays
        self.state = OSAllocatedUnfairLock(initialState: read())
    }

    /// The last value read from the system. Safe from any thread.
    var highContrast: Bool { state.withLock { $0 } }

    /// Starts listening (main thread, once; a second call does nothing). Re-reads the flag straight away: `shared` may have been created by a
    /// colour resolving before launch finished, and a change between that first read and this call would otherwise go unseen until some
    /// later display-option notification.
    @MainActor
    func start() {
        guard token == nil else { return }
        token = center.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.notificationArrived() }
        }
        systemSettingChanged()
    }

    /// Stops listening for new notifications. Re-reads already scheduled by an earlier notification still run (harmless for the singleton).
    @MainActor
    func stop() {
        if let token { center.removeObserver(token) }
        token = nil
    }

    @MainActor
    private func notificationArrived() {
        systemSettingChanged()
        for delay in rereadDelays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated { self?.systemSettingChanged() }
            }
        }
    }

    /// Re-reads the flag; windows are only nudged when the value really changed (the system posts this notification for other display
    /// options too, such as Reduce transparency).
    @MainActor
    func systemSettingChanged() {
        let now = read()
        if now != highContrast { objectWillChange.send() }
        let changed = state.withLock { old -> Bool in
            defer { old = now }
            return old != now
        }
        if changed { refresh() }
    }

    /// Appearances to put back, by window: the REAL appearance of each window whose nudge has not been restored yet. A second nudge before
    /// the first restore must not record the temporary one as the window's own.
    @MainActor private static var pendingRestores: [ObjectIdentifier: NSAppearance?] = [:]

    /// Makes every window re-resolve its dynamic colours by changing its appearance and putting it back on the NEXT run-loop turn. Restoring
    /// in the same turn was never tried on its own (the next-turn restore and the delayed re-reads went in together), so the next-turn
    /// restore is a precaution, not a measured need.
    @MainActor
    static func nudgeWindows() {
        for window in NSApp.windows {
            let key = ObjectIdentifier(window)
            if pendingRestores[key] == nil { pendingRestores[key] = .some(window.appearance) }
            window.appearance = NSAppearance(named: .vibrantDark)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let saved = pendingRestores.removeValue(forKey: key) else { return }
                    window.appearance = saved
                }
            }
        }
    }
}
