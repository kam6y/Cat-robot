# 開発環境とビルド

コマンドはどれもリポジトリの一番上のフォルダで実行します。音声の資産は[音声資産の準備](voice-assets.md)、実機の手順は[実機でのビルドと確認](device-testing.md)にあります。

## 動作要件

実機:

- iOS 27.0 以上の iPhone。受入確認の基準端末は iPhone 16 Pro で、Claude 構成の実機確認は 2026-10-11 に Debug ビルドで実施しました（[検証記録](../validation/2026-10-11-claude-conversation-engine.md)）。
- 返事に使う Hermes の HTTPS 接続先（HTTPS のルートまたは `/p/<profile>` 付き）と API キー。iPhone から到達でき、OS 標準の証明書の確認を通る接続先を使ってください。
- 日本語の音声認識アセットと、同梱する Supertonic 音声資産。
- 音声入力にはマイク使用の許可。

Hermes で返事をつくる構成の確認は[検証記録](../validation/2026-11-10-hermes-conversation.md)に記録します。以前の Claude 会話と宛先判定の実機確認は iPhone 16 Pro で行っています（2026-10-11 の Debug ビルドでの会話、2026-11-09 の文脈つき宛先判定の受入試験 69 回は専用の XCTest host）。端末内モデルは 2026-11-09 に外したので、Apple Intelligence の対応・非対応で振る舞いは変わらず、非対応機の確認（T-DEV-1 / T-DEV-2）は対象外になりました。通信断のときは定型文を声で案内してから失敗を表示します。通常署名版での人による確認（オンラインの会話、機内モードの案内）は未実施です（[検証記録](../validation/2026-11-09-haiku-only.md)）。

開発環境:

