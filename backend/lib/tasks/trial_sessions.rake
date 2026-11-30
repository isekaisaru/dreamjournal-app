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
