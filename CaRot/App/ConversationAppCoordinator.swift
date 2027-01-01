import Foundation
import Observation

enum ConversationAppDestination: Equatable, Sendable {
    case onboarding
    case conversation
}

enum ConversationAppScenePhase: Equatable, Sendable {
    case active
    case inactive
    case background
}

/// 会話メニューから出す modal。どちらも開く前に会話を止め、閉じたら再開する（経路は 1 本）。
enum ConversationSheet: Equatable, Sendable {
    case settings(SettingsCategory?)
    case history
}

@MainActor
@Observable
final class ConversationAppCoordinator {
    /// 設定と履歴は会話を止めてから表示し、録音の終了と接続先の確認を待って閉じる。
    private enum SheetPhase { case closed, opening, presented, closing }
    private var sheetPhase: SheetPhase = .closed
    private(set) var sheet: ConversationSheet = .settings(nil)
    var showsVoiceSettings: Bool { sheetPhase == .presented }
    var isOpeningVoiceSettings: Bool { sheetPhase == .opening }
    private var isVoiceSettingsClosed: Bool { sheetPhase == .closed }
    /// 前面でなくなる・シートを開く・眠ると閉じる。
    private(set) var confirmsNewConversation = false
    private(set) var pendingResolution: UUID?
    @ObservationIgnored private var voiceSettingsTask: Task<Void, Never>?
    private(set) var destination: ConversationAppDestination = .onboarding
    let inactivity: ConversationInactivity
    private var isSleeping: Bool { inactivity.state == .sleeping }
    private var isConversationForeground: Bool {
        destination == .conversation && scenePhase == .active && isVoiceSettingsClosed
    }
    @ObservationIgnored private var dockRequiresTap = false
    @ObservationIgnored private var pausedBeforeSleep = false
    @ObservationIgnored private var hasBeenActive = false
    @ObservationIgnored private let wakeRequest: WakeRequest
    private var canRunConversation: Bool { isConversationForeground && !isSleeping }

    @ObservationIgnored private let viewModel: ConversationViewModel
    @ObservationIgnored private let onboardingSettings: OnboardingSettings?
    @ObservationIgnored private var needsInitialConversationStart: Bool
    @ObservationIgnored private let wakeLock: ConversationScreenWakeLock
    @ObservationIgnored private let link: (any RobotLinkControlling)?
    @ObservationIgnored private let motion: any RobotMotionControlling
    @ObservationIgnored private let faceTracking: FaceTrackingCoordinator?
    @ObservationIgnored private let expressions: any FaceExpressionControlling
    @ObservationIgnored private let camera: ConversationCamera?
    @ObservationIgnored private let look: any LookControlling
    /// 設定の「呼びかけ」を声で入力する。設定の画面にも同じものを渡す。
    @ObservationIgnored let wakePhraseRecorder: WakePhraseRecorder?
    @ObservationIgnored private var hasStartedConversation = false
    @ObservationIgnored private let settingsModel: RobotSettingsModel?
    @ObservationIgnored private var scenePhase: ConversationAppScenePhase = .active
    @ObservationIgnored private var wakeLockToken: ConversationScreenWakeLock.Token?
    @ObservationIgnored private var startIntentCounter: UInt64 = 0
    @ObservationIgnored private var activeStartIntentID: UInt64?
    @ObservationIgnored private var startTaskID: UInt64?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var pauseTask: Task<Void, Never>?
    @ObservationIgnored private var actionCounter: UInt64 = 0
    @ObservationIgnored private var actionSceneGeneration: UInt64 = 0
    @ObservationIgnored private var actionTasks: [UInt64: Task<Void, Never>] = [:]
    @ObservationIgnored private var didForwardPauseSinceActive = false
    @ObservationIgnored private var deferredPermissionPrompt = false
    private var isAwaitingCameraPermission: Bool {
        camera?.permissionInProgress == true || faceTracking?.isAwaitingPermission == true
    }
    @ObservationIgnored private let beforeActionOperation: @MainActor @Sendable () async -> Void

