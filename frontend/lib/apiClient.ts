/**
 * A centralized fetch function for API communication.
 * It handles URL creation, JSON content type, and error handling.
 * For client-side requests, it includes credentials (cookies).
 * For server-side, the token must be passed explicitly in the options.
 *
 * @param endpoint APIエンドポイント (例: '/dreams')

* @param options 追加のfetchオプション。サーバーサイドで認証が必要な場合は `token` を含める。
 * @returns APIからのJSONレスポンス
 */
import { createApiUrl } from "./api-config";
import type {
  Dream,
  DreamProfile,
  DreamRelationship,
  Emotion,
  BackendUser,
  User,
  LoginCredentials,
  RegisterCredentials,
  DreamInput,
} from "@/app/types";

export class ApiError extends Error {
  status!: number;
  data?: any;
  constructor(message: string) {
    super(message);
  }
}

type ApiFetchOptions = RequestInit & { token?: string; timeoutMs?: number };

const DEFAULT_TIMEOUT_MS =
  process.env.NODE_ENV === "development" ? 30_000 : 15_000;
const AUTH_TIMEOUT_MS = 45_000;
const REFRESH_EXCLUDED_ENDPOINTS = new Set([
  "/auth/login",
  "/auth/logout",
  "/auth/refresh",
  "/auth/register",
]);

function endpointPath(endpoint: string): string {
  return endpoint.split("?")[0];
}

function shouldAttemptTokenRefresh(endpoint: string, isServer: boolean): boolean {
  return !isServer && !REFRESH_EXCLUDED_ENDPOINTS.has(endpointPath(endpoint));
}

function resolveTimeoutMs(endpoint: string, timeoutMs?: number): number {
  if (typeof timeoutMs === "number") {
    return timeoutMs;
  }

  if (endpoint.startsWith("/auth/")) {
    return Math.max(DEFAULT_TIMEOUT_MS, AUTH_TIMEOUT_MS);
  }

  return DEFAULT_TIMEOUT_MS;
}

async function fetchWithTimeout(
  url: string,
  options: RequestInit,
  timeoutMs: number,
  endpointLabel: string
): Promise<Response> {
  const timeoutController = new AbortController();
  const timeoutId = setTimeout(() => timeoutController.abort(), timeoutMs);
  const callerSignal = options.signal;
  const requestOptions: RequestInit = { ...options };

  if (typeof AbortSignal.any === "function") {
    const signals = callerSignal
      ? [callerSignal, timeoutController.signal]
      : [timeoutController.signal];
    requestOptions.signal = AbortSignal.any(signals);
  } else {
    // AbortSignal.any未対応環境ではタイムアウトsignalのみ使用
    requestOptions.signal = timeoutController.signal;
  }

  try {
    return await fetch(url, requestOptions);
  } catch (fetchError) {
    if ((fetchError as Error)?.name === "AbortError") {
      if (callerSignal?.aborted) {
        throw fetchError;
      }

      const error = new ApiError(
        `API request to ${endpointLabel} timed out after ${timeoutMs / 1000}s.`
      );
      error.status = 504;
      throw error;
    }
    throw fetchError;
  } finally {
    clearTimeout(timeoutId);
  }
}

type RefreshResult = { ok: boolean; status: number };

// 同時に走っている /auth/refresh（ブラウザのタブ内で1本だけ）
let inFlightRefresh: Promise<RefreshResult> | null = null;

/**
 * アクセストークンの更新を、同時に何本 401 が返ってきても1回にまとめる。
 *
 * バックエンドは refresh のたびにリフレッシュトークンを新しいものに置き換える
 * （古いものは使えなくなる）。画面移動のときは「裏の /auth/verify」と
 * 「ページのデータ取得」が同時に 401 を受け取ることがあり、それぞれが
 * refresh すると、後から送った方は古いトークンで 401 になり、
 * 本当はログイン中なのにログアウト扱いになってしまう。
 * 実行中の refresh があれば、その結果を待って使い回す。
 *
 * 呼び出し元の AbortSignal はつながない（1つのページが離れて中断しても、
 * 同じ refresh を待つほかの呼び出しまで巻き込まないため）。タイムアウトは効く。
 */
