# CaRot 音声による音量操作 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans with the requested Codex / Claude pair. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 声で頼んだときにiPhoneの現在の出力先の音量を上下し、調整後の音量で返事をする。

**Architecture:** Hermesが既存の制御行と自然な返事を一度に生成する。iPhoneが1押しずつ依頼し、XIAOが同じBLE接続で音量キーを押して離す。iPhoneが音量変化を確認し、返事か端末の案内を選ぶ。

**Tech Stack:** Swift、XCTest、CoreBluetooth、AVAudioSession、PlatformIO、C++、NimBLE-Arduino 2.5.1。

**Spec:** [承認済みの設計](../../specs/2026-12-30-carot-voice-volume-design.md)

実施結果は[実機と自動試験の記録](../../validation/2026-12-31-carot-voice-volume.md)を参照。チェックは各手順の目的を満たしたことを示す。試験名とコード例は計画時のもので、実装では一部の試験やコミットを分けた。

## Global Constraints

- 高速化を含むmainを基点に `feature/carot-volume` でペア作業。1人ずつ編集、交代は受領後。下の作業ごとに失敗を先に確認する。
- 対象は5E8Eのみ。校正6.5,0.0、反転0,1、両軸11.11、保存済み。NVSとボンドは消去しない。DFE6には書き込まない。
- アプリ実装の前にPWMなしで音量キーを実測する。画面、ショートカット、機種別音量表、追加のHermes通信は設けない。
- FWのコマンドは `firmware/` で実行。Swiftのファイルを変更したらルートで `ruby scripts/generate_project.rb` と `ruby scripts/test_generate_project.rb` を実行し、生成差分も同じコミットに含める。
- iOSの試験は `xcodebuild -project CatRobot.xcodeproj -scheme CatRobot -destination "platform=iOS Simulator,id=$SIMULATOR_UDID" -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=YES test` を使う。個別試験では `-only-testing:CatRobotTests/クラス名` で絞る。変更対象だけをパス指定してコミットする。

## Review Focus

1. 特性通知の購読解除と切断が押下に重なっても長押しや再実行がない。
2. 旧FWと未登録機では首だけ引き続き使える。
3. 目標をまたいだら逆に押し返さず、0から再び上げられる。
4. 途中経過が訂正されても余分に押さず、失敗時に成功の返事を読まない。
5. 文字入力、過去の会話、切断後の再接続で音量が変わらない。

---

### Task 1　音量コマンドとキーの解放

**Files**　`firmware/lib/catneck/src/catneck/` の `Protocol.h`, `Protocol.cpp`, `Supervisor.cpp` と新規 `VolumeKey.h`。試験は `firmware/test/test_protocol/test_protocol.cpp`, `firmware/test/test_supervisor/test_supervisor.cpp` と新規 `firmware/test/test_volume/test_volume.cpp`。

**Interfaces**　既存の `decodeCommand` に `CommandType::Volume` と `uint8_t volume`。新規 `VolumeKey` で `bool press(uint8_t direction, uint32_t nowMs)`, `void tick(uint32_t nowMs)`, `void reset()`, `bool ready() const`。送信先の `bool send(uint8_t bits)`、`bool reachable()` と `void disconnect()` を実機と偽物で差し替える。

- [x] 先に `test_volume_command`（`TEST_ASSERT_TRUE(decode({0x0B, 1}).ok)`、2も受理、3と長さ違いは拒否）、`test_volume_does_not_refresh_silence`（3秒で復帰、PWMと拒否数は不変）、次の試験を加える。

```cpp
// test_release_even_on_notify_failure。out は送信値を記録する偽物
TEST_ASSERT_TRUE(key.press(1, 0));
TEST_ASSERT_FALSE(key.press(2, 20));
out.failRelease = true;
key.tick(40);
TEST_ASSERT_EQUAL_UINT8(0, out.last);
key.tick(200);
TEST_ASSERT_TRUE(out.disconnected);
```

- [x] `pio test -e native` で未実装による失敗を確認する。
- [x] 上記の型を実装する。音量だけは首の通信処理より前に分ける。押下の再送は禁止し、解放だけを再試行する。押下の送信失敗はfalseで待機に戻る。押下中の購読解除は切断、切断後は保留なしとする。
- [x] 同じ試験で全件成功を確認する。`test_press_failed` は送信1回のみ、`test_reset_while_pressed` は切断後の送信0回、`test_unsubscribe_during_press` は `TEST_ASSERT_TRUE(out.disconnected)`。時刻の折り返しも含める。
- [x] `git commit -m "Add single-press volume commands independent of neck control"` を対象パスに限定する。

