# CaRot

CaRot（キャロット）は、利用者の Hermes（Windows の Hermes API server）で返事をつくり、日本語で会話する iPhone 向け SwiftUI アプリです。返事・会話の続き・履歴の正本は Hermes にあり、聞き取りと読み上げ、カメラ、顔追尾、BLE、すぐに止める安全の処理は端末で行います。声が猫に向けられたかは、呼びかけの言葉と顔の向きで端末の中だけで決め、そのための通信はしません。別のモデルへの切り替えはなく、つながらないときなどは短い定型文を声で案内してから失敗を表示します。

通常の返事には、利用する Hermes の HTTPS 接続先と API キーが必要です。初回は「…」→「設定」→「Hermes 接続」で[接続の設定](docs/guides/hermes.md#hermes-の接続)をしてください。利用料金は接続先の契約によって異なります。

[CaRot のソースコード（GitHub）](https://github.com/kam6y/Cat-robot)

## できること

- 顔を向けて話すか、「キャロット」と呼びかけると返事をします。返事のあと30秒間は、どちらもなしで続けて話せます。
- 返事を一文ずつ声で読み上げ、猫の表情と首を動かします。
- 頼むと、写真を1枚撮って答えたり、iPhone の音量を変えたりします。
- 充電、寝顔のウィジェット、アクションボタンで起こせます。
- 文字でも話しかけられます。会話の履歴は Hermes から読んで表示し、本文は端末に保存しません。

くわしい動作と制約は[使い方](docs/guides/using-carot.md)にあります。

## 使いはじめる

1. [Hermes の接続先と API キーを保存する](docs/guides/hermes.md)
2. 「会話を始める」を押し、マイクとカメラを許可する
3. ロボットを使うなら、[接続して中立と回転方向を調整する](docs/guides/robot.md)
4. 充電で起こすなら、[ドックの設定をする](docs/guides/dock-wake.md)

ロボットがなくても会話できます。

## 開発をはじめる

iOS 27.0 以上の iPhone 専用で、Swift 6 の strict concurrency を使います。

リポジトリのルートで `make` を実行すると、コマンド一覧を表示します。

1. [Xcode・Ruby・Python などの開発環境をそろえる](docs/guides/development.md#動作要件)
2. [Rust を準備し、`make setup` で音声資産を用意する](docs/guides/voice-assets.md#一括で準備する)
3. [Simulator で `make build` と `make test` を実行する](docs/guides/development.md#simulatorでビルドテスト)
4. [iPhone に入れて確かめる](docs/guides/device-testing.md)

`CatRobot.xcodeproj` は `scripts/generate_project.rb` から生成します。直接編集しません。

## ロボット側ファームウェア（`firmware/`）

ハード（XIAO ESP32C3 + 2 軸サーボ）のファームウェアは `firmware/` にあり、iPhone アプリとは別に PlatformIO でビルドして書き込みます。手順は [firmware/README.md](firmware/README.md)、設計は[設計書](docs/specs/2026-10-23-xiao-firmware-ble-design.md)、実測は[検証記録](docs/validation/2026-10-23-xiao-firmware.md)にあります。

**ロボットは2台あり、サーボの仕様が違います。書き込みや保存値の消去の前に、必ず[個体ごとのサーボ設定](docs/hardware/robot-units.md)を確かめてください。** 取り違えると、同じ指令で首が約1.5倍動くことがあります。

## 文書

| 知りたいこと | 文書 |
|---|---|
| 使い方、接続、ロボット、ビルド | [ガイド](docs/README.md#ガイドguides) |
| アプリの構成と約束事 | [アーキテクチャ](docs/architecture.md)、[アプリ全体の分岐図](docs/application-flow.html) |
| ロボットの個体とサーボ | [個体ごとのサーボ設定](docs/hardware/robot-units.md) |
| 仕様、検証記録、過去の資料 | [文書の索引](docs/README.md) |