function refreshAccessTokenOnce(): Promise<RefreshResult> {
  if (!inFlightRefresh) {
    inFlightRefresh = fetchWithTimeout(
      createApiUrl("/auth/refresh"),
      {
        method: "POST",
        credentials: "include",
        headers: { Accept: "application/json" },
        cache: "no-store",
      },
      resolveTimeoutMs("/auth/refresh"),
      "/auth/refresh"
    )
      .then((res) => ({ ok: res.ok, status: res.status }))
      .finally(() => {
        inFlightRefresh = null;
      });
  }
  return inFlightRefresh;
}

export async function apiFetch<T>(
  endpoint: string,
  options: ApiFetchOptions = {}
): Promise<T> {
  const url = createApiUrl(endpoint);
  const { token, timeoutMs, ...fetchOptions } = options;

  const defaultHeaders: HeadersInit = {
    Accept: "application/json",
  };

  const isServer = typeof window === "undefined";

  // ① credentials はクライアントのみ（サーバーではCookieを手動転送）
  const finalOptions: RequestInit = {
    ...fetchOptions,
    headers: {
      ...defaultHeaders,
      ...fetchOptions.headers,
    },
    ...(isServer ? {} : { credentials: "include" as RequestCredentials }),
  };

  // ② Content-Type は bodyがある非GET/HEAD リクエストのみ付与
  const method = (fetchOptions.method || "GET").toUpperCase();
  const hasBody = finalOptions.body !== undefined && finalOptions.body !== null;
  if (!["GET", "HEAD"].includes(method) && hasBody) {
    (finalOptions.headers as Record<string, string>)["Content-Type"] =
      "application/json";
  }

  if (isServer) {
    // Server-side: Cookieヘッダーを手動で設定
    // 既に上位でCookieが設定されている場合はそれを尊重
    const existingCookie = (fetchOptions.headers as Record<string, string>)
      ?.Cookie;
    if (!existingCookie && token) {
      (finalOptions.headers as Record<string, string>)["Cookie"] =
        `access_token=${encodeURIComponent(token)}`;
    }
  }

  // Always disable cache to ensure fresh data (Fix Stale Data Issue)
  finalOptions.cache = "no-store";

  // ③ Renderコールドスタート対策: タイムアウト（無限ハングを防止）
  // 開発環境: 30秒
  // 本番環境: 通常 15秒 / 認証系は 45秒
  const TIMEOUT_MS = resolveTimeoutMs(endpoint, timeoutMs);
  let response: Response;
  response = await fetchWithTimeout(url, finalOptions, TIMEOUT_MS, endpoint);

  // ⑤ アクセストークン自動リフレッシュ
  // 401 を受け取ったとき、login/logout/refresh 以外なら refresh を試みて1回だけリトライする。
  // /auth/verify や /auth/me でも access_token 期限切れから復旧できるようにする。
  if (response.status === 401 && shouldAttemptTokenRefresh(endpoint, isServer)) {
    const refreshRes = await refreshAccessTokenOnce();

    if (refreshRes.ok) {
      // 新しいアクセストークンが Cookie にセットされたので元のリクエストをリトライ
      response = await fetchWithTimeout(url, finalOptions, TIMEOUT_MS, endpoint);
    } else if (refreshRes.status >= 500) {
      // refresh がサーバー側の障害（Render の起動待ち・502/503/504・500）で失敗したときは、
      // 元の 401 を返さない。401 のままだと「セッションが切れた」と区別できず、
      // AuthContext がログアウト扱いにし、/trial では verifyAuth() が null を返して
      // 新しい体験用アカウントを作り、前の夢がこのブラウザから見えなくなってしまう。
      // refresh の状態コードで失敗させ、一時障害として扱えるようにする。
      const error = new ApiError(
        `API request to /auth/refresh failed with status ${refreshRes.status}.`
      );
      error.status = refreshRes.status;
      throw error;
    }
  }

  if (!response.ok) {
    const error = new ApiError(
      `API request to ${endpoint} failed with status ${response.status}.`
    );
    error.status = response.status;
    const responseBody = await response.text().catch(() => "");

    if (responseBody) {
      try {
        const errorData = JSON.parse(responseBody);
        // Railsのエラー形式に合わせて調整 (より堅牢な形式)
        if (errorData.error) {
          error.message = errorData.error;
        } else if (Array.isArray(errorData.errors)) {
          error.message = errorData.errors.join(", ");
        } else if (
          typeof errorData.errors === "object" &&
          errorData.errors !== null
        ) {
          // { "email": ["has already been taken"], "password": ["is too short"] } のような形式に対応
          error.message = Object.entries(errorData.errors)
            .map(
              ([key, messages]) =>
                `${key} ${Array.isArray(messages) ? messages.join(", ") : messages}`
            )
            .join("; ");
        } else if (errorData.message) {
          error.message = errorData.message;
        }

        error.data = errorData;
      } catch {
        const plainTextBody = responseBody
          .replace(/<[^>]+>/g, " ")
          .replace(/\s+/g, " ")
          .trim();
        if (plainTextBody) {
          error.message = plainTextBody;
        }
        error.data = responseBody;
      }
    }

    throw error;
  }

  // Handle responses with no content
  if (response.status === 204) {
    return null as T;
  }

  return response.json() as Promise<T>;
}

