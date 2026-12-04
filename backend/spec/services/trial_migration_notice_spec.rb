require "rails_helper"

RSpec.describe TrialMigrationNotice do
  around do |example|
    saved = ENV.to_h.slice("TRIAL_MIGRATION_CUTOFF", "TRIAL_MIGRATION_DEADLINE")
    ENV.delete("TRIAL_MIGRATION_CUTOFF")
    ENV.delete("TRIAL_MIGRATION_DEADLINE")
    example.run
  ensure
    %w[TRIAL_MIGRATION_CUTOFF TRIAL_MIGRATION_DEADLINE].each { |k| saved.key?(k) ? ENV[k] = saved[k] : ENV.delete(k) }
  end

  let(:now) { Time.utc(2026, 12, 3, 3, 0) } # 日本時間 12/3 12:00
  let(:old_trial) { create(:user, trial_user: true, created_at: Time.utc(2026, 11, 20)) }

  def enable!
    ENV["TRIAL_MIGRATION_CUTOFF"] = "2026-11-29T21:20:00Z"
    ENV["TRIAL_MIGRATION_DEADLINE"] = "2026-12-10"
  end

  it "環境変数が無ければ、だれにも出さない（本番の既定はオフ）" do
    expect(described_class.deadline_for(old_trial, now: now)).to be_nil
  end

  it "片方だけ・形の違う値でも出さない" do
    ENV["TRIAL_MIGRATION_CUTOFF"] = "2026-11-29T21:20:00Z"
    expect(described_class.deadline_for(old_trial, now: now)).to be_nil

    ENV["TRIAL_MIGRATION_DEADLINE"] = "12/10"
    expect(described_class.deadline_for(old_trial, now: now)).to be_nil
  end

  it "基準時刻より前に作られたトライアルには、期限の日付を返す" do
    enable!

    expect(described_class.deadline_for(old_trial, now: now)).to eq("2026-12-10")
  end

  it "課金済みのトライアルには出さない（失効タスクの対象外なので「つかえなくなる」は誤り）" do
    enable!
    paid = create(:user, trial_user: true, premium: true, created_at: Time.utc(2026, 11, 20))

    expect(described_class.deadline_for(paid, now: now)).to be_nil
  end

  it "基準時刻より後のトライアル・本登録の利用者には出さない" do
    enable!
    new_trial = create(:user, trial_user: true, created_at: Time.utc(2026, 11, 30))
    member = create(:user, created_at: Time.utc(2026, 11, 1))

    expect(described_class.deadline_for(new_trial, now: now)).to be_nil
    expect(described_class.deadline_for(member, now: now)).to be_nil
  end

  it "期限の日（日本時間）までは出し、次の日からは出さない" do
    enable!
    last_day = Time.utc(2026, 12, 10, 14, 59) # 日本時間 12/10 23:59
    next_day = Time.utc(2026, 12, 10, 15, 0)  # 日本時間 12/11 0:00

    expect(described_class.deadline_for(old_trial, now: last_day)).to eq("2026-12-10")
    expect(described_class.deadline_for(old_trial, now: next_day)).to be_nil
  end
end
