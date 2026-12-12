require 'openai'

# CI向け調整: テスト環境でAPIキーが未設定の場合のフォールバック設定
# テスト環境でAPIキーが設定されていない場合、ダミーキーを設定してCIをパスさせる。
if Rails.env.test? && ENV['OPENAI_API_KEY'].blank?
  ENV['OPENAI_API_KEY'] = 'dummy-key-for-testing'
end

if ENV['OPENAI_API_KEY'].present?
  $openai_client = OpenAI::Client.new(
    access_token: ENV['OPENAI_API_KEY'],
    request_timeout: 55  # 画像生成は最大60秒かかることがあるが、Puma worker_timeout(90s)より短く設定
  )
else
  # 本番環境でキーがない場合のみエラーを発生させる。開発環境ではnilを許容。
  raise 'OPENAI_API_KEYが設定されていません。' if Rails.env.production?
  $openai_client = nil
end
# 使っている AI モデルの提供終了が近い（45日以内）か過ぎていたら、起動のたびにログで知らせる。
# API は呼ばない。モデル名と日付だけを出す。テストでは出さない。
Rails.application.config.after_initialize do
  next if Rails.env.test?

  OpenAiModels.shutdown_warnings.each { |message| Rails.logger.warn(message) }
rescue StandardError => e
  Rails.logger.warn("[ai_model] shutdown check skipped: #{e.class}")
end
