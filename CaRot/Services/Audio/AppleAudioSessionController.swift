import AVFAudio
import Foundation

protocol AudioSessionDriving: AnyObject, Sendable {
    var notificationObject: AnyObject { get }
    var outputVolume: Float { get }
    func observeOutputVolume(_ handler: @escaping @Sendable () -> Void) -> NSKeyValueObservation

    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws
    func setActive(
        _ active: Bool,
        options: AVAudioSession.SetActiveOptions
    ) throws
}

actor AppleAudioSessionController: AudioSessionControlling {
    nonisolated var events: AsyncStream<AudioSessionEvent> {
        eventSource.makeStream()
    }

    nonisolated var outputVolume: Float { session.outputVolume }

    private let session: any AudioSessionDriving
    private nonisolated let eventSource: AudioSessionEventSource

    init() {
        self.init(
            session: LiveAudioSessionDriver(),
            notifications: .default
        )
    }

    init(
        session: any AudioSessionDriving,
        notifications: NotificationCenter
    ) {
        self.session = session
        eventSource = AudioSessionEventSource(
            notifications: notifications,
            session: session
        )
    }

    func activate() async throws {
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP]
            )
            try session.setActive(true, options: [])
            eventSource.publish(.outputVolumeChanged)
        } catch {
            throw ConversationServiceError.audioSessionFailed
        }
    }

    func deactivate() async {
        try? session.setActive(
            false,
            options: [.notifyOthersOnDeactivation]
        )
    }
}

private final class AudioSessionEventSource: @unchecked Sendable {
    private let lock = NSLock()
    private let notifications: NotificationCenter
    private let session: any AudioSessionDriving
    private let eventHub = AudioSessionEventBroadcastHub()
    private var observation: AudioSessionNotificationObservation?

    init(
        notifications: NotificationCenter,
        session: any AudioSessionDriving
    ) {
        self.notifications = notifications
        self.session = session
    }

    func makeStream() -> AsyncStream<AudioSessionEvent> {
        let stream = eventHub.makeStream()
        lock.withLock {
            guard observation == nil else { return }
            observation = AudioSessionNotificationObservation(
                notifications: notifications,
                session: session,
                eventHub: eventHub
            )
        }
        return stream
    }

    func publish(_ event: AudioSessionEvent) { eventHub.publish(event) }

    deinit {
        observation = nil
        eventHub.finish()
    }
}

final class AudioSessionEventBroadcastHub: @unchecked Sendable {
    private struct Subscriber {
        let id: UUID
        let continuation: AsyncStream<AudioSessionEvent>.Continuation
    }

    private let lock = NSLock()
    private var subscribers: [Subscriber] = []
    private var isFinished = false

    var subscriberCount: Int {
        lock.withLock { subscribers.count }
    }

    func makeStream() -> AsyncStream<AudioSessionEvent> {
        let id = UUID()
        let pair = AsyncStream<AudioSessionEvent>.makeStream()
        pair.continuation.onTermination = { [weak self] _ in
            self?.removeSubscriber(id: id)
        }

        let shouldFinish = lock.withLock {
            guard !isFinished else { return true }
            subscribers.append(.init(
                id: id,
                continuation: pair.continuation
            ))
            return false
        }
        if shouldFinish {
            pair.continuation.finish()
        }
        return pair.stream
    }

    func publish(_ event: AudioSessionEvent) {
        let continuations = lock.withLock {
            subscribers.map(\.continuation)
        }
        for continuation in continuations {
            continuation.yield(event)
        }
    }

    func finish() {
        let continuations = lock.withLock {
            guard !isFinished else {
                return [AsyncStream<AudioSessionEvent>.Continuation]()
            }
            isFinished = true
            let continuations = subscribers.map(\.continuation)
            subscribers.removeAll()
            return continuations
        }
        for continuation in continuations {
            continuation.finish()
        }
    }

    private func removeSubscriber(id: UUID) {
        lock.withLock {
            subscribers.removeAll { $0.id == id }
        }
    }
}

// AVFAudio constructs both contexts. Tests exercise the same notification keys with stand-ins.
protocol AudioDeactivationContext {
    var source: AVAudioSession.DeactivationSource { get }
}

