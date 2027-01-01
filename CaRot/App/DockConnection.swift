import CoreBluetooth
import Foundation

/// Read only the system's current connections. Never start the robot control transport here.
@MainActor
struct DockConnection {
    enum Reading { case waiting, unavailable, connected([UUID]) }

    let clock: any RobotClock
    let target: () -> UUID?
    let read: () -> Reading

    static func live() -> Self {
        let reader = DockPeripheralReader()
        return Self(clock: ConversationIdleClock(), target: {
            guard OnboardingSettings().isCompleted, CBManager.authorization == .allowedAlways else { return nil }
            let preferences = RobotPreferences()
            return preferences.dockWakeSuppressed ? nil : preferences.selectedDevice?.id
        }, read: { reader.current() })
    }

    var deadline: TimeInterval { clock.now + 5 }

    func waitForMatch(until deadline: TimeInterval) async -> UUID? {
        guard let id = target() else { return nil }
        while !Task.isCancelled, clock.now < deadline, target() == id {
            let interval: TimeInterval
            switch read() {
            case .unavailable: return nil
            case .connected(let ids) where ids.contains(id):
                return clock.now < deadline && target() == id && !Task.isCancelled ? id : nil
            case .connected: interval = 0.25
            case .waiting: interval = 0.05 // Check manager readiness without querying any peripherals.
            }
            do { try await clock.sleep(until: min(deadline, clock.now + interval)) }
            catch { return nil }
        }
        return nil
    }

    /// The same reader stays alive through authentication. Never reuse the first reading.
    func isConnected(_ id: UUID) -> Bool {
        guard !Task.isCancelled, target() == id, case .connected(let ids) = read() else { return false }
        return ids.contains(id)
    }
}

@MainActor
private final class DockPeripheralReader: NSObject, @preconcurrency CBCentralManagerDelegate {
    private lazy var central = CBCentralManager(delegate: self, queue: nil,
        options: [CBCentralManagerOptionShowPowerAlertKey: false])

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        // The bounded poll samples the latest state, including resets.
    }

    func current() -> DockConnection.Reading {
        switch central.state {
        case .unknown, .resetting: return .waiting
        case .poweredOn:
            let service = CBUUID(nsuuid: RobotProtocol.serviceUUID)
            return .connected(central.retrieveConnectedPeripherals(withServices: [service]).map(\.identifier))
        default: return .unavailable
        }
    }
}
