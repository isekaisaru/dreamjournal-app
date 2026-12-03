require "rails_helper"

# 3つのサービスが、モデルを切り替えたときに正しい引数で OpenAI を呼び、
# 推論モデル特有の応答（本文が空・推論トークン）を安全に扱うことをモックで確かめる。
RSpec.describe "AI モデル切り替え（モック）" do
  let(:chat_client) { double("OpenAI::Client") }
  let(:json_body) { { analysis: "そらをとぶ夢は自由の印です。", emotion_tags: ["たのしい"] }.to_json }
  let(:ok_response) do
    {
      "choices" => [{ "message" => { "content" => json_body }, "finish_reason" => "stop" }],
      "usage" => { "prompt_tokens" => 500, "completion_tokens" => 180, "completion_tokens_details" => { "reasoning_tokens" => 60 } }
    }
  end
  let(:truncated_response) do
    {
      "choices" => [{ "message" => { "content" => "" }, "finish_reason" => "length" }],
      "usage" => { "prompt_tokens" => 500, "completion_tokens" => 2000, "completion_tokens_details" => { "reasoning_tokens" => 2000 } }
    }
  end

  around do |example|
    saved_client = $openai_client
    saved_model = ENV["OPENAI_CHAT_MODEL"]
    $openai_client = chat_client
    example.run
  ensure
    $openai_client = saved_client
    saved_model.nil? ? ENV.delete("OPENAI_CHAT_MODEL") : ENV["OPENAI_CHAT_MODEL"] = saved_model
  end

  def capture_logs
    lines = []
    %i[info warn error].each { |level| allow(Rails.logger).to receive(level) { |line = nil, &blk| lines << (line || blk&.call).to_s } }
    lines
  end

  describe DreamAnalysisService do
    it "gpt-6-luna では max_completion_tokens と reasoning_effort で呼び、結果を返す" do
      ENV["OPENAI_CHAT_MODEL"] = "gpt-6-luna"
      sent = nil
      allow(chat_client).to receive(:chat) { |parameters:| sent = parameters; ok_response }

      result = DreamAnalysisService.analyze("そらをとぶゆめ")

      expect(result).to eq(analysis: "そらをとぶ夢は自由の印です。", emotion_tags: ["たのしい"])
      expect(sent).to include(model: "gpt-6-luna", max_completion_tokens: 2000, reasoning_effort: "low")
      expect(sent).not_to have_key(:max_tokens)
      expect(sent).not_to have_key(:temperature)
    end

    it "gpt-4o-mini（既定）では今までどおり max_tokens と temperature で呼ぶ" do
      ENV.delete("OPENAI_CHAT_MODEL")
      sent = nil
      allow(chat_client).to receive(:chat) { |parameters:| sent = parameters; ok_response }

      DreamAnalysisService.analyze("そらをとぶゆめ")

      expect(sent).to include(model: "gpt-4o-mini", max_tokens: 600, temperature: 0.7)
    end

    it "推論で枠を使い切って本文が空なら、固定文言のエラーにして truncated を記録する" do
      ENV["OPENAI_CHAT_MODEL"] = "gpt-6-luna"
      allow(chat_client).to receive(:chat).and_return(truncated_response)
      lines = capture_logs

      result = DreamAnalysisService.analyze("そらをとぶゆめ")

      expect(result[:error]).to be_present
      expect(lines.join("\n")).to include("category=truncated")
      expect(lines.join("\n")).to include("reasoning_tokens=2000")
    end

    it "時間切れは結果不明（outcome_unknown）として返す" do
      allow(chat_client).to receive(:chat).and_raise(Faraday::TimeoutError)

      result = DreamAnalysisService.analyze("そらをとぶゆめ")

      expect(result).to include(outcome_unknown: true)
      expect(result[:error]).to be_present
    end

    it "モデルの終了などで 4xx が返っても、固定文言のエラーにする（落ちない）" do
      allow(chat_client).to receive(:chat).and_raise(Faraday::BadRequestError.new("the server responded with status 400"))
      lines = capture_logs

      result = DreamAnalysisService.analyze("そらをとぶゆめ")

      expect(result).to eq(error: "AIサービスとの通信に失敗しました。")
      expect(lines.join("\n")).to include("category=api_error error_class=Faraday::BadRequestError")
    end
  end

  describe MonthlySummaryService do
    let(:user) { create(:user) }

    before { create(:dream, user: user, created_at: Time.zone.local(2026, 11, 10)) }

    it "gpt-6-luna の引数で呼び、本文が空なら固定文言を返す" do
      ENV["OPENAI_CHAT_MODEL"] = "gpt-6-luna"
      sent = nil
      allow(chat_client).to receive(:chat) { |parameters:| sent = parameters; truncated_response }

      result = MonthlySummaryService.generate(user, "2026-11")

      expect(result).to eq(error: "AIからの応答が空でした。")
      expect(sent).to include(max_completion_tokens: 2000, reasoning_effort: "low")
      expect(sent).not_to have_key(:temperature)
    end
  end

  describe AudioAnalysisService do
    let(:audio_client) { double("audio") }
    let(:file) do
      Tempfile.new(["dream", ".webm"]).tap { |f| f.write("fake"); f.rewind }
    end

    before { allow(chat_client).to receive(:audio).and_return(audio_client) }
    after { file.close! }

    around do |example|
      saved = ENV["OPENAI_TRANSCRIBE_MODEL"]
      example.run
    ensure
      saved.nil? ? ENV.delete("OPENAI_TRANSCRIBE_MODEL") : ENV["OPENAI_TRANSCRIBE_MODEL"] = saved
    end

    it "gpt-transcribe では languages: [\"ja\"] で書き起こし、gpt-6-luna で分析する" do
      ENV["OPENAI_TRANSCRIBE_MODEL"] = "gpt-transcribe"
      ENV["OPENAI_CHAT_MODEL"] = "gpt-6-luna"
      sent_audio = nil
      sent_chat = nil
      allow(audio_client).to receive(:transcribe) { |parameters:| sent_audio = parameters; { "text" => " うみのゆめ " } }
      allow(chat_client).to receive(:chat) { |parameters:| sent_chat = parameters; ok_response }

      result = AudioAnalysisService.new(file).call

      expect(result).to include(transcript: "うみのゆめ", analysis: "そらをとぶ夢は自由の印です。")
      expect(sent_audio).to include(model: "gpt-transcribe", languages: ["ja"], response_format: "json")
      expect(sent_audio).not_to have_key(:language)
      expect(sent_chat).to include(model: "gpt-6-luna", reasoning_effort: "low")
    end

    it "whisper-1（既定）では今までどおり language: \"ja\" で書き起こす" do
      ENV.delete("OPENAI_TRANSCRIBE_MODEL")
      sent_audio = nil
      allow(audio_client).to receive(:transcribe) { |parameters:| sent_audio = parameters; { "text" => "うみ" } }

      AudioAnalysisService.new(file).transcribe

      expect(sent_audio).to include(model: "whisper-1", language: "ja")
    end

    it "分析の本文が空（推論で枠切れ）なら AnalysisError（固定文言・cause なし）にする" do
      allow(chat_client).to receive(:chat).and_return(truncated_response)

      expect { AudioAnalysisService.new(file).analyze("うみのゆめ") }
        .to raise_error(AudioAnalysisService::AnalysisError, "分析結果の解析に失敗しました。") { |e| expect(e.cause).to be_nil }
    end

    it "HTTP の 4xx/5xx（Faraday::Error）も AnalysisError にまとめ、cause に残さない" do
      allow(chat_client).to receive(:chat).and_raise(Faraday::ServerError.new("the server responded with status 500"))

      expect { AudioAnalysisService.new(file).analyze("うみのゆめ") }
        .to raise_error(AudioAnalysisService::AnalysisError) { |e| expect(e.cause).to be_nil }
    end

    it "時間切れはそのまま投げ、ジョブが結果不明として扱えるようにする" do
      allow(chat_client).to receive(:chat).and_raise(Faraday::TimeoutError)

      expect { AudioAnalysisService.new(file).analyze("うみのゆめ") }.to raise_error(Faraday::TimeoutError)
    end
  end
end