### Task 2　同じ接続にHIDを加え、5E8Eで確かめる

**Files**　`firmware/src/platform/BleTransport.{h,cpp}`, `firmware/src/{BleHooks.h,Console.cpp,main.cpp}`, `firmware/lib/catneck/src/catneck/Config.h`, `firmware/test/test_serial_parser/test_serial_parser.cpp`, `firmware/README.md`。

**Interfaces**　Task 1の送信先をNimBLEで実装。購読の復元が接続完了より先に届く場合も、受入時に同じハンドルかを照合する。`VolumeKey::tick()` は押下中と解放通知の直後に購読を照合し、失っていれば切断する。試験用 `bool sendVolumeKey(uint8_t direction, uint32_t nowMs)` を `BleHooks` に追加する。プロトコル1、FW 0.4.0、Info bit2、STATUS bit11、Consumer ControlのE9とEAのみ。

- [x] `test_volume_hex` で `HEX 0B 01` を復号した方向が1であることを確認。`test_volume_requires_same_subscribed_peer` は接続世代の変更後に古い要求を渡し `TEST_ASSERT_EQUAL(0, out.pressCount)`。
- [x] `pio test -e native` で接続世代の確認がまだないことを確認する。
- [x] 暗号化・登録済みの受入接続に限定し、世代と購読を確認。コールバックから既存イベント列を介してloopでのみキー状態を更新する。外部給電のため付属の電池特性は100%固定、通知は送らない。解放できなければ切断。20 ms周期で処理してSTATUSに合成する。シリアルの音量命令は `CATNECK_NO_PWM` のときだけ許す。
- [x] `pio test -e native`, `pio run -e xiao_bringup -e xiao` で成功を確認する。
- [x] INFOを照合し、`pio run -e xiao_bringup -t upload --upload-port /dev/cu.usbmodem101` 後にPWMなしと校正の維持を再確認。ペアリング、上下各1段、長押しがないこと、画面キーボードを確認する。成立しなければiOS側の開発前に方式を見直す。
- [x] 確認した登録手順を記録する。INFOで登録数を控え、再起動後の購読復帰と低残量の誤通知がないことを確かめる。`git commit -m "Add paired BLE consumer volume controls to CaRot"`。

### Task 3　iPhoneから1段ずつ調整する

**Files**　`CatRobot/RobotLink/{RobotProtocol,RobotTransport,RobotLink}.swift`, 新規 `CatRobot/Conversation/Tools/VolumeController.swift`。試験は `CatRobotTests/RobotLink/{RobotProtocolTests,RobotLinkTests}.swift` と新規 `CatRobotTests/Conversation/Tools/VolumeControllerTests.swift`。

**Interfaces**　`enum VolumeKey: UInt8, Sendable { case up = 1, down = 2 }`、`RobotCommand.volume(VolumeKey)`、優先度 `.volume`。新規 `enum VolumeRequest: Equatable, Sendable { case steps(Int), percent(Int), points(Int), invalid }`。既存の `RobotLinkControlling`、`RobotClock`、`AudioSessionControlling` を受ける `@MainActor VolumeController` の `func adjust(_ request: VolumeRequest) async throws -> VolumeResult`。結果は `changed, atLimit, alreadyNear, unavailable, unconfirmed`。取消時だけキャンセルを伝播する。

- [x] `testVolumeCommand` と `testVolumeRequiresCurrentReadyConnection` で符号化・旧FW・古いSTATUS・STOPとPINGの優先・切断時の失効を確認。疑似接続と時計で次の操作列を固定する。

```swift
XCTAssertEqual(try RobotProtocol.encode(.volume(.down)), Data([0x0B, 2]))
// testStopsOnCrossing。0.38 → 0.46 → 0.54、目標50%。途中のready解除は省略
XCTAssertEqual(keys, [.up, .up])
XCTAssertEqual(result, .changed)
// testUnavailableDoesNotSend。bit2なし、bit11なし、1秒以上古いSTATUS
XCTAssertTrue(keys.isEmpty)
XCTAssertEqual(result, .unavailable)
```