// --- Server Component Data Fetching ---

/**
 * 現在のユーザーの夢を取得します。
 * @param token ユーザーのアクセストークン
 * @param searchParams 夢をフィルタリングするための検索パラメータ
 * @returns 夢の配列を解決するPromise
 */
export async function getMyDreams(
  token: string,
  searchParams: URLSearchParams
): Promise<Dream[]> {
  const queryString = searchParams.toString();
  const endpoint = queryString ? `/dreams?${queryString}` : "/dreams";
  // 明示的にキャッシュを無効化 (User Request No.2)
  return apiFetch(endpoint, { token, cache: "no-store" });
}

/**
 * 現在認証されているユーザーのデータを取得します。
 * @param token ユーザーのアクセストークン
 * @returns The user object.
 */
export async function getMe(token: string): Promise<User> {
  const data = await apiFetch<{ user: BackendUser }>("/auth/me", { token });
  return { ...data.user, id: String(data.user.id) };
}

/**
 * プロフィール情報を更新します（username, age_group, analysis_tone）
 */
export async function updateProfile(data: {
  username?: string;
  age_group?: string;
  analysis_tone?: string;
}): Promise<{ user: User }> {
  const response = await apiFetch<{ user: BackendUser }>("/auth/me", {
    method: "PATCH",
    body: JSON.stringify({ user: data }),
  });
  return { user: { ...response.user, id: String(response.user.id) } };
}

// --- Client Component Functions ---

// Render Free のコールドスタート対策（フロント側のみ）。
// 無アクセス15分でスリープしたバックエンドは、初回リクエストの起動に30〜60秒かかり、
// 1回目のログインだけ /auth/login が 45秒のタイムアウト（504）で失敗することがある。
// その場合に限り、短い間隔を空けて1回だけ自動リトライしてユーザーを自動復帰させる。
// 認証本体（トークン発行・cookie・refresh）や apiFetch の挙動は変更しない。
const LOGIN_COLD_START_RETRY_DELAY_MS = 2_000;
const LOGIN_COLD_START_MAX_RETRIES = 1;
// AuthContext の TRANSIENT_STATUSES と揃える。
// 0 = fetch が例外（ネットワーク/タイムアウト）、502/503/504 = Render 起動中・タイムアウト。
const COLD_START_STATUSES = new Set([0, 502, 503, 504]);

function isColdStartError(error: unknown): boolean {
  if (error instanceof ApiError) {
    return COLD_START_STATUSES.has(error.status);
  }
  // ApiError でない = fetch がネットワークレベルで失敗（status 不明）→ 一時障害として扱う。
  return true;
}

