import AppIntents
import UIKit

struct WakeOnDockIntent: AppIntent {
    static let title: LocalizedStringResource = "ドックでCaRotを起こす"
    static let description = IntentDescription("充電時に使います。選んだロボットにBluetoothで接続しているときだけCaRotを起こします。")
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]

    @MainActor
    func perform() async throws -> some IntentResult {
        await WakeRequest.shared.dock(.live()) {
            if UIApplication.shared.applicationState != .active {
                guard systemContext.currentMode.canContinueInForeground else { throw CancellationError() }
                try await continueInForeground(alwaysConfirm: false)
            }
        }
        return .result()
    }
}

struct WakeCaRotIntent: AppIntent {
    static let title: LocalizedStringResource = "CaRotを起こす"
    static let description = IntentDescription("充電やロボットの接続にかかわらず、CaRotを起こして会話を始めます。")
    static let supportedModes: IntentModes = .foreground(.immediate)
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @MainActor
    func perform() async throws -> some IntentResult {
        try Task.checkCancellation()
        WakeRequest.shared.manual()
        return .result()
    }
}

// The widget shares the intent type. Only the foreground app handles a manual wake.
extension OpenCaRotIntent {
    @MainActor
    func perform() async throws -> some IntentResult {
        try Task.checkCancellation()
        WakeRequest.shared.manual()
        return .result()
    }
}

struct CaRotShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: WakeCaRotIntent(), phrases: ["\(.applicationName)を起こす"],
                    shortTitle: "CaRotを起こす", systemImageName: "cat")
        AppShortcut(intent: WakeOnDockIntent(), phrases: ["ドックで\(.applicationName)を起こす"],
                    shortTitle: "ドックでCaRotを起こす", systemImageName: "bolt.circle")
    }
}

/// WidgetKit supplies a user activity with the widget kind, without a public URL scheme.
final class CaRotAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        if session.role == .windowApplication { configuration.delegateClass = CaRotSceneDelegate.self }
        return configuration
    }
}

final class CaRotSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        for activity in options.userActivities { WakeRequest.shared.widget(activity) }
    }

    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        WakeRequest.shared.widget(userActivity)
    }
}
