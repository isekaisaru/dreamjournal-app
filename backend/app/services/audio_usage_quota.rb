# frozen_string_literal: true

# 音声記録の利用枠（予約と返却）。
#
# 【たとえ話】レストランの予約台帳。席（枠）が空いているかを見るのと、名前を書くのを
# 同じ瞬間にやらないと、2人が同時に「空いてる！」と思って両方座ってしまう。
# そこで利用者の行をロックしてから「数える → 1件書く」をまとめて行う。
# 料理（AI の処理）が出せなかったときは、予約を消して枠を返す。
#
# 枠の数え方（今までと同じ）:
#   - プレミアム: 上限なし（原価の把握のため利用ログは残す）
#   - トライアル: users.trial_audio_count（通算 TRIAL_LIMIT 回）
#   - 無料プラン: 今月の ai_usage_logs(feature: audio_analysis) の件数（月 FREE_MONTHLY_LIMIT 回）
#
# 予約の中身はジョブの引数で運ぶので、表の変更（マイグレーション）は要らない。
class AudioUsageQuota
  FEATURE = "audio_analysis"
  TRIAL_LIMIT = 1
  FREE_MONTHLY_LIMIT = 5

  # 予約の控え。ジョブの引数に入れられるよう、ハッシュ（文字列キー）で持ち運ぶ。
  Reservation = Struct.new(:user_id, :usage_log_id, :trial_counted, keyword_init: true) do
    def to_h
      { "user_id" => user_id, "usage_log_id" => usage_log_id, "trial_counted" => trial_counted }
    end

    def self.from_h(hash)
      return nil unless hash.is_a?(Hash)

      data = hash.transform_keys(&:to_s)
      return nil unless data["user_id"].is_a?(Integer)

      new(
        user_id: data["user_id"],
        usage_log_id: data["usage_log_id"].is_a?(Integer) ? data["usage_log_id"] : nil,
        trial_counted: data["trial_counted"] == true
      )
    end
  end

  Result = Struct.new(:reservation, :reason, :count, keyword_init: true) do
    def ok?
      !reservation.nil?
    end
  end

  # 枠を1つ予約する。上限なら reservation は nil で、reason に :trial_limit / :monthly_limit が入る。
  # premium? を先に見る: trial→課金後は premium: true, trial_user: true になり得るため。
  def self.reserve!(user)
    user.with_lock do
      if user.premium?
        log = AiUsageLog.create!(user: user, feature: FEATURE)
        next Result.new(reservation: Reservation.new(user_id: user.id, usage_log_id: log.id, trial_counted: false))
      end

      if user.trial_user?
        next Result.new(reason: :trial_limit, count: user.trial_audio_count) if user.trial_audio_count >= TRIAL_LIMIT

        user.increment!(:trial_audio_count)
        log = AiUsageLog.create!(user: user, feature: FEATURE)
        next Result.new(reservation: Reservation.new(user_id: user.id, usage_log_id: log.id, trial_counted: true))
      end

      count = monthly_count(user)
      next Result.new(reason: :monthly_limit, count: count) if count >= FREE_MONTHLY_LIMIT

      log = AiUsageLog.create!(user: user, feature: FEATURE)
      Result.new(reservation: Reservation.new(user_id: user.id, usage_log_id: log.id, trial_counted: false))
    end
  end

  # 予約した枠を返す。何度呼んでも1回分しか戻らない（利用ログが消えていれば何もしない）。
  # 戻せたら true。
  def self.release!(reservation)
    return false unless reservation

    released = false
    ActiveRecord::Base.transaction do
      deleted = reservation.usage_log_id ? AiUsageLog.where(id: reservation.usage_log_id, user_id: reservation.user_id).delete_all : 0
      next if deleted.zero?

      released = true
      if reservation.trial_counted
        User.where(id: reservation.user_id)
            .where("trial_audio_count > 0")
            .update_all("trial_audio_count = trial_audio_count - 1")
      end
    end
    released
  end

  def self.monthly_count(user, now = Time.current)
    AiUsageLog.where(user: user, feature: FEATURE).where(created_at: now.beginning_of_month..).count
  end
end
