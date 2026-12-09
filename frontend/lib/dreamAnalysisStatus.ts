import type { Dream } from "@/app/types";

/**
 * 音声の夢を作るとき、書き起こしが終わるまで本文に入れておく仮の文。
 * バックエンドの AnalyzeDreamJob::AUDIO_PLACEHOLDER_CONTENT と同じ文字列にしておくこと。
 * 分析が失敗しても本文はこの文のまま残る（利用者のデータは書き換えない）ので、
 * 画面のほうで「失敗」とわかるように出し分ける。
 */
export const AUDIO_PLACEHOLDER_CONTENT = "音声解析中...";

/** 分析が失敗した夢か（analysis_status が "failed"） */
export function isAnalysisFailed(dream: Pick<Dream, "analysis_status">): boolean {
  return dream.analysis_status === "failed";
}

/** 本文が、音声の書き起こし待ちの仮の文のままか */
export function isAudioPlaceholderContent(content: string | null | undefined): boolean {
  return content === AUDIO_PLACEHOLDER_CONTENT;
}

/**
 * 一覧カードで使う、分析失敗の固定文言。
 * analysis_json.error はサーバーの文言なので画面に出さず、ここで決めた文だけを見せる。
 * API 障害のあいだに録音を何度もやり直させないよう、「時間をおいて」と伝える。
 */
export const ANALYSIS_FAILED_CARD_COPY = {
  badge: "ぶんせき できなかったよ",
  placeholderReplacement: "いまは ぶんせき できなかったよ。じかんを おいて みてね。",
} as const;
