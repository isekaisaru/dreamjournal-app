class AnalyzeDreamJob < ApplicationJob
  queue_as :default

  # AudioDreamsController#create が音声の夢を作るときに入れる仮の本文
  AUDIO_PLACEHOLDER_CONTENT = "音声解析中...".freeze

  # どちらの処理をするかは、ジョブを入れた側が決める。
  #   audio: 音声記録（AudioDreamsController）。音声の枠を予約してから入れる
  #   text:  夢の分析（DreamsController#analyze）。音声が添付されていても書き起こさない
  # nil はこの変更より前に積まれたジョブ用（従来どおり夢の状態で判断する）。
  MODE_AUDIO = "audio".freeze
  MODE_TEXT = "text".freeze

  # 書き起こしを済ませたことの印（analysis_json に一時的に置く）。
  # リトライでは書き起こし（Whisper の課金）をやり直さず、分析だけをやり直す。
  # 分析中（pending）の analysis_json は画面に出ない。完了時に結果で上書きする。
  TRANSCRIPT_STASH_KEY = "pending_transcript".freeze

  # 途中の試行で時間切れ（結果不明）があったことの印。予約の控え（ジョブ引数）に書き、
  # リトライで積み直すときにも残す。最後の試行が別の失敗でも、枠は返さない
  OUTCOME_UNKNOWN_KEY = "outcome_unknown".freeze

  # DB（analysis_json.error）に残す失敗理由は固定文言だけにする。
  # 例外の message には AI の応答や保存しようとした値が入ることがあり、
  # 本人の画面・バックアップ・DB を読める人に中身が漏れるため。
  FAILURE_MESSAGES = {
    no_content: "分析対象の夢の内容がありません。",
    save_failed: "分析は完了しましたが、保存に失敗しました。もう一度お試しください。",
    transcription: "音声の書き起こしに失敗しました。もう一度録音してお試しください。",
    analysis: "音声の分析に失敗しました。時間をおいてもう一度お試しください。",
    timeout: "AIの応答に時間がかかりすぎました。時間をおいてもう一度お試しください。",
    unexpected: "音声解析中に予期せぬエラーが発生しました。時間をおいてもう一度お試しください。",
    enqueue: "音声の解析を始められませんでした。もう一度お試しください。"
  }.freeze

  # 失敗した場合は指数関数的に時間を空けて3回までリトライ。
  # 3回とも失敗したら、予約していた音声の枠を返す（時間切れ＝結果不明のときは返さない）。
  retry_on StandardError, wait: :polynomially_longer, attempts: 3 do |job, error|
    job.send(:retries_exhausted, error)
  end

  # request_id は A1b（分析依頼の ID で実行権を確かめる）のために先に受け取れるようにしておく引数。
  # A1a では使わない。古い形のジョブ（request_id なし）も、新しい形のジョブも同じように動く。
  # 呼び出し側（audio_dreams_controller / dreams#analyze）から渡すのは A1b から。
  def perform(dream_id, mode: nil, reservation: nil, request_id: nil)
    @reservation = AudioUsageQuota::Reservation.from_h(reservation)
    # 前の試行で時間切れがあったか（リトライのジョブ引数で引き継ぐ）
    @outcome_unknown = reservation.is_a?(Hash) && reservation.transform_keys(&:to_s)[OUTCOME_UNKNOWN_KEY] == true
    dream = Dream.find_by(id: dream_id)
    unless dream
      # 待つ間に夢が削除された。AI を呼ぶ前なので枠を返す
      release_audio_slot(:dream_deleted)
      return
    end

    if audio_mode?(dream, mode)
      process_audio_dream(dream)
    elsif dream.content.present? && !awaiting_transcript?(dream)
      process_text_dream(dream)
    else
      dream.mark_failed!(FAILURE_MESSAGES[:no_content])
      release_audio_slot(:no_content)
    end
  end

  private

  def audio_mode?(dream, mode)
    return false if mode == MODE_TEXT
    return dream.audio.attached? if mode == MODE_AUDIO

    # 旧形式のジョブ（mode なし）は、従来どおり夢の状態で判断する
    dream.audio.attached? && awaiting_transcript?(dream)
  end

  def process_audio_dream(dream)
    user = dream.user
    service = nil
    result = nil
    dream.audio.open do |file|
      service = AudioAnalysisService.new(
        file,
        age_group:     user&.age_group     || "child",
        analysis_tone: user&.analysis_tone || "auto"
      )

      transcript = stashed_transcript(dream)
      if transcript.nil?
        # 書き起こし（課金対象）。済んだらすぐに控えを保存し、リトライでやり直さない
        transcript = service.transcribe.to_s.truncate(1000) # Dream.content の上限（1000文字）
        stash_transcript(dream, transcript)
      end

      analysis = service.analyze(transcript)
      result = { transcript: transcript, analysis: analysis[:analysis], emotion_tags: analysis[:emotion_tags] }
    end

    # DB保存 — OpenAI 呼び出し後の保存失敗ではリトライしない
    # （リトライすると同じ音声で再課金される）
    begin
      save_audio_result(dream, result)
    rescue ActiveRecord::RecordNotFound
      # OpenAI を待つ間に夢が削除された。保存先がないので終える（リトライすると再課金される）
      Rails.logger.warn "[AnalyzeDreamJob] dream deleted during audio analysis dream_id=#{dream.id}"
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotSaved => e
      # 検証エラーの文面は保存しようとした値に触れうるので、クラス名だけを出す
      AiErrorLog.error(feature: :audio_analysis, category: :save_failed, error: e, dream_id: dream.id)
      # 保存できなかった代入を捨ててから記録する（残すと mark_failed! も同じ検証で失敗する）
      dream.reload.mark_failed!(FAILURE_MESSAGES[:save_failed])
      # 結果を届けられなかったので枠は返す。ここでは raise しない — OpenAI 再課金を防ぐ
      release_audio_slot(:save_failed)
    end
  rescue ActiveRecord::RecordNotFound
    # 書き起こしの控えを保存する前後で夢が削除された
    Rails.logger.warn "[AnalyzeDreamJob] dream deleted during audio analysis dream_id=#{dream.id}"
  rescue AudioAnalysisService::TranscriptionError, AudioAnalysisService::AnalysisError => e
    # OpenAI 呼び出し自体の失敗はリトライ対象。リトライの間は pending のまま（書き起こしの控えを残す）にし、
    # 3回とも失敗したときに retries_exhausted で失敗として記録する
    @failure_key = e.is_a?(AudioAnalysisService::TranscriptionError) ? :transcription : :analysis
    raise e
  rescue *AudioAnalysisService::TIMEOUT_ERRORS => e
    AiErrorLog.error(feature: :audio_analysis, category: :timeout, error: e, dream_id: dream.id)
    @failure_key = :timeout
    remember_outcome_unknown!
    raise e
  rescue StandardError => e
    AiErrorLog.error(feature: :audio_analysis, category: :unexpected_error, error: e, dream_id: dream.id)
    @failure_key = :unexpected
    raise e
  end

  def process_text_dream(dream)
    user = dream.user
    result = DreamAnalysisService.analyze(
      dream.content,
      age_group:     user&.age_group     || "child",
      analysis_tone: user&.analysis_tone || "auto"
    )

    if result[:error]
      # result[:error] はサービスが返す固定文言
      dream.update!(analysis_status: "failed", analysis_json: { error: result[:error] })
    else
      # タイトルと本文は利用者のもの。分析結果の列だけを書く（分析中の利用者の編集を上書きしない）
      dream.mark_done!(result)
    end
  end

  # 書き起こしは、本文がまだ仮文のときだけ本文に入れる。
  # 題名は、本文がまだ仮文で、かつ題名が仮の形（音声記録 YYYY/MM/DD HH:MM）のままのときだけ、書き起こしの冒頭にする。
  # OpenAI を待つ間に利用者が本文や題名を直していたら、それを残して分析結果だけを保存する（Issue #561）。
  def save_audio_result(dream, result)
    dream.with_lock do # 最新の行を読み直してロックし、利用者の保存と比較・書き込みの間に割り込ませない
      if awaiting_transcript?(dream)
        dream.content = result[:transcript]
        if Dream.audio_placeholder_title?(dream.title)
          title = Dream.title_from_transcript(result[:transcript])
          dream.title = title if title
        end
        dream.edit_version += 1 # 本文が変わるので編集の版を進める（古い画面からの保存を409にする）
      end
      dream.update!(analysis_status: "done", analysis_json: result, analyzed_at: Time.current)
    end
  end

  def stashed_transcript(dream)
    value = dream.reload.analysis_json
    return nil unless dream.analysis_pending? && value.is_a?(Hash)

    text = value[TRANSCRIPT_STASH_KEY]
    text.is_a?(String) && text.present? ? text : nil
  end

  # 書き起こしの控えを analysis_json に置く（status は pending のまま）。
  # 空の書き起こしは控えず、そのまま分析へ進める（保存の検証で失敗として記録される）。
  def stash_transcript(dream, transcript)
    return if transcript.blank?

    dream.with_lock do
      dream.update_columns(analysis_json: { TRANSCRIPT_STASH_KEY => transcript }) if dream.analysis_pending?
    end
  end

  def safe_mark_failed(dream, message)
    dream.mark_failed!(message)
  rescue ActiveRecord::ActiveRecordError => e
    Rails.logger.error "[AnalyzeDreamJob] mark_failed! failed dream_id=#{dream&.id} error_class=#{e.class}"
  end

  # retry_on の3回目でも失敗したとき（ActiveJob から呼ばれる）
  def retries_exhausted(error)
    dream = Dream.find_by(id: arguments.first)
    # DB には分類ごとの固定文言だけを入れる（例外の message は入れない）
    safe_mark_failed(dream, FAILURE_MESSAGES[@failure_key || :unexpected]) if dream

    if @outcome_unknown || AudioAnalysisService::TIMEOUT_ERRORS.any? { |klass| error.is_a?(klass) }
      # どこかの試行で時間切れがあれば、OpenAI 側で処理が終わって課金されたかもしれない（結果不明）。枠は返さず記録だけ残す
      Rails.logger.warn "[audio_usage] slot kept (outcome unknown) usage_log_id=#{@reservation&.usage_log_id.inspect} error_class=#{error.class}"
    else
      release_audio_slot(:retries_exhausted)
    end
    # 例外を投げ直して、Sentry と ActiveJob に最終失敗を伝える（message は固定文言か HTTP の状態だけ）
    raise error
  end

  # 時間切れがあったことを、リトライで積み直すジョブ引数（予約の控え）に書いておく。
  # ActiveJob はリトライのときに arguments を直列化し直すので、次の試行に引き継がれる
  def remember_outcome_unknown!
    @outcome_unknown = true
    options = arguments.last
    return unless options.is_a?(Hash)

    reservation = options[:reservation] || options["reservation"]
    reservation[OUTCOME_UNKNOWN_KEY] = true if reservation.is_a?(Hash) && !reservation.frozen?
  end

  def release_audio_slot(reason)
    return unless @reservation

    if @outcome_unknown
      # 前の試行で時間切れがあった予約は、どの経路でも返さない（OpenAI 側で課金済みかもしれない）
      Rails.logger.warn "[audio_usage] slot kept (outcome unknown) reason=#{reason} usage_log_id=#{@reservation.usage_log_id.inspect}"
      return
    end

    released = AudioUsageQuota.release!(@reservation)
    Rails.logger.info "[audio_usage] slot released=#{released} reason=#{reason} usage_log_id=#{@reservation.usage_log_id.inspect}"
  rescue ActiveRecord::ActiveRecordError => e
    Rails.logger.error "[audio_usage] slot release failed reason=#{reason} error_class=#{e.class}"
  end

  def awaiting_transcript?(dream)
    dream.content.blank? || dream.content == AUDIO_PLACEHOLDER_CONTENT
  end
end
