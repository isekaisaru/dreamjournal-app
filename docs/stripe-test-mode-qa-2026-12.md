# Stripe テストモード QA（12/16〜22）の手順書

一行要約: **テストモードだけで、申し込み・失敗・解約・再送・退会・トライアルからの課金を1回ずつ確かめる。本番の決済は一切しない。**

状態: 準備のみ。実施は本人。決済の操作、Stripe ダッシュボードの設定変更、Render の環境変数の変更は、どれも本人が行う。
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
   - `customer.subscription.updated`（PR「subscription.updated を同期」のマージ後に追加）
4. QA に使うユーザーを2人決める。本登録済み（メール確認済み）の人と、トライアルの人。
5. 2人とも、`pending` / `open` / `uncertain` の CheckoutAttempt がないこと（read-only で確認）。

## 1. シナリオ

テストカードは Stripe 公式のテスト用番号を使う（有効期限は未来の日付、CVC は任意の3桁）。

| # | やること | 期待する結果 | 確かめる場所 | 自動テストの裏付け |
|---|---|---|---|---|
| 1 | 本登録ユーザーでプレミアムを申し込む（4242 4242 4242 4242） | Webhook 200、Attempt が completed、`premium=true` | Render ログ `webhook.subscription.started`、画面のプラン表示 | webhooks_spec「subscription checkout」 |
| 2 | 申し込みボタンを2回押す、または完了前に戻ってもう一度押す | 新しい Checkout を作らず、同じセッションに戻る | CheckoutAttempt が1件のまま | checkout_spec / checkout_attempt_spec |
| 3 | 断られるカード（4000 0000 0000 0002）で申し込む | Stripe の画面でエラー。`premium` は false のまま | 画面、Attempt の状態 | （手動のみ） |
| 4 | 本人認証つきカード（4000 0025 0000 3155）で申し込む | 認証のあと完了し、`premium=true` | #1 と同じ | （手動のみ） |
| 5 | 顧客ポータルで「期間の終わりに解約」を選ぶ | 期間の終わりまで `premium=true` のまま | `webhook.subscription.updated status=active` | webhooks_subscription_updated_spec「解約予約」 |
| 6 | ダッシュボードで購読を「今すぐ解約」する | `premium=false` | `webhook.subscription.deleted` | webhooks_spec「customer.subscription.deleted」 |
| 7 | ダッシュボードから #1 の Webhook を「再送」する | 200 が返り、行は増えない | `webhook.event.duplicate` | webhooks_spec「同じ event.id を2回」 |
| 8 | 課金中のユーザーで退会する | Stripe の購読が解約され、そのあと退会が完了する | ダッシュボードの購読状態 | subscription_canceler_spec / users_spec |
| 9 | トライアルのユーザーでプレミアムを申し込み、そのあと /register で本登録する | 課金も夢もそのまま残る。トライアルのままでも `premium=true` | 画面、`premium` と夢の件数 | （手動。下の注を参照） |
| 10 | #1 のユーザーで音声記録を6回以上する（PR #641 のマージ後） | 月5回の上限にかからない | 画面 | audio_quota_reservation_spec |

注（#9）: トライアルのままでも決済はできる（`require_verified_email` はトライアルを通す）。本登録（convert_trial）は同じ User のまま行うので、購読も残る見込み。ただし、本登録のときにほかのセッションが失効するので、別の端末ではログインし直しになる。

### 支払い失敗（自動テストで代替）
更新時の支払い失敗（past_due → unpaid）は、Stripe の「テストクロック」で時間を進めないと起こせない。テストクロックは顧客を作るときに付ける必要があり、アプリが作る顧客には付けられない。そのため、手動 QA では行わず、自動テスト（webhooks_subscription_updated_spec の unpaid / paused / 回復）で確かめる。

## 2. 証拠の残し方
- 残すのは ID・種類・状態だけにする（main の SHA、Render のリリース、Attempt の ID と状態、Session ID、Webhook の種類と HTTP 状態、`premium` の値）。
- カード番号・トークン・署名・メールアドレスは残さない。

## 3. 止める条件
[runbook-payments.md の STOP 条件](runbook-payments.md) のどれかに当たったら、その場で止め、新しい Checkout を作らない。とくに次の場合。
- live モードの可能性がある
- Rails の結果が分からない（時間切れ・`uncertain`）
- Webhook が 200 以外

## 4. 本人に決めてほしいこと
1. QA の日付（12/16〜22 のどこか）と、使う2人のユーザー
2. テストモードの Webhook に `customer.subscription.updated` を追加するか（PR のマージ後）
3. 「支払い失敗」を手動でも確かめたいか（確かめるなら、テストクロックつきの顧客を作る別の手順が要る）
