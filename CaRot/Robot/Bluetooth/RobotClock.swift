import Foundation

@MainActor
protocol RobotClock: AnyObject {
    var now: TimeInterval { get }
    func sleep(until deadline: TimeInterval) async throws
}

@MainActor
final class SystemRobotClock: RobotClock {
    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    func sleep(until deadline: TimeInterval) async throws {
        try await Task.sleep(for: .seconds(max(0, deadline - now)))
    }
}

extension Duration {
    /// Seconds, for clocks and deadlines measured with TimeInterval.
    var timeInterval: TimeInterval { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
