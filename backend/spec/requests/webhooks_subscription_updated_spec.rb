require 'rails_helper'

# customer.subscription.updated: 削除を伴わない状態の変化（unpaid・paused・past_due からの回復）を
# premium に反映する。イベント本文ではなく Stripe の最新状態（retrieve）を保存する。
RSpec.describe 'Webhooks API customer.subscription.updated', type: :request do
  let(:headers) do
    { 'Content-Type' => 'application/json', 'Stripe-Signature' => 't=1,v1=fake', 'HOST' => 'backend' }
  end

  around do |example|
    original_mode = Rails.configuration.stripe[:mode]
    Rails.configuration.stripe[:mode] = nil
    original_secret = ENV['STRIPE_WEBHOOK_SECRET']
    ENV['STRIPE_WEBHOOK_SECRET'] = 'whsec_test_secret'
    example.run
  ensure
    Rails.configuration.stripe[:mode] = original_mode
    ENV['STRIPE_WEBHOOK_SECRET'] = original_secret
  end

  def stripe_subscription(status:, id: 'sub_upd_1', customer: 'cus_upd_1', current_period_end: nil)
    double('StripeSubscription', id: id, customer: customer, status: status, current_period_end: current_period_end)
  end

  def updated_event(object, id: 'evt_sub_updated_1')
    double('StripeEvent', id: id, type: 'customer.subscription.updated', data: double('StripeEventData', object: object))
  end

  def post_event(event)
    allow(Stripe::Webhook).to receive(:construct_event).and_return(event)
    post '/webhooks/stripe', params: '{}', headers: headers
  end

  let!(:user) { create(:user, stripe_customer_id: 'cus_upd_1', premium: true) }
  let!(:subscription) do
    create(:subscription, user: user, stripe_subscription_id: 'sub_upd_1', stripe_customer_id: 'cus_upd_1', status: 'active')
  end

  it 'unpaid になったら premium を外す' do
    allow(Stripe::Subscription).to receive(:retrieve).with('sub_upd_1').and_return(stripe_subscription(status: 'unpaid'))

    post_event(updated_event(stripe_subscription(status: 'unpaid')))

    expect(response).to have_http_status(:ok)
    expect(subscription.reload.status).to eq('unpaid')
    expect(user.reload.premium).to be false
  end

  it 'paused になったら premium を外す' do
    allow(Stripe::Subscription).to receive(:retrieve).with('sub_upd_1').and_return(stripe_subscription(status: 'paused'))

    post_event(updated_event(stripe_subscription(status: 'paused')))

    expect(subscription.reload.status).to eq('paused')
    expect(user.reload.premium).to be false
  end

  it 'past_due から active に戻ったら premium を戻す' do
    subscription.update!(status: 'unpaid')
    user.update!(premium: false)
    allow(Stripe::Subscription).to receive(:retrieve).with('sub_upd_1').and_return(stripe_subscription(status: 'active'))

    post_event(updated_event(stripe_subscription(status: 'active')))

    expect(subscription.reload.status).to eq('active')
    expect(user.reload.premium).to be true
  end

  it '古いイベント本文ではなく Stripe の最新状態を保存する（順不同で届いても戻らない）' do
    # 本文は古い active、Stripe 上の最新は canceled
    allow(Stripe::Subscription).to receive(:retrieve).with('sub_upd_1').and_return(stripe_subscription(status: 'canceled'))

    post_event(updated_event(stripe_subscription(status: 'active')))

    expect(subscription.reload.status).to eq('canceled')
    expect(user.reload.premium).to be false
  end

  it '解約予約（期間末まで active）のあいだは premium を保つ' do
    period_end = 10.days.from_now.to_i
    allow(Stripe::Subscription).to receive(:retrieve).with('sub_upd_1')
      .and_return(stripe_subscription(status: 'active', current_period_end: period_end))

    post_event(updated_event(stripe_subscription(status: 'active')))

    expect(subscription.reload.current_period_end.to_i).to eq(period_end)
    expect(user.reload.premium).to be true
  end

  it 'まだ行が無い購読は Stripe を呼ばずに 200 で受け取り、何も作らない' do
    allow(Stripe::Subscription).to receive(:retrieve)

    post_event(updated_event(stripe_subscription(status: 'incomplete', id: 'sub_unknown', customer: 'cus_unknown')))

    expect(response).to have_http_status(:ok)
    expect(Stripe::Subscription).not_to have_received(:retrieve)
    expect(Subscription.find_by(stripe_subscription_id: 'sub_unknown')).to be_nil
    expect(ProcessedWebhookEvent.exists?(stripe_event_id: 'evt_sub_updated_1')).to be true
  end

  it '同じイベントの再送は1回だけ処理する' do
    allow(Stripe::Subscription).to receive(:retrieve).with('sub_upd_1').and_return(stripe_subscription(status: 'unpaid'))

    2.times { post_event(updated_event(stripe_subscription(status: 'unpaid'))) }

    expect(response).to have_http_status(:ok)
    expect(Stripe::Subscription).to have_received(:retrieve).once
  end

  it 'Stripe から最新状態を取れないときは 502 を返し、処理済みにしない（再送で直る）' do
    allow(Stripe::Subscription).to receive(:retrieve).and_raise(Stripe::APIConnectionError.new('connection failed'))

    post_event(updated_event(stripe_subscription(status: 'unpaid')))

    expect(response).to have_http_status(:bad_gateway)
    expect(subscription.reload.status).to eq('active')
    expect(ProcessedWebhookEvent.exists?(stripe_event_id: 'evt_sub_updated_1')).to be false
  end

  it '対応していない状態なら 500 を返し、premium を変えない' do
    allow(Stripe::Subscription).to receive(:retrieve).with('sub_upd_1').and_return(stripe_subscription(status: 'mystery'))

    post_event(updated_event(stripe_subscription(status: 'mystery')))

    expect(response).to have_http_status(:internal_server_error)
    expect(user.reload.premium).to be true
  end
end
