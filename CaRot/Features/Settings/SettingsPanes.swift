import SwiftUI

/// 設定「声と待機時間」の右列。呼びかけの言葉、声、居眠りまでの時間。返事のモデルと effort は「返答モデル」に置く。
struct ConversationSettingsPane: View {
    @Bindable var voiceSettings: SpeechVoiceSettings
    @Bindable var idleSettings: ConversationIdleSettings
    var wakePhraseRecorder: WakePhraseRecorder? = nil

    var body: some View {
        Form {
            WakePhraseSection(voiceSettings: voiceSettings, recorder: wakePhraseRecorder)
            Section {
                Picker("声", selection: $voiceSettings.selected) {
                    ForEach(SpeechVoicePreset.allCases, id: \.self) { Text("Supertonic \($0.rawValue)").tag($0) }
                }
                .accessibilityIdentifier(ConversationSettingsIdentifier.voicePresetPicker.rawValue)
            } footer: { Text("声は次の返事から使います。") }
            Section {
                Stepper("眠そうになるまで \(idleSettings.sleepyMinutes) 分", value: $idleSettings.sleepyMinutes, in: ConversationIdleSettings.sleepyRange)
                    .accessibilityIdentifier(ConversationSettingsIdentifier.sleepyMinutesStepper.rawValue)
                Stepper("待機に入るまで \(idleSettings.sleepingMinutes) 分", value: $idleSettings.sleepingMinutes, in: ConversationIdleSettings.sleepingRange)
                    .accessibilityIdentifier(ConversationSettingsIdentifier.sleepingMinutesStepper.rawValue)
            } header: { Text("居眠り") } footer: {
                Text("最後に話しかけてからの時間です。待機中はマイク・カメラ・ハードを止め、猫をタップすると起きます。")
            }
        }
        // 別のカテゴリへ移る・一覧へ戻るときは、声の入力だけを止める（会話の再開は設定を閉じたときだけ）。
        // 行ではなく Form に付けるので、欄がスクロールで隠れても止めない。止めた聞き取りの結果は入力欄に入れない。
        .onDisappear {
            guard let wakePhraseRecorder else { return }
            Task { await wakePhraseRecorder.cancel() }
        }
    }
}

/// 呼びかけの言葉。文字で直すか、声で入力して入力欄で確かめてから保存する（保存した後の発話から使う）。
private struct WakePhraseSection: View {
    static let guidance = "会話を始めるときは、この言葉を入れて話すか、画面を見て話しかけてください。返事の後 30 秒は、呼びかけなしで続けて話せます。"

    @Bindable var voiceSettings: SpeechVoiceSettings
    let recorder: WakePhraseRecorder?
    @State private var draft: String
    @State private var notice: String?

    init(voiceSettings: SpeechVoiceSettings, recorder: WakePhraseRecorder?) {
        self.voiceSettings = voiceSettings
        self.recorder = recorder
        _draft = State(initialValue: voiceSettings.wakePhrase)
    }

    private var isListening: Bool { recorder?.isBusy ?? false }
    private var recordTitle: String { isListening ? "音声入力を停止" : "声で入力" }

