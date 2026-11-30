"use client";

import { useEffect, useState, useCallback, useRef } from "react";
import { useRouter, useSearchParams } from "next/navigation";
import Link from "next/link";
import { LayoutGrid, List } from "lucide-react";
import { Dream, Emotion, AgeGroup, DreamProfile } from "@/app/types";
import { useAuth } from "@/context/AuthContext";
import apiClient from "@/lib/apiClient";
import { getEmotions, getAnalysisQuota, AnalysisQuota, getDreamProfiles } from "@/lib/apiClient";
import { getJSTYearMonthKey, getJSTDateStr } from "@/lib/date";
import DreamList from "@/app/components/DreamList";
import { DreamListSkeleton } from "@/app/components/DreamCardSkeleton";
import DreamStatsWidget from "@/app/components/DreamStatsWidget";
import DreamStreakBadge, {
  calculateDreamStreak,
} from "@/app/components/DreamStreakBadge";
import SearchBar from "@/app/components/SearchBar";
import ProfileFilterChips from "@/app/components/ProfileFilterChips";
import DreamEntryLauncher from "@/app/components/DreamEntryLauncher";
import TrialBanner from "@/app/components/TrialBanner";
import EmailVerificationBanner from "@/app/components/EmailVerificationBanner";
import DreamAdventurePanel from "@/app/components/DreamAdventurePanel";
import ForestPreviewWidget from "@/app/components/forest/ForestPreviewWidget";
import WeeklyDreamNewsWidget from "@/app/components/WeeklyDreamNewsWidget";
import { MorpheusGuideHome } from "@/app/components/MorpheusGuide";
import MorpheusHero from "@/app/components/MorpheusHero";
import MorpheusLoginRequired from "@/app/components/MorpheusLoginRequired";
import Loading from "../loading";

type DreamViewMode = "grid" | "list";

/**
 * 年齢帯別ウェルカムコピー
 */
function getHomeCopy(ageGroup: AgeGroup | undefined) {
  switch (ageGroup) {
    case "child_small":
      return {
        heading: "きょうの ゆめを のこそう",
        sub: "ことばでも こえでも だいじょうぶだよ。",
        button: "ゆめを のこす",
        helper: "おすと えらべるよ",
      };
    case "child":
      return {
        heading: "きょうの ゆめを すぐ のこそう",
        sub: "ねむい あさでも だいじょうぶ。ことばでも、こえでも のこせるよ。",
        button: "きょうの ゆめを のこす",
        helper: "おすと、のこしかたを えらべるよ",
      };
    case "preteen":
      return {
        heading: "今日の夢、記録しよう",
        sub: "テキストでも音声でも残せるよ。忘れる前にメモしておこう。",
        button: "夢を記録する",
        helper: "記録方法を選べるよ",
      };
    case "teen":
      return {
        heading: "今日の夢を残しておこう",
        sub: "見た夢はすぐ忘れる。テキストでも音声でも、今すぐ記録できる。",
        button: "夢を記録する",
        helper: "記録方法を選択",
      };
    case "adult":
    default:
      return {
        heading: "今日の夢を記録する",
        sub: "テキスト入力または音声録音で、すばやく残せます。",
        button: "夢を記録する",
        helper: "記録方法を選択できます",
      };
  }
}

function getToneClassByHour(hour: number) {
  if (hour < 6) {
    return {
      backgroundImage:
        "radial-gradient(circle at top, rgba(56,189,248,0.16), transparent 32%), linear-gradient(180deg, rgba(15,23,42,0.96), rgba(30,41,59,0.96))",
    };
  }
  if (hour < 11) {
    return {
      backgroundImage:
        "radial-gradient(circle at top, rgba(251,191,36,0.16), transparent 34%), linear-gradient(180deg, rgba(255,255,255,0.95), rgba(239,246,255,0.96))",
    };
  }
  if (hour < 17) {
    return {
      backgroundImage:
        "radial-gradient(circle at top, rgba(125,211,252,0.14), transparent 34%), linear-gradient(180deg, rgba(248,250,252,0.96), rgba(224,242,254,0.96))",
    };
  }
  return {
    backgroundImage:
      "radial-gradient(circle at top, rgba(251,146,60,0.18), transparent 34%), linear-gradient(180deg, rgba(255,247,237,0.96), rgba(254,215,170,0.24))",
  };
}