export type ClientLoginOptions = {
  // コールドスタートで自動リトライに入る直前に呼ばれる（attempt は 1 始まり）。
  // ログイン画面が「サーバーを起動中...」の表示を出すために使う。
  onColdStartRetry?: (attempt: number) => void;
  // リトライ前の待機時間。テストで実待ちを避けるために注入可能。
  retryDelayMs?: number;
};

export async function clientLogin(
  credentials: LoginCredentials,
  options: ClientLoginOptions = {}
): Promise<{ user: User }> {
  const { onColdStartRetry, retryDelayMs = LOGIN_COLD_START_RETRY_DELAY_MS } =
    options;

  for (let attempt = 0; ; attempt++) {
    try {
      const response = await apiFetch<{ user: BackendUser }>("/auth/login", {
        method: "POST",
        body: JSON.stringify(credentials),
      });
      return {
        user: { ...response.user, id: String(response.user.id) },
      };
    } catch (error) {
      // コールドスタート（タイムアウト/起動中）以外（401誤パスワード・422等）は即座に投げる。
      if (attempt >= LOGIN_COLD_START_MAX_RETRIES || !isColdStartError(error)) {
        throw error;
      }
      onColdStartRetry?.(attempt + 1);
      await new Promise((resolve) => setTimeout(resolve, retryDelayMs));
    }
  }
}

export async function clientRegister(
  credentials: RegisterCredentials
): Promise<{ user: User }> {
  // Rails often expects parameters nested under a model key
  const response = await apiFetch<{ user: BackendUser }>("/auth/register", {
    method: "POST",
    body: JSON.stringify({ user: credentials }),
  });
  return {
    user: { ...response.user, id: String(response.user.id) },
  };
}

// トライアルユーザーを本登録へ昇格する（同じアカウントのまま夢を引き継ぐ）。
// 認証済みCookieで呼ぶため、登録と違いトークン再発行は不要。
export async function convertTrial(
  credentials: RegisterCredentials
): Promise<{ user: User }> {
  const response = await apiFetch<{ user: BackendUser }>("/auth/convert_trial", {
    method: "PATCH",
    body: JSON.stringify({ user: credentials }),
  });
  return {
    user: { ...response.user, id: String(response.user.id) },
  };
}

export async function clientLogout(): Promise<null> {
  return apiFetch("/auth/logout", {
    method: "POST",
  });
}

// パスワードリセットメール内のリンク（/password-reset/:token）から呼ばれる。
// トークンは使い切り・60分制限で、無効/期限切れ/使用済みのいずれも
// バックエンドが同じ { error: '無効または期限切れのトークンです。' } を返す。
export async function confirmPasswordReset(
  token: string,
  credentials: { password: string; password_confirmation: string }
): Promise<{ message: string }> {
  return apiFetch<{ message: string }>(
    `/password_resets/${encodeURIComponent(token)}`,
    {
      method: "PATCH",
      body: JSON.stringify(credentials),
    }
  );
}

export async function getEmotions(): Promise<Emotion[]> {
  return apiFetch("/emotions");
}

export async function createDream(dream: DreamInput): Promise<Dream> {
  return apiFetch<Dream>("/dreams", {
    method: "POST",
    body: JSON.stringify({ dream }),
  });
}

// 保存済みの夢を部分更新する（体験版で分析結果を後から紐づける用途）。
export async function updateDream(
  id: number,
  dream: Partial<DreamInput>
): Promise<Dream> {
  return apiFetch<Dream>(`/dreams/${id}`, {
    method: "PATCH",
    body: JSON.stringify({ dream }),
  });
}

export async function previewAnalysis(
  content: string
): Promise<{ analysis: string; emotion_tags: string[] }> {
  return apiFetch<{ analysis: string; emotion_tags: string[] }>(
    "/dreams/preview_analysis",
    {
      method: "POST",
      body: JSON.stringify({ content }),
    }
  );
}

export type AnalysisQuota = {
  unlimited?: boolean;
  trial?: boolean;
  used: number | null;
  limit: number | null;
  remaining: number | null;
};

export async function getAnalysisQuota(): Promise<AnalysisQuota> {
  return apiFetch<AnalysisQuota>("/dreams/analysis_quota");
}

