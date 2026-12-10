require "rails_helper"

# Issue #561 PR③: 分析ジョブが、OpenAI を待つ間の利用者の編集を上書きしないこと。
# retry_on を通さず perform を直接呼び、例外が外へ出ないこと（= リトライによる再課金がないこと）も確かめる。
RSpec.describe AnalyzeDreamJob, type: :job do
  let(:user) { create(:user) }

  describe "テキストの夢" do
    let!(:dream) do
      create(:dream, user: user, title: "わたしがつけたタイトル", content: "そらをとぶゆめをみた。とてもたのしかった。")
    end
    let(:analysis) { { analysis: "そらをとぶ夢は自由の象徴です。", emotion_tags: ["たのしい"] } }

    it "タイトルと本文を書き換えず、分析結果だけを保存する" do
      allow(DreamAnalysisService).to receive(:analyze).and_return(analysis)

      described_class.new.perform(dream.id)

      dream.reload
      expect(dream.title).to eq("わたしがつけたタイトル")
      expect(dream.content).to eq("そらをとぶゆめをみた。とてもたのしかった。")
      expect(dream.analysis_status).to eq("done")
      expect(dream.analysis_json).to include("analysis" => "そらをとぶ夢は自由の象徴です。")
      expect(dream.analyzed_at).to be_present
      expect(dream.edit_version).to eq(0)
    end

    it "分析を待つ間に利用者が保存したタイトルと本文を残す" do
      allow(DreamAnalysisService).to receive(:analyze) do
        Dream.where(id: dream.id).update_all(title: "あとで直したタイトル", content: "あとで直した本文", edit_version: 1)
        analysis
      end

      described_class.new.perform(dream.id)

      dream.reload
      expect(dream.title).to eq("あとで直したタイトル")
      expect(dream.content).to eq("あとで直した本文")
      expect(dream.edit_version).to eq(1)
      expect(dream.analysis_status).to eq("done")
    end

    it "分析がエラーを返したら失敗として記録し、タイトルと本文は変えない" do
      allow(DreamAnalysisService).to receive(:analyze).and_return({ error: "分析できませんでした" })

      described_class.new.perform(dream.id)

      dream.reload
      expect(dream.analysis_status).to eq("failed")
      expect(dream.title).to eq("わたしがつけたタイトル")
      expect(dream.content).to eq("そらをとぶゆめをみた。とてもたのしかった。")
    end
  end

  describe "音声の夢" do
    let!(:dream) do
      create(:dream, user: user, title: "音声記録 2026/11/12 10:00", content: "音声解析中...", analysis_status: "pending").tap do |d|
        d.audio.attach(io: StringIO.new("fake audio"), filename: "dream.webm", content_type: "audio/webm")
      end
    end
    let(:service) { instance_double(AudioAnalysisService) }
    let(:result) do
      { transcript: "うみのそこをあるくゆめをみました", analysis: "海の底は心の奥を表します。", emotion_tags: ["ふしぎ"] }
    end

    before { allow(AudioAnalysisService).to receive(:new).and_return(service) }

    # 書き起こしと分析を別々に呼ぶ（リトライで書き起こしをやり直さないため）
    def stub_audio(res, &during_analysis)
      allow(service).to receive(:transcribe).and_return(res[:transcript])
      allow(service).to receive(:analyze) do
        during_analysis&.call
        { analysis: res[:analysis], emotion_tags: res[:emotion_tags] }
      end
    end

    it "本文と題名が仮のままなら、書き起こしを本文に、その冒頭を題名に入れ、編集の版を1つ進める" do
      stub_audio(result)

      described_class.new.perform(dream.id)

      dream.reload
      expect(dream.content).to eq("うみのそこをあるくゆめをみました")
      expect(dream.title).to eq("うみのそこをあるくゆめをみました")
      expect(dream.edit_version).to eq(1)
      expect(dream.analysis_status).to eq("done")
      expect(dream.analysis_json).to include("analysis" => "海の底は心の奥を表します。")
    end

    it "長い書き起こしは、最初の文の20文字までを題名にする" do
      long = "宇宙人が家の庭に来て、いっしょに空を飛んで遠くの星まで行く夢を見ました。とても楽しかったです。"
      stub_audio(result.merge(transcript: long))

      described_class.new.perform(dream.id)

      dream.reload
      expect(dream.title).to eq("宇宙人が家の庭に来て、いっしょに空を飛ん…")
      expect(dream.content).to eq(long)
    end

    it "最初の文が短いときは、句点を外してその文だけを題名にする" do
      stub_audio(result.merge(transcript: "宇宙人が来る夢を見ました。とても楽しかった。"))

      described_class.new.perform(dream.id)

      expect(dream.reload.title).to eq("宇宙人が来る夢を見ました")
    end

    it "書き起こしを待つ間に利用者が題名だけを直していたら、その題名を残す" do
      stub_audio(result) { Dream.where(id: dream.id).update_all(title: "手で直したタイトル", edit_version: 1) }

      described_class.new.perform(dream.id)

      dream.reload
      expect(dream.title).to eq("手で直したタイトル")
      expect(dream.content).to eq("うみのそこをあるくゆめをみました")
      expect(dream.edit_version).to eq(2)
    end

    it "題名が仮の形でなければ（今回の変更より前の夢も含めて）題名を変えない" do
      Dream.where(id: dream.id).update_all(title: "音声記録")
      stub_audio(result)

      described_class.new.perform(dream.id)

      expect(dream.reload.title).to eq("音声記録")
    end

    it "書き起こしを待つ間に利用者が本文を直していたら、その本文を残して分析結果だけ保存する" do
      stub_audio(result) do
        Dream.where(id: dream.id).update_all(title: "手で直したタイトル", content: "手で直した本文", edit_version: 1)
      end

      described_class.new.perform(dream.id)

      dream.reload
      expect(dream.content).to eq("手で直した本文")
      expect(dream.title).to eq("手で直したタイトル")
      expect(dream.edit_version).to eq(1)
      expect(dream.analysis_status).to eq("done")
      expect(dream.analysis_json).to include("transcript" => "うみのそこをあるくゆめをみました")
    end

    it "書き起こしが空なら失敗として記録し、例外を外へ出さない（リトライで再課金しない）" do
      stub_audio(result.merge(transcript: ""))

      expect { described_class.new.perform(dream.id) }.not_to raise_error

      expect(service).to have_received(:transcribe).once
      dream.reload
      expect(dream.analysis_status).to eq("failed")
      expect(dream.content).to eq("音声解析中...")
      expect(dream.edit_version).to eq(0)
    end

    it "書き起こしを待つ間に夢が削除されても、例外を外へ出さない" do
      stub_audio(result) { Dream.find(dream.id).destroy! }

      expect { described_class.new.perform(dream.id) }.not_to raise_error
      expect(Dream.exists?(dream.id)).to be(false)
    end
  end

  # A1a-2: A1b のために request_id を受け取れるようにしただけで、動きは変えない。
  describe "未使用の引数 request_id（A1a-2）" do
    include ActiveJob::TestHelper

    let!(:dream) { create(:dream, user: user, content: "そらをとぶゆめをみた。") }
    let(:analysis) { { analysis: "そらをとぶ夢は自由の象徴です。", emotion_tags: ["たのしい"] } }
    let(:request_id) { "0b8c1f8e-6f7e-4c1a-9d3a-2a4f5b6c7d8e" }

    around do |example|
      original = ActiveJob::Base.queue_adapter
      ActiveJob::Base.queue_adapter = :test
      example.run
    ensure
      ActiveJob::Base.queue_adapter = original
    end

    def analysis_request_values(dream)
      dream.reload.attributes.slice(*Dream::ANALYSIS_REQUEST_COLUMNS).values
    end

    it "request_id を渡しても渡さなくても、同じ結果で AI 呼び出しは1回ずつ" do
      other = create(:dream, user: user, content: "そらをとぶゆめをみた。")
      allow(DreamAnalysisService).to receive(:analyze).and_return(analysis)

      described_class.new.perform(dream.id, mode: AnalyzeDreamJob::MODE_TEXT)
      described_class.new.perform(other.id, mode: AnalyzeDreamJob::MODE_TEXT, request_id: request_id)

      expect(DreamAnalysisService).to have_received(:analyze).twice
      [dream, other].each do |d|
        d.reload
        expect(d.analysis_status).to eq("done")
        expect(d.analysis_json).to include("analysis" => "そらをとぶ夢は自由の象徴です。")
      end
    end

    it "A1a では依頼の4列を読み書きしない（すべて NULL のまま）" do
      allow(DreamAnalysisService).to receive(:analyze).and_return(analysis)

      described_class.new.perform(dream.id, mode: AnalyzeDreamJob::MODE_TEXT, request_id: request_id)

      expect(dream.reload.analysis_status).to eq("done")
      expect(analysis_request_values(dream)).to all(be_nil)
    end

    it "古い形のジョブ（位置引数だけ・mode なし）もそのまま動く" do
      allow(DreamAnalysisService).to receive(:analyze).and_return(analysis)

      perform_enqueued_jobs { described_class.perform_later(dream.id) }

      expect(DreamAnalysisService).to have_received(:analyze).once
      expect(dream.reload.analysis_status).to eq("done")
    end

    it "ActiveJob のリトライを通しても request_id は引き継がれ、2回失敗して3回目に成功する" do
      calls = 0
      allow(DreamAnalysisService).to receive(:analyze) do
        calls += 1
        raise StandardError, "x" if calls < 3

        analysis
      end
      seen_request_ids = []
      allow_any_instance_of(described_class).to receive(:perform).and_wrap_original do |original, *args, **kwargs|
        seen_request_ids << kwargs[:request_id]
        original.call(*args, **kwargs)
      end

      perform_enqueued_jobs do
        described_class.perform_later(dream.id, mode: AnalyzeDreamJob::MODE_TEXT, request_id: request_id)
      end

      expect(calls).to eq(3)
      expect(seen_request_ids).to eq([request_id] * 3)
      expect(dream.reload.analysis_status).to eq("done")
      expect(analysis_request_values(dream)).to all(be_nil)
    end
  end
end
