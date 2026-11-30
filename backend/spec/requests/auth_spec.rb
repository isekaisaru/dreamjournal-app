require 'rails_helper'

RSpec.describe 'Authentication API', type: :request do
  # FactoryBotを使用してテスト用のユーザーを作成
  let!(:user) { create(:user, email: 'test@example.com', username: 'testuser', password: 'password123') }
  
  let(:valid_credentials) do
    {
      # ハードコーディングを避け、letで定義したuserオブジェクトを利用
      email: user.email,
      password: 'password123'
    }
  end
  
  let(:invalid_credentials) do
    {
      email: user.email,
      password: 'wrongpassword'
    }
  end

  describe 'POST /auth/login' do
    context '正しい認証情報の場合' do
      it 'ログインが成功し、Cookieが設定される' do
        post '/auth/login', params: valid_credentials, as: :json, headers: { 'HOST' => 'backend' }
        
        # ステータスコード確認
        expect(response).to have_http_status(:ok)
        
        # レスポンスボディ確認
        # json_response ヘルパーを利用
        expect(json_response).to have_key('user')
        expect(json_response['user']['email']).to eq(user.email)
        expect(json_response['user']['username']).to eq(user.username)
        expect(json_response['user']['premium']).to be false
        
        # Cookie設定確認
        expect(response.cookies['access_token']).to be_present
        expect(response.cookies['refresh_token']).to be_present
        
        # JWT トークンの形式確認（base64でエンコードされたJWT）
        access_token = response.cookies['access_token']
        expect(access_token).to match(/\A[\w-]+\.[\w-]+\.[\w-]+\z/)
      end
    end

    context '間違った認証情報の場合' do
      it 'ログインが失敗し、Cookieが設定されない' do
        post '/auth/login', params: invalid_credentials, as: :json, headers: { 'HOST' => 'backend' }
        
        # ステータスコード確認
        expect(response).to have_http_status(:unauthorized)
        
        # レスポンスボディ確認
        # json_response ヘルパーを利用
        expect(json_response).to have_key('error')
        expect(json_response['error']).to be_present
        
        # Cookie設定されていないことを確認
        expect(response.cookies['access_token']).to be_blank
        expect(response.cookies['refresh_token']).to be_blank
      end
    end

    # 本番はブラウザ → Vercel（/proxy の rewrite）→ Render の順に通る。Render に届く時点で
    # X-Forwarded-For には途中の中継の IP が並び、Forwarded にはブラウザの IP だけが入る。
    # Rails 8.1 はこの2つの食い違いを「IP の偽装」とみなして例外にし、ログインが 500 になった。
    # （IP は文書用の予約アドレス。本物の利用者の IP は書かない）
    context 'Vercel と Render を経由して Forwarded と X-Forwarded-For が食い違う場合' do
      let(:proxied_headers) do
        {
          'HOST' => 'backend',
          'X-Forwarded-For' => '203.0.113.10,198.51.100.20, 192.0.2.30, 10.0.0.5',
          'Forwarded' => 'for=203.0.113.10;host=backend;proto=https'
        }
      end

      it 'IP の偽装とみなさずにログインできる' do
        post '/auth/login', params: valid_credentials, as: :json, headers: proxied_headers

        expect(response).to have_http_status(:ok)
        expect(response.cookies['access_token']).to be_present
        expect(response.cookies['refresh_token']).to be_present
      end
    end

    context 'メールアドレスが存在しない場合' do
      it 'ログインが失敗する' do
        post '/auth/login', params: {
          email: 'nonexistent@example.com',
          password: 'password123'
        }, as: :json, headers: { 'HOST' => 'backend' }
        
        expect(response).to have_http_status(:unauthorized)
        
        # json_response ヘルパーを利用
        expect(json_response).to have_key('error')
      end
    end
  end

  describe 'GET /auth/me' do
    context '認証済みユーザーの場合' do
      it 'ユーザー情報を返す' do
        # 認証ヘルパーを使用して、ログインとCookie設定を簡潔に
        authenticated_get('/auth/me', user)
        
        expect(response).to have_http_status(:ok)
        
        # レスポンスボディ確認
        # json_response ヘルパーを利用
        expect(json_response).to have_key('user')
        expect(json_response['user']['id']).to eq(user.id)
        expect(json_response['user']['email']).to eq(user.email)
        expect(json_response['user']['username']).to eq(user.username)
        expect(json_response['user']['premium']).to be false
        # trial判定に必要な項目が含まれる（通常ユーザーは trial_user=false）
        expect(json_response['user']['trial_user']).to be false
        expect(json_response['user']).to have_key('trial_analysis_count')
        expect(json_response['user']).to have_key('trial_audio_count')
      end
    end

    context 'トライアルユーザーの場合' do
      let!(:trial_user) { create(:user, trial_user: true) }

      it '古いトライアルのお知らせは、設定が無ければ nil（既定でオフ）' do
        authenticated_get('/auth/me', trial_user)

        expect(json_response['user']).to have_key('trial_migration_deadline')
        expect(json_response['user']['trial_migration_deadline']).to be_nil
      end

      it 'trial_user=true と各カウントを返す' do
        authenticated_get('/auth/me', trial_user)

        expect(response).to have_http_status(:ok)
        expect(json_response['user']['trial_user']).to be true
        expect(json_response['user']['trial_analysis_count']).to eq(0)
        expect(json_response['user']['trial_audio_count']).to eq(0)
      end
    end

    context '認証されていない場合' do
      it_behaves_like 'unauthorized request', :get, '/auth/me'
    end

    context '無効なトークンの場合' do
      it '401エラーを返す' do
        get '/auth/me', headers: { 'Cookie' => 'access_token=invalid.token.here', 'HOST' => 'backend' }
        
        expect(response).to have_http_status(:unauthorized)
        
        # json_response ヘルパーを利用
        expect(json_response).to have_key('error')
      end
    end
  end

  describe 'GET /auth/verify' do
    context '認証済みユーザーの場合' do
      it '認証情報を返す' do
        # 認証ヘルパーを使用
        authenticated_get('/auth/verify', user)
        
        expect(response).to have_http_status(:ok)
        
        # json_response ヘルパーを利用
        expect(json_response['authenticated']).to be true
        expect(json_response).to have_key('user')
        expect(json_response['user']['email']).to eq(user.email)
        expect(json_response['user']['premium']).to be false
      end
    end

    context '認証されていない場合' do
      it_behaves_like 'unauthorized request', :get, '/auth/verify'
    end
  end

  describe 'POST /auth/logout' do
    context '認証済みユーザーの場合' do
      it 'ログアウトが成功し、Cookieが削除される' do
        # 認証ヘルパーでログイン状態をセットアップ。メソッド名を修正。
        login_user(user)
        
        post '/auth/logout', as: :json, headers: { 'HOST' => 'backend' }
        
        expect(response).to have_http_status(:ok)
        
        # json_response ヘルパーを利用
        expect(json_response['message']).to include('ログアウト')

        # Cookieが実際に削除されたことを確認
        expect(response.cookies['access_token']).to be_blank
        expect(response.cookies['refresh_token']).to be_blank
      end
    end

    context '無効または失効済みのリフレッシュトークンの場合' do
      it 'Cookieを破棄して成功として扱う' do
        allow(AuthService).to receive(:revoke_session)
          .and_raise(AuthService::InvalidRefreshTokenError, 'invalid token')

        post '/auth/logout', as: :json,
             headers: { 'Cookie' => 'refresh_token=invalid-token', 'HOST' => 'backend' }

        expect(response).to have_http_status(:ok)
        expect(json_response['message']).to include('ログアウト')
        expect(response.cookies['access_token']).to be_blank
        expect(response.cookies['refresh_token']).to be_blank
      end
    end

    context 'リフレッシュトークンがない場合' do
      it 'Cookieを破棄して成功として扱う' do
        post '/auth/logout', as: :json, headers: { 'HOST' => 'backend' }

        expect(response).to have_http_status(:ok)
        expect(json_response['message']).to include('ログアウト')
        expect(response.cookies['access_token']).to be_blank
        expect(response.cookies['refresh_token']).to be_blank
      end
    end
  end

  describe 'POST /auth/register' do
    let(:valid_user_params) do
      {
        user: {
          username: 'newuser',
          email: 'newuser@example.com',
          password: 'password123',
          password_confirmation: 'password123'
        }
      }
    end

    context '有効なパラメータの場合' do
      it 'ユーザーを作成し、201 Createdを返す' do
        expect {
          post '/auth/register', params: valid_user_params, as: :json, headers: { 'HOST' => 'backend' }
        }.to change(User, :count).by(1)

        expect(response).to have_http_status(:created)
        expect(json_response['user']['email']).to eq('newuser@example.com')
        expect(json_response['user']['premium']).to be false
        expect(response.cookies['access_token']).to be_present
      end

      it '登録と同時に「自分」プロフィールが自動作成される' do
        expect {
          post '/auth/register', params: valid_user_params, as: :json, headers: { 'HOST' => 'backend' }
        }.to change(DreamProfile, :count).by(1)

        user = User.find_by(email: 'newuser@example.com')
        self_profile = user.dream_profiles.find_by(relationship: 'self')
        expect(self_profile).to be_present
        expect(self_profile.name).to eq('自分')
        expect(self_profile.active).to eq(true)
      end
    end

    context '無効なパラメータの場合' do
      let!(:existing_user) { create(:user, email: 'taken@example.com') }

      it '重複したメールアドレスの場合、422を返す' do
        duplicate_params = valid_user_params.deep_merge(user: { email: 'taken@example.com' })
        expect {
          post '/auth/register', params: duplicate_params, as: :json, headers: { 'HOST' => 'backend' }
        }.not_to change(User, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json_response['error']).to include('Email has already been taken')
      end

      it 'パスワードが短すぎる場合、422を返す' do
        short_password_params = valid_user_params.deep_merge(user: { password: 'abc1234', password_confirmation: 'abc1234' })
        expect {
          post '/auth/register', params: short_password_params, as: :json, headers: { 'HOST' => 'backend' }
        }.not_to change(User, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json_response['error']).to include('Password is too short (minimum is 8 characters)')
      end

      it 'パスワードに数字が含まれない場合、422を返す' do
        no_digit_params = valid_user_params.deep_merge(user: { password: 'abcdefgh', password_confirmation: 'abcdefgh' })
        expect {
          post '/auth/register', params: no_digit_params, as: :json, headers: { 'HOST' => 'backend' }
        }.not_to change(User, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json_response['error']).to include('Password')
      end

      it 'パスワードに英字が含まれない場合、422を返す' do
        no_letter_params = valid_user_params.deep_merge(user: { password: '12345678', password_confirmation: '12345678' })
        expect {
          post '/auth/register', params: no_letter_params, as: :json, headers: { 'HOST' => 'backend' }
        }.not_to change(User, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json_response['error']).to include('Password')
      end

      it '空白文字だけのパスワードの場合、422を返す' do
        whitespace_only_params = valid_user_params.deep_merge(user: { password: '        ', password_confirmation: '        ' })
        expect {
          post '/auth/register', params: whitespace_only_params, as: :json, headers: { 'HOST' => 'backend' }
        }.not_to change(User, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json_response['error']).to include('Password')
      end

      it 'パスワード確認が一致しない場合、422を返す' do
        mismatched_password_params = valid_user_params.deep_merge(user: { password_confirmation: 'wrong_confirmation' })
        expect {
          post '/auth/register', params: mismatched_password_params, as: :json, headers: { 'HOST' => 'backend' }
        }.not_to change(User, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json_response['error']).to include("Password confirmation doesn't match Password")
      end

      it 'パスワードが空の場合、422を返す' do
        # 他のテストと干渉しないように、新しいメールアドレスを使用
        missing_password_params = valid_user_params.deep_merge(user: { email: 'anothernewuser@example.com', password: '', password_confirmation: '' })
        expect {
          post '/auth/register', params: missing_password_params, as: :json, headers: { 'HOST' => 'backend' }
        }.not_to change(User, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json_response['error']).to include("Password can't be blank")
      end

      it 'ユーザー名が空の場合、422を返す' do
        missing_username_params = valid_user_params.deep_merge(user: { username: '' })
        expect {
          post '/auth/register', params: missing_username_params, as: :json, headers: { 'HOST' => 'backend' }
        }.not_to change(User, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json_response['error']).to include("Username can't be blank")
      end
    end
  end

  describe 'PATCH /auth/convert_trial トライアル→本登録 昇格' do
    let!(:trial_user) do
      create(:user, trial_user: true, email: 'trial@example.com', username: 'trialuser', password: 'password123')
    end
    let(:convert_params) do
      {
        user: {
          email: 'real@example.com',
          username: 'realuser',
          password: 'newpass123',
          password_confirmation: 'newpass123'
        }
      }
    end

    it 'トライアルユーザーを本登録に昇格でき、trial_user:false を返す' do
      authenticated_patch('/auth/convert_trial', trial_user, params: convert_params)

      expect(response).to have_http_status(:ok)
      expect(json_response['user']['trial_user']).to be false
      expect(json_response['user']['email']).to eq('real@example.com')
      expect(json_response['user']['username']).to eq('realuser')

      trial_user.reload
      expect(trial_user.trial_user?).to be false
      expect(trial_user.email).to eq('real@example.com')
      expect(trial_user.authenticate('newpass123')).to be_truthy
    end

    it '昇格時にセッションをローテーションする（旧セッションは失効・新セッションのみ有効）' do
      authenticated_patch('/auth/convert_trial', trial_user, params: convert_params)
      expect(response).to have_http_status(:ok)

      # 新しいセッションが1件だけ有効になっている
      # （authenticated_patch のログインで作られたセッションは昇格時に失効済み）
      expect(trial_user.reload.user_sessions.active.count).to eq(1)
    end

    it '昇格しても同じ user.id のまま夢・プロフィールが引き継がれる' do
      dream = create(:dream, user: trial_user)
      profile = create(:dream_profile, user: trial_user)

      authenticated_patch('/auth/convert_trial', trial_user, params: convert_params)
      expect(response).to have_http_status(:ok)

      expect(dream.reload.user_id).to eq(trial_user.id)
      expect(profile.reload.user_id).to eq(trial_user.id)
      expect(trial_user.reload.dreams).to include(dream)
      expect(trial_user.dream_profiles).to include(profile)
    end

    it 'メールアドレスが他ユーザーと重複する場合は422' do
      create(:user, email: 'taken@example.com', username: 'someoneelse')
      params = convert_params.deep_merge(user: { email: 'taken@example.com' })

      authenticated_patch('/auth/convert_trial', trial_user, params: params)

      expect(response).to have_http_status(:unprocessable_content)
      expect(trial_user.reload.trial_user?).to be true
    end

    it 'ユーザー名が他ユーザーと重複する場合は422' do
      create(:user, email: 'other@example.com', username: 'takenname')
      params = convert_params.deep_merge(user: { username: 'takenname' })

      authenticated_patch('/auth/convert_trial', trial_user, params: params)

      expect(response).to have_http_status(:unprocessable_content)
      expect(trial_user.reload.trial_user?).to be true
    end

    # 422のときに機械可読な field/code を返す契約。
    # 通常登録（POST /auth/register）と同じ形にそろえてあるので、
    # フロントは同じ変換処理で文言を出し分けられる。
    context '失敗理由（error_codes）' do
      it 'メールアドレス重複で email/taken を返す' do
        create(:user, email: 'taken@example.com', username: 'someoneelse')
        params = convert_params.deep_merge(user: { email: 'taken@example.com' })

        authenticated_patch('/auth/convert_trial', trial_user, params: params)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json_response['error_codes']).to include(
          { 'field' => 'email', 'code' => 'taken' }
        )
      end

      it 'ユーザー名重複で username/taken を返す' do
        create(:user, email: 'other@example.com', username: 'takenname')
        params = convert_params.deep_merge(user: { username: 'takenname' })

        authenticated_patch('/auth/convert_trial', trial_user, params: params)

        expect(json_response['error_codes']).to include(
          { 'field' => 'username', 'code' => 'taken' }
        )
      end

      it 'メールとユーザー名が両方重複していれば両方返す' do
        create(:user, email: 'taken@example.com', username: 'takenname')
        params = convert_params.deep_merge(
          user: { email: 'taken@example.com', username: 'takenname' }
        )

        authenticated_patch('/auth/convert_trial', trial_user, params: params)

        expect(json_response['error_codes']).to include(
          { 'field' => 'email', 'code' => 'taken' },
          { 'field' => 'username', 'code' => 'taken' }
        )
      end

      it 'パスワードに英数字が足りなければ password/invalid を返す' do
        params = convert_params.deep_merge(
          user: { password: 'abcdefgh', password_confirmation: 'abcdefgh' }
        )

        authenticated_patch('/auth/convert_trial', trial_user, params: params)

        expect(json_response['error_codes']).to include(
          { 'field' => 'password', 'code' => 'invalid' }
        )
      end

      it '失敗しても trial のままで、error_codes に入力値やパスワードを含めない' do
        create(:user, email: 'taken@example.com', username: 'someoneelse')
        params = convert_params.deep_merge(user: { email: 'taken@example.com' })

        authenticated_patch('/auth/convert_trial', trial_user, params: params)

        expect(trial_user.reload.trial_user?).to be true
        expect(response.body).not_to include('newpass123')
        expect(response.body).not_to include('taken@example.com')
        json_response['error_codes'].each do |entry|
          expect(entry.keys).to match_array(%w[field code])
        end
      end
    end

    it 'パスワードが弱い（英字のみ）場合は422' do
      params = convert_params.deep_merge(
        user: { password: 'abcdefgh', password_confirmation: 'abcdefgh' }
      )

      authenticated_patch('/auth/convert_trial', trial_user, params: params)

      expect(response).to have_http_status(:unprocessable_content)
      expect(trial_user.reload.trial_user?).to be true
    end

    it '本登録済みユーザーが叩くと422（ガード）' do
      registered = create(:user, trial_user: false, email: 'registered@example.com', username: 'registered')

      authenticated_patch('/auth/convert_trial', registered, params: convert_params)

      expect(response).to have_http_status(:unprocessable_content)
    end

    it '未認証の場合は401' do
      patch '/auth/convert_trial', params: convert_params, as: :json, headers: { 'HOST' => 'backend' }
      expect(response).to have_http_status(:unauthorized)
    end
  end
end
