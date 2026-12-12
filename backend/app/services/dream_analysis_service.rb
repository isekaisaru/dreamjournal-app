# backend/app/services/dream_analysis_service.rb
require 'openai'

class DreamAnalysisService
  # 送ったあとで答えを待ちきれなかったもの（OpenAI 側では処理が終わっているかもしれない）
  TIMEOUT_ERRORS = [Faraday::TimeoutError, Net::ReadTimeout, Net::OpenTimeout].freeze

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

      model = OpenAiModels.chat_model
      response, duration_ms = OpenAiModels.timed do
        client.chat(parameters: OpenAiModels.chat_parameters(
          model: model,
          messages: [
            { role: "system", content: system_prompt },
            { role: "user", content: "夢の内容: #{dream_content}" }
          ],
          temperature: 0.7,
          max_tokens: 600,
          schema: OpenAiModels::Schemas::DREAM_ANALYSIS
        ))
      end
      OpenAiModels.log_usage(feature: :dream_analysis, model: model, response: response, duration_ms: duration_ms)

      content, empty_category = OpenAiModels.extract_chat_content(response)

      if content.nil?
        # 応答全体（to_json）には分析文が入りうるので出さない
        AiErrorLog.error(feature: :dream_analysis, category: empty_category)
        return { error: "AIからの応答が空でした。時間をおいてもう一度お試しください。" }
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

    rescue *TIMEOUT_ERRORS => e
      # 時間切れは OpenAI 側で処理が終わっている（課金された）かもしれない。結果不明として枠は返さない
      AiErrorLog.error(feature: :dream_analysis, category: :timeout, error: e)
      { error: "AIの応答に時間がかかりすぎました。時間をおいてもう一度お試しください。", outcome_unknown: true }
    rescue OpenAI::Error, Faraday::Error => e
      AiErrorLog.error(feature: :dream_analysis, category: :api_error, error: e)
      { error: "AIサービスとの通信に失敗しました。" }
    rescue StandardError => e
      # message は入力や応答を含みうるので、例外クラスだけを残す
      AiErrorLog.error(feature: :dream_analysis, category: :unexpected_error, error: e)
      { error: "分析中に予期せぬエラーが発生しました。" }
    end
  end
end
