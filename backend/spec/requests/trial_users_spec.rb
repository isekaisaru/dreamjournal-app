require 'rails_helper'

RSpec.describe 'Trial Users API', type: :request do
  let(:host) { { 'HOST' => 'backend' } }

  # 以前の /trial 画面が送っていた値。いまはサーバーが無視する。
  let(:legacy_params) do
    {
      trial_user: {
        email: 'trial_example@example.com',
        username: 'trial_example',
        password: 'trial_password_123',
        password_confirmation: 'trial_password_123'
      }
    }
  end

  def created_trial_user
    User.find(json_response['user']['id'])
  end

  describe 'POST /auth/trial_login' do
    it 'トライアルユーザーを作成し、レスポンスに trial 判定項目を含む' do
      post '/auth/trial_login', as: :json, headers: host

      expect(response).to have_http_status(:created)

      user = json_response['user']
      expect(user['trial_user']).to be true
      expect(user['trial_analysis_count']).to eq(0)
      expect(user['trial_audio_count']).to eq(0)

      # Cookieが設定される（registered userと同じ authenticated user 扱い）
      expect(response.cookies['access_token']).to be_present
      expect(response.cookies['refresh_token']).to be_present
    end

    it 'self プロフィールが自動作成される' do
      post '/auth/trial_login', as: :json, headers: host

      expect(created_trial_user.dream_profiles.where(relationship: 'self').count).to eq(1)
    end

    it 'クライアントが送ったメール・パスワードは使わず、サーバーで発行する' do
      post '/auth/trial_login', params: legacy_params, as: :json, headers: host
      expect(response).to have_http_status(:created)

      user = created_trial_user
      expect(user.email).not_to eq('trial_example@example.com')
      expect(user.username).not_to eq('trial_example')
      expect(user.authenticate('trial_password_123')).to be false
      expect(User.find_by(email: 'trial_example@example.com')).to be_nil
    end

    it '作成に失敗しても、検証エラーの文面は返さない（固定文言）' do
      allow(AuthService).to receive(:create_trial_user)
        .and_raise(AuthService::RegistrationError.new('Email trial_zz@example.com has already been taken', []))

      post '/auth/trial_login', as: :json, headers: host

      expect(response).to have_http_status(:internal_server_error)
      expect(response.body).not_to include('trial_zz@example.com')
      expect(json_response['error']).to eq('トライアルユーザー作成処理に失敗しました')
    end

    it '発行したパスワードをレスポンスに含めない' do
      post '/auth/trial_login', as: :json, headers: host

      expect(response.body).not_to include('password')
      expect(json_response['user'].keys).not_to include('password_digest')
    end

    it '続けて作っても識別子が重ならない（時刻ではなくランダム値）' do
      ids = 2.times.map do
        post '/auth/trial_login', as: :json, headers: host
        expect(response).to have_http_status(:created)
        created_trial_user
      end

      expect(ids.map(&:email).uniq.size).to eq(2)
      expect(ids.map(&:username).uniq.size).to eq(2)
      expect(ids.map(&:email)).to all(match(/\Atrial_[0-9a-f]{32}@example\.com\z/))
    end
  end

  describe '通常ログイン（POST /auth/login）からトライアルに入れない' do
    it '新しいトライアルのメールで通常ログインすると 401（理由は通常の失敗と同じ文言）' do
      post '/auth/trial_login', as: :json, headers: host
      trial_email = created_trial_user.email

      # 新しいリクエストとして試す（Cookie を持たない攻撃者を想定）
      reset!
      post '/auth/login', params: { email: trial_email, password: 'trial_password_123' },
                          as: :json, headers: host

      expect(response).to have_http_status(:unauthorized)
      expect(json_response['error']).to eq('メールアドレスまたはパスワードが正しくありません')
      expect(response.cookies['access_token']).to be_nil
      expect(response.cookies['refresh_token']).to be_nil
    end

    it '修正前に作られた固定パスワードのトライアルにも、正しいパスワードで入れない' do
      legacy = create(:user, email: 'trial_1700000000000@example.com', username: 'trial_1700000000000',
                             password: 'trial_password_123', password_confirmation: 'trial_password_123',
                             trial_user: true)

      expect {
        post '/auth/login', params: { email: legacy.email, password: 'trial_password_123' },
                            as: :json, headers: host
      }.not_to change(UserSession, :count)

      expect(response).to have_http_status(:unauthorized)
      expect(json_response['error']).to eq('メールアドレスまたはパスワードが正しくありません')
    end

    it '本登録ユーザーは今までどおりログインできる' do
      create(:user, email: 'member@example.com', password: 'member_pass_1', password_confirmation: 'member_pass_1')

      post '/auth/login', params: { email: 'member@example.com', password: 'member_pass_1' },
                          as: :json, headers: host

      expect(response).to have_http_status(:ok)
      expect(response.cookies['access_token']).to be_present
    end
  end
end
