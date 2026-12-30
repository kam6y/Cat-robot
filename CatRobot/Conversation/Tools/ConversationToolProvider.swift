import FoundationModels

/// 会話で使う首・表情・前面カメラの操作をまとめる。
protocol ConversationToolProvider: Sendable {
    func tools() -> [any Tool]
}

struct RobotConversationToolProvider: ConversationToolProvider {
    let motion: any RobotMotionControlling
    let expressions: any FaceExpressionControlling
    let look: any LookControlling
    let volume: VolumeController?

    init(motion: any RobotMotionControlling, expressions: any FaceExpressionControlling = NoopFaceExpressionController(),
         look: any LookControlling = NoopLookController(), volume: VolumeController? = nil) {
        self.motion = motion
        self.expressions = expressions
        self.look = look
        self.volume = volume
    }

    func tools() -> [any Tool] {
        [MoveHeadTool(motion: motion), ExpressTool(expressions: expressions), LookTool(look: look)]
    }
}
