"use client";

import { useEffect, useState } from "react";
import { RefreshCw, WifiOff } from "lucide-react";
import { useAuth } from "@/context/AuthContext";

/**
 * ログインの確認が一時障害（Render の起動待ち・502/503/504・通信エラー）で
 * 再試行の上限に達したときに出す案内。
 *
 * 認証状態は "checking" のまま保たれるので、セッションも保存済みの夢も消えない。
 * ここでは「止まったまま」に見えないよう理由を伝え、「もう一度試す」で
 * 確認をやり直せるようにする。押したあとは確認が終わるまでボタンを止め、
 * 連打で通信が増えないようにする。
 */
export default function AuthUnavailableNotice() {
  const { authStatus, authUnavailable, retryAuth } = useAuth();
  // 押してから確認が終わるまで、案内を消さずに「かくにんちゅう…」を出す
  const [retrying, setRetrying] = useState(false);

  useEffect(() => {
    // 確認が終わった（ログイン済み・未ログイン）か、また上限に達したら戻す
    if (authStatus !== "checking" || authUnavailable) setRetrying(false);
  }, [authStatus, authUnavailable]);

  if (!authUnavailable && !(retrying && authStatus === "checking")) return null;

  const handleRetry = () => {
    setRetrying(true);
    retryAuth();
  };

  return (
    <div
      role="alert"
      className="my-3 w-full rounded-2xl border border-amber-500/40 bg-amber-500/10 p-4"
    >
      <div className="flex items-center gap-2 mb-1">
        <WifiOff size={16} className="text-amber-600 dark:text-amber-400" aria-hidden="true" />
        <p className="text-sm font-medium text-foreground">
          サーバーに つながりませんでした
        </p>
      </div>
      <p className="text-sm text-muted-foreground mb-3">
        ログインは そのままで、記録した夢も 消えていません。少し待ってから、もう一度 試してね。
      </p>
      <button
        type="button"
        onClick={handleRetry}
        disabled={retrying}
        className="inline-flex items-center gap-2 rounded-xl bg-primary px-4 py-2 text-sm font-medium text-primary-foreground disabled:opacity-60 disabled:cursor-not-allowed"
      >
        <RefreshCw size={14} className={retrying ? "animate-spin" : undefined} aria-hidden="true" />
        {retrying ? "かくにんちゅう…" : "もう一度試す"}
      </button>
    </div>
  );
}