protocol AudioResumptionContext {
    var recommendation: AVAudioSession.ResumptionRecommendation { get }
}

extension AVAudioSession.DeactivationContext: AudioDeactivationContext {}
extension AVAudioSession.ResumptionContext: AudioResumptionContext {}

private final class AudioSessionNotificationObservation: @unchecked Sendable {
    private let notifications: NotificationCenter
    private let observerTokens: [NSObjectProtocol]
    private let volumeObservation: NSKeyValueObservation

    init(
        notifications: NotificationCenter,
        session: any AudioSessionDriving,
        eventHub: AudioSessionEventBroadcastHub
    ) {
        self.notifications = notifications
        let object = session.notificationObject
        volumeObservation = session.observeOutputVolume { [eventHub] in
            eventHub.publish(.outputVolumeChanged)
        }
        observerTokens = [
            notifications.addObserver(
                forName: AVAudioSession.didBecomeInactiveNotification,
                object: object,
                queue: nil
            ) { [eventHub] notification in
                // Our own deactivate() also posts this notification. Only a system interruption pauses the UI.
                guard let context = notification.userInfo?[AVAudioSession.deactivationContextKey]
                    as? any AudioDeactivationContext, context.source == .system else { return }
                eventHub.publish(.interruptionBegan)
            },
            notifications.addObserver(
                forName: AVAudioSession.resumptionRecommendationNotification,
                object: object,
                queue: nil
            ) { [eventHub] notification in
                guard let context = notification.userInfo?[AVAudioSession.resumptionContextKey]
                    as? any AudioResumptionContext else { return }
                eventHub.publish(.interruptionEnded(shouldResume: context.recommendation == .shouldResume))
            },
            notifications.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: object,
                queue: nil
            ) { [eventHub] notification in
                guard Self.isPublishedRouteChange(notification) else { return }
                eventHub.publish(.routeChanged)
            },
        ]
    }

    deinit {
        volumeObservation.invalidate()
        for token in observerTokens {
            notifications.removeObserver(token)
        }
    }

    private static func isPublishedRouteChange(
        _ notification: Notification
    ) -> Bool {
        guard let reason = unsignedInteger(
            notification.userInfo?[AVAudioSessionRouteChangeReasonKey]
        ) else {
            return false
        }

        switch reason {
        // With Bluetooth A2DP, our own activation and deactivation post a configuration change on the same output.
        case AVAudioSession.RouteChangeReason.categoryChange.rawValue,
             AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue:
            return false
        case AVAudioSession.RouteChangeReason.unknown.rawValue,
             AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue,
             AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
             AVAudioSession.RouteChangeReason.override.rawValue,
             AVAudioSession.RouteChangeReason.wakeFromSleep.rawValue,
             AVAudioSession.RouteChangeReason.noSuitableRouteForCategory.rawValue:
            return true
        default:
            return false
        }
    }

    private static func unsignedInteger(_ value: Any?) -> UInt? {
        (value as? NSNumber)?.uintValue
    }
}

/// A hardware format change can stop one engine without changing the selected ports.
/// Only schedule work here. AVFAudio must not tear down the engine on its notification queue.
final class AudioEngineConfigurationObserver {
    private let token: NSObjectProtocol

    init(engine: AVAudioEngine, onChange: @escaping @Sendable () -> Void) {
        token = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in onChange() }
    }

    deinit { NotificationCenter.default.removeObserver(token) }
}

private final class LiveAudioSessionDriver: AudioSessionDriving {
    private let session: AVAudioSession

    var notificationObject: AnyObject { session }
    var outputVolume: Float { session.outputVolume }

    func observeOutputVolume(_ handler: @escaping @Sendable () -> Void) -> NSKeyValueObservation {
        session.observe(\.outputVolume) { _, _ in handler() }
    }

    init(session: AVAudioSession = .sharedInstance()) {
        self.session = session
    }

    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws {
        try session.setCategory(category, mode: mode, options: options)
    }

    func setActive(
        _ active: Bool,
        options: AVAudioSession.SetActiveOptions
    ) throws {
        try session.setActive(active, options: options)
    }
}
