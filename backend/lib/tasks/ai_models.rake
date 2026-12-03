namespace :ai do
  desc "今のモデルと後継モデルを合成の夢で比べる（OpenAI を実際に呼ぶ＝課金。本番では動かない）。" \
       "例: CONFIRM=yes MODELS=gpt-4o-mini,gpt-6-luna EFFORTS=none,low RUNS=10 bin/rails ai:compare_models"
  task compare_models: :environment do
    abort "本番では動かしません（合成データ用の開発ツールです）。" if Rails.env.production?
    abort "OpenAI を実際に呼び、少額の課金が発生します。実行するときは CONFIRM=yes を付けてください。" unless ENV["CONFIRM"] == "yes"
    abort "OPENAI_API_KEY が設定されていません。" unless $openai_client

    models = ENV.fetch("MODELS", "gpt-4o-mini,gpt-6-luna").split(",").map(&:strip).reject(&:empty?)
    efforts = ENV.fetch("EFFORTS", "none,low").split(",").map(&:strip).select { |e| OpenAiModels::REASONING_EFFORTS.include?(e) }
    runs = ENV.fetch("RUNS", "10").to_i.clamp(1, AiModelComparison::SYNTHETIC_DREAMS.size)

    AiModelComparison.new(client: $openai_client, models: models, efforts: efforts, runs: runs).call
  end
end