    init(
        viewModel: ConversationViewModel,
        wakeLock: ConversationScreenWakeLock,
        link: (any RobotLinkControlling)? = nil,
        motion: any RobotMotionControlling = NoopRobotMotionController(),
        settingsModel: RobotSettingsModel? = nil,
        faceTracking: FaceTrackingCoordinator? = nil,
        expressions: any FaceExpressionControlling = NoopFaceExpressionController(),
        camera: ConversationCamera? = nil,
        look: any LookControlling = NoopLookController(),
        wakePhraseRecorder: WakePhraseRecorder? = nil,
        onboardingSettings: OnboardingSettings? = nil,
        idleSettings: ConversationIdleSettings? = nil,
        idleClock: any RobotClock = ConversationIdleClock(),
        wakeRequest: WakeRequest = .shared,
        beforeActionOperation: @escaping @MainActor @Sendable () async -> Void = {}
    ) {
        self.viewModel = viewModel
        self.wakeRequest = wakeRequest
        self.onboardingSettings = onboardingSettings
        needsInitialConversationStart = onboardingSettings?.isCompleted == true
        destination = needsInitialConversationStart ? .conversation : .onboarding
        self.wakeLock = wakeLock
        self.link = link
        self.motion = motion
        self.settingsModel = settingsModel
        self.faceTracking = faceTracking
        self.expressions = expressions
        self.camera = camera
        self.look = look
        self.wakePhraseRecorder = wakePhraseRecorder
        self.beforeActionOperation = beforeActionOperation
        inactivity = ConversationInactivity(settings: idleSettings ?? ConversationIdleSettings(), clock: idleClock)
        viewModel.onAddressedActivity = { [weak self] in self?.inactivity.recordActivity() }
        viewModel.onPhaseChange = { [weak self] phase in self?.conversationPhaseDidChange(phase) }
        viewModel.onPendingSpeechChange = { [weak self] in
            guard let self else { return }
            if self.viewModel.hasPendingSpeech { self.motion.cancelIdleFaceMotion() }
            self.updateInactivity()
        }
        inactivity.onStateChange = { [weak self] in
            guard let self, self.isSleeping else { return }
            self.enterSleeping()
        }
    }

    func conversationPhaseDidChange(_ phase: ConversationPhase) {
        updateFaceEnvironment(phase: phase)
        updateInactivity(phase: phase)
    }

    private func updateInactivity(phase: ConversationPhase? = nil) {
        inactivity.setMonitoring(isConversationForeground, phase: phase ?? viewModel.viewState.phase,
            hasPendingSpeech: viewModel.hasPendingSpeech)
    }

    private func enterSleeping() {
        // Scene teardown clears the presentation flag. Charging must still respect a tap pause.
        pausedBeforeSleep = viewModel.viewState.isAwaitingTapToResume
        viewModel.clearCaptionForStandby()
        invalidateActionTasksForSceneInactivity()
        pauseConversationForScene()
        updateRobotScene()
    }

    private func wakeFromSleeping() {
        launchAction(allowWhileSleeping: true) { app in
            // A tap can arrive while recognizer/audio shutdown is still suspended.
            await app.pauseTask?.value
            guard !Task.isCancelled, app.scenePhase == .active, app.isVoiceSettingsClosed,
                  app.isSleeping else { return }
            app.dockRequiresTap = false
            app.pausedBeforeSleep = false
            app.inactivity.wake()
            app.updateRobotScene()
            await app.viewModel.startConversation()
        }
    }

    /// The mode while the scene is active: conversation unless a settings sheet owns the robot.
    private var activeControlMode: RobotControlMode {
        if dockRequiresTap { return .inactive }
        if !isVoiceSettingsClosed { return settingsModel?.effectiveControlMode ?? .settings }
        return isSleeping ? .inactive : .conversation
    }

    private var sceneControlMode: RobotControlMode {
        switch scenePhase {
        case .active: activeControlMode
        case .inactive: .inactive
        case .background: .background
        }
    }

    private func updateFaceEnvironment(phase: ConversationPhase? = nil) {
        let visible = canRunConversation
        expressions.setVisible(visible)
        look.setVisible(visible)
        let mode = sceneControlMode
        camera?.setEnvironment(conversationVisible: visible, sceneActive: scenePhase == .active,
            mode: mode, phase: phase ?? viewModel.viewState.phase)
        faceTracking?.setEnvironment(conversationVisible: destination == .conversation && hasStartedConversation && isVoiceSettingsClosed && !isSleeping,
            sceneActive: scenePhase == .active, mode: mode, phase: phase ?? viewModel.viewState.phase)
    }

