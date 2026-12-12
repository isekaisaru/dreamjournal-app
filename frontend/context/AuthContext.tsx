"use client";

import React, {
  createContext,
  useContext,
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  ReactNode,
} from "react";
import { usePathname, useRouter } from "next/navigation";
import apiClient, { ApiError } from "@/lib/apiClient";
import type { User } from "@/app/types";

type AuthStatus = "checking" | "authenticated" | "unauthenticated";

type AuthContextType = {
  authStatus: AuthStatus;
  isLoggedIn: boolean;
  user: User | null;
  userId: string | null;
  login: (userData: User) => void;
  logout: () => Promise<void>;
  deleteUser: () => Promise<void>;
  error: string | null;
  /**
   * 認証確認が一時障害（502/503/504/通信エラー）で再試行の上限に達したら true。
   * このとき authStatus は "checking" のまま（セッションを消さないため）。
   */
  authUnavailable: boolean;
  /** authUnavailable のときだけ、認証確認を最初からやり直す。それ以外は何もしない */
  retryAuth: () => void;
};

const AuthContext = createContext<AuthContextType | undefined>(undefined);
const AUTH_HINT_KEY = "dreamjournal_auth_hint";
export const AUTH_RETRY_LIMIT = 3;
export const AUTH_RETRY_DELAY_MS = 6_000;
export const AUTH_UNAVAILABLE_MESSAGE =
  "サーバーへの接続に失敗しました。少し待ってから、もう一度試してください。";
export const AUTH_VERIFY_PATH_PREFIXES = [
  "/home",
  "/dream",
  "/forest",
  "/insights",
  "/settings",
  "/profiles",
  "/subscription",
  "/register",
  "/room",
];

function hasAuthHint(): boolean {
  if (typeof window === "undefined") return false;
  return window.localStorage.getItem(AUTH_HINT_KEY) === "1";
}

function setAuthHint(enabled: boolean): void {
  if (typeof window === "undefined") return;
  if (enabled) {
    window.localStorage.setItem(AUTH_HINT_KEY, "1");
  } else {
    window.localStorage.removeItem(AUTH_HINT_KEY);
  }
}

function shouldVerifyPath(pathname: string | null): boolean {
  if (!pathname) return false;
  return AUTH_VERIFY_PATH_PREFIXES.some(
    (prefix) => pathname === prefix || pathname.startsWith(`${prefix}/`)
  );
}

function getInitialAuthStatus(pathname: string | null): AuthStatus {
  return shouldVerifyPath(pathname) ? "checking" : "unauthenticated";
}

// verify の結果が前と同じ中身なら、同じオブジェクトを使い続ける。
// 画面移動のたびに新しい user オブジェクトを作ると、user に依存する
// useEffect がむだに走り、API の取り直しが起きるため。
function isSameUser(a: User | null, b: User): boolean {
  if (!a) return false;
  return JSON.stringify(a) === JSON.stringify(b);
}

