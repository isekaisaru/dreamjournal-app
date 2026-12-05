require "rails_helper"
require "rake"

RSpec.describe "ai:compare_models" do
  before(:all) do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
  end

  let(:task) { Rake::Task["ai:compare_models"] }

  after { task.reenable }

  around do |example|
    saved = ENV["CONFIRM"]
    example.run
  ensure
    saved.nil? ? ENV.delete("CONFIRM") : ENV["CONFIRM"] = saved
  end

  it "CONFIRM=yes が無ければ、OpenAI を呼ばずに止まる" do
    ENV.delete("CONFIRM")
    expect(AiModelComparison).not_to receive(:new)

    expect { task.invoke }.to raise_error(SystemExit)
  end

  it "本番では動かない" do
    ENV["CONFIRM"] = "yes"
    allow(Rails.env).to receive(:production?).and_return(true)
    expect(AiModelComparison).not_to receive(:new)

    expect { task.invoke }.to raise_error(SystemExit)
  end
end

RSpec.describe AiModelComparison do
  it "モデルと推論の深さごとに、JSON の可否・トークン・秒数を数だけで出す（本文は出さない）" do
    client = double("OpenAI::Client")
    sent = []
    allow(client).to receive(:chat) do |parameters:|
      sent << parameters
      truncated = parameters[:reasoning_effort] == "low" && sent.size.even?
      {
        "choices" => [{ "message" => { "content" => truncated ? "" : { analysis: "ZZ分析ZZ", emotion_tags: [] }.to_json },
                        "finish_reason" => truncated ? "length" : "stop" }],
        "usage" => { "prompt_tokens" => 500, "completion_tokens" => 100, "completion_tokens_details" => { "reasoning_tokens" => 40 } }
      }
    end
    out = StringIO.new

    rows = described_class.new(client: client, models: %w[gpt-4o-mini gpt-6-luna], efforts: %w[none low], runs: 2, logger: out).call

    expect(rows.size).to eq(6) # 4o-mini 2回 + luna none 2回 + luna low 2回
    expect(sent.first).to include(model: "gpt-4o-mini", temperature: 0.7)
    expect(sent.last).to include(model: "gpt-6-luna", reasoning_effort: "low")
    expect(out.string).to include("gpt-6-luna / low | 1/2 | 1")
    expect(out.string).not_to include("ZZ分析ZZ")
    expect(out.string).not_to include(AiModelComparison::SYNTHETIC_DREAMS.first)
  end
end

RSpec.describe "ai:model_status" do
  before(:all) do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
  end

  after { Rake::Task["ai:model_status"].reenable }

  it "OpenAI を呼ばずに、モデルと終了日を表示する" do
    expect(OpenAI::Client).not_to receive(:new)
    allow($openai_client).to receive(:chat).and_raise("呼ばれてはいけない") if $openai_client

    expect { Rake::Task["ai:model_status"].invoke }.to output(/chat\s+\S+/).to_stdout
  end
end

