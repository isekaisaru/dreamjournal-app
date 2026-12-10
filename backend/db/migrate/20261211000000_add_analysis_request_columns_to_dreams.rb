# A1a-2: 分析の依頼・実行権を管理する4列を dreams に足す（A1 設計 v3.6 / A1a 実装準備 2026-12-10）。
#
# - analysis_request_id   : 分析依頼1回ごとの ID（A1b で使う）
# - analysis_requested_at : 依頼を受け付けた時刻
# - analysis_claim_token  : 「このジョブだけが結果を書ける」実行権（利用者に見せない）
# - analysis_claimed_at   : 実行権を取った時刻
#
# この版では列を足すだけで、どこからも読み書きしない（使い始めるのは A1b）。
# 4列とも API には出さない（Dream::ANALYSIS_REQUEST_COLUMNS、A1a-1 で except 済み）。
#
# NULL 可・default なしの列追加は PostgreSQL ではカタログの変更だけで、既存行を書き換えない。
# ACCESS EXCLUSIVE ロックは一瞬だが、長いトランザクションの後ろで待つと後続の読み書きが
# 詰まるため lock_timeout で失敗させ、再実行で対応する（AddEditVersionToDreams と同じ考え方）。
# SET LOCAL はマイグレーションのトランザクション内でだけ効くので disable_ddl_transaction! は使わない。
# インデックスは A1b で必要になったときに別のマイグレーションで足す。
class AddAnalysisRequestColumnsToDreams < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '3s'"
    add_column :dreams, :analysis_request_id, :uuid, null: true
    add_column :dreams, :analysis_requested_at, :datetime, precision: 6, null: true
    add_column :dreams, :analysis_claim_token, :uuid, null: true
    add_column :dreams, :analysis_claimed_at, :datetime, precision: 6, null: true
  end

  # 戻すのは A1b を有効にする前だけ（A1b 後は依頼情報が消えるため、v3.6 §2 / §9 の手順に従う）。
  # 列を消す前に、コードが A1a-1 以降（4列を except する版）であることを確かめる。
  def down
    execute "SET LOCAL lock_timeout = '3s'"
    remove_column :dreams, :analysis_claimed_at
    remove_column :dreams, :analysis_claim_token
    remove_column :dreams, :analysis_requested_at
    remove_column :dreams, :analysis_request_id
  end
end