export const AuthProvider = ({ children }: { children: ReactNode }) => {
  const router = useRouter();
  const pathname = usePathname();
  const [authStatus, setAuthStatus] = useState<AuthStatus>(() =>
    getInitialAuthStatus(pathname)
  );
  const [user, setUser] = useState<User | null>(null);
  const [userId, setUserId] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [authUnavailable, setAuthUnavailable] = useState(false);
  // retryAuth() で増やし、下の認証チェックを pathname が同じままやり直す
  const [verifyAttempt, setVerifyAttempt] = useState(0);
  // 同じタイミングで retryAuth が何度呼ばれても（連打・online と focus の同時発火）
  // やり直しは1回だけにするための、描画を待たない印
  const authUnavailableRef = useRef(false);

  // isLoggedInは後方互換性のために残す
  const isLoggedIn = authStatus === "authenticated";

  // 画面移動の時点で「ログイン済み」だったかを、描画を待たずに知るための印。
  // ログイン済みなら verify を裏で行い、authStatus を "checking" に戻さない。
  // 下の認証チェックより先に宣言する（layout effect は宣言順に走る）。
  const authStatusRef = useRef<AuthStatus>(authStatus);
  useLayoutEffect(() => {
    authStatusRef.current = authStatus;
  }, [authStatus]);

  // pathname 変化ごとにリセットされるリトライカウンター・タイマー
  const retryCountRef = useRef(0);
  const retryTimeoutRef = useRef<ReturnType<typeof setTimeout> | null>(null);

  // ---------------------------
  // pathname 変化時に認証チェック
  // ---------------------------
  useLayoutEffect(() => {
    let mounted = true;
    retryCountRef.current = 0;
    authUnavailableRef.current = false;
    setAuthUnavailable(false);

    const shouldVerify = hasAuthHint() || shouldVerifyPath(pathname);

    if (!shouldVerify) {
      setAuthStatus("unauthenticated");
      setUser(null);
      setUserId(null);
      return () => {
        mounted = false;
      };
    }

    // すでにログイン済みの状態で画面を移動したときは「裏で確認」にする。
    // "checking" に戻すと、各ページとグローバル部品（PendingDreamsMonitor 等）が
    // authStatus の変化を見て一斉に API を取り直し、画面移動のたびに
    // 読み込み表示と /dreams の再取得が起きていたため。
    // 確認の結果ログインが切れていれば、従来どおり unauthenticated にする。
    const isBackgroundCheck = authStatusRef.current === "authenticated";

    if (!isBackgroundCheck) {
      setAuthStatus("checking");
    }

    const verifyToken = async () => {
      try {
        const res = await apiClient.get<{ user: User }>("/auth/verify");

        if (!mounted) return;

        if (res?.user) {
          const nextUser: User = { ...res.user, id: String(res.user.id) };
          setAuthHint(true);
          setUser((prev) => (isSameUser(prev, nextUser) ? prev : nextUser));
          setUserId(String(res.user.id));
          setAuthStatus("authenticated");
          setError(null);
        } else {
          setAuthHint(false);
          setAuthStatus("unauthenticated");
        }
      } catch (err) {
        if (!mounted) return;

        const status = err instanceof ApiError ? err.status : 0;

        // 明示的な一時障害ステータスのみリトライ対象とする。
        // 0 = ネットワークエラー / タイムアウト（fetch が例外を投げる場合）
        // 403 / 404 / 500 など列挙外のエラーは恒久的障害とみなしてログアウト扱いにする。
        const TRANSIENT_STATUSES = new Set([0, 502, 503, 504]);

        if (!TRANSIENT_STATUSES.has(status)) {
          // 401 / 403 / 404 / 500 など → 認証切れまたは恒久的エラー → ログアウト扱い
          setAuthHint(false);
          setAuthStatus("unauthenticated");
          setUser(null);
          setUserId(null);
          return;
        }

        // 裏での確認が一時障害で失敗しただけなら、ログイン済みの表示を保つ。
        // 次の画面移動でまた確認するので、ここではリトライも案内も出さない。
        if (isBackgroundCheck) {
          return;
        }

        // 502 / 503 / 504 / network error = Render 起動待ちや一時障害
        // authHint・user・authStatus を即クリアせず、最大3回リトライする
        if (retryCountRef.current < AUTH_RETRY_LIMIT) {
          retryCountRef.current += 1;
          setError("サーバーを起動しています。しばらくお待ちください。");
          retryTimeoutRef.current = setTimeout(() => {
            if (mounted) verifyToken();
          }, AUTH_RETRY_DELAY_MS);
        } else {
          // リトライ上限に達しても authHint は消さず unauthenticated にしない。
          // authStatus は "checking" のままにして、各ページの「確認中は何もしない」
          // 守り（/trial で新しい体験アカウントを作らない等）をそのまま効かせる。
          // 代わりに authUnavailable を立て、画面に「もう一度試す」を出す。
          authUnavailableRef.current = true;
          setAuthUnavailable(true);
          setError(AUTH_UNAVAILABLE_MESSAGE);
        }
      }
    };

    verifyToken();

    return () => {
      mounted = false;
      if (retryTimeoutRef.current !== null) {
        clearTimeout(retryTimeoutRef.current);
        retryTimeoutRef.current = null;
      }
    };
  }, [pathname, verifyAttempt]);

  // ---------------------------
  // retryAuth（「もう一度試す」・自動再開）
  // ---------------------------
  const retryAuth = useCallback(() => {
    // 上限に達していないとき（確認中・ログイン済み・未ログイン）は何もしない。
    // 余計な verify を増やさず、確認中の再試行と重ならないようにする。
    if (!authUnavailableRef.current) return;
    authUnavailableRef.current = false;
    setAuthUnavailable(false);
    setError("サーバーを起動しています。しばらくお待ちください。");
    setVerifyAttempt((n) => n + 1);
  }, []);

  // 上限に達しているときだけ、通信が戻ったとき・タブに戻ったときに1回やり直す。
  // 定期的なポーリングはしない（バックエンドが落ちている間の通信を増やさない）。
  useEffect(() => {
    if (!authUnavailable) return;
    const handleOnline = () => retryAuth();
    const handleVisibility = () => {
      if (document.visibilityState === "visible") retryAuth();
    };
    window.addEventListener("online", handleOnline);
    document.addEventListener("visibilitychange", handleVisibility);
    return () => {
      window.removeEventListener("online", handleOnline);
      document.removeEventListener("visibilitychange", handleVisibility);
    };
  }, [authUnavailable, retryAuth]);

  // ---------------------------
  // login
  // ---------------------------
  const login = useCallback((userData: User) => {
    authUnavailableRef.current = false;
    setAuthUnavailable(false);
    setError(null);
    setAuthHint(true);
    setUser(userData);
    setUserId(userData.id);
    setAuthStatus("authenticated");
  }, []);

  // ---------------------------
  // logout
  // ---------------------------
  const logout = useCallback(async () => {
    try {
      await apiClient.post("/auth/logout");
    } catch (error) {
      console.error("Logout API failed:", error);
    } finally {
      authUnavailableRef.current = false;
      setAuthUnavailable(false);
      setAuthHint(false);
      setAuthStatus("unauthenticated");
      setUser(null);
      setUserId(null);
      setError(null);

      router.push("/login");
    }
  }, [router]);

  // ---------------------------
  // deleteUser
  // ---------------------------
  const deleteUser = useCallback(async () => {
    if (!userId) {
      setError("ユーザーIDが存在しません");
      throw new Error("ユーザーIDが存在しません");
    }
    try {
      await apiClient.delete(`/users/${userId}`);
    } catch (err) {
      setError("アカウント削除に失敗しました");
      throw err;
    }
    // バックエンドの destroy が認証Cookieを破棄済みのため、
    // /auth/logout は呼ばずローカルの認証状態だけをクリアする
    setAuthHint(false);
    setAuthStatus("unauthenticated");
    setUser(null);
    setUserId(null);
    setError(null);
  }, [userId]);

  return (
    <AuthContext.Provider
      value={{
        authStatus,
        isLoggedIn,
        user,
        userId,
        login,
        logout,
        deleteUser,
        error,
        authUnavailable,
        retryAuth,
      }}
    >
      {children}
    </AuthContext.Provider>
  );
};

export const useAuth = (): AuthContextType => {
  const ctx = useContext(AuthContext);
  if (!ctx) throw new Error("useAuth must be used in AuthProvider");
  return ctx;
};