    var body: some View {
        Section {
            HStack {
                TextField("呼びかけの言葉", text: $draft)
                    .autocorrectionDisabled()
                    .disabled(isListening)
                    .accessibilityIdentifier(ConversationSettingsIdentifier.wakePhraseField.rawValue)
                if let recorder {
                    Button {
                        if isListening {
                            Task { await recorder.cancel() }
                        } else {
                            notice = nil
                            Task { if let heard = await recorder.record() { draft = heard } }
                        }
                    } label: {
                        Label(recordTitle, systemImage: isListening ? "stop.circle" : "mic")
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(!isListening && !recorder.isAvailable)
                    .accessibilityIdentifier(ConversationSettingsIdentifier.wakePhraseRecordButton.rawValue)
                }
            }
            Button("保存", action: save)
                .disabled(isListening || SpeechVoiceSettings.cleanedWakePhrase(draft) == voiceSettings.wakePhrase)
                .accessibilityIdentifier(ConversationSettingsIdentifier.wakePhraseSaveButton.rawValue)
        } header: { Text("呼びかけ") } footer: { Text(status) }
    }

    private var status: String {
        if let notice { return notice }
        return switch recorder?.state {
        case .requestingPermission?: "マイクの許可を確かめています。"
        case .listening(let heard)?: heard.isEmpty ? "聞いています。呼びかけの言葉を話してください。" : "聞いています：\(heard)"
        case .failed(.microphoneDenied)?: "マイクを使えません。設定で許可するか、文字で入力してください。"
        case .failed(.notHeard)?: "聞き取れませんでした。もう一度試すか、文字で入力してください。"
        case .failed(.unavailable)?: "声を入力できませんでした。もう一度試すか、文字で入力してください。"
        case .idle?, nil: Self.guidance
        }
    }

    private func save() {
        if voiceSettings.saveWakePhrase(draft) {
            draft = voiceSettings.wakePhrase
            notice = "保存しました。この後の発話から使います。"
        } else {
            notice = "この言葉では呼びかけを聞き分けられません。別の言葉にしてください。"
        }
    }
}

/// 設定「Hermes 接続」の右列。接続先（HTTPS のルートか /p/<profile>）と API キーだけ（モデルと effort は「返答モデル」）。
/// 保存済みのキーは表示せず、入力欄にも戻さない。
struct HermesConnectionSettingsPane: View {
    let settings: HermesConnectionSettings
    @State private var draft: HermesConnectionSettings.Draft
    private var endpointText: String { draft.endpointText }
    @State private var status: (revision: UUID, message: String)?
    @State private var isWorking = false

    init(settings: HermesConnectionSettings) {
        self.settings = settings
        _draft = State(initialValue: HermesConnectionSettings.Draft(endpointText: settings.endpoint?.absoluteString ?? ""))
    }

