require 'rails_helper'

RSpec.describe SubscriptionCanceler do
  let(:user) { create(:user) }

  # Stripe API の一覧レスポンスを本物の ListObject で組み立てる（has_more: false なので通信しない）
  def stripe_list(*items)
    Stripe::ListObject.construct_from(object: 'list', data: items, has_more: false, url: '/v1/test')
  end

  def stripe_sub(id, status)
    Stripe::StripeObject.construct_from(id: id, object: 'subscription', status: status)
  end

  def stripe_session(id, status)
    Stripe::StripeObject.construct_from(id: id, object: 'checkout.session', status: status)
  end

  # 既定では Stripe 側の一覧は空（DB の行だけを解約する従来ケース）
  before do
    allow(Stripe::Checkout::Session).to receive(:list).and_return(stripe_list)
    allow(Stripe::Subscription).to receive(:list).and_return(stripe_list)
  end

  describe '#call' do
    context 'active なサブスクがある場合' do
      it '正しい stripe_subscription_id で Stripe::Subscription.cancel を呼ぶ' do
        create(:subscription, user: user, stripe_subscription_id: 'sub_active_1', status: 'active')

        expect(Stripe::Subscription).to receive(:cancel).with('sub_active_1')

        described_class.new(user).call
      end
    end

    context 'past_due なサブスクがある場合' do
      it '解約する' do
        create(:subscription, user: user, stripe_subscription_id: 'sub_pastdue_1', status: 'past_due')

        expect(Stripe::Subscription).to receive(:cancel).with('sub_pastdue_1')

        described_class.new(user).call
      end
    end

    context 'canceled なサブスクのみの場合' do
      it 'Stripe を呼ばない（スキップ）' do
        create(:subscription, user: user, stripe_subscription_id: 'sub_canceled_1', status: 'canceled')

        expect(Stripe::Subscription).not_to receive(:cancel)

        described_class.new(user).call
      end
    end

    context '複数の active サブスクがある場合' do
      it '全件解約する' do
        create(:subscription, user: user, stripe_subscription_id: 'sub_multi_1', status: 'active')
        create(:subscription, user: user, stripe_subscription_id: 'sub_multi_2', status: 'past_due')

        expect(Stripe::Subscription).to receive(:cancel).with('sub_multi_1')
        expect(Stripe::Subscription).to receive(:cancel).with('sub_multi_2')

        described_class.new(user).call
      end
    end

    context 'Stripe 側に既に存在しない場合（resource_missing）' do
      it '成功扱いし、CancellationError を raise しない' do
        create(:subscription, user: user, stripe_subscription_id: 'sub_gone_1', status: 'active')

        allow(Stripe::Subscription).to receive(:cancel).and_raise(
          Stripe::InvalidRequestError.new('No such subscription: sub_gone_1', 'subscription', code: 'resource_missing')
        )

        expect { described_class.new(user).call }.not_to raise_error
      end
    end

    context 'resource_missing 以外の InvalidRequestError の場合' do
      it 'CancellationError を raise する' do
        create(:subscription, user: user, stripe_subscription_id: 'sub_bad_1', status: 'active')

        allow(Stripe::Subscription).to receive(:cancel).and_raise(
          Stripe::InvalidRequestError.new('Invalid parameter', 'subscription', code: 'parameter_invalid')
        )

        expect { described_class.new(user).call }.to raise_error(SubscriptionCanceler::CancellationError)
      end
    end

    context 'ネットワーク障害（APIConnectionError）の場合' do
      it 'CancellationError を raise する' do
        create(:subscription, user: user, stripe_subscription_id: 'sub_net_1', status: 'active')

        allow(Stripe::Subscription).to receive(:cancel).and_raise(
          Stripe::APIConnectionError.new('connection failed')
        )

        expect { described_class.new(user).call }.to raise_error(SubscriptionCanceler::CancellationError)
      end
    end

    context 'サブスクが無い場合' do
      it 'Stripe を呼ばず正常に return する' do
        expect(Stripe::Subscription).not_to receive(:cancel)

        expect { described_class.new(user).call }.not_to raise_error
      end
    end

    context 'Webhook が遅れて Subscription 行がまだ無い場合（回帰テスト）' do
      before { user.update!(stripe_customer_id: 'cus_delayed_1') }

      it '顧客IDから Stripe 側の購読を見つけて解約する' do
        allow(Stripe::Subscription).to receive(:list)
          .with({ customer: 'cus_delayed_1', status: 'all', limit: 100 })
          .and_return(stripe_list(stripe_sub('sub_delayed_1', 'active')))

        expect(Stripe::Subscription).to receive(:cancel).with('sub_delayed_1')

        described_class.new(user).call
      end

      it 'trialing / past_due / unpaid / incomplete / paused も解約し、終了済みは呼ばない' do
        allow(Stripe::Subscription).to receive(:list).and_return(
          stripe_list(
            stripe_sub('sub_trialing', 'trialing'),
            stripe_sub('sub_past_due', 'past_due'),
            stripe_sub('sub_unpaid', 'unpaid'),
            stripe_sub('sub_incomplete', 'incomplete'),
            stripe_sub('sub_paused', 'paused'),
            stripe_sub('sub_canceled', 'canceled'),
            stripe_sub('sub_expired', 'incomplete_expired')
          )
        )

        %w[sub_trialing sub_past_due sub_unpaid sub_incomplete sub_paused].each do |id|
          expect(Stripe::Subscription).to receive(:cancel).with(id).ordered
        end
        expect(Stripe::Subscription).not_to receive(:cancel).with('sub_canceled')
        expect(Stripe::Subscription).not_to receive(:cancel).with('sub_expired')

        described_class.new(user).call
      end

      it 'Stripe の一覧取得に失敗したら CancellationError（削除を中断させる）' do
        allow(Stripe::Subscription).to receive(:list).and_raise(Stripe::APIConnectionError.new('connection failed'))

        expect { described_class.new(user).call }.to raise_error(SubscriptionCanceler::CancellationError)
      end

      it '顧客自体が Stripe に無い（resource_missing）ならスキップして成功する' do
        missing = Stripe::InvalidRequestError.new('No such customer', 'customer', code: 'resource_missing')
        allow(Stripe::Checkout::Session).to receive(:list).and_raise(missing)
        allow(Stripe::Subscription).to receive(:list).and_raise(missing)

        expect(Stripe::Subscription).not_to receive(:cancel)
        expect { described_class.new(user).call }.not_to raise_error
      end
    end

    context '顧客IDが checkout_attempt にだけ残っている場合' do
      it 'その顧客IDでも Stripe 側の購読を探して解約する' do
        create(:checkout_attempt, user: user, stripe_customer_id: 'cus_attempt_only', status: 'open')
        allow(Stripe::Subscription).to receive(:list)
          .with({ customer: 'cus_attempt_only', status: 'all', limit: 100 })
          .and_return(stripe_list(stripe_sub('sub_attempt_1', 'active')))

        expect(Stripe::Subscription).to receive(:cancel).with('sub_attempt_1')

        described_class.new(user).call
      end
    end

    context 'DB の行と Stripe の一覧に同じ購読がある場合' do
      it '解約は1回だけ' do
        user.update!(stripe_customer_id: 'cus_same_1')
        create(:subscription, user: user, stripe_subscription_id: 'sub_same_1', stripe_customer_id: 'cus_same_1', status: 'active')
        allow(Stripe::Subscription).to receive(:list).and_return(stripe_list(stripe_sub('sub_same_1', 'active')))

        expect(Stripe::Subscription).to receive(:cancel).with('sub_same_1').once

        described_class.new(user).call
      end
    end

    context '開いたままの Checkout Session がある場合' do
      before { user.update!(stripe_customer_id: 'cus_open_1') }

      it 'Session を expire してから購読の一覧を見る' do
        allow(Stripe::Checkout::Session).to receive(:list)
          .with({ customer: 'cus_open_1', status: 'open', limit: 100 })
          .and_return(stripe_list(stripe_session('cs_open_1', 'open')))

        expect(Stripe::Checkout::Session).to receive(:expire).with('cs_open_1').ordered
        expect(Stripe::Subscription).to receive(:list).ordered.and_return(stripe_list)

        described_class.new(user).call
      end

      it 'expire の直前に完了していたら成功扱いにし、できた購読を解約する' do
        allow(Stripe::Checkout::Session).to receive(:list).and_return(stripe_list(stripe_session('cs_race_1', 'open')))
        allow(Stripe::Checkout::Session).to receive(:expire)
          .and_raise(Stripe::InvalidRequestError.new('Session is not open', 'session', code: 'checkout_session_not_open'))
        allow(Stripe::Checkout::Session).to receive(:retrieve).with('cs_race_1').and_return(stripe_session('cs_race_1', 'complete'))
        allow(Stripe::Subscription).to receive(:list).and_return(stripe_list(stripe_sub('sub_race_1', 'active')))

        expect(Stripe::Subscription).to receive(:cancel).with('sub_race_1')

        expect { described_class.new(user).call }.not_to raise_error
      end

      it 'expire に失敗して Session がまだ開いているなら CancellationError' do
        allow(Stripe::Checkout::Session).to receive(:list).and_return(stripe_list(stripe_session('cs_stuck_1', 'open')))
        allow(Stripe::Checkout::Session).to receive(:expire)
          .and_raise(Stripe::InvalidRequestError.new('Unexpected', 'session', code: 'parameter_invalid'))
        allow(Stripe::Checkout::Session).to receive(:retrieve).and_return(stripe_session('cs_stuck_1', 'open'))

        expect { described_class.new(user).call }.to raise_error(SubscriptionCanceler::CancellationError)
      end

      it 'expire がネットワーク障害なら CancellationError' do
        allow(Stripe::Checkout::Session).to receive(:list).and_return(stripe_list(stripe_session('cs_net_1', 'open')))
        allow(Stripe::Checkout::Session).to receive(:expire).and_raise(Stripe::APIConnectionError.new('connection failed'))

        expect { described_class.new(user).call }.to raise_error(SubscriptionCanceler::CancellationError)
      end
    end

    context '顧客IDが無い（決済を始めたことが無い）場合' do
      it 'Stripe の一覧 API を呼ばない' do
        expect(Stripe::Checkout::Session).not_to receive(:list)
        expect(Stripe::Subscription).not_to receive(:list)

        described_class.new(user).call
      end
    end
  end
end
