import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A control response starts the assistant message: line 1 is the marker, line 2 one JSON object, line 3 onward the speech.
/// Ordinary replies are never scanned for commands. Only `look` needs the device result before the answer, so a
/// look reply's speech is discarded and answered by one follow-up; neck and face ride with the first reply's speech.
struct HermesDeviceActions: Decodable, Sendable {
    static let marker = "CAROT_ACTIONS"
    let look: Bool?
    let moveHead: Movement?
    let express: Expression?

    struct Movement: Decodable, Sendable {
        let gesture: String
        let intensity: String
        let repeats: Int?
    }

    struct Expression: Decodable, Sendable {
        let expression: String
        let holdSeconds: Int?
        enum CodingKeys: String, CodingKey { case expression, holdSeconds = "hold_seconds" }
    }

    enum CodingKeys: String, CodingKey { case look, moveHead = "move_head", express }

    /// nil は普通の返事。制御が崩れているとき、動作が無いとき、look を頼まずに言葉が無いときは throw（何も動かさない）。
    static func parse(_ text: String) throws -> (actions: Self, speech: String)? {
        let lines = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(maxSplits: 2, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.first == Substring(marker) else { return nil }
        guard lines.count >= 2, let actions = decodeActions(lines[1]) else {
            throw ConversationServiceError.modelGenerationFailed
        }
        let speech = lines.count == 3 ? lines[2].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        guard actions.look == true || !speech.isEmpty else { throw ConversationServiceError.modelGenerationFailed }
        return (actions, speech)
    }

    /// 届きかけの返事（確定前の累積）を、先頭から決められるところまで分ける（`parse` と同じ検証）。
    enum Streamed {
        /// まだ決められない（先頭が marker の途中か、JSON の行が届ききっていない）。何も出さない。
        case undecided
        /// 普通の返事。全体が話す言葉。
        case ordinary(String)
        /// 制御の返事。動作は検証済み。speech は 3 行目からの、今まで届いた言葉（look の返事では使わない）。
        case control(HermesDeviceActions, speech: String)
        /// 制御が崩れている。この区切りでは何も出さず、何も動かさない（確定した返事で決める）。
        case invalid
    }

    static func streamed(_ text: String) -> Streamed {
        let head = text.drop { $0.isWhitespace }
        guard let firstBreak = head.firstIndex(where: \.isNewline) else {
            return marker.hasPrefix(head) ? .undecided : .ordinary(text)
        }
        guard head[..<firstBreak] == Substring(marker) else { return .ordinary(text) }
        let rest = head[head.index(after: firstBreak)...]
        guard let secondBreak = rest.firstIndex(where: \.isNewline) else {
            // A whole JSON object cannot be extended into another valid line, so a decodable line is complete.
            if let actions = decodeActions(rest) { return .control(actions, speech: "") }
            return rest.utf8.count > maximumActionBytes ? .invalid : .undecided
        }
        guard let actions = decodeActions(rest[..<secondBreak]) else { return .invalid }
        let speech = rest[rest.index(after: secondBreak)...].trimmingCharacters(in: .whitespacesAndNewlines)
        return .control(actions, speech: speech)
    }

    private static let maximumActionBytes = 2_048

    /// 2 行目の JSON。大きすぎる・読めない・動作が無いものは nil。
    private static func decodeActions(_ line: Substring) -> Self? {
        guard line.utf8.count <= maximumActionBytes,
              let actions = try? JSONDecoder().decode(Self.self, from: Data(line.utf8)),
              !actions.isEmpty else { return nil }
        return actions
    }
}

// 早く始めた指示と確定した指示を、部品（look・首・表情）ごとに比べる。同じ部品はもう一度は動かさない。
extension HermesDeviceActions: Equatable {}
extension HermesDeviceActions.Movement: Equatable {
    private var request: RobotMotionRequest? {
        RobotMotionRequest(gestureName: gesture, intensityName: intensity, repeats: repeats, startsBeforeSpeech: true)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard let first = lhs.request else { return rhs.request == nil }
        guard let second = rhs.request else { return false }
        return first.gesture == second.gesture && first.amplitudeDeci == second.amplitudeDeci
            && first.effectiveRepeats == second.effectiveRepeats
    }
}
extension HermesDeviceActions.Expression: Equatable {
    private var request: FaceExpressionRequest {
        FaceExpressionRequest(expression: .normalized(expression), holdSeconds: holdSeconds ?? 3, startsBeforeSpeech: true)
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.request == rhs.request }
}

extension HermesDeviceActions {
    /// done で動かした部品を除いた残り。
    func subtracting(_ done: HermesDeviceActions?) -> HermesDeviceActions {
        HermesDeviceActions(look: look == true && done?.look != true ? true : nil,
                            moveHead: moveHead == done?.moveHead ? nil : moveHead,
                            express: express == done?.express ? nil : express)
    }

    var isEmpty: Bool { look != true && moveHead == nil && express == nil }
}

struct HermesDeviceFeedback: Sendable {
    /// 撮影の結果。首・表情の予約結果は会話に含めない。
    var cameraMessage: String?
    var jpeg: Data?
}

extension RobotConversationToolProvider {
    func perform(_ actions: HermesDeviceActions) async throws -> HermesDeviceFeedback {
        var result = HermesDeviceFeedback()
        try Task.checkCancellation()
        if let move = actions.moveHead {
            _ = try await MoveHeadTool(motion: motion, startsBeforeSpeech: true).call(arguments:
                .init(gesture: move.gesture, intensity: move.intensity, repeats: move.repeats))
        }
        if let face = actions.express {
            _ = try await ExpressTool(expressions: expressions, startsBeforeSpeech: true).call(arguments:
                .init(expression: face.expression, hold_seconds: face.holdSeconds))
        }
        if actions.look == true {
            let capture = try await LookTool(look: look).call(arguments: .init(purpose: "この返答で目の前を確認する"))
            if let image = capture.image {
                // Encode the upright camera pixels in memory. No source file, EXIF or location metadata is copied.
                let data = NSMutableData()
                if let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) {
                    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
                    if CGImageDestinationFinalize(destination) { result.jpeg = data as Data }
                }
                result.cameraMessage = result.jpeg == nil ? "カメラの画像を送信できませんでした。" : capture.message
            } else {
                result.cameraMessage = capture.message
            }
        }
        try Task.checkCancellation()
        return result
    }
}
