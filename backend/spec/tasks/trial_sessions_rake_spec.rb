require 'rails_helper'

RSpec.describe 'rake trial:session_report' do
  before(:all) { Rails.application.load_tasks }

  def run_report
    Rake::Task['trial:session_report'].reenable
    original = $stdout
    $stdout = StringIO.new
    Rake::Task['trial:session_report'].invoke
    $stdout.string
  ensure
    $stdout = original
  end

  it 'セッションが2つ以上あるトライアルだけを要確認に出し、何も変更しない' do
    normal = create(:user, trial_user: true)
    AuthService.create_session(normal)

    touched = create(:user, trial_user: true, email: 'secret_trial@example.com')
    AuthService.create_session(touched)
    AuthService.create_session(touched)

    member = create(:user)
    2.times { AuthService.create_session(member) }

    output = nil
    expect { output = run_report }.not_to change { UserSession.active.count }

    expect(output).to include('trial users with 2+ session rows (要確認): 1')
    expect(output).to include("user_id=#{touched.id} sessions=2 active=2")
    expect(output).not_to include("user_id=#{normal.id} ")
    expect(output).not_to include("user_id=#{member.id} ")
    # メールなどの個人情報は出さない
    expect(output).not_to include('secret_trial@example.com')
  end
end

RSpec.describe 'rake trial:revoke_legacy_sessions' do
  include ActiveSupport::Testing::TimeHelpers

  before(:all) { Rails.application.load_tasks if Rake::Task.tasks.none? { |t| t.name == 'trial:revoke_legacy_sessions' } }

  around do |example|
    saved = ENV['CONFIRM']
    example.run
  ensure
    saved.nil? ? ENV.delete('CONFIRM') : ENV['CONFIRM'] = saved
  end

  def run_task(cutoff)
    task = Rake::Task['trial:revoke_legacy_sessions']
    task.reenable
    original = $stdout
    $stdout = StringIO.new
    task.invoke(cutoff)
    $stdout.string
  ensure
    $stdout = original
  end

  let!(:old_trial) { create(:user, trial_user: true) }
  let!(:paid_trial) { create(:user, trial_user: true, premium: true) }
  let!(:member) { create(:user) }

  before do
    travel_to(2.days.ago) do
      AuthService.create_session(old_trial)
      AuthService.create_session(paid_trial)
      AuthService.create_session(member)
    end
  end

  let(:cutoff) { 1.day.ago.utc.iso8601 }

  it '既定はドライランで、件数だけ出して何も変更しない' do
    output = nil
    expect { output = run_task(cutoff) }.not_to change { UserSession.active.count }

    expect(output).to include('対象セッション: 1（利用者 1人）')
    expect(output).to include('除外（課金済みトライアル）: 1')
    expect(output).to include('ドライラン')
    expect(output).not_to include(old_trial.email)
  end

  it 'CONFIRM=yes なら、課金済みと本登録を除いたデプロイ前のトライアルだけを失効する' do
    new_trial = create(:user, trial_user: true)
    AuthService.create_session(new_trial) # 基準時刻より後（新しい認証）
    ENV['CONFIRM'] = 'yes'

    run_task(cutoff)

    expect(UserSession.active.where(user_id: old_trial.id)).to be_empty
    expect(UserSession.active.where(user_id: paid_trial.id)).to exist
    expect(UserSession.active.where(user_id: member.id)).to exist
    expect(UserSession.active.where(user_id: new_trial.id)).to exist
  end
end
