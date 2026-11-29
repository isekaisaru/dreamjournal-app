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