    /// Microphone/model/audio preflight has already finished. Camera rejection never fails chat.
    private func completeConversationStartIfEligible() async {
        guard !Task.isCancelled, canRunConversation,
              viewModel.viewState.phase.permitsFaceTracking else { return }
        hasStartedConversation = true
        updateInactivity()
        guard !isSleeping else { return }
        updateFaceEnvironment()
        await faceTracking?.requestPermissionForConversation()
        if !Task.isCancelled, canRunConversation, let camera, camera.authorization == .notDetermined {
            _ = await camera.requestAuthorization()
        }
        updateFaceEnvironment()
        // Returning from background/settings can precede the OS permission result. The old
        // start was cancelled, so the foreground owner must launch its replacement now.
        if Task.isCancelled { resumeListeningIfNeeded() }
    }

    func beginConversation() {
        guard destination == .onboarding, isVoiceSettingsClosed else { return }
        onboardingSettings?.markCompleted()
        destination = .conversation
        inactivity.recordActivity()
        updateRobotScene()
        acquireWakeLockIfNeeded()
        launchStart()
    }

    /// 会話画面が前面にある間は聞き取る（要件 FR-RUN-4 の前倒し）。前面復帰、設定を閉じた後、新しい会話の後に呼ぶ。
    /// 進行中の開始（マイク許可の待ちなど）があるときは重ねない。猫のタップによる一時停止もこれらの出来事で解ける。
    private func resumeListeningIfNeeded() {
        updateInactivity()
        guard canRunConversation,
              activeStartIntentID == nil, !isAwaitingCameraPermission else { return }
        launchStart()
    }

    private func launchStart() {
        guard !isSleeping else { return }
        startIntentCounter &+= 1
        let intentID = startIntentCounter
        activeStartIntentID = intentID
        startTaskID = intentID
        let task = Task { @MainActor [weak self, viewModel] in
            await viewModel.startConversation()
            guard let self else { return }
            if self.activeStartIntentID == intentID { await self.completeConversationStartIfEligible() }
            if self.activeStartIntentID == intentID {
                self.activeStartIntentID = nil
            }
            if self.startTaskID == intentID {
                self.startTaskID = nil
                self.startTask = nil
            }
        }
        startTask = task
    }

    /// A scene change and an intent can arrive in the same SwiftUI update. Consume only once.
    func updateScene(_ phase: ConversationAppScenePhase) {
        if phase == .active {
            if hasBeenActive && scenePhase == .active {
                handleWakeRequest(wakeRequest.take())
            } else {
                hasBeenActive = true
                activate(from: wakeRequest.take())
            }
        } else if phase != scenePhase {
            scenePhaseDidChange(phase)
        }
    }

    private func acceptsWake(_ action: WakeRequest.Action) -> Bool {
        destination == .conversation && !confirmsNewConversation && pendingResolution == nil
            && (action == .manual || (action == .dock && !pausedBeforeSleep))
    }

    /// Hold the conversation even when a settings/history sheet is covering the sleeping face.
    func activate(from action: WakeRequest.Action) {
        let wake = acceptsWake(action)
        if destination == .conversation && (action == .sleep || action == .wait) {
            dockRequiresTap = true
            inactivity.sleep()
        } else if wake && (isVoiceSettingsClosed || dockRequiresTap) {
            dockRequiresTap = false
            link?.holdWakeMotion()
            if !isVoiceSettingsClosed { inactivity.wake() }
        }
        scenePhaseDidChange(.active)
        if wake && isVoiceSettingsClosed && isSleeping { wakeFromSleeping() }
    }

    func handleWakeRequest(_ action: WakeRequest.Action) {
        guard scenePhase == .active, acceptsWake(action) else { return }
        if !isVoiceSettingsClosed {
            guard dockRequiresTap else { return }
            dockRequiresTap = false
            link?.holdWakeMotion()
            inactivity.wake()
            updateRobotScene()
            updateWakePhraseRecorder()
            return
        }
        if isSleeping {
            link?.holdWakeMotion()
            wakeFromSleeping()
        } else if action == .manual {
            // An immediate intent may arrive after normal startup. Leave a live reply alone.
            switch viewModel.viewState.phase {
            case .thinking, .speaking: return
            case .listening, .preparing: link?.holdWakeMotion()
            case .idle, .paused, .failed:
                link?.holdWakeMotion()
                inactivity.recordActivity()
                resumeListeningIfNeeded()
            }
        }
    }