    var body: some View {
        Form {
            Section {
                TextField("https://hermes.example:8443", text: $draft.endpointText)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityLabel("接続先")
                    .accessibilityIdentifier(ConversationSettingsIdentifier.hermesEndpointField.rawValue)
            } header: { Text("接続先") } footer: {
                Text("HTTPS の URL を入力します。専用エージェントを使う場合は末尾に /p/catrobot のように名前を付けます。")
            }
            Section {
                SecureField(settings.hasSavedKey(for: endpointText) ? "保存済み（変えるときだけ入力）" : "API キー", text: $draft.apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityLabel("API キー")
                    .accessibilityIdentifier(ConversationSettingsIdentifier.hermesAPIKeyField.rawValue)
                Text(connectionGuidance)
                    .foregroundStyle(.secondary)
            } header: { Text("API キー") } footer: {
                Text("キーは接続先ごとにこの iPhone のキーチェーンに保存し、ほかの接続先へは送りません。接続先を変えたら、その接続先のキーを入力してください。")
            }
            Section {
                Button("保存", action: save)
                    .disabled(isWorking)
                    .accessibilityIdentifier(ConversationSettingsIdentifier.hermesSaveButton.rawValue)
                Button("この接続先のキーを削除", role: .destructive, action: deleteKey)
                    .disabled(isWorking || !settings.hasSavedKey(for: endpointText))
                    .accessibilityIdentifier(ConversationSettingsIdentifier.hermesDeleteKeyButton.rawValue)
                if let status, status.revision == draft.revision { Text(status.message) }
            }
        }
        .task { await settings.refresh() }
    }

    private var connectionGuidance: String {
        guard let endpoint = draft.endpoint else {
            return "会話にはHermesの接続先とAPIキーが必要です。両方を入力して保存してください。"
        }
        guard settings.endpoint == endpoint, draft.apiKey.isEmpty else {
            return "変更は保存するまで会話に反映されません。"
        }
        return settings.hasSavedKey
            ? "接続先とAPIキーを保存済みです。次の返事からこの設定を使います。"
            : "この接続先のAPIキーを確認できません。キーを入力して保存してください。"
    }

    private func save() {
        guard !isWorking else { return }
        let submitted = draft
        isWorking = true
        let write = settings.beginSave(draft: submitted)
        Task {
            defer { isWorking = false }
            do {
                try await write.value
                guard draft.revision == submitted.revision, let saved = settings.endpoint,
                      saved == submitted.endpoint else { return }
                draft.apiKey = ""
                draft.endpointText = saved.absoluteString
                status = (draft.revision, "保存しました。")
            } catch HermesConnectionSettings.SaveError.invalidEndpoint {
                status = (submitted.revision, "HTTPS の URL を入力してください。末尾に /p/catrobot のように名前を付けられます。名前は半角の英小文字か数字で始め、2文字目からは - と _ も使えます（最大64文字）。")
            } catch HermesConnectionSettings.SaveError.invalidKey {
                status = (submitted.revision, "API キーに使えない文字があります。空白や改行を含めずに入力してください。")
            } catch {
                status = (submitted.revision, "キーを保存できませんでした。設定は変えていません。")
            }
        }
    }

    private func deleteKey() {
        let submitted = draft
        isWorking = true
        Task {
            defer { isWorking = false }
            guard draft.endpoint == submitted.endpoint else { return }
            do {
                if try await settings.deleteKey(for: submitted.endpointText) {
                    status = (submitted.revision, "この接続先のキーを削除しました。")
                }
            } catch {
                status = (submitted.revision, "キーを削除できませんでした。")
            }
        }
    }
}

/// 設定「返答モデル」の右列。返事に使うモデルと effort。候補は保存済みの接続先の Hermes から読み、選択は接続先ごとに保存する。
/// 再取得のボタンは、読み込み中・失敗・未設定のときも出す（押せないときは disabled）。
/// 接続先かキーが無いときは「Hermes 接続を設定」を出す。openConnection が nil なら、同じ stack で接続の画面へ進む。
struct ReplyModelSettingsPane: View {
    let settings: HermesConnectionSettings
    let openConnection: (() -> Void)?
    private var models: HermesModelSettings { settings.models }
    /// 保存済みの接続先に、その origin のキーがある（候補を読める）。
    private var canLoad: Bool { models.origin != nil && settings.hasSavedKey }

    var body: some View {
        Form {
            if !canLoad { connectionSection }
            modelSection
        }
        .task { await settings.refresh() }
        // 開いたときと、接続先かキーを保存・削除したときに、Hermes の cache から候補を読む（probe し直すのは明示の再取得だけ）。
        .task(id: models.connectionRevision) { await settings.refreshModels(force: false) }
    }

    private var connectionSection: some View {
        Section {
            Text(models.origin == nil
                 ? "接続先と API キーを保存すると、モデルを選べます。対応モデルでは推論の深さも変更できます。"
                 : "API キーを保存すると、モデルを選べます。対応モデルでは推論の深さも変更できます。")
                .foregroundStyle(.secondary)
            if let openConnection {
                Button("Hermes 接続を設定", action: openConnection)
                    .accessibilityIdentifier(ConversationSettingsIdentifier.replyModelOpenConnection.rawValue)
            } else {
                NavigationLink("Hermes 接続を設定", value: SettingsCategory.hermesConnection)
                    .accessibilityIdentifier(ConversationSettingsIdentifier.replyModelOpenConnection.rawValue)
            }
        }
    }