- Xcode 27.1（build 27A9275、2026-10-23のハード接続ホスト検証環境）と同梱 iOS SDK。
- Ruby と `xcodeproj` 1.27.0（プロジェクト生成用）。
- ONNX Runtime 1.24.2。版数と revision は `Package.resolved` で固定します。
- Python 3.9 以上。初回の音声資産の準備には [Rust 1.90.0 と iOS 用ターゲット](voice-assets.md#一括で準備する) も必要です。
- ファームウェアには [PlatformIO と uv](../../firmware/README.md#導入mac) を使います。

## 開発コマンド

リポジトリのルートで実行します。`make` だけなら一覧を表示します。

| コマンド | 内容 |
|---|---|
| `make setup` | 音声モデルと辞書を用意して検証。必要なときに日本語の読み変換ライブラリをビルド |
| `make generate` | アプリと顔サイズ調整ツールの Xcode プロジェクトを再生成 |
| `make check` | Markdown と HTML のローカルリンクと見出し、開発用 Python スクリプトのテスト |
| `make project-check` | 一時コピーで生成と検証を行い、手元の Xcode プロジェクトと比較 |
| `make build` / `make test` | iPhone Simulator でアプリをビルド / テスト |
| `make install` | [指定した実機に署名した Debug 版を入れて起動](device-testing.md#iphoneでビルド実行) |
| `make firmware-test` / `make firmware` | ホストでのテスト / XIAO ESP32C3 用ビルド。どちらも実機への書き込みなし |
| `make clean` | `.build/carot/` の `simulator` と `device` を削除。音声資産や他の作業フォルダは保持 |

[GitHub Actions](../../.github/workflows/checks.yml) は PR、main への push、手動実行で `make check`、`make firmware-test` と `make firmware`、`make project-check` を3つのジョブに分けて実行します。約600 MB の音声資産を使うアプリのテストは変更した Mac で `make test` を実行し、結果を PR に記載します。実機での確認が必要な場合は、試した内容と未確認の範囲を分けてください。

## プロジェクト生成

`CatRobot.xcodeproj/project.pbxproj`と共有schemeは直接編集しません。アプリ、ウィジェット、顔サイズ調整ツール、テストで Swift ファイルを追加・移動・削除したら、次を実行します。生成時はプロジェクト内の個人設定も置き換わるため、確認だけなら `make project-check` を使います。

```bash
make generate
make project-check
```

ソース変更と再生成した`CatRobot.xcodeproj`は一緒に管理します。生成をもう一度実行してもプロジェクト差分が増えないことが決定性の基準です。

生成するアプリターゲットには 4 つのスクリプト段階があります。「Validate jpreprocess assets」は辞書とネイティブライブラリを、「Validate Supertonic assets」は同梱する音声資産をコンパイル前に検証します。「Validate Smart Turn assets」は発話終了判定モデルを検証します。最後の「Remove codeless onnxruntime framework」は、静的リンク済みの `onnxruntime.framework` に Xcode が埋め込む中身のないスタブを取り除きます。スタブは App Store Connect の検証で ITMS-90208（Info.plist の最小 OS と不一致）になるためです。取り除くのは記号を公開しないスタブだけで、本物の dylib なら残します。検査や削除に失敗したらビルドを止めます。スクリプトの sandbox（`ENABLE_USER_SCRIPT_SANDBOXING`）は成果物の削除を許さず、削除対象を出力に宣言すると埋め込み段階と衝突するため、アプリターゲットだけ sandbox を切っています（プロジェクト既定とテストターゲットは有効のまま）。

## Simulatorでビルド・テスト

以前の Claude SDK を含む版をビルドした環境では、更新後に一度 Xcode の「Product → Clean Build Folder」を実行してからビルドしてください。以前のビルド先を再利用すると、古いフレームワークや Debug 用キーのコピーがアプリ内に残ることがあります。クリーンビルドしたアプリを実機への導入に使います。

最初に `make setup` を実行します。通常は起動中の iPhone Simulator を優先し、起動中の候補がなければ利用可能な iOS 27 以上のうち新しいバージョンを選びます。

```bash
make build
make test

# 特定の端末を選ぶとき
xcrun simctl list devices available
make test SIMULATOR_UDID='<利用するSimulatorのUDID>'
```

Keychainの試験にはシミュレータでも署名が必要です。単体テストは実際の Hermes に接続せず、偽の HTTP（`FakeHermesServer`）と、必要な Apple サービスのテスト用実装を使います。実際の Hermes との往復は Debug 専用の受入試験（`scripts/run_hermes_conversation_live_test.py`）で別に行います。結果は[検証記録](../validation/2026-11-10-hermes-conversation.md)を参照してください。

## 構成

- `CaRot/App/`: アプリ全体の依存関係を組み立てる `ConversationComposition`、SwiftUI エントリポイント、画面遷移、起動要求。
- `CaRot/Features/Conversation/Domain/`: 発話区切り、宛先、会話継続のロジック。
- `CaRot/Services/Hermes/Conversation/`: 返事・会話の続き・履歴の adapter（`HermesConversationService`）、接続設定（`HermesConnectionSettings`）、session の記録。
- `CaRot/Services/Hermes/Client/`: Hermes の Runs API client、OS trust の HTTPS transport、Keychain。
- `CaRot/Services/Hermes/Probe/` に Debug 専用の接続診断と試験用 transport を置きます。
- `CaRot/Services/Vision/` に会話、撮影、顔追尾が共用するカメラ処理を置きます。
- `CaRot/Features/Conversation/Tools/`: Hermes が指示した首振り、表情、写真撮影、音量調整を、その返事の中で実行する処理。
- `CaRot/Services/`: Speech、AVFAudio、Supertonic の実装（Apple Foundation Models による端末内推論は 2026-11-09 に撤去）。
- `CaRot/Features/Conversation/Integration/`: 会話の進行、依存関係、エラー、レイテンシ計測。
- `CaRot/Features/Conversation/UI/`: 横向き会話画面、文字入力、アクセシビリティ。
- `CaRot/Features/Face/`、`Settings/`、`Onboarding/` には猫の描画と表情、設定画面、初回案内を分けて置きます。
- `CaRot/Robot/` には Bluetooth 接続、首の動作、顔追尾、設定と校正（`Settings/`）をまとめます。
- `CatRobotTests/`: 各機能の単体・統合テスト。
- `scripts/`: Xcode プロジェクト生成、契約テスト、音声資産の準備と検証。
- `docs/`: [文書の入口](../README.md)、[現行アーキテクチャ](../architecture.md)、仕様と検証記録。

deployment target は iOS 27.0、iPhone 専用、Swift 6 strict concurrency（complete）、前面カメラが画面の左・充電端子が右の横向き固定です。

## アプリアイコンとコントロールの絵

アプリアイコン（`Assets.xcassets/AppIcon.appiconset`）は白背景に黒猫の横顔シルエットの 1 枚絵で、2026-10-12 に画像生成で作って採用したものです。横顔を変更するときは、同じ輪郭を手作業で写した[コントロール用シンボル](../../CaRotWidgets/ControlSymbols.xcassets/CaRotProfile.symbolset/CaRotProfile.svg)も更新してください。コントロールの絵を更新するときは、[プロジェクト生成スクリプト](../../scripts/generate_project.rb)の `BUILD_NUMBER` を上げ、本体と拡張を同じビルド番号で再生成します。

## 顔サイズの調整

iPhone用の別アプリ「顔サイズ調整」で、通常会話画面の顔の大きさを見ながら選べます。[使い方とビルド手順](../../tools/face-size-tuner/README.md)。選んだ値をコピーしてCodexへ伝え、本体への反映を依頼してください。

## ブランチとworktreeの運用

開発作業は、1つの機能または境界の明確な修正ごとに`feature/<scope>`ブランチを作り、専用worktreeで行います。

```bash
git fetch origin
git worktree add --no-track -b feature/example .worktrees/feature-example origin/main
cd .worktrees/feature-example
make setup
```

実装とテストを終えたら作業ブランチから `git push -u origin HEAD` で同名のリモートブランチを作り、`main` 宛ての PR を作成します。レビューと CI の結果を確認し、GitHub の「Squash and merge」でまとめます。

統合と検証が済んだブランチは整理します。squashで本流から到達できない履歴を残す場合は、削除前に参照一覧と検証済みGit bundleを保存します。未コミット変更やローカル専用の音声資産・認証設定を含むworktreeは残し、強制削除しません。関係のない変更を同じbranchへ混ぜず、source、test、再生成したprojectを同じ粒度でまとめます。