    func scenePhaseDidChange(_ newPhase: ConversationAppScenePhase) {
        if newPhase == .background {
            if hasBeenActive { wakeRequest.cancel() }
            hasBeenActive = false
            dockRequiresTap = false
            pausedBeforeSleep = false
        }
        scenePhase = newPhase
        updateWakePhraseRecorder()
        if newPhase == .active, needsInitialConversationStart {
            needsInitialConversationStart = false
            inactivity.recordActivity()
        }
        updateInactivity()
        updateRobotScene()

        switch newPhase {
        case .active:
            if deferredPermissionPrompt {
                viewModel.releaseMicrophonePermissionCompletion()
            }
            deferredPermissionPrompt = false
            didForwardPauseSinceActive = false
            acquireWakeLockIfNeeded()
            resumeListeningIfNeeded()
        case .inactive:
            invalidateActionTasksForSceneInactivity()
            releaseWakeLockIfNeeded()
            if activeStartIntentID != nil,
               viewModel.isAwaitingMicrophonePermission {
                deferredPermissionPrompt = true
                viewModel.deferMicrophonePermissionCompletion()
                return
            }
            if isAwaitingCameraPermission { return }
            forwardPauseIfNeeded()
        case .background:
            invalidateActionTasksForSceneInactivity()
            deferredPermissionPrompt = false
            releaseWakeLockIfNeeded()
            forwardPauseIfNeeded()
        }
    }

    private func updateRobotScene() {
        switch scenePhase {
        case .active:
            settingsModel?.setApplicationMode(dockRequiresTap || (isSleeping && isVoiceSettingsClosed) ? .inactive : nil)
            motion.setControlMode(sceneControlMode)
            link?.setApplicationActive(!dockRequiresTap)
            if destination == .conversation && !dockRequiresTap { link?.resume() }
        case .inactive:
            settingsModel?.setApplicationMode(.inactive)
            motion.setControlMode(sceneControlMode)
            link?.setApplicationActive(false)
        case .background:
            settingsModel?.setApplicationMode(.background)
            motion.setControlMode(sceneControlMode)
            link?.setApplicationActive(false)
            link?.suspend()
        }
        updateFaceEnvironment()
    }

    func openVoiceSettings(category: SettingsCategory? = nil) {
        presentSheet(.settings(category))
    }

    /// 会話メニューの「会話の履歴」。設定とは別の画面だが、会話を止めて開き、閉じたら再開するのは設定と同じ。
    func openHistory() {
        presentSheet(.history)
    }

    private func presentSheet(_ kind: ConversationSheet) {
        guard scenePhase == .active, isVoiceSettingsClosed else { return }
        sheet = kind
        sheetPhase = .opening
        updateInactivity()
        settingsModel?.setApplicationMode(nil)
        settingsModel?.settingsDidOpen()
        motion.setControlMode(.settings)
        updateFaceEnvironment()
        invalidateActionTasksForSceneInactivity()
        let generation = actionSceneGeneration
        activeStartIntentID = nil
        deferredPermissionPrompt = false
        startTask?.cancel()
        viewModel.invalidateForSceneInactivity()
        releaseWakeLockIfNeeded()
        voiceSettingsTask = Task { @MainActor [weak self, viewModel] in
            await viewModel.sceneBecameInactive()
            guard let self else { return }
            self.voiceSettingsTask = nil
            guard self.scenePhase == .active, self.actionSceneGeneration == generation else {
                // 開く途中で場面が変わりシートを出さない。前面に戻っていれば、ここで聞き取りを再開する。
                self.sheetPhase = .closed
                self.resumeAfterSettings()
                return
            }
            self.sheetPhase = .presented
            self.updateWakePhraseRecorder()
        }
    }

