import AppIntents

/// A fixed destination lets the control open the conversation without a configuration prompt.
enum CaRotDestination: String, AppEnum {
    case conversation

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "CaRotの画面")
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .conversation: "会話"
    ]
}

/// Both targets describe the control. Only the app can own the live conversation.
struct OpenCaRotIntent: OpenIntent {
    static let title: LocalizedStringResource = "CaRotを起こす"
    static let isDiscoverable = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    static let supportedModes: IntentModes = .foreground(.immediate)
    static let allowedExecutionTargets: IntentExecutionTargets = .main

    @Parameter(title: "画面", default: .conversation)
    var target: CaRotDestination
}
