require 'openai'

class MonthlySummaryService
  SYSTEM_PROMPT = <<~PROMPT.freeze
    あなたはユメログのキャラクター「モルペウス」です。
    ユーザーが1ヶ月間に記録した夢を振り返り、温かくやさしいメッセージを日本語で生成してください。

    ルール：
    - 子どもでも読めるやさしいことばを使う（ひらがな多め）
    - 3〜5文程度のまとまったメッセージにする
    - 夢の内容にある感情・テーマを拾って言及する
    - 記録を続けたことをやさしくほめる
    - 必ずJSON形式で返す: {"summary": "..."}
  PROMPT

  def self.generate(user, year_month)
    year, month = year_month.split('-').map(&:to_i)
    start_date = Time.zone.local(year, month, 1)
    end_date = start_date.end_of_month

    dreams = user.dreams.where(created_at: start_date..end_date).order(:created_at)
    return { error: 'この月に夢がありません。' } if dreams.empty?

    analyzed = dreams.select { |d| d.analysis_json&.dig('analysis').present? }

    dream_entries = if analyzed.any?
      analyzed.first(10).map.with_index(1) do |dream, i|
        analysis = dream.analysis_json['analysis'].to_s.truncate(120)
        "#{i}. 「#{dream.title}」: #{analysis}"
      end
    else
      dreams.first(5).map.with_index(1) do |dream, i|
        "#{i}. 「#{dream.title}」"
      end
    end

    month_label = "#{year}年#{month}月"
    prompt = <<~MSG
      #{month_label}のゆめ記録（#{dreams.count}こ）:
      #{dream_entries.join("\n")}

      この月の夢を振り返って、モルペウスとしてやさしいひとことを送ってください。
    MSG

    client = $openai_client
    unless client
      Rails.logger.error "MonthlySummaryService: OPENAI_API_KEY is not configured"
      return { error: "AI分析サービスの設定が不足しています。時間をおいてもう一度お試しください。" }
    end

    model = OpenAiModels.chat_model
    response, duration_ms = OpenAiModels.timed do
      client.chat(parameters: OpenAiModels.chat_parameters(
        model: model,
        messages: [
          { role: 'system', content: SYSTEM_PROMPT },
          { role: 'user', content: prompt }
        ],
        temperature: 0.8,
        max_tokens: 400,
        schema: OpenAiModels::Schemas::MONTHLY_SUMMARY
      ))
    end
    OpenAiModels.log_usage(feature: :monthly_summary, model: model, response: response, duration_ms: duration_ms)

    content, empty_category = OpenAiModels.extract_chat_content(response)
    if content.nil?
      AiErrorLog.error(feature: :monthly_summary, category: empty_category)
      return { error: 'AIからの応答が空でした。' }
    end

    parsed = JSON.parse(content)
    { summary: parsed['summary'].to_s.presence || '分析結果を取得できませんでした。' }

  rescue JSON::ParserError => e
    # e.message には壊れた応答の一部（夢の振り返り文）が入るので出さない
    AiErrorLog.error(feature: :monthly_summary, category: :invalid_json, error: e, response_length: content&.length)
    { error: 'AIからの応答が不正な形式でした。' }
  rescue OpenAI::Error, Faraday::Error => e
    AiErrorLog.error(feature: :monthly_summary, category: :api_error, error: e)
    { error: 'AIサービスとの通信に失敗しました。' }
  rescue StandardError => e
    AiErrorLog.error(feature: :monthly_summary, category: :unexpected_error, error: e)
    { error: '月次サマリーの生成中にエラーが発生しました。' }
  end
end
