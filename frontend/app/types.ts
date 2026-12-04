export type AgeGroup = "child_small" | "child" | "preteen" | "teen" | "adult";
export type AnalysisTone = "auto" | "gentle_kids" | "junior" | "standard" | "deep";

export type DreamRelationship = "self" | "partner" | "child" | "parent" | "friend" | "pet" | "other";

export interface DreamProfile {
  id: number;
  name: string;
  avatar_emoji: string;
  color: string;
  relationship: DreamRelationship;
  active: boolean;
  position: number;
  archived: boolean;
  created_at: string;
  updated_at: string;
  dreams_count?: number; // 夢の森で木の大きさに使う（/dream_profiles が返す）
}

export interface User {
  id: string; // FrontendではIDを文字列として扱う
  username?: string; // トライアルユーザーは未設定の場合がある
  email?: string;    // トライアルユーザーは未設定の場合がある
  created_at?: string;
  updated_at?: string;
  premium?: boolean;
  age_group?: AgeGroup;
  analysis_tone?: AnalysisTone;
  trial_user?: boolean;          // お試しユーザーかどうか
  trial_analysis_count?: number; // お試しのAI分析 使用回数
  trial_audio_count?: number;    // お試しの音声記録 使用回数
  email_verified?: boolean;      // メールアドレス確認済みかどうか
  trial_migration_deadline?: string | null; // 古いトライアルの本登録期限（YYYY-MM-DD）。対象外は null
}

// Backendから直接受け取るユーザー情報の型。IDは数値。
export interface BackendUser {
  id: number;
  username: string;
  email: string;
  created_at: string;
  updated_at: string;
  premium?: boolean;
  age_group?: AgeGroup;
  analysis_tone?: AnalysisTone;
  trial_user?: boolean;
  trial_analysis_count?: number;
  trial_audio_count?: number;
  email_verified?: boolean;
  trial_migration_deadline?: string | null;
}

export interface Emotion {
  id: number;
  name: string;
}

export interface Dream {
  id: number;
  title: string;
  content?: string;
  userId: number;
  dream_profile_id?: number;
  dream_profile?: Pick<
    DreamProfile,
    "id" | "name" | "avatar_emoji" | "color" | "active"
  > | null;
  created_at: string;
  updated_at: string;
  emotions?: Emotion[];
  analysis_json?: {
    analysis: string;
    text?: string;
    emotion_tags: string[];
  };
  analysis_status?: string;
  analyzed_at?: string;
  generated_image_url?: string;
  image_generated_at?: string;
  /** 利用者の編集の版番号（Issue #561）。#566 より前のバックエンドは返さない */
  edit_version?: number;
}
export type LoginCredentials = {
  email: string;
  password: string;
};

export type RegisterCredentials = {
  email: string;
  username: string;
  password: string;
  password_confirmation: string;
};

// 音声解析結果（Whisper → Rails → Next API のレスポンス）
// 音声解析APIのレスポンス（非同期処理後）
export interface AnalysisResult {
  id: number;
  message: string;
  status: "pending" | "done" | "failed";
  // 後方互換性のため（使う箇所があれば）
  transcript?: string;
  analysis?: string;
  emotion_tags?: string[];
}

// sessionStorage に一時保存するドラフトデータの型
export interface DreamDraftData {
  transcript: string;
  analysis: string | null;
  emotion_tags: string[] | null;
  timestamp?: number;
}

// 夢の作成・更新用データ（フロントエンド→バックエンド）
export interface DreamInput {
  title: string;
  content?: string;
  dream_profile_id?: number;
  emotion_ids?: number[];
  analysis_json?: {
    analysis: string;
    text?: string;
    emotion_tags: string[];
  };
  analysis_status?: string;
  analyzed_at?: string;
}
