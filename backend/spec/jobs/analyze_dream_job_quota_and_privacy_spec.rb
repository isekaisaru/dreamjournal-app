require "rails_helper"

# 12月計画 Must①②: 音声ジョブの
#   - DB に残す失敗理由は固定文言だけ（例外の message を入れない）
#   - リトライで書き起こし（Whisper の課金）をやり直さない
#   - 3回とも失敗したら音声の枠を返す（時間切れ＝結果不明なら返さない）
#   - 夢の分析（text）のジョブは、音声が付いていても書き起こさない
RSpec.describe AnalyzeDreamJob, type: :job do
  # 32文字未満の合成マーカー（実在の夢ではない）
  MARKER = "ZZ秘密の夢マーカーZZ".freeze

  let(:user) { create(:user, :with_self_profile) }
  let(:service) { instance_double(AudioAnalysisService) }
  let!(:dream) do
    create(:dream, user: user, title: Dream.audio_placeholder_title, content: AnalyzeDreamJob::AUDIO_PLACEHOLDER_CONTENT,
                   analysis_status: "pending").tap do |d|
      d.audio.attach(io: StringIO.new("fake audio"), filename: "dream.webm", content_type: "audio/webm")
    end
  end
  let(:analysis) { { analysis: "海の底は心の奥を表します。", emotion_tags: ["ふしぎ"] } }

  before { allow(AudioAnalysisService).to receive(:new).and_return(service) }

  def reserve!
    AudioUsageQuota.reserve!(user).reservation
  end

  describe "DB の失敗理由" do
    [
      ["予期せぬ例外", -> { RuntimeError.new("boom #{MARKER}") }, :unexpected],
      ["書き起こしの失敗", -> { AudioAnalysisService::TranscriptionError.new("x #{MARKER}") }, :transcription],
      ["分析の失敗", -> { AudioAnalysisService::AnalysisError.new("x #{MARKER}") }, :analysis],
      ["時間切れ", -> { Faraday::TimeoutError.new("timeout #{MARKER}") }, :timeout]
    ].each do |label, error, key|
      it "#{label}でも、例外の message を保存せず固定文言を入れる" do
        err = error.call
        allow(service).to receive(:transcribe).and_raise(err)
        job = described_class.new(dream.id, mode: "audio")

        expect { job.perform(dream.id, mode: "audio") }.to raise_error(err.class)
        # リトライの間は pending のまま（控えを残す）
        expect(dream.reload.analysis_status).to eq("pending")
        # 3回とも失敗したとき
        expect { job.send(:retries_exhausted, err) }.to raise_error(err.class)

        dream.reload
        expect(dream.analysis_status).to eq("failed")
        expect(dream.analysis_json["error"]).to eq(AnalyzeDreamJob::FAILURE_MESSAGES[key])
        expect(dream.analysis_json.to_json).not_to include(MARKER)
      end
    end

    it "保存の検証エラーでも、検証文（値に触れうる）を保存しない" do
      allow(service).to receive(:transcribe).and_return("うみのゆめ")
      allow(service).to receive(:analyze).and_return(analysis)
      allow_any_instance_of(Dream).to receive(:update!).and_wrap_original do |original, *args, **kw|
        attrs = args.first || kw
        raise ActiveRecord::RecordInvalid.new(original.receiver) if attrs.is_a?(Hash) && attrs[:analysis_status] == "done"

        original.call(*args, **kw)
      end

      expect { described_class.new.perform(dream.id, mode: "audio") }.not_to raise_error

      dream.reload
      expect(dream.analysis_json["error"]).to eq(AnalyzeDreamJob::FAILURE_MESSAGES[:save_failed])
    end
  end

  describe "リトライで書き起こしをやり直さない" do
    it "1回目に分析だけ失敗したら、2回目は控えた書き起こしで分析だけをやり直す" do
      allow(service).to receive(:transcribe).and_return("うみのそこをあるくゆめ")
      calls = 0
      allow(service).to receive(:analyze) do |text|
        calls += 1
        expect(text).to eq("うみのそこをあるくゆめ")
        raise AudioAnalysisService::AnalysisError, "x" if calls == 1

        analysis
      end

      expect { described_class.new.perform(dream.id, mode: "audio") }.to raise_error(AudioAnalysisService::AnalysisError)
      expect(dream.reload.analysis_status).to eq("pending")

      described_class.new.perform(dream.id, mode: "audio")

      expect(service).to have_received(:transcribe).once
      dream.reload
      expect(dream.analysis_status).to eq("done")
      expect(dream.content).to eq("うみのそこをあるくゆめ")
      expect(dream.analysis_json).not_to have_key(AnalyzeDreamJob::TRANSCRIPT_STASH_KEY)
    end
  end

  describe "ActiveJob のリトライを通した流れ" do
    include ActiveJob::TestHelper

    around do |example|
      original = ActiveJob::Base.queue_adapter
      ActiveJob::Base.queue_adapter = :test
      example.run
    ensure
      ActiveJob::Base.queue_adapter = original
    end

    # perform_enqueued_jobs は最終失敗を Minitest の例外で包むことがある
    def unwrap(error)
      error.respond_to?(:error) ? error.error : error
    end

    it "分析が2回失敗して3回目に成功しても、書き起こしは1回だけ" do
      reservation = reserve!
      allow(service).to receive(:transcribe).and_return("うみのゆめ")
      calls = 0
      allow(service).to receive(:analyze) do
        calls += 1
        raise AudioAnalysisService::AnalysisError, "x" if calls < 3

        analysis
      end

      perform_enqueued_jobs do
        described_class.perform_later(dream.id, mode: "audio", reservation: reservation.to_h)
      end

      expect(service).to have_received(:transcribe).once
      expect(calls).to eq(3)
      expect(dream.reload.analysis_status).to eq("done")
      expect(AiUsageLog.where(id: reservation.usage_log_id)).to exist
    end

    it "3回とも失敗したら枠を返す（利用ログを消し、トライアルの回数を戻す）" do
      user.update!(trial_user: true, trial_audio_count: 0)
      reservation = reserve!
      expect(user.reload.trial_audio_count).to eq(1)
      allow(service).to receive(:transcribe).and_raise(AudioAnalysisService::TranscriptionError, "x")

      expect do
        perform_enqueued_jobs do
          described_class.perform_later(dream.id, mode: "audio", reservation: reservation.to_h)
        end
      end.to raise_error { |e| expect(unwrap(e)).to be_a(AudioAnalysisService::TranscriptionError) }

      expect(service).to have_received(:transcribe).exactly(3).times
      expect(AiUsageLog.where(id: reservation.usage_log_id)).not_to exist
      expect(user.reload.trial_audio_count).to eq(0)
      expect(dream.reload.analysis_status).to eq("failed")
      expect(dream.analysis_json["error"]).to eq(AnalyzeDreamJob::FAILURE_MESSAGES[:transcription])
    end

    it "時間切れ（結果不明）で3回とも失敗したら、枠は返さない" do
      reservation = reserve!
      allow(service).to receive(:transcribe).and_raise(Faraday::TimeoutError)

      expect do
        perform_enqueued_jobs do
          described_class.perform_later(dream.id, mode: "audio", reservation: reservation.to_h)
        end
      end.to raise_error { |e| expect(unwrap(e)).to be_a(Faraday::TimeoutError) }

      expect(AiUsageLog.where(id: reservation.usage_log_id)).to exist
    end
  end

  describe "途中の時間切れを最終判定に引き継ぐ" do
    include ActiveJob::TestHelper

    around do |example|
      original = ActiveJob::Base.queue_adapter
      ActiveJob::Base.queue_adapter = :test
      example.run
    ensure
      ActiveJob::Base.queue_adapter = original
    end

    it "1回目が時間切れで、最後が別の失敗でも、枠は返さない（結果不明が残っているため）" do
      reservation = reserve!
      calls = 0
      allow(service).to receive(:transcribe) do
        calls += 1
        raise Faraday::TimeoutError if calls == 1

        raise AudioAnalysisService::TranscriptionError, "x"
      end

      expect do
        perform_enqueued_jobs do
          described_class.perform_later(dream.id, mode: "audio", reservation: reservation.to_h)
        end
      end.to raise_error { |e| expect(e.respond_to?(:error) ? e.error : e).to be_a(AudioAnalysisService::TranscriptionError) }

      expect(calls).to eq(3)
      expect(AiUsageLog.where(id: reservation.usage_log_id)).to exist
      expect(dream.reload.analysis_status).to eq("failed")
    end
  end

  describe "枠の返却（リトライなし）" do
    it "夢が先に削除されていたら、AI を呼ばずに枠を返す" do
      reservation = reserve!
      dream.destroy!
      allow(service).to receive(:transcribe)

      described_class.new.perform(dream.id, mode: "audio", reservation: reservation.to_h)

      expect(service).not_to have_received(:transcribe)
      expect(AiUsageLog.where(id: reservation.usage_log_id)).not_to exist
    end

    it "前の試行で時間切れがあった予約は、リトライ前に夢が削除されても返さない" do
      reservation = reserve!
      dream.destroy!

      described_class.new.perform(dream.id, mode: "audio", reservation: reservation.to_h.merge("outcome_unknown" => true))

      expect(AiUsageLog.where(id: reservation.usage_log_id)).to exist
    end

    it "返却は1回分だけ（同じ控えで2回返しても、回数は1つしか戻らない）" do
      user.update!(trial_user: true, trial_audio_count: 0)
      reservation = reserve!

      expect(AudioUsageQuota.release!(reservation)).to be true
      expect(AudioUsageQuota.release!(reservation)).to be false
      expect(user.reload.trial_audio_count).to eq(0)
    end
  end

  describe "夢の分析（text）のジョブ" do
    it "音声が付いていて本文が仮文でも、書き起こさない（音声の枠を通らない書き起こしを防ぐ）" do
      allow(service).to receive(:transcribe)
      allow(DreamAnalysisService).to receive(:analyze)

      described_class.new.perform(dream.id, mode: "text")

      expect(service).not_to have_received(:transcribe)
      expect(DreamAnalysisService).not_to have_received(:analyze)
      expect(dream.reload.analysis_json["error"]).to eq(AnalyzeDreamJob::FAILURE_MESSAGES[:no_content])
    end

    it "音声が付いていても、本文があれば本文を分析する" do
      Dream.where(id: dream.id).update_all(content: "そらをとぶゆめ")
      allow(service).to receive(:transcribe)
      allow(DreamAnalysisService).to receive(:analyze).and_return(analysis)

      described_class.new.perform(dream.id, mode: "text")

      expect(service).not_to have_received(:transcribe)
      expect(dream.reload.analysis_status).to eq("done")
    end
  end

  it "この変更より前に積まれたジョブ（mode なし）は、従来どおり音声を処理する" do
    allow(service).to receive(:transcribe).and_return("うみのゆめ")
    allow(service).to receive(:analyze).and_return(analysis)

    described_class.new.perform(dream.id)

    expect(dream.reload.analysis_status).to eq("done")
  end
end
