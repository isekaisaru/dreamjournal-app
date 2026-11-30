class User < ApplicationRecord
  # users.refresh_token（平文・期限なし）は #414 で user_sessions に置きかえた古い列。
  # 列を消す migration の前に、アプリがこの列を読み書きしない版を先にデプロイする。
  # （デプロイ中に古い版が残っていても、INSERT が消えた列を指して失敗しないように）
  # 列を消したあと、この行も消す。
  self.ignored_columns += ['refresh_token']

  FREE_ANALYSIS_MONTHLY_LIMIT = 10

  # パスワード認証機能を提供
  has_secure_password
  has_many :dreams, dependent: :destroy
  has_many :dream_profiles, dependent: :destroy
  has_many :user_sessions, dependent: :destroy
  has_many :dream_image_generations, dependent: :destroy
  has_many :payments, dependent: :destroy
  has_many :subscriptions, dependent: :destroy
  has_many :checkout_attempts, dependent: :destroy
  has_many :ai_usage_logs, dependent: :destroy

  AGE_GROUPS = %w[child_small child preteen teen adult].freeze
  ANALYSIS_TONES = %w[auto gentle_kids junior standard deep].freeze

  validates :age_group, inclusion: { in: AGE_GROUPS }
  validates :analysis_tone, inclusion: { in: ANALYSIS_TONES }

  # バリデーション
  validates :email, presence: true, uniqueness: true
  validates :username, presence: true, uniqueness: true
  # パスワードのチェックは、新しいユーザーを作るときか、
  # パスワードが変更されたときだけにするよ。
  # これで、パスワード以外の情報（例えばユーザー名）だけを変えるときにエラーが出なくなるんだ。
  validates :password, length: { minimum: 8 }, allow_nil: true
  validates :password,
    format: {
      with: /\A(?=.*[a-zA-Z])(?=.*\d).+\z/,
      message: "は英字と数字をそれぞれ1文字以上含む必要があります"
    },
    allow_nil: true

  # JWTトークンを生成する
  def generate_jwt
    AuthService.encode_token(self.id)
  end

  # パスワードリセット用の「秘密の合言葉」を作る能力。
  # DBにはSHA256 digestのみ保存し、生トークンはメール本文用に返す
  # （user_sessions・email_verification_tokenと同じ方針）。
  def generate_password_reset_token
    token = SecureRandom.urlsafe_base64(32)
    update!(
      reset_password_token_digest: Digest::SHA256.hexdigest(token),
      reset_password_sent_at: Time.current
    )
    token
  end

  def self.find_by_password_reset_token(token)
    return nil if token.blank?

    find_by(reset_password_token_digest: Digest::SHA256.hexdigest(token))
  end

  # 合言葉が「まだ使えるか」をチェックする能力
  def password_reset_valid?
    # 合言葉があって、作られた時間も記録されていて、
    # さらに作られてから60分以内なら「有効」と判断する
    reset_password_token_digest.present? &&
    reset_password_sent_at.present? &&
    reset_password_sent_at >= 60.minutes.ago
  end

  # 一度使った合言葉を「無効にする」能力
  def use_password_reset_token!
    # 合言葉と時間を消して、もう使えないようにする
    update!(reset_password_token_digest: nil, reset_password_sent_at: nil)
  end

  # ---- メールアドレス有効化（account activation）----------------------
  # 設計: docs/auth-hardening-spec.md（PR2）
  # トークンは user_sessions と同じ理由（等値検索が必要・entropyで担保）で
  # SHA256 digest のみをDBに保存する。

  EMAIL_VERIFICATION_TOKEN_TTL      = 24.hours
  EMAIL_VERIFICATION_RESEND_INTERVAL = 5.minutes

  def email_verified?
    email_verified_at.present?
  end

  # 検証トークンを発行して digest を保存し、生トークンを返す（メール本文に載せる用）
  def generate_email_verification_token!
    token = SecureRandom.urlsafe_base64(32)
    update!(
      email_verification_token_digest: Digest::SHA256.hexdigest(token),
      email_verification_sent_at: Time.current
    )
    token
  end

  def self.find_by_email_verification_token(token)
    return nil if token.blank?

    find_by(email_verification_token_digest: Digest::SHA256.hexdigest(token))
  end

  def email_verification_token_valid?
    email_verification_sent_at.present? &&
      email_verification_sent_at >= EMAIL_VERIFICATION_TOKEN_TTL.ago
  end

  def verify_email!
    update!(email_verified_at: Time.current, email_verification_token_digest: nil)
  end

  # 再送のスパム防止（前回送信から一定時間あける）
  def can_resend_verification_email?
    email_verification_sent_at.nil? ||
      email_verification_sent_at < EMAIL_VERIFICATION_RESEND_INTERVAL.ago
  end

  # dream作成時の dream_profile_id フォールバック先。
  # DreamProfile#self_profile_relationship_immutable により self プロフィールの
  # relationship は変更不可なため、既存ユーザーであれば常に見つかる想定。
  def self_dream_profile_id
    dream_profiles.find_by(relationship: "self")&.id
  end

  def premium_active_subscription?
    subscriptions.where(status: Subscription::ACTIVE_STATUSES).exists?
  end

  # 月が変わっていたら、今月の分析回数を0に戻す。
  # 「まだ戻していない」ことを条件にした1回の UPDATE にする。月の変わり目に2つの要求が
  # 同時に来ても、0に戻すのは1回だけになり、先に数えた1回を消してしまうことがない。
  def reset_monthly_analysis_count_if_needed!(now = Time.current)
    current_month = now.beginning_of_month
    return if monthly_analysis_count_reset_at.present? && monthly_analysis_count_reset_at >= current_month

    User.where(id: id)
        .where("monthly_analysis_count_reset_at IS NULL OR monthly_analysis_count_reset_at < ?", current_month)
        .update_all(monthly_analysis_count: 0, monthly_analysis_count_reset_at: current_month, updated_at: Time.current)
    reload
  end

  def increment_monthly_analysis_count!(now = Time.current)
    reset_monthly_analysis_count_if_needed!(now)
    increment!(:monthly_analysis_count)
  end

  # チェックと加算を1回の条件付き UPDATE にまとめて競合状態を防ぐ。
  # スロットを確保できた場合は true、上限到達で確保できなかった場合は false を返す。
  def reserve_monthly_analysis_slot!(now = Time.current)
    reset_monthly_analysis_count_if_needed!(now)
    updated = User.where(id: id)
      .where("monthly_analysis_count < ?", FREE_ANALYSIS_MONTHLY_LIMIT)
      .update_all("monthly_analysis_count = monthly_analysis_count + 1")
    reload
    updated > 0
  end
end
