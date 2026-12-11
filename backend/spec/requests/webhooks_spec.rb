require 'rails_helper'
require 'openssl'

RSpec.describe 'Webhooks API', type: :request do
  let(:webhook_secret) { 'whsec_test_secret' }
  let(:payload) do
    {
      type: 'checkout.session.completed',
      data: {
        object: {
          id: 'cs_test_xxx',
          payment_intent: 'pi_test_123',
          amount_total: 500,
          currency: 'jpy',
          payment_status: 'paid'
        }
      }
    }.to_json
  end
  let(:sig_header) { 't=12345,v1=fakesignature' }
  let(:customer_email) { 'webhook-user@example.com' }

  around do |example|
    original_mode = Rails.configuration.stripe[:mode]
    Rails.configuration.stripe[:mode] = nil
    example.run
  ensure
    Rails.configuration.stripe[:mode] = original_mode
  end

  # 有効なStripeイベントのdouble（成功系テスト用）
  # Stripe::StripeObjectはmethod_missingでattributeにアクセスするため
  # instance_doubleではなくdoubleを使用
  let(:customer_details_double) do
    double('StripeCustomerDetails', email: customer_email)
  end

  let(:session_double) do
    double(
      'StripeSession',
      id: 'cs_test_xxx',
      mode: 'payment',
      payment_intent: 'pi_test_123',
      amount_total: 500,
      currency: 'jpy',
      payment_status: 'paid',
      client_reference_id: nil,
      customer: 'cus_test_123',
      customer_details: customer_details_double,
      customer_email: customer_email
    )
  end

  let(:event_data_double) do
    double('StripeEventData', object: session_double)
  end

  let(:stripe_event_completed) do
    double(
      'StripeEvent',
      id: 'evt_test_duplicate',
      type: 'checkout.session.completed',
      data: event_data_double
    )
  end

  let(:stripe_event_other) do
    double('StripeEvent', id: 'evt_test_other', type: 'payment_intent.created', data: event_data_double)
  end

  def stripe_signature(payload, secret)
    timestamp = Time.current.to_i
    signature = OpenSSL::HMAC.hexdigest('SHA256', secret, "#{timestamp}.#{payload}")
    "t=#{timestamp},v1=#{signature}"
  end

  describe 'POST /webhooks/stripe' do
    context 'STRIPE_WEBHOOK_SECRET が未設定の場合' do
      it '500 Internal Server Error を返す' do
        stub_const('ENV', ENV.to_hash.merge('STRIPE_WEBHOOK_SECRET' => nil))

        post '/webhooks/stripe',
          params: payload,
          headers: { 'Content-Type' => 'application/json', 'HOST' => 'backend' }

        expect(response).to have_http_status(:internal_server_error)
      end
    end

    context 'STRIPE_WEBHOOK_SECRET が設定されている場合' do
      before do
        stub_const('ENV', ENV.to_hash.merge('STRIPE_WEBHOOK_SECRET' => webhook_secret))
        allow(Stripe::Subscription).to receive(:retrieve) do |subscription_id|
          double(
            'LatestStripeSubscription',
            id: subscription_id,
            customer: 'cus_test_123',
            status: 'active',
            current_period_end: nil
          )
        end
      end

      context '署名が不正な場合' do
        it '400 Bad Request を返す' do
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_raise(Stripe::SignatureVerificationError.new('署名不一致', sig_header))

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:bad_request)
        end
      end

      context 'Stripe mode検証' do
        let(:mode_event_data) do
          double('StripeEventData', object: session_double)
        end

        before do
          Rails.configuration.stripe[:mode] = 'test'
        end

        it 'test modeのEventを受理する' do
          event = double(
            'StripeEvent',
            id: 'evt_mode_test',
            type: 'payment_intent.created',
            livemode: false,
            data: mode_event_data
          )
          allow(Stripe::Webhook).to receive(:construct_event).and_return(event)

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:ok)
          expect(ProcessedWebhookEvent.where(stripe_event_id: 'evt_mode_test').count).to eq(1)
        end

        it 'live modeのEventを処理前に拒否する' do
          event = double(
            'StripeEvent',
            id: 'evt_mode_live',
            type: 'payment_intent.created',
            livemode: true,
            data: mode_event_data
          )
          allow(Stripe::Webhook).to receive(:construct_event).and_return(event)

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:internal_server_error)
          expect(ProcessedWebhookEvent.where(stripe_event_id: 'evt_mode_live')).to be_empty
        end
      end

      context 'リクエストボディが不正なJSON の場合' do
        it '400 Bad Request を返す' do
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_raise(JSON::ParserError.new('invalid json'))

          post '/webhooks/stripe',
            params: 'invalid-json',
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:bad_request)
        end
      end

      context '有効な署名 + checkout.session.completed の場合' do
        it '200 OK を返す' do
          create(:user, email: customer_email, stripe_customer_id: 'cus_test_123')
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_completed)

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:ok)
        end

        it 'Paymentレコードを1件作成する' do
          user = create(:user, email: customer_email, stripe_customer_id: 'cus_test_123')
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_completed)

          expect do
            post '/webhooks/stripe',
              params: payload,
              headers: {
                'Content-Type' => 'application/json',
                'Stripe-Signature' => sig_header,
                'HOST' => 'backend'
              }
          end.to change(Payment, :count).by(1)

          payment = Payment.find_by!(stripe_checkout_session_id: 'cs_test_xxx')
          expect(payment.user_id).to eq(user.id)
          expect(payment.stripe_payment_intent_id).to eq('pi_test_123')
          expect(payment.amount).to eq(500)
          expect(payment.currency).to eq('jpy')
          expect(payment.status).to eq('paid')
        end
      end

      context 'checkout.session.completed に必須項目が欠けている場合' do
        let(:session_without_currency) do
          double(
            'StripeSession',
            id: 'cs_test_xxx',
            mode: 'payment',
            payment_intent: 'pi_test_123',
            amount_total: 500,
            currency: nil,
            payment_status: 'paid',
            client_reference_id: nil,
            customer: 'cus_test_123',
            customer_details: customer_details_double,
            customer_email: customer_email
          )
        end

        let(:event_data_without_currency) do
          double('StripeEventData', object: session_without_currency)
        end

        let(:stripe_event_missing_currency) do
          double(
            'StripeEvent',
            id: 'evt_test_missing_currency',
            type: 'checkout.session.completed',
            data: event_data_without_currency
          )
        end

        it '500 を返し、Payment も ProcessedWebhookEvent も残さない' do
          create(:user, email: customer_email, stripe_customer_id: 'cus_test_123')
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_missing_currency)

          expect do
            post '/webhooks/stripe',
              params: payload,
              headers: {
                'Content-Type' => 'application/json',
                'Stripe-Signature' => sig_header,
                'HOST' => 'backend'
              }
          end.not_to change(Payment, :count)

          expect(response).to have_http_status(:internal_server_error)
          expect(ProcessedWebhookEvent.where(stripe_event_id: 'evt_test_missing_currency')).to be_empty
        end
      end

      context '同じ event.id を2回受信した場合' do
        it '2回目は処理をスキップしつつ 200 OK を返し、記録は1件のまま' do
          create(:user, email: customer_email, stripe_customer_id: 'cus_test_123')
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_completed)

          expect do
            post '/webhooks/stripe',
              params: payload,
              headers: {
                'Content-Type' => 'application/json',
                'Stripe-Signature' => sig_header,
                'HOST' => 'backend'
              }
            expect(response).to have_http_status(:ok)

            post '/webhooks/stripe',
              params: payload,
              headers: {
                'Content-Type' => 'application/json',
                'Stripe-Signature' => sig_header,
                'HOST' => 'backend'
              }
            expect(response).to have_http_status(:ok)
          end.to change(ProcessedWebhookEvent, :count).by(1)
            .and change(Payment, :count).by(1)

          expect(ProcessedWebhookEvent.where(stripe_event_id: 'evt_test_duplicate').count).to eq(1)
          expect(Payment.where(stripe_checkout_session_id: 'cs_test_xxx').count).to eq(1)
        end
      end

      context 'subscription checkout の場合' do
        let(:subscription_session_double) do
          double(
            'StripeSubscriptionSession',
            id: 'cs_sub_test_xxx',
            mode: 'subscription',
            subscription: 'sub_test_123',
            customer: 'cus_test_123',
            client_reference_id: nil,
            customer_details: customer_details_double,
            customer_email: customer_email
          )
        end

        let(:subscription_event_data_double) do
          double('StripeEventData', object: subscription_session_double)
        end

        let(:stripe_subscription_event) do
          double(
            'StripeEvent',
            id: 'evt_subscription_started',
            type: 'checkout.session.completed',
            data: subscription_event_data_double
          )
        end

        it 'Subscription を作成し、ユーザーを premium にする' do
          user = create(:user, email: customer_email, stripe_customer_id: 'cus_test_123')
          allow(Stripe::Webhook).to receive(:construct_event).and_return(stripe_subscription_event)

          expect do
            post '/webhooks/stripe',
              params: payload,
              headers: {
                'Content-Type' => 'application/json',
                'Stripe-Signature' => sig_header,
                'HOST' => 'backend'
              }
          end.to change(Subscription, :count).by(1)

          expect(response).to have_http_status(:ok)
          expect(user.reload.premium).to be true
          expect(Subscription.find_by!(stripe_subscription_id: 'sub_test_123').status).to eq('active')
        end
      end

      context 'invoice.payment_succeeded の場合' do
        let(:period_end) { 1.month.from_now.to_i }
        let(:period_double) { double('StripePeriod', end: period_end) }
        let(:line_double) { double('StripeInvoiceLine', period: period_double) }
        let(:lines_double) { double('StripeLines', data: [line_double]) }
        let(:invoice_double) do
          double(
            'StripeInvoice',
            subscription: 'sub_test_renewal',
            customer: 'cus_test_123',
            lines: lines_double
          )
        end
        let(:invoice_event_data_double) { double('StripeEventData', object: invoice_double) }
        let(:invoice_event) do
          double(
            'StripeEvent',
            id: 'evt_invoice_paid',
            type: 'invoice.payment_succeeded',
            data: invoice_event_data_double
          )
        end

        it 'subscription を active に保ち、premium を維持する' do
          user = create(:user, stripe_customer_id: 'cus_test_123', premium: false)
          subscription = create(
            :subscription,
            user: user,
            stripe_subscription_id: 'sub_test_renewal',
            stripe_customer_id: 'cus_test_123',
            status: 'past_due',
            current_period_end: nil
          )
          allow(Stripe::Webhook).to receive(:construct_event).and_return(invoice_event)

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:ok)
          expect(subscription.reload.status).to eq('active')
          expect(subscription.current_period_end.to_i).to eq(period_end)
          expect(user.reload.premium).to be true
        end

        it 'subscription が未作成でも customer から user を解決して作成する' do
          user = create(:user, stripe_customer_id: 'cus_test_123', premium: false)
          allow(Stripe::Webhook).to receive(:construct_event).and_return(invoice_event)

          expect do
            post '/webhooks/stripe',
              params: payload,
              headers: {
                'Content-Type' => 'application/json',
                'Stripe-Signature' => sig_header,
                'HOST' => 'backend'
              }
          end.to change(Subscription, :count).by(1)

          subscription = Subscription.find_by!(stripe_subscription_id: 'sub_test_renewal')
          expect(response).to have_http_status(:ok)
          expect(subscription.user_id).to eq(user.id)
          expect(subscription.status).to eq('active')
          expect(subscription.current_period_end.to_i).to eq(period_end)
          expect(user.reload.premium).to be true
        end
      end

      context 'customer.subscription.deleted の場合' do
        let(:subscription_object_double) do
          double(
            'StripeSubscription',
            id: 'sub_test_cancelled',
            status: 'canceled',
            current_period_end: nil
          )
        end
        let(:subscription_deleted_event_data_double) do
          double('StripeEventData', object: subscription_object_double)
        end
        let(:subscription_deleted_event) do
          double(
            'StripeEvent',
            id: 'evt_subscription_deleted',
            type: 'customer.subscription.deleted',
            data: subscription_deleted_event_data_double
          )
        end

        it 'subscription を canceled にし、premium を外す' do
          user = create(:user, premium: true)
          subscription = create(
            :subscription,
            user: user,
            stripe_subscription_id: 'sub_test_cancelled',
            stripe_customer_id: 'cus_cancel_123',
            status: 'active'
          )
          allow(Stripe::Webhook).to receive(:construct_event).and_return(subscription_deleted_event)

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:ok)
          expect(subscription.reload.status).to eq('canceled')
          expect(user.reload.premium).to be false
        end

        it '他に有効な subscription が残っている場合は premium を維持する' do
          user = create(:user, premium: true)
          canceled_subscription = create(
            :subscription,
            user: user,
            stripe_subscription_id: 'sub_test_cancelled',
            stripe_customer_id: 'cus_cancel_123',
            status: 'active'
          )
          create(
            :subscription,
            user: user,
            stripe_subscription_id: 'sub_test_still_active',
            stripe_customer_id: 'cus_cancel_123',
            status: 'active'
          )
          allow(Stripe::Webhook).to receive(:construct_event).and_return(subscription_deleted_event)

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:ok)
          expect(canceled_subscription.reload.status).to eq('canceled')
          expect(user.reload.premium).to be true
        end

        context '退会のあとで届いた場合（購読の行もユーザーも無い）' do
          let(:subscription_object_double) do
            double(
              'StripeSubscription',
              id: 'sub_test_cancelled',
              customer: 'cus_withdrawn_123',
              status: 'canceled',
              current_period_end: nil
            )
          end

          def post_deleted_event
            post '/webhooks/stripe',
              params: payload,
              headers: {
                'Content-Type' => 'application/json',
                'Stripe-Signature' => sig_header,
                'HOST' => 'backend'
              }
          end

          before do
            allow(Stripe::Webhook).to receive(:construct_event).and_return(subscription_deleted_event)
          end

          it '200 を返して処理済みにし、行は作らない（Stripe に再送させない）' do
            expect { post_deleted_event }.to change(ProcessedWebhookEvent, :count).by(1)

            expect(response).to have_http_status(:ok)
            expect(Subscription.where(stripe_subscription_id: 'sub_test_cancelled')).to be_empty
          end

          it '退会の流れ（Stripe の解約 → User 削除）のあとに届いても 200' do
            user = create(:user, premium: true, stripe_customer_id: 'cus_withdrawn_123')
            create(
              :subscription,
              user: user,
              stripe_subscription_id: 'sub_test_cancelled',
              stripe_customer_id: 'cus_withdrawn_123',
              status: 'active'
            )
            allow(Stripe::Subscription).to receive(:cancel)
            # 退会時に顧客IDから Checkout・購読の一覧も見る版（#661）でも、外部 API を呼ばずに通るようにする。
            empty_stripe_list = Stripe::ListObject.construct_from(object: 'list', data: [], has_more: false)
            allow(Stripe::Checkout::Session).to receive(:list).and_return(empty_stripe_list)
            allow(Stripe::Subscription).to receive(:list).and_return(empty_stripe_list)
            SubscriptionCanceler.new(user).call
            user.destroy!

            post_deleted_event

            expect(Stripe::Subscription).to have_received(:cancel).with('sub_test_cancelled')
            expect(response).to have_http_status(:ok)
            expect(Subscription.count).to eq(0)
          end

          it '行が無くても、その顧客のユーザーがいれば今までどおり canceled で同期する' do
            user = create(:user, premium: true, stripe_customer_id: 'cus_withdrawn_123')

            post_deleted_event

            expect(response).to have_http_status(:ok)
            expect(Subscription.find_by!(stripe_subscription_id: 'sub_test_cancelled').status).to eq('canceled')
            expect(user.reload.premium).to be false
          end
        end
      end

      context '同じ stripe_checkout_session_id を2回受信した場合' do
        let(:stripe_event_completed_second) do
          double(
            'StripeEvent',
            id: 'evt_test_duplicate_second',
            type: 'checkout.session.completed',
            data: event_data_double
          )
        end

        it 'Paymentは重複作成されず 1件のまま' do
          create(:user, email: customer_email, stripe_customer_id: 'cus_test_123')
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_completed, stripe_event_completed_second)

          expect do
            2.times do
              post '/webhooks/stripe',
                params: payload,
                headers: {
                  'Content-Type' => 'application/json',
                  'Stripe-Signature' => sig_header,
                  'HOST' => 'backend'
                }
              expect(response).to have_http_status(:ok)
            end
          end.to change(Payment, :count).by(1)

          expect(Payment.where(stripe_checkout_session_id: 'cs_test_xxx').count).to eq(1)
        end
      end

      context 'ユーザーが見つからない場合' do
        it '処理完了にせず、同じイベントの再送時に復旧する' do
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_completed)

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:internal_server_error)
          expect(Payment.where(stripe_checkout_session_id: 'cs_test_xxx')).to be_empty
          expect(ProcessedWebhookEvent.where(stripe_event_id: 'evt_test_duplicate')).to be_empty

          user = create(:user, email: customer_email, stripe_customer_id: 'cus_test_123')

          expect do
            post '/webhooks/stripe',
              params: payload,
              headers: {
                'Content-Type' => 'application/json',
                'Stripe-Signature' => sig_header,
                'HOST' => 'backend'
              }
          end.to change(Payment, :count).by(1)

          expect(response).to have_http_status(:ok)
          expect(Payment.find_by!(stripe_checkout_session_id: 'cs_test_xxx').user_id).to eq(user.id)
          expect(ProcessedWebhookEvent.where(stripe_event_id: 'evt_test_duplicate').count).to eq(1)
        end
      end

      context '業務更新中に例外が発生した場合' do
        let(:subscription_session) do
          double(
            'StripeSubscriptionSession',
            id: 'cs_rollback_test',
            mode: 'subscription',
            subscription: 'sub_rollback_test',
            customer: 'cus_test_123',
            client_reference_id: nil,
            customer_details: customer_details_double,
            customer_email: customer_email
          )
        end
        let(:rollback_event) do
          double(
            'StripeEvent',
            id: 'evt_rollback_test',
            type: 'checkout.session.completed',
            data: double('StripeEventData', object: subscription_session)
          )
        end

        it '業務更新と処理完了マーカーを両方ロールバックする' do
          create(:user, email: customer_email, stripe_customer_id: 'cus_test_123', premium: false)
          allow(Stripe::Webhook).to receive(:construct_event).and_return(rollback_event)
          allow_any_instance_of(User).to receive(:update!)
            .and_raise(ActiveRecord::StatementInvalid, 'simulated update failure')

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:internal_server_error)
          expect(Subscription.where(stripe_subscription_id: 'sub_rollback_test')).to be_empty
          expect(ProcessedWebhookEvent.where(stripe_event_id: 'evt_rollback_test')).to be_empty
        end
      end

      context '有効な署名 + 未対応イベントの場合' do
        it '200 OK を返す（無害に受理）' do
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_other)

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:ok)
        end
      end

      context 'checkout.session.completed (mode=subscription) の場合' do
        let(:subscription_session_double) do
          double(
            'StripeSubscriptionSession',
            id: 'cs_sub_test_xxx',
            mode: 'subscription',
            subscription: 'sub_test_123',
            client_reference_id: nil,
            customer: 'cus_test_123',
            customer_details: customer_details_double,
            customer_email: customer_email
          )
        end

        let(:subscription_event_data) do
          double('StripeEventData', object: subscription_session_double)
        end

        let(:stripe_event_subscription_completed) do
          double(
            'StripeEvent',
            id: 'evt_sub_completed',
            type: 'checkout.session.completed',
            data: subscription_event_data
          )
        end

        it '200 OK を返す' do
          create(:user, email: customer_email, stripe_customer_id: 'cus_test_123')
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_subscription_completed)

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:ok)
        end

        it 'Subscription レコードを作成し、users.premium が true になる' do
          user = create(:user, email: customer_email, stripe_customer_id: 'cus_test_123', premium: false)
          checkout_attempt = create(
            :checkout_attempt,
            user: user,
            stripe_customer_id: 'cus_test_123',
            stripe_checkout_session_id: 'cs_sub_test_xxx',
            status: 'open'
          )
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_subscription_completed)

          expect do
            post '/webhooks/stripe',
              params: payload,
              headers: {
                'Content-Type' => 'application/json',
                'Stripe-Signature' => sig_header,
                'HOST' => 'backend'
              }
          end.to change(Subscription, :count).by(1)

          subscription = Subscription.find_by!(stripe_subscription_id: 'sub_test_123')
          expect(subscription.user_id).to eq(user.id)
          expect(subscription.status).to eq('active')
          expect(user.reload.premium).to be true
          expect(checkout_attempt.reload.status).to eq('completed')
        end

        it '同じeventを重複受信してもcompletedのまま冪等である' do
          user = create(:user, email: customer_email, stripe_customer_id: 'cus_test_123', premium: false)
          checkout_attempt = create(
            :checkout_attempt,
            user: user,
            stripe_customer_id: 'cus_test_123',
            stripe_checkout_session_id: 'cs_sub_test_xxx',
            status: 'open'
          )
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_subscription_completed)

          2.times do
            post '/webhooks/stripe',
              params: payload,
              headers: {
                'Content-Type' => 'application/json',
                'Stripe-Signature' => sig_header,
                'HOST' => 'backend'
              }
            expect(response).to have_http_status(:ok)
          end

          expect(checkout_attempt.reload.status).to eq('completed')
          expect(Subscription.where(stripe_subscription_id: 'sub_test_123').count).to eq(1)
        end

        it '対応attemptが存在しなくてもsubscription処理を完了する' do
          user = create(:user, email: customer_email, stripe_customer_id: 'cus_test_123', premium: false)
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_subscription_completed)

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:ok)
          expect(user.reload.premium).to be true
          expect(user.checkout_attempts).to be_empty
        end

        it '同じ stripe_subscription_id を2回受信しても Subscription は1件のまま' do
          create(:user, email: customer_email, stripe_customer_id: 'cus_test_123')

          second_event = double(
            'StripeEvent',
            id: 'evt_sub_completed_2',
            type: 'checkout.session.completed',
            data: subscription_event_data
          )

          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_subscription_completed, second_event)

          expect do
            2.times do
              post '/webhooks/stripe',
                params: payload,
                headers: {
                  'Content-Type' => 'application/json',
                  'Stripe-Signature' => sig_header,
                  'HOST' => 'backend'
                }
            end
          end.to change(Subscription, :count).by(1)
        end

        # 実スレッドでの競合再現はGVL・ローカルDBの高速な往復でウィンドウが狭すぎて
        # 安定的に踏めないため（spec/services/auth_service_spec.rb と同じ判断）、
        # find_by が「未作成」を返した直後に別イベントが先に作成済みにする状況を
        # 確定的に作り出し、一意制約違反時の再試行が機能することを直接検証する。
        it '一意制約違反（別イベントが先に作成済み）を検知して再試行し、Subscriptionを1件に保つ' do
          user = create(:user, email: customer_email, stripe_customer_id: 'cus_test_123')
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_subscription_completed)

          call_count = 0
          allow(Subscription).to receive(:find_by)
            .with({ stripe_subscription_id: 'sub_test_123' })
            .and_wrap_original do |original, *args|
              call_count += 1
              if call_count == 1
                Subscription.create!(
                  stripe_subscription_id: 'sub_test_123',
                  user: user,
                  stripe_customer_id: 'cus_test_123',
                  status: 'past_due'
                )
                nil
              else
                original.call(*args)
              end
            end

          expect do
            post '/webhooks/stripe',
              params: payload,
              headers: {
                'Content-Type' => 'application/json',
                'Stripe-Signature' => sig_header,
                'HOST' => 'backend'
              }
          end.to change(Subscription, :count).by(1)

          expect(response).to have_http_status(:ok)
          subscription = Subscription.find_by!(stripe_subscription_id: 'sub_test_123')
          expect(subscription.status).to eq('active')
          expect(user.reload.premium).to be true
        end

        # Codex #490 P2指摘の回帰防止テスト。
        # 上のテストは Subscription.find_by の直前に横入りする形で「先着」レコードを
        # 作成しているため、Railsのuniquenessバリデーション（事前SELECT）がそれを検出し、
        # ActiveRecord::RecordInvalid になる（DBの一意制約までは到達しない）。
        # しかし実際の同時webhookレースでは、両者のバリデーションSELECTが
        # どちらも「衝突なし」と判定した後にINSERTが競合するため、
        # 検証すべきは ActiveRecord::RecordNotUnique（真のDB一意制約違反）である。
        # ここではuniquenessバリデーションを無効化し、その状況を確定的に再現したうえで、
        # StripeWebhookEventProcessorが開く外側トランザクションがabortせず、
        # 再試行のfind_byがPG::InFailedSqlTransactionにならないことをDB-backedで検証する。
        it '真のDB一意制約違反（RecordNotUnique）が発生しても外側トランザクションを壊さず再試行できる' do
          stripe_subscription_id = 'sub_savepoint_test_123'
          user = create(:user, stripe_customer_id: 'cus_savepoint_test')
          controller = WebhooksController.new

          allow_any_instance_of(ActiveRecord::Validations::UniquenessValidator)
            .to receive(:validate_each)

          call_count = 0
          allow(Subscription).to receive(:find_by)
            .with({ stripe_subscription_id: stripe_subscription_id })
            .and_wrap_original do |original, *args|
              call_count += 1
              if call_count == 1
                Subscription.create!(
                  stripe_subscription_id: stripe_subscription_id,
                  user: user,
                  stripe_customer_id: 'cus_savepoint_test',
                  status: 'past_due'
                )
                nil
              else
                original.call(*args)
              end
            end

          ApplicationRecord.transaction(requires_new: true) do
            subscription, resolved_user = controller.send(
              :upsert_subscription_with_retry!,
              stripe_subscription_id
            ) do |sub|
              sub.assign_attributes(user: user, stripe_customer_id: 'cus_savepoint_test', status: 'active')
              sub.save!
              [sub, user]
            end

            expect(subscription.status).to eq('active')
            expect(resolved_user).to eq(user)
            expect(Subscription.where(stripe_subscription_id: stripe_subscription_id).count).to eq(1)

            # 外側トランザクションがabortしていれば、ここで PG::InFailedSqlTransaction になる
            expect(Subscription.find_by(stripe_subscription_id: stripe_subscription_id)).to be_present
          end
        end
      end

      context 'invoice.payment_succeeded の場合' do
        let(:period_end) { 1_800_000_000 }
        let(:period_double) { double('StripePeriod', end: period_end) }
        let(:line_double) { double('StripeInvoiceLine', period: period_double) }
        let(:lines_double) { double('StripeLines', data: [line_double]) }
        let(:invoice_double) do
          double(
            'StripeInvoice',
            subscription: 'sub_test_123',
            customer: 'cus_test_123',
            lines: lines_double
          )
        end

        let(:invoice_event_data) { double('StripeEventData', object: invoice_double) }

        let(:stripe_event_invoice_paid) do
          double(
            'StripeEvent',
            id: 'evt_invoice_paid',
            type: 'invoice.payment_succeeded',
            data: invoice_event_data
          )
        end

        it '200 OK を返す' do
          create(:user, email: customer_email, stripe_customer_id: 'cus_test_123')
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_invoice_paid)

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:ok)
        end

        it '対応する Subscription の current_period_end を更新する' do
          user = create(:user, email: customer_email, stripe_customer_id: 'cus_test_123')
          subscription = create(:subscription, user: user, stripe_subscription_id: 'sub_test_123', stripe_customer_id: 'cus_test_123', status: 'active')

          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_invoice_paid)

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(subscription.reload.current_period_end.to_i).to eq(period_end)
        end
      end

      context 'customer.subscription.deleted の場合' do
        let(:stripe_sub_double) do
          double(
            'StripeSubscription',
            id: 'sub_test_123',
            customer: 'cus_test_123',
            status: 'canceled',
            current_period_end: nil
          )
        end

        let(:deletion_event_data) { double('StripeEventData', object: stripe_sub_double) }

        let(:stripe_event_sub_deleted) do
          double(
            'StripeEvent',
            id: 'evt_sub_deleted',
            type: 'customer.subscription.deleted',
            data: deletion_event_data
          )
        end

        it '200 OK を返す' do
          user = create(:user, email: customer_email, stripe_customer_id: 'cus_test_123', premium: true)
          create(
            :subscription,
            user: user,
            stripe_subscription_id: 'sub_test_123',
            stripe_customer_id: 'cus_test_123',
            status: 'active'
          )
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_sub_deleted)

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:ok)
        end

        it 'Subscription.status が canceled になり users.premium が false になる' do
          user = create(:user, email: customer_email, stripe_customer_id: 'cus_test_123', premium: true)
          subscription = create(:subscription, user: user, stripe_subscription_id: 'sub_test_123', stripe_customer_id: 'cus_test_123', status: 'active')

          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(stripe_event_sub_deleted)

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(subscription.reload.status).to eq('canceled')
          expect(user.reload.premium).to be false
        end

        it '他に有効な subscription があれば premium を維持する' do
          user = create(:user, email: customer_email, stripe_customer_id: 'cus_test_123', premium: true)
          create(
            :subscription,
            user: user,
            stripe_subscription_id: 'sub_test_other_active',
            stripe_customer_id: 'cus_test_123',
            status: 'past_due'
          )
          canceled_subscription = create(
            :subscription,
            user: user,
            stripe_subscription_id: 'sub_test_123',
            stripe_customer_id: 'cus_test_123',
            status: 'active'
          )
          allow(Stripe::Webhook).to receive(:construct_event).and_return(stripe_event_sub_deleted)

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:ok)
          expect(canceled_subscription.reload.status).to eq('canceled')
          expect(user.reload.premium).to be true
        end
      end

      context 'customer.subscription.deleted が checkout.session.completed より先に届く場合' do
        let(:out_of_order_subscription) do
          double(
            'StripeSubscription',
            id: 'sub_out_of_order',
            customer: 'cus_out_of_order',
            status: 'canceled',
            current_period_end: nil
          )
        end
        let(:deleted_first_event) do
          double(
            'StripeEvent',
            id: 'evt_deleted_first',
            type: 'customer.subscription.deleted',
            data: double('StripeEventData', object: out_of_order_subscription)
          )
        end
        let(:late_checkout_session) do
          double(
            'StripeSubscriptionSession',
            id: 'cs_out_of_order',
            mode: 'subscription',
            subscription: 'sub_out_of_order',
            customer: 'cus_out_of_order',
            client_reference_id: nil,
            customer_details: customer_details_double,
            customer_email: customer_email
          )
        end
        let(:late_checkout_event) do
          double(
            'StripeEvent',
            id: 'evt_checkout_late',
            type: 'checkout.session.completed',
            data: double('StripeEventData', object: late_checkout_session)
          )
        end

        it 'Stripeの最新状態を同期し、最終的にpremium=falseを維持する' do
          user = create(
            :user,
            email: customer_email,
            stripe_customer_id: 'cus_out_of_order',
            premium: true
          )
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(deleted_first_event, late_checkout_event)
          allow(Stripe::Subscription).to receive(:retrieve)
            .with('sub_out_of_order')
            .and_return(out_of_order_subscription)

          2.times do
            post '/webhooks/stripe',
              params: payload,
              headers: {
                'Content-Type' => 'application/json',
                'Stripe-Signature' => sig_header,
                'HOST' => 'backend'
              }
            expect(response).to have_http_status(:ok)
          end

          subscription = Subscription.find_by!(stripe_subscription_id: 'sub_out_of_order')
          expect(subscription.status).to eq('canceled')
          expect(user.reload.premium).to be false
          expect(ProcessedWebhookEvent.where(stripe_event_id: %w[evt_deleted_first evt_checkout_late]).count).to eq(2)
        end
      end

      context '削除イベントのUserとSubscriptionが未解決の場合' do
        let(:unresolved_deleted_subscription) do
          double(
            'StripeSubscription',
            id: 'sub_unresolved_deleted',
            customer: 'cus_unresolved_deleted',
            status: 'canceled',
            current_period_end: nil
          )
        end
        let(:unresolved_deleted_event) do
          double(
            'StripeEvent',
            id: 'evt_unresolved_deleted',
            type: 'customer.subscription.deleted',
            data: double('StripeEventData', object: unresolved_deleted_subscription)
          )
        end

        # Checkout を作るときに User#stripe_customer_id を先に保存する（CheckoutController#persist_customer_reference!）ので、
        # 購読の行もその顧客のユーザーも無いのは、退会で消えたか、このアプリの顧客ではない場合だけ。
        # 外す権限が無いので処理済みにして 200 を返す（500 だと Stripe が数日再送を続ける）。
        it '処理済みにして 200 を返し、行は作らない' do
          allow(Stripe::Webhook).to receive(:construct_event)
            .and_return(unresolved_deleted_event)

          post '/webhooks/stripe',
            params: payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => sig_header,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:ok)
          expect(Subscription.where(stripe_subscription_id: 'sub_unresolved_deleted')).to be_empty
          expect(ProcessedWebhookEvent.where(stripe_event_id: 'evt_unresolved_deleted').count).to eq(1)
        end
      end

      context '実際に署名したraw bodyの場合' do
        before do
          Rails.configuration.stripe[:mode] = 'test'
        end

        let(:signed_payload) do
          {
            id: 'evt_real_signature',
            object: 'event',
            livemode: false,
            type: 'payment_intent.created',
            data: {
              object: {
                id: 'pi_signature_test',
                object: 'payment_intent'
              }
            }
          }.to_json
        end

        it '未改変本文を受理し、署名後に改変した本文を拒否する' do
          signature = stripe_signature(signed_payload, webhook_secret)

          post '/webhooks/stripe',
            params: signed_payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => signature,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:ok)
          expect(ProcessedWebhookEvent.where(stripe_event_id: 'evt_real_signature').count).to eq(1)

          tampered_payload = signed_payload.sub('payment_intent.created', 'payment_intent.updated')
          post '/webhooks/stripe',
            params: tampered_payload,
            headers: {
              'Content-Type' => 'application/json',
              'Stripe-Signature' => signature,
              'HOST' => 'backend'
            }

          expect(response).to have_http_status(:bad_request)
          expect(ProcessedWebhookEvent.where(stripe_event_id: 'evt_real_signature').count).to eq(1)
        end
      end
    end
  end
end
