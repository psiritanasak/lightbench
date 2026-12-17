import Foundation

/// Where the background-work policy learns about Low Power Mode and heat. A protocol so tests drive it by hand.
@MainActor
protocol PowerStateProvider: AnyObject {
    var current: PowerSnapshot { get }
    /// Starts reporting changes (each report is the new full snapshot). Calling it twice replaces the first handler.
    func start(onChange: @escaping @MainActor (PowerSnapshot) -> Void)
    func stop()
}

/// The real provider: `ProcessInfo.isLowPowerModeEnabled` + `NSProcessInfoPowerStateDidChange`, `thermalState` +
/// `thermalStateDidChangeNotification`. INERT under XCTest (no observers, always nominal) so a test host never reacts to the developer's Mac.
@MainActor
final class LivePowerStateProvider: PowerStateProvider {
    private let isInert: Bool
    private var observers: [NSObjectProtocol] = []
    /// How many notification observers are installed (tests pin 0 under XCTest).
    var observerCount: Int { observers.count }

    init(isInert: Bool = CatalogDatabase.isRunningUnderXCTest) { self.isInert = isInert }

    var current: PowerSnapshot {
        guard !isInert else { return PowerSnapshot() }
        let info = ProcessInfo.processInfo
        return PowerSnapshot(lowPowerMode: info.isLowPowerModeEnabled, thermal: Self.level(info.thermalState))
    }

    func start(onChange: @escaping @MainActor (PowerSnapshot) -> Void) {
        stop()
        guard !isInert else { return }
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            let observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    onChange(self.current)
                }
            }
            observers.append(observer)
        }
    }

    func stop() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    static func level(_ state: ProcessInfo.ThermalState) -> ThermalLevel {
        switch state {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .serious
        }
    }
}
