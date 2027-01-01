# 音声資産の準備

読み変換、読み上げ、発話終了判定に使う資産を用意します。どれも Git には入っていません。コマンドはどれもリポジトリの一番上のフォルダで実行します。

## 一括で準備する

Xcode と rustup を用意し、リポジトリのルートで次を実行します。2 回目以降は `make setup` だけで確認できます。

```bash
rustup toolchain install 1.90.0 --profile minimal
rustup target add --toolchain 1.90.0 aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
make setup
```

- 新しい worktree では、元の作業フォルダの `CaRot/LocalAssets`（旧 `CatRobot/LocalAssets` も対象）から、固定した一覧にあるモデルと辞書だけを検証してコピーします。使えるものがなければ配布元から取得します。元のファイルは残ります。旧配置を片付けるときは、古いブランチからの利用や個人設定が残っていないか確認してください。
- 読み変換のライブラリはこの作業フォルダでビルドします。すでにビルド済みでソースと成果物のハッシュが一致していれば再ビルドを省きます。
- コピー先のモデルや辞書に欠損や不一致があれば停止します。該当フォルダだけを別の場所に退避してから再実行してください。通常のビルド中にダウンロードは行いません。

## 日本語の読み変換の準備

jpreprocess 0.15.0と固定した日本語辞書で、既知のLatin語・`+`・数値表記を音声向けに補正します。`1,500,000円`は`百五十万円`、`３億５０００万`は`三億五千万`へ変換します。IDは各桁を別区間で合成し、聞き取りやすさを優先するため待ち時間と再生時間が長くなります。数詞の分解や読み表は自前で持たず、日本語の全文カナ化も行いません。表示・記憶用の原文は保持します。対象となる表記・保護範囲・制限は[native frontendの仕様](../../native/japanese-pronunciation/README.md)、実機での確認と選択は[issue #24の検証記録](../validation/2026-11-06-number-speech.md)を参照してください。

辞書の準備とネイティブライブラリのビルドだけを個別に実行する場合は、次を使います。

```bash
python3 scripts/prepare_jpreprocess_assets.py --root CaRot/LocalAssets/JPreprocess --manifest CaRot/Resources/jpreprocess-manifest.json
scripts/build_jpreprocess.sh
```

ネイティブソースを変更したら`build_jpreprocess.sh`を再実行します。辞書は`LocalAssets/JPreprocess/dictionary`、静的ライブラリは同じ親フォルダのXCFrameworkに置き、Gitには追加しません。欠損・改変・ソースとライブラリの不一致はビルド時に検出します。[出典とライセンス](../../CaRot/Vendor/JPreprocess/PROVENANCE.md)も参照してください。

実機で新旧の入力から音声サンプルを生成するには、専用の試験コマンドを使います。実行すると短い確認音声が流れます。結果と未確認事項は [検証記録](../validation/2026-10-28-jpreprocess-pronunciation.md) を参照してください。

```bash
scripts/run_supertonic_integration_device_test.sh '<iPhone UDID>' pronunciation
```

実機試験はアプリが前面にある状態で実行します。`test.log`に専用テストの開始が出た後、前面へ出す操作が必要な場合は別ターミナルで次を実行します。

```bash
xcrun devicectl device process launch --device '<iPhone UDID>' --activate com.kamby.CatRobot
```

## Supertonic音声の準備と設定

通常アプリは Supertonic 3 を使用します。「…」→「設定」→「声と待機時間」の「声」で F1〜F5・M1〜M5 を選び、初期値は F1 です。選択は再起動後も保持します。設定を開くと会話を一時停止し、閉じると自動で再開します（自動待機で寝ている場合は猫のタップが必要です）。再開後は選んだ声を使い、会話の記憶は変更しません。

再生音量が0のときは、左上に「音量が0です」と表示します。音量を上げると消え、警告だけで会話を停止することはありません。iPhoneの消音モードでも声を再生する設定なので、消音モード自体では警告しません。

開発時に以下を実行して、固定 revision の資産約 401 MB を取得します。資産は Git へ追加しません。ビルド前にサイズと SHA-256 を照合し、欠損や破損があればビルドを失敗させます。実行時のモデルダウンロードはありません。

```bash
python3 scripts/prepare_supertonic_assets.py \
  --output CaRot/LocalAssets/Supertonic \
  --manifest CaRot/Resources/supertonic-manifest.json
```

合成条件は日本語、8 steps、CPU 2 threads、speed 1.05。モデルと MIT / OpenRAIL-M のライセンスを同梱します。固定版と移植元は[出典](../../CaRot/Vendor/Supertonic/PROVENANCE.md)に記録しています。読み上げは Supertonic に統一し、エンジン選択や読み上げ失敗時の自動切り替えはありません。

音声へ渡す直前だけ、`iPhone` を「アイフォーン」、`Bluetooth` を「ブルートゥース」に補正します。VoiceOverへ渡す返答と保存する会話は原文のままです。URL・メール・バッククォート内のコード・`iPhone16` など識別子の一部は置換しません。

実機の音声確認は `SupertonicIntegrationDeviceTests` scheme を使います。通常テストでは実行しません。利用者の記憶とは独立した試験文章を使い、結果にはその試験文章が含まれます。

```bash
scripts/run_supertonic_integration_device_test.sh '<iPhone UDID>' voices
# fixed / lifecycle も個別に実行可能
```

## Smart Turnによる発話終了判定

通常起動では Smart Turn v3.2 と Silero VAD を使用します。音声だけで終了確率が 0.5 を超えたときに認識を閉じ、確定した末尾を取り込んで返答します。返答中は録音しません。

会話と呼びかけフレーズの入力で同じ終了判定を使います。無音が続いたときの再判定と、話し始めたときに判定を取り消す条件は [Smart Turn の仕様](../specs/2026-11-05-smart-turn-clean-design.md) にあります。

端数の音声はVADの継続状態を変えずに評価し、発話再開を示す場合や判定から300 msを過ぎた場合は早期終了しません。モデル準備が成功してから録音を始め、初期化・音声変換・VAD・推論・queue の失敗は「発話の終了判定に失敗しました」と表示して停止します。準備中でもユーザーの停止操作はモデル処理の完了を待ちません。

資産は `python3 scripts/prepare_smart_turn_assets.py --download` で取得します。固定版・SHA-256・ライセンスは [manifest](../../CaRot/Resources/smart-turn-manifest.json) に記録し、8 ファイルをビルド時に検証します。資産本体は `CaRot/LocalAssets/SmartTurn` に置き、Git には追加しません。

実装履歴は[初回検証記録](../validation/2026-11-05-smart-turn-clean.md)、相互レビューと修正は[レビュー記録](../validation/2026-11-06-smart-turn-cross-review.md)を参照してください。合成音声のテストや旧構成の測定値から、人の発話精度・雑音耐性・実音響遅延は保証しません。
