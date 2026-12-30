# DEBUG normal conversation acceptance

`run_hermes_conversation_live_test.py` runs one opted-in XCTest against the existing,
isolated validation API through an already running conversation relay. It never
starts a relay/gateway, creates a certificate, changes OS trust/network settings,
or uses a robot tool bridge. Release keeps its normal OS trust transport.

Preparation is separate from execution. Complete UI/history/recovery first, freeze
all tracked and new inputs including generated project, then write a final manifest
with `input_digest`, `file_count`, and `live_acceptance_ready: true`. The digest is
SHA-256 of compact, sorted JSON `{path: sha256}` over the same git-listed inputs.
The readiness field is the current Driver's declaration that the UI-complete
candidate is frozen; it does not request another parent approval.

The runner checks that manifest, builds Debug for testing in a **new, empty task
DerivedData path**, verifies app and test signatures, records executable hashes,
and checks input identity afterwards. Do not clone XCBuildData: it can retain old
absolute cleanup paths. A task-owned package cache can be reused.

Before a physical run it freshly checks device connection/pairing/DDI/developer
mode, unlocked state, LAN address, and the existing public certificate's pin,
validity and hostname. The DEBUG transport still performs dedicated-anchor,
pin, hostname and date validation. A failure leaves acceptance incomplete.

Example (paths contain no credential values):

```sh
python3 scripts/run_hermes_conversation_live_test.py \
  --target device --udid DEVICE_ID --out /task/evidence/live-device \
  --credentials /task/runtime/validation-credentials.json \
  --tls-metadata /task/existing-tls/public-metadata.json \
  --endpoint https://CURRENT_APPROVED_LAN_IP:18644 \
  --candidate-manifest /task/final-manifest.json \
  --backend-ready /task/backend-runtime-ready.json \
  --derived-data /task/new-live-derived-data --package-cache /task/packages
```

The credentials file must be 0600, with distinct `client_key` and `upstream_key`.
Only `client_key` is copied into an exclusive 0600 bootstrap inside a 0700 temporary
directory beside the runtime credentials file, outside the evidence directory.
No credential enters
arguments, xctestrun, reports, or the app bundle. The fixture imports then removes
that bootstrap, uses a unique task Keychain service and defaults suite, and cleans
those task settings afterwards. Failed copies/imports can leave a device bootstrap;
the receipt explicitly records that possibility. Ordinary app settings are not used.

The fixture manually creates the **normal production Composition** with fake radio
and camera sources, calls no speech/recognition APIs, and uses its normal reply,
service, history, settings and persisted session identifiers. Its own DEBUG launch
flag suppresses the automatic app scene; the diagnostic echo/bridge probe is not
selected. It checks:

1. Two text turns with a locally ignored utterance between them (no wake phrase, facing cue or active conversation; recorded as `ignoredWithoutWakePhrase`), recall without resending the nonce, and exactly two user and
   assistant rows from server history. This proves conversation context, not
   long-term memory or skills.
2. A newly constructed consumer and store instances restore that same session and
   remote history. This is **consumer reconstruction**, with `processRestart:false`
   in the result; it does not prove a disk flush or a new process launch.
3. A real completed HTTP poll is held locally, the stream is cancelled, then the
   late response is delivered. No late output is adopted; the real stop request and
   a separately polled actual terminal state are recorded. Completed may win; stop
   ACK does not imply cancelled or erase server history.
4. One accepted POST response is deliberately lost at the DEBUG transport boundary.
   Normal retry uses identical key/body, Hermes reports replay of one run, and remote
   history contains exactly four user/assistant rows including the cancelled remote
   turn. This is **injected response loss/reconnect**, not a physical Wi-Fi outage.
   Hermes deduplication is scoped to the relay's upstream credential. The installed
   API returns `replayed` in its 202 body as well as `Idempotency-Replayed` in headers.

Every scenario must pass in the same result. A success label alone is insufficient;
partial component successes are not whole-app acceptance. Nonzero XCTest, source
change, missing/invalid evidence, or failed cleanup returns failure (66 for invalid
evidence). Partial sanitized results and command logs remain for diagnosis. Run live
once on the final candidate; repeat only a diagnosed failure after a relevant fix.

Offline preparation checks (no opt-in environment flag, backend or device):

```sh
python3 -m unittest discover -s scripts -p test_run_hermes_conversation_live_test.py -v
# After normal project generation, select HermesConversationLiveSupportTests in Xcode.
# HermesConversationLiveTests skips unless the dedicated runner explicitly opts in.
```

## 返事の音声開始を測る

実機のテストターゲットで `HERMES_CONVERSATION_LIVE=1` と `HERMES_LATENCY_LIVE=1` を設定し、`HermesConversationLiveTests/testSavedConnectionReplyLatency` を実行します。iPhone に保存した接続先、モデル、推論強度、声を使います。音声合成を一度準備した後、短い挨拶と合成画像の色を尋ねる発話を各 3 回送ります。サーバーには試行ごとに独立したテスト会話ができます。アプリで利用中の会話は引き継ぎません。

複数文の応答を比較するときは `HERMES_LATENCY_MULTISENTENCE=1` を加えます。テスト出力の `HERMES_REPLY_LATENCY` は、文字入力の確定を起点にした最初の本文（`replyMS`）、音声の再生開始（`voiceMS`）、最終回答の受信（`finalMS`）までのミリ秒です。`photos=1` は合成した青い JPEG を使った試行です。マイクと実際の撮影にかかる時間は含みません。

`HERMES_FIRST_TEXT` は、同じ起点から送信開始までの `postAtMS`、送信から Hermes の受付応答までの `acceptedAfterPostMS`、受付から最初の空でないテキスト差分を端末が受け取るまでの `deltaAfterAcceptMS` を記録します。差分には端末への動作指示も含みます。ストリームで差分が届かず最終回答で表示した場合は `missing` です。`leg=initial` が発話、`leg=photo` が撮影結果を送った要求です。

`firstLineAfterAcceptMS` は受付からイベントストリームの最初の1行までです。Hermes が最初に送る接続開始コメントも数えるため、ストリームが読み始められた時点と本文の到着を区別できます。

同じ環境の `testSavedConnectionGestureInstructions` では、「小さく一度うなずいて、嬉しい顔で返事して」と依頼して、Hermes が選んだ首と表情の指示を検証します。動作はテスト内で記録します。
