# frozen_string_literal: true

# PR #634 より前に作られたトライアル（固定パスワードの時代）の利用者に、
# 「期限までに本登録すると、いまの夢はそのまま残る」と知らせるための判定。
#
# 【なぜ】古いトライアルのセッションは、いずれ失効させる（docs/trial-session-migration-plan.md）。
# 失効すると、正規の利用者もそのトライアルに戻れない。先に本登録（PATCH /auth/convert_trial）すれば、
# 同じ User のまま夢とプロフィールが引き継がれ、ほかのセッションは失効する。
#
# 表示は2つの環境変数がそろったときだけ出る（どちらか無ければ何も出さない＝本番では既定でオフ）:
#   TRIAL_MIGRATION_CUTOFF    この時刻より前に作られたトライアルが対象（ISO 8601、例 2026-11-29T21:20:00Z）
#   TRIAL_MIGRATION_DEADLINE  本登録の期限（YYYY-MM-DD、日本時間の日付として表示する）
# 期限の日を過ぎたら出さない（そのあとは失効の段階）。
# 課金済み（premium: true）のトライアルには出さない。失効タスク（trial:revoke_legacy_sessions）が
# 課金済みを除外していて「つかえなくなる」は事実と違うため。この人たちには移行計画の段階3で個別に案内する。
module TrialMigrationNotice
  TIME_ZONE = "Asia/Tokyo"

  module_function

  # 対象なら期限の日付（"YYYY-MM-DD"）、対象でなければ nil
  def deadline_for(user, now: Time.current)
    return nil unless user&.trial_user?
    return nil if user.premium?

    cutoff = cutoff_time
    deadline = deadline_date
    return nil if cutoff.nil? || deadline.nil?
    return nil if user.created_at.nil? || user.created_at >= cutoff
    return nil if now.in_time_zone(TIME_ZONE).to_date > deadline

    deadline.iso8601
  end

  def cutoff_time
    value = ENV["TRIAL_MIGRATION_CUTOFF"].to_s.strip
    return nil if value.empty?

    Time.iso8601(value)
  rescue ArgumentError
    nil
  end

  def deadline_date
    value = ENV["TRIAL_MIGRATION_DEADLINE"].to_s.strip
    return nil unless value.match?(/\A\d{4}-\d{2}-\d{2}\z/)

    Date.iso8601(value)
  rescue ArgumentError
    nil
  end
end