    /// 会話メニューの「新しい会話を始める…」。すぐには切り替えず、確認を出す（取り消せる）。
    func requestNewConversation() {
        guard permitsAction(allowWhileSleeping: false) else { return }
        confirmsNewConversation = true
    }

    /// 確認で「新しい会話を始める」を選んだ。確認を出している間に前面でなくなった・眠ったなら何もしない。
    func confirmNewConversation() {
        guard confirmsNewConversation else { return }
        confirmsNewConversation = false
        launchNewConversation()
    }

    func cancelNewConversation() {
        confirmsNewConversation = false
    }

    private func requestResolution(_ id: UUID) {
        guard permitsAction(allowWhileSleeping: false),
              viewModel.viewState.memoryState == .interrupted(resolutionID: id) else { return }
        pendingResolution = id
    }

    func confirmResolution(_ id: UUID) {
        guard pendingResolution == id else { return }
        pendingResolution = nil
        launchAction { await $0.viewModel.retryMemoryOperation(confirming: id) }
    }

    func cancelResolution() {
        pendingResolution = nil
    }

    /// 設定と履歴のどちらからも、同じ経路で会話に戻る。
    func closeVoiceSettings() {
        guard sheetPhase == .presented, settingsModel?.calibration == nil else { return }
        let recorder = wakePhraseRecorder?.isRecording == true ? wakePhraseRecorder : nil
        let checkConnection = destination == .conversation && sheet != .history
        sheetPhase = recorder == nil && !checkConnection ? .closed : .closing
        updateWakePhraseRecorder()
        updateInactivity()
        guard sheetPhase == .closing else {
            resumeAfterSettings()
            return
        }
        // 呼びかけ録音の終了と接続先の切り替えが済むまで、会話の聞き取りを再開しない。
        voiceSettingsTask = Task { @MainActor [weak self, viewModel] in
            await recorder?.cancel()
            if checkConnection { await viewModel.applyConnectionChange() }
            guard let self else { return }
            self.voiceSettingsTask = nil
            self.sheetPhase = .closed
            self.resumeAfterSettings()
        }
    }

    /// 声で呼びかけを入力できるのは、設定のシートを出し切っていて、閉じる途中でなく、場面が前面のときだけ。
    private func updateWakePhraseRecorder() {
        wakePhraseRecorder?.setAvailable(scenePhase == .active && !dockRequiresTap && showsVoiceSettings
                                         && sheet != .history)
    }

    private func resumeAfterSettings() {
        settingsModel?.settingsDidClose()
        updateRobotScene()
        acquireWakeLockIfNeeded()
        resumeListeningIfNeeded()
    }

    func makeActions(openSettings: @escaping @MainActor () -> Void) -> ConversationActions {
        ConversationActions(
            toggleListening: { [weak self] in self?.toggleListening() },
            showTypedInput: { [weak self] in self?.showTypedInput() },
            hideTypedInput: { [weak self] in self?.viewModel.hideTypedInput() },
            updateTypedText: { [weak self] text in
                guard let self, !self.isSleeping else { return }
                self.viewModel.updateTypedText(text)
            },
            sendTypedText: { [weak self] in
                guard let self else { return }
                let submitted = self.viewModel.viewState.typedText
                self.launchAction { app in
                    await app.viewModel.submitTypedText(submitted)
                }
            },
            performRecovery: { [weak self] in self?.recover($0, openSettings: openSettings) },
            openVoiceSettings: { [weak self] in self?.openVoiceSettings() },
            openHistory: { [weak self] in self?.openHistory() },
            // 記憶のカードからの「新しい会話を始める」。失敗のカードは performRecovery を使う。
            startNewConversation: { [weak self] in self?.launchNewConversation() },
            requestNewConversation: { [weak self] in self?.requestNewConversation() },
            retryMemory: { [weak self] in self?.retryMemory() },
            requestResolution: { [weak self] in self?.requestResolution($0) },
            idleFaceMotion: { [weak self] in self?.requestIdleMotion($0) },
            cancelIdleFaceMotion: { [weak self] in self?.motion.cancelIdleFaceMotion() }
        )
    }

    private func toggleListening() {
        if isSleeping {
            if dockRequiresTap {
                wakeRequest.cancel()
                link?.holdWakeMotion()
            }
            wakeFromSleeping()
            return
        }
        launchAction { app in
            app.inactivity.recordActivity()
            await app.viewModel.toggleListening()
        }
    }

