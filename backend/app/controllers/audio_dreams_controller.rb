# frozen_string_literal: true

class AudioDreamsController < ApplicationController
  # 音声分析はWhisper+GPTの二重課金のため、メール確認済みユーザーのみ（trialは対象外）
  before_action :require_verified_email, only: [:create]
  before_action :check_audio_limit, only: [:create]

  TRIAL_AUDIO_LIMIT = AudioUsageQuota::TRIAL_LIMIT # トライアルユーザーの音声分析上限（Whisper+GPTで高コスト）
  FREE_AUDIO_MONTHLY_LIMIT = AudioUsageQuota::FREE_MONTHLY_LIMIT # 無料プラン（本登録・非プレミアム）の音声分析の月上限

  # GET /audio_quota
  # 録音を始める前に残り回数を出すために使う（録音してから断ると、話した夢が失われるため）
  def quota
    user = current_user
    if user.premium?
      render json: { unlimited: true, used: nil, limit: nil, remaining: nil }
    elsif user.trial_user?
      render json: {
        trial: true,
        used: user.trial_audio_count,
        limit: TRIAL_AUDIO_LIMIT,
        remaining: [TRIAL_AUDIO_LIMIT - user.trial_audio_count, 0].max
      }
    else
      used = monthly_audio_count(user)
      render json: {
        used: used,
        limit: FREE_AUDIO_MONTHLY_LIMIT,
        remaining: [FREE_AUDIO_MONTHLY_LIMIT - used, 0].max
      }
    end
  end

  def create
    user = current_user
    unless user
      render json: { error: "認証されていません。ログインしてください。" }, status: :unauthorized
      return
    end

    unless params[:file].present?
      render json: { error: "音声ファイルが必要です" }, status: :bad_request
      return
    end

    # 1. 枠を予約する（数えると記録を、利用者の行ロックの中でまとめて行う）。
    #    before_action の check_audio_limit は早めに断るための下見で、ここが本当の判定。
    quota = AudioUsageQuota.reserve!(user)
    unless quota.ok?
      render_audio_limit_reached(user, quota)
      return
    end
    reservation = quota.reservation

    # 2. Dreamレコードを作成 (ステータス: pending)
    dream = user.dreams.new(
      title: Dream.audio_placeholder_title,
      content: AnalyzeDreamJob::AUDIO_PLACEHOLDER_CONTENT,
      analysis_status: :pending
    )
    dream.dream_profile_id ||= user.self_dream_profile_id
    dream.audio.attach(params[:file])

    unless dream.save
      AudioUsageQuota.release!(reservation) # 夢を作れなかったので枠を返す
      render json: { error: dream.errors.full_messages }, status: :unprocessable_entity
      return
    end

    # 3. ジョブをエンキュー (非同期処理)。予約の控えを渡し、失敗したらジョブが枠を返す
    begin
      AnalyzeDreamJob.perform_later(dream.id, mode: AnalyzeDreamJob::MODE_AUDIO, reservation: reservation.to_h)
    rescue StandardError => e
      AudioUsageQuota.release!(reservation)
      dream.mark_failed!(AnalyzeDreamJob::FAILURE_MESSAGES[:enqueue])
      Rails.logger.error "[audio_usage] enqueue failed dream_id=#{dream.id} error_class=#{e.class}"
      render json: { error: "処理中にエラーが発生しました。" }, status: :internal_server_error
      return
    end

    enqueued = true

    # 4. 即座にレスポンスを返す
    render json: {
      id: dream.id,
      message: "音声を受け付けました。解析を開始します。",
      status: "pending"
    }, status: :ok
  rescue StandardError => e
    # ジョブを積むところまで進まなかったら（音声の保存が commit 後に失敗した場合も含む）、AI は呼んでいないので枠を返す
    unless enqueued
      AudioUsageQuota.release!(reservation) if reservation
      dream.mark_failed!(AnalyzeDreamJob::FAILURE_MESSAGES[:enqueue]) if dream&.persisted?
    end
    # message は保存しようとした値に触れうるので、クラス名だけを出す
    Rails.logger.error "AudioDreamsController#create error: #{e.class}"
    render json: { error: "処理中にエラーが発生しました。" }, status: :internal_server_error
  end

  private

  # 音声分析の回数チェック
  # 音声分析は Whisper + GPT で二重課金されるため、プレミアム以外は回数を制限する。
  # premium? を先に見る: trial→課金後は premium: true, trial_user: true になり得るため
  def check_audio_limit
    user = current_user
    return if user.nil? || user.premium?

    if user.trial_user?
      return if user.trial_audio_count < TRIAL_AUDIO_LIMIT

      render_audio_limit_reached(user, AudioUsageQuota::Result.new(reason: :trial_limit, count: user.trial_audio_count))
      return
    end

    count = monthly_audio_count(user)
    return if count < FREE_AUDIO_MONTHLY_LIMIT

    render_audio_limit_reached(user, AudioUsageQuota::Result.new(reason: :monthly_limit, count: count))
  end

  def render_audio_limit_reached(_user, quota)
    if quota.reason == :trial_limit
      render json: {
        error: "お試しの音声記録（#{TRIAL_AUDIO_LIMIT}回）を使い切りました。アカウント登録すると、無料プランでも月#{FREE_AUDIO_MONTHLY_LIMIT}回まで使えます。",
        limit_reached: true
      }, status: :forbidden
      return
    end

    render json: {
      error: "無料プランの音声記録は月#{FREE_AUDIO_MONTHLY_LIMIT}回までです。プレミアム会員になると、もっと使えます。",
      limit_reached: true,
      premium_required: true,
      monthly_audio_count: quota.count,
      monthly_audio_limit: FREE_AUDIO_MONTHLY_LIMIT
    }, status: :forbidden
  end

  def monthly_audio_count(user)
    AudioUsageQuota.monthly_count(user)
  end
end
