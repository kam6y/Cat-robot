# CaRot Dock Start Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 充電時は選択済みボディへの接続を確認したときだけ起こし、手動では寝顔とアクションボタンから起こせるようにする。

**Architecture:** アプリ内の照会専用Centralと条件付き前面化を組み合わせ、前面で接続を再確認する。WidgetKitは表示だけを担当し、手動の起動と合わせて本体の会話開始処理へ渡す。首の猶予は既存のBLE送信可否判定に集約する。

**Tech Stack:** Swift 6 strict concurrency / iOS 27 / SwiftUI / CoreBluetooth / App Intents / WidgetKit / XCTest / xcodeproj 1.27.0

**Spec:** [CaRotをドックに置いて起こす](../../specs/2026-12-31-carot-dock-start-design.md)

## Global Constraints

- 5E8Eで最初に背景照会を試す。実機の充電トリガー、ロック中の認証、終了後の挙動は個別に検証する。アプリが裏で動けても自動起動の成功とは扱わない。
- 待ち時間は最長5秒、照会間隔は約0.25秒。未接続では確認も前面表示もなし。操作なしを優先し、必要なら接続時だけ1タップ。
- 自動起動のための常駐、スキャン、ペアリング、外部URLでのマイク起動、App Groups、ESP32の変更は行わない。
- 1人だけが編集し、以下の担当間でペア交代する。試験前後に候補の内容を照合し、編集と試験を重ねない。

## Review Focus

- 別個体や同名機だけの接続、準備中の選択変更、待ち時間ちょうどの結果を拒否する。
- 明示切断後の古い完了で抑止を消さず、手動再接続で復帰できる。
- 背景だけの起動、認証取消後や接続喪失後にマイクと首が動かない。
- ウィジェット経由と通常復帰の順序が変わっても、眠りと一時停止、校正を区別する。
- 接続直後の首の動作は2秒抑え、停止は通し、古い動きを再生しない。

---

各Swift変更後に `ruby scripts/generate_project.rb` を実行。生成した `CatRobot.xcodeproj` も変更と一緒に記録する。以下の `$TEST` は `xcodebuild test -project CatRobot.xcodeproj -scheme CatRobot -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath /tmp/CaRotDockDD CODE_SIGNING_ALLOWED=NO`。シミュレータは利用可能なiOS 27のiPhone。各項目の最初の試験は該当クラスに `-only-testing:CatRobotTests/クラス名` を指定する。

### Task 1　接続中の個体の照会と実機での成立確認（Codex）

**Files:** 新規 `CatRobot/App/DockConnection.swift`、`CatRobotTests/App/DockConnectionTests.swift`。変更 `CatRobot/RobotLink/RobotPreferences.swift`、`CatRobot/RobotLink/RobotLink.swift`、`CatRobotTests/RobotLink/RobotLinkTests.swift`。

**Interfaces:** 既存の `RobotClock` と `RobotPreferences.selectedDevice` を使う。`DockConnection.waitForMatch() async -> UUID?` と `RobotPreferences.dockWakeSuppressed: Bool` を提供する。

- [ ] `testExplicitDisconnectSuppressesDockUntilReselected` で `XCTAssertTrue(reloaded.dockWakeSuppressed)` と選択後のfalseを検査。`testWaitForSelectedOnly` で0秒・4.75秒の一致、5秒の不一致、無許可、電源オフ、同名別ID、選択変更、取消、待機中の手動起動を検査。
- [ ] 対象試験が失敗することを確認する。明示切断の保存は通常の再接続挙動を変えず、選択と新しい前面の準備完了で解除する。
- [ ] 専用のCentralで権限、初回設定と対象IDを確認し、独自サービスで現在接続中の機器のみを照会する。時計と照会結果を差し替え、実機の背景診断には一時的なDebug起動で同じ判定を使う。
- [ ] 上記試験を通し、署名ビルドをiPhoneで `xcrun devicectl device process launch --no-activate` から検査する。観測の可否を残し、照会できなければ前面化しない。診断専用コードは除き再試験する。
- [ ] `git commit -m "feat: check the selected CaRot connection without opening the app"`。対象は上記ファイルと生成物。

