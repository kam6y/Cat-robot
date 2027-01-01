# アーキテクチャ

この文書は、アプリの構成と、コンポーネントの間の約束事をまとめたものです。2026-10-28 の文単位再生への一本化と ViewModel の責務整理に加え、2026-11-07 の[挙動を変えない整理](archive/specs/2026-11-07-behavior-preserving-refactor-design.md)、2026-11-09 の[端末内モデルの削除](specs/2026-11-09-haiku-only-design.md)（現在も失敗時の案内文と順序を使用）、2026-11-10 の返事の Hermes への移行（[検証記録](validation/2026-11-10-hermes-conversation.md)）、2026-11-26 の宛先判定の端末内への一本化（呼びかけの言葉と顔の向き。AI による判定と聞き返しは撤去）を反映しています。手順は[ガイド](README.md#ガイドguides)、仕様の一覧は [文書の索引](README.md) を見てください。

```
iPhone アプリ（SwiftUI、iOS 27、Swift 6 の strict concurrency）
  聞き取り → 宛先の判定（端末内。顔の向き・呼びかけの言葉・会話継続窓。通信しない） → 返事（利用者の Hermes の run API、生成中の本文を文単位で受信） → 文ごとの読み上げ（Supertonic）
  失敗したときは、種類ごとの定型文を声で案内してから表示する（別のモデルへの切り替えはない）
  顔の描画・表情・視線（前面カメラは画面の左に固定） ─┐
  首の動作の調停（MotionCoordinator） ───────────┼→ RobotLink ⇄ BLE（protocol v1） ⇄ XIAO ESP32C3 の
  顔追尾（FaceTrackingCoordinator） ──────────────┘                                    ファームウェア（2 軸サーボ）
```

## 組み立て

- **`ConversationComposition.live`**（App）: 本番の依存関係を 1 か所で組み立てる。組み立ての時点では、通信・マイクの起動・モデルの生成・前の会話の読み書き・Keychain の読み出しをしない。返事・可否・前の会話の復旧・履歴画面に同じ `HermesConversationService` を 1 つ渡す。
- **`AppRootView(composition:onboardingSettings:)`**（App）: composition の全 field を、そのまま既存の init へ渡す。
- **会話の準備**　音声と文字は接続設定を確認した後、`prepareReply` で履歴の復元と読み上げの準備を並行して進める。両方が終了してから録音や送信、失敗時の案内へ進む。
- **ドックと手動起動**　`WakeOnDockIntent` が `DockConnection` で選択中の個体の接続だけを照会する。明示切断後は `RobotPreferences.dockWakeSuppressed` で抑止する。`CaRotWidgets` 拡張は寝顔とコントロールの表示だけを受け持つ。寝顔のタップ、コントロールの `OpenCaRotIntent`、ショートカットの `WakeCaRotIntent` はどれも手動起動になる。`OpenCaRotIntent` は型だけを拡張と共有し、`perform()` は本体側に置く。
- **`WakeRequest`**　前面への移行中に起動要求を保持する。アプリが前面になったときだけ `ConversationAppCoordinator` が受け取り、ドックの場合は同じ接続を再確認する。起動時は `RobotLink` が2秒間、自動動作の予約と送信を止める。
- **`ConversationAppCoordinator`**（App）: アプリ全体の状態を受け持つ。
  - scene の状態、画面遷移、設定・履歴の開閉、無操作時の待機（inactivity）、画面の wake lock、会話の開始意図。
  - メニューからの新しい会話は開始の確認を挟む。確認中にアプリが非アクティブになる、設定や履歴が開く、自動待機に入ると確認を閉じる。
  - 首の制御モードと、カメラ・表情・視線の表示状態を各コンポーネントへ配る。
    - scene ごとの制御モード（`sceneControlMode`）は、設定画面のモードを設定した後に読む。
    - 設定・履歴からの復帰（`resumeAfterSettings`）は、settingsDidClose → 制御の更新 → wake lock → 聞き取りの再開、の順。
    - 操作を始めてよいかの判定（`permitsAction`）は、Task の中でも cancel の確認の後、scene の世代の確認の前に行う。
- **`ConversationDependencies`**: ViewModel が外部とつながる境界。認識、返答、話者、audio session、前の会話の復旧、首、表情、視線、計測、時計、テスト用の checkpoint がすべてここを通る。

## 会話

- **`ConversationViewModel`**: 会話の状態機械。次のものを受け持つ。
  - ライフサイクル（開始・一時停止・shutdown）
  - 聞き取りと発話の区切り（`UtteranceSegmenter`）
  - 宛先の判定（`AddresseePolicy`、`EngagementWindow`）
  - 返答の再生の起動と、呼びかけの言葉だけの発話への定型句「なあに？」の発話（Hermes には送らない）
  - 失敗の後始末（定型文の読み上げを含む）、前の会話の復旧と新しい会話への切り替え
- **`ConversationViewState`**: 表示状態を表す値型。
  - `enter(_:caption:)` は phase ごとの口の形と状態文言の表で、この表はここにしかない。
  - 失敗の表示は `presentFailure` が持つ。定型文の読み上げ中は `isSpeakingFailureGuidance` が立ち、phase が speaking のまま文字入力だけを受け付ける（`allowsTypedSubmission`）。
  - 前の会話の復旧状態は `memoryPresentation` から読む。履歴の喪失、最新履歴の再取得失敗、前の返事の保留で会話を止めるときは復旧カードに「再試行」と「新しい会話を始める」を表示する。自動待機中は再試行できる。会話を切り替えるには猫をタップして起こす。復旧失敗中は起こしても聞き取りを開始しない。
- **`VoiceTurnLatencyRecorder`**: 音声ターン 1 回分の latency token と `ReplyTrace` を持つ。記録と終了は、所有者（世代・ターン・キャプチャ）が一致したときだけ行う。
  - 所有者（`ConversationTurnOwner`）による取り消しと ViewModel の失敗処理は、同じ `isOwned` の判定を使う。shutdown 中かどうかの確認は ViewModel 側に残す。milestone の記録は、従来どおり世代とターンを直接照合する。
- **`ReplyPlaybackCoordinator`**: 1 回の返答の生成と再生を、1 つの所有タスクとしてまとめて待つ（join）。
  - 同時に動かせる返答は 1 つだけで、2 つ目は `modelBusy` になる。
  - `ReplyTurnObserving`（首・表情・視線を 1 つにまとめたもの）へ、beginTurn → speechStarted（1 回だけ）→ speechFinished／cancelTurn の順に知らせる。首と表情は指示を受けるとすぐ始め、speechStarted を待たない。
  - 初期化は `init(reply:speaker:motion:)`。話者は `SentenceSpeechSpeaking` が必須で、旧来の再生 mode はない。
- **`SentenceReplyPlayback`**: 返答の文字列を文に分けて読み上げに回す。
  - Hermes の `ReplyDraft` は `MotionReplyGenerator` が転送し、`ProvisionalReplySpeech` が途中の本文と確定した本文を文に分ける。文は `SpeechSentenceChannel` から `speakSentences(prefetch: true)` に渡す。
  - Hermes の途中出力は文末がそろい次第、音声に渡す。最終回答では読み上げ済みの先頭部分を照合して続きを渡す。履歴には Hermes の最終回答を使う。
  - 文ごとに `sentenceStarted` と `sentenceFinished` を出す。全体の `speechFinished` は、生成が終わり、すべての文を読み終えた後に 1 回だけ出す。
- **Supertonic**: 端末内の読み上げ。
  - `SupertonicSentenceSpeaker` は 1 返答につき推論を 1 本だけ走らせ、先読みは次の 1 文だけ。定型句の単発の `speak` は先読みしない（`prefetch: false`）。
  - 読み上げ直前だけ `iPhone` →「アイフォーン」、`Bluetooth` →「ブルートゥース」に補正する。URL・メール・コード・識別子の一部と、保存・表示用の原文は変更しない。
  - `SupertonicEngine` は ONNX を動かす。`PCMPlayer` は通常再生時に `started` と `finished` を、停止時には `cancelled` を出す（`willSpeak` は出さない）。接続、エンジン起動、再生開始のどこで失敗しても、ノードとエンジンを止めてエラーを返す。
  - 各段階（準備・読み変換・合成・再生の開始）は `SupertonicErrorMapper.mapping` を通す。`CancellationError` は `.cancelled` にし、それ以外のエラーは `map` で会話のエラーに変換する（`map` に直接渡した `CancellationError` は `.speechSynthesisFailed` になる）。
- **聞き取り**: `AppleSpeechRecognizer`（Speech framework）、`SpeechAssetPreparer`、`AppleAudioSessionController`（割り込みと route の変更を知らせる）。
  - 会話中は Bluetooth の通話用経路（HFP）と再生用経路（A2DP）をどちらも許可する。A2DP のときは iPhone のマイクなど別の入力を使う。外部出力がないときは本体スピーカーを使う。
  - `AppleAudioSessionController` は `didBecomeInactiveNotification` のうちシステムが停止した場合だけを割り込みとして伝える。アプリ自身の停止は無視する。`resumptionRecommendationNotification` は再開の推奨を伝える。会話画面は割り込みや出力先の変更で一時停止し、推奨が届いてもタップを待つ。
  - `routeConfigurationChange` は出力先を変えずに設定が変わったことを示すため、会話を一時停止しない。例えば A2DP では音声セッションの開始・停止だけでもこの通知が届く。録音や再生の途中でエンジン自体が止まった場合は、`LiveSpeechCaptureDriver` と `PCMPlayer` がそれぞれエンジンの構成変更通知を受けて停止を検出し、失敗を知らせる。
  - `LiveSpeechCaptureDriver` は `installAudioTap` の読み取り専用バッファを最初に発話終了判定へ渡す。新しい音声の到着を記録してから、並行して動く発話終了判定と音声認識用にそれぞれコピーする。

## 返答と会話の記録（Hermes）

- **`HermesConversationService`**: 通常の返事・会話の続き・履歴の正本を Hermes に置く adapter。返事（`MotionReplyGenerator` の内側）・可否・会話の復旧・履歴画面を 1 つのインスタンスが受け持つ（別々に作ると「新しい会話」を選んでも復旧エラーが残る）。
  - ターンごとに `HermesConnectionSettings.connection()` を読む。未設定は `.hermesNotConfigured`、401 は `.hermesUnauthorized`。返事・後始末・stop・履歴のどの要求の 401 でも同じ接続の拒否として覚え、その接続では明示の確認のほかは何も送らない（返事・前の会話の復旧・履歴画面は送らずに `.hermesUnauthorized`）。拒否は接続ごとに覚えるので、キーを替えた後に前のキーへ遅れて届いた 401 は前のキーだけを拒否にし、今のキーの記録を変えない（そのターンはそれ以上送らずに終える）。どの要求も出す直前にその要求の接続の拒否を確かめるので、「新しい会話」の後に前の worker へ届いた 401 のあとは、並行する新しい worker も再送・照会・後始末・stop・履歴を送らない（run id と受付の分からない送信の記録は残す）。別のキーを保存すれば次のターンから使う。同じキーは、会話画面の「もう一度確認」か、前の返事が保留中の「再試行」で `recheckAvailability()` が認証付きの `GET /v1/capabilities` を 1 回送って確かめ直す。確かな 401 と取り消された確認は拒否のまま、届かなかった確認は拒否を外して次のターンの答えに任せる。session・端末の記録・履歴は変えない。
  - `POST /v1/runs`（明示 session、ターンごとに固定した Idempotency-Key と同じ body で再送。モデルと effort は `runOptions(origin)` をターンの初めに 1 回だけ読んで `HermesReplyOperation` に固定し、`model`・`provider`・`model_options.reasoning` で送る。既定なら body は変えない）→ `GET /v1/runs/{id}` で状態と返事を取得。並行して `GET /v1/runs/{id}/events` を開き、対象 run の終端や承認待ちの通知で次の照会を早める。通知を使えない接続では 0.5 秒間隔で照会する。同じ run の連続した `message.delta` から本文を取り出し、一文ずつ読み上げへ渡す。途中出力を利用できない場合は最終出力を使う（2,000 文字までの最後の文末で切る。今回の発話は 4,000 文字まで）。
  - 送る `input` は発話の文字そのまま。履歴の行も届いた文字のまま表示し、以前の版の聞き返しの記録も展開しない（聞き返しは 2026-11-26 に撤去した）。
  - 取消は端末の世代を先に無効化し、run id が分かれば `POST /v1/runs/{id}/stop`。遅れて届いた結果は採用しない。stop の応答や切断を終了とみなさず、終端を確かめるまで run id を記録に残し、次のターンの前に stop と 1 回の照会で確かめる（ターンは待たせない）。
  - 端末に残すのは識別子だけ（`HermesSessionRecord`: origin、session id、受付済みの有無、受付が分からない送信、終端未確認の run id と現会話で受理した run id、先行送信した写真の結果を履歴から除くための識別子）。会話の本文は保存しない。
  - 「新しい会話を始める」は新しい session id へ切り替えるだけ。Hermes 側の削除・忘却や、前の run の停止の成功を意味しない。
  - 会話履歴の圧縮と送信が重なったときは、最新の履歴を取り直す。再度ずれた場合や最新の取得に失敗した場合は、送信せずに「再試行」を表示する。履歴の初回取得が単にオフラインなら、従来どおり会話を継続できる。
  - Hermes が明示した `unknown` は後続を止める。端末は該当する会話を一時停止する。「再試行」は状態を照会する。実行情報がそろうと「保留を解除…」を選べる。確認後に接続・会話・run・受付 ID・実行世代を照合し、同じ対象だけを `POST /v1/runs/{id}/resolve-unknown` で解除する。受領が不明でも自動再送はしない。GET で終端か明示的な `run_not_found` を確認してから会話履歴を読み直す。入力を送り直すことはない。実行情報が欠ける場合や復旧できない場合は「新しい会話を始める」も使える。
  - 返事の上限は90秒。送信や状態照会で通信障害が最初の失敗から15秒以上続くと、次の失敗時に接続の案内へ移る。個々の要求にも待ち時間がある。照会成功や本文の進行で計り直す。通信断だけでは対象の run を止めず、受領の有無を記録に残す。時間切れは「新しい会話を始める」からも抜けられる。
  - 通常の返事は 1 run で完了する。先頭の端末操作の行がそろうと、`HermesDeviceActions` が指示を読み取り、`RobotDeviceActionPerformer` がその返事のターンで首振りや表情の変更を始める。撮影指示があれば、取得結果と任意の JPEG 1 枚を同じ session の 2 回目の run に送り、その答えを読み上げる。画像の送信は 1 回目の完了前から始められる。同じ指示を最終出力でも受けた場合は実行済みの操作を引き継ぐ。再送には同じ入力とキーを使い、撮影を繰り返さない。
- **`HermesConnectionSettings`** は HTTPS のルートと `/p/<profile>` を受け付け、正規化した URL を UserDefaults に保存する。保存用の識別子 `origin` は既存のルート URL と互換にし、名前付きではプロファイルのパスも含める。Keychain（service `com.kamby.CatRobot.hermes`、account = origin）、会話、モデル選択をこの単位で分ける。キーを保存できなければ前の設定を残す。通信は `HermesURLSessionTransport`（OS 標準の証明書の確認、redirect を追わない、cookie と cache なし）。
  - `models`（`HermesModelSettings`）: 設定の「返答モデル」で選ぶモデルと effort。候補は `HermesRunClient.modelCatalog`（`GET /api/model/options?include_unconfigured=false`、明示の再取得だけ `refresh=true`。ほかの一覧には切り替えない）を、返事と同じ transport で読む（`ConversationComposition.live` が共有する）。未認証の行・`unavailable_models`・空の行は除き、既定の行は `is_current` か `aliases` で解く（custom provider の `custom:<key>`）。effort は Hermes の標準の段階とオフで、`capabilities[model].reasoning == false` なら出さず、`can_disable_reasoning == false` ならオフを出さない（Hermes はモデルごとの段階を返さない）。選択は origin ごとに UserDefaults（`hermesRunOptions.<origin>`）。接続先かキーを保存・削除したら前の候補と読み込み中の結果を捨てる。通常取得の候補に無いモデルは保持し、手動で再取得した候補にも無いモデルは既定に戻し、401 を受けた接続は明示の再取得かキーの変更まで自動で読み直さない（会話の拒否の記録には触れない）。
- **声の宛先判定**は端末の中だけで行い、そのための通信はしません。`AddresseePolicy` は間投詞だけの発話を捨て、設定の呼びかけの言葉（`SpeechVoiceSettings.wakePhrase`、初期値「キャロット」）を発話の単語の区切りに沿って、文の頭・途中・最後のどこでも照合します（読みに直して比べるので「きゃろっと」の書き起こしにも一致し、単語の途中だけの一致は除く）。言葉だけなら `.wakeOnly`、言葉を含むか、顔が向いているか、会話継続窓の中なら全文で `.accept`、それ以外は `.ignore` で、捨てた発話はどこにも送りません。
- **呼びかけの言葉の入力**: 設定「声と待機時間」の欄で、文字か声で入れ、入力欄で確かめてから `saveWakePhrase` で保存する。声は `WakePhraseRecorder` が会話と同じ認識器・audio session・マイクの許可で一回だけ聞き取り、確定した書き起こし・言い終わり・8 秒のどれかで止める（stop で確定した書き起こしも読む）。使えるのは `ConversationAppCoordinator` が会話を止めて設定を出し切ってから、閉じ始めるか前面を離れるまでの間だけ（権限の確認中に場面が inactive になったときは答えを待つ）。設定を閉じるときに録音中なら、マイクを手放し終わるのを待ってから会話の聞き取りを再開し、別のカテゴリへ移るときは録音だけを止める。
- **`ConversationFailureGuidance`** は失敗の種類に応じた定型文を読み上げます。読み上げ・audio session・マイクの許可・取り消し・聞き取れなかった場合（`speechUnrecognized`）は声で案内しません。
- **`MotionReplyGenerator`**: 返事（`HermesConversationService`）を直接受け、生成が終わったことを首に知らせる。アプリ独自の利用量集計・保存と日次上限はない。
- 以前の版の記憶ファイル（`current.json` / `facts.json`）は端末に残ります。現在の会話と履歴は Hermes が管理します。

## 顔・視線・首

- **顔の描画**: `CatFaceView`、`CatFaceShapes`、`CatFaceAppearance` の 3 ファイル。
  - `scripts/render_face.sh` と `tools/face-size-tuner` も、この 3 ファイルを直接コンパイルしている。
  - そのため `MouthPose` と `FaceExpression` のケースの名前と順序は、`scripts/face-render/Stubs.swift` と揃えておく必要がある。
- **`FaceExpressionCoordinator`**: 会話の状態と Hermes が選んだ `express` から表情を決める。Hermes の表情指示は受け取った時点で表示する。
- **カメラと視線**:
  - `ConversationCamera` と `AppleFaceCaptureSource` が前面カメラを扱う（画面の左に固定）。
  - `LookCoordinator` は `look` の撮影と、ターンへの画像の引き渡しを受け持つ。アプリはその場で JPEG に変換して送る。会話の履歴は画像を取得せず、利用者の発言と猫の返事を表示する。
- **`FaceTrackingCoordinator`**: 顔の位置から追尾の指令を作る。
  - 画像の鮮度は `isFresh`（`now − capturedAt < 0.4 − 0.000001`）で判定する。
  - 顔を見失ったとみなす 10 秒（`faceLossTimeout`）は、温度による休止の 10 秒とは別の値。
- **`MotionCoordinator`**: 首の動作の調停。
  - Hermes が `move_head` で選んだジェスチャの即時開始（1 ターンあたりの予算は 4 秒）、待機時の微動、追尾との調停、STOP の規則、強度（SET_LIMITS）を扱う。
  - 待機時の微動は、顔の計画からの要求（`requestIdleFaceMotion`）だけで動く。4〜10 秒ごとに乱数で動かす旧来の内蔵スケジューラは、2026-11-07 に撤去した。
- **音量の変更**　確定した音声ターンに限り、`HermesConversationService` が最初の返事の制御行から `volume` を取り出す。首と表情の先行実行から音量を除き、撮影・文字入力・再生済みの応答では音量を変えない。調整結果を待ってから成功時は同じ生成の本文、失敗時は端末の案内を読み上げる。
  - `VolumeController` は会話用の音声セッションと `RobotLink` を共有する。STOP と PING を優先し、送信直前にも接続・期限・音量を確認する。1押しごとに `outputVolume` を読み、指定方向への変化とその後の新たな ready を待って次へ進む。目標をまたいでも押し戻さない。
  - 1段750 ms、全体10秒・20押しが上限。出力先の変更、割り込み、取消、切断で残りを破棄する。送信済みの1押しは取り消せず、同時に押された本体ボタンとの区別もできない。
- **`RobotLink`**: BLE の通信。
  - 接続、暗号化、handshake、heartbeat、STATUS の鮮度。
  - コマンドを受け付けるかの判定と queue（同じグループは置き換え、motion 系は 0.3 秒で期限切れ、token を無効にすると queue から除く）。
- **`RobotSettingsModel` と `RobotCalibrationSession`**: 接続先、強度、追尾の設定、校正（校正中は首を専有する）。

### 首の安全上の約束事（変えるときは仕様とファームウェアに合わせる）

- **STOP**:
  - link を失ったときと background に入ったときは、STOP を送らない（ファームウェアが自分で中立へ戻る）。
  - 利用者が停止したときと新しい会話を始めたときは、必ず STOP を送る。
  - 手動の STOP は暗号化が済んでいれば受け付け、最優先で送る。
- **アプリが inactive の間**: 送れるのは heartbeat・STOP・settlement だけ。
- **追尾の上限**: ±45°/±10°、速度 20、0.2 秒以上の間隔、2° の不感帯。
- **待機時の微動の上限**: ±3°/±2°、速度 10。
- **自動電源オフ**: 待機と追尾がどちらもオフのときだけ行う。

## ファームウェア（`firmware/`）

- **`lib/catneck`**: `Protocol`（v1）、`SerialParser`、`Planner`、`Gesture`、`Axis`、`Supervisor`（安全状態機械）。
  - ACTIVE で動作・保守の通信（PING を含む）が 3 秒途絶えると RETURNING に入り、安全復帰速度で中立へ戻る。中立に着くか 2 秒の期限（期限では止まれる位置で保持）で RELAX_WAIT、さらに 2 秒で IDLE。BLE が切断されたら ACTIVE から待たずに RETURNING に入る。
- **音量リモコン**　FW 0.4.0 は同じ接続に HID Consumer Control を追加する。Info の bit2 が対応、STATUS の bit11 が送信可能。暗号化・登録・購読と接続世代を確認し、`0x0B` の指示で上げるか下げるかを1回通知する。`VolumeKey` は40 ms 後から解放を試み、解放できないまま200 ms に達したら切断する。押下は再送せず、首の通信途絶判定も延長しない。iOS が HID 接続を保つ場合、背景化だけでは BLE が切れず、首の復帰開始が最後の首の通信から3秒後になることがある。
- **`src`**: `main`、`Console`、platform（`BleTransport`（NimBLE）、`NvsStorage`、`SerialTransport`、`ServoDriver`）。
- **ビルドの env**: `xiao`（実機用）、`xiao_bringup`（サーボを出力しない）、`native`（ホストでの単体テスト）。

## 非同期処理の所有権の約束事（ConversationViewModel）

- **`lifecycleGeneration`**: 開始、一時停止、文字入力、scene が inactive になったときに進む。古い世代から届いた非同期の結果は捨てる。
- **`turnID`**: 1 回の返答ターン。表示・計測・失敗処理は、`activeTurnID` と一致するときだけ行う。
- **`captureID`**: 1 本の認識ストリーム。区切りの確定後に届いた末尾は、同じキャプチャのものだけをつなぐ。
- **`ConversationTurnOwner`**（lifecycle / turn / capture）: 失敗の後始末と計測の取り消しは、所有者が一致したときだけ行う。古い所有者が新しいターンの計測や trace を終わらせることはない。
- **操作の意図**: 前の後始末を待っている間に、後から開始・文字入力・一時停止が来たら、先に来た操作は取りやめる（`awaitTaskKeepingIntent`）。
- **cancel と join の順序**:
  - **失敗の終了**: 返答・文字入力・開始前の確認・聞き取りのどの失敗も `finishFailure` を通る。(1) 同期部で聞き取りの意図を消し、`failureCleanupTask` を最初の await より前に登録する。その Task が (2) 再生の join と、起点が認識を使っていれば認識の停止 → (3) 定型文があり所有者が一致していて audio session が未起動なら、話者と audio session の準備 → (4) 所有者が一致していれば phase を speaking にし、開始前も取り消せる子 Task で定型文を読み上げる（所有を失うと話者の停止より前に子だけを取り消し、後始末の Task は子を待ってから続行する） → (5) 話者の停止、audio session を起動していれば（音声の会話から引き継いだ場合と、起動を試みて失敗した場合を含む）その解除 → (6) 所有者が一致していれば失敗の表示（会話の復旧失敗なら paused）、の順で行う。所有者が変わると (3)(4) の新しい案内と (6) の表示は行わないが、(5) の停止・解除は必ず行う。後始末はこの Task だけが行うので、操作が重なっても `deactivate` は 1 回で、遅れて `activate` や読み上げが始まらない。
  - **一時停止**: まず世代を進めて paused を表示し、その後で実行中の作業を切り離す。そこから先は状況で二通り。
    - 通常: 再生の join → 話者の停止 → 認識の停止 → キャプチャ・区切り・ターンの join → audio session の解除。
    - 失敗の後始末の最中: 再生の join と話者の停止を行ってから `failureCleanupTask` を待つ（読み上げ中の定型文はここで止まり、その失敗の表示は出さない）。キャプチャと区切りの確定作業は cancel してから join する。
  - **shutdown**: 明示的な teardown の約束事として残している。今の本番 UI からは呼ばれていないが、テストの停止境界として使っている。
- **表示と聞き取りの再開**:
  - 文と文の間は口を閉じ、phase は speaking のままにする。
  - 返答全体が終わるまで聞き取りを再開しない。
  - 首の解放は 1 回だけ。
- **生成が途中で失敗したとき**: 失敗（生成の失敗、2000 字を超えたときの `inputTooLong` を含む）の後で、未確定の末尾を合成も読み上げもしない。
  - 回帰テストは `SentenceReplyPlaybackTests` と `ReplyPlaybackCoordinatorTests`。修正後の各20回、計40回の繰り返し試験で失敗0件（[検証記録](validation/2026-10-28-main-refactor.md)）。

## テストの入口

| 対象 | 入口 |
|---|---|
| iOS の単体・統合テスト | [Simulatorでビルド・テスト](guides/development.md#simulatorでビルドテスト)（`make test`）。Hermes の応答にはテスト用 transport を使う |
| Hermes の会話 | `HermesConversationServiceTests`、`HermesSubmissionUncertaintyTests`、`HermesConversationBoundaryTests`、`HermesConnectionSettingsTests`、`HermesModelSelectionTests`、`HermesAuthorizationRecheckTests`、`HermesConversationExitTests`、`ConversationHistoryModelTests`、`HermesConversationLiveSupportTests`（受入試験の fault fixture） |
| 会話の状態機械 | `ConversationViewModelTests`、`ConversationRecoveryTests`、`ConversationAutoResumeTests`、`ConversationNewSessionTests`、`ConversationMemoryIntegrationTests`、`ConversationIdleIntegrationTests`、`FailureGuidanceTests`（失敗の定型文と後始末） |
| 再生と計測 | `SentenceReplyPlaybackTests`、`ReplyPlaybackCoordinatorTests`、`ReplyPlaybackIntegrationTests`、`ConversationLatencyTests`、`ReplyTraceTests`、`VoiceTurnLatencyRecorderTests` |
| 表示と VoiceOver | `ConversationViewStateTests`、`ConversationAccessibilityTests`、`FaceConversationPresentationTests` |
| Hermes の端末操作 | `HermesDeviceActionsTests`、`HermesDeviceTurnTests`、`DeviceNeckActionTests`、`DeviceExpressionActionTests`、`DeviceLookActionTests` |
| 首と追尾 | `MotionCoordinatorTests`、`FaceTrackingMotionTests`、`RobotLinkTests`、`RobotLifecycleIntegrationTests`、`RobotProtocolTests` |
| 実機専用（通常のテストではスキップ） | `scripts/run_hermes_conversation_live_test.py`（Debug 専用。Hermes の隔離 profile と Mac の LAN relay、偽の radio とカメラ。手順は `scripts/hermes-conversation-live-test.md`）、`SupertonicIntegrationDeviceTests` scheme と `scripts/run_supertonic_integration_device_test.sh`、`scripts/run_robot_motion_device_test.sh`（7 動作×3 強度。首が見える状態で実行する） |
| プロジェクト生成の契約 | `make project-check`（pbxproj と共有 scheme は直接編集しない） |
| 顔の描画計測 | `scripts/render_face.sh check` と `scripts/render_face.sh measure`。新しい round は顔が 9 から、寝顔が 3 から |
| Python のスクリプト | `make check`（文書のリンク、音声資産の準備・検証、実機結果の集計） |
| ファームウェア | `make firmware-test`（ホストの試験と通信ツールのテスト）、`make firmware`（ビルドのみ） |
| 顔サイズ調整ツール | `tools/face-size-tuner`（[使い方](../tools/face-size-tuner/README.md)） |
