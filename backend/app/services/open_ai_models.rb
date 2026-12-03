# frozen_string_literal: true

# OpenAI のモデル名と、モデルごとに違う API の引数を1か所にまとめる窓口。
#
# 【なぜ必要か】gpt-4o-mini は 2027-01-14、whisper-1 は 2027-02-26 に終了する。
# 後継の gpt-6-luna（推論モデル）と gpt-transcribe は、引数の形が少し違う。
#   - 推論モデル: max_tokens ではなく max_completion_tokens。推論トークンもこの枠を使うので、
#     枠が小さいと本文が空のまま終わる（finish_reason: "length"）。temperature は送らない。
#   - gpt-transcribe: language ではなく languages（配列）。
# 呼び出し側（3つのサービス）がモデルの違いを知らなくて済むようにする。
#
# 切り替えは環境変数だけで行う（コードの変更やデプロイの巻き戻しは要らない）:
#   OPENAI_CHAT_MODEL         チャットのモデル（既定 gpt-4o-mini）
#   OPENAI_REASONING_EFFORT   推論モデルの推論の深さ（既定 low）
#   OPENAI_MAX_COMPLETION_TOKENS 推論モデルの出力枠（推論＋本文。既定 2000）
#   OPENAI_TRANSCRIBE_MODEL   書き起こしのモデル（既定 whisper-1）
# 手順は docs/ai-model-switch-runbook.md。
module OpenAiModels
  DEFAULT_CHAT_MODEL = "gpt-4o-mini"
  DEFAULT_TRANSCRIBE_MODEL = "whisper-1"
  DEFAULT_REASONING_EFFORT = "low"
  REASONING_EFFORTS = %w[none minimal low medium high].freeze
  DEFAULT_MAX_COMPLETION_TOKENS = 2000
  TRANSCRIBE_LANGUAGE = "ja"

  # 推論モデルの名前の形（o1/o3/o4-mini、gpt-5 系、gpt-6 系）。
  # gpt-4o / gpt-4.1 系は推論モデルではない。
  REASONING_MODEL_PATTERN = /\A(o\d|gpt-5|gpt-6)/

  # モデル名として受け付ける形。環境変数の打ち間違い（空白・記号）をそのまま送らない。
  MODEL_NAME_PATTERN = /\A[a-z0-9][a-z0-9.\-]*\z/

  module_function

  def chat_model
    pick_model(ENV["OPENAI_CHAT_MODEL"], DEFAULT_CHAT_MODEL)
  end

  def transcribe_model
    pick_model(ENV["OPENAI_TRANSCRIBE_MODEL"], DEFAULT_TRANSCRIBE_MODEL)
  end

  def reasoning_model?(model)
    REASONING_MODEL_PATTERN.match?(model.to_s)
  end

  def reasoning_effort
    value = ENV["OPENAI_REASONING_EFFORT"].to_s.strip
    REASONING_EFFORTS.include?(value) ? value : DEFAULT_REASONING_EFFORT
  end

  def max_completion_tokens
    value = Integer(ENV["OPENAI_MAX_COMPLETION_TOKENS"].to_s, exception: false)
    value&.between?(200, 16_000) ? value : DEFAULT_MAX_COMPLETION_TOKENS
  end

  # JSON で答えさせるチャットの引数。
  # max_tokens / temperature は、従来モデル（gpt-4o-mini など）にだけ付ける。
  def chat_parameters(messages:, max_tokens:, temperature:, model: chat_model)
    params = {
      model: model,
      messages: messages,
      response_format: { type: "json_object" }
    }

    if reasoning_model?(model)
      params[:max_completion_tokens] = [max_completion_tokens, max_tokens].max
      params[:reasoning_effort] = reasoning_effort
    else
      params[:temperature] = temperature
      params[:max_tokens] = max_tokens
    end

    params
  end

  # 書き起こしの引数。whisper-1 は language（文字列）、後継は languages（配列）。
  def transcription_parameters(file:, model: transcribe_model)
    params = { model: model, file: file, response_format: "json" }
    if model.start_with?("whisper")
      params[:language] = TRANSCRIBE_LANGUAGE
    else
      params[:languages] = [TRANSCRIBE_LANGUAGE]
    end
    params
  end

  # チャットの応答から本文を取り出す。空のときは、なぜ空かの分類も返す。
  # 戻り値: [本文 or nil, 分類 or nil]（分類は AiErrorLog の category）
  def extract_chat_content(response)
    choice = response.is_a?(Hash) ? response.dig("choices", 0) : nil
    content = choice.is_a?(Hash) ? choice.dig("message", "content") : nil
    return [content, nil] if content.is_a?(String) && content.strip.present?

    # 推論で枠を使い切ると、本文が空のまま finish_reason が length になる
    category = choice.is_a?(Hash) && choice["finish_reason"] == "length" ? :truncated : :empty_response
    [nil, category]
  end

  # 費用と速度を測るための1行。中身（夢・分析文）は出さず、数だけを出す。
  #   [ai_usage] feature=dream_analysis model=gpt-6-luna prompt_tokens=812 completion_tokens=240 reasoning_tokens=96 duration_ms=1830 finish_reason=stop
  def log_usage(feature:, model:, response:, duration_ms:)
    usage = response.is_a?(Hash) ? response["usage"] : nil
    usage = {} unless usage.is_a?(Hash)
    details = usage["completion_tokens_details"].is_a?(Hash) ? usage["completion_tokens_details"] : {}
    finish_reason = response.is_a?(Hash) ? response.dig("choices", 0, "finish_reason") : nil

    parts = [
      "[ai_usage]",
      "feature=#{safe_token(feature)}",
      "model=#{safe_token(model)}",
      "prompt_tokens=#{integer_or_na(usage['prompt_tokens'])}",
      "completion_tokens=#{integer_or_na(usage['completion_tokens'])}",
      "reasoning_tokens=#{integer_or_na(details['reasoning_tokens'])}",
      "duration_ms=#{integer_or_na(duration_ms)}",
      "finish_reason=#{safe_token(finish_reason)}"
    ]
    Rails.logger.info(parts.join(" "))
  rescue StandardError
    # 計測の失敗で本来の処理を止めない
    nil
  end

  # 経過時間をミリ秒で返しながらブロックを実行する
  def timed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = yield
    [result, ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round]
  end

  def pick_model(value, default)
    name = value.to_s.strip
    MODEL_NAME_PATTERN.match?(name) ? name : default
  end

  def integer_or_na(value)
    value.is_a?(Integer) ? value : "na"
  end

  def safe_token(value)
    text = value.to_s
    text.match?(/\A[a-z0-9_.\-]{1,64}\z/) ? text : "na"
  end

  private_class_method :pick_model, :integer_or_na, :safe_token
end
