Rails.application.routes.draw do
  # 軽量ヘルスチェック（Docker HEALTHCHECK用）
  get "/health", to: proc { [200, {}, ["OK"]] }
  get "/health/live", to: "health#live"
  get "/health/ready", to: "health#ready"
  match "/", to: proc { [200, {}, ["OK"]] }, via: [:get, :head]
  
  # 詳細ヘルスチェック（監視ツール用）
  get "/health/detailed", to: "health#detailed_check"

  # 音声解析用エンドポイント
  post "/analyze_audio_dream", to: "audio_dreams#create"
  get "/audio_quota", to: "audio_dreams#quota" # 音声分析の残り回数

  resources :dreams, only: [:index, :show, :create, :update, :destroy] do
    member do
      post :analyze
      get :analysis
      post :generate_image
    end
    collection do
      post :preview_analysis
      get :my_dreams
      get :statuses # 一括ステータス取得用
      get :pending_ids # 分析待ちの夢の id だけ（画面の見守り用）
      get :image_quota    # 画像生成残数
      get :analysis_quota # 月次AI分析残数
      # /dreams/month/2023-05 のような形式でアクセス
      get 'month/:year_month', to: 'dreams#by_month_index', as: :by_month
      post 'month/:year_month/ai_summary', to: 'monthly_summaries#create'
    end
  end

  resources :dream_profiles, only: [:index, :create, :update] do
    member do
      patch :archive
      patch :restore
    end
  end

  resources :emotions, only: [:index]

  # ユーザー関連
  # DELETE /users/:id
  resources :users, only: [:destroy]

  # 認証関連
  scope '/auth' do
    post 'login', to: 'auth#login'
    post 'logout', to: 'auth#logout'
    post 'refresh', to: 'auth#refresh'
    get 'me', to: 'auth#me'
    patch 'me', to: 'auth#update_me'
    get 'verify', to: 'auth#verify'
    post 'register', to: 'users#create'
    post 'trial_login', to: 'trial_users#create'
    patch 'convert_trial', to: 'auth#convert_trial'
    post 'verify_email', to: 'auth#verify_email'
    post 'resend_verification', to: 'auth#resend_verification'
  end

  # Stripe決済関連
  post '/checkout', to: 'checkout#create'
  get '/checkout/session', to: 'checkout#show_session'
  post '/billing_portal', to: 'billing_portal#create'
  post '/webhooks/stripe', to: 'webhooks#stripe'  # Webhook（STRIPE_WEBHOOK_SECRET で署名を検証する）

  # パスワードリセット関連
  resources :password_resets, only: [:create, :update]

  # 開発環境専用: パスワードリセットトークン取得用エンドポイント（E2E用）
  if Rails.env.development? || (Rails.env.test? && ENV['ENABLE_DEV_ENDPOINTS'] == 'true')
    get '/dev/password_resets/token', to: 'password_resets#dev_token'
  end

  # trial_users#create は /auth/trial_login で提供済みのため、重複ルートは削除
end
