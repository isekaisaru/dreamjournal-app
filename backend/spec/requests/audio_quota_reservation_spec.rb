require "rails_helper"
require "tempfile"

# 12月計画 Must②: 音声の利用枠の予約・返却と、枠を通らない書き起こし（適用漏れ）を防ぐ。
RSpec.describe "音声の利用枠（予約と返却）", type: :request do
  let!(:user) { create(:user, :with_self_profile) }
  let(:audio_tempfile) do
    Tempfile.new(["audio", ".webm"]).tap { |f| f.binmode; f.write("fake webm"); f.rewind }
  end

  around do |example|
    original_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test
    example.run
  ensure
    ActiveJob::Base.queue_adapter = original_adapter
  end

  after { audio_tempfile.close! }

  def audio_upload
    audio_tempfile.rewind
    Rack::Test::UploadedFile.new(audio_tempfile.path, "audio/webm")
  end

  def enqueued_analyze_jobs
    ActiveJob::Base.queue_adapter.enqueued_jobs.select { |j| j["job_class"] == "AnalyzeDreamJob" }
  end

  it "予約の控え（利用ログの ID）を音声モードのジョブに渡す" do
    post "/analyze_audio_dream", params: { file: audio_upload }, headers: auth_headers(user)

    expect(response).to have_http_status(:ok)
    args = enqueued_analyze_jobs.last["arguments"]
    expect(args[1]["mode"]).to eq("audio")
    log = AiUsageLog.where(user: user, feature: "audio_analysis").last
    expect(args[1]["reservation"]).to include("user_id" => user.id, "usage_log_id" => log.id)
  end

  it "夢を保存できなかったら、予約した枠を返す（利用ログもトライアルの回数も増えない）" do
    user.update!(trial_user: true, trial_audio_count: 0)
    allow_any_instance_of(Dream).to receive(:save).and_return(false)

    expect {
      post "/analyze_audio_dream", params: { file: audio_upload }, headers: auth_headers(user)
    }.not_to change { AiUsageLog.where(user: user, feature: "audio_analysis").count }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(user.reload.trial_audio_count).to eq(0)
    expect(enqueued_analyze_jobs).to be_empty
  end

  it "ジョブを積めなかったら、枠を返して夢を失敗（固定文言）にする" do
    allow(AnalyzeDreamJob).to receive(:perform_later).and_raise(RuntimeError, "queue down")

    expect {
      post "/analyze_audio_dream", params: { file: audio_upload }, headers: auth_headers(user)
    }.not_to change { AiUsageLog.where(user: user, feature: "audio_analysis").count }

    expect(response).to have_http_status(:internal_server_error)
    dream = user.dreams.order(:created_at).last
    expect(dream.analysis_status).to eq("failed")
    expect(dream.analysis_json["error"]).to eq(AnalyzeDreamJob::FAILURE_MESSAGES[:enqueue])
  end

  it "夢の行を保存したあとで音声の保存が失敗しても（commit 後の例外）、枠を返す" do
    allow_any_instance_of(Dream).to receive(:save).and_wrap_original do |original, *args|
      original.call(*args)
      raise IOError, "disk full"
    end

    expect {
      post "/analyze_audio_dream", params: { file: audio_upload }, headers: auth_headers(user)
    }.not_to change { AiUsageLog.where(user: user, feature: "audio_analysis").count }

    expect(response).to have_http_status(:internal_server_error)
    expect(user.dreams.order(:created_at).last.analysis_status).to eq("failed")
    expect(enqueued_analyze_jobs).to be_empty
  end

  it "音声ファイルが無ければ、枠を使わずに 400" do
    expect {
      post "/analyze_audio_dream", params: {}, headers: auth_headers(user)
    }.not_to change(AiUsageLog, :count)

    expect(response).to have_http_status(:bad_request)
  end

  describe "音声の枠を通らない書き起こし（適用漏れ）" do
    it "POST /dreams に音声を付けても受け付けない（添付されない）" do
      post "/dreams",
           params: { dream: { title: "ゆめ", content: "そらをとぶ", audio: audio_upload } },
           headers: auth_headers(user)

      expect(response).to have_http_status(:created)
      expect(Dream.find(json_response["id"]).audio).not_to be_attached
    end

    it "PUT /dreams/:id に音声を付けても受け付けない（添付されない）" do
      dream = create(:dream, user: user)

      put "/dreams/#{dream.id}",
          params: { dream: { title: "ゆめ", content: "そらをとぶ", audio: audio_upload }, expected_edit_version: dream.edit_version },
          headers: auth_headers(user)

      # 以前は検証の前に添付していたので、応答が 422 でも音声が残っていた
      expect(dream.reload.audio).not_to be_attached
    end
  end
end

# 2つのDB接続で同時に予約させる（トランザクション方式のテストでは並行にならないので無効にする）
RSpec.describe AudioUsageQuota do
  self.use_transactional_tests = false

  let!(:user) { create(:user, :with_self_profile) }

  before do
    database = ActiveRecord::Base.connection.current_database
    raise "テスト用DB以外では実行しない: #{database}" unless Rails.env.test? && database.match?(/test/)
  end

  after do
    AiUsageLog.where(user_id: user.id).delete_all
    user.destroy!
  end

  def reserve_concurrently(count)
    start = Concurrent::CountDownLatch.new(1)
    threads = Array.new(count) do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          start.wait(5)
          AudioUsageQuota.reserve!(User.find(user.id)).ok?
        end
      end
    end
    start.count_down
    threads.map(&:value)
  end

  it "無料プランの残り1回に2つ同時に来ても、通るのは1つだけ" do
    (AudioUsageQuota::FREE_MONTHLY_LIMIT - 1).times { AiUsageLog.create!(user: user, feature: "audio_analysis") }

    results = reserve_concurrently(2)

    expect(results.count(true)).to eq(1)
    expect(AudioUsageQuota.monthly_count(user)).to eq(AudioUsageQuota::FREE_MONTHLY_LIMIT)
  end

  it "トライアルの1回に2つ同時に来ても、通るのは1つだけ" do
    user.update!(trial_user: true, trial_audio_count: 0)

    results = reserve_concurrently(2)

    expect(results.count(true)).to eq(1)
    expect(user.reload.trial_audio_count).to eq(1)
  end
end

RSpec.describe User do
  describe "#reset_monthly_analysis_count_if_needed!（月の変わり目の競合）" do
    let(:user) do
      create(:user, monthly_analysis_count: 7, monthly_analysis_count_reset_at: Time.zone.parse("2026-11-01"))
    end

    it "別の要求が先に今月分へ戻して1回数えたあとでも、古い情報のまま0に戻さない" do
      stale = User.find(user.id) # 先月の状態で読み込んだ要求
      now = Time.zone.parse("2026-12-01 00:00:05")

      # 別の要求: 今月分に戻して1回予約
      expect(User.find(user.id).reserve_monthly_analysis_slot!(now)).to be true
      expect(user.reload.monthly_analysis_count).to eq(1)

      stale.reset_monthly_analysis_count_if_needed!(now)

      expect(user.reload.monthly_analysis_count).to eq(1)
      expect(stale.monthly_analysis_count).to eq(1)
    end
  end
end
