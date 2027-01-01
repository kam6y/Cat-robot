import Foundation

enum AutomaticMotionKind { case idle, yawn, acknowledgement, tracking, settling }

/// The kind, path, caps, speed and lane of one app-timed movement. Values only:
/// MotionCoordinator owns its clock, its ticket and every write.
struct AutomaticMotionColumn {
    private enum Path {
        case travel(to: FacePose)
        /// Lowers the head by this many degrees and brings it back.
        case dip(Double)
    }

    let kind: AutomaticMotionKind
    let priority: RobotCommandPriority
    private let duration: TimeInterval
    private let start: FacePose
    private let path: Path
    private let yawCap: Double
    private let pitchCap: Double
    private let speed: UInt8

    /// Ordinary face-driven motion stays within ±3° yaw and ±2° pitch.
    static func idle(from current: FacePose, yaw: Double, pitch: Double) -> Self {
        .init(kind: .idle, priority: .idleMotion, duration: 3, start: current.capped(yaw: 3, pitch: 2),
              path: .travel(to: FacePose(yaw: yaw, pitch: pitch).capped(yaw: 3, pitch: 2)),
              yawCap: 3, pitchCap: 2, speed: 10)
    }

    /// Keeps the actual yaw. The tracking lane lets it replace an in-flight tracking MOVE.
    /// nil when the head is outside the tracking range.
    static func yawn(from current: FacePose, pitch: Double) -> Self? {
        guard current.isWithinTrackingRange else { return nil }
        return .init(kind: .yawn, priority: .tracking, duration: 3, start: current,
                     path: .travel(to: FacePose(yaw: current.yaw, pitch: pitch).capped(yaw: 45, pitch: 10)),
                     yawCap: 45, pitchCap: 10, speed: 10)
    }

    /// Nods around the tracked pose, with a smaller dip near the lower limit.
    /// nil when the head is outside the tracking range or has less than 1° left to dip.
    static func trackedAcknowledgement(from current: FacePose) -> Self? {
        let dip = min(5, current.pitch + 10)
        guard current.isWithinTrackingRange, dip >= 1 else { return nil }
        return .init(kind: .acknowledgement, priority: .tracking, duration: 0.6, start: current, path: .dip(dip),
                     yawCap: 45, pitchCap: 20, speed: 20)
    }

    /// Nods around neutral. The head can start at a manual endpoint, so recenter gently from there.
    static func neutralAcknowledgement(from current: FacePose) -> Self {
        let needsSlowApproach = abs(current.yaw) > 3 || abs(current.pitch) > 2
        return .init(kind: .acknowledgement, priority: .motion, duration: 0.6, start: FacePose(yaw: 0, pitch: 0), path: .dip(5),
                     yawCap: 45, pitchCap: 20, speed: needsSlowApproach ? 10 : 100)
    }

    /// 0...1. The last sample is exactly 1 even when the clock rounds just short of the end.
    func progress(at elapsed: TimeInterval) -> Double {
        elapsed + 0.000_001 >= duration ? 1 : max(0, elapsed / duration)
    }

    func command(at progress: Double) -> RobotCommand {
        let yaw: Double, pitch: Double
        switch path {
        case let .travel(target):
            yaw = start.yaw + (target.yaw - start.yaw) * Self.smooth(progress)
            pitch = start.pitch + (target.pitch - start.pitch) * Self.smooth(progress)
        case let .dip(amplitude):
            yaw = start.yaw
            pitch = start.pitch - (progress <= 0.5 ? amplitude * Self.smooth(progress * 2)
                                                   : amplitude * (1 - Self.smooth((progress - 0.5) * 2)))
        }
        return .move(yawDeci: .init(deciDegrees: yaw, cap: yawCap),
                     pitchDeci: .init(deciDegrees: pitch, cap: pitchCap), speed: speed)
    }

    private static func smooth(_ u: Double) -> Double { u * u * u * (u * (6 * u - 15) + 10) }
}

private extension FacePose {
    var isWithinTrackingRange: Bool { abs(yaw) <= 45 && abs(pitch) <= 10 }

    func capped(yaw yawCap: Double, pitch pitchCap: Double) -> FacePose {
        .init(yaw: max(-yawCap, min(yawCap, yaw)), pitch: max(-pitchCap, min(pitchCap, pitch)))
    }
}

extension Int16 {
    /// A protocol angle (0.1°) from degrees, limited to ±cap.
    init(deciDegrees degrees: Double, cap: Double) {
        self = Int16((Swift.max(-cap, Swift.min(cap, degrees)) * 10).rounded())
    }
}
