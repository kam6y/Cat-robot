# 文書の索引

`docs/` にある文書の案内です。はじめて読むときは [README](../README.md) から進んでください。

| 場所 | 入っているもの |
|---|---|
| [`guides/`](#ガイドguides) | 使い方、設定、ビルドの手順 |
| [アーキテクチャ](architecture.md)、[アプリ全体の分岐図](application-flow.html) | 今のアプリの構成、非同期処理の約束事、動作の流れ |
| [`hardware/`](#ロボットの個体hardware) | ロボットの個体ごとの設定 |
| [`specs/`](#今の仕様specs) | 今の動作の基準になる仕様 |
| [`design/`](#採用済みのデザイン資料design) | 採用した絵と描画の比較 |
| [`validation/`](#日付つきの検証記録validation) | その日にその版で確かめたことの記録。今の状態を保証するものではありません |
| [`archive/`](#過去の資料archive) | 役目を終えた仕様と計画 |

分岐図は手作業で更新しています。内容が食い違う場合は、アーキテクチャとコードを確認してください。

**新しい仕様は `docs/specs/`、終わった計画は `docs/archive/plans/` に置きます。** `docs/superpowers/` は使いません。

## ガイド（`guides/`）

| 文書 | 内容 |
|---|---|
| [CaRot の使い方](guides/using-carot.md) | 主な機能、設定、返事が始まるまでの時間、制約 |
| [Hermes の接続と会話の記録](guides/hermes.md) | 接続先と API キー、つながらないときの動作、端末に残すもの |
| [ロボットの接続と動き](guides/robot.md) | 接続、校正、音量、首と表情、撮影 |
| [ドックに載せて起こす](guides/dock-wake.md) | 充電、ウィジェット、アクションボタンの設定 |
| [開発環境とビルド](guides/development.md) | 必要なもの、プロジェクト生成、Simulator でのテスト、コードの構成、ブランチの運用 |
| [音声資産の準備](guides/voice-assets.md) | 読み変換、Supertonic、Smart Turn の資産 |
| [実機でのビルドと確認](guides/device-testing.md) | 署名、インストール、最初の確認、首と Hermes の実機試験 |

## ロボットの個体（`hardware/`）

ロボットは 2 台あり、サーボの仕様とゲインが違います。ファームウェアを書き込む前に [ロボット個体ごとのサーボ設定](hardware/robot-units.md) を読んでください。ファームウェアの手順は [firmware/README.md](../firmware/README.md) にあります。

## 今の仕様（`specs/`）

2026-11-26 から、返事は設定した Hermes が担当し、声の宛先の判定は端末の中で、呼びかけの言葉（設定で文字か声で入力）と顔の向き、返事の後の会話継続窓だけで行います。現行の通信経路は[アーキテクチャ](architecture.md)に記載しています。仕様の本文に出てくる Claude や Haiku の部分は、書いた当時の構成です。

| 文書 | 対象 |
|---|---|
| [2026-10-23 iOS 首接続](specs/2026-10-23-ios-robot-link-design.md) | BLE 接続・校正・自動動作・安全な停止 |
| [2026-10-23 XIAO ファームウェア](specs/2026-10-23-xiao-firmware-ble-design.md) | プロトコル v1、安全状態機械、ペアリング |
| [2026-10-24 顔追尾](specs/2026-10-24-face-tracking-design.md) | 前面カメラによる顔追尾と首の調停 |
| [2026-10-24 照準補正の設定](specs/2026-10-24-face-aim-setting-design.md) | ヨー補正（初期値 8.5°、0〜20°、0.5° 刻み） |
| [2026-10-24 表情](specs/2026-10-24-face-expression-design.md) | 表情の種類・`express` tool・自動表情 |
| [2026-10-26 カメラを左に固定](specs/2026-10-26-fixed-left-camera-design.md) | 前面カメラを画面左、充電端子を右にした横向き固定 |
| [2026-10-26 待機と寝顔](specs/2026-10-26-idle-sleeping-design.md) | 無操作のときの待機・寝顔・停止・復帰 |
| [2026-10-26 look](specs/2026-10-26-look-design.md) | `look` tool による撮影と画像の寿命 |
| [2026-10-27 顔サイズ調整ツール](specs/2026-10-27-face-size-tuner-design.md) | 別アプリの顔サイズ調整（80% を採用） |
| [2026-10-27 UI 再編](specs/2026-10-27-ui-reorganization-design.md) | 設定の階層と会話画面の構成 |
| [2026-10-27 UI 仕上げ](specs/2026-10-27-ui-polish-design.md) | UI の仕上げ |
| [2026-10-28 顔の向きによる追尾条件](specs/2026-10-28-face-facing-gate-design.md) | 顔の向き（Vision の yaw/pitch）で追尾する顔を絞る条件。左右の判定中心は照準補正に連動 |
| [2026-10-29 日本語読み上げの修復](specs/2026-10-29-natural-japanese-speech-repair-design.md) | 日本語の原表記を保ち、Latin語/+だけを補正する現行仕様 |
| [2026-10-30 待機中の仕草とあくび](specs/2026-10-30-idle-cat-life-design.md) | まばたき、視線、ひげ、眠くなるときのあくび |
| [2026-11-05 Smart Turn](specs/2026-11-05-smart-turn-clean-design.md) | 音声だけで発話の終わりを判定する条件と、失敗したときの扱い |
| [2026-11-06 大きな数字の読み上げ](specs/2026-11-06-large-number-speech-design.md) | issue #24。数値表記を漢数字などへ直して読む範囲と保護する範囲 |
| [2026-11-06 音量0の警告](specs/2026-11-06-muted-audio-warning-design.md) | issue #26。再生音量0を警告チップで知らせ、音量を上げると消す |
| [2026-11-07 複数人の顔向き](specs/2026-11-07-multiple-facing-addressing-design.md) | issue #28。複数人でも1人以上がこちら向きなら宛先判定を省略 |
| [2026-12-30 声で音量を変える](specs/2026-12-30-carot-voice-volume-design.md) | ロボット経由で iPhone のメディア音量を変える手順、上限、安全の条件 |
| [2026-12-31 ドックに載せて起こす](specs/2026-12-31-carot-dock-start-design.md) | 充電、寝顔のウィジェット、コントロールから起こす条件 |

### 一部だけ有効な仕様

| 文書 | 対象 |
|---|---|
| [2026-10-11 要件定義](specs/2026-10-11-cat-robot-claude-neck-requirements.md) | アプリとロボット全体の要件。首・機構・BLE・安全の要件は有効。Claude による返事、記憶、利用量の項目は使っていない |
| [2026-10-28 日本語の読み変換](specs/2026-10-28-jpreprocess-pronunciation-design.md) | 辞書、ビルド、資産の検証は有効。日本語の全文をカナにする方針は [2026-10-29 の修復](specs/2026-10-29-natural-japanese-speech-repair-design.md)で置き換えた |
| [2026-10-29 話し始めるまでの短縮](specs/2026-10-29-response-latency-design.md) | 一文ずつ合成して次の一文を先に作る仕組みは有効。文の確定を待つ間の先行合成は 2026-12-31 に撤去し、今は文が届くとすぐ合成する |
| [2026-11-06 顔の向きによる宛先判定](specs/2026-11-06-facing-addressing-design.md) | issue #22。こちらを向いた顔があれば返事をする条件は有効。人数の条件は [issue #28](specs/2026-11-07-multiple-facing-addressing-design.md)で変更。AI による判定と聞き返しの部分は使っていない |
| [2026-11-09 端末内モデルの削除と Haiku への一本化](specs/2026-11-09-haiku-only-design.md) | issue #30。失敗の種類ごとの定型文と、声で案内してから表示する順番は有効。Haiku による宛先判定と Claude による返事は使っていない |

記憶管理画面、利用量・トークン数・利用料の計測と保存、日次上限は2026-11-10に撤去しました。この範囲は[Hermes 移行②の記録](validation/2026-11-10-remove-memory-ui-and-usage.md)を優先します。

## 採用済みのデザイン資料（`design/`）

- 猫の基準画: [cat-character-reference-v1.png](design/cat-character-reference-v1.png)（生成プロンプト: [prompt](design/cat-character-reference-v1.prompt.md)）
- 顔の採用原画（描画計測の基準）:
  - [neutral-b.png](design/face-expression-2026-10-26/neutral-b.png) と [happy-b.png](design/face-expression-2026-10-26/happy-b.png)（各 `.prompt.txt` つき）
  - 比較と最終レビュー: [visual-comparison](design/face-expression-2026-10-26/visual-comparison.md)、[visual-review-final](design/face-expression-2026-10-26/visual-review-final.md)
- 寝顔の採用下書き: [sleeping-draft.png](design/sleeping-2026-10-26/sleeping-draft.png)（[prompt](design/sleeping-2026-10-26/sleeping-draft.prompt.txt)、[visual-comparison](design/sleeping-2026-10-26/visual-comparison.md)）
- 採用したときの iOS 実描画の証跡:
  - 顔: `design/face-expression-2026-10-26/ios/round-8/`（幾何テキスト・provenance）
  - 寝顔: `design/sleeping-2026-10-26/ios/final/`（幾何・iOS と Mac の比較・provenance）

`scripts/render_face.sh` は上の採用原画 3 枚（neutral-b・happy-b・sleeping-draft）を読みます。この 3 枚を動かしたり消したりすると計測が止まります。

**レンダ round の番号は使い回しません。** 過去の round は基準コミットに残っています。次は顔が round-9 から、寝顔が round-3 から使ってください。round のディレクトリが空だと上書き防止が効かないので、番号は手で守る必要があります。

## 日付つきの検証記録（`validation/`）

各記録はその日の版での結果です。「未実施」「未確認」「未達」とされた項目は、後の記録で実施されていない限り、今も成立を確認していません。ここに挙げたのは、各記録に書かれている残りの項目の要約です。正確な条件は本文を見てください。

| 日付・対象 | 記録 | 残っている項目（記録の記述のまま。成功として扱わない） |
|---|---|---|
| 2026-09-26 Supertonic 音声 | [記録](validation/2026-09-26-supertonic-voice-integration.md)、[data](validation/data/2026-09-26-supertonic-voice-integration/) | 一文先読み（sentencePrefetch）を採用した根拠。ライフサイクル試験で、余分な権限確認を見逃す可能性が残る |
| 2026-10-11 Claude 会話エンジン | [記録](validation/2026-10-11-claude-conversation-engine.md) | T-AUTH-1 は合格（TestFlight）。T-AUTH-2 と T-DEV-1/2 は未実施。T-LAT-1 の簡易版は未達（字幕の中央値 2.21 秒、目標 1.5 秒／読み上げ開始の中央値 3.19 秒、目標 2.5 秒）で、50 ターンの受入は未実施 |
| 2026-10-23 XIAO ファームウェア | [記録](validation/2026-10-23-xiao-firmware.md) | 「未実施一覧」の 5 項目: 60 秒窓の外で未ペアを拒否、±60°/±30° の端、復帰中の PING を実機で、`pio device monitor` でリセットしないこと、tick の所要時間 |
| 2026-10-23 iOS 首接続 | [記録](validation/2026-10-23-ios-robot-link.md)、[動作 matrix](validation/2026-10-23-robot-motion-matrix-summary.json) | 2 台目の central を 60 秒窓の外で拒否、再接続時の予約と校正中断の全条件、校正専有の全条件、横向き＋最大文字＋実機 VoiceOver |
| 2026-10-24 表情 | [記録](validation/2026-10-24-face-expression.md) | 当時は、署名ビルド・実機での見た目・VoiceOver・キーボード・実音声・首と追尾の併用が未実施 |
| 2026-10-24 顔追尾 | [記録](validation/2026-10-24-face-tracking.md) | 反対向きの横向きと ±40° は未確認。複数の顔と 10 秒遮蔽は秒数を計測していない。校正画面の受入、500 ms 以下の遅延と PWM の跳ね、実温度＋Qi2 での 1 時間はいずれも未実施。**顔追尾の受入完了は宣言していない** |
| 2026-10-26 look | [記録](validation/2026-10-26-look.md) | 非鏡像の直接確認、OS 設定で権限を変えた後の復帰、取消の厳密なタイミング、熱・割り込み・起動速度、実 Claude での画像解釈とネットワーク上の扱いは未確認 |
| 2026-10-26 待機と寝顔 | [記録](validation/2026-10-26-idle-sleeping.md)、[レビュー](validation/2026-10-26-idle-sleeping-review.md) | 時間の境界と停止・復帰は Simulator の統合テストでしか確かめていない。レビュー後の修正は実機へ配っていない。R3 の制約（認識の終了処理が終わらないと待機が遅れる）が残る |
| 2026-10-26 相互レビュー | [記録](validation/2026-10-26-cross-review.md)、[詳細](validation/cross-review-2026-10-26/) | レビューの採否の記録 |
| 2026-10-27 顔サイズ調整 | [記録](validation/2026-10-27-face-size-tuner.md)、[詳細](validation/face-size-tuner-2026-10-27/) | 80% を採用して本体へ反映した記録 |
| 2026-10-27 UI 再編 | [記録](validation/2026-10-27-ui-reorganization.md) | 通常起動、実音声・カメラ・首の併用、実機 VoiceOver、キーボード表示時の配置は未確認。画像は基準コミットにある |
| 2026-10-27 UI 相互レビュー | [記録](validation/2026-10-27-ui-cross-review.md) | 最大文字でのカテゴリ詳細→校正→文字サイズ変更という逆の経路は未検証。配布後の通常起動と動作確認はしていない。画像は基準コミットにある |
| 2026-10-27 UI 仕上げ | [記録](validation/2026-10-27-ui-polish.md)、[詳細](validation/ui-polish-2026-10-27/) | 文字入力中は、聞き取り状態の切り替えで顔の高さが変わる場合がある（仕様として維持） |
| 2026-10-28 UI 最終レビュー | [記録](validation/2026-10-28-ui-final-review.md)、[詳細](validation/ui-final-review-2026-10-28/) | 最大文字の全画面キャプチャで顔が欠落した。原因は未確定 |
| 2026-10-28 顔の向き | [記録](validation/2026-10-28-face-facing-gate.md) | 実際の人の顔での判定（会話距離・画面端・眼鏡・照明、追尾の停止・約10秒での復帰・再開、閾値近くでの切り替わり、猫の顔を見たときに判定中心の -c 度付近になるか）、実際の Vision 推定値・サーボの挙動・消費電力・発熱は実機で未確認 |
| 2026-10-28 日本語の読み変換 | [記録](validation/2026-10-28-jpreprocess-pronunciation.md)、[計画](archive/plans/2026-10-28-jpreprocess-pronunciation.md) | 聴取による発音・自然さの評価は未確認。検証状況は記録を参照 |
| 2026-10-29 日本語読み変換の相互レビュー | [記録](validation/2026-10-29-jpreprocess-cross-review.md) | 双方の受領評価、補正漏れ/ビルド検査の修正、mmapの実機測定。発音・自然さの聴取評価は未確認 |
| 2026-10-29 話し始めるまでの短縮 | [仕上げと相互レビュー](validation/2026-10-29-response-latency-finish.md)、[旧54試行の履歴](validation/2026-10-29-response-latency.md)、[計画](archive/plans/2026-10-29-response-latency.md) | 日本語を残す現行方式66試行が基準合格。現モデル3件は再利用0件で、普段の会話の改善量・音声境界からの遅延・聴取評価は未確認 |
| 2026-10-29 日本語読み上げの修復 | [記録](validation/2026-10-29-natural-japanese-speech-repair.md) | 利用者がC方式を自然と選択。全体846成功/2skip、native22成功、実機固定文再生成功。未対応漢字と全文章/全声の品質は制約が残る |
| 2026-11-06 中立発話の履歴 | [記録](validation/2026-11-06-neutral-history.md)、[結果](validation/data/2026-11-06-neutral-history/results.json) | 履歴保存・次セッションの文脈は実VM/実記憶サービスで確認。実classifier・実モデルの意味解釈と実音声会話は未検証 |
| 2026-11-06 音量0の警告 | [記録](validation/2026-11-06-muted-audio-warning.md)、[結果](validation/data/2026-11-06-muted-audio-warning/results.json) | 実機で音量0の表示・音量復帰の解除を利用者が確認。inactive/全出力経路/実機VoiceOverの受入は未実施 |
| 2026-11-07 複数人の顔向き | [記録](validation/2026-11-07-multiple-facing-addressing.md)、[レビュー](validation/multiple-facing-review-2026-11-07/) | 自動1,004件成功、相互レビュー・文書修正確認済み。通常署名版は実機で起動済み。人による複数人条件は回答待ち、mainへの統合は未実施 |
| 2026-11-07 聞き返し前後の履歴 | [記録](validation/2026-11-07-clarification-history.md)、[計画](archive/plans/2026-11-07-clarification-history.md) | 実モデル72試行は初回不合格、指示文修正後の全件再実行で合格（返答・要約33件は両者の全件レビューが一致）。全suite 1,039件成功、通常署名版のbuild成功、両側の独立レビューと相互受領済み（採用は文書1件）。通常版の実機受入は利用者がOKと回答（個々の発話記録はない）。mainへのsquashと#28・#29のpushは利用者が承認済み（この記録の時点では未実行）。ほかの言い方や長い会話での正しさ、実token数・請求額は未確認 |
| 2026-11-07 挙動を変えない整理 | [記録](validation/2026-11-07-behavior-preserving-refactor.md)、[計画](archive/plans/2026-11-07-behavior-preserving-refactor.md) | 通常 suite は再実行で1,048/1,048、双方レビューのCritical・Importantは0。初回の顔描画失敗は原因未確定、T2失効試験の同期改善はMinorとして残す。11/8に実機Supertonic 5/18/10/3件と有料モデル72試行が成功、返答・要約33件の両者の意味判定が一致。通常版を実機で起動し、利用者が待機・あくび・追尾・設定復帰・あくび中の発話をOKと回答。robot motionの全ジェスチャ自動試験は未実行。mainへのsquashとpushは利用者が承認（この追記時点では実行前）。実token数・請求額は未計測 |
| 2026-11-10 返事を Hermes へ | [記録](validation/2026-11-10-hermes-conversation.md) | 返事・会話の続き・履歴を利用者の Hermes へ（設定・Keychain・未設定の案内・履歴・新しい会話の出口・401 の明示的な再確認）。当時の試験環境・結果と未実施の項目は記録を参照 |
| 2026-11-09 端末内モデルの削除と Haiku への一本化 | [記録](validation/2026-11-09-haiku-only.md)、[計画](archive/plans/2026-11-09-haiku-only.md) | 通常 suite 1,047 件成功。実モデルは r1 66/69 の不合格を指示文の修正で r2 69/69。独立レビューの重要指摘を修正・限定確認済み。通常署名版の実機受入は利用者が「問題なかった」と回答し、main への squash と push を承認済み（この記録時点では未実行） |

[整理と検証の記録](validation/2026-10-28-main-refactor.md)に、2026-10-28 の main 整理のテスト結果・退役したテストの理由・レビュー・ブランチ保全を記録しています。

### 表にない記録

残っている項目は本文を見てください。

- 2026-10-30 [待機中の仕草とあくび](validation/2026-10-30-idle-cat-life.md)
- 2026-11-05 [Smart Turn単体への整理（2026-11-05開始、2026-11-06完了）](validation/2026-11-05-smart-turn-clean.md)
- 2026-11-06 [issue #25: simplify・独立レビュー・相互受け止め](validation/2026-11-06-effort-cross-review.md)
- 2026-11-06 [issue #25: エフォート設定の検証](validation/2026-11-06-effort-settings.md)
- 2026-11-06 [issue #22 顔の向きによる宛先判定](validation/2026-11-06-facing-addressing.md)
- 2026-11-06 [Smart Turn修正 → issue #25スカッシュ統合](validation/2026-11-06-main-integration.md)
- 2026-11-06 [issue #24: 数値表記の読み上げ](validation/2026-11-06-number-speech.md)
- 2026-11-06 [Smart Turn: simplify・独立レビュー・相互受け止め](validation/2026-11-06-smart-turn-cross-review.md)
- 2026-11-10 [Hermes 移行①: 接続プローブ（文字往復・取消・模擬端末ツール）](validation/2026-11-10-hermes-connection-probe.md)
- 2026-11-10 [Hermes 移行②: 記憶管理画面と利用量処理の撤去](validation/2026-11-10-remove-memory-ui-and-usage.md)
- 2026-12-31 [CaRot アプリ全体のリファクタリング](validation/2026-12-31-carot-app-refactor.md)
- 2026-12-31 [CaRotの会話開始と中断後の復旧](validation/2026-12-31-carot-conversation-improvements.md)
- 2026-12-31 [ドック起動と寝顔の検証記録](validation/2026-12-31-carot-dock-start.md)
- 2026-12-31 [CaRot の旧モデル処理と案内の整理](validation/2026-12-31-carot-hermes-cleanup.md)
- 2026-12-31 [CaRot の音量操作の検証](validation/2026-12-31-carot-voice-volume.md)

## 過去の資料（`archive/`）

役目を終えた仕様です。今の動作の基準には使いません。

| 文書 | 対象 |
|---|---|
| [2026-10-28 main の整理](archive/specs/2026-10-28-main-refactor-design.md) | 責務の整理と旧経路の撤去。作業は完了 |
| [2026-11-06 エフォート設定](archive/specs/2026-11-06-effort-settings-design.md) | issue #25。Claude 用の設定。Hermes の「返答モデル」に置き換えた |
| [2026-11-06 中立発話の履歴](archive/specs/2026-11-06-neutral-history-design.md) | issue #23。元発話と正常完了した聞き返しを保存し、次のClaude応答へ渡す。肯定語で元発話を再送する部分は#29で廃止 |
| [2026-11-07 聞き返し前後の実際の発言](archive/specs/2026-11-07-clarification-history-design.md) | issue #29。聞き返しは 2026-11-26 に撤去した |
| [2026-11-07 挙動を変えない整理](archive/specs/2026-11-07-behavior-preserving-refactor-design.md) | #22〜#29 のあとの責務の整理。作業は完了 |

実装計画は [`archive/plans/`](archive/plans/) にあります。どの計画も実装は main に入っています。チェック欄が空のまま終わったものもあります。

### 前の場所からの読み替え

2027-01-01 に次のように移しました。日付つきの記録は当時のまま残しているので、本文に前のパスが出てきたら読み替えてください。

| 前 | 今 |
|---|---|
| `docs/superpowers/specs/` | `docs/specs/`、役目を終えた5件は `docs/archive/specs/` |
| `docs/superpowers/plans/` | `docs/archive/plans/` |
| `docs/robot-units.md` | `docs/hardware/robot-units.md` |
| `README.md` の各節 | `docs/guides/` |

### リポジトリから外した資料を取り出す

2026-10-28 の整理で、次の資料をリポジトリから外しました（719 ファイル）。

- 完了した実装計画
- 途中の顔レンダ round と iOS 撮影
- 旧 Gemma / MVP 期の仕様と検証データ
- UI 再編・相互レビュー・look の当時の画像
- 完了したエージェント作業記録

これらは基準コミット `69c2a229ac10f410d3101de468e198ad2fa60944` に変更されずに残っているので、次のように取り出せます。

```bash
git show 69c2a229ac10f410d3101de468e198ad2fa60944:<path>                        # 中身を表示
git restore --source 69c2a229ac10f410d3101de468e198ad2fa60944 -- <path>        # 作業ツリーへ戻す
git ls-tree -r --name-only 69c2a229ac10f410d3101de468e198ad2fa60944 -- docs/   # 当時の一覧
```

外したファイルの一覧・サイズは[削除記録](maintenance/2026-10-28-removed-files.json)にあります。残した文書から外した資料への Markdown リンクは、基準コミットの GitHub URL に書き換えました。本文中のパス表記（`renders/round-N/` や計画のパスなど）は、上の基準コミットで開いてください。
