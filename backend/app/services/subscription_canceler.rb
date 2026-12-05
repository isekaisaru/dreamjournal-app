# アカウント削除前に、ユーザーの Stripe 側の課金をすべて止めるサービス。
# DB更新は行わない（参照のみ）。
#
# 止めるもの（この順番で処理する）:
#   1. 開いたままの Checkout Session を expire する
#      （退会後に別タブで支払いを完了され、新しい購読が生まれるのを防ぐ）
#   2. DB の Subscription 行（trialing / active / past_due）を解約する
#   3. Stripe 顧客IDから Stripe 側の購読を一覧して、まだ生きているものを解約する
#      （Webhook が遅れて Subscription 行がまだ無い場合の取りこぼしを防ぐ）
#
# 顧客IDは Checkout Session 作成前に users / checkout_attempts へ保存されるため、
# Webhook が届く前でも顧客IDから購読を見つけられる。
#
# 解約に失敗した場合は CancellationError を raise し、呼び出し元が削除を中断できるようにする。
class SubscriptionCanceler
  class CancellationError < StandardError; end

  # Stripe 側で「まだ課金が続く・続きうる」購読の状態。
  # canceled / incomplete_expired は終了済みなので対象外。
  STRIPE_CANCELABLE_STATUSES = %w[trialing active past_due unpaid incomplete paused].freeze

  def initialize(user)
    @user = user
    @canceled_ids = Set.new
  end

  def call
    customer_ids = stripe_customer_ids

    # 1. 先に Checkout を閉じる。完了済みなら購読は Stripe 上に既にあるので、3 で拾える。
    customer_ids.each { |customer_id| expire_open_checkout_sessions(customer_id) }

    # 2. DB に記録済みの購読
    @user.subscriptions.where(status: Subscription::ACTIVE_STATUSES).find_each do |sub|
      cancel_one(sub.stripe_subscription_id)
    end

    # 3. Webhook 未着などで DB にまだ無い購読
    customer_ids.each { |customer_id| cancel_remaining_stripe_subscriptions(customer_id) }
  end

  private

  def stripe_customer_ids
    ids = [@user.stripe_customer_id]
    ids.concat(@user.checkout_attempts.where.not(stripe_customer_id: nil).distinct.pluck(:stripe_customer_id))
    ids.concat(@user.subscriptions.distinct.pluck(:stripe_customer_id))
    ids.compact_blank.uniq
  end

  def expire_open_checkout_sessions(customer_id)
    with_missing_customer_skip(customer_id) do
      Stripe::Checkout::Session.list({ customer: customer_id, status: 'open', limit: 100 }).auto_paging_each do |session|
        expire_session(session.id)
      end
    end
  end

  def expire_session(session_id)
    Stripe::Checkout::Session.expire(session_id)
  rescue Stripe::InvalidRequestError => e
    # 一覧と expire の間に完了・失効した場合は、もう開いていないので成功扱い。
    # 完了していた場合の購読は 3 の一覧で解約される。
    raise CancellationError, e.message if session_still_open?(session_id)
  rescue Stripe::StripeError => e
    raise CancellationError, e.message
  end

  # 確認できなければ「まだ開いている」とみなし、安全側（削除中断）に倒す。
  def session_still_open?(session_id)
    Stripe::Checkout::Session.retrieve(session_id).status == 'open'
  rescue Stripe::StripeError
    true
  end

  def cancel_remaining_stripe_subscriptions(customer_id)
    with_missing_customer_skip(customer_id) do
      Stripe::Subscription.list({ customer: customer_id, status: 'all', limit: 100 }).auto_paging_each do |sub|
        next unless STRIPE_CANCELABLE_STATUSES.include?(sub.status)

        cancel_one(sub.id)
      end
    end
  end

  # 顧客自体が Stripe に無い（削除済みなど）なら、課金も起きないのでスキップ。
  # それ以外の失敗は CancellationError にして削除を中断させる。
  def with_missing_customer_skip(customer_id)
    yield
  rescue Stripe::InvalidRequestError => e
    if e.respond_to?(:code) && e.code == 'resource_missing'
      Rails.logger.info("[AccountDeletion] 顧客が Stripe に不在のためスキップ: #{e.class}")
      return
    end

    raise CancellationError, e.message
  rescue Stripe::StripeError => e
    raise CancellationError, e.message
  end

  def cancel_one(subscription_id)
    return if @canceled_ids.include?(subscription_id)

    Stripe::Subscription.cancel(subscription_id)
    @canceled_ids << subscription_id
  rescue Stripe::InvalidRequestError => e
    # 「対象が既に存在しない」= 課金停止済みとみなして冪等に成功扱い。
    # それ以外（IDが不正・想定外のリクエストエラー等）は失敗扱い。
    if e.respond_to?(:code) && e.code == 'resource_missing'
      Rails.logger.info("[AccountDeletion] 解約スキップ（既に不在）sub=#{subscription_id}: #{e.message}")
      @canceled_ids << subscription_id
      return
    end

    raise CancellationError, e.message
  rescue Stripe::StripeError => e
    # ネットワーク障害・認証エラー・レート制限など → 中断
    raise CancellationError, e.message
  end
end
