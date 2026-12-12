# frozen_string_literal: true

require "securerandom"

# AI（OpenAI）まわりの失敗をログに残すための小さな窓口。
#
# 【なぜ必要か】AI の応答には、夢の本文を言い換えた分析文や音声の書き起こしが入る。
# JSON::ParserError の message は壊れた本文の一部をそのまま含み、
# OpenAI::Error の message や inspect も応答の中身を含むことがある。
# そのため「何が書いてあったか」は一切出さず、「何が起きたか」だけを出す。
#
# 出すもの: 機能名・エラーの分類・例外クラス名・（あれば）応答の長さと夢の ID・相関 ID。
# 相関 ID は毎回作る乱数で、利用者や夢の中身とは関係しない。画面のエラーと突き合わせるときに使う。
#
# 使い方:
#   AiErrorLog.error(feature: :dream_analysis, category: :invalid_json, error: e, response_length: content.length)
module AiErrorLog
  FEATURES = %i[dream_analysis audio_analysis monthly_summary].freeze
  CATEGORIES = %i[empty_response truncated refusal invalid_json unexpected_shape api_error timeout save_failed unexpected_error].freeze
  UNKNOWN = "unknown"

  # 出力した行の相関 ID を返す（呼び出し側で使わなくてもよい）。
  def self.error(feature:, category:, error: nil, response_length: nil, dream_id: nil)
    correlation_id = SecureRandom.hex(8)
    Rails.logger.error(
      build_line(
        feature: feature,
        category: category,
        error: error,
        response_length: response_length,
        dream_id: dream_id,
        correlation_id: correlation_id
      )
    )
    correlation_id
  end

  # 値はすべて決まった形（一覧にある記号・定数名・整数・16進数）に限る。
  # 呼び出し側がうっかり文字列を渡しても、本文がログに混ざらない。
  def self.build_line(feature:, category:, error:, response_length:, dream_id:, correlation_id:)
    parts = [
      "[ai_error]",
      "feature=#{allowed(feature, FEATURES)}",
      "category=#{allowed(category, CATEGORIES)}"
    ]
    parts << "error_class=#{safe_class_name(error)}" if error
    parts << "response_length=#{response_length}" if response_length.is_a?(Integer)
    parts << "dream_id=#{dream_id}" if dream_id.is_a?(Integer)
    parts << "correlation_id=#{correlation_id}"
    parts.join(" ")
  end

  def self.allowed(value, list)
    symbol = value.respond_to?(:to_sym) ? value.to_sym : nil
    list.include?(symbol) ? symbol.to_s : UNKNOWN
  end

  # 無名クラスや、名前が定数の形でないものは出さない
  def self.safe_class_name(error)
    name = error.class.name.to_s
    name.match?(/\A[A-Z][A-Za-z0-9_]*(::[A-Z][A-Za-z0-9_]*)*\z/) ? name : UNKNOWN
  end

  private_class_method :build_line, :allowed, :safe_class_name
end
