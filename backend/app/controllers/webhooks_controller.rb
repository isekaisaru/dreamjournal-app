require "digest"

class WebhooksController < ApplicationController
  class InvalidCheckoutSessionPayloadError < StandardError; end
  class UnresolvedWebhookDataError < StandardError; end

  # 同じ購読の処理を待つ上限（lock_subscription! を参照）
  SUBSCRIPTION_LOCK_TIMEOUT = '5s'

  # Rails API モードでは CSRF保護はデフォルトで無効のため、
  # verify_authenticity_token のスキップは不要。
  # JWT認証のみスキップする（WebhookはStripeサーバーが叩くため）
  skip_before_action :authorize_request, only: [:stripe]
  # StripeはOriginヘッダーを送らないサーバー間通信のため、Origin検証も対象外にする。
  # 正当性は署名検証（Stripe-Signatureヘッダー、下記）で担保している。
  skip_before_action :verify_request_origin!, only: [:stripe]

  # POST /webhooks/stripe
  def stripe
    PaymentsObservability.increment('webhook.request.total')

    unless ENV['STRIPE_WEBHOOK_SECRET'].present?
      PaymentsObservability.increment('webhook.error.secret_missing')
      PaymentsObservability.log(event: 'webhook.error.secret_missing', level: :error)
      Rails.logger.error("[Webhook] STRIPE_WEBHOOK_SECRET が未設定です")
      return head :internal_server_error
    end

    payload    = request.raw_post
    sig_header = request.headers['Stripe-Signature']

    begin
      event = Stripe::Webhook.construct_event(
        payload, sig_header, ENV['STRIPE_WEBHOOK_SECRET']
      )
      StripeEnvironmentGuard.validate_event!(
        event: event,
        mode: Rails.configuration.stripe[:mode]
      )
    rescue JSON::ParserError => e
      # リクエストボディが不正なJSON
      PaymentsObservability.increment('webhook.error.invalid_json')
      PaymentsObservability.log(event: 'webhook.error.invalid_json', level: :warn, message: e.message)
      Rails.logger.warn("[Webhook] JSON parse error: #{e.message}")
      return head :bad_request
    rescue Stripe::SignatureVerificationError => e
      # 署名が一致しない（偽物のリクエストや改ざん）
      PaymentsObservability.increment('webhook.error.invalid_signature')
      PaymentsObservability.log(event: 'webhook.error.invalid_signature', level: :warn, message: e.message)
      Rails.logger.warn("[Webhook] Signature verification failed: #{e.message}")
      return head :bad_request
    rescue StripeEnvironmentGuard::ConfigurationError => e
      PaymentsObservability.increment('webhook.error.stripe_mode_mismatch')
      PaymentsObservability.log(event: 'webhook.error.stripe_mode_mismatch', level: :error, stripe_event_id: event&.id)
      Rails.logger.error("[Webhook] Stripe mode mismatch event_id=#{event&.id}: #{e.message}")
      return head :internal_server_error
    end

    PaymentsObservability.increment('webhook.event.received', event_type: event.type)
    PaymentsObservability.log(event: 'webhook.event.received', event_type: event.type, stripe_event_id: event.id)

    result = StripeWebhookEventProcessor.call(event.id) do
      dispatch_webhook_event(event)
    end

    if result == :duplicate
      PaymentsObservability.increment('webhook.event.duplicate', event_type: event.type)
      PaymentsObservability.log(event: 'webhook.event.duplicate', event_type: event.type, stripe_event_id: event.id)
      Rails.logger.info("[Webhook] 重複イベントをスキップ event_id=#{event.id}")
    end

    head :ok
  rescue InvalidCheckoutSessionPayloadError, UnresolvedWebhookDataError => e
    log_processing_error(event, e)
    head :internal_server_error
  rescue Stripe::StripeError => e
    log_processing_error(event, e)
    head :bad_gateway
  rescue => e
    log_processing_error(event, e)
    head :internal_server_error
  end

  private

  def dispatch_webhook_event(event)
    case event.type
    when 'checkout.session.completed'
      session = event.data.object
      if session.mode == 'subscription'
        handle_subscription_checkout_completed(session, event.id)
      else
        handle_donation_checkout_completed(session, event.id)
      end
      mark_checkout_attempt_completed!(session)
    when 'invoice.payment_succeeded'
      handle_invoice_payment_succeeded(event.data.object, event.id)
    when 'customer.subscription.updated'
      handle_subscription_updated(event.data.object, event.id)
    when 'customer.subscription.deleted'
      handle_subscription_deleted(event.data.object, event.id)
    else
      PaymentsObservability.increment('webhook.event.unhandled', event_type: event.type)
      PaymentsObservability.log(event: 'webhook.event.unhandled', event_type: event.type, stripe_event_id: event.id)
      Rails.logger.info("[Webhook] 未処理イベント: #{event.type}")
    end
  end

  def log_processing_error(event, error)
    event_type = event&.type || 'unknown'
    event_id = event&.id
    PaymentsObservability.increment('webhook.error.processing', event_type: event_type)
    PaymentsObservability.log(
      event: 'webhook.error.processing',
      level: :error,
      event_type: event_type,
      stripe_event_id: event_id,
      message: error.message
    )
    Rails.logger.error("[Webhook] processing failed event_id=#{event_id} type=#{event_type}: #{error.message}")
  end

  def handle_donation_checkout_completed(session, event_id)
    user = resolve_user_from_session(session)
    unless user
      log_unmatched_user(session, event_id, 'webhook.payment.unmatched_user')
      raise UnresolvedWebhookDataError, 'Webhook user could not be resolved'
    end

    payment_attributes = payment_attributes_from_session(session)
    payment = Payment.find_or_initialize_by(stripe_checkout_session_id: session.id)
    payment.user = user
    payment.assign_attributes(payment_attributes)
    payment.save!
    PaymentsObservability.increment('webhook.payment.saved', event_type: 'checkout.session.completed', user_id: user.id)
    PaymentsObservability.log(
      event: 'webhook.payment.saved',
      event_type: 'checkout.session.completed',
      user_id: user.id,
      stripe_event_id: event_id,
      stripe_checkout_session_id: session.id,
      stripe_payment_intent_id: payment.stripe_payment_intent_id
    )
    Rails.logger.info("[Webhook] 支払い完了・DB保存 user_id=#{user.id} session_id=#{session.id}")
  end

  def handle_subscription_checkout_completed(session, event_id)
    user = resolve_user_from_session(session)
    unless user
      log_unmatched_user(session, event_id, 'webhook.subscription.unmatched_user')
      raise UnresolvedWebhookDataError, 'Subscription checkout user could not be resolved'
    end

    stripe_subscription_id = extract_object_id(session.subscription)
    stripe_customer_id = extract_object_id(session.customer)
    raise InvalidCheckoutSessionPayloadError, 'Stripe subscription checkout is missing subscription id' if stripe_subscription_id.blank?
    raise InvalidCheckoutSessionPayloadError, 'Stripe subscription checkout is missing customer id' if stripe_customer_id.blank?

    lock_subscription!(stripe_subscription_id)
    latest_subscription = Stripe::Subscription.retrieve(stripe_subscription_id)
    subscription, user = sync_subscription!(
      latest_subscription,
      preferred_user: user,
      fallback_customer_id: stripe_customer_id
    )

    PaymentsObservability.increment('webhook.subscription.started', user_id: user.id)
    PaymentsObservability.log(
      event: 'webhook.subscription.started',
      user_id: user.id,
      stripe_event_id: event_id,
      stripe_subscription_id: stripe_subscription_id
    )
    Rails.logger.info("[Webhook] サブスク開始 user_id=#{user.id} sub_id=#{stripe_subscription_id}")
  end

  def handle_invoice_payment_succeeded(invoice, event_id)
    stripe_subscription_id = extract_invoice_subscription_id(invoice)
    stripe_customer_id = extract_object_id(invoice.customer)
    raise InvalidCheckoutSessionPayloadError, 'Stripe invoice is missing subscription id' if stripe_subscription_id.blank?

    lock_subscription!(stripe_subscription_id)
    latest_subscription = Stripe::Subscription.retrieve(stripe_subscription_id)
    subscription, user = sync_subscription!(
      latest_subscription,
      fallback_customer_id: stripe_customer_id,
      fallback_current_period_end: extract_current_period_end(invoice)
    )

    PaymentsObservability.increment('webhook.subscription.invoice_paid', user_id: user.id)
    PaymentsObservability.log(
      event: 'webhook.subscription.invoice_paid',
      user_id: user.id,
      stripe_event_id: event_id,
      stripe_subscription_id: stripe_subscription_id
    )
    Rails.logger.info("[Webhook] 月次請求成功 user_id=#{user.id} sub_id=#{stripe_subscription_id}")
  end

  # 支払い失敗が続いた（unpaid）、一時停止（paused）など、削除を伴わない状態の変化を同期する。
  # これが無いと、unpaid になっても premium が true のまま残る。
  # イベントは順不同で届くため、イベント本文ではなく Stripe の最新状態を取り直して保存する。
  # まだ行が無い購読（Checkout 完了前の作成・更新）は、checkout.session.completed が最新状態で作るので、ここでは何もしない。
  def handle_subscription_updated(subscription_object, event_id)
    stripe_subscription_id = extract_object_id(subscription_object)
    raise InvalidCheckoutSessionPayloadError, 'Stripe subscription update is missing subscription id' if stripe_subscription_id.blank?

    # 初回同期（checkout.session.completed）が Stripe から取得して保存し終えるまで待ってから、行の有無を見る
    lock_subscription!(stripe_subscription_id)
    unless Subscription.exists?(stripe_subscription_id: stripe_subscription_id)
      PaymentsObservability.log(
        event: 'webhook.subscription.updated_unknown',
        stripe_event_id: event_id,
        stripe_subscription_id: stripe_subscription_id
      )
      return
    end

    latest_subscription = Stripe::Subscription.retrieve(stripe_subscription_id)
    subscription, user = sync_subscription!(latest_subscription)

    PaymentsObservability.increment('webhook.subscription.updated', user_id: user.id)
    PaymentsObservability.log(
      event: 'webhook.subscription.updated',
      user_id: user.id,
      stripe_event_id: event_id,
      stripe_subscription_id: stripe_subscription_id,
      subscription_status: subscription.status
    )
    Rails.logger.info("[Webhook] サブスク更新 user_id=#{user.id} sub_id=#{stripe_subscription_id} status=#{subscription.status}")
  end

  def handle_subscription_deleted(subscription_object, event_id)
    stripe_subscription_id = extract_object_id(subscription_object)
    raise InvalidCheckoutSessionPayloadError, 'Stripe subscription deletion is missing subscription id' if stripe_subscription_id.blank?

    lock_subscription!(stripe_subscription_id)
    if deleted_subscription_already_gone?(subscription_object, stripe_subscription_id)
      PaymentsObservability.increment('webhook.subscription.deleted_unknown')
      PaymentsObservability.log(
        event: 'webhook.subscription.deleted_unknown',
        stripe_event_id: event_id,
        stripe_subscription_id: stripe_subscription_id
      )
      Rails.logger.info("[Webhook] 解約対象が見つからないためスキップ sub_id=#{stripe_subscription_id}")
      return
    end

    subscription, user = sync_subscription!(subscription_object)

    PaymentsObservability.increment('webhook.subscription.deleted', user_id: user.id)
    PaymentsObservability.log(
      event: 'webhook.subscription.deleted',
      user_id: user.id,
      stripe_event_id: event_id,
      stripe_subscription_id: stripe_subscription_id
    )
    Rails.logger.info("[Webhook] サブスク解約 user_id=#{user.id} sub_id=#{stripe_subscription_id}")
  end

  # 解約の通知が届いたとき、購読の行も、その Stripe 顧客を持つユーザーも無いなら、外す権限がもう無い。
  # 典型は退会: UsersController#destroy が Stripe の購読を解約してから User（と Subscription）を消すので、
  # あとから届く customer.subscription.deleted には持ち主がいない。ここで 500 を返すと Stripe が数日再送を続ける。
  # ユーザーが見つかる場合（Checkout 完了の前に解約が届いた等）は、今までどおり canceled の行を作って同期する。
  def deleted_subscription_already_gone?(subscription_object, stripe_subscription_id)
    return false if Subscription.exists?(stripe_subscription_id: stripe_subscription_id)

    customer_id =
      if subscription_object.respond_to?(:customer)
        extract_object_id(subscription_object.customer).presence
      end
    return true if customer_id.blank?

    !User.exists?(stripe_customer_id: customer_id)
  end

  # 同じ subscription に対する複数のWebhookイベント（checkout.session.completed /
  # invoice.payment_succeeded / customer.subscription.deleted）がほぼ同時に届いても、
  # 行ロックと一意制約違反時の再試行により最終的な状態が競合で壊れないようにする。
  def sync_subscription!(stripe_subscription, preferred_user: nil, fallback_customer_id: nil, fallback_current_period_end: nil)
    stripe_subscription_id = extract_object_id(stripe_subscription)
    raise InvalidCheckoutSessionPayloadError, 'Stripe subscription is missing id' if stripe_subscription_id.blank?

    status = stripe_subscription.respond_to?(:status) ? stripe_subscription.status.to_s : nil
    unless Subscription::STATUSES.include?(status)
      raise InvalidCheckoutSessionPayloadError, "Unsupported Stripe subscription status: #{status.presence || 'missing'}"
    end

    stripe_customer_id_from_source =
      if stripe_subscription.respond_to?(:customer)
        extract_object_id(stripe_subscription.customer).presence
      end
    current_period_end_from_source = extract_subscription_period_end(stripe_subscription)

    subscription, user = upsert_subscription_with_retry!(stripe_subscription_id) do |subscription|
      stripe_customer_id = stripe_customer_id_from_source || fallback_customer_id || subscription.stripe_customer_id
      raise InvalidCheckoutSessionPayloadError, 'Stripe subscription is missing customer id' if stripe_customer_id.blank?

      user = preferred_user || subscription.user || User.find_by(stripe_customer_id: stripe_customer_id)
      raise UnresolvedWebhookDataError, 'Subscription user could not be resolved' unless user

      subscription.assign_attributes(
        user: user,
        stripe_customer_id: stripe_customer_id,
        status: status,
        # 期間の終わりが読めなかったとき（新しい API の形で items が無い等）は、保存済みの値を nil で消さない
        current_period_end: current_period_end_from_source || fallback_current_period_end || subscription.current_period_end
      )
      subscription.save!

      [subscription, user]
    end

    user.with_lock do
      user.update!(
        stripe_customer_id: subscription.stripe_customer_id,
        premium: user.premium_active_subscription?
      )
    end

    [subscription, user]
  end

  # 既存のsubscription行があれば with_lock で排他制御しつつ更新する。
  # 未作成の場合は新規作成を試み、一意制約違反（別イベントが先に作成した）を検知したら
  # 既存行として取得し直して再試行する。
  def upsert_subscription_with_retry!(stripe_subscription_id, attempts: 0, &block)
    existing = Subscription.find_by(stripe_subscription_id: stripe_subscription_id)

    if existing
      existing.with_lock { block.call(existing) }
    else
      # 新規INSERTだけをsavepointに隔離する。ここでRecordNotUnique（DBの一意制約違反）が
      # 発生した場合、Railsはこのsavepointだけをロールバックして例外を再送出するため、
      # StripeWebhookEventProcessor#call が開いている外側トランザクションはabortしない。
      # 隔離しないと、外側トランザクションごとabort状態になり、下のrescueで再試行する
      # find_byがPG::InFailedSqlTransactionで失敗してしまう。
      ApplicationRecord.transaction(requires_new: true) do
        block.call(Subscription.new(stripe_subscription_id: stripe_subscription_id))
      end
    end
  rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid => e
    raise if attempts >= 2 || !duplicate_stripe_subscription_id_error?(e)

    upsert_subscription_with_retry!(stripe_subscription_id, attempts: attempts + 1, &block)
  end

  def duplicate_stripe_subscription_id_error?(error)
    return true if error.is_a?(ActiveRecord::RecordNotUnique)

    error.record.errors[:stripe_subscription_id].present?
  end

  def resolve_user_from_session(session)
    user_id = session.respond_to?(:client_reference_id) ? session.client_reference_id.presence : nil
    user = User.find_by(id: user_id) if user_id.present?

    customer_id = extract_object_id(session.respond_to?(:customer) ? session.customer : nil)
    if user.nil? && User.column_names.include?('stripe_customer_id') && customer_id.present?
      user = User.find_by(stripe_customer_id: customer_id)
    end

    email = extract_customer_email(session)
    user ||= User.find_by(email: email) if email.present?
    user
  end

  def extract_customer_email(session)
    if session.respond_to?(:customer_details) && session.customer_details.respond_to?(:email)
      email = session.customer_details.email
      return email if email.present?
    end

    session.customer_email if session.respond_to?(:customer_email)
  end

  # 同じ購読に対する Webhook 処理を、Stripe から最新状態を取得する前から保存のコミットまで直列化する。
  # イベント ID 単位のロック（StripeWebhookEventProcessor）では、別イベント同士の
  # 「A が古い状態を取得 → B が新しい状態を保存 → A が古い状態で上書き」を防げないため。
  # pg_advisory_xact_lock は、StripeWebhookEventProcessor が開いたトランザクションの終わりで外れる。
  #
  # 待つのは SUBSCRIPTION_LOCK_TIMEOUT まで。先に持っている処理は Stripe と通信中のことがあり、
  # Stripe が遅いと最長で数分（stripe-ruby の既定: 接続30秒・読み取り80秒・再試行2回）かかる。
  # そのあいだ待つ側も Puma のスレッドと DB 接続を1つずつ使い続けるので、待ちは短く切り上げて
  # 500 を返し、Stripe の再送（数分後）に任せる。処理済みの印は付かないので、再送で必ずやり直す。
  def lock_subscription!(stripe_subscription_id)
    lock_key = Digest::SHA256.digest("stripe_subscription:#{stripe_subscription_id}").unpack1('q>')
    connection = ApplicationRecord.connection
    connection.execute(
      ApplicationRecord.sanitize_sql_array(['SET LOCAL lock_timeout = ?', SUBSCRIPTION_LOCK_TIMEOUT])
    )
    connection.execute(
      ApplicationRecord.sanitize_sql_array(['SELECT pg_advisory_xact_lock(?)', lock_key])
    )
    # このあとの行ロック（with_lock）には影響させない
    connection.execute('SET LOCAL lock_timeout = DEFAULT')
  end

  def extract_object_id(value)
    value.respond_to?(:id) ? value.id : value
  end

  # Invoice の購読 ID は API の版で置き場所が違う。
  # - 2025-03-30 以前: invoice.subscription
  # - 2025-03-31.basil 以降: invoice.parent.subscription_details.subscription（invoice.subscription は無い）
  # Webhook の本文は「送り先に設定した API の版」の形で届くので、どちらでも読めるようにする。
  # StripeObject は無いキーを呼ぶと NoMethodError になるので、respond_to? で確かめてから読む。
  def extract_invoice_subscription_id(invoice)
    if invoice.respond_to?(:subscription)
      legacy_id = extract_object_id(invoice.subscription)
      return legacy_id if legacy_id.present?
    end

    return nil unless invoice.respond_to?(:parent) && invoice.parent.present?

    parent = invoice.parent
    return nil unless parent.respond_to?(:subscription_details) && parent.subscription_details.present?

    details = parent.subscription_details
    return nil unless details.respond_to?(:subscription)

    extract_object_id(details.subscription)
  end

  # Subscription の期間の終わりも、basil 以降は購読ではなく各 item に移った。
  # stripe-ruby 19 は API の版を固定しているので、Stripe::Subscription.retrieve の結果は新しい形になる。
  # 古い形（購読に直接ある）を先に見て、無ければ item のうち一番遅い終わりを使う。
  def extract_subscription_period_end(stripe_subscription)
    if stripe_subscription.respond_to?(:current_period_end)
      legacy = timestamp_to_time(stripe_subscription.current_period_end)
      return legacy if legacy.present?
    end

    return nil unless stripe_subscription.respond_to?(:items) && stripe_subscription.items.respond_to?(:data)

    period_ends = Array(stripe_subscription.items.data).filter_map do |item|
      item.current_period_end if item.respond_to?(:current_period_end)
    end
    timestamp_to_time(period_ends.max)
  end

  def mark_checkout_attempt_completed!(session)
    attempt = CheckoutAttempt.find_by(stripe_checkout_session_id: session.id)
    unless attempt
      PaymentsObservability.log(event: 'checkout.attempt.not_found', level: :warn)
      return
    end

    attempt.update!(status: 'completed') unless attempt.status == 'completed'
    PaymentsObservability.log(
      event: 'checkout.attempt.completed',
      checkout_attempt_id: attempt.id,
      attempt_status: attempt.status
    )
  end

  def extract_current_period_end(invoice)
    if invoice.respond_to?(:lines) && invoice.lines.respond_to?(:data)
      line = invoice.lines.data.first
      if line&.respond_to?(:period) && line.period.respond_to?(:end)
        return timestamp_to_time(line.period.end)
      end
    end

    nil
  end

  def timestamp_to_time(value)
    return nil if value.blank?

    Time.zone.at(value)
  end

  def log_unmatched_user(session, event_id, metric_name)
    customer_id = extract_object_id(session.respond_to?(:customer) ? session.customer : nil)
    PaymentsObservability.increment(metric_name, event_type: 'checkout.session.completed')
    PaymentsObservability.log(
      event: metric_name,
      level: :warn,
      event_type: 'checkout.session.completed',
      stripe_event_id: event_id,
      stripe_customer_id: customer_id
    )
    Rails.logger.warn("[Webhook] ユーザーが見つかりません customer=#{customer_id}")
  end

  def extract_payment_intent_id(payment_intent)
    payment_intent.respond_to?(:id) ? payment_intent.id : payment_intent
  end

  def payment_attributes_from_session(session)
    amount = session.amount_total
    currency = session.currency
    status = session.payment_status

    raise InvalidCheckoutSessionPayloadError, 'Stripe checkout.session.completed is missing amount_total' if amount.nil?
    raise InvalidCheckoutSessionPayloadError, 'Stripe checkout.session.completed is missing currency' if currency.blank?
    raise InvalidCheckoutSessionPayloadError, 'Stripe checkout.session.completed is missing payment_status' if status.blank?

    {
      stripe_payment_intent_id: extract_payment_intent_id(session.payment_intent),
      amount: amount,
      currency: currency,
      status: status
    }
  end
end
