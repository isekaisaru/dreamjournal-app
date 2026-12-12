class DreamsController < ApplicationController
  before_action :set_dream_and_authorize_user, only: [:show, :update, :destroy, :analyze, :analysis, :generate_image]
  # OpenAI課金が発生するアクションはメール確認済みユーザーのみ（trialは対象外）。
  # 宣言順が重要: set_dream の後（他人の夢は404のまま）、
  # check_analysis_limit の前（枠を消費してから403にしない）。
  before_action :require_verified_email, only: [:analyze, :preview_analysis, :generate_image]
  before_action :check_analysis_limit, only: [:analyze, :preview_analysis]
  # 画像生成はプレミアム限定（プランのページ・LandingFaq の案内と合わせる）。
  # メール確認の後・月次上限の前に確認する。
  before_action :require_premium_for_image, only: [:generate_image]
  before_action :check_monthly_image_limit, only: [:generate_image]
  before_action :check_trial_dream_limit, only: [:create]

  TRIAL_DREAM_LIMIT             = 7   # トライアルユーザーの夢作成件数上限
  TRIAL_ANALYSIS_LIMIT          = 3   # トライアルユーザーの分析回数上限
  IMAGE_MONTHLY_LIMIT           = 31  # 画像生成の月次上限（プレミアム限定機能）
  # gpt-image-1 は 2026-10-23 に OpenAI 側で提供終了。後継のうち速い方を既定にする。
  # 変えたいときは Render の環境変数 OPENAI_IMAGE_MODEL で上書きできる。
  DEFAULT_IMAGE_MODEL           = "gpt-image-2.6-flare"
  FREE_ANALYSIS_MONTHLY_LIMIT   = User::FREE_ANALYSIS_MONTHLY_LIMIT
  PREMIUM_DAILY_ANALYSIS_LIMIT  = 50  # プレミアムユーザーの1日あたりフェアユース上限
  STATUSES_MAX_IDS              = 100 # GET /dreams/statuses で一度に問い合わせられる件数
  STATUSES_IDS_FORMAT           = /\A\d+(,\d+)*\z/
  

  # GET /dreams
  def index
    # N+1問題を解消し、軽量化。
    # 感情タグはanalysis_jsonに含まれているため、emotionsテーブルの結合(N+1)は行わない...
    # -> 修正: 手動記録のタグが表示されないため、emotionsを含めるように変更。
    # generated_image_url は base64 で最大 1MB になるため一覧では SELECT 時点で除外する。
    # as_json(only:) だけでは ActiveRecord が SELECT * でロードするためメモリに乗る。
    # 詳細画面（show）でのみ返す。
    index_columns = %i[id title content created_at analysis_json analysis_status analyzed_at user_id dream_profile_id image_generated_at]
    initial_scope = current_user.dreams.select(index_columns).order(created_at: :desc)
    filter_params = params.permit(:query, :start_date, :end_date, :dream_profile_id, emotion_ids: [])
    @dreams = DreamFilterQuery.new(initial_scope, filter_params).call.includes(:emotions, :dream_profile)
    render json: @dreams.as_json(dream_list_json_options(only: index_columns - [:user_id]))
  end

  # GET /dreams/pending_ids
  # 画面の PendingDreamsMonitor が「分析待ちの夢はあるか」を知るためだけに使う。
  # これまでは /dreams を全件（本文・分析結果・感情タグつき）取得して
  # 絞り込んでいたため、id だけを1回のクエリで返す。
  def pending_ids
    ids = current_user.dreams.where(analysis_status: "pending").order(created_at: :desc).pluck(:id)
    render json: { ids: ids }
  end

  # GET /dreams/statuses?ids=1,2,3
  def statuses
    # 画面が問い合わせるのは分析待ちの夢だけなので 100 件あれば十分。
    # 形がおかしい・多すぎる ids は DB に流さず 400 にする。
    raw_ids = params[:ids].to_s
    unless raw_ids.match?(STATUSES_IDS_FORMAT) && raw_ids.count(",") < STATUSES_MAX_IDS
      return render json: { error: "ids は数字のカンマ区切りで、#{STATUSES_MAX_IDS} 件までです。" }, status: :bad_request
    end

    ids = raw_ids.split(",").map(&:to_i)
    # current_user の持つ夢だけを対象にする（セキュリティ）
    dreams = current_user.dreams.where(id: ids).select(:id, :analysis_status)
    
    # { "1": "done", "2": "pending" } の形式で返す
    status_map = dreams.each_with_object({}) do |dream, hash|
      hash[dream.id.to_s] = dream.analysis_status
    end

    render json: status_map
  end

  # GET /dreams/image_quota
  def image_quota
    used  = current_month_image_generation_count
    limit = IMAGE_MONTHLY_LIMIT
    render json: {
      used:      used,
      limit:     limit,
      remaining: [limit - used, 0].max
    }
  end

  # GET /dreams/analysis_quota
  def analysis_quota
    if current_user.premium?
      render json: { unlimited: true, used: nil, limit: nil, remaining: nil }
    elsif current_user.trial_user?
      remaining = [TRIAL_ANALYSIS_LIMIT - current_user.trial_analysis_count, 0].max
      render json: {
        trial:     true,
        used:      current_user.trial_analysis_count,
        limit:     TRIAL_ANALYSIS_LIMIT,
        remaining: remaining
      }
    else
      current_user.reset_monthly_analysis_count_if_needed!
      used  = current_user.monthly_analysis_count
      limit = FREE_ANALYSIS_MONTHLY_LIMIT
      render json: {
        used:      used,
        limit:     limit,
        remaining: [limit - used, 0].max
      }
    end
  end

  # GET /dreams/:id
  def show
    render json: @dream.as_json(
      only: [:id, :title, :created_at, :content, :analysis_json, :analysis_status, :analyzed_at, :generated_image_url, :dream_profile_id, :edit_version],
      include: {
        emotions: {},
        dream_profile: dream_profile_json_options
      }
    )
  end

  # POST /dreams
  def create
    # 夢のタイトル・本文は機微な自由記述のため、paramsの全文をログへ出さない
    # （filter_parameter_logging.rb で :title / :content をマスク対象にしている）。
    Rails.logger.info "DreamsController#create called"

    # 音声の夢は POST /analyze_audio_dream だけで作る（音声の利用枠を通すため）。
    # ここで音声を受け付けると、枠を通らずに書き起こし（課金）まで進めてしまう。
    @dream = current_user.dreams.build(dream_params)

    @dream.dream_profile_id ||= current_user.self_dream_profile_id

    if @dream.save
      @dream.reload
      render json: dream_write_response_json(@dream), status: :created, location: @dream
    else
      render json: { error: @dream.errors.full_messages }, status: :unprocessable_content
    end
  end

  # PATCH/PUT /dreams/:id
  #
  # 利用者の編集（title / content / dream_profile_id / emotion_ids を含む更新）では、
  # 編集開始時にGETで受け取った版番号を expected_edit_version として送らせる。
  # 保存時点の版と一致しなければ、古い内容で新しい保存を上書きしないよう 409 を返す（Issue #561）。
  def update
    saved =
      if user_edit_request?
        @dream.apply_user_edit(dream_params, expected_version: expected_edit_version!)
      else
        # 分析結果だけの更新（Trialの分析紐付けなど）は版番号を問わず、版も進めない
        @dream.update(dream_params)
      end

    if saved
      @dream.reload
      render json: dream_write_response_json(@dream)
    else
      render json: { error: @dream.errors.full_messages }, status: :unprocessable_content
    end
  rescue InvalidEditVersion
    render json: { error: '版番号（expected_edit_version）は0以上の整数で指定してください。' }, status: :unprocessable_content
  rescue Dream::EditConflict
    render_edit_conflict
  rescue ActiveRecord::RecordNotFound
    # 行ロックで読み直す前に削除された場合だけ404にする（存在しない感情IDなどは従来どおり）
    raise if Dream.exists?(@dream.id)

    render json: { error: '指定された夢が見つかりません' }, status: :not_found
  end

  # DELETE /dreams/:id
  def destroy
    if @dream.destroy
      Rails.logger.info "Dream deleted successfully."
      head :no_content
    else
      render json: { error: @dream.errors.full_messages }, status: :unprocessable_content
    end
  end
  # GET /dreams/month/:yaer_month
  def by_month_index
    year_month_str = params[:year_month]

    if year_month_str.blank?
      return render json: { error: 'year_month パラメータが必要です (例: /dreams/month/2025-05)' }, status: :bad_request
    end

    begin
      year, month = year_month_str.split('-').map(&:to_i)
      start_date = Date.new(year, month, 1).beginning_of_month
      end_date = Date.new(year, month, 1).end_of_month
      @dreams = current_user.dreams
                           .where(created_at: start_date..end_date)
                           .includes(:emotions, :dream_profile)
                           .order(created_at: :desc)
      render json: @dreams.as_json(
        dream_list_json_options(
          only: [:id, :title, :content, :created_at, :analysis_json, :analysis_status, :analyzed_at, :dream_profile_id]
        )
      )
    rescue ArgumentError, TypeError
      render json: { error: "無効な日付フォーマットです。YYYY-MM 形式で指定してください。" }, status: :bad_request
    end
  end

  # POST /dreams/:id/analyze
  # このアクションは分析ジョブをキューに入れるだけです。
  # POST /dreams/:id/analyze
  def analyze
    Rails.logger.info "DreamsController#analyze called for dream ID: #{@dream.id}"

    # 1. 夢の内容チェック
    unless @dream.content.present?
      return render json: {
        status: "failed",
        result: { error: "夢の内容がありません。分析できません。" }
      }, status: :unprocessable_content
    end

    # 2. 同じ夢に対する複数の分析リクエストをガード
    if @dream.analysis_pending?
      return render json: { message: 'すでに解析中です。' }, status: :accepted, location: analysis_dream_url(@dream)
    end

    # 3. 既に分析完了済みの場合はAPIを呼ばず既存結果を返す
    if @dream.analysis_status == "done" && @dream.analysis_json.present?
      return render json: {
        status: "done",
        result: @dream.analysis_json,
        analyzed_at: @dream.analyzed_at,
        cached: true
      }, status: :ok
    end

    @dream.update!(
      analysis_status: "pending",
      analyzed_at: nil,
      analysis_json: nil
    )

    increment_analysis_usage!

    # 3. 非同期ジョブをエンキュー。夢の分析の枠で入れるので、音声が添付されていても書き起こさない
    AnalyzeDreamJob.perform_later(@dream.id, mode: AnalyzeDreamJob::MODE_TEXT)

    # 4. レスポンス (202 Accepted)
    render json: { status: "pending" }, status: :accepted, location: analysis_dream_url(@dream)
  end
  
  # GET /dreams/:id/analysis
  # このアクションは分析のステータスと結果を返します。
  def analysis
    render json: {
      status: @dream.analysis_status,
      result: @dream.analysis_json,
      analyzed_at: @dream.analyzed_at
    }, status: :ok
  end

  # POST /dreams/:id/generate_image
  # OpenAI の画像モデルで夢のイメージ画像を生成し保存する
  def generate_image
    unless $openai_client
      return render json: { error: "画像生成機能は現在利用できません" }, status: :service_unavailable
    end

    # 時間のかかる画像生成の前に、1 枚分の枠を先に取る。
    # 同時に何回押されても、月の上限をこえて生成しないようにするため。
    @image_slot = reserve_image_slot
    return render_image_limit_reached(current_month_image_generation_count) unless @image_slot

    content = @dream.content.to_s.truncate(400)
    analysis = @dream.analysis_json&.dig("analysis").to_s.truncate(200)

    prompt = build_image_prompt(content, analysis)

    response = $openai_client.images.generate(
      parameters: {
        model: image_generation_model,
        prompt: prompt,
        n: 1,
        size: "1024x1024",
        quality: "medium"
      }
    )

    # OpenAI Blob URLs are temporary. Prefer base64 when available so saved
    # dream images stay viewable after the upstream URL expires.
    b64 = response.dig("data", 0, "b64_json")
    image_url =
      if b64.present?
        "data:image/png;base64,#{b64}"
      else
        response.dig("data", 0, "url")
      end

    unless image_url
      release_image_slot
      return render json: { error: "画像URLの取得に失敗しました" }, status: :unprocessable_entity
    end

    @dream.update!(generated_image_url: image_url, image_generated_at: @image_slot.generated_at)

    render json: { image_url: image_url }, status: :ok
  rescue Faraday::TimeoutError, Net::ReadTimeout, Net::OpenTimeout => e
    release_image_slot
    Rails.logger.error "[generate_image] Timeout for dream #{@dream.id}: #{e.message}"
    render json: { error: "画像の生成に時間がかかりすぎました。しばらく待ってからお試しください。" }, status: :gateway_timeout
  rescue OpenAI::Error, Faraday::ClientError => e
    # Faraday::ClientError は 4xx（モデル名の間違い・廃止など）。枠を返して 422 にする。
    release_image_slot
    Rails.logger.error "[generate_image] OpenAI error for dream #{@dream.id} model=#{image_generation_model}: #{e.class} #{e.message}"
    render json: { error: "画像の生成に失敗しました。しばらく待ってからお試しください。" }, status: :unprocessable_entity
  rescue StandardError => e
    release_image_slot
    Rails.logger.error "[generate_image] Unexpected error for dream #{@dream.id}: #{e.message}"
    render json: { error: "画像の生成に失敗しました。" }, status: :internal_server_error
  end

  # POST /dreams/preview_analysis
  # DBに保存せずに分析のみ行い、結果を返します。
  def preview_analysis
    content = params[:content]
    if content.blank?
      return render json: { error: "ゆめの ないよう が ないよ" }, status: :unprocessable_content
    end

    result = DreamAnalysisService.analyze(
      content,
      age_group:     current_user.age_group,
      analysis_tone: current_user.analysis_tone
    )

    if result[:error]
      render json: { error: result[:error] }, status: :unprocessable_content
    else
      increment_analysis_usage!
      render json: result
    end
  end

  private

    class InvalidEditVersion < StandardError; end

    def user_edit_request?
      (params.require(:dream).keys & Dream::USER_EDITABLE_ATTRIBUTES).any?
    end

    # 版番号を送らない旧クライアント（更新前に開いたままのタブ等）は移行期間中だけ受理し、
    # 必須化の判断材料として夢IDだけをログに残す（本文はログに出さない）。
    def expected_edit_version!
      unless params.key?(:expected_edit_version)
        Rails.logger.warn("[dream_update] expected_edit_version なしの編集を受理 dream_id=#{@dream.id}")
        return nil
      end

      value = params[:expected_edit_version]
      raise InvalidEditVersion unless value.is_a?(Integer) && value >= 0

      value
    end

    def render_edit_conflict
      current = @dream.as_json(only: [:id, :title, :content, :dream_profile_id, :edit_version, :updated_at])
      render json: {
        error: 'ほかの画面で この夢が先に保存されました。最新の内容を確認してください。',
        code: 'edit_conflict',
        current: current.merge('emotion_ids' => @dream.emotion_ids.sort)
      }, status: :conflict
    end

    # 認可されたパラメーターを取得する
    def dream_params
      params.require(:dream).permit(
        :title,
        :content,
        :dream_profile_id,
        :analysis_status,
        :analyzed_at,
        emotion_ids: [],
        analysis_json: [:analysis, :text, { emotion_tags: [] }]
      )
    end

    # create / update の応答。今までどおり全列＋感情を返すが、分析依頼の内部管理列だけは外す。
    # 許可リスト（only:）に変えると今返しているキーが変わりうるので、ここでは除外リストにする。
    # キーの一覧は spec/requests/dreams_response_keys_spec.rb で固定している。
    def dream_write_response_json(dream)
      dream.as_json(include: :emotions, except: Dream::ANALYSIS_REQUEST_COLUMNS)
    end

    def dream_list_json_options(only:)
      {
        only: only,
        include: {
          emotions: {},
          dream_profile: dream_profile_json_options
        }
      }
    end

    def dream_profile_json_options
      { only: [:id, :name, :avatar_emoji, :color, :active] }
    end

    # トライアルユーザーの夢作成件数を制限する（backend側で必ず弾く）
    # premium? を先に確認する: trial→課金後は premium: true, trial_user: true になり得るため
    def check_trial_dream_limit
      return unless current_user.trial_user?
      return if current_user.premium?
      return if current_user.dreams.count < TRIAL_DREAM_LIMIT

      render json: {
        error: "お試しで のこせる ゆめは #{TRIAL_DREAM_LIMIT}こ までだよ。アカウント登録すると、ずっと のこせるよ。",
        limit_reached: true,
        trial_dream_limit: TRIAL_DREAM_LIMIT
      }, status: :forbidden
    end

    def check_analysis_limit
      # キャッシュ済み分析はカウントせずそのまま通す（全プラン共通）
      return if action_name == "analyze" && cached_analysis_request?

      if current_user.premium?
        daily_count = premium_daily_analysis_count
        unless daily_count
          render json: {
            error: "AI分析の利用状況を確認できませんでした。時間をおいてもう一度お試しください。"
          }, status: :service_unavailable
          return
        end

        if daily_count >= PREMIUM_DAILY_ANALYSIS_LIMIT
          render json: {
            error: "本日のAI分析上限（#{PREMIUM_DAILY_ANALYSIS_LIMIT}回）に達しました。明日またお試しください。",
            limit_reached: true,
            daily_analysis_count: daily_count,
            daily_analysis_limit: PREMIUM_DAILY_ANALYSIS_LIMIT
          }, status: :too_many_requests
        end
        return
      end

      if current_user.trial_user?
        return unless current_user.trial_analysis_count >= TRIAL_ANALYSIS_LIMIT

        render json: {
          error: "トライアルユーザーの分析上限（#{TRIAL_ANALYSIS_LIMIT}回）に達しました。アカウント登録すると、無料プランでも月#{FREE_ANALYSIS_MONTHLY_LIMIT}回まで分析できます。",
          limit_reached: true
        }, status: :forbidden
        return
      end

      unless current_user.reserve_monthly_analysis_slot!
        render json: {
          error: "無料プランのAI分析上限（#{FREE_ANALYSIS_MONTHLY_LIMIT}回/月）に達しました。プレミアム会員になると、もっとたくさん分析できます。",
          limit_reached: true,
          monthly_analysis_count: current_user.monthly_analysis_count,
          monthly_analysis_limit: FREE_ANALYSIS_MONTHLY_LIMIT
        }, status: :forbidden
      end
    end

    def increment_analysis_usage!
      record_analysis_usage_log
      return if current_user.premium?
      return unless current_user.trial_user?

      current_user.increment!(:trial_analysis_count)
    end

    def premium_daily_analysis_count
      AiUsageLog.today_for_user(current_user, "dream_analysis").count
    rescue ActiveRecord::StatementInvalid => e
      Rails.logger.error "[analysis_usage] Failed to count daily usage: #{e.class} - #{e.message}"
      nil
    end

    def record_analysis_usage_log
      AiUsageLog.create!(user: current_user, feature: "dream_analysis")
    rescue ActiveRecord::StatementInvalid => e
      Rails.logger.error "[analysis_usage] Failed to create usage log: #{e.class} - #{e.message}"
    end

    # premium? を見る: trial→課金後は premium: true, trial_user: true になり得るため
    def require_premium_for_image
      return if current_user.premium?

      render json: {
        error: "夢の画像生成はプレミアム会員のみご利用いただけます。",
        premium_required: true
      }, status: :forbidden
    end

    # 画像生成の月次上限チェック
    def check_monthly_image_limit
      count = current_month_image_generation_count
      render_image_limit_reached(count) if count >= IMAGE_MONTHLY_LIMIT
    end

    def render_image_limit_reached(count)
      render json: {
        error: "今月の画像生成上限（#{IMAGE_MONTHLY_LIMIT}枚）に達しました。来月またお試しください。",
        limit_reached: true,
        monthly_image_count: count,
        monthly_image_limit: DreamsController::IMAGE_MONTHLY_LIMIT
      }, status: :forbidden
    end

    # ユーザー行をロックして「数える → 1 枚分を記録する」をまとめて行う。
    # 上限に達していれば nil。ロックはこの短いあいだだけ。
    def reserve_image_slot
      current_user.with_lock do
        next nil if current_month_image_generation_count >= IMAGE_MONTHLY_LIMIT

        @dream.dream_image_generations.create!(user: current_user, generated_at: Time.current)
      end
    end

    # 生成できなかった回は数えない（先に取った枠を返す）
    def release_image_slot
      @image_slot&.destroy!
      @image_slot = nil
    rescue StandardError => e
      Rails.logger.error "[generate_image] Failed to release image slot for dream #{@dream&.id}: #{e.class}"
    end

    # 環境変数 OPENAI_IMAGE_MODEL があればそれを使う。無ければ DEFAULT_IMAGE_MODEL。
    def image_generation_model
      ENV["OPENAI_IMAGE_MODEL"].presence || DEFAULT_IMAGE_MODEL
    end

    def current_month_image_generation_count
      current_user.dream_image_generations.generated_in_month.count
    end

    def cached_analysis_request?
      @dream&.analysis_status == "done" && @dream.analysis_json.present?
    end

    def build_image_prompt(content, analysis)
      style = image_style_for_age_group(@current_user&.age_group)
      parts = []
      parts << "Create a beautiful, peaceful, and wonder-filled dream illustration for a children-friendly dream journal app. #{style}"
      parts << "Dream content: #{content.truncate(300)}"
      parts << "Emotional theme: #{analysis.truncate(100)}" if analysis.present?
      parts << "Focus the composition on ONE specific memorable detail from this dream — a unique object, person, landscape, or magical moment. Let the colors and lighting reflect the emotional mood of this exact dream rather than a generic dream template."
      parts << "Any dark, scary, or intense elements must be transformed into soft, symbolic, and poetic visual metaphors — never literal horror. The final image must feel safe, comforting, and age-appropriate. No threatening faces, no gore, no dark shadows. Mood: gentle and magical."
      parts << "Art style requirements: clean digital illustration only — flat or semi-flat, clear outlines, bright warm colors, simple readable composition that works well on a smartphone screen. Avoid: oil painting, painterly texture, heavy brush strokes, watercolor wash, impressionist or expressionist style, photo-realism."
      parts << "No text or letters."
      parts.join(" ").truncate(900)
    end

    def image_style_for_age_group(age_group)
      case age_group
      when "child_small", "child"
        "Clean digital illustration, soft pastel colors, simple rounded shapes, child-friendly and cheerful."
      when "preteen"
        "Clean digital illustration, colorful and vivid, slightly adventurous, friendly and energetic."
      when "teen"
        "Clean digital illustration, dynamic composition, vivid colors, cool and stylish dreamlike mood."
      when "adult"
        "Clean digital illustration, detailed but clear outlines, warm sophisticated tones, elegant and dreamlike."
      else
        "Clean digital illustration, soft warm colors, simple and clear composition, pleasant dreamlike mood."
      end
    end

    # 自分の夢の中からだけ探す。他人の夢も「存在しない夢」と同じ 404・同じ本文にして、
    # ID を順に試しても、その番号の夢があるかどうかを推測できないようにする。
    def set_dream_and_authorize_user
      @dream = current_user.dreams.find_by(id: params[:id])
      return if @dream

      render json: { error: '指定された夢が見つかりません' }, status: :not_found
    end
end
