# Stripe テストモード QA（12/16〜22）の手順書

一行要約: **本番から切り離した専用環境で、まず「申し込み成功」を1回だけ確かめる。ほかの確認は、別の QA として1つずつ承認してから行う。本番の決済は一切しない。**

状態: 準備のみ。実施は本人。最終更新 2026-12-12（main 457ef1a。#641 音声枠・#644 subscription.updated 同期はマージ済み。#654・#658・#661 は未マージで、QA の前に #654 → #658 → #661 の順で入れる前提。3本を重ねた自動テストは 2026-12-12 に全件成功）。決済の操作、Stripe ダッシュボードの設定変更、環境変数の変更は、どれも本人が行う。
安全の決まり（事前確認・新しい Checkout は1回だけ・止める条件）は [runbook-payments.md の「Stripe test-mode 通しQA」](runbook-payments.md) に従う。この手順書は、その決まりを守ったまま「何を、どの順で確かめるか」を足したもの。

## たとえ話
本番の前の「通し稽古」。ただし、稽古は**本番の舞台とは別の稽古場**で行う。客席（本番の利用者と本番 DB）にはだれも入れない。最初の稽古は「登場して1曲歌う」だけ。退場や転ぶ場面は、別の日に1つずつ稽古する。

## 0. 必須条件: 本番から切り離した専用環境

Stripe をテストモードにすれば、本物のカード決済は起きない。けれども、**アプリの DB は守られない**。このアプリは次のように DB を書きかえるから。

- Checkout のとき、ユーザーの `stripe_customer_id` を書きかえる
- Webhook で、`premium` と購読（Subscription）の行を書きかえる
- 退会では、ユーザーそのものを削除する

そのため、QA は次の5つがすべてそろった環境でだけ行う。

| # | 必須 | 守ること |
|---|---|---|
| E1 | テスト専用のフロントエンド | 本番の Vercel ドメインを使わない |
| E2 | テスト専用のバックエンド | 本番の Render サービスを使わない |
| E3 | テスト専用の DB | 本番 DB とつながらない（接続先のホスト名だけ確かめ、値は記録しない） |
| E4 | テスト専用の Stripe 環境と Webhook 送り先 | テスト用のキー・Price・Webhook 秘密（下の「Sandbox と旧テストモード」を参照） |
| E5 | 本番の利用者と関係のない QA アカウント | QA のために作ったメールアドレスだけを使う |

**やらないこと**: 本番の Render の Stripe キーだけをテスト用に差し替えて QA すること。E2・E3 を満たさないため。

