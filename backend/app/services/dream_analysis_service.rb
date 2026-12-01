# backend/app/services/dream_analysis_service.rb
require 'openai'

class DreamAnalysisService
  # 夢の内容を分析するクラスメソッド
  # age_group / analysis_tone はユーザー設定から渡す。省略時は子ども向けデフォルト。
  def self.analyze(dream_content, age_group: "child", analysis_tone: "auto")
    begin
      api_key = ENV["OPENAI_API_KEY"].presence
      unless api_key
        Rails.logger.error "DreamAnalysisService: OPENAI_API_KEY is not configured"
        return { error: "AI分析サービスの設定が不足しています。時間をおいてもう一度お試しください。" }
      end

      client = $openai_client || OpenAI::Client.new(access_token: api_key, request_timeout: 55)

      resolved_tone = TonePromptBuilder.resolve_tone(age_group: age_group, analysis_tone: analysis_tone)
      Rails.logger.info("DreamAnalysisService: tone=#{resolved_tone} (age_group=#{age_group}, analysis_tone=#{analysis_tone})")
      system_prompt = TonePromptBuilder.build(age_group: age_group, analysis_tone: analysis_tone)

      response = client.chat(parameters: {
        model: ENV["OPENAI_CHAT_MODEL"].presence || "gpt-4o-mini",
        messages: [
          { role: "system", content: system_prompt },
          { role: "user", content: "夢の内容: #{dream_content}" }
        ],
        temperature: 0.7,
        max_tokens: 600,
        response_format: { type: "json_object" }
      })

      content = response.dig("choices", 0, "message", "content")

      if content.nil?
        # 応答全体（to_json）には分析文が入りうるので出さない
        AiErrorLog.error(feature: :dream_analysis, category: :empty_response)
        return { error: "AIからの応答が空でした。APIキーを確認してください。" }
      end

      begin
        parsed = JSON.parse(content)
      rescue JSON::ParserError => e
        # e.message には壊れた応答の一部（分析文）が入るので出さない。長さだけ残す
        AiErrorLog.error(feature: :dream_analysis, category: :invalid_json, error: e, response_length: content.length)
        return { error: "AIからの応答が不正な形式でした。" }
      end

      unless parsed.is_a?(Hash)
        AiErrorLog.error(feature: :dream_analysis, category: :unexpected_shape, response_length: content.length)
        return { error: "AIによる分析結果の解析に失敗しました。" }
      end

      {
        analysis: parsed["analysis"].to_s.presence || "AI分析結果を取得できませんでした。",
        emotion_tags: parsed["emotion_tags"].is_a?(Array) ? parsed["emotion_tags"].map(&:to_s) : []
      }

    rescue OpenAI::Error => e
      AiErrorLog.error(feature: :dream_analysis, category: :api_error, error: e)
      { error: "AIサービスとの通信に失敗しました。" }
    rescue StandardError => e
      # message は入力や応答を含みうるので、例外クラスだけを残す
      AiErrorLog.error(feature: :dream_analysis, category: :unexpected_error, error: e)
      { error: "分析中に予期せぬエラーが発生しました。" }
    end
  end
end