    private var modelSection: some View {
        Section {
            Picker("モデル", selection: Binding(get: { models.current.model }, set: { models.select(model: $0) })) {
                Text(defaultModelLabel).tag(HermesModelID?.none)
                if let saved = models.current.model, models.catalog?.model(for: saved) == nil {
                    Text("\(saved.model)（保存済み）").tag(Optional(saved))
                }
                ForEach(models.catalog?.providers ?? []) { provider in
                    Section(provider.name) {
                        ForEach(provider.models) { model in
                            Text(model.id).tag(Optional(HermesModelID(provider: provider.slug, model: model.id)))
                        }
                    }
                }
            }
            .disabled(!canLoad)
            .accessibilityIdentifier(ConversationSettingsIdentifier.hermesModelPicker.rawValue)
            let efforts = models.effortChoices
            if !efforts.isEmpty {
                Picker("推論の深さ（effort）", selection: Binding(get: { models.current.effort }, set: { models.select(effort: $0) })) {
                    Text("Hermes の既定").tag(HermesReasoningEffort?.none)
                    ForEach(efforts, id: \.self) { Text($0.label).tag(Optional($0)) }
                }
                .disabled(!canLoad)
                .accessibilityIdentifier(ConversationSettingsIdentifier.hermesEffortPicker.rawValue)
            }
            Button("モデルの候補を再取得") { Task { await settings.refreshModels(force: true) } }
                .disabled(!canLoad || models.isLoading)
                .accessibilityIdentifier(ConversationSettingsIdentifier.hermesModelRefresh.rawValue)
            if let status { Text(status).foregroundStyle(.secondary) }
            if let notice = models.notice { Text(notice).foregroundStyle(.secondary) }
        } header: { Text("モデル") } footer: {
            Text("選んだモデルと effort は、この接続先での次の返事に使います。Hermes 側で /model を指定した会話では、その会話の返事にそのモデルが優先されます。")
        }
    }

    private var defaultModelLabel: String {
        guard let catalog = models.catalog, let model = catalog.defaultModel else { return "Hermes の既定" }
        let provider = catalog.defaultProvider.map { "\($0) / " } ?? ""
        return "Hermes の既定（\(provider)\(model)）"
    }

    private var status: String? {
        // 接続先かキーが無いときの案内は、上の「Hermes 接続を設定」の欄に出す。
        guard canLoad else { return nil }
        switch models.phase {
        case .idle: return nil
        case .loading: return "モデルの候補を読み込んでいます…"
        case .failed(let message): return message
        case .loaded:
            guard let catalog = models.catalog else { return nil }
            if catalog.providers.isEmpty { return "選べるモデルが見つかりませんでした。" }
            return nil
        }
    }
}

/// 設定「このアプリについて」の右列。送るもの・保存するものの説明はここだけに置く。
struct AboutSettingsPane: View {
    @State private var showsOnboarding = false

    var body: some View {
        Form {
            Section {
                Text("\(ProductName.display)（\(ProductName.spoken)）は、話しかけると返事をするロボットの猫です。")
                    .accessibilityLabel("\(ProductName.spoken)は、話しかけると返事をするロボットの猫です。")
            }
            Section {
                Text("猫に話しかけた言葉は文字にして、設定したHermesに送ります。声で話しかけたときに猫への発話かどうかは、呼びかけの言葉と顔の向き、返事の後 30 秒の続きかで、このiPhoneの中で決めます。それ以外の発話は送りません。音声は送りません。「これを見て」などの依頼には、前面カメラの写真を1枚添えます。会話と送った写真はHermesに残ります。iPhoneには会話の本文や写真を保存せず、「会話の履歴」には文字だけを表示します。聞き取り・読み上げ・顔追尾もiPhone内で行います。")
            } header: { Text("送るもの・保存するもの") }
            Section {
                Button("はじめの説明をもう一度見る") { showsOnboarding = true }
            }
            Section {
                Text("音声の終了判定: Smart Turn v3.2（BSD-2-Clause）、Silero VAD（MIT）。音声合成: Supertonic 3（MIT / OpenRAIL-M）。推論: ONNX Runtime 1.24.2。")
                    .font(.footnote)
            } header: { Text("ライセンス") }
        }
        .sheet(isPresented: $showsOnboarding) {
            OnboardingView(onStart: { showsOnboarding = false }, isReview: true)
        }
    }
}
