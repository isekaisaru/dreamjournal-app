require 'rails_helper'

# GET /dreams/pending_ids は、分析待ちの夢の id だけを返す。
# 画面の見守り（PendingDreamsMonitor）が /dreams を全件取得しなくて済むようにするため。
RSpec.describe 'GET /dreams/pending_ids', type: :request do
  let!(:user) { create(:user, :with_self_profile) }
  let!(:other_user) { create(:user, :with_self_profile) }
  let!(:older_pending) { create(:dream, user: user, analysis_status: 'pending', created_at: 2.days.ago) }
  let!(:newer_pending) { create(:dream, user: user, analysis_status: 'pending', created_at: 1.day.ago) }
  let!(:done_dream) { create(:dream, user: user, analysis_status: 'done') }
  let!(:others_pending) { create(:dream, user: other_user, analysis_status: 'pending') }

  it '自分の分析待ちの夢の id だけを、新しい順に返す' do
    authenticated_get('/dreams/pending_ids', user)

    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)).to eq('ids' => [newer_pending.id, older_pending.id])
  end

  it '分析待ちがなければ空の配列を返す' do
    others_pending.update!(analysis_status: 'done')
    authenticated_get('/dreams/pending_ids', other_user)

    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)).to eq('ids' => [])
  end

  it 'ログインしていなければ 401 を返す' do
    get '/dreams/pending_ids'

    expect(response).to have_http_status(:unauthorized)
  end
end