- [x] 個別試験で新しい型がなく失敗することを確認する。
- [x] 既存の `send(_:priority:token:expiresAt:)` を使い、音量専用の非モーション優先度を設定。段数・目標％・相対％で1つのループを共有する。1件ずつ同じ接続で送り、音量変化後の新しいreadyを待って次へ進む。購読は送信前から始める。取消時は `invalidate(_:)`。期限は1段750 ms、全体10秒・20回（初期案の6秒を実測後に変更。理由は仕様書）。目標±3ポイント、通過、端、相対％は仕様書の規則を使う。
- [x] 3クラス成功を確認。`testZeroAndBounds` は0から上げられ、最大からは上に押さない。`testNoRetryAfterTimeoutOrReverseOrMissingReady` と `testNoRetryAfterRouteChangeOrCancellation` は送信1件だけ、復帰時0件。逆向きの変化と途中の取消でも次を送らない。
- [x] `git commit -m "Adjust current output volume one confirmed key at a time"`。

### Task 4　Hermesが依頼を判断し、結果を確かめて話す

**Files**　`CatRobot/Conversation/Integration/{ConversationViewModel,ReplyPlaybackCoordinator}.swift`, `CatRobot/Conversation/Services/Hermes/{HermesConversationService,HermesDeviceActions,HermesConversationInstructions}.swift`, `CatRobot/Conversation/Tools/ConversationToolProvider.swift`, `CatRobot/App/ConversationComposition.swift`。試験は `CatRobotTests/Conversation/Services/Hermes/{HermesDeviceActionsTests,HermesConversationServiceTests}.swift`, `CatRobotTests/Conversation/Integration/{ReplyPlaybackCoordinatorTests,ConversationViewModelTests,AppCompositionTests}.swift`。

**Interfaces**　`ReplyPlaybackCoordinator.run` に `isVoice: Bool = false` を追加。既存のターン情報と同様に `@TaskLocal static var isVoice = false` を持つ `ReplyInputContext` を使い、両方の生成経路で開始時に `HermesReplyOperation` に写す。`HermesDeviceActions.volume: VolumeRequest?` と `HermesDeviceFeedback.volume: VolumeResult?`、Task 3の `adjust(_:)` を使う。

- [x] `testVolumeOnlyControl`、`testNoVolumeWhileStreaming`、`testFailureSpeaksLocalGuidanceAndListens`、`testTypedInputAndHistoryNeverPress` で次を確認。分割・訂正・重複、撮影同時、失効も試す。

```swift
let parsed = try HermesDeviceActions.parse("CAROT_ACTIONS\n{\"volume\":{\"steps\":-2}}\nこれくらいでどう？")
XCTAssertEqual(parsed?.actions.volume, .steps(-2))
// 途中は押下0、先読み0。確定後に1回だけ依頼し、結果を返すまでは発話0
XCTAssertEqual(requests, [.steps(-2)])
XCTAssertTrue(speech.isEmpty)
// 失敗時のみ
XCTAssertFalse(spokenText.contains("これくらいでどう？"))
```

- [x] 上の5クラスで旧版が音量を扱えないことを確認する。
- [x] 確定音声だけ `isVoice: true`。Hermesには指定1〜16段、目標0〜100%、増減1〜100ポイントのうち1つと自然な返事を求める。音量欄のみの復号失敗は `.invalid` とし、会話を終了せず端末で案内する。`{"steps":30}` と `{"steps":"2"}` では押下0件、案内後に聞き取りを再開することを試験する。早期処理から音量だけ外し、確定した依頼を一度だけ処理する。端末の案内も通常の返事として返す。音声セッションとRobotLinkは既存インスタンスを共有する。
- [x] 上記5クラスと `SentenceReplyPlaybackTests` を実行し、成功文が調整後だけに届くこと、通常会話では先読みが残ることを確認する。
- [x] `git commit -m "Handle spoken volume requests in one Hermes reply"`。

### Task 5　全体と実機で確かめる

**Files**　`README.md`, `docs/architecture.md`, 新規 `docs/validation/2026-12-31-carot-voice-volume.md`。

- [x] 生成確認、iOS全体試験、native試験とFW両環境のビルドを実行する。対象SHA、結果、スキップ、統合前との違いを記録する。
- [x] 固定した候補をClaudeの `/simplify` とCodexの独立レビューで確認する。修正したら該当試験を再実行し、最終成果物に対応させる。
- [ ] 5E8Eで校正を再照合し、通常版とiPhoneで仕様書の実機条件を確認する。音声例、音量0、外部出力、画面キーボード、背景復帰、STOPと正面復帰を確認する。端末操作・感想が必要な項目は利用者の確認を記録する。
- [x] 使い方と観測結果を残し、`git commit -m "Document CaRot volume controls and validation"`。音量機能の公開や別個体への書き込みは含めない。
