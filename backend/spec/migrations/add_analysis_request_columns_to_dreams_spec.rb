# frozen_string_literal: true

require 'rails_helper'
require Rails.root.join('db/migrate/20261211000000_add_analysis_request_columns_to_dreams.rb')

# A1a-2: 分析依頼の4列。structure.sql は適用後の状態なので、down → up を例のトランザクションの中で試す
# （PostgreSQL の DDL はトランザクションで戻るので、終わったら元の状態に戻る）。
RSpec.describe AddAnalysisRequestColumnsToDreams do
  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }

  expected_columns = {
    'analysis_request_id' => { sql_type: 'uuid', precision: nil },
    'analysis_requested_at' => { sql_type: 'timestamp(6) without time zone', precision: 6 },
    'analysis_claim_token' => { sql_type: 'uuid', precision: nil },
    'analysis_claimed_at' => { sql_type: 'timestamp(6) without time zone', precision: 6 }
  }.freeze

  def dream_columns
    connection.schema_cache.clear_data_source_cache!('dreams')
    connection.columns(:dreams).index_by(&:name)
  end

  after { Dream.reset_column_information }

  def run_quietly
    ActiveRecord::Migration.suppress_messages { yield }
    Dream.reset_column_information
  end

  it '4列の名前は Dream::ANALYSIS_REQUEST_COLUMNS と同じ（API で隠す一覧とずれない）' do
    expect(expected_columns.keys).to match_array(Dream::ANALYSIS_REQUEST_COLUMNS)
  end

  it '適用後、4列は決めた型で NULL 可・default なし' do
    columns = dream_columns
    expected_columns.each do |name, spec|
      column = columns.fetch(name)
      expect(column.sql_type).to eq(spec[:sql_type]), name
      expect(column.null).to be(true), name
      expect(column.default).to be_nil, name
      expect(column.default_function).to be_nil, name
    end
  end

  it '4列にインデックスは付けない（A1b で必要になったら別に足す）' do
    indexed = connection.indexes(:dreams).flat_map(&:columns)
    expect(indexed & expected_columns.keys).to be_empty
  end

  it 'down で4列だけが消え、ほかの列と既存の行は変わらない' do
    dream = create(:dream, analysis_status: 'done', analysis_json: { 'analysis' => '分析' })
    before_columns = dream_columns.keys
    before_row = connection.select_one("SELECT id, title, content, analysis_status, analysis_json::text, edit_version FROM dreams WHERE id = #{dream.id}")

    run_quietly { migration.down }

    expect(dream_columns.keys).to match_array(before_columns - expected_columns.keys)
    expect(connection.select_one("SELECT id, title, content, analysis_status, analysis_json::text, edit_version FROM dreams WHERE id = #{dream.id}")).to eq(before_row)
  end

  it 'up をやり直すと、既存の行（pending / done / failed）は値を変えず、新しい4列は NULL になる' do
    rows = %w[pending done failed].map { |status| create(:dream, analysis_status: status) }
    run_quietly { migration.down }
    before = connection.select_rows("SELECT id, title, content, analysis_status, updated_at::text, edit_version FROM dreams ORDER BY id")

    run_quietly { migration.up }

    expect(connection.select_rows("SELECT id, title, content, analysis_status, updated_at::text, edit_version FROM dreams ORDER BY id")).to eq(before)
    nulls = connection.select_rows(<<~SQL)
      SELECT analysis_request_id, analysis_requested_at, analysis_claim_token, analysis_claimed_at
        FROM dreams WHERE id IN (#{rows.map(&:id).join(',')})
    SQL
    expect(nulls).to all(eq([nil, nil, nil, nil]))
  end

  it 'up はトランザクションの中で lock_timeout を 3s にする（ロック待ちで後続を詰まらせない）' do
    run_quietly { migration.down }
    run_quietly { migration.up }

    # SET LOCAL は今のトランザクション（例のトランザクション）の中だけで効く
    expect(connection.select_value('SHOW lock_timeout')).to eq('3s')
  end

  it 'DDL トランザクションを切っていない（SET LOCAL が効かなくなるため）' do
    expect(described_class.disable_ddl_transaction).to be_falsey
  end
end
