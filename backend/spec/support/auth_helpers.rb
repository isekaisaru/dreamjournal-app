module AuthHelpers
  # Origin検証（ApplicationController#verify_request_origin!）は
  # spec/support/default_origin_header.rb が既定Originを補ってくれるため、ここでは何もしない。

  # ユーザーをログインさせてCookieトークンを取得する
  def login_user(user)
    # トライアルは通常ログインを拒否する（安全性監査 S1）。本番のトライアル利用者は
    # trial_login で受け取った Cookie のセッションで戻るので、テストでも
    # 同じ形（セッション1つ＋アクセストークン）を直接用意する。
    if user.trial_user?
      AuthService.create_session(user)
      return AuthService.encode_token(user.id)
    end

    post '/auth/login', params: { email: user.email, password: 'password123' }, as: :json, headers: { 'HOST' => 'backend' }

    expect(response).to have_http_status(:ok)
    response.cookies['access_token']
  end

  # 認証ヘッダーを生成する
  def auth_headers(user)
    token = login_user(user)
    { 'Cookie' => "access_token=#{token}", 'HOST' => 'backend' }
  end

  # 認証済みユーザーとしてAPIリクエストを送信する
  def authenticated_get(path, user, params: {})
    get path, params: params, headers: auth_headers(user)
  end

  def authenticated_post(path, user, params: {})
    post path, params: params, headers: auth_headers(user), as: :json
  end

  def authenticated_put(path, user, params: {})
    put path, params: params, headers: auth_headers(user), as: :json
  end

  def authenticated_patch(path, user, params: {})
    patch path, params: params, headers: auth_headers(user), as: :json
  end

  def authenticated_delete(path, user)
    delete path, headers: auth_headers(user)
  end
end