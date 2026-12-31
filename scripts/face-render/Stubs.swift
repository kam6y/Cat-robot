// macOS レンダーハーネス用に、製品の enum だけを写したもの。ケース名と順序は製品と同じに保つ。
// - MouthPose: CatRobot/Conversation/Face/MouthPose.swift
// - FaceExpression: CatRobot/Conversation/Face/FaceExpression.swift（自動選択は ConversationViewState.swift 側にあり、描画には不要）

enum MouthPose: Equatable, Sendable {
    case closed
    case small
    case medium
    case wide
}

enum FaceExpression: String, CaseIterable, Sendable {
    case neutral, happy, curious, thinking, speaking, sleepy, surprised, sorry, sleeping
}