    private func showTypedInput() {
        guard !isSleeping else { return }
        viewModel.showTypedInput()
    }

    private func recover(_ action: ConversationRecoveryAction, openSettings: @MainActor () -> Void) {
        switch action {
        case .retry: launchAction { await $0.viewModel.retryRecovery() }
        case .openSettings: openSettings()
        case .showTypedInput: showTypedInput()
        case .openConnectionSettings: openVoiceSettings(category: .hermesConnection)
        case .startNewConversation: launchNewConversation()
        }
    }

    private func retryMemory() {
        launchAction(allowWhileSleeping: true) { await $0.viewModel.retryMemoryOperation() }
    }

    private func requestIdleMotion(_ cue: CatIdleNeckCue) {
        guard canRunConversation, viewModel.viewState.allowsIdleFaceLife, !viewModel.hasPendingSpeech,
              !look.isLooking, expressions.heldExpression == nil else { return }
        switch cue.kind {
        case .idle: motion.requestIdleFaceMotion(yaw: cue.yaw, pitch: cue.pitch)
        case .yawn: motion.requestYawnMotion(pitch: cue.pitch)
        }
    }

    /// 新しい Hermes の session で会話を始める。メニューと失敗・記憶の出口が同じ経路を使う。
    private func launchNewConversation() {
        launchAction { app in
            app.hasStartedConversation = false
            app.inactivity.recordActivity()
            app.updateInactivity()
            app.updateFaceEnvironment()
            app.faceTracking?.resetConversation()
            await app.viewModel.startNewConversation()
            app.resumeListeningIfNeeded()
        }
    }

    func waitForOperations() async {
        while true {
            let tasks = [startTask, pauseTask, voiceSettingsTask].compactMap { $0 }
                + Array(actionTasks.values)
            guard !tasks.isEmpty else { return }
            for task in tasks {
                await task.value
            }
        }
    }

    private func forwardPauseIfNeeded() {
        guard destination == .conversation, !didForwardPauseSinceActive else { return }
        didForwardPauseSinceActive = true
        deferredPermissionPrompt = false
        pauseConversationForScene()
    }

    private func pauseConversationForScene() {
        activeStartIntentID = nil
        startTask?.cancel()
        viewModel.invalidateForSceneInactivity()

        let task = Task { @MainActor [weak self, viewModel] in
            await viewModel.sceneBecameInactive()
            self?.pauseTask = nil
        }
        pauseTask = task
    }

    private func permitsAction(allowWhileSleeping: Bool) -> Bool {
        scenePhase == .active && isVoiceSettingsClosed && (allowWhileSleeping || !isSleeping)
    }

    private func launchAction(allowWhileSleeping: Bool = false,
                              _ operation: @escaping @MainActor (ConversationAppCoordinator) async -> Void) {
        guard permitsAction(allowWhileSleeping: allowWhileSleeping) else { return }
        actionCounter &+= 1
        let actionID = actionCounter
        let sceneGeneration = actionSceneGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.actionTasks[actionID] = nil }
            await self.beforeActionOperation()
            guard !Task.isCancelled,
                  self.permitsAction(allowWhileSleeping: allowWhileSleeping),
                  self.actionSceneGeneration == sceneGeneration else { return }
            await operation(self)
            await self.completeConversationStartIfEligible()
            self.updateFaceEnvironment()
        }
        actionTasks[actionID] = task
    }

    private func invalidateActionTasksForSceneInactivity() {
        // 前面でなくなる・modal を開く・眠るときは、出していた確認も取り消す（戻ったら選び直す）。
        confirmsNewConversation = false
        pendingResolution = nil
        actionSceneGeneration &+= 1
        for task in actionTasks.values {
            task.cancel()
        }
    }

    private func acquireWakeLockIfNeeded() {
        guard isConversationForeground, wakeLockToken == nil else { return }
        wakeLockToken = wakeLock.acquire()
    }

    private func releaseWakeLockIfNeeded() {
        guard let wakeLockToken else { return }
        self.wakeLockToken = nil
        wakeLock.release(wakeLockToken)
    }
}
