require 'rails_helper'

# 本物の署名検証（Stripe::Webhook.construct_event をスタブしない）と、
# 新しい Stripe API の版（2025-03-31.basil 以降）の形をした本文で Webhook を確かめる。
#
# ほかの Webhook のテストは construct_event を double に差し替えているため、
# 「署名の検証そのもの」と「本文の形が変わったときの読み方」は、ここでしか確かめられない。
# Stripe には接続しない。Stripe::Subscription.retrieve は StripeObject を返すスタブにする
# （double と違い、無いキーを呼ぶと本物と同じく NoMethodError になる）。
RSpec.describe 'Webhooks API（署名つき本文・新しい API の形）', type: :request do
  let(:webhook_secret) { 'whsec_signed_fixture_secret' }
  let(:customer_id) { 'cus_signed_123' }
  let(:subscription_id) { 'sub_signed_123' }
  let(:period_end) { 1.month.from_now.change(usec: 0).to_i }
  let(:stripe_mode) { 'test' }

  around do |example|
    original_mode = Rails.configuration.stripe[:mode]
    Rails.configuration.stripe[:mode] = stripe_mode
    example.run
  ensure
    Rails.configuration.stripe[:mode] = original_mode
  end

  before do
    stub_const('ENV', ENV.to_hash.merge('STRIPE_WEBHOOK_SECRET' => webhook_secret))
    allow(Stripe::Subscription).to receive(:retrieve) do |id|
      latest_subscription(id: id)
    end
  end

  # stripe-ruby 19 が固定している版（dahlia）の Subscription には current_period_end が無く、item にある
  def latest_subscription(id:, status: 'active', item_period_end: period_end)
    Stripe::Subscription.construct_from(
      id: id,
      object: 'subscription',
      customer: customer_id,
      status: status,
      livemode: false,
      items: {
        object: 'list',
        data: [
          { id: 'si_signed_1', object: 'subscription_item', current_period_end: item_period_end }
        ]
      }
    )
  end

  def event_payload(id:, type:, object:, livemode: false, api_version: '2026-06-24.dahlia')
    {
      id: id,
      object: 'event',
      api_version: api_version,
      created: Time.current.to_i,
      livemode: livemode,
      type: type,
      data: { object: object }
    }.to_json
  end

  def signed_header(payload, secret: webhook_secret, timestamp: Time.current)
    Stripe::Webhook::Signature.generate_header(
      timestamp,
      Stripe::Webhook::Signature.compute_signature(timestamp, payload, secret)
    )
  end

  def post_webhook(payload, header: signed_header(payload))
    post '/webhooks/stripe',
      params: payload,
      headers: {
        'Content-Type' => 'application/json',
        'Stripe-Signature' => header,
        'HOST' => 'backend'
      }
  end

  # basil 以降の Invoice: subscription は無く、parent.subscription_details.subscription にある
  def basil_invoice(subscription: subscription_id)
    {
      id: 'in_signed_1',
      object: 'invoice',
      customer: customer_id,
      livemode: false,
      parent: {
        type: 'subscription_details',
        quote_details: nil,
        subscription_details: { subscription: subscription, metadata: {} }
      },
      lines: {
        object: 'list',
        data: [{ id: 'il_signed_1', object: 'line_item', period: { start: Time.current.to_i, end: period_end } }]
      }
    }
  end

  describe '署名の検証' do
    let(:payload) do
      event_payload(id: 'evt_signed_sig', type: 'invoice.payment_succeeded', object: basil_invoice)
    end

    it '正しい署名なら 200 を返して処理する' do
      create(:user, stripe_customer_id: customer_id)

      expect { post_webhook(payload) }.to change(ProcessedWebhookEvent, :count).by(1)
      expect(response).to have_http_status(:ok)
    end

    it 'ちがう秘密で作った署名は 400 で、何も保存しない' do
      create(:user, stripe_customer_id: customer_id)

      expect do
        post_webhook(payload, header: signed_header(payload, secret: 'whsec_someone_else'))
      end.not_to change(ProcessedWebhookEvent, :count)
      expect(response).to have_http_status(:bad_request)
    end

    it '署名のあとで本文を書きかえると 400 で、何も保存しない' do
      create(:user, stripe_customer_id: customer_id)
      header = signed_header(payload)
      tampered = payload.sub('"livemode":false', '"livemode":true')

      expect { post_webhook(tampered, header: header) }.not_to change(ProcessedWebhookEvent, :count)
      expect(response).to have_http_status(:bad_request)
    end

    it '古すぎる署名（既定の許容 300 秒を超える）は 400（再送攻撃の防止）' do
      create(:user, stripe_customer_id: customer_id)

      expect do
        post_webhook(payload, header: signed_header(payload, timestamp: 10.minutes.ago))
      end.not_to change(ProcessedWebhookEvent, :count)
      expect(response).to have_http_status(:bad_request)
    end

    context 'テストモードの設定で本番（livemode=true）のイベントが届いた場合' do
      let(:payload) do
        event_payload(id: 'evt_signed_live', type: 'invoice.payment_succeeded', object: basil_invoice, livemode: true)
      end

      it '500 を返して何も保存しない' do
        create(:user, stripe_customer_id: customer_id)

        expect { post_webhook(payload) }.not_to change(ProcessedWebhookEvent, :count)
        expect(response).to have_http_status(:internal_server_error)
        expect(Subscription.count).to eq(0)
      end
    end
  end

  describe 'invoice.payment_succeeded（basil 以降の形）' do
    it 'parent.subscription_details から購読を見つけて premium にする' do
      user = create(:user, stripe_customer_id: customer_id, premium: false)
      payload = event_payload(id: 'evt_signed_invoice', type: 'invoice.payment_succeeded', object: basil_invoice)

      expect { post_webhook(payload) }.to change(Subscription, :count).by(1)

      expect(response).to have_http_status(:ok)
      subscription = Subscription.find_by!(stripe_subscription_id: subscription_id)
      expect(subscription.status).to eq('active')
      expect(subscription.current_period_end.to_i).to eq(period_end)
      expect(user.reload.premium).to be true
    end

    it '同じイベントを2回（Stripe の再送）受けても、処理は1回だけ' do
      create(:user, stripe_customer_id: customer_id)
      payload = event_payload(id: 'evt_signed_resend', type: 'invoice.payment_succeeded', object: basil_invoice)

      post_webhook(payload)
      expect(response).to have_http_status(:ok)

      expect { post_webhook(payload) }.not_to change(ProcessedWebhookEvent, :count)
      expect(response).to have_http_status(:ok)
      expect(Stripe::Subscription).to have_received(:retrieve).once
      expect(Subscription.where(stripe_subscription_id: subscription_id).count).to eq(1)
    end

    it '古い形（invoice.subscription）でも今までどおり読める' do
      create(:user, stripe_customer_id: customer_id)
      legacy_invoice = basil_invoice.except(:parent).merge(subscription: subscription_id)
      payload = event_payload(
        id: 'evt_signed_legacy', type: 'invoice.payment_succeeded',
        object: legacy_invoice, api_version: '2024-06-20'
      )

      post_webhook(payload)

      expect(response).to have_http_status(:ok)
      expect(Subscription.find_by!(stripe_subscription_id: subscription_id).status).to eq('active')
    end

    it '購読 ID がどこにも無い Invoice は 500（処理済みにせず、再送でやり直す）' do
      create(:user, stripe_customer_id: customer_id)
      invoice = basil_invoice.merge(parent: { type: 'quote_details', quote_details: { quote: 'qt_1' }, subscription_details: nil })
      payload = event_payload(id: 'evt_signed_no_sub', type: 'invoice.payment_succeeded', object: invoice)

      expect { post_webhook(payload) }.not_to change(ProcessedWebhookEvent, :count)
      expect(response).to have_http_status(:internal_server_error)
    end
  end

  describe 'checkout.session.completed（subscription）' do
    it 'item の期間の終わりを current_period_end に保存する' do
      user = create(:user, stripe_customer_id: customer_id, premium: false)
      session = {
        id: 'cs_signed_1',
        object: 'checkout.session',
        mode: 'subscription',
        subscription: subscription_id,
        customer: customer_id,
        client_reference_id: user.id.to_s,
        customer_details: { email: user.email },
        livemode: false
      }
      payload = event_payload(id: 'evt_signed_checkout', type: 'checkout.session.completed', object: session)

      post_webhook(payload)

      expect(response).to have_http_status(:ok)
      subscription = Subscription.find_by!(stripe_subscription_id: subscription_id)
      expect(subscription.current_period_end.to_i).to eq(period_end)
      expect(user.reload.premium).to be true
    end
  end

  describe 'customer.subscription.updated' do
    it '期間の終わりが読めない最新状態でも、保存済みの current_period_end を消さない' do
      user = create(:user, stripe_customer_id: customer_id, premium: true)
      saved_end = 2.weeks.from_now.change(usec: 0)
      subscription = create(
        :subscription,
        user: user,
        stripe_subscription_id: subscription_id,
        stripe_customer_id: customer_id,
        status: 'active',
        current_period_end: saved_end
      )
      allow(Stripe::Subscription).to receive(:retrieve).and_return(
        Stripe::Subscription.construct_from(
          id: subscription_id, object: 'subscription', customer: customer_id,
          status: 'unpaid', livemode: false, items: { object: 'list', data: [] }
        )
      )
      payload = event_payload(
        id: 'evt_signed_updated', type: 'customer.subscription.updated',
        object: { id: subscription_id, object: 'subscription', customer: customer_id, status: 'unpaid' }
      )

      post_webhook(payload)

      expect(response).to have_http_status(:ok)
      expect(subscription.reload.status).to eq('unpaid')
      expect(subscription.current_period_end.to_i).to eq(saved_end.to_i)
      expect(user.reload.premium).to be false
    end
  end
end
