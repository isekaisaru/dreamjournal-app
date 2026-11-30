require 'jwt'

class AuthService
  class InvalidCredentialsError < StandardError; end
  class InvalidRefreshTokenError < StandardError; end

  # 登録・昇格の失敗。
  # message は既存互換の人間向け文字列、details は機械可読な field/code の配列。
  # フロントは details だけを見て文言を出し分ける（英語メッセージを解析させない）。
  class RegistrationError < StandardError
    attr_reader :details

    def initialize(message, details = [])
      super(message)
      @details = details
    end
  end

  # field / code に許可する形（英小文字始まり・英数字とアンダースコアのみ）。
  # バリデーションのtypeに任意の文字列が入っても、そのまま外へ出さないための安全弁。
  SAFE_ERROR_TOKEN = /\A[a-z][a-z0-9_]*\z/

  # user.errors から { "field" => ..., "code" => ... } の配列を作る。
  # ActiveModel の error.attribute / error.type をそのまま使うので、
  # 「Email has already been taken」のような英語メッセージを文字列解析しなくてよい。
  # 通常登録（register）とトライアル昇格（convert_trial）で共通に使う。
  # 入力値・パスワードは一切含めない。
  def self.validation_details(user)
    user.errors.filter_map do |error|
      field = error.attribute.to_s
      code  = error.type.to_s
      next unless field.match?(SAFE_ERROR_TOKEN) && code.match?(SAFE_ERROR_TOKEN)

      { 'field' => field, 'code' => code }
    end
  end

  # JWTシークレットキー
  # - 本番: 必須（未設定なら起動時に例外）
  # - 開発/テスト: フォールバックを用意してE2Eやローカル実行を安定化
  SECRET_KEY = ENV['JWT_SECRET_KEY'].presence || (
    (Rails.env.development? || Rails.env.test?) ? 'dev-test-secret-change-me' : nil
  )
  if SECRET_KEY.blank? && Rails.env.production?
    raise 'JWT_SECRET_KEY environment variable is not set for production.'
  end

  # ログイン処理
  # 多端末対応: 既存セッションは失効させず、新しいセッションを追加する
  def self.login(email, password, user_agent: nil, ip_address: nil)
    user = User.find_by(email: email.to_s.downcase)
    # トライアル（本登録前）のアカウントは、メール＋パスワードでは入れない。
    # 以前の /trial 画面は全員に同じ固定パスワードを送っていたため、
    # メールさえ推測できれば他人の夢が読めた（安全性監査 S1）。
    # 正規のトライアル利用者は Cookie のセッションで戻るので、この入口は使っていない。
    # 「トライアルだから拒否した」と区別できないよう、通常の失敗と同じ文言・同じ例外にする。
    if user && !user.trial_user? && user.authenticate(password)
      access_token = encode_token(user.id)
      refresh_token = create_session(user, user_agent: user_agent, ip_address: ip_address)
      # 🛡️ セキュア化：トークン本文は出力せず、成功の事実のみをログに残す
      Rails.logger.info "認証成功: ユーザーID=#{user.id} トークン生成完了"
      { access_token: access_token, refresh_token: refresh_token, user: user }
    else
      Rails.logger.warn "認証失敗"
      raise InvalidCredentialsError, 'メールアドレスまたはパスワードが正しくありません'
    end
  rescue ActiveRecord::RecordInvalid => e
    Rails.logger.error "ログイン成功後、セッション作成に失敗 error_class=#{e.class}"
    raise InvalidCredentialsError, "ログイン処理中にエラーが発生しました。"
  end

  # ユーザーを登録する
  def self.register(params, user_agent: nil, ip_address: nil)
    user = User.new(
      email: params[:email]&.downcase,
      username: params[:username],
      password: params[:password],
      password_confirmation: params[:password_confirmation]
    )
    if user.save
      access_token = encode_token(user.id)
      refresh_token = create_session(user, user_agent: user_agent, ip_address: ip_address)
      Rails.logger.info "新規登録ユーザーID: #{user.id} のセッションを作成しました。" if Rails.env.development?
      { access_token: access_token, refresh_token: refresh_token, user: user }
    else
      raise RegistrationError.new(user.errors.full_messages.join(", "), validation_details(user))
    end
  rescue ActiveRecord::RecordInvalid => e
    Rails.logger.error "ユーザー作成成功後、セッション作成に失敗 error_class=#{e.class}"
    raise RegistrationError, "ユーザー登録中にエラーが発生しました。"
  end

  # トライアルユーザーを作成する
  # 識別子（email / username）とパスワードは、すべてサーバーでランダムに発行する。
  # クライアントから送られた値は使わない（以前は画面が固定パスワードを送っていた）。
  # パスワードはどこにも返さず、ログにも残さない。本人も知らない値なので、
  # トライアル中に戻れる手段は Cookie のセッションだけになる。
  def self.create_trial_user(user_agent: nil, ip_address: nil)
    credentials = generate_trial_credentials
    user = User.new(
      email: credentials[:email],
      username: credentials[:username],
      password: credentials[:password],
      password_confirmation: credentials[:password],
      trial_user: true
    )
    if user.save
      access_token = encode_token(user.id)
      refresh_token = create_session(user, user_agent: user_agent, ip_address: ip_address)
      Rails.logger.info "トライアルユーザーID: #{user.id} のセッションを作成しました。" if Rails.env.development?
      { access_token: access_token, refresh_token: refresh_token, user: user }
    else
      # 中身（自動発行した値）はエラー文に含めない
      raise RegistrationError, "トライアルユーザー登録中にエラーが発生しました。"
    end
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique => e
    Rails.logger.error "トライアルユーザー作成に失敗 error_class=#{e.class}"
    raise RegistrationError, "トライアルユーザー登録中にエラーが発生しました。"
  end

  # トライアル用の識別子と秘密値をランダムに作る。
  # - id: 128bit のランダム値。時刻を使わないので推測できない
  # - password: 256bit 相当のランダム値。User のパスワード規則（英字と数字を含む）を
  #   必ず満たすよう、固定の英字と数字を1文字ずつ足す（強さはランダム部分で担保）
  # - メールの末尾は従来どおり予約ドメイン example.com（RFC 2606）。実在の宛先に届かない
  TRIAL_EMAIL_DOMAIN = "example.com".freeze

  def self.generate_trial_credentials
    id = SecureRandom.hex(16)
    {
      email: "trial_#{id}@#{TRIAL_EMAIL_DOMAIN}",
      username: "trial_#{id}",
      password: "#{SecureRandom.urlsafe_base64(32)}a1"
    }
  end

  # トライアルユーザーを本登録ユーザーへ昇格する
  # 同じ User レコードの認証情報を更新し trial_user を外すだけなので、
  # 夢・プロフィール（user_id 紐づき）はそのまま引き継がれる。
  # セキュリティ: 昇格（権限変化）時は全セッションを失効させてから
  # 新しいセッションを発行し、旧トライアル時に漏れていた可能性のある
  # トークンをすべて無効化する。
  def self.convert_trial(user, params, user_agent: nil, ip_address: nil)
    raise RegistrationError, "すでに本登録済みのアカウントです。" unless user.trial_user?

    user.email = params[:email]&.downcase
    user.username = params[:username]
    user.password = params[:password]
    user.password_confirmation = params[:password_confirmation]
    user.trial_user = false
    # 昇格時は常に未確認へ戻す（emailを変更しない場合も含む）。
    # 既存トライアルユーザーはmigrationでgrandfatherされ email_verified_at が
    # 埋まっているため、email_changed? 判定だと「昇格前と同じメールのまま
    # 昇格」したケースで未確認化されずcheckoutの検証ゲートをすり抜けてしまう
    # （Codexレビュー指摘・#415）。トライアルのメールは一度も実際に検証されて
    # いないので、昇格＝実メールとして使い始めるタイミングで必ず再検証させる。
    user.email_verified_at = nil

    if user.save
      revoke_all_sessions(user)
      access_token = encode_token(user.id)
      refresh_token = create_session(user, user_agent: user_agent, ip_address: ip_address)
      Rails.logger.info "ユーザーID: #{user.id} をトライアルから本登録へ昇格しました。" if Rails.env.development?
      { access_token: access_token, refresh_token: refresh_token, user: user }
    else
      raise RegistrationError.new(user.errors.full_messages.join(", "), validation_details(user))
    end
  end

  # JWTトークンを生成する
  def self.encode_token(user_id)
    raise ArgumentError, "User ID is missing" if user_id.nil?

    payload = { user_id: user_id, exp: jwt_expiration_time }
    JWT.encode(payload, SECRET_KEY, 'HS256')
  end

  # トークンをデコードする
  def self.decode_token(token)
    return nil if token.nil?

    begin
      Rails.logger.info "トークンをデコードします。" if Rails.env.development?

      decoded_array = JWT.decode(token, SECRET_KEY, true, { algorithm: 'HS256' })
      decoded = decoded_array[0]

      unless decoded.is_a?(Hash) && decoded['user_id'].present?
        Rails.logger.warn "JWT のデコード結果が無効です"
        return nil
      end

      decoded
    rescue JWT::ExpiredSignature => e
      Rails.logger.warn "JWT トークンが期限切れです error_class=#{e.class}"
      return nil
    rescue JWT::DecodeError => e
      Rails.logger.warn "JWT トークンのデコードに失敗しました error_class=#{e.class}"
      return nil
    end
  end

  # refresh token を検証し、access/refresh 両トークンをローテーションする
  def self.refresh_token(refresh_token, user_agent: nil, ip_address: nil)
    Rails.logger.info "リフレッシュトークンを検証します。" if Rails.env.development?
    raise InvalidRefreshTokenError, 'リフレッシュトークンがありません' if refresh_token.blank?

    session = UserSession.find_active_by_token(refresh_token)
    if session.nil?
      Rails.logger.warn "リフレッシュトークンが無効です"
      raise InvalidRefreshTokenError, '無効なリフレッシュトークン'
    end

    new_refresh_token = generate_refresh_token
    session.rotate!(new_refresh_token, lifetime: refresh_token_lifetime)
    { access_token: encode_token(session.user_id), refresh_token: new_refresh_token }
  rescue ActiveRecord::RecordInvalid => e
    Rails.logger.error "リフレッシュトークン検証成功後、DB更新に失敗 error_class=#{e.class}"
    raise InvalidRefreshTokenError, "トークンリフレッシュ処理中にエラーが発生しました。"
  end

  # ログアウト: 該当セッションのみ失効させる（他端末のセッションは維持）
  def self.revoke_session(refresh_token)
    raise InvalidRefreshTokenError, 'リフレッシュトークンがありません' if refresh_token.blank?

    session = UserSession.find_active_by_token(refresh_token)
    raise InvalidRefreshTokenError, '無効なリフレッシュトークン' if session.nil?

    session.revoke!
    true
  end

  # 全セッション失効（trial昇格・パスワード変更などの権限変化時に使う）
  def self.revoke_all_sessions(user)
    user.user_sessions.active.update_all(revoked_at: Time.current)
  end

  # 新しいセッションを作成し、生の refresh token を返す（DBには digest のみ保存）
  def self.create_session(user, user_agent: nil, ip_address: nil)
    token = generate_refresh_token
    user.user_sessions.create!(
      refresh_token_digest: UserSession.digest(token),
      expires_at: refresh_token_lifetime.from_now,
      user_agent: user_agent&.slice(0, 255),
      ip_address: ip_address,
      last_used_at: Time.current
    )
    UserSession.prune_for(user)
    token
  end

  # リフレッシュトークンを生成
  def self.generate_refresh_token
    SecureRandom.urlsafe_base64(64)
  end

  # refresh token の有効期間（ローテーション時にスライド延長）
  def self.refresh_token_lifetime
    ENV.fetch('REFRESH_TOKEN_EXPIRATION_DAYS', '30').to_i.days
  end

  # JWTの有効期限を環境変数で設定する
  def self.jwt_expiration_time
    expiration_minutes = ENV.fetch('JWT_EXPIRATION_MINUTES', '15').to_i
    expiration_minutes.minutes.from_now.to_i
  end
end
