import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Hermes の指示どおりに、首・表情・音量・前面カメラを今の返答のターンで動かす。
struct RobotDeviceActionPerformer: Sendable {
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

    func perform(_ actions: HermesDeviceActions) async throws -> HermesDeviceFeedback {
        var result = HermesDeviceFeedback()
        try Task.checkCancellation()
        if let move = actions.moveHead { await reserve(move) }
        if let face = actions.express { await reserve(face) }
        // 撮影と重なったら撮影だけにする。写真の答えを待つ間に音量だけが変わらない。
        if actions.look != true, let request = actions.volume, request != .invalid {
            result.volume = try await volume?.adjust(request) ?? .unavailable
        }
        if actions.look == true {
            let (message, image) = try await capture()
            result.jpeg = image.flatMap(Self.jpeg)
            result.cameraMessage = image != nil && result.jpeg == nil ? "カメラの画像を送信できませんでした。" : message
        }
        try Task.checkCancellation()
        return result
    }

    // 呼び出し元のターンは、main actor へ移る前に取る。読めない指示・古いターン・取消の後は、何も予約せず返事も失敗させない。

    private func reserve(_ move: HermesDeviceActions.Movement) async {
        await ReplyTraceContext.withTool(.moveHead) {
            guard let turn = MotionTurnContext.current, let request = move.request else { return }
            await MainActor.run {
                if !Task.isCancelled { _ = motion.reserve(request, for: turn) }
            }
        }
    }

    private func reserve(_ face: HermesDeviceActions.Expression) async {
        await ReplyTraceContext.withTool(.express) {
            guard let turn = MotionTurnContext.current else { return }
            await MainActor.run {
                if !Task.isCancelled { _ = expressions.reserve(face.request, for: turn) }
            }
        }
    }

    private func capture() async throws -> (message: String, image: CGImage?) {
        try await ReplyTraceContext.withTool(.look) {
            let turn = MotionTurnContext.current
            try Task.checkCancellation()
            guard let turn else { return ("この返答では画像を取得できません", nil) }
            return try await capture(for: turn)
        }
    }

    @MainActor
    private func capture(for turn: MotionTurnID) async throws -> (message: String, image: CGImage?) {
        do {
            let snapshot = try await look.capture(for: turn)
            let accepted = look.finishCapture(snapshot, for: turn)
            try Task.checkCancellation()
            guard accepted else { return ("この返答の画像取得は取り消されました", nil) }
            return ("現在の前面カメラの画像を1枚取得しました。画像をもとに返答してください。", snapshot.image)
        } catch {
            try Task.checkCancellation()
            let message = switch error as? CameraSnapshotError {
            case .permissionRequired: "画像を取得できません。アプリの設定からカメラを許可してください。"
            case .busy: "別の画像を取得中です。今回は画像を取得していません。"
            case .timedOut: "カメラの準備が間に合わず、画像を取得できませんでした。"
            case .cancelled: "この返答の画像取得は取り消されました。"
            case .unavailable, nil: "今はカメラの画像を取得できません。見えたと主張せず、会話を続けてください。"
            }
            return (message, nil)
        }
    }

    /// Encode the upright camera pixels in memory. No source file, EXIF or location metadata is copied.
    private static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
