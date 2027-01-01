# 実機でのビルドと確認

コマンドはどれもリポジトリの一番上のフォルダで実行します。

## iPhoneでビルド・実行

基準実機は、USB-C接続したiPhone 16 Proです。端末をロック解除し、このMacを信頼してDeveloper Modeを有効にします。Xcode用のdestination IDと`devicectl`用のdevice IDを次で確認してください。

```bash
xcodebuild -project CatRobot.xcodeproj -scheme CatRobot -showdestinations
xcrun devicectl list devices
```

表示されたIDを使い、Automatic Signingのままビルド、インストール、起動します。

```bash
make install XCODE_DEVICE_ID='<xcodebuildが表示したiPhoneのID>' CORE_DEVICE_ID='<devicectlが表示したiPhoneのID>'
```

`XCODE_DEVICE_ID` は必須です。両方の ID が同じなら `CORE_DEVICE_ID` は省略できます。音声資産は先に `make setup` で準備してください。インストール時は毎回 Debug 版をクリーンビルドします。

プロジェクトはAutomatic Signing、team `VUB4VP6453`、bundle ID `com.kamby.CatRobot`です。Apple側で最新のProgram License Agreement（PLA）が未同意だと署名ビルドが停止するため、その場合はApple Developerアカウントで契約へ同意してから再実行します。これはSDKの不足とは別の署名要件です。

最初の実機確認では、「…」→「設定」→「Hermes 接続」で接続先と API キーを保存してから、次を順に試します。

1. 前面カメラを画面の左にした横向きで起動し、「会話を始める」からマイクとカメラを許可する。
2. 猫へ顔を向けたまま、呼びかけの言葉なしで「短く自己紹介して」と話し、表情、口の動き、読み上げ、聞き取り再開を確認する。VoiceOverでは猫のボタンの「その他のコンテンツ」から返答の全文を確認する。
3. 返答後30秒以内に顔をそらして続きを話し、会話継続中も返答できることを確認する。
4. 最後の返答から30秒以上空け、顔をそらして呼びかけの言葉を含まない発話を試し、無応答のまま聞き取りが続くことを確認する。
5. 最後の返答から30秒以上空け、顔をそらしたまま「キャロット」だけと話して「なあに？」と答えることを、続けて「ねえキャロット、天気は？」「天気教えて、キャロット」のように文の途中や最後に呼びかけを入れて返答することを確認する。「…」→「設定」→「声と待機時間」で入力欄の右端のマイクから呼びかけの言葉を入力し、確かめて保存した後、新しい言葉で同じように応答することも確認する。
6. 聞き取り中にホーム画面へ移ってアプリに戻ると、自動で聞き取りが再開し、新しい発話を拾い、直前の返答が重複しないこと、猫をタップすると一時停止し、もう一度タップで再開することを確認する。
7. 「…」→「文字で話しかける」から送信し、入力欄に続けて書けることを確認する。入力欄の左の「×」で戻り、「…」→「会話の履歴」を開いて、いまの発言と猫の返事を確認する。

## 音声の停止と再開

実機で短い音声を流せるときは、Xcode で `AudioSessionDeviceTests` スキームと接続した iPhone を選び、Test を実行してアプリを前面に保ちます。このスキームは通常の会話を起動せず、この試験だけを実行します。マイク入力、セッションの停止と再開、読み上げ開始と完了、再度のマイク入力を確認します。発話は不要です。終了後は CatRobot スキームに戻します。

Bluetooth イヤホンで試すときは、実行前に出力先に選び、音量を下げます。試験中は接続を変えません。Xcode のコンソールで `Audio session test started on Bluetooth: true` を確認します。`true` なら、聞き取り後と読み上げ中も Bluetooth 出力（A2DP または HFP）が続くことを検査します。`false` なら、試験に成功しても Bluetooth 出力は未確認です。

通常版でも次の操作を確認します。権限と出力先は最後に元に戻します。

| 操作 | 期待する結果 |
|---|---|
| iPhone の設定で CaRot のマイクをオフにして会話を始める | マイクの許可を案内し、録音や読み上げを始めない。文字入力は使える |
| 許可を戻して聞き取り中にタイマーの音などで割り込みを起こす | 会話画面を前面に保ったまま音声セッションが中断した場合、停止後に勝手に再開しない。猫をタップすると聞き取りに戻り、「キャロット」と呼ぶと一度だけ返事が聞こえる |
| Bluetooth イヤホンを出力先に選んでから CaRot を開く。A2DP では本体マイクを使うことがあるため、iPhone に向かって呼びかける。ホーム画面から戻ってもう一度呼びかける | いずれもタップせず聞き取りを開始し、返事がイヤホンから一度ずつ聞こえる |
| 聞き取り中や読み上げ中にイヤホンを接続・切断する | 出力先の切り替えで一時停止する。タップ後に新しい発話を拾い、次の返答が現在の出力先から一度だけ聞こえる |

## 首の動作の実機確認

7動作×3強度の実機確認は、ロボットを見られる状態で次の専用runnerを使います。iPhoneに保存済みの接続先名を指定し、`small` → `medium` → `large` を1段階ずつ実行して見た目を確認します。全体の「動きの強さ」は保存済み設定を使用します。通常テストとSimulatorではスキップし、実機でも明示の実行条件がなければBLEを起動しません。

```bash
scripts/run_robot_motion_device_test.sh --attended '<iPhone UDID>' small '<保存済みのロボット名>'
```

実行中はiPhoneを前面に保ち、「会話を始める」を押さずに待ちます。動作順は `nod` / `shake` / `tilt` / `look_up` / `look_down` / `look_at_user` / `center`。最後の2つは小さく横を向かせてから戻します。結果JSONとxcresultは出力先に保存し、実行成功は動作サイクルの完了を示します。方向・振幅はSTATUS軌跡、滑らかさは観察で確認します。音声入力・実際の読み上げとの同期は別の試験です。`ROBOT_BUILD_ONLY=1` ならビルドだけを行います。

## Hermes接続診断（開発専用）

Debugビルドを `HERMES_PROBE=1` で起動する専用のXCTest hostで、Windows上の隔離したHermes環境との文字・認証・取消・模擬端末ツールの往復を検証します。端末ツールは文字列を返す `echo` だけです。このhostは会話用のcomposition、マイク、カメラ、BLE、音声出力を生成しません。

ローカルネットワークの用途は、同じネットワーク上のMacにある検証用relayへのHTTPS接続です。用途説明は共有Info.plistに置くためReleaseにも宣言されます。診断実装はDebug限定で、開発用診断だけがこの接続を使います。専用APIキーはKeychainへ保存し、取込用ファイルは保存後に削除します。キーをリポジトリ、アプリのリソース、ログへ含めません。

Mac側relayとMCP serverの運用は`tools/hermes-probe-relay/README.md`、検証記録は`docs/validation/2026-11-10-hermes-connection-probe.md`を参照してください。

通常の会話の受入試験（Debug 専用。Hermes の隔離した profile と、Mac の LAN relay の文字だけの会話 mode を使う）は `scripts/hermes-conversation-live-test.md` と `scripts/run_hermes_conversation_live_test.py` にあります。普段の composition の返事・履歴・取消・再接続を、偽の radio とカメラで確かめます。
