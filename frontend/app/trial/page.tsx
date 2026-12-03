"use client";

import { useEffect, useRef, useState } from "react";
import Link from "next/link";
import MorpheusSmall from "@/app/components/MorpheusSmall";
import apiClient from "@/lib/apiClient";
import { useAuth } from "@/context/AuthContext";
import { Dream, User } from "@/app/types";
import {
  ApiError,
  createDream,
  previewAnalysis,
  updateDream,
  verifyAuth,
} from "@/lib/apiClient";
import { Sparkles, Loader2 } from "lucide-react";

type AnalysisResult = {
  analysis: string;
  emotion_tags: string[];
};

const MAX_TRIAL_DREAMS = 7;
const MAX_TRIAL_ANALYSES = 3;

// バックエンドの Dream を、このページのローカル表示形式へ変換する。
const toLocalDream = (
  dream: Dream
): { title: string; description: string; analysis?: AnalysisResult } => ({
  title: dream.title,
  description: dream.content ?? "",
  analysis:
    dream.analysis_status === "done" && dream.analysis_json
      ? {
          analysis: dream.analysis_json.analysis,
          emotion_tags: dream.analysis_json.emotion_tags,
        }
      : undefined,
});

export default function TrialPage() {
  const { authStatus, user, login } = useAuth();

  // 認証済みユーザーもこのページは使える（自分のアカウントでAI分析される）
  // LPからの遷移で未認証の場合は、AI分析ボタン押下時にトライアルログインを自動実行

  const [dreams, setDreams] = useState<
    { title: string; description: string; analysis?: AnalysisResult }[]
  >([]);
  const [title, setTitle] = useState("");
  const [description, setDescription] = useState("");

  // 既存のtrial夢をDBから読み込み中かどうか。
  // Rails側は current_user.dreams.count（DB累計）で7件上限を強制しているが、
  // このページの dreams state は毎回空配列から始まるため、既存の夢がある
  // trialユーザーがリロードすると「0/7」に見えてしまっていた（表示上の不整合、
  // データは失われていない）。初回マウント時に一度だけ既存件数を取り込んで補正する。
  const [isLoadingExistingDreams, setIsLoadingExistingDreams] = useState(false);
  // "idle": 未着手 / "loading": 取得中 / "done": 判定・取得済み。
  // 完了(done)後は、ページ内でtrial_loginが後から発生してもこの判定を
  // やり直さない（直後の setDreams(prev => [...prev, 新規夢]) を空配列取得結果で
  // 上書きしてしまう競合を避けるため）。一方、開発時のReact Strict Modeによる
  // setup→cleanup→setupの二重実行では、取得完了前にcleanupが走るため
  // "loading"から"idle"へ戻し、直後の再setupで正しく最初からやり直せるようにする。
  const existingDreamsFetchStateRef = useRef<"idle" | "loading" | "done">(
    "idle"
  );

  // AI分析関連
  const [isAnalyzing, setIsAnalyzing] = useState(false);
  const [isLoggingIn, setIsLoggingIn] = useState(false);
  const [analysisError, setAnalysisError] = useState("");
  const [analysisCount, setAnalysisCount] = useState(0);
  const [analysisLimitReached, setAnalysisLimitReached] = useState(false);
  // 「記録だけする」でDBへ保存している最中かどうか（二重送信防止）
  const [isSaving, setIsSaving] = useState(false);

  // checking中はボタンを無効化するためのフラグ
  const isAuthChecking = authStatus === "checking";

  // 初回のauthStatus確定時、既にログイン中のtrialユーザーであれば
  // DB上の既存の夢を読み込み、件数表示とボタンの活性制御を実態に合わせる。
  // 対象は trial_user かつ非premium のみ。
  // - 本登録ユーザー（trial_user !== true）はこれまでどおり対象外
  //   （このページの元々の上限表示は本登録ユーザーには効いていないため、挙動を変えない）
  // - premium: true の trial 由来ユーザーは、バックエンドの
  //   check_trial_dream_limit が明示的に7件上限から除外している
  //   （課金済みなのに/trialだけ書けなくなるのを防ぐ）
  // 未認証の新規訪問者は取得自体を行わない。
  useEffect(() => {
    if (isAuthChecking) return;
    if (existingDreamsFetchStateRef.current !== "idle") return;

    // 未ログインに見えても、ここでは "done" にしない。
    // /trial は認証確認の対象パスではないため、再読み込み直後の最初の描画では
    // authStatus が "unauthenticated" から始まり、そのあと "checking" →
    // "authenticated" と変わる。最初の "unauthenticated" で "done" にすると、
    // 体験中の人が再読み込みしたときに保存済みの夢を読み込まなくなる
    // （2026-12-02 本番QAで発見）。このページで体験を始めたときは、
    // ensureTrialSession が先に "done" にするので、読み込みと競合しない。
    if (authStatus !== "authenticated") return;

    if (!user?.trial_user || user?.premium) {
      existingDreamsFetchStateRef.current = "done";
      return;
    }

    existingDreamsFetchStateRef.current = "loading";
    let cancelled = false;
    setIsLoadingExistingDreams(true);

    apiClient
      .get<Dream[]>("/dreams")
      .then((existingDreams) => {
        if (cancelled) return;
        setDreams(existingDreams.map(toLocalDream));
      })
      .catch(() => {
        // 取得失敗時は空のまま進める。DB上の累計7件強制はバックエンド側で
        // 引き続き働くため、表示が一時的に不正確でもデータは保護される。
      })
      .finally(() => {
        if (cancelled) return;
        setIsLoadingExistingDreams(false);
        existingDreamsFetchStateRef.current = "done";
      });

    return () => {
      cancelled = true;
      // Strict Mode（開発時のみ）の合成cleanupで、取得完了前に中断された場合は
      // idle へ戻す。直後の再setupがこの中断分を正しくやり直せるようにするため。
      if (existingDreamsFetchStateRef.current === "loading") {
        existingDreamsFetchStateRef.current = "idle";
        setIsLoadingExistingDreams(false);
      }
    };
  }, [authStatus, isAuthChecking, user]);

  // トライアルセッションを確保する（未認証ならトライアルアカウントを自動作成）。
  // 成功したら true、失敗したらエラー文言を立てて false を返す。
  const ensureTrialSession = async (): Promise<boolean> => {
    if (authStatus !== "unauthenticated") return true;

    let verified: Awaited<ReturnType<typeof verifyAuth>>;
    try {
      verified = await verifyAuth();
    } catch {
      // verify が失敗したときは既存セッション保護を優先して中断する
      setAnalysisError(
        "ログインじょうたいの かくにんに しっぱい したよ。もういちど ためしてね。"
      );
      return false;
    }

    // このあと authStatus が "authenticated" に変わっても、useEffect 側の
    // 既存の夢の読み込みで画面の一覧を上書きしないようにする
    // （直後に setDreams(prev => [...prev, 新しい夢]) で足す夢と競合するため）。
    existingDreamsFetchStateRef.current = "done";

    if (verified?.user) {
      // Cookie のセッションは生きていたのに、画面は未ログインとして始まった場合
      // （localStorage の手がかりが消えていた等）。体験中の人なら、ここで既存の夢を
      // 先に読み込んでおく。await してから戻るので、このあと足す新しい夢とは競合しない。
      if (verified.user.trial_user && !verified.user.premium) {
        try {
          const existingDreams = await apiClient.get<Dream[]>("/dreams");
          setDreams(existingDreams.map(toLocalDream));
        } catch {
          // 読み込めなくても保存は続ける。件数の上限はバックエンドが守る。
        }
      }
      login(verified.user);
      return true;
    }

    setIsLoggingIn(true);
    try {
      // メール・パスワードはサーバーがランダムに発行する（画面からは送らない）。
      // 以前は全員が同じ固定パスワードだったため、通常ログインで他人の体験用
      // アカウントに入れてしまった。体験中に戻る手段は Cookie のセッションだけ。
      const res = await apiClient.post<{ user: User }>("/auth/trial_login");
      if (res?.user) {
        login({ ...res.user, id: String(res.user.id) });
      }
      // Cookieが設定されるのを待つ
      await new Promise((r) => setTimeout(r, 500));
      return true;
    } finally {
      setIsLoggingIn(false);
    }
  };

  // 体験版で書いた夢もDBへ保存する。
  // 以前は React の state に積むだけだったため、画面には「記録した夢」と出るのに
  // 再読み込みで消え、本登録しても引き継がれなかった（実データの損失）。
  const persistDream = () =>
    createDream({
      title: title.trim() || `ゆめ ${dreams.length + 1}`,
      content: description.trim(),
    });

  // 保存の失敗理由は、件数上限などバックエンドが日本語で返してくれるものがあるため、
  // 取得できるならそれをそのまま見せる。
  const saveErrorMessage = (err: unknown) =>
    err instanceof ApiError && err.message
      ? err.message
      : "ゆめを のこせなかったよ。もういちど ためしてね。";

  // トライアルログイン → AI分析 → 保存の一連フロー
  const handleAnalyze = async () => {
    if (!description.trim()) {
      setAnalysisError("ゆめの おはなしを かいてね。");
      return;
    }

    if (dreams.length >= MAX_TRIAL_DREAMS) {
      setAnalysisError("ここに かける ゆめは 7こ まで だよ。");
      return;
    }

    // 認証確認中は実行しない（既存セッションを上書きしないため）
    if (isAuthChecking) {
      setAnalysisError("じゅんびちゅう... すこしまってね。");
      return;
    }

    setIsAnalyzing(true);
    setAnalysisError("");

    try {
      if (!(await ensureTrialSession())) return;

      // 先に保存してから分析する。
      // 逆順にすると、保存が失敗したときに「3回しかないAI分析だけ消費して、
      // 夢も分析結果も残らない」という一番損な結果になる。
      let saved: Awaited<ReturnType<typeof persistDream>>;
      try {
        saved = await persistDream();
      } catch (err: unknown) {
        setAnalysisError(saveErrorMessage(err));
        return;
      }

      // ここから先が失敗しても、夢はすでに保存されているので失われない。
      let result: AnalysisResult | undefined;
      try {
        result = await previewAnalysis(description);
      } catch (err: unknown) {
        const message = err instanceof Error ? err.message : "";
        if (message.includes("分析上限")) {
          setAnalysisLimitReached(true);
          setAnalysisError("");
        } else {
          setAnalysisError("ぶんせきは できなかったけど、ゆめは のこして あるよ。");
        }
      }

      if (result) {
        // 分析結果を保存済みの夢へ紐づける。
        // 失敗しても夢そのものは残っているので、画面の表示は続ける。
        try {
          await updateDream(saved.id, {
            analysis_json: result,
            analysis_status: "done",
          });
        } catch {
          // 紐づけだけの失敗。夢は保存済みなので黙って表示を続ける
        }
        setAnalysisCount((prev) => prev + 1);
      }

      setDreams((prev) => [
        ...prev,
        {
          title: title.trim() || `ゆめ ${prev.length + 1}`,
          description,
          analysis: result,
        },
      ]);
      setTitle("");
      setDescription("");
    } catch {
      // ensureTrialSession（trial_login）の失敗など、上で拾えなかった例外。
      // ここが無いと未処理のPromise拒否になり、画面に何も出ないまま終わる。
      setAnalysisError("いま うまく つながらなかったよ。もういちど ためしてね。");
    } finally {
      setIsAnalyzing(false);
      setIsLoggingIn(false);
    }
  };

  // 分析なしで記録する（DBへ保存する）
  const addDreamWithoutAnalysis = async () => {
    if (!description.trim()) {
      setAnalysisError("ゆめの おはなしを かいてね。");
      return;
    }
    if (dreams.length >= MAX_TRIAL_DREAMS) {
      setAnalysisError("ここに かける ゆめは 7こ まで だよ。");
      return;
    }
    if (isAuthChecking) {
      setAnalysisError("じゅんびちゅう... すこしまってね。");
      return;
    }

    setIsSaving(true);
    setAnalysisError("");

    try {
      if (!(await ensureTrialSession())) return;

      await persistDream();

      setDreams((prev) => [
        ...prev,
        { title: title.trim() || `ゆめ ${prev.length + 1}`, description },
      ]);
      setTitle("");
      setDescription("");
    } catch (err: unknown) {
      setAnalysisError(saveErrorMessage(err));
    } finally {
      setIsSaving(false);
    }
  };

  // 「残りAI分析: N回」を、サーバーが数えている使用回数（trial_analysis_count）に合わせる。
  // analysisCount はページの中だけの数で、再読み込みすると0から始まっていた。
  // そのため、2回使った人が再読み込みすると「3回」と出て、次の分析で急に上限の案内が出ていた
  // （上限そのものはサーバーが正しく守っている）。
  // 大きい方を採るので、このページで分析した直後に user が古いままでも、数が戻ったり二重に数えたりしない。
  // 対象は、上限がかかるトライアル（trial_user かつ非premium）だけ。本登録ユーザーの表示は変えない。
  const serverTrialAnalysisCount =
    user?.trial_user && !user?.premium ? (user.trial_analysis_count ?? 0) : 0;
  useEffect(() => {
    if (serverTrialAnalysisCount <= 0) return;
    setAnalysisCount((prev) => Math.max(prev, serverTrialAnalysisCount));
    if (serverTrialAnalysisCount >= MAX_TRIAL_ANALYSES) {
      setAnalysisLimitReached(true);
    }
  }, [serverTrialAnalysisCount]);

  return (
    <div className="max-w-2xl mx-auto p-4 sm:p-6">
      {/* ヘッダー */}
      <div className="mb-8">
        <h1 className="text-2xl font-bold mb-2">YumeTree を体験する</h1>
        <MorpheusSmall
          expression="curious"
          title="夢を記録してみましょう"
          message="夢の内容を書いて「AIにきいてみる」を押すと、感情と意味を読み解きます。登録後は、声での記録も試せます。夢からのAI画像生成はプレミアムプランで使えます。"
        />
      </div>

      {/* 入力フォーム */}
      <div className="mb-8 p-5 sm:p-6 bg-card border border-border rounded-2xl">
        <h2 className="text-lg font-bold mb-4">夢を記録してみよう</h2>

        <div className="mb-3">
          <label htmlFor="title" className="block text-sm text-muted-foreground mb-1">
            夢のタイトル（なくてもOK）
          </label>
          <input
            id="title"
            type="text"
            value={title}
            onChange={(e) => setTitle(e.target.value)}
            placeholder="空を飛んだ夢"
            className="w-full px-3 py-2 bg-background border border-input rounded-xl text-sm text-foreground placeholder:text-muted-foreground/60 focus:outline-none focus:ring-2 focus:ring-sky-500/50"
          />
        </div>

        <div className="mb-4">
          <label
            htmlFor="description"
            className="block text-sm text-muted-foreground mb-1"
          >
            見た夢の内容
          </label>
          <textarea
            id="description"
            value={description}
            onChange={(e) => setDescription(e.target.value)}
            placeholder="今朝見た夢を書いてみてください..."
            rows={4}
            className="w-full px-3 py-2 bg-background border border-input rounded-xl text-sm text-foreground placeholder:text-muted-foreground/60 focus:outline-none focus:ring-2 focus:ring-sky-500/50 resize-none"
          />
        </div>

        {analysisError && (
          <p className="text-sm text-amber-600 dark:text-amber-400 mb-3">{analysisError}</p>
        )}

        <div className="flex flex-col sm:flex-row gap-3 items-start sm:items-center">
          {/* メインCTA: AI分析 */}
          <button
            type="button"
            onClick={handleAnalyze}
            disabled={
              isAnalyzing ||
              isSaving ||
              isAuthChecking ||
              isLoadingExistingDreams ||
              analysisLimitReached ||
              dreams.length >= MAX_TRIAL_DREAMS ||
              !description.trim()
            }
            className="
              inline-flex items-center justify-center gap-2 px-6 py-2.5
              bg-gradient-to-r from-sky-500 to-blue-600
              hover:from-sky-400 hover:to-blue-500
              disabled:from-muted disabled:to-muted disabled:text-muted-foreground disabled:cursor-not-allowed
              text-white font-bold text-sm rounded-xl
              shadow-lg shadow-sky-500/20
              transition-all duration-200
            "
          >
            {isAnalyzing ? (
              <>
                <Loader2 size={16} className="animate-spin" />
                {isLoggingIn ? "じゅんびちゅう..." : "ぶんせきちゅう..."}
              </>
            ) : (
              <>
                <Sparkles size={16} />
                AIにきいてみる
              </>
            )}
          </button>

          {/* サブ: 記録だけ */}
          <button
            type="button"
            onClick={addDreamWithoutAnalysis}
            disabled={
              isAnalyzing ||
              isSaving ||
              isAuthChecking ||
              isLoadingExistingDreams ||
              dreams.length >= MAX_TRIAL_DREAMS ||
              !description.trim()
            }
            className="
              inline-flex items-center justify-center px-5 py-2.5
              bg-muted hover:bg-muted/80
              disabled:opacity-40 disabled:cursor-not-allowed
              text-foreground text-sm rounded-xl border border-border
              transition-all duration-200
            "
          >
            {isSaving ? "のこしているよ…" : "記録だけする（分析なし）"}
          </button>

          {/* 残り回数バッジ */}
          {!analysisLimitReached && (
            <span className="text-xs text-muted-foreground sm:ml-1">
              残りAI分析:{" "}
              <span className={`font-bold ${MAX_TRIAL_ANALYSES - analysisCount <= 1 ? "text-amber-600 dark:text-amber-400" : "text-sky-600 dark:text-sky-400"}`}>
                {Math.max(0, MAX_TRIAL_ANALYSES - analysisCount)}回
              </span>
            </span>
          )}
        </div>
      </div>

      {/* 記録した夢リスト */}
      <div className="mb-8">
        <h3 className="text-lg font-bold mb-4">
          {isLoadingExistingDreams
            ? "記録した夢を確認しています…"
            : `記録した夢 (${dreams.length}/${MAX_TRIAL_DREAMS})`}
        </h3>

        {isLoadingExistingDreams ? null : dreams.length === 0 ? (
          <p className="text-sm text-muted-foreground">
            まだ記録がありません。上のフォームから夢を記録してみましょう。
          </p>
        ) : (
          <div className="space-y-4">
            {dreams.map((dream, index) => (
              <div
                key={index}
                className="p-4 bg-card border border-border rounded-2xl"
              >
                <h4 className="font-bold text-sm text-foreground mb-1">
                  {dream.title}
                </h4>
                <p className="text-sm text-muted-foreground mb-3">
                  {dream.description}
                </p>

                {/* AI分析結果 */}
                {dream.analysis && (
                  <div className="p-3 bg-muted/50 border border-sky-500/20 rounded-xl">
                    <p className="text-xs text-sky-600 dark:text-sky-400 font-medium mb-1">
                      モルペウスの分析
                    </p>
                    <p className="text-sm text-foreground leading-relaxed mb-2">
                      {dream.analysis.analysis}
                    </p>
                    {dream.analysis.emotion_tags.length > 0 && (
                      <div className="flex gap-1.5 flex-wrap mb-2">
                        {dream.analysis.emotion_tags.map((tag) => (
                          <span
                            key={tag}
                            className="px-2 py-0.5 rounded-full text-xs bg-sky-500/15 text-sky-700 dark:text-sky-300 border border-sky-500/20"
                          >
                            {tag}
                          </span>
                        ))}
                      </div>
                    )}
                    <p className="text-xs text-muted-foreground">
                      🖼️ 夢からのAI画像生成はプレミアムプランで使えます
                    </p>
                  </div>
                )}
              </div>
            ))}
          </div>
        )}
      </div>

      {/* 分析上限到達時のアップグレードカード */}
      {analysisLimitReached && (
        <div className="mb-6 p-5 bg-gradient-to-br from-sky-900/50 to-blue-900/50 border border-sky-500/40 rounded-2xl text-center shadow-lg shadow-sky-500/10">
          <p className="text-base font-bold text-white mb-1">
            体験版のAI分析を使い切りました
          </p>
          <p className="text-sm text-sky-200 mb-3">
            YumeTreeに登録すると、こんなことができます：
          </p>
          <ul className="text-sm text-sky-100/80 mb-4 space-y-1.5 text-left inline-block">
            <li>✨ AI分析が <span className="font-bold text-white">毎月10回</span> 使える</li>
            <li>🌙 夢を <span className="font-bold text-white">継続して記録</span> できる</li>
            <li>🎙️ <span className="font-bold text-white">声で話すだけ</span> で記録できる</li>
            <li>🖼️ AIが夢を <span className="font-bold text-white">画像にしてくれる</span>（プレミアムプラン）</li>
          </ul>
          <p className="text-xs text-sky-300/70 mb-4">ひとりでも、大切な人とも使えます</p>
          <Link
            href="/register"
            className="
              inline-flex items-center gap-2 px-7 py-3
              bg-gradient-to-r from-sky-500 to-blue-600
              hover:from-sky-400 hover:to-blue-500
              text-white font-bold text-sm rounded-xl
              shadow-lg shadow-sky-500/30
              transition-all duration-200
            "
          >
            <Sparkles size={16} />
            YumeTreeに登録する
          </Link>
        </div>
      )}

      {/* 注意書き + 登録CTA（上限到達時は非表示） */}
      {!analysisLimitReached && (
        <div className="p-4 bg-card border border-border rounded-2xl text-center">
          <p className="text-sm text-muted-foreground mb-1">
            体験版のAI分析は <span className="text-sky-600 dark:text-sky-400 font-medium">3回</span> まで
          </p>
          <p className="text-xs text-muted-foreground/80 mb-4">
            体験用アカウントが自動で作成されます。登録後は継続保存や声での記録に進めます。夢からのAI画像生成はプレミアムプランの機能です。
          </p>
          <Link
            href="/register"
            className="
              inline-flex items-center gap-2 px-6 py-2.5
              bg-gradient-to-r from-violet-500 to-purple-600
              hover:from-violet-400 hover:to-purple-500
              text-white font-bold text-sm rounded-xl
              shadow-lg shadow-violet-500/20
              transition-all duration-200
            "
          >
            <Sparkles size={16} />
            YumeTreeに登録する
          </Link>
        </div>
      )}
    </div>
  );
}
