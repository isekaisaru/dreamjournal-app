require "rails_helper"

# gpt-4o-mini（2027-01-14 終了）→ gpt-6-luna、whisper-1（2027-02-26 終了）→ gpt-transcribe の切り替えを、
# 環境変数だけで安全に行えることを確かめる。OpenAI には一度もつながない（すべてモック）。
RSpec.describe OpenAiModels do
  around do |example|
    keys = %w[OPENAI_CHAT_MODEL OPENAI_TRANSCRIBE_MODEL OPENAI_REASONING_EFFORT OPENAI_MAX_COMPLETION_TOKENS]
    saved = keys.to_h { |k| [k, ENV[k]] }
    keys.each { |k| ENV.delete(k) }
    example.run
  ensure
    saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  let(:messages) { [{ role: "user", content: "x" }] }

  describe ".chat_model / .transcribe_model" do
    it "環境変数が無ければ今のモデルを使う" do
      expect(described_class.chat_model).to eq("gpt-4o-mini")
      expect(described_class.transcribe_model).to eq("whisper-1")
    end

    it "環境変数で切り替えられる" do
      ENV["OPENAI_CHAT_MODEL"] = "gpt-6-luna"
      ENV["OPENAI_TRANSCRIBE_MODEL"] = "gpt-transcribe"
      expect(described_class.chat_model).to eq("gpt-6-luna")
      expect(described_class.transcribe_model).to eq("gpt-transcribe")
    end

    it "打ち間違い（空白や記号）は送らず、既定に戻す" do
      ENV["OPENAI_CHAT_MODEL"] = "gpt 6 luna; drop"
      expect(described_class.chat_model).to eq("gpt-4o-mini")
    end
  end

  describe ".chat_parameters" do
    it "従来モデルには temperature と max_tokens を付ける" do
      params = described_class.chat_parameters(model: "gpt-4o-mini", messages: messages, max_tokens: 600, temperature: 0.7)
      expect(params).to include(model: "gpt-4o-mini", temperature: 0.7, max_tokens: 600,
                                response_format: { type: "json_object" })
      expect(params).not_to have_key(:max_completion_tokens)
      expect(params).not_to have_key(:reasoning_effort)
    end

    it "推論モデルには max_completion_tokens と reasoning_effort を付け、temperature と max_tokens は送らない" do
      params = described_class.chat_parameters(model: "gpt-6-luna", messages: messages, max_tokens: 600, temperature: 0.7)
      expect(params).to include(model: "gpt-6-luna", max_completion_tokens: 2000, reasoning_effort: "low",
                                response_format: { type: "json_object" })
      expect(params).not_to have_key(:temperature)
      expect(params).not_to have_key(:max_tokens)
    end

    it "推論の深さと枠を環境変数で変えられる（範囲外は既定に戻す）" do
      ENV["OPENAI_REASONING_EFFORT"] = "none"
      ENV["OPENAI_MAX_COMPLETION_TOKENS"] = "4000"
      params = described_class.chat_parameters(model: "gpt-6-luna", messages: messages, max_tokens: 600, temperature: 0.7)
      expect(params).to include(max_completion_tokens: 4000, reasoning_effort: "none")

      ENV["OPENAI_REASONING_EFFORT"] = "ultra"
      ENV["OPENAI_MAX_COMPLETION_TOKENS"] = "10"
      params = described_class.chat_parameters(model: "gpt-6-luna", messages: messages, max_tokens: 600, temperature: 0.7)
      expect(params).to include(max_completion_tokens: 2000, reasoning_effort: "low")
    end

    it "gpt-6-luna に無い minimal や、費用の大きい xhigh / max は送らず low に戻す" do
      %w[minimal xhigh max].each do |value|
        ENV["OPENAI_REASONING_EFFORT"] = value
        params = described_class.chat_parameters(model: "gpt-6-luna", messages: messages, max_tokens: 600, temperature: 0.7)
        expect(params[:reasoning_effort]).to eq("low"), "#{value} は low に戻すはず"
      end
    end

    it "推論モデルかどうかを名前で見分ける" do
      expect(%w[gpt-6-luna gpt-5-mini o4-mini o3].map { |m| described_class.reasoning_model?(m) }).to all(be true)
      expect(%w[gpt-4o-mini gpt-4.1-mini gpt-4o].map { |m| described_class.reasoning_model?(m) }).to all(be false)
    end
  end

  describe ".transcription_parameters" do
    it "whisper-1 は language（文字列）を送る" do
      params = described_class.transcription_parameters(file: :file, model: "whisper-1")
      expect(params).to eq(model: "whisper-1", file: :file, response_format: "json", language: "ja")
    end

    it "gpt-transcribe は languages（配列）を送り、language は送らない" do
      params = described_class.transcription_parameters(file: :file, model: "gpt-transcribe")
      expect(params).to eq(model: "gpt-transcribe", file: :file, response_format: "json", languages: ["ja"])
    end
  end

  describe ".extract_chat_content" do
    it "本文があれば返す" do
      response = { "choices" => [{ "message" => { "content" => "{\"a\":1}" }, "finish_reason" => "stop" }] }
      expect(described_class.extract_chat_content(response)).to eq(["{\"a\":1}", nil])
    end

    it "推論で枠を使い切って本文が空なら truncated に分ける" do
      response = { "choices" => [{ "message" => { "content" => "" }, "finish_reason" => "length" }] }
      expect(described_class.extract_chat_content(response)).to eq([nil, :truncated])
    end

    it "それ以外の空は empty_response" do
      expect(described_class.extract_chat_content({ "choices" => [] })).to eq([nil, :empty_response])
      expect(described_class.extract_chat_content(nil)).to eq([nil, :empty_response])
    end
  end

  describe ".log_usage" do
    it "トークン数と時間だけを出し、本文は出さない" do
      marker = "ZZ夢の印ZZ"
      response = {
        "choices" => [{ "message" => { "content" => marker }, "finish_reason" => "stop" }],
        "usage" => { "prompt_tokens" => 812, "completion_tokens" => 240,
                     "completion_tokens_details" => { "reasoning_tokens" => 96 } }
      }
      lines = []
      allow(Rails.logger).to receive(:info) { |line| lines << line }

      described_class.log_usage(feature: :dream_analysis, model: "gpt-6-luna", response: response, duration_ms: 1830)

      expect(lines.join).to eq(
        "[ai_usage] feature=dream_analysis model=gpt-6-luna prompt_tokens=812 completion_tokens=240 " \
        "reasoning_tokens=96 duration_ms=1830 finish_reason=stop"
      )
      expect(lines.join).not_to include(marker)
    end
  end

  describe "提供終了日の確認（API は呼ばない）" do
    let(:image_model) { "gpt-image-2.6-flare" }

    it "既定のモデルの終了日・後継・残り日数を返す" do
      rows = described_class.model_status(today: Date.new(2026, 12, 3), image_model: image_model).index_by { |r| r[:role] }

      expect(rows[:chat]).to include(model: "gpt-4o-mini", shutdown_on: Date.new(2027, 1, 14), replacement: "gpt-6-luna", days_left: 42)
      expect(rows[:transcribe]).to include(model: "whisper-1", shutdown_on: Date.new(2027, 2, 26), replacement: "gpt-transcribe", days_left: 85)
      expect(rows[:image]).to include(model: "gpt-image-2.6-flare", shutdown_on: nil, days_left: nil)
    end

    it "45日以内のものだけ警告し、終了後は「終了しています」と出す" do
      warnings = described_class.shutdown_warnings(today: Date.new(2026, 12, 3), image_model: image_model)
      expect(warnings.size).to eq(1)
      expect(warnings.first).to include("chat model=gpt-4o-mini", "あと42日", "gpt-6-luna")

      after = described_class.shutdown_warnings(today: Date.new(2027, 1, 15), image_model: image_model)
      expect(after.first).to include("提供終了しています")
    end

    it "後継へ切り替え済みなら警告しない" do
      ENV["OPENAI_CHAT_MODEL"] = "gpt-6-luna"
      ENV["OPENAI_TRANSCRIBE_MODEL"] = "gpt-transcribe"
      expect(described_class.shutdown_warnings(today: Date.new(2027, 2, 20), image_model: image_model)).to eq([])
    end

    it "まだ動いている画像モデル gpt-image-2 を環境変数で指定していたら警告する" do
      warnings = described_class.shutdown_warnings(today: Date.new(2027, 1, 1), image_model: "gpt-image-2")
      expect(warnings.join).to include("image model=gpt-image-2", "gpt-image-2.6-flare")
    end
  end
end
