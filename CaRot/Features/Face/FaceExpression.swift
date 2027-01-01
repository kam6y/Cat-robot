import Foundation

enum FaceExpression: String, CaseIterable, Sendable {
    case neutral, happy, curious, thinking, speaking, sleepy, surprised, sorry, sleeping

    /// Hermes の express 指示で予約できる表情。sleeping は無活動の待機状態が表示するもので、ここには含めない。
    static let expressible: [Self] = allCases.filter { $0 != .sleeping }

    static func normalized(_ raw: String) -> Self {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return expressible.first { $0.rawValue == name } ?? .neutral
    }
}