// 音声分析の残り回数（無料プランは月の上限、お試しは体験の上限、プレミアムは unlimited）
export type AudioQuota = AnalysisQuota;

export async function getAudioQuota(): Promise<AudioQuota> {
  return apiFetch<AudioQuota>("/audio_quota");
}

export async function getDreamProfiles(): Promise<DreamProfile[]> {
  return apiFetch<DreamProfile[]>("/dream_profiles");
}

/** あるプロフィールの夢を新しい順で全件取得する（夢の木用）。 */
export async function getDreamsForProfile(profileId: number): Promise<Dream[]> {
  return apiFetch<Dream[]>(`/dreams?dream_profile_id=${profileId}`, {
    cache: "no-store",
  });
}

export async function createDreamProfile(data: {
  name: string;
  avatar_emoji: string;
  color: string;
  relationship: DreamRelationship;
  position?: number;
}): Promise<DreamProfile> {
  return apiFetch<DreamProfile>("/dream_profiles", {
    method: "POST",
    body: JSON.stringify(data),
  });
}

export async function updateDreamProfile(
  id: number,
  data: Partial<{ name: string; avatar_emoji: string; color: string; relationship: DreamRelationship; position: number }>
): Promise<DreamProfile> {
  return apiFetch<DreamProfile>(`/dream_profiles/${id}`, {
    method: "PATCH",
    body: JSON.stringify(data),
  });
}

export async function archiveDreamProfile(id: number): Promise<DreamProfile> {
  return apiFetch<DreamProfile>(`/dream_profiles/${id}/archive`, {
    method: "PATCH",
  });
}

export async function restoreDreamProfile(id: number): Promise<DreamProfile> {
  return apiFetch<DreamProfile>(`/dream_profiles/${id}/restore`, {
    method: "PATCH",
  });
}

export async function verifyAuth(): Promise<{ user: User } | null> {
  try {
    const response = await apiFetch<{ user: BackendUser }>("/auth/verify");
    if (!response || !response.user) return null;
    return {
      user: { ...response.user, id: String(response.user.id) },
    };
  } catch (error) {
    // 401エラーの場合は認証されていないとみなし、nullを返す
    if (error instanceof ApiError && error.status === 401) {
      return null;
    }
    // その他のエラーは再スロー
    throw error;
  }
}

// メールアドレス確認（確認メールのリンクから呼ばれる。未ログインでも実行可能）
export async function verifyEmail(
  token: string
): Promise<{ message: string; email_verified: boolean }> {
  return apiFetch<{ message: string; email_verified: boolean }>(
    "/auth/verify_email",
    {
      method: "POST",
      body: JSON.stringify({ token }),
    }
  );
}

// 確認メールの再送（要ログイン）
export async function resendVerificationEmail(): Promise<{ message: string }> {
  return apiFetch<{ message: string }>("/auth/resend_verification", {
    method: "POST",
  });
}

// AI課金機能（分析・画像生成・音声）や決済が「メールアドレス確認が必要」で
// 拒否されたエラーかどうか（backendの require_verified_email が返す403）
export function isEmailVerificationRequiredError(error: unknown): boolean {
  return (
    error instanceof ApiError &&
    error.status === 403 &&
    error.data?.email_verification_required === true
  );
}

const apiClient = {
  get: <T>(url: string, options?: ApiFetchOptions) =>
    apiFetch<T>(url, { ...options, method: "GET", cache: "no-store" }),
  post: <T>(url: string, data?: any, options?: ApiFetchOptions) =>
    apiFetch<T>(url, {
      ...options,
      method: "POST",
      body: data ? JSON.stringify(data) : null,
    }),
  put: <T>(url: string, data?: any, options?: ApiFetchOptions) =>
    apiFetch<T>(url, {
      ...options,
      method: "PUT",
      body: data ? JSON.stringify(data) : null,
    }),
  delete: <T>(url: string, options?: ApiFetchOptions) =>
    apiFetch<T>(url, { ...options, method: "DELETE" }),
};

export default apiClient;
