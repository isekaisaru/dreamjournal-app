require 'rails_helper'

# AI の分析文と音声の書き起こしをログと Sentry に出さないための回帰テスト（PR-C）。
#
# 分析文は夢の本文を AI が言い換えたもので、本文と同じくらい個人的な内容になる。
# 本文（title / content）は filter_parameters で守られていたが、分析文は次の2つの経路で出ていた。
# 1. 保存時の Parameters の行: DreamForm は POST / PUT /dreams で analysis_json を送る。
#    analysis_json は filter_parameters に無かった。
# 2. AI の応答が壊れたときのエラーログ: 応答全体（to_json）、解析結果（inspect）、
#    JSON::ParserError の message（壊れた本文の一部がそのまま入る）、OpenAI::Error の message。
#
# 本物の夢と取り違えないよう、合成マーカーだけを使う。
RSpec.describe 'AI の分析文と書き起こしをログに出さない', type: :request do
  ANALYSIS_MARKER = 'SYN_AI_ANALYSIS_LEAK'.freeze
  TAG_MARKER = 'SYN_AI_TAG_LEAK'.freeze
  TRANSCRIPT_MARKER = 'SYN_TRANSCRIPT_LEAK'.freeze
  ALL_MARKERS = [ANALYSIS_MARKER, TAG_MARKER, TRANSCRIPT_MARKER].freeze

  let!(:user) { create(:user, :with_self_profile) }
  let(:log_output) { StringIO.new }

  around do |example|
    original_logger = Rails.logger
    original_controller_logger = ActionController::Base.logger
    original_job_logger = ActiveJob::Base.logger
    captured_logger = ActiveSupport::Logger.new(log_output)
    captured_logger.level = Logger::DEBUG
    Rails.logger = captured_logger
    # ActionController / ActiveJob は起動時に Rails.logger を控えているので、こちらも差し替える
    ActionController::Base.logger = captured_logger
    ActiveJob::Base.logger = captured_logger
    example.run
  ensure
    Rails.logger = original_logger
    ActionController::Base.logger = original_controller_logger
    ActiveJob::Base.logger = original_job_logger
  end

  around do |example|
    original_client = $openai_client
    example.run
  ensure
    $openai_client = original_client
  end

  def expect_no_markers(text)
    ALL_MARKERS.each { |marker| expect(text).not_to include(marker) }
  end

  def chat_response(content)
    { 'choices' => [{ 'message' => { 'content' => content } }] }
  end

  describe 'filter_parameters' do
    it 'analysis_json と transcript を値ごと伏せる' do
      filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
      filtered = filter.filter(
        dream: { analysis_json: { analysis: ANALYSIS_MARKER, emotion_tags: [TAG_MARKER] } },
        transcript: TRANSCRIPT_MARKER
      )

      expect(filtered[:dream][:analysis_json]).to eq('[FILTERED]')
      expect(filtered[:transcript]).to eq('[FILTERED]')
    end

    it '分析の状態や口調の設定は伏せない（調査に要る）' do
      filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
      filtered = filter.filter(analysis_status: 'done', analysis_tone: 'gentle')

      expect(filtered).to eq(analysis_status: 'done', analysis_tone: 'gentle')
    end

    it '対照実験: analysis_json を外すと分析文がそのまま残る（このテストの検知力の確認）' do
      filter = ActiveSupport::ParameterFilter.new(
        Rails.application.config.filter_parameters - [:analysis_json]
      )
      filtered = filter.filter(dream: { analysis_json: { analysis: ANALYSIS_MARKER } })

      expect(filtered[:dream][:analysis_json][:analysis]).to eq(ANALYSIS_MARKER)
    end
  end

  describe '経路1: 新規保存（POST /dreams）' do
    it 'Parameters の行に分析文と感情タグが出ない' do
      authenticated_post(
        '/dreams',
        user,
        params: {
          dream: {
            title: 'てすとのゆめ', content: 'てすとのほんぶん',
            analysis_json: { analysis: ANALYSIS_MARKER, emotion_tags: [TAG_MARKER] }
          }
        }
      )

      expect(response).to have_http_status(:created)
      expect(Dream.last.analysis_json['analysis']).to eq(ANALYSIS_MARKER) # 前提: 分析文は保存されている
      expect(log_output.string).to include('Parameters:')
      expect(log_output.string).to include('"analysis_json" => "[FILTERED]"').or include('"analysis_json"=>"[FILTERED]"')
      expect_no_markers(log_output.string)
    end
  end

  describe '経路2: 編集保存（PUT /dreams/:id）' do
    let!(:dream) { create(:dream, user: user, title: 'もとのゆめ', content: 'もとのほんぶん') }

    it 'Parameters の行に分析文と感情タグが出ない' do
      authenticated_put(
        "/dreams/#{dream.id}",
        user,
        params: {
          dream: {
            title: 'なおしたゆめ', content: 'なおしたほんぶん',
            analysis_json: { analysis: ANALYSIS_MARKER, emotion_tags: [TAG_MARKER] }
          },
          expected_edit_version: dream.edit_version
        }
      )

      expect(response).to have_http_status(:ok)
      expect(dream.reload.analysis_json['analysis']).to eq(ANALYSIS_MARKER)
      expect(log_output.string).to include('Parameters:')
      expect_no_markers(log_output.string)
    end
  end

  describe '経路3: AI の応答が壊れたとき' do
    let(:chat_client) { double('OpenAI::Client') }

    describe 'DreamAnalysisService（文字の夢の分析）' do
      before do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with('OPENAI_API_KEY').and_return('sk-test-dummy')
        $openai_client = chat_client
      end

      {
        '途中で切れた JSON' => "{\"analysis\": \"#{ANALYSIS_MARKER}",
        'JSON でない文' => "#{ANALYSIS_MARKER} です",
        '配列' => "[\"#{ANALYSIS_MARKER}\"]"
      }.each do |label, broken_content|
        it "#{label}: 利用者向けのエラーを返し、ログには分類だけを出す" do
          allow(chat_client).to receive(:chat).and_return(chat_response(broken_content))

          result = DreamAnalysisService.analyze('てすとのほんぶん')

          expect(result[:error]).to be_present
          expect(log_output.string).to include('[ai_error] feature=dream_analysis')
          expect(log_output.string).to match(/category=(invalid_json|unexpected_shape)/)
          expect(log_output.string).to match(/correlation_id=\h{16}/)
          expect(log_output.string).to include("response_length=#{broken_content.length}")
          expect_no_markers(log_output.string)
        end
      end

      it '応答が空（断り）: 応答全体（ほかの項目に分析文が入っていても）を出さない' do
        allow(chat_client).to receive(:chat).and_return(
          'choices' => [{ 'message' => { 'content' => nil, 'refusal' => ANALYSIS_MARKER } }]
        )

        DreamAnalysisService.analyze('てすとのほんぶん')

        # refusal は分類だけを出し、断りの文（ANALYSIS_MARKER）は出さない
        expect(log_output.string).to include('category=refusal')
        expect_no_markers(log_output.string)
      end

      it 'OpenAI のエラー文に応答の中身が入っていても出さない' do
        allow(chat_client).to receive(:chat).and_raise(OpenAI::Error, "bad response: #{ANALYSIS_MARKER}")

        DreamAnalysisService.analyze('てすとのほんぶん')

        expect(log_output.string).to include('category=api_error error_class=OpenAI::Error')
        expect_no_markers(log_output.string)
      end

      # 途中で切れた JSON の文面は json gem の版で変わる（新しい版は本文を含まない）が、
      # JSON でない文の場合は今の版でも本文の先頭（32文字まで）がそのまま入る。
      # そのためマーカーは32文字より短くしている。
      it '対照実験: JSON::ParserError の message には壊れた本文が入る（このテストの前提）' do
        message = begin
          JSON.parse("#{ANALYSIS_MARKER} です")
        rescue JSON::ParserError => e
          e.message
        end

        expect(message).to include(ANALYSIS_MARKER)
      end
    end

    describe 'MonthlySummaryService（月のふりかえり）' do
      before do
        $openai_client = chat_client
        create(:dream, user: user, title: 'ことしのゆめ', content: 'ほんぶん', created_at: Time.zone.local(2026, 11, 10))
      end

      it '壊れた JSON の中身を出さない' do
        allow(chat_client).to receive(:chat).and_return(chat_response("{\"summary\": \"#{ANALYSIS_MARKER}"))

        result = MonthlySummaryService.generate(user, '2026-11')

        expect(result[:error]).to be_present
        expect(log_output.string).to include('[ai_error] feature=monthly_summary category=invalid_json')
        expect_no_markers(log_output.string)
      end
    end

    describe '音声の夢（AnalyzeDreamJob → AudioAnalysisService）' do
      let(:audio_client) { double('OpenAI::Audio') }
      let!(:dream) do
        create(:dream, user: user, title: '音声記録 2026/11/12 10:00', content: '音声解析中...', analysis_status: 'pending').tap do |d|
          d.audio.attach(io: StringIO.new('fake audio'), filename: 'dream.webm', content_type: 'audio/webm')
        end
      end

      before do
        allow(chat_client).to receive(:audio).and_return(audio_client)
        allow(audio_client).to receive(:transcribe).and_return('text' => TRANSCRIPT_MARKER)
        allow(chat_client).to receive(:chat).and_return(chat_response("{\"analysis\": \"#{ANALYSIS_MARKER}"))
        $openai_client = chat_client
      end

      # 1回失敗させてから、3回とも失敗したときの処理（retries_exhausted）まで進める。
      # リトライの間は書き起こしの控えを analysis_json に置く（本人のデータ）が、
      # 最終失敗で固定文言に置き換わることも確かめる
      def run_job
        job = AnalyzeDreamJob.new(dream.id)
        job.perform(dream.id)
        nil
      rescue StandardError => e
        begin
          job.send(:retries_exhausted, e)
        rescue StandardError
          nil
        end
        e
      end

      it 'ログに書き起こしも分析文も出さない' do
        error = run_job

        expect(error).to be_a(AudioAnalysisService::AnalysisError) # リトライのために外へ出る
        expect(dream.reload.analysis_status).to eq('failed')
        expect(log_output.string).to include('[ai_error] feature=audio_analysis category=invalid_json')
        expect_no_markers(log_output.string)
      end

      def sentry_payload_for(error)
        # sentry-rails の ActiveJob 連携が作るのと同じ形のイベントを、本番の before_send に通す
        event = Sentry::ErrorEvent.new(configuration: Sentry.configuration)
        event.add_exception_interface(error, mechanism: Sentry::Mechanism.new)
        event.extra = { active_job: 'AnalyzeDreamJob', arguments: [dream.id], job_id: 'job-id-for-spec' }
        Sentry.configuration.before_send.call(event, {}).to_json_compatible.to_s
      end

      {
        '途中で切れた JSON' => "{\"analysis\": \"#{ANALYSIS_MARKER}",
        # JSON::ParserError の message に本文の先頭が入る形。cause に残ると Sentry に送られる
        'JSON でない文' => "#{ANALYSIS_MARKER} です"
      }.each do |label, broken_content|
        it "#{label}: Sentry へ送るイベント（例外の連なり・ジョブ引数）に書き起こしも分析文も入らない" do
          allow(chat_client).to receive(:chat).and_return(chat_response(broken_content))

          error = run_job
          serialized = sentry_payload_for(error)

          expect(error.cause).to be_nil
          expect(serialized).to include('AnalysisError') # 何が起きたかは残る
          expect_no_markers(serialized)
          expect_no_markers(dream.reload.analysis_json.to_s) # 画面に返す失敗理由にも入らない
        end
      end

      it 'OpenAI のエラー: エラー文に応答が入っていても Sentry のイベントに入らない' do
        allow(chat_client).to receive(:chat).and_raise(OpenAI::Error, "bad response: #{ANALYSIS_MARKER}")

        error = run_job

        expect(error).to be_a(AudioAnalysisService::AnalysisError)
        expect(error.cause).to be_nil
        expect_no_markers(sentry_payload_for(error))
        expect_no_markers(log_output.string)
      end
    end
  end
end
