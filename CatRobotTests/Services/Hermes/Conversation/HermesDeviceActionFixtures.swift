@testable import CatRobot

extension HermesDeviceActions {
    static let photo = Self(look: true, moveHead: nil, express: nil)

    static func neck(_ gesture: String, _ intensity: String = "small", repeats: Int? = 1) -> Self {
        Self(look: nil, moveHead: .init(gesture: gesture, intensity: intensity, repeats: repeats), express: nil)
    }

    static func face(_ expression: String, holdSeconds: Int? = nil) -> Self {
        Self(look: nil, moveHead: nil, express: .init(expression: expression, holdSeconds: holdSeconds))
    }
}

extension RobotDeviceActionPerformer {
    func perform(_ actions: HermesDeviceActions, in turn: MotionTurnID) async throws -> HermesDeviceFeedback {
        try await MotionTurnContext.$current.withValue(turn) { try await perform(actions) }
    }
}
