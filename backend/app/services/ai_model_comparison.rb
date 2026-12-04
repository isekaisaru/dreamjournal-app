# frozen_string_literal: true

# 後継モデルへの切り替え前に、今のモデルと後継モデルを「合成の夢」で比べる道具。
# 本物の利用者データは使わない。OpenAI を実際に呼ぶ（課金される）ので、
# rake タスク ai:compare_models から、明示の確認（CONFIRM=yes）付きでだけ動かす。
#
# 測るもの（1回ごと）: JSON として読めたか / 本文が空でないか（finish_reason）/
# 入力・出力・推論トークン / 秒数。最後にモデルごとの合計と概算の費用を出す。
# 出力に夢の文や分析文は出さない（数だけ）。
class AiModelComparison
  # 合成の夢（実在の利用者の夢ではない）
  SYNTHETIC_DREAMS = [
    "そらをとんで がっこうの うえを まわった。かぜが きもちよかった。",
    "おおきな いぬに おいかけられて、いえの なかに にげこんだ。",
    "知らない駅で電車を待っていたが、いつまでも電車が来なかった。",
    "海の底を歩いていて、光るさかなが道をおしえてくれた。",
    "テストの日なのに、えんぴつが ぜんぶ おれていた。",
    "祖母の家の台所で、昔の友だちと一緒にカレーを作った。",
    "エレベーターが止まらずに、ずっと上へ上へとのぼっていった。",
    "雪の森で、しゃべる きつねと かくれんぼを した。",
    "大事な発表の直前に、資料が白紙になっていることに気づいた。",
    "宇宙人が庭に来て、いっしょに星まで旅をした。とても楽しかった。"
  ].freeze

  # 1M トークンあたりの米ドル。gpt-6-luna は 2026-11-30 にモデルページで確認。
  # gpt-4o-mini は以前の公開価格（今回は料金ページ未確認）。変わったら直す。載っていないモデルは "?"
  PRICES_PER_MILLION = {
    "gpt-6-luna" => { input: 0.10, output: 0.50 },
    "gpt-4o-mini" => { input: 0.15, output: 0.60 }
  }.freeze

  Row = Struct.new(:model, :effort, :ok_json, :empty, :prompt_tokens, :completion_tokens, :reasoning_tokens, :duration_ms,
                   keyword_init: true)

  def initialize(client:, models:, efforts:, runs:, logger: $stdout)
    @client = client
    @models = models
    @efforts = efforts
    @runs = runs
    @out = logger
  end

  def call
    rows = []
    @models.each do |model|
      efforts = OpenAiModels.reasoning_model?(model) ? @efforts : [nil]
      efforts.each do |effort|
        SYNTHETIC_DREAMS.first(@runs).each { |dream| rows << run_once(model, effort, dream) }
      end
    end
    print_summary(rows)
    rows
  end

  private

  def run_once(model, effort, dream)
    params = with_effort(effort) do
      OpenAiModels.chat_parameters(
        model: model,
        messages: [
          { role: "system", content: TonePromptBuilder.build(age_group: "child", analysis_tone: "auto") },
          { role: "user", content: "夢の内容: #{dream}" }
        ],
        max_tokens: 600,
        temperature: 0.7,
        schema: OpenAiModels::Schemas::DREAM_ANALYSIS
      )
    end
    response, duration_ms = OpenAiModels.timed { @client.chat(parameters: params) }
    content, = OpenAiModels.extract_chat_content(response)
    usage = response.is_a?(Hash) && response["usage"].is_a?(Hash) ? response["usage"] : {}

    Row.new(
      model: model, effort: effort, duration_ms: duration_ms,
      ok_json: json_with_keys?(content), empty: content.nil?,
      prompt_tokens: usage["prompt_tokens"].to_i, completion_tokens: usage["completion_tokens"].to_i,
      reasoning_tokens: usage.dig("completion_tokens_details", "reasoning_tokens").to_i
    )
  rescue StandardError => e
    # エラー文は出さず、クラス名だけ
    @out.puts "  #{model} #{effort || '-'}: error_class=#{e.class}"
    Row.new(model: model, effort: effort, ok_json: false, empty: true, prompt_tokens: 0, completion_tokens: 0,
            reasoning_tokens: 0, duration_ms: nil)
  end

  def with_effort(effort)
    return yield if effort.nil?

    saved = ENV["OPENAI_REASONING_EFFORT"]
    ENV["OPENAI_REASONING_EFFORT"] = effort
    yield
  ensure
    if effort
      saved.nil? ? ENV.delete("OPENAI_REASONING_EFFORT") : ENV["OPENAI_REASONING_EFFORT"] = saved
    end
  end

  def json_with_keys?(content)
    return false if content.nil?

    parsed = JSON.parse(content)
    parsed.is_a?(Hash) && parsed["analysis"].is_a?(String) && parsed["analysis"].present? && parsed["emotion_tags"].is_a?(Array)
  rescue JSON::ParserError
    false
  end

  def print_summary(rows)
    @out.puts "model / effort | JSON OK | 空 | 入力tok(平均) | 出力tok(平均) | 推論tok(平均) | 秒(中央値) | 秒(最大) | 1000回あたり$"
    rows.group_by { |r| [r.model, r.effort] }.each do |(model, effort), group|
      durations = group.filter_map(&:duration_ms).sort
      median = durations.empty? ? nil : durations[durations.size / 2]
      avg = ->(attr) { (group.sum(&attr).to_f / group.size).round }
      @out.puts [
        "#{model} / #{effort || '-'}",
        "#{group.count(&:ok_json)}/#{group.size}",
        group.count(&:empty),
        avg.call(:prompt_tokens),
        avg.call(:completion_tokens),
        avg.call(:reasoning_tokens),
        median ? (median / 1000.0).round(2) : "-",
        durations.last ? (durations.last / 1000.0).round(2) : "-",
        cost_per_thousand(model, avg.call(:prompt_tokens), avg.call(:completion_tokens))
      ].join(" | ")
    end
  end

  def cost_per_thousand(model, prompt_tokens, completion_tokens)
    price = PRICES_PER_MILLION[model]
    return "?" unless price

    ((prompt_tokens * price[:input] + completion_tokens * price[:output]) * 1000 / 1_000_000.0).round(3)
  end
end
