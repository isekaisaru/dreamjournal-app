require 'rails_helper'

# 夢 API の応答キーを「決めた一覧と完全一致」で固定する（A1a-1）。
#
# ねらい:
# - create / update は as_json の除外リスト方式なので、dreams に列が増えると黙って応答に出てしまう。
#   特に分析依頼の内部管理列（Dream::ANALYSIS_REQUEST_COLUMNS）、とりわけ analysis_claim_token は
#   ジョブの実行権なので、利用者に見せてはいけない。
# - 列が増えたらこの spec が落ちるので、「出してよい列か」を必ず人が判断できる。
#   出してよい列なら一覧に足し、内部用なら Dream::ANALYSIS_REQUEST_COLUMNS などで外す。
# - show / index / month は only: の許可リストなので、今のキーを固定して変化に気付けるようにする。
RSpec.describe 'Dreams API の応答キー', type: :request do
  let!(:user) { create(:user, :with_self_profile) }
  let!(:emotion) { create(:emotion, :happiness) }

  # create / update が今返している最上位のキー（main 5f1a7ca 時点）
  write_response_keys = %w[
    analysis_json
    analysis_status
    analyzed_at
    content
    created_at
    description
    dream_profile_id
    edit_version
    emotions
    generated_image_url
    id
    image_generated_at
    title
    updated_at
    user_id
  ].freeze

  emotion_keys = %w[created_at id name updated_at].freeze

  def json
    JSON.parse(response.body)
  end

  shared_examples '分析依頼の内部管理列を含まない' do
    it 'Dream::ANALYSIS_REQUEST_COLUMNS のキーが1つも無い' do
      expect(subject.keys & Dream::ANALYSIS_REQUEST_COLUMNS).to be_empty
    end
  end

  it '内部管理列の定数は4列で、凍結されている' do
    expect(Dream::ANALYSIS_REQUEST_COLUMNS).to eq(
      %w[analysis_request_id analysis_requested_at analysis_claim_token analysis_claimed_at]
    )
    expect(Dream::ANALYSIS_REQUEST_COLUMNS).to be_frozen
  end

  describe 'POST /dreams' do
    subject do
      authenticated_post('/dreams', user, params: { dream: { title: '題', content: '本文', emotion_ids: [emotion.id] } })
      expect(response).to have_http_status(:created)
      json
    end

    it '最上位のキーが決めた一覧と完全に一致する' do
      expect(subject.keys).to match_array(write_response_keys)
    end

    it '感情のキーが決めた一覧と完全に一致する' do
      expect(subject['emotions'].map(&:keys)).to all(match_array(emotion_keys))
    end

    include_examples '分析依頼の内部管理列を含まない'
  end

  describe 'PUT /dreams/:id' do
    let!(:dream) { create(:dream, user: user) }

    context '利用者の編集' do
      subject do
        authenticated_put(
          "/dreams/#{dream.id}",
          user,
          params: { dream: { title: '新しい題', content: '新しい本文', emotion_ids: [emotion.id] }, expected_edit_version: dream.edit_version }
        )
        expect(response).to have_http_status(:ok)
        json
      end

      it '最上位のキーが決めた一覧と完全に一致する' do
        expect(subject.keys).to match_array(write_response_keys)
      end

      it '感情のキーが決めた一覧と完全に一致する' do
        expect(subject['emotions'].map(&:keys)).to all(match_array(emotion_keys))
      end

      include_examples '分析依頼の内部管理列を含まない'
    end

    context '分析結果だけの更新（版番号なし）' do
      subject do
        authenticated_put(
          "/dreams/#{dream.id}",
          user,
          params: { dream: { analysis_status: 'done', analysis_json: { analysis: '分析' } } }
        )
        expect(response).to have_http_status(:ok)
        json
      end

      it '最上位のキーが決めた一覧と完全に一致する' do
        expect(subject.keys).to match_array(write_response_keys)
      end

      include_examples '分析依頼の内部管理列を含まない'
    end
  end

  describe 'GET /dreams/:id' do
    let!(:dream) { create(:dream, user: user) }

    subject do
      authenticated_get("/dreams/#{dream.id}", user)
      expect(response).to have_http_status(:ok)
      json
    end

    it '最上位のキーが今と同じ' do
      expect(subject.keys).to match_array(
        %w[analysis_json analysis_status analyzed_at content created_at dream_profile dream_profile_id
           edit_version emotions generated_image_url id title]
      )
    end

    include_examples '分析依頼の内部管理列を含まない'
  end

  describe 'GET /dreams' do
    before { create(:dream, user: user) }

    subject do
      authenticated_get('/dreams', user)
      expect(response).to have_http_status(:ok)
      json.first
    end

    it '1件ぶんの最上位のキーが今と同じ' do
      expect(subject.keys).to match_array(
        %w[analysis_json analysis_status analyzed_at content created_at dream_profile dream_profile_id
           emotions id image_generated_at title]
      )
    end

    include_examples '分析依頼の内部管理列を含まない'
  end

  describe 'GET /dreams/month/:year_month' do
    before { create(:dream, user: user, created_at: Time.zone.parse('2025-05-10 12:00:00')) }

    subject do
      authenticated_get('/dreams/month/2025-05', user)
      expect(response).to have_http_status(:ok)
      json.first
    end

    it '1件ぶんの最上位のキーが今と同じ' do
      expect(subject.keys).to match_array(
        %w[analysis_json analysis_status analyzed_at content created_at dream_profile dream_profile_id
           emotions id title]
      )
    end

    include_examples '分析依頼の内部管理列を含まない'
  end

  # A1a-2: 列が実在して値が入っていても（A1b 以降の状態）、どの経路にも出ないこと。
  describe '分析依頼の4列に値が入っているとき' do
    let!(:dream) { create(:dream, user: user, created_at: Time.zone.parse('2025-05-10 12:00:00')) }
    let(:secret_token) { 'c0ffee00-0000-4000-8000-00000000beef' }
    # 利用者が API に送り込もうとする偽の値（strong parameters で落ちるはず）
    let(:forged_request_columns) do
      {
        analysis_request_id: '99999999-9999-4999-8999-999999999991',
        analysis_requested_at: '2030-01-01T00:00:00Z',
        analysis_claim_token: '99999999-9999-4999-8999-999999999992',
        analysis_claimed_at: '2030-01-01T00:00:00Z'
      }
    end

    before do
      expect(Dream.column_names).to include(*Dream::ANALYSIS_REQUEST_COLUMNS)
      dream.update_columns(
        analysis_request_id: '11111111-2222-4333-8444-555555555555',
        analysis_requested_at: Time.current,
        analysis_claim_token: secret_token,
        analysis_claimed_at: Time.current
      )
    end

    it 'PUT（分析結果だけの更新）の応答に出ない' do
      authenticated_put("/dreams/#{dream.id}", user, params: { dream: { analysis_status: 'done' } })
      expect(response).to have_http_status(:ok)
      expect(json.keys).to match_array(write_response_keys)
      expect(response.body).not_to include(secret_token)
    end

    it 'PUT（利用者の編集）の応答に出ない' do
      authenticated_put(
        "/dreams/#{dream.id}",
        user,
        params: { dream: { title: '新', content: '新しい本文' }, expected_edit_version: dream.edit_version }
      )
      expect(response).to have_http_status(:ok)
      expect(json.keys).to match_array(write_response_keys)
      expect(response.body).not_to include(secret_token)
    end

    it 'PUT で4列を送っても書き込めない（strong parameters で落ちる）' do
      authenticated_put(
        "/dreams/#{dream.id}",
        user,
        params: { dream: { analysis_status: 'done', analysis_claim_token: '99999999-9999-4999-8999-999999999999' } }
      )
      expect(response).to have_http_status(:ok)
      expect(dream.reload.analysis_claim_token).to eq(secret_token)
    end

    it 'PUT で4列すべてを送っても、どれも書き換わらない' do
      before_put = dream.reload.attributes.slice(*Dream::ANALYSIS_REQUEST_COLUMNS)
      expect(before_put['analysis_claim_token']).to eq(secret_token)
      authenticated_put(
        "/dreams/#{dream.id}",
        user,
        params: { dream: { analysis_status: 'done' }.merge(forged_request_columns) }
      )
      expect(response).to have_http_status(:ok)
      expect(dream.reload.attributes.slice(*Dream::ANALYSIS_REQUEST_COLUMNS)).to eq(before_put)
    end

    it 'POST で4列を送っても、新しい夢には入らない（すべて NULL のまま）' do
      authenticated_post(
        '/dreams',
        user,
        params: { dream: { title: '題', content: '本文' }.merge(forged_request_columns) }
      )
      expect(response).to have_http_status(:created)
      created = Dream.find(json['id'])
      expect(created.attributes.slice(*Dream::ANALYSIS_REQUEST_COLUMNS).values).to all(be_nil)
      expect(response.body).not_to include(forged_request_columns[:analysis_claim_token])
    end

    it '版の不一致（409）の応答にも出ない' do
      authenticated_put(
        "/dreams/#{dream.id}",
        user,
        params: { dream: { title: '新', content: '新しい本文' }, expected_edit_version: dream.edit_version + 1 }
      )
      expect(response).to have_http_status(:conflict)
      expect(response.body).not_to include(secret_token)
      expect(json['current'].keys & Dream::ANALYSIS_REQUEST_COLUMNS).to be_empty
    end

    it 'GET /dreams/:id/analysis に出ない' do
      authenticated_get("/dreams/#{dream.id}/analysis", user)
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(secret_token)
    end

    it 'GET /dreams/:id に出ない' do
      authenticated_get("/dreams/#{dream.id}", user)
      expect(response.body).not_to include(secret_token)
      expect(json.keys & Dream::ANALYSIS_REQUEST_COLUMNS).to be_empty
    end

    it 'GET /dreams に出ない' do
      authenticated_get('/dreams', user)
      expect(response.body).not_to include(secret_token)
      expect(json.flat_map(&:keys) & Dream::ANALYSIS_REQUEST_COLUMNS).to be_empty
    end

    it 'GET /dreams/month に出ない' do
      authenticated_get('/dreams/month/2025-05', user)
      expect(response.body).not_to include(secret_token)
      expect(json.flat_map(&:keys) & Dream::ANALYSIS_REQUEST_COLUMNS).to be_empty
    end
  end

  # 実行権（analysis_claim_token）がリクエストに紛れ込んでも、Rails のログ（Parameters の行）に値を出さない。
  # filter_parameters の :token は部分一致なので analysis_claim_token も伏せられる。この前提を固定する。
  it 'ログの params フィルタで analysis_claim_token の値が伏せられる' do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    filtered = filter.filter('dream' => { 'analysis_claim_token' => 'c0ffee00-0000-4000-8000-00000000beef' })
    expect(filtered['dream']['analysis_claim_token']).to eq('[FILTERED]')
  end
end
