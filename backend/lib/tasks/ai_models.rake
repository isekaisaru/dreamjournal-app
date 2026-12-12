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

namespace :ai do
  desc "今のAIモデルと、公式の提供終了日までの日数を表示する（OpenAI は呼ばない。本番でも安全）。例: bin/rails ai:model_status"
  task model_status: :environment do
    OpenAiModels.model_status.each do |row|
      shutdown = row[:shutdown_on] ? "#{row[:shutdown_on]} 終了（あと#{row[:days_left]}日）→ 後継 #{row[:replacement]}" : "終了予定の登録なし"
      puts "#{row[:role].to_s.ljust(10)} #{row[:model].ljust(24)} #{shutdown}"
    end
    warnings = OpenAiModels.shutdown_warnings
    puts(warnings.empty? ? "警告なし" : warnings)
  end
end
