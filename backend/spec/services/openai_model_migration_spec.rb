require "rails_helper"

# gpt-4o-mini → gpt-6-luna、whisper-1 → gpt-transcribe の切り替えで「アプリが壊れないか」を、
# 本物の ruby-openai クライアント＋ Faraday のテスト用アダプタで確かめる。
# 送る HTTP の中身（JSON / multipart）と、返ってきた応答の扱いまでを通しで見る。OpenAI には一度もつながない。
RSpec.describe "OpenAI モデル移行（モック）" do
  ENV_KEYS = %w[OPENAI_CHAT_MODEL OPENAI_TRANSCRIBE_MODEL OPENAI_REASONING_EFFORT
                OPENAI_MAX_COMPLETION_TOKENS OPENAI_CHAT_RESPONSE_FORMAT].freeze

  around do |example|
    saved_env = ENV_KEYS.to_h { |k| [k, ENV[k]] }
    saved_client = $openai_client
    ENV_KEYS.each { |k| ENV.delete(k) }
    example.run
  ensure
    saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    $openai_client = saved_client
  end

  let(:stubs) { Faraday::Adapter::Test::Stubs.new }
  let(:requests) { [] }
  let(:client) do
    OpenAI::Client.new(access_token: "test-key", request_timeout: 5) { |f| f.adapter(:test, stubs) }
  end

  before { $openai_client = client }

  after { stubs.verify_stubbed_calls }

  # Chat Completions の応答を作る（中身は合成の文。実在の夢ではない）
  def chat_response(content:, finish_reason: "stop", refusal: nil, reasoning_tokens: 0)
    {
      "choices" => [{ "index" => 0, "finish_reason" => finish_reason,
                      "message" => { "role" => "assistant", "content" => content, "refusal" => refusal } }],
      "usage" => { "prompt_tokens" => 300, "completion_tokens" => 120 + reasoning_tokens,
                   "completion_tokens_details" => { "reasoning_tokens" => reasoning_tokens } }
    }
  end

  def stub_chat(response, status: 200)
    stubs.post("/v1/chat/completions") do |env|
      requests << JSON.parse(env.body)
      [status, { "Content-Type" => "application/json" }, response.to_json]
    end
  end

  let(:valid_json) { { analysis: "うみのゆめは、こころのおくを あらわすよ。", emotion_tags: ["ふしぎ"] }.to_json }

  describe "夢の分析（DreamAnalysisService）" do
    it "既定（gpt-4o-mini）は今までどおり max_tokens・temperature・json_object を送る" do
      stub_chat(chat_response(content: valid_json))

      result = DreamAnalysisService.analyze("合成の夢")

      expect(result).to eq(analysis: "うみのゆめは、こころのおくを あらわすよ。", emotion_tags: ["ふしぎ"])
      body = requests.last
      expect(body).to include("model" => "gpt-4o-mini", "max_tokens" => 600, "temperature" => 0.7,
                              "response_format" => { "type" => "json_object" })
      expect(body).not_to have_key("max_completion_tokens")
      expect(body).not_to have_key("reasoning_effort")
    end

    it "gpt-6-luna では max_completion_tokens と reasoning_effort を送り、max_tokens と temperature は送らない" do
      ENV["OPENAI_CHAT_MODEL"] = "gpt-6-luna"
      stub_chat(chat_response(content: valid_json, reasoning_tokens: 200))

      result = DreamAnalysisService.analyze("合成の夢")

      expect(result[:analysis]).to be_present
      body = requests.last
      expect(body).to include("model" => "gpt-6-luna", "max_completion_tokens" => 2000, "reasoning_effort" => "low")
      expect(body).not_to have_key("max_tokens")
      expect(body).not_to have_key("temperature")
    end

    it "推論で枠を使い切って本文が空（finish_reason=length）なら、固定文言で失敗し truncated を記録する" do
      ENV["OPENAI_CHAT_MODEL"] = "gpt-6-luna"
      stub_chat(chat_response(content: "", finish_reason: "length", reasoning_tokens: 2000))
      allow(AiErrorLog).to receive(:error)

      result = DreamAnalysisService.analyze("合成の夢")

      expect(result).to eq(error: "AIからの応答が空でした。時間をおいてもう一度お試しください。")
      expect(result).not_to have_key(:outcome_unknown)
      expect(AiErrorLog).to have_received(:error).with(feature: :dream_analysis, category: :truncated)
    end

    it "OPENAI_CHAT_RESPONSE_FORMAT=json_schema なら Structured Outputs（strict）で送る" do
      ENV["OPENAI_CHAT_MODEL"] = "gpt-6-luna"
      ENV["OPENAI_CHAT_RESPONSE_FORMAT"] = "json_schema"
      stub_chat(chat_response(content: valid_json))

      expect(DreamAnalysisService.analyze("合成の夢")[:emotion_tags]).to eq(["ふしぎ"])
      format = requests.last["response_format"]
      expect(format["type"]).to eq("json_schema")
      expect(format.dig("json_schema", "name")).to eq("dream_analysis")
      expect(format.dig("json_schema", "strict")).to be true
      expect(format.dig("json_schema", "schema", "required")).to eq(%w[analysis emotion_tags])
      expect(format.dig("json_schema", "schema", "additionalProperties")).to be false
    end

    it "Structured Outputs でモデルが断った（refusal）ときは、断りの文を出さず refusal として失敗する" do
      ENV["OPENAI_CHAT_RESPONSE_FORMAT"] = "json_schema"
      stub_chat(chat_response(content: nil, refusal: "合成の断り文"))
      logged = []
      allow(Rails.logger).to receive(:error) { |line| logged << line }

      result = DreamAnalysisService.analyze("合成の夢")

      expect(result[:error]).to be_present
      expect(logged.join).to include("category=refusal")
      expect(logged.join).not_to include("合成の断り文")
    end

    it "luna が json_object を受け付けず 400 を返しても、固定文言で失敗する（中身はログに出さない）" do
      ENV["OPENAI_CHAT_MODEL"] = "gpt-6-luna"
      stub_chat({ "error" => { "message" => "合成のエラー本文", "type" => "invalid_request_error" } }, status: 400)
      logged = []
      allow(Rails.logger).to receive(:error) { |line| logged << line }

      result = DreamAnalysisService.analyze("合成の夢")

      expect(result).to eq(error: "AIサービスとの通信に失敗しました。")
      expect(logged.join).to include("category=api_error")
      expect(logged.join).not_to include("合成のエラー本文")
    end
  end

  describe "月のまとめ（MonthlySummaryService）" do
    let(:user) { create(:user) }

    before { create(:dream, user: user, created_at: Time.zone.local(2026, 11, 10), analysis_json: { "analysis" => "合成" }) }

    it "gpt-6-luna＋json_schema で、まとめの形（summary）だけを求める" do
      ENV["OPENAI_CHAT_MODEL"] = "gpt-6-luna"
      ENV["OPENAI_CHAT_RESPONSE_FORMAT"] = "json_schema"
      stub_chat(chat_response(content: { summary: "たくさん きろくできたね。" }.to_json))

      expect(MonthlySummaryService.generate(user, "2026-11")).to eq(summary: "たくさん きろくできたね。")
      body = requests.last
      expect(body.dig("response_format", "json_schema", "name")).to eq("monthly_summary")
      expect(body).to include("max_completion_tokens" => 2000)
      expect(body).not_to have_key("max_tokens")
    end

    it "本文が空で length なら固定文言で失敗する" do
      ENV["OPENAI_CHAT_MODEL"] = "gpt-6-luna"
      stub_chat(chat_response(content: nil, finish_reason: "length"))

      expect(MonthlySummaryService.generate(user, "2026-11")).to eq(error: "AIからの応答が空でした。")
    end
  end

  describe "音声（AudioAnalysisService の書き起こし）" do
    let(:audio) { Tempfile.new(["dream", ".webm"]).tap { |f| f.write("fake audio"); f.rewind } }

    after { audio.close! }

    def stub_transcription(response)
      stubs.post("/v1/audio/transcriptions") do |env|
        body = env.body
        requests << (body.respond_to?(:read) ? body.read : body.to_s)
        [200, { "Content-Type" => "application/json" }, response.to_json]
      end
    end

    # multipart の欄の名前を取り出す（name="..."）
    def form_fields(raw)
      raw.scan(/name="([^"]+)"/).flatten
    end

    it "既定（whisper-1）は language=ja を送り、languages は送らない" do
      stub_transcription({ "text" => "うみのゆめ", "usage" => { "type" => "duration", "seconds" => 3 } })

      expect(AudioAnalysisService.new(audio).transcribe).to eq("うみのゆめ")
      raw = requests.last
      expect(form_fields(raw)).to include("model", "file", "response_format", "language")
      expect(form_fields(raw)).not_to include("languages[]")
      expect(raw).to include("whisper-1")
    end

    it "gpt-transcribe は languages[]=ja（配列）と response_format=json を送り、language は送らない" do
      ENV["OPENAI_TRANSCRIBE_MODEL"] = "gpt-transcribe"
      stub_transcription({ "text" => "うみのゆめ", "languages" => [{ "code" => "ja" }],
                           "usage" => { "type" => "tokens", "input_tokens" => 40, "output_tokens" => 8 } })

      expect(AudioAnalysisService.new(audio).transcribe).to eq("うみのゆめ")
      raw = requests.last
      fields = form_fields(raw)
      expect(fields).to include("model", "file", "response_format", "languages[]")
      expect(fields).not_to include("language")
      expect(raw).to match(/name="languages\[\]"\r\n\r\nja\r\n/)
      expect(raw).to match(/name="response_format"\r\n\r\njson\r\n/)
    end

    it "gpt-transcribe が言語を判定できず languages: [] を返しても、本文があれば成功する" do
      ENV["OPENAI_TRANSCRIBE_MODEL"] = "gpt-transcribe"
      stub_transcription({ "text" => "うみのゆめ", "languages" => [] })

      expect(AudioAnalysisService.new(audio).transcribe).to eq("うみのゆめ")
    end

    it "本文が空なら TranscriptionError（ジョブがリトライし、最後に枠を返す）" do
      ENV["OPENAI_TRANSCRIBE_MODEL"] = "gpt-transcribe"
      stub_transcription({ "text" => "", "languages" => [] })

      expect { AudioAnalysisService.new(audio).transcribe }.to raise_error(AudioAnalysisService::TranscriptionError)
    end

    it "usage はモデルごとに名前が違っても、同じ1行（[ai_usage]）で数だけを残す" do
      ENV["OPENAI_TRANSCRIBE_MODEL"] = "gpt-transcribe"
      stub_transcription({ "text" => "うみのゆめ",
                           "usage" => { "type" => "tokens", "input_tokens" => 40, "output_tokens" => 8 } })
      logged = []
      allow(Rails.logger).to receive(:info) { |line| logged << line }

      AudioAnalysisService.new(audio).transcribe

      line = logged.find { |l| l.to_s.start_with?("[ai_usage]") }
      expect(line).to include("model=gpt-transcribe", "prompt_tokens=40", "completion_tokens=8")
      expect(line).not_to include("うみのゆめ")
    end
  end

  describe "音声の分析（AudioAnalysisService#analyze）" do
    it "gpt-6-luna で本文が空なら AnalysisError（ジョブのリトライ→3回失敗で枠を返す経路へ）" do
      ENV["OPENAI_CHAT_MODEL"] = "gpt-6-luna"
      stub_chat(chat_response(content: "", finish_reason: "length", reasoning_tokens: 2000))
      allow(AiErrorLog).to receive(:error)

      expect { AudioAnalysisService.new("unused").analyze("合成の書き起こし") }
        .to raise_error(AudioAnalysisService::AnalysisError)
      expect(AiErrorLog).to have_received(:error).with(feature: :audio_analysis, category: :truncated)
      expect(requests.last).to include("max_completion_tokens" => 2000)
    end
  end
end