/**
 * 夢を月ごとにグループ化する関数
 */
function groupDreamsByMonth(dreams: Dream[]) {
  return dreams.reduce(
    (groupedDreams, dream) => {
      const yearMonth = getJSTYearMonthKey(dream.created_at);

      if (!groupedDreams[yearMonth]) {
        groupedDreams[yearMonth] = [];
      }

      groupedDreams[yearMonth].push(dream);
      return groupedDreams;
    },
    {} as Record<string, Dream[]>
  );
}

/**
 * HomePageコンポーネント
 * - 認証されたユーザーが見るホームページ
 * - クロスドメイン環境（Vercel × Render）のため、Client Componentで実装
 */
export default function HomePage() {
  const { authStatus, user } = useAuth();
  const router = useRouter();
  const searchParams = useSearchParams();

  const [dreams, setDreams] = useState<Dream[]>([]);
  const [loading, setLoading] = useState(true);
  const [errorMessage, setErrorMessage] = useState<string | null>(null);
  const [emotions, setEmotions] = useState<Emotion[]>([]);
  const [profiles, setProfiles] = useState<DreamProfile[]>([]);
  const [isSearchPanelOpen, setIsSearchPanelOpen] = useState(false);
  const [analysisQuota, setAnalysisQuota] = useState<AnalysisQuota | null>(null);
  const [weeklyNewsDreams, setWeeklyNewsDreams] = useState<Dream[]>([]);
  const [weeklyNewsLoading, setWeeklyNewsLoading] = useState(true);
  const [weeklyNewsError, setWeeklyNewsError] = useState(false);
  const [dreamViewMode, setDreamViewMode] = useState<DreamViewMode>("grid");

  // プロフィール切り替え等で検索条件が短時間に変わると、複数のfetchが同時に
  // 飛ぶことがある。ネットワーク遅延で応答が逆転すると、古い（今は選ばれていない）
  // 条件の結果で新しい結果を上書きしてしまうため、常に「最後に発行したリクエスト」の
  // 結果だけを反映するようにする。
  const latestFetchIdRef = useRef(0);

  const fetchDreams = useCallback(async () => {
    if (authStatus !== "authenticated") {
      return;
    }

    const fetchId = ++latestFetchIdRef.current;

    setLoading(true);
    setErrorMessage(null);

    try {
      // 検索パラメータを構築
      const queryParams = new URLSearchParams();
      const query = searchParams.get("query");
      const startDate = searchParams.get("startDate");
      const endDate = searchParams.get("endDate");
      const dreamProfileId = searchParams.get("dream_profile_id");
      const emotionIds = searchParams.getAll("emotion_ids[]");

      if (query) queryParams.set("query", query);
      if (startDate) queryParams.set("start_date", startDate);
      if (endDate) queryParams.set("end_date", endDate);
      if (dreamProfileId) queryParams.set("dream_profile_id", dreamProfileId);
      emotionIds.forEach((id) => queryParams.append("emotion_ids[]", id));

      // APIから夢データを取得
      const queryString = queryParams.toString();
      const url = queryString ? `/dreams?${queryString}` : "/dreams";
      const dreamsData = await apiClient.get<Dream[]>(url);

      // 待っている間に、より新しい条件でのfetchが発行されていたら、この結果は捨てる
      if (fetchId !== latestFetchIdRef.current) {
        return;
      }

      setDreams(dreamsData);
    } catch (error) {
      if (fetchId !== latestFetchIdRef.current) {
        return;
      }
      console.error("Error fetching dreams:", error);
      setErrorMessage(
        "データの取得に失敗しました。ページを再読み込みしてください。"
      );
    } finally {
      if (fetchId === latestFetchIdRef.current) {
        setLoading(false);
      }
    }
  }, [authStatus, searchParams]);

  // 初回マウント時と検索パラメータが変わった時にデータを取得
  useEffect(() => {
    if (authStatus === "authenticated") {
      fetchDreams();
    } else if (authStatus === "unauthenticated") {
      setLoading(false);
    }
  }, [authStatus, fetchDreams]);

  // 「今週のゆめニュース」用の夢を検索・プロフィール絞り込みの影響を受けない
  // 独立取得にする（検索/プロフィールフィルターを変えてもニュース集計が変わらないように）。
  // 直近7日より広めに取得し、正確な7日判定はWeeklyDreamNewsWidget側の既存ロジックに任せる。
  const fetchWeeklyNewsDreams = useCallback(async () => {
    if (authStatus !== "authenticated") {
      return;
    }

    setWeeklyNewsLoading(true);
    setWeeklyNewsError(false);

    try {
      const bufferedStart = new Date(Date.now() - 8 * 24 * 60 * 60 * 1000);
      const queryParams = new URLSearchParams();
      queryParams.set("start_date", getJSTDateStr(bufferedStart));

      const weeklyData = await apiClient.get<Dream[]>(
        `/dreams?${queryParams.toString()}`
      );
      setWeeklyNewsDreams(weeklyData);
    } catch (error) {
      // 非致命的: ニュースウィジェットを非表示にするだけで、ホーム全体は壊さない。
      // 取得中/失敗中は「今週は夢がない」と誤表示しないよう、weeklyNewsErrorで区別する。
      console.error("Error fetching weekly news dreams:", error);
      setWeeklyNewsError(true);
    } finally {
      setWeeklyNewsLoading(false);
    }
  }, [authStatus]);

  useEffect(() => {
    if (authStatus === "authenticated") {
      fetchWeeklyNewsDreams();
    }
  }, [authStatus, fetchWeeklyNewsDreams]);

  // 感情タグ一覧を初回マウント時に取得
  useEffect(() => {
    getEmotions()
      .then(setEmotions)
      .catch(() => {
        // 感情タグ取得失敗は非致命的: 検索フォームを通常表示するだけ
      });
  }, []);

  useEffect(() => {
    if (authStatus !== "authenticated") return;

    getDreamProfiles()
      .then(setProfiles)
      .catch(() => {
        // 非致命的: プロフィール絞り込みを表示しないだけ
      });
  }, [authStatus]);

  // 月次AI分析残数をフリープランユーザーのみ取得
  useEffect(() => {
    if (authStatus !== "authenticated" || user?.premium) return;
    getAnalysisQuota()
      .then(setAnalysisQuota)
      .catch(() => {
        // 非致命的: バッジを表示しないだけ
      });
  }, [authStatus, user?.premium]);

  // dream-createdイベントをリッスン（夢が新規作成されたときにリストとプロフィールの dreams_count を更新）
  useEffect(() => {
    const handleDreamCreated = () => {
      fetchDreams();
      fetchWeeklyNewsDreams();
      getDreamProfiles()
        .then(setProfiles)
        .catch(() => {});
    };

    window.addEventListener("dream-created", handleDreamCreated);
    return () => {
      window.removeEventListener("dream-created", handleDreamCreated);
    };
  }, [fetchDreams, fetchWeeklyNewsDreams]);

  // dream-analysis-completedイベントをリッスン（夢分析完了時にリストを更新）
  useEffect(() => {
    const handleDreamAnalysisCompleted = () => {
      fetchDreams();
      fetchWeeklyNewsDreams();
    };

    window.addEventListener(
      "dream-analysis-completed",
      handleDreamAnalysisCompleted
    );
    return () => {
      window.removeEventListener(
        "dream-analysis-completed",
        handleDreamAnalysisCompleted
      );
    };
  }, [fetchDreams, fetchWeeklyNewsDreams]);

  // 文字・日付・感情での検索が有効か（プロフィール切り替えは含めない）
  const isTextSearchActive = !!(
    searchParams.get("query") ||
    searchParams.get("startDate") ||
    searchParams.get("endDate") ||
    searchParams.getAll("emotion_ids[]").length > 0
  );

  // プロフィール切り替え中か
  const isProfileFilterActive = !!searchParams.get("dream_profile_id");

  // 検索パネル開閉や検索後回しの判定では「どちらか有効なら検索中」とみなす
  const isSearchActive = isTextSearchActive || isProfileFilterActive;

  const selectedDreamProfileId = searchParams.get("dream_profile_id");

  const handleProfileFilterChange = useCallback(
    (profileId: string | null) => {
      const nextParams = new URLSearchParams(window.location.search);

      if (profileId) {
        nextParams.set("dream_profile_id", profileId);
      } else {
        nextParams.delete("dream_profile_id");
      }

      const queryString = nextParams.toString();
      router.push(queryString ? `/home?${queryString}` : "/home");
    },
    [router]
  );

  // 検索がアクティブになったらパネルを開く（条件分岐より前に置く必要あり）
  useEffect(() => {
    if (isSearchActive) {
      setIsSearchPanelOpen(true);
    }
  }, [isSearchActive]);

  // 認証確認中
  if (authStatus === "checking") {
    return <Loading />;
  }

  // 未認証
  if (authStatus === "unauthenticated") {
    return (
      <MorpheusLoginRequired
        title="ホームを見るにはログインが必要だよ"
        message="夢の一覧は、あなた専用の本棚みたいな場所です。ログインすると、前に書いた夢やモルペウスの分析を安全に見られます。"
      />
    );
  }

  // 夢データを月ごとにグループ化
  const groupedDreams = groupDreamsByMonth(dreams);

  const copy = getHomeCopy(user?.age_group);

  const shouldDeferSearch =
    !loading &&
    !isSearchActive &&
    !isSearchPanelOpen &&
    dreams.length > 0 &&
    dreams.length < 5;
  const homeToneStyle = getToneClassByHour(new Date().getHours());
  const currentStreak = calculateDreamStreak(dreams).current;
  const todayLabel = new Date().toLocaleDateString("ja-JP", {
    year: "numeric",
    month: "long",
    day: "numeric",
    weekday: "short",
    timeZone: "Asia/Tokyo",
  });

  return (
    <div
      className="lg:flex text-foreground rounded-[2rem] p-2 md:p-3"
      style={homeToneStyle}
    >
      {/* メインセクション: ユーザー名の下に夢リストを表示 */}
      <section className="w-full lg:w-2/3 flex flex-col items-center px-3 md:px-6">
        <div className="mb-4 flex w-full items-center justify-between gap-3 md:hidden">
          <div className="min-w-0">
            <p
              className="text-xs font-medium text-muted-foreground"
              suppressHydrationWarning
            >
              {todayLabel}
            </p>
            <h1 className="mt-1 truncate text-xl font-bold text-foreground">
              おはよう、{user?.username ?? "あなた"}さん
            </h1>
          </div>
          {currentStreak > 0 ? (
            <div
              aria-label={`${currentStreak}日連続記録中`}
              className="inline-flex min-h-11 shrink-0 items-center gap-1.5 rounded-full border border-orange-200 bg-card px-3 text-sm font-bold text-orange-600 shadow-sm"
            >
              <span aria-hidden="true">🔥</span>
              <span>{currentStreak}</span>
            </div>
          ) : null}
        </div>
        {/* お試しユーザー向けバナー（残回数・本登録CTA） */}
        {user?.trial_user && (
          <TrialBanner
            analysisCount={user.trial_analysis_count}
            audioCount={user.trial_audio_count}
            migrationDeadline={user.trial_migration_deadline}
          />
        )}
        {/* メール未確認の本登録ユーザー向けバナー（トライアルはメール検証対象外） */}
        {user && !user.trial_user && user.email_verified === false && (
          <EmailVerificationBanner />
        )}
        <MorpheusHero
          expression="cheerful"
          variant="home"
          title={copy.heading}
          message={copy.sub}
          className="w-full mb-4"
          action={
            <div className="max-w-md">
              <DreamEntryLauncher
                buttonLabel={copy.button}
                buttonSize="lg"
                buttonClassName="min-h-14 w-full text-base font-bold shadow-lg shadow-primary/15"
                helperText={copy.helper}
                showSparkles
                voiceFirst
              />
            </div>
          }
        />
        <ProfileFilterChips
          profiles={profiles}
          selectedProfileId={selectedDreamProfileId}
          onSelect={handleProfileFilterChange}
        />
        {shouldDeferSearch ? (
          <div className="mt-4 w-full rounded-2xl border border-border/70 bg-card px-4 py-4 shadow-sm">
            <p className="text-sm font-medium text-card-foreground">
              けんさくは まだ しまってあるよ
            </p>
            <p className="mt-1 text-sm text-muted-foreground">
              ゆめが ふえてからでも だいじょうぶ。ひつような ときだけ ひらこう。
            </p>
            <button
              type="button"
              onClick={() => setIsSearchPanelOpen(true)}
              className="mt-3 inline-flex min-h-11 items-center justify-center rounded-xl border border-border px-4 py-2 text-sm font-medium text-foreground transition-colors hover:bg-muted"
            >
              まえの ゆめを さがす
            </button>
          </div>
        ) : (
          <SearchBar
            query={searchParams.get("query") || undefined}
            startDate={searchParams.get("startDate") || undefined}
            endDate={searchParams.get("endDate") || undefined}
            emotions={emotions}
            selectedEmotionIds={searchParams.getAll("emotion_ids[]")}
          />
        )}

        {!loading && !errorMessage && dreams.length > 0 && (
          <div className="hidden w-full items-center justify-end px-4 pt-2 md:flex">
            <div
              role="group"
              aria-label="夢の表示形式"
              className="flex overflow-hidden rounded-xl border border-border bg-card shadow-sm"
            >
              <button
                type="button"
                aria-label="グリッド表示"
                aria-pressed={dreamViewMode === "grid"}
                onClick={() => setDreamViewMode("grid")}
                className={`grid min-h-11 min-w-11 place-items-center transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-ring ${
                  dreamViewMode === "grid"
                    ? "bg-primary/10 text-primary"
                    : "text-muted-foreground hover:bg-muted"
                }`}
              >
                <LayoutGrid className="h-4 w-4" aria-hidden="true" />
              </button>
              <button
                type="button"
                aria-label="リスト表示"
                aria-pressed={dreamViewMode === "list"}
                onClick={() => setDreamViewMode("list")}
                className={`grid min-h-11 min-w-11 place-items-center border-l border-border transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-ring ${
                  dreamViewMode === "list"
                    ? "bg-primary/10 text-primary"
                    : "text-muted-foreground hover:bg-muted"
                }`}
              >
                <List className="h-4 w-4" aria-hidden="true" />
              </button>
            </div>
          </div>
        )}

        {!loading && !errorMessage && dreams.length > 0 ? (
          <div className="mt-5 flex w-full items-center justify-between px-4 md:hidden">
            <h2 className="text-base font-bold text-foreground">
              さいきんの ゆめ
            </h2>
            <button
              type="button"
              onClick={() => setIsSearchPanelOpen(true)}
              className="min-h-11 rounded-xl px-2 text-sm font-semibold text-sky-600 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"
            >
              夢をさがす
            </button>
          </div>
        ) : null}

        {/* ローディング中: スケルトンカードを表示 */}
        {loading && <DreamListSkeleton count={6} />}
        {/* エラーメッセージがある場合は表示 */}
        {errorMessage && (
          <div className="text-destructive mb-4">{errorMessage}</div>
        )}
        {/* 夢リストコンポーネント */}
        {!loading && !errorMessage && (
          <DreamList
            dreams={dreams}
            viewMode={dreamViewMode}
            isSearchActive={isTextSearchActive}
            isProfileFilterActive={isProfileFilterActive}
            ageGroup={user?.age_group}
            key={`${dreams[0]?.id}-${dreams.length}`}
          />
        )}
      </section>

      {/* サイドバー: 統計・ストリーク・月ごとリンク */}
      <aside className="hidden w-full lg:flex lg:w-1/3 flex-col items-center px-3 md:px-6 mt-4 lg:mt-0">
        {/* 今日の夢クエスト */}
        {!loading && !errorMessage && <DreamAdventurePanel dreams={dreams} />}

        {/* もりプレビュー */}
        {!loading && profiles.length > 0 && <ForestPreviewWidget profiles={profiles} />}

        {/* 今週のゆめニュース */}
        {/* 取得中/失敗中は「今週は夢がない」と誤表示しないよう、成功確定までは描画しない */}
        {!loading && !weeklyNewsLoading && !weeklyNewsError && profiles.length > 0 && (
          <WeeklyDreamNewsWidget dreams={weeklyNewsDreams} profiles={profiles} />
        )}

        {/* 連続記録バッジ */}
        <DreamStreakBadge dreams={dreams} />

        {/* 感情タグ統計 */}
        <DreamStatsWidget dreams={dreams} />

        {/* 月次AI分析残数バッジ（フリープランのみ） */}
        {analysisQuota && !analysisQuota.unlimited && !analysisQuota.trial && (
          <div className="bg-card border border-border rounded-xl p-4 w-full mb-4">
            <h3 className="font-bold text-card-foreground mb-2 flex items-center gap-2">
              <span>✨</span>
              <span>今月のAI分析</span>
            </h3>
            <div className="flex items-center gap-3 mb-2">
              <div className="flex-1 bg-muted rounded-full h-2 overflow-hidden">
                <div
                  className={`h-full rounded-full transition-all duration-700 ${
                    analysisQuota.remaining === 0
                      ? "bg-destructive"
                      : analysisQuota.remaining! <= 2
                      ? "bg-amber-400"
                      : "bg-primary"
                  }`}
                  style={{
                    width: `${Math.min(((analysisQuota.used ?? 0) / (analysisQuota.limit ?? 10)) * 100, 100)}%`,
                  }}
                />
              </div>
              <span className="text-xs text-muted-foreground shrink-0">
                {analysisQuota.used ?? 0} / {analysisQuota.limit ?? 10}
              </span>
            </div>
            {analysisQuota.remaining === 0 ? (
              <p className="text-xs text-destructive">
                今月の上限に達しました。
                <Link href="/subscription" className="underline ml-1">プレミアムで もっと使う</Link>
              </p>
            ) : (
              <p className="text-xs text-muted-foreground">
                残り{" "}
                <span className={`font-bold ${analysisQuota.remaining! <= 2 ? "text-amber-500" : "text-foreground"}`}>
                  {analysisQuota.remaining}回
                </span>
              </p>
            )}
          </div>
        )}

        {/* 月別アーカイブリンク — 夢が記録されている月のみ表示 */}
        {Object.entries(groupedDreams).length > 0 && (
          <div className="bg-card text-card-foreground shadow-md rounded-xl p-4 mb-4 border border-border w-full">
            <h3 className="font-bold text-card-foreground mb-2">
              まえに みた ゆめ
            </h3>
            <p className="text-muted-foreground text-sm">
              つきごとの ゆめを ふりかえろう！
            </p>
          </div>
        )}
        <ul className="space-y-2 w-full">
          {Object.entries(groupedDreams).map(([yearMonth, monthDreams]) => {
            const monthName = new Date(monthDreams[0].created_at).toLocaleString("ja-JP", {
              year: "numeric",
              month: "long",
              timeZone: "Asia/Tokyo",
            });
            return (
              <li key={yearMonth}>
                <Link
                  href={`/dream/month/${yearMonth}`}
                  className="flex items-center justify-between rounded-xl border border-border bg-card px-4 py-3 text-sm transition-colors hover:bg-muted"
                >
                  <span className="font-medium text-foreground">
                    {monthName}の夢
                  </span>
                  <span className="flex items-center gap-2 text-xs text-muted-foreground">
                    <span>{monthDreams.length}こ</span>
                    {user?.premium && (
                      <span className="rounded-full bg-primary/10 px-2 py-0.5 text-[10px] font-semibold text-primary">
                        サマリー
                      </span>
                    )}
                    <span>→</span>
                  </span>
                </Link>
              </li>
            );
          })}
        </ul>

        {/* 新規ユーザー向け：夢が5件未満かつ非プレミアムならプレミアム案内を表示 */}
        {!loading && !user?.premium && dreams.length < 5 && (
          <Link
            href="/subscription"
            className="block w-full rounded-xl border border-primary/25 bg-primary/5 p-4 text-sm hover:bg-primary/10 transition-colors"
          >
            <p className="font-bold text-primary mb-1">✨ プレミアムを試してみる</p>
            <p className="text-muted-foreground text-xs leading-relaxed">
              AI分析 たっぷり使える・夢の画像生成・月次サマリー。月額¥590。
            </p>
          </Link>
        )}
      </aside>
      <MorpheusGuideHome
        title={user?.age_group === "child_small" || user?.age_group === "child"
          ? "きょうは？"
          : "今日はどんな夢だった？"}
        message={copy.sub}
      />
    </div>
  );
}
