# Stripe テストモード QA（12/16〜22）の手順書

一行要約: **テストモードだけで、申し込み・失敗・解約・再送・退会・トライアルからの課金を1回ずつ確かめる。本番の決済は一切しない。**

状態: 準備のみ。実施は本人。最終更新 2026-12-03（main e29346c。#641 音声枠・#644 subscription.updated 同期はマージ済み。#654 は未マージ）。決済の操作、Stripe ダッシュボードの設定変更、Render の環境変数の変更は、どれも本人が行う。
安全の決まり（事前確認・実行は1回だけ・止める条件）は [runbook-payments.md の「Stripe test-mode 通しQA」](runbook-payments.md) に従う。この手順書は、その上で「何を確かめるか」を足したもの。

## たとえ話
本番の前の「通し稽古」。舞台（テストモード）の上で、セリフ（申し込み）、つまずき（カード失敗）、退場（解約）、アンコール（Webhook の再送）を1回ずつやってみる。客席（本番）にはだれも入れない。

## 0. 始める前に（本人）
1. Rails の Stripe モードが `test`、キーもテスト用であること（値は表示しない）。
2. プレミアムの Price がテストモード（`livemode=false`）であること。
3. Webhook の送り先（テストモード）に、次のイベントが登録されていること。
   - `checkout.session.completed`
   - `invoice.payment_succeeded`
   - `customer.subscription.deleted`
   - `customer.subscription.updated`（#644 はマージ済み。登録の追加は本人判断。追加しないと #5 の確認は `webhook.subscription.updated` が出ない）
4. **送り先の API の版**を見る（ダッシュボード › 開発者 › Webhook › 送り先の詳細。見るだけ、変えない）。
   - `2025-03-31.basil` 以降（`basil` / `clover` / `dahlia` など）なら、**#654 のマージが QA の前提**。#654 が無いと `invoice.payment_succeeded` が毎回 500 になる（Invoice の `subscription` が `parent.subscription_details.subscription` に移ったため）。
   - それより古い版なら、#654 が無くても #1〜#10 は通る見込み。ただし `current_period_end` は空のまま保存される（stripe-ruby 19.3.1 が `2026-06-24.dahlia` 固定のため。`premium` の判定には使っていない）。
   - 版の文字列は記録してよい（秘密ではない）。
5. QA に使うユーザーを2人決める。本登録済み（メール確認済み）の人と、トライアルの人。
6. 2人とも、`pending` / `open` / `uncertain` の CheckoutAttempt がないこと（read-only で確認）。

## 1. シナリオ

テストカードは Stripe 公式のテスト用番号を使う（有効期限は未来の日付、CVC は任意の3桁）。

| # | やること | 期待する結果 | 確かめる場所 | 自動テストの裏付け |
|---|---|---|---|---|
| 1 | 本登録ユーザーでプレミアムを申し込む（4242 4242 4242 4242） | `checkout.session.completed` と `invoice.payment_succeeded` がどちらも 200、Attempt が completed、`premium=true`、Subscription の `current_period_end` が空でない（#654 後） | Render ログ `webhook.subscription.started` と `webhook.subscription.invoice_paid`、ダッシュボードの Webhook 配信履歴、画面のプラン表示 | webhooks_spec「subscription checkout」、webhooks_signed_payload_spec |
| 2 | 申し込みボタンを2回押す、または完了前に戻ってもう一度押す | 新しい Checkout を作らず、同じセッションに戻る | CheckoutAttempt が1件のまま | checkout_spec / checkout_attempt_spec |
| 3 | 断られるカード（4000 0000 0000 0002）で申し込む | Stripe の画面でエラー。`premium` は false のまま | 画面、Attempt の状態 | （手動のみ） |
| 4 | 本人認証つきカード（4000 0025 0000 3155）で申し込む | 認証のあと完了し、`premium=true` | #1 と同じ | （手動のみ） |
| 5 | 顧客ポータルで「期間の終わりに解約」を選ぶ | 期間の終わりまで `premium=true` のまま | `webhook.subscription.updated status=active` | webhooks_subscription_updated_spec「解約予約」 |
| 6 | ダッシュボードで購読を「今すぐ解約」する | `premium=false` | `webhook.subscription.deleted` | webhooks_spec「customer.subscription.deleted」 |
| 7 | ダッシュボードから #1 の Webhook を「再送」する | 200 が返り、行は増えない | `webhook.event.duplicate` | webhooks_spec「同じ event.id を2回」、webhooks_signed_payload_spec「再送」 |
| 8 | 課金中のユーザーで退会する | Stripe の購読が解約され、そのあと退会が完了する | ダッシュボードの購読状態 | subscription_canceler_spec / users_spec |
| 9 | トライアルのユーザーでプレミアムを申し込み、そのあと /register で本登録する | 課金も夢もそのまま残る。トライアルのままでも `premium=true` | 画面、`premium` と夢の件数 | （手動。下の注を参照） |
| 10 | #1 のユーザーで音声記録を6回以上する（#641 はマージ済み。実 AI API を呼ぶので回数は最小に） | 月5回の上限にかからない | 画面 | audio_quota_reservation_spec |

注（#9）: トライアルのままでも決済はできる（`require_verified_email` はトライアルを通す）。本登録（convert_trial）は同じ User のまま行うので、購読も残る見込み。ただし、本登録のときにほかのセッションが失効するので、別の端末ではログインし直しになる。

### 署名と本文の形（自動テストで確認済み）
`spec/requests/webhooks_signed_payload_spec.rb`（#654）は、`construct_event` をスタブせず本物の署名検証を通す。正しい署名 200、ちがう秘密・改ざん・300 秒より古い署名は 400、テスト設定に livemode=true のイベントは 500、同じイベントの再送は処理1回。本文は新しい API の版（dahlia）と古い版の両方。手動 QA ではこの部分を繰り返さない。

### 支払い失敗（自動テストで代替）
更新時の支払い失敗（past_due → unpaid）は、Stripe の「テストクロック」で時間を進めないと起こせない。テストクロックは顧客を作るときに付ける必要があり、アプリが作る顧客には付けられない。そのため、手動 QA では行わず、自動テスト（webhooks_subscription_updated_spec の unpaid / paused / 回復）で確かめる。

## 2. 証拠の残し方
- 残すのは ID・種類・状態だけにする（main の SHA、Render のリリース、Attempt の ID と状態、Session ID、Webhook の種類と HTTP 状態、`premium` の値）。
- カード番号・トークン・署名・メールアドレスは残さない。

## 3. 止める条件
[runbook-payments.md の STOP 条件](runbook-payments.md) のどれかに当たったら、その場で止め、新しい Checkout を作らない。とくに次の場合。
- live モードの可能性がある
- Rails の結果が分からない（時間切れ・`uncertain`）
- Webhook が 200 以外（とくに `invoice.payment_succeeded` の 500 は、0-4 の API の版と #654 を疑う）

## 4. 本人に決めてほしいこと
1. QA の日付（12/16〜22 のどこか）と、使う2人のユーザー
2. #654 をマージするか（送り先の API の版が basil 以降なら QA の前に必須）
3. テストモードの Webhook に `customer.subscription.updated` を追加するか（Stripe 設定の変更）
4. 「支払い失敗」を手動でも確かめたいか（確かめるなら、テストクロックつきの顧客を作る別の手順が要る）

本番（live）の送り先も同じ版の問題を持つ。live の送り先の API の版も、見るだけで確かめておくとよい。