### Task 2　寝顔ウィジェットとプロジェクト構成（Claude）

**Files:** 新規 `CaRotWidgets/CaRotWidgets.swift`、`CaRotWidgets/Info.plist`、変更 `scripts/generate_project.rb`、`scripts/test_generate_project.rb` と生成物。

**Interfaces:** `Widget.kind` の値は `CaRotSleepingWidget`。引数やURLを受け付けず、本体に同名のアクティビティを渡す。拡張IDは `com.kamby.CatRobot.Widgets`。

- [ ] `ruby scripts/test_generate_project.rb` に `assert(widget.product_type == "com.apple.product-type.app-extension", "widget extension missing")` 相当と、本体への埋込・依存、拡張のソースと資産の限定を追加。拡張がなく失敗することを確認する。
- [ ] 生成側で署名・Info.plistと依存を作る。`systemSmall` と `accessoryRectangular` の静止した寝顔と「CaRotを起こす」のVoiceOver名を実装する。既存の金色の弧、青いZ、鼻と口に合わせる。
- [ ] 生成を2回実行し差分不変。生成試験とシミュレータビルドが通り拡張が入ることを確認する。
- [ ] `git commit -m "feat: add sleeping CaRot widgets for the Lock Screen and StandBy"`。

### Task 3　起動要求の受渡しと会話・首の制御（Codex）

**Files:** 新規 `CatRobot/App/CaRotIntents.swift`、`CatRobot/App/WakeRequest.swift`、`CatRobotTests/App/WakeRequestTests.swift`。変更 `CatRobot/App/AppRootView.swift`、`CatRobot/App/ConversationAppCoordinator.swift`、`CatRobot/RobotLink/RobotTransport.swift`、`CatRobot/RobotLink/RobotLink.swift`、`CatRobotTests/Conversation/Inactivity/ConversationIdleIntegrationTests.swift`、`CatRobotTests/RobotLink/RobotLinkTests.swift`。必要に応じ既存の待機状態の所有者にも停止入口を追加。

**Interfaces:** `WakeRequest` は一度だけ消費する起動要求。自動はTask 1の照会成功を受け、前面移行と再照会を経て起こす。手動はTask 2のkindまたはショートカットを受ける。`RobotLinkControlling.holdWakeMotion()` は実機の送信制御に2秒の猶予を加える。

- [ ] `testAutomaticWakeRevalidatesAfterForeground` で認証取消、前面先行／要求先行、同時要求、手動優先、再照会失敗を検査。`testWakeIsIdempotent` で睡眠からの再開後に `XCTAssertEqual(starts, 2)`、通常復帰では眠ったまま、明示停止を充電が解除しないこと、設定中は開始しないことを検査。
- [ ] `testWakeMotionHold` で2秒未満の自動送信が `.notReady`、停止は成功、2秒後に新規命令だけを許すことを検査。対象試験の失敗を確認。
- [ ] 自動「ドックでCaRotを起こす」と手動「CaRotを起こす」を公開。前面の合図と確認中の処理を一つにまとめ、背景処理は会話を開始せず、寝顔の復帰と開始を重複させない。接続喪失時は寝顔で待つ。
- [ ] 既存の送信可否判定で猶予中の動作を拒否する。対象試験に加え `ConversationAutoResumeTests` と `OnboardingSettingsTests` を実行する。
- [ ] `git commit -m "feat: wake CaRot on a verified dock connection or manual request"`。

### Task 4　統合検証と利用手順（ペア）

**Files:** `README.md`、`docs/validation/2026-12-31-carot-dock-start.md`。

- [ ] `ruby scripts/test_generate_project.rb`、`$TEST`、`git diff --check 266a47e` を実行し失敗を解消。README記載の実機ビルドを行い、拡張署名、App Shortcutsのメタデータ、本体の上書きと通常起動を確認。
- [ ] 手動での配置、充電の個人用オートメーション、認証は実施できた操作と残る操作を分ける。端末状態、成功回数と必要な操作数を記録。検証できない経路の成功を断定しない。
- [ ] `git commit -m "docs: explain CaRot dock setup and record validation"`。固定した候補でペアの独立レビューを行い、修正した場合は該当試験と成果物を更新する。
