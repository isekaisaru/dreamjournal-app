# トライアルの発行済みセッションを「数えるだけ」の読み取り専用タスク。
# 何も書きかえない（失効・パスワード入れかえはしない）。実行するかは本人が決める。
#
#   bin/rails trial:session_report
#
# 背景（安全性監査 S1）:
#   修正前の /trial は全員に同じ固定パスワードを送っていたので、メールを推測できれば
#   /auth/login で他人のトライアルに入れた。正規の利用者は trial_login で
#   セッションを1つだけ作り、そのあとは refresh で同じ行を回しつづける。
#   だから「1人のトライアルにセッションが2つ以上ある」は、通常ログインで
#   入られた可能性がある印になる（多端末ではありえないわけではないが、
#   トライアルは別の端末へ移る手段がないので、ふつうは起きない）。
#
# 出すもの: 件数と user_id だけ。メール・夢・トークンは出さない。
# 限界: 失効から 30 日すぎたセッション行は prune_for が消すので、古い侵入は数えられない。
namespace :trial do
  desc "トライアルのセッション数を数える（読み取りのみ・何も変更しない）"
  task session_report: :environment do
    trials = User.where(trial_user: true)
    counts = UserSession.where(user_id: trials.select(:id)).group(:user_id).count
    active = UserSession.active.where(user_id: trials.select(:id)).group(:user_id).count
    suspicious = counts.select { |_id, n| n > 1 }.keys.sort

    puts "trial users: #{trials.count}"
    puts "trial users with any session row: #{counts.size}"
    puts "trial users with active session: #{active.size}"
    puts "trial users with 2+ session rows (要確認): #{suspicious.size}"
    suspicious.each do |id|
      puts "  user_id=#{id} sessions=#{counts[id]} active=#{active.fetch(id, 0)}"
    end
  end
end

# 案A'（2026-11-30）: PR #634 のデプロイ前に作られたトライアルの有効セッションを失効させる。
# 課金済み（premium: true）のトライアル利用者は、失効すると二度とログインできず（通常ログインは
# トライアルを拒否する）、お金を払った記録に戻れなくなるので除外し、件数だけ出す。
#
#   bin/rails "trial:revoke_legacy_sessions[2026-11-29T21:20:00Z]"              # ドライラン（件数だけ。何も変えない）
#   CONFIRM=yes bin/rails "trial:revoke_legacy_sessions[2026-11-29T21:20:00Z]"  # 実際に失効（本人の承認後のみ）
#
# 基準時刻は Render の backend デプロイ完了時刻（UTC）。それより前は固定パスワードでログインできた。
# 失効後も手元のアクセス JWT は最長 JWT_EXPIRATION_MINUTES（既定15分）通る。15分後に session_report で確かめる。
# 出すもの: 件数だけ（メール・夢・トークンは出さない）。
namespace :trial do
  desc "デプロイ前に作られたトライアルの有効セッションを失効（既定はドライラン。課金済みは除外）"
  task :revoke_legacy_sessions, [:cutoff] => :environment do |_task, args|
    cutoff = begin
      Time.iso8601(args[:cutoff].to_s)
    rescue ArgumentError
      abort "基準時刻を ISO 8601（例: 2026-11-29T21:20:00Z）で指定してください。"
    end
    abort "基準時刻が未来です。" if cutoff > Time.current

    trial_ids = User.where(trial_user: true).select(:id)
    paid_ids = User.where(trial_user: true, premium: true).select(:id)
    legacy = UserSession.active.where(user_id: trial_ids).where("user_sessions.created_at < ?", cutoff)
    targets = legacy.where.not(user_id: paid_ids)
    excluded = legacy.where(user_id: paid_ids)

    puts "cutoff: #{cutoff.utc.iso8601}"
    puts "対象セッション: #{targets.count}（利用者 #{targets.distinct.count(:user_id)}人）"
    puts "うち直近7日に使われた利用者: #{targets.where('user_sessions.last_used_at > ?', 7.days.ago).distinct.count(:user_id)}人"
    puts "除外（課金済みトライアル）: #{excluded.count}（利用者 #{excluded.distinct.count(:user_id)}人）→ 個別に案内する"

    if ENV["CONFIRM"] == "yes"
      revoked = targets.update_all(revoked_at: Time.current)
      puts "失効しました: #{revoked}"
    else
      puts "ドライラン（何も変更していません）。実行するときは CONFIRM=yes を付けてください。"
    end
  end
end