### Sandbox と旧テストモードのちがい（E4）
Stripe のテスト環境は2種類ある（公式: [Sandboxes](https://docs.stripe.com/sandboxes)）。
- **旧テストモード**（どのアカウントにも1つある「test mode sandbox」）: 一部の設定を live と共有していて、設定の変更が live に影響することがある。
- **Sandbox**（一般の Sandbox）: 設定・データ・API キーがほかと完全に切り離された環境。Sandbox ごとに既定の API の版を選べ、選んでも live の既定は変わらない。Stripe は新しい連携には Sandbox を勧めている。
- どちらを使うかは本人が決める。どちらでも、QA で使う Stripe 環境の名前（ダッシュボード左上の表示）を記録し、キー・Price・Webhook 秘密がすべて同じ環境のものかを確かめる。**キーの先頭（`sk_test_` など）だけでは、どちらの環境か見分けられない**（公式に見分け方の記載が無いため）。
- 旧テストモードを使う場合、Stripe の設定変更（Webhook の追加など）は live に影響しないかを確かめてから、本人が行う。

専用環境の作り方は本人が決める（下の「本人に決めてほしいこと」1）。費用のかからない候補は、手元の `docker compose`（フロント・Rails・PostgreSQL を手元で起動）。この場合、Stripe からの Webhook を手元に届ける手段（Stripe CLI の `stripe listen` など）が要る。ツールの導入は本人の承認事項。

専用環境の候補の比べ方（どれも本人が選ぶ。推奨は A）:

| 案 | 中身 | 費用 | 本番からの切り離し | 手間 |
|---|---|---|---|---|
| A | 手元の `docker compose`（フロント・Rails・PostgreSQL）＋ `stripe listen` | 0 円 | DB も URL も手元だけなので最も確実 | Stripe CLI の導入（承認事項）。Mac の空き容量を使う |
| B | Render Free の別サービス＋Supabase の別プロジェクト＋Vercel Preview | 0 円の見込み | 環境変数の取り違えに注意（Preview が本番 API を向いていないかの確認が要る） | 新しいサービスと環境変数の作成（どれも設定変更＝承認事項） |
| C | 本番の Render で Stripe キーだけテスト用にする | — | **本番 DB を書きかえるので不可** | — |

## 1. 事前確認（読み取りだけ）

すべて満たすまで Checkout を作らない。

1. 専用環境のバックエンドで動いているコードが、#654 を含む SHA であること。
   - #654 は**送り先の API の版に関係なく QA の前提**にする。新しい版（`2025-03-31.basil` 以降。`basil` / `clover` / `dahlia` など）では、#654 が無いと `invoice.payment_succeeded` が毎回 500 になる（Invoice の `subscription` が `parent.subscription_details.subscription` に移ったため）。古い版でも、#654 の上で保存値を確かめるほうが結果をはっきり判定できる。
2. Rails の Stripe モードが `test`、キーもテスト用であること（値は表示しない）。
3. プレミアムの Price がテストモード（`livemode=false`）であること。
4. Webhook の受け方を1つ選び、必要なイベントが届くようにする。どちらも始める前に本人が承認する。
   必要なイベント: `checkout.session.completed` / `invoice.payment_succeeded` / `customer.subscription.deleted` / `customer.subscription.updated`（QA-2b に必要）
   - **A. ダッシュボードに送り先を登録する場合**（Stripe 設定の変更）: 送り先に上の4つを登録する。署名用の秘密は、その送り先の詳細画面に出る値。
   - **B. Stripe CLI の `stripe listen` で手元に転送する場合**（ツールの導入）: 送り先の登録は要らない。ただし `--forward-to` を使うときは、転送するイベントを `--events`・`--all-snapshot`・`--all-thin` のどれかで指定しないとエラーで止まる。ここでは `--events` に上の4つをカンマ区切りで渡す（`*` は使えない）。古い GitHub の wiki（2019年）には `--events` なしの例があるが、いまの公式リファレンスに従う（CLI は実行して確かめていない。公式の記述に基づく）。`--live` は付けない（付けると本番に向く。付けなければ Sandbox に向く）。公式: [stripe listen](https://docs.stripe.com/cli/listen)。
   - 例（値は自分の環境に合わせる）: `stripe listen --forward-to localhost:3001/webhooks/stripe --events checkout.session.completed,invoice.payment_succeeded,customer.subscription.deleted,customer.subscription.updated`
5. Webhook の本文が届く **API の版**を見て記録する（見るだけ。版の文字列は秘密ではない）。どこを見るかは、Webhook の受け方で変わる。
   - ダッシュボードに登録した送り先で受ける場合: その送り先の API の版（ダッシュボード › 開発者 › Webhook › 送り先の詳細）。
   - Stripe CLI の `stripe listen --forward-to` で手元に転送する場合: 送り先を使わないので、**その Stripe 環境（アカウントまたは Sandbox）の既定の API の版**で届く。こちらを見て記録する。`--latest` は付けない（付けると既定ではなく最新の版で届き、記録した版と合わなくなる）。公式: [stripe listen](https://docs.stripe.com/cli/listen)。
6. QA アカウントに `pending` / `open` / `uncertain` の CheckoutAttempt がないこと。
7. Webhook 署名用の秘密（`whsec_…`）を、専用環境のバックエンドの `STRIPE_WEBHOOK_SECRET` にだけ設定する。
   - B の場合は `stripe listen` が起動時に表示する値（`--print-secret` で値だけ出せる）。A の送り先の値とは別物として扱い、取り違えない。公式によると、`listen` を再起動しても値は変わらない。
   - 秘密は画面に出したまま共有しない。手順書・ログ・チャット・スクリーンショット・Git に残さない。手元の `.env`（Git の対象外）にだけ書く。
   - 本番（Render）の `STRIPE_WEBHOOK_SECRET` には絶対に入れない。本番の値も QA 環境に持ち込まない。
   - 値が合わないと Webhook は 400（署名エラー）になる。そのときは値を見直す。新しい Checkout は作らない。
   - QA が終わったら `stripe listen` を止める。

### 期間の終わり（`current_period_end`）について
stripe-ruby 19.3.1 は API の版を `2026-06-24.dahlia` に固定している。この版の Subscription には `current_period_end` が無い（各 item にある）。#654 より前のコードでは、`checkout.session.completed` の時点では空で保存され、そのあとの `invoice.payment_succeeded` が請求書の明細から埋めることがある。つまり「必ず空」とも「必ず入る」とも言えない。**#654 の上で QA を行い、保存された値を実際に見て判定する。**`premium` の判定には使っていない。

## 2. QA の順番

最初の QA は QA-1 だけ。QA-2 以降は、それぞれ**始める前に本人が承認**する。1つの QA で作る新しい Checkout は最大1回。

| 順 | QA | 新しい Checkout | 承認 |
|---|---|---|---|
| 最優先 | 0・1 章（環境分離・SHA・API の版） | なし | 読み取りだけ |
| 1 | QA-1 申し込み成功（重複防止・Webhook・DB・ポータル） | 1回 | 本人承認後 |
| 2 | QA-2 再送・解約予約・今すぐ解約 | なし | 操作ごとに本人承認 |
| 3 | QA-3a カード失敗 / QA-3b 本人認証（3D セキュア） | それぞれ1回（別の QA アカウント） | それぞれ本人承認 |
| 4 | QA-4 トライアルから本登録 | 1回 | 本人承認・専用 QA アカウント |
| 保留 | QA-5 課金中の退会 | 1回 | #658 が専用環境のバックエンドに入ってから |
| 別枠 | QA-6 プレミアムの音声記録6回 | なし | 実 AI API の費用として別に承認 |

### QA-1 申し込み成功（1回だけ）
- 始める条件: 0・1 章をすべて満たす。QA アカウント A は本登録済み（メール確認済み）で `premium=false`。
- 手順:
  1. A でプレミアムの申し込みボタンを押し、Stripe の Checkout 画面が開くのを確かめる。**まだ支払わない。**
  2. ブラウザで戻り、もう一度申し込みボタンを押す（または2回続けて押す）。**同じ Checkout Session に戻り、CheckoutAttempt が1件のまま**であることを確かめる（重複防止。自動テスト: checkout_spec / checkout_attempt_spec）。
  3. 4242 4242 4242 4242 で支払う（有効期限は未来の日付、CVC は任意の3桁）。
  4. 顧客ポータルを開いて、購読が表示されることだけを見る（操作しない）。
- 期待する結果: `checkout.session.completed` と `invoice.payment_succeeded` がどちらも 200、Attempt が `completed`、`premium=true`、Subscription の `current_period_end` が空でない。
- 確かめる場所: バックエンドのログ（`webhook.subscription.started`・`webhook.subscription.invoice_paid`）、ダッシュボードの Webhook 配信履歴、画面のプラン表示。
- 終わる条件: 上の結果がそろった、または「止める条件」に当たった。**この QA ではここで止める。**`premium=true` の A は、このあと申し込み直そうとしても 422（すでにプレミアム会員）になるので、失敗系の確認には使えない。

### QA-2 再送・解約予約・今すぐ解約（新しい Checkout なし）
QA-1 の A をそのまま使う。この順で行い、1つずつ承認する。
- 2a: ダッシュボードから QA-1 の Webhook を「再送」する → 200、行は増えない、ログに `webhook.event.duplicate`（自動テスト: webhooks_spec「同じ event.id を2回」、webhooks_signed_payload_spec「再送」）。
- 2b: 顧客ポータルで「期間の終わりに解約」を選ぶ → 期間の終わりまで `premium=true` のまま、ログに `webhook.subscription.updated status=active`（`customer.subscription.updated` の登録が必要。自動テスト: webhooks_subscription_updated_spec「解約予約」）。
- 2c: ダッシュボードで購読を「今すぐ解約」する → `premium=false`、ログに `webhook.subscription.deleted`（自動テスト: webhooks_spec「customer.subscription.deleted」）。
- 終わる条件: 2c のあと A は無料会員に戻る。退会の確認（QA-5）や音声の確認（QA-6）には使わない。

### QA-3 失敗系（それぞれ別の承認・別の Checkout）
**3a と 3b は別々の QA アカウントで行う**（例: 3a は B、3b は C。どちらも本登録済みで `premium=false`、未完了の CheckoutAttempt が無いこと）。
理由: カードを断られても Checkout Session は開いたまま（Attempt は `open`）で、アプリには拒否で Attempt を終える処理が無い。同じアカウントで申し込みボタンを押し直すと、`CheckoutController#create` は保存済みの Session に戻すので「別の Checkout」にならず、1 章の事前確認（`open` が無いこと）も満たせない。Session は Stripe 側で期限切れになるまで残る。
- **実施の直前に、Stripe 公式の [テストカード一覧](https://docs.stripe.com/testing) と [Billing のテスト手順](https://docs.stripe.com/billing/testing) で番号をもう一度確かめる。**
- 3a カード失敗: 4000 0000 0000 0002（一般的な拒否）→ Stripe の画面でエラー、`premium=false` のまま、Attempt は completed にならない。
- 3b 本人認証: 4000 0027 6000 3184（Billing のテスト手順が購読向けに示している「常に認証」カード）→ 認証のあと完了し `premium=true`。2026-12-04 の確認では、Billing のテスト手順にあるのはこの番号だけ。以前の版の手順書にあった 4000 0025 0000 3155 は一般のテストカード一覧にだけ載っている（「設定済みでなければ認証」）。
- どちらも結果は手動でだけ確かめられる。

### QA-4 トライアルから本登録（専用 QA アカウント）
- トライアルの QA アカウント T でプレミアムを申し込み（4242…）、そのあと /register で本登録する。
- 期待する結果: 課金も夢もそのまま残る。トライアルのままでも `premium=true`。
- 注: トライアルのままでも決済はできる（`require_verified_email` はトライアルを通す）。本登録（convert_trial）は同じ User のまま行うので、購読も残る見込み。本登録のときにほかのセッションは失効するので、別の端末ではログインし直しになる。

### QA-5 課金中の退会（保留）
退会は「Stripe の購読を今すぐ解約 → User を削除（Subscription も一緒に消える）」の順に進む。Stripe はそのあとで `customer.subscription.deleted` を送ってくるので、届いたときには User も Subscription の行も無い。この通知の扱いは #658 の前後で変わる。
- **#658 より前（2026-12-04 時点の main e29346c）**: 購読の持ち主が見つからないと 500 を返す（`sync_subscription!` → `UnresolvedWebhookDataError`）。500 が続くと、Stripe は数日のあいだ再送を続ける。
- **#658 のあと**: 購読の行も、その Stripe 顧客を持つユーザーも無いときは、200 を返して処理済みにし、ログに `webhook.subscription.deleted_unknown` を残す（自動テスト: webhooks_spec「退会のあとで届いた場合」）。
- **保留の理由**: #658 はまだマージされていない。QA-5 は、#658 を含むバックエンドでだけ行う。
- 実施するときは、QA-1 と同じ手順で課金中にした別の QA アカウントを使う。期待する結果は、退会が完了し、そのあと届く `customer.subscription.deleted` が 200 で、ログに `webhook.subscription.deleted_unknown` が出ること。500 なら #658 が入っていないので止める。

### QA-6 プレミアムの音声記録6回（別枠）
実 AI API を呼ぶので費用がかかる。決済の QA とは分けて、回数と費用を承認してから行う（#641。自動テスト: audio_quota_reservation_spec）。

## 3. 自動テストで代わりに確かめるもの

### 署名と本文の形
`spec/requests/webhooks_signed_payload_spec.rb`（#654）は、`construct_event` をスタブせず、本物の署名検証を通す。正しい署名は 200。ちがう秘密・改ざん・300 秒より古い署名は 400。テスト設定に livemode=true のイベントは 500。同じイベントの再送は処理1回。本文は新しい API の版（dahlia）と古い版の両方。手動 QA ではこの部分を繰り返さない。

### 遅延 Webhook と退会（#661）
Webhook が遅れて Subscription の行がまだ無いうちに退会しても、退会処理が Stripe の顧客 ID から Checkout と購読を一覧して止める（#661）。手動では遅延を起こせないので、自動テスト（users_spec「Webhook が遅れて Subscription 行が無い」、subscription_canceler_spec）で確かめる。#661 が入っていないバックエンドでは QA-5 を行わない。

### 支払い失敗（更新時）
更新時の支払い失敗（past_due → unpaid）は、Stripe の「テストクロック」で時間を進めないと起こせない。テストクロックは顧客を作るときに付ける必要があり、アプリが作る顧客には付けられない。そのため手動 QA では行わず、自動テスト（webhooks_subscription_updated_spec の unpaid / paused / 回復）で確かめる。

## 4. 証拠の残し方
- 残すのは ID・種類・状態だけにする（バックエンドの SHA、Webhook 送り先の API の版、Attempt の ID と状態、Session ID、Webhook の種類と HTTP 状態、`premium` の値、`current_period_end` が空かどうか）。
- カード番号・トークン・署名・メールアドレス・DB の接続先は残さない。

## 5. 止める条件
[runbook-payments.md の STOP 条件](runbook-payments.md) のどれかに当たったら、その場で止め、新しい Checkout を作らない。とくに次の場合。
- live モードの可能性がある
- 0 章の E1〜E5 のどれかがはっきりしない（本番の DB や利用者に触れる可能性がある）
- Rails の結果が分からない（時間切れ・`uncertain`）
- Webhook が 200 以外（とくに `invoice.payment_succeeded` の 500 は、#654 が入っているかを疑う）

## 6. 本人に決めてほしいこと
1. 専用環境をどう用意するか（手元の docker compose＋Webhook の転送手段、など。ツールの導入は承認事項）
2. QA の日付（12/16〜22 のどこか）と QA アカウント（QA-1・2 用の A、QA-3a 用の B、QA-3b 用の C、トライアルの T。退会を確かめるならもう1人）
3. テスト用の Webhook 送り先に `customer.subscription.updated` を追加するか（Stripe 設定の変更）
4. 「更新時の支払い失敗」を手動でも確かめたいか（確かめるなら、テストクロックつきの顧客を作る別の手順が要る）

本番（live）の Webhook 送り先も同じ API の版の問題を持つ。live の送り先の API の版も、見るだけで確かめておくとよい。
