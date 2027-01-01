import Foundation

struct RobotDevice: Equatable, Sendable {
    let id: UUID
    let name: String
    let rssi: Int?

    var spokenName: String {
        guard let match = name.wholeMatch(of: /CaRot(-[0-9A-Fa-f]{4})?/) else { return name }
        return ProductName.spoken + (match.1 ?? "")
    }
}

enum RobotBluetoothState: Sendable {
    case unknown, resetting, unsupported, unauthorized, poweredOff, poweredOn
}

enum RobotLinkFailure: Error, Equatable, Sendable {
    case bluetoothUnavailable(RobotBluetoothState)
    case disconnected, timedOut, cancelled, notReady, expired
    case protocolMismatch, invalidData, saveFailed, valueMismatch, authenticationFailed
}

enum RobotTransportEvent: Sendable {
    case bluetooth(state: RobotBluetoothState)
    case discovered(RobotDevice)
    case gattReady(attempt: UUID)
    case disconnected(attempt: UUID, reason: RobotLinkFailure)
    case value(attempt: UUID, characteristic: RobotCharacteristic, data: Data)
    case notifyReady(attempt: UUID)
    case readyToWrite(attempt: UUID)
    case failed(attempt: UUID, reason: RobotLinkFailure)
}

@MainActor
protocol RobotTransport: AnyObject {
    var events: AsyncStream<RobotTransportEvent> { get }
    var canSendWriteWithoutResponse: Bool { get }
    func start()
    /// Retrieves the selected UUID, falling back to service-filtered discovery if absent.
    func retrieve(_ id: UUID)
    func scan()
    func stopScan()
    func connect(_ id: UUID, attempt: UUID)
    func disconnect(attempt: UUID)
    func read(_ characteristic: RobotCharacteristic, attempt: UUID)
    func setStatusNotify(_ enabled: Bool, attempt: UUID)
    func writeCommand(_ data: Data, attempt: UUID)
    /// Discards the old manager. A new power-state event precedes further connections.
    func invalidate()
}

enum RobotLinkState: Equatable, Sendable {
    case unselected
    case unavailable(RobotBluetoothState)
    case searching, connecting, preparing, connected
    case reconnecting(RobotLinkFailure)
    case suspended, unsupported
}

/// Recorded synchronously at the BLE write boundary, before send's continuation resumes.
struct RobotAutomaticWrite: Equatable, Sendable {
    let token: UUID
    let command: RobotCommand
    let at: TimeInterval
    let priority: RobotCommandPriority
}

struct RobotLinkSnapshot: Equatable, Sendable {
    var state: RobotLinkState = .unselected
    var device: RobotDevice?
    var discoveredDevices: [RobotDevice] = []
    var info: RobotInfo?
    var status: RobotStatus?
    var calibration: RobotCalibration?
    var limits: RobotLimits?
    var statusReceivedAt: TimeInterval?
    var motionAvailable = false
    // A wake grace period affects automatic motion only. STOP, calibration and volume stay available.
    var wakeMotionDeadline: TimeInterval = 0
    var failure: RobotLinkFailure?
    var connectionID: UUID?
    var automaticWrite: RobotAutomaticWrite?
}

enum RobotCommandPriority: Int, Comparable, Sendable {
    case manualStop, heartbeat, volume, calibration, toolMotion, automaticSettlement, motion, tracking, idleMotion, idlePowerOff
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Short-lived motion writes: capped to 0.3 s in the queue and discarded when a STATUS
    /// recovery starts. Exhaustive so a new priority must be classified here. This is a
    /// property of the lane, unlike RobotCommand.isMotionCommand which classifies payloads.
    var isMotionLane: Bool {
        switch self {
        case .toolMotion, .automaticSettlement, .motion, .tracking, .idleMotion, .idlePowerOff: true
        case .manualStop, .heartbeat, .volume, .calibration: false
        }
    }

    /// Lanes whose written MOVE is recorded as automatic, so a later automatic MOVE can take over from it.
    var isAutomatic: Bool {
        switch self {
        case .tracking, .idleMotion: true
        case .manualStop, .heartbeat, .volume, .calibration, .toolMotion, .automaticSettlement, .motion, .idlePowerOff: false
        }
    }
}

extension RobotLinkSnapshot {
    /// A STATUS older than this no longer describes the robot's pose. RobotLink starts
    /// recovery at this age and stops admitting motion.
    static let statusFreshness: TimeInterval = 1

    /// Connected, motion admitted by the link, bound to a connection, with a fresh STATUS.
    /// Motion's resynchronization gate is a separate coordinator-local condition.
    func isMotionReady(at now: TimeInterval) -> Bool {
        state == .connected && motionAvailable && now >= wakeMotionDeadline && connectionID != nil && hasFreshStatus(at: now)
    }

    /// The robot reports that its paired volume key can be pressed. Independent of neck motion.
    func isVolumeReady(at now: TimeInterval) -> Bool {
        state == .connected && connectionID != nil && hasFreshStatus(at: now)
            && info.map { $0.capabilities & RobotInfo.volumeCapability != 0 } == true
            && status?.flags.contains(.volumeReady) == true
    }

    private func hasFreshStatus(at now: TimeInterval) -> Bool {
        statusReceivedAt.map { now - $0 < Self.statusFreshness - 0.000_001 } == true
    }
}

@MainActor
protocol RobotLinkControlling: AnyObject {
    var snapshot: RobotLinkSnapshot { get }
    func updates() -> AsyncStream<RobotLinkSnapshot>
    func start()
    func select(_ device: RobotDevice)
    func resume()
    func suspend()
    func setApplicationActive(_ active: Bool)
    func holdWakeMotion()
    func disconnectByUser()
    func send(_ command: RobotCommand, priority: RobotCommandPriority,
              token: UUID, expiresAt: TimeInterval) async throws
    /// One volume key press. `isCurrent` is checked at the BLE write boundary, so a press that
    /// waited for BLE capacity is dropped if the volume or the turn has changed meanwhile.
    func sendVolume(_ key: VolumeKey, token: UUID, expiresAt: TimeInterval,
                    isCurrent: @escaping @MainActor () -> Bool) async throws
    /// A single current-pose MOVE tied to the last written automatic owner, also allowed while inactive.
    func settleAutomaticMotion(replacing owner: UUID, token: UUID, expiresAt: TimeInterval) async throws
    func invalidate(_ token: UUID)
    func read(_ characteristic: RobotCharacteristic) async throws -> Data
}

extension RobotLinkControlling {
    /// For links without a write queue: the check and the write happen together.
    func sendVolume(_ key: VolumeKey, token: UUID, expiresAt: TimeInterval,
                    isCurrent: @escaping @MainActor () -> Bool) async throws {
        guard isCurrent() else { throw RobotLinkFailure.cancelled }
        try await send(.volume(key), priority: .volume, token: token, expiresAt: expiresAt)
    }
}
