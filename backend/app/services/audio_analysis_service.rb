# frozen_string_literal: true

require "openai"

class AudioAnalysisService
  class TranscriptionError < StandardError; end
  class AnalysisError < StandardError; end

  # 送ったあとで答えを待ちきれなかったもの（OpenAI 側では処理が終わって課金されたかもしれない）
  TIMEOUT_ERRORS = [Faraday::TimeoutError, Net::ReadTimeout, Net::OpenTimeout].freeze

  def initialize(file_source, age_group: "child", analysis_tone: "auto")
    @file_source = file_source
    @age_group = age_group
    @analysis_tone = analysis_tone
    @client = $openai_client
  end

  CONFIG_MISSING_MESSAGE = "AI分析サービスの設定が不足しています。時間をおいてもう一度お試しください。"

  def call
    return { error: CONFIG_MISSING_MESSAGE } unless @client

    transcript_text = transcribe
    analysis_data = analyze(transcript_text)

    {
      transcript: transcript_text,
      analysis: analysis_data[:analysis],
      emotion_tags: analysis_data[:emotion_tags]
    }
  end

  # 書き起こしだけを行う（Whisper / gpt-transcribe の課金はここ）。
  # ジョブは書き起こしを先に保存し、リトライでは書き起こしをやり直さない。
  def transcribe
    raise TranscriptionError, CONFIG_MISSING_MESSAGE unless @client

    validate_file!
    transcribe_audio
  end

  # 書き起こした文を分析する（チャットの課金はここ）
  def analyze(transcript_text)
    raise AnalysisError, CONFIG_MISSING_MESSAGE unless @client

    analyze_transcript(transcript_text)
  end

  private

  def validate_file!
    is_valid =
      if @file_source.respond_to?(:tempfile)
        true
      elsif @file_source.is_a?(File) || @file_source.class.name == "Tempfile"
        true
      elsif @file_source.is_a?(String) && File.exist?(@file_source)
        true
      else
        false
      end

    raise ArgumentError, "有効な音声ファイルが見つかりませんでした。" unless is_valid
  end

  def transcribe_audio
    # ActiveStorageの open メソッドから渡されるオブジェクトや、
    # UploadedFile, File オブジェクトなど、ソースの多様性を吸収する
    
    # 拡張子の決定ロジック
    filename = if @file_source.respond_to?(:original_filename)
                 @file_source.original_filename
               elsif @file_source.respond_to?(:path)
                 File.basename(@file_source.path)
               else
                 "audio.webm"
               end
    
    extension = File.extname(filename)
    extension = ".webm" if extension.blank?

    Tempfile.create(["upload", extension]) do |temp_file|
      temp_file.binmode

      # IOストリームの取得ロジック
      source_io = if @file_source.respond_to?(:tempfile)
                    # ActionDispatch::Http::UploadedFile の場合
                    @file_source.tempfile
                  else
                    # File, Tempfile, または IOライクなオブジェクトの場合
                    @file_source
                  end

      source_io.rewind if source_io.respond_to?(:rewind)
      IO.copy_stream(source_io, temp_file)
      temp_file.rewind

      model = OpenAiModels.transcribe_model
      response, duration_ms = OpenAiModels.timed do
        @client.audio.transcribe(parameters: OpenAiModels.transcription_parameters(file: temp_file, model: model))
      end
      OpenAiModels.log_usage(feature: :audio_transcription, model: model, response: response, duration_ms: duration_ms)

      transcript = response.is_a?(Hash) ? response["text"].to_s.strip : nil
      raise TranscriptionError, "文字起こしに失敗しました" if transcript.blank?

      transcript
    end
  end

  def analyze_transcript(text)
    system_prompt = TonePromptBuilder.build(age_group: @age_group, analysis_tone: @analysis_tone)

    model = OpenAiModels.chat_model
    response, duration_ms = OpenAiModels.timed do
      @client.chat(parameters: OpenAiModels.chat_parameters(
        model: model,
        messages: [
          { role: "system", content: system_prompt },
          { role: "user", content: "夢の内容: #{text}" }
        ],
        temperature: 0.7,
        # 以前は上限なし。推論モデルでは枠が必須なので、夢分析と同じ 600 にそろえる
        max_tokens: 600,
        schema: OpenAiModels::Schemas::DREAM_ANALYSIS
      ))
    end
    OpenAiModels.log_usage(feature: :audio_analysis, model: model, response: response, duration_ms: duration_ms)

    content, empty_category = OpenAiModels.extract_chat_content(response)
    if content.nil?
      AiErrorLog.error(feature: :audio_analysis, category: empty_category)
      raise AnalysisError, "分析結果の解析に失敗しました。"
    end

    begin
      parsed = JSON.parse(content)
    rescue JSON::ParserError => e
      # e.message には壊れた応答（書き起こしの言い換え）が入るので出さない
      AiErrorLog.error(feature: :audio_analysis, category: :invalid_json, error: e, response_length: content.length)
      # cause: nil にしないと、本文の一部を message に持つ ParserError が cause として残り、
      # ジョブが投げ直したときに Sentry の例外の連なりへ送られる
      raise AnalysisError, "分析結果の解析に失敗しました。", cause: nil
    end

    unless parsed.is_a?(Hash)
      AiErrorLog.error(feature: :audio_analysis, category: :unexpected_shape, response_length: content.length)
      raise AnalysisError, "分析結果の解析に失敗しました。"
    end

    {
      analysis: parsed["analysis"].to_s,
      emotion_tags: Array(parsed["emotion_tags"])
    }
  rescue *TIMEOUT_ERRORS
    # 時間切れはジョブ側で「結果不明」として扱う（枠は返さない）。中身を持たないのでそのまま投げる
    raise
  rescue OpenAI::Error, Faraday::Error => e
    AiErrorLog.error(feature: :audio_analysis, category: :api_error, error: e)
    # OpenAI::Error の message にも応答が入りうるので、cause に残さない
    raise AnalysisError, "AIとの通信に失敗しました。", cause: nil
  end
end
