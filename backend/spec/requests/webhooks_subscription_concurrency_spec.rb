require 'rails_helper'

# 同じ購読への別々の Webhook イベントが同時に処理されても、古い状態で上書きしない。
# 2つのDB接続で並行に処理させる（トランザクション方式のテストでは並行にならないので無効にする）。
RSpec.describe WebhooksController, 'subscription webhook concurrency' do
  self.use_transactional_tests = false

  let!(:user) { create(:user, stripe_customer_id: 'cus_conc_1', premium: false) }

  before do
    database = ActiveRecord::Base.connection.current_database
    raise "テスト用DB以外では実行しない: #{database}" unless Rails.env.test? && database.match?(/test/)

    # 各スレッドが、自分用の取得結果を返す
    allow(Stripe::Subscription).to receive(:retrieve) { Thread.current[:retrieve_impl].call }
  end

  after do
    ProcessedWebhookEvent.where(stripe_event_id: %w[evt_conc_a evt_conc_b]).delete_all
    Subscription.where(stripe_subscription_id: 'sub_conc_1').delete_all
    user.destroy!
  end

  def stripe_subscription(status)
    double('StripeSubscription', id: 'sub_conc_1', customer: 'cus_conc_1', status: status, current_period_end: nil)
  end

  def event(id, type, object)
    double('StripeEvent', id: id, type: type, data: double('StripeEventData', object: object))
  end

  def updated_event(id)
    event(id, 'customer.subscription.updated', double('StripeSubscriptionRef', id: 'sub_conc_1'))
  end

  # Webhook アクションと同じく、イベント ID のロックの中で処理する
  def process_in_thread(stripe_event, retrieve_impl)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Thread.current[:retrieve_impl] = retrieve_impl
        StripeWebhookEventProcessor.call(stripe_event.id) do
          described_class.new.send(:dispatch_webhook_event, stripe_event)
        end
      end
    end
  end

  # A が Stripe から古い状態を取得したところで止め、その間に B（新しい状態）を走らせる
  def run_a_then_b(event_a, status_a, event_b, status_b)
    a_fetched = Concurrent::CountDownLatch.new(1)
    release_a = Concurrent::CountDownLatch.new(1)
    b_fetched = Concurrent::AtomicBoolean.new(false)

    thread_a = process_in_thread(event_a, lambda {
      a_fetched.count_down
      release_a.wait(5)
      stripe_subscription(status_a)
    })
    expect(a_fetched.wait(5)).to be true

    thread_b = process_in_thread(event_b, lambda {
      b_fetched.make_true
      stripe_subscription(status_b)
    })
    sleep 0.3
    b_fetched_while_a_running = b_fetched.true?
    release_a.count_down
    [thread_a, thread_b].each(&:join)

    b_fetched_while_a_running
  end

  it '別々の更新イベントが重なっても、あとから取得した新しい状態が残る' do
    create(:subscription, user: user, stripe_subscription_id: 'sub_conc_1', stripe_customer_id: 'cus_conc_1', status: 'active')

    b_fetched_early = run_a_then_b(updated_event('evt_conc_a'), 'active', updated_event('evt_conc_b'), 'unpaid')

    expect(b_fetched_early).to be false # B は A の保存が終わるまで Stripe を呼ばない
    expect(Subscription.find_by!(stripe_subscription_id: 'sub_conc_1').status).to eq('unpaid')
    expect(user.reload.premium).to be false
  end

  it '初回同期（Checkout 完了）の途中に届いた更新を捨てず、新しい状態を反映する' do
    checkout_session = double(
      'StripeSubscriptionSession',
      id: 'cs_conc_1',
      mode: 'subscription',
      subscription: 'sub_conc_1',
      customer: 'cus_conc_1',
      client_reference_id: user.id.to_s,
      customer_details: nil,
      customer_email: nil
    )
    checkout_event = event('evt_conc_a', 'checkout.session.completed', checkout_session)

    b_fetched_early = run_a_then_b(checkout_event, 'active', updated_event('evt_conc_b'), 'unpaid')

    expect(b_fetched_early).to be false
    expect(Subscription.find_by!(stripe_subscription_id: 'sub_conc_1').status).to eq('unpaid')
    expect(user.reload.premium).to be false
  end
end
