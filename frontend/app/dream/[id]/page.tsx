"use client";

import DreamForm from "../../components/DreamForm";
import DeleteButton from "../../components/DeleteButton";
import DreamShareCard from "../../components/DreamShareCard";
import {
  EmotionTag,
  getChildFriendlyEmotionLabel,
} from "../../components/EmotionTag";
import { useDream, type DreamInput } from "../../../hooks/useDream";
import Link from "next/link";
import { useRouter } from "next/navigation";
import { useState, useEffect, useRef, use } from "react";
import apiClient, { isEmailVerificationRequiredError } from "../../../lib/apiClient";
import { toFriendlyErrorMessage } from "../../../lib/friendlyErrors";
import EmailVerificationBanner from "@/app/components/EmailVerificationBanner";
import { useAuth } from "../../../context/AuthContext";
import { AgeGroup } from "@/app/types";
import { MorpheusGuideDetail } from "@/app/components/MorpheusGuide";
import StreamingAnalysis from "@/app/components/StreamingAnalysis";
import { ChevronLeft, Sparkles } from "lucide-react";
import {
  isAnalysisFailed,
  isAudioPlaceholderContent,
} from "@/lib/dreamAnalysisStatus";
import {
  AlertDialog,
  AlertDialogAction,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";

function getDreamDetailCopy(ageGroup: AgeGroup | undefined) {
  switch (ageGroup) {
    case "child_small":
    case "child":
      return {
        content: "ゆめの おはなし",
        analysis: "🔮 モルペウスの ゆめうらない",
        image: "🎨 ゆめのえ",
        imageAlt: "ゆめのえ",
        button: "ゆめのえを かく",
        imageRedraw: "かきなおす",
        imageGenerating: "かいています...",
        imagePremiumOnly: "ゆめのえは プレミアムで かけるよ",
        imagePremiumLink: "プレミアムを みる",
        analysisFailedTitle: "ゆめうらないが できなかったよ",
        analysisFailedBody:
          "いまは AIが うまく うごいていないみたい。ごめんね。じかんを おいてから ためしてね。",
      };
    case "preteen":
      return {
        content: "夢の内容",
        analysis: "🔮 夢の分析",
        image: "🎨 夢のイラスト",
        imageAlt: "夢のイラスト",
        button: "夢のイラストを生成",
        imageRedraw: "描き直す",
        imageGenerating: "生成中...",
        imagePremiumOnly: "夢のイラストはプレミアムプランで描けます",
        imagePremiumLink: "プレミアムを見る",
        analysisFailedTitle: "夢の分析ができませんでした",
        analysisFailedBody:
          "いまはAIがうまく動いていないようです。時間をおいてから、ためしてください。",
      };
    case "teen":
    case "adult":
    default:
      return {
        content: "夢の内容",
        analysis: "🔮 AI分析",
        image: "🎨 生成画像",
        imageAlt: "生成された夢のイメージ",
        button: "画像を生成する",
        imageRedraw: "再生成",
        imageGenerating: "生成中...",
        imagePremiumOnly: "夢の画像生成はプレミアムプランの機能です",
        imagePremiumLink: "プレミアムを見る",
        analysisFailedTitle: "AI分析を完了できませんでした",
        analysisFailedBody:
          "AI機能が一時的に利用できない可能性があります。しばらく時間をおいてからお試しください。",
      };
  }
}

function formatDate(dateInput: string | undefined): string {
  if (!dateInput) return "";
  const date = new Date(dateInput);
  if (Number.isNaN(date.getTime())) return "";
  return date.toLocaleDateString("ja-JP", {
    year: "numeric",
    month: "long",
    day: "numeric",
    timeZone: "Asia/Tokyo",
  });
}

// Next.jsの新しいバージョンでは、Page Propsの`params`はPromiseになりました。
// Client Componentでこれを利用するには、Reactの`use`フックを使います。
export default function DreamDetailPage({
  params,
}: {
  params: Promise<{ id: string }>;
}) {
  // `use`フックでPromiseを解決し、`id`を取得します
  const { id: dreamId } = use(params);
  const { authStatus } = useAuth();
  // 夢ID・認証状態ごとに作り直し、編集中・削除確認・画像生成などの状態と、
  // 古い画像生成・削除の完了を、別の夢や認証変更後の画面へ持ち越さない。
  return (
    <DreamDetailContent key={`${dreamId}:${authStatus}`} dreamId={dreamId} />
  );
}

function DreamDetailContent({ dreamId }: { dreamId: string }) {
  const {
    dream,
    error,
    isLoading: dreamLoading,
    isUpdating,
    editConflict = false,
    updateDream: hookUpdateDream,
    deleteDream: hookDeleteDream,
    reloadDream,
  } = useDream(dreamId);

  const { user } = useAuth();
  const copy = getDreamDetailCopy(user?.age_group);
  // 画像生成はプレミアム限定（バックエンドも premium? で 403 を返す）
  const canGenerateImage = user?.premium === true;

  const router = useRouter();
  const [isEditing, setIsEditing] = useState(false);
  const [isDeleteDialogOpen, setIsDeleteDialogOpen] = useState(false);
  const [isDeleting, setIsDeleting] = useState(false);
  const [isGeneratingImage, setIsGeneratingImage] = useState(false);
  const [generatedImageUrl, setGeneratedImageUrl] = useState<string | null>(null);
  const [imageError, setImageError] = useState<string | null>(null);
  const [imageVerificationRequired, setImageVerificationRequired] = useState(false);
  const [imageQuota, setImageQuota] = useState<{ used: number; limit: number; remaining: number } | null>(null);
  // 削除確認を開いた時点の夢ID。確定時にURL・表示中の夢と照合する。
  const [deleteTargetId, setDeleteTargetId] = useState<number | null>(null);
  // この画面（この夢ID）がまだ表示中か。古い保存・削除・画像生成の完了を反映しないために使う。
  const isActiveRef = useRef(true);

  useEffect(() => {
    isActiveRef.current = true;
    return () => {
      isActiveRef.current = false;
    };
  }, []);

  useEffect(() => {
    if (error) {
      console.error("夢データの取得に失敗しました:", error);
    }
  }, [error]);

  useEffect(() => {
    if (!canGenerateImage) return;
    apiClient.get<{ used: number; limit: number; remaining: number }>("/dreams/image_quota")
      .then((quota) => {
        if (isActiveRef.current) setImageQuota(quota);
      })
      .catch(() => {/* 非致命的 */});
  }, [canGenerateImage]);

  useEffect(() => {
    if (dream?.generated_image_url) {
      setGeneratedImageUrl(dream.generated_image_url);
    }
  }, [dream?.generated_image_url]);

  const handleGenerateImage = async () => {
    if (!dreamId || isGeneratingImage) return;
    setIsGeneratingImage(true);
    setImageError(null);
    setImageVerificationRequired(false);
    try {
      const result = await apiClient.post<{ image_url: string }>(
        `/dreams/${dreamId}/generate_image`,
        {},
        { timeoutMs: 60_000 }
      );
      if (!isActiveRef.current) return;
      setGeneratedImageUrl(result.image_url);
    } catch (err) {
      if (!isActiveRef.current) return;
      if (isEmailVerificationRequiredError(err)) {
        setImageVerificationRequired(true);
      } else {
        setImageError(
          err instanceof Error
            ? toFriendlyErrorMessage(err)
            : "えの せいせい に しっぱい しました"
        );
      }
    } finally {
      setIsGeneratingImage(false);
    }
  };

  const handleImageLoadError = () => {
    const isRemoteBlobUrl =
      typeof generatedImageUrl === "string" &&
      generatedImageUrl.startsWith("https://oaidalleapiprodscus.blob.core.windows.net/");

    setImageError(
      isRemoteBlobUrl
        ? "ほぞんずみ の ゆめのえ の きげん が きれました。もういちど かいてみてください。"
        : "ゆめのえ を ひょうじ できませんでした。"
    );
    setGeneratedImageUrl(null);
  };

  const handleUpdateSubmit = async (formData: DreamInput) => {
    if (!dreamId) return;
    const success = await hookUpdateDream(formData);
    if (success && isActiveRef.current) {
      setIsEditing(false);
    }
  };

  // 保存の競合（Issue #561）のあと、利用者が選んだときだけ最新を読み込む。
  // 読み込み中は編集フォームが外れて最新の内容で作り直されるので、いまの入力は消える。
  const handleReloadLatest = async () => {
    await reloadDream?.();
  };

  const handleCancelEdit = () => {
    setIsEditing(false);
    // 競合を知ったまま閲覧に戻ると、古い内容を表示し続けてしまうため読み込み直す
    if (editConflict) {
      void reloadDream?.();
    }
  };

  const handleDeleteClick = () => {
    setDeleteTargetId(dream?.id ?? null);
    setIsDeleteDialogOpen(true);
  };

  const confirmDelete = async () => {
    // 確認ダイアログの対象・URLの夢ID・表示中の夢データIDがすべて一致するときだけ削除する
    const targetId = deleteTargetId;
    if (
      targetId !== null &&
      String(targetId) === dreamId &&
      dream?.id === targetId
    ) {
      setIsDeleting(true);
      try {
        const success = await hookDeleteDream(targetId);
        if (!isActiveRef.current) return;
        setIsDeleteDialogOpen(false);
        if (success) {
          router.push("/home");
        }
      } catch (err) {
        console.error("削除処理中にエラー:", err);
      } finally {
        if (isActiveRef.current) {
          setIsDeleting(false);
        }
      }
    } else {
      console.error("削除対象の夢が見つかりません。");
      setIsDeleteDialogOpen(false);
    }
  };

  if (dreamLoading)
    return (
      <p className="text-center mt-10 text-foreground">
        夢の情報を読み込み中...
      </p>
    );

  if (error && !dream)
    return (
      <p className="text-destructive text-center mt-10">
        エラー: {toFriendlyErrorMessage(error)}
      </p>
    );

  if (!dream)
    return (
      <p className="text-center mt-10 text-foreground">
        指定された夢が見つかりません。
      </p>
    );

  // --- 編集モード ---
  if (isEditing) {
    return (
      <div className="min-h-screen py-8 px-4 md:px-12 max-w-3xl mx-auto text-foreground">
        <div className="flex items-center justify-between mb-6">
          <h1 className="text-2xl font-bold text-foreground">ゆめ の なおし</h1>
          <button
            type="button"
            onClick={handleCancelEdit}
            className="text-sm text-muted-foreground hover:text-foreground border border-border rounded-lg px-4 py-2 transition-colors"
          >
            やめる
          </button>
        </div>

        {editConflict ? (
          <div
            role="alert"
            className="mb-6 rounded-xl border border-amber-500/40 bg-amber-500/10 p-4 text-sm text-foreground"
          >
            <p className="font-semibold">
              べつの がめんや たんまつで、さきに ほぞんされているよ。
            </p>
            <p className="mt-1 text-muted-foreground">
              いまの にゅうりょくは まだ のこっているよ。さいしんの ないようを みるときは、ボタンを おしてね。
            </p>
            <button
              type="button"
              onClick={handleReloadLatest}
              className="mt-3 rounded-lg border border-border bg-background px-4 py-2 text-sm font-medium text-foreground transition-colors hover:bg-muted"
            >
              さいしんの ないようを よみこむ（いまの にゅうりょくは きえるよ）
            </button>
          </div>
        ) : error ? (
          <p role="alert" className="mb-6 text-sm text-destructive">
            {error}
          </p>
        ) : null}

        <DreamForm
          initialData={dream}
          onSubmit={handleUpdateSubmit}
          isLoading={isUpdating}
        />
      </div>
    );
  }

  // --- 閲覧専用モード ---
  // AI感情タグ (analysis_json) と手動タグ (emotions) を統合して表示
  const aiEmotionTags: string[] =
    dream.analysis_json?.emotion_tags && dream.analysis_json.emotion_tags.length > 0
      ? Array.from(
          new Set(
            dream.analysis_json.emotion_tags.map((t) =>
              getChildFriendlyEmotionLabel(t)
            )
          )
        )
      : [];
  const dbEmotionTags: string[] =
    dream.emotions && dream.emotions.length > 0
      ? Array.from(
          new Set(dream.emotions.map((e) => getChildFriendlyEmotionLabel(e.name)))
        )
      : [];
  const displayTags = aiEmotionTags.length > 0 ? aiEmotionTags : dbEmotionTags;
  const analysisText =
    dream.analysis_json?.analysis || dream.analysis_json?.text || "";
  // 分析が失敗した夢。analysis_json.error（サーバーの文言）は出さず、固定文言で知らせる。
  // 音声の夢は本文が仮の文（音声解析中...）のまま残るので、失敗時はその本文を隠す（データは変えない）
  const analysisFailed = isAnalysisFailed(dream);
  const hideContent =
    analysisFailed && isAudioPlaceholderContent(dream.content);

  return (
    <div className="min-h-screen px-4 pb-8 pt-0 text-foreground md:mx-auto md:max-w-3xl md:px-12 md:py-8">
      <section
        aria-label="夢のイメージ"
        className="relative -mx-4 mb-6 h-60 overflow-hidden bg-gradient-to-br from-blue-900 via-violet-700 to-fuchsia-600 md:hidden"
        style={
          generatedImageUrl
            ? {
                backgroundImage: `linear-gradient(180deg, rgba(15,23,42,0.08), rgba(15,23,42,0.38)), url(${generatedImageUrl})`,
                backgroundPosition: "center",
                backgroundSize: "cover",
              }
            : undefined
        }
      >
        <div
          aria-hidden="true"
          className="absolute inset-0 opacity-80"
          style={{
            backgroundImage:
              "radial-gradient(2px 2px at 18% 28%, white, transparent), radial-gradient(2px 2px at 74% 20%, #fde68a, transparent), radial-gradient(1.5px 1.5px at 48% 58%, white, transparent)",
          }}
        />
        <button
          type="button"
          onClick={() => router.back()}
          aria-label="前の画面に戻る"
          className="absolute left-4 top-4 z-10 grid min-h-11 min-w-11 place-items-center rounded-full bg-slate-950/30 text-white backdrop-blur-sm focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-white"
        >
          <ChevronLeft className="h-6 w-6" />
        </button>
        <div className="absolute bottom-4 left-4 z-10 inline-flex items-center gap-1.5 rounded-full bg-slate-950/35 px-3 py-1.5 text-xs font-semibold text-white backdrop-blur-sm">
          <Sparkles className="h-3.5 w-3.5" aria-hidden="true" />
          <span>{generatedImageUrl ? "AIが描いた夢" : "夢のイメージ"}</span>
        </div>
      </section>

      {/* ヘッダー：日付 */}
      <p className="text-sm text-muted-foreground mb-2" suppressHydrationWarning>
        {formatDate(dream.created_at)}
      </p>

      {/* タイトル */}
      <h1 className="text-3xl font-bold mb-4 text-foreground leading-snug">
        {dream.title}
      </h1>

      {/* 感情タグ */}
      {displayTags.length > 0 && (
        <div className="flex flex-wrap gap-2 mb-6">
          {displayTags.map((tag, i) => (
            <EmotionTag key={i} label={tag} />
          ))}
        </div>
      )}

      {/* 夢の内容 */}
      {!hideContent && dream.content && dream.content !== dream.title && (
        <div className="bg-card border border-border rounded-xl p-5 mb-6">
          <p className="text-sm font-semibold text-muted-foreground mb-2">
            {copy.content}
          </p>
          <p className="text-foreground leading-relaxed whitespace-pre-wrap">
            {dream.content}
          </p>
        </div>
      )}

      {/* 分析の失敗（固定文言だけ） */}
      {analysisFailed && (
        <div
          role="status"
          data-testid="analysis-failed-notice"
          className="mb-6 rounded-xl border border-rose-300/50 bg-rose-500/10 p-5"
        >
          <p className="font-semibold text-foreground">{copy.analysisFailedTitle}</p>
          <p className="mt-1 text-sm text-muted-foreground">{copy.analysisFailedBody}</p>
        </div>
      )}

      {/* モルペウスのゆめうらない */}
      {analysisText && (
        <div className="mb-6">
          <StreamingAnalysis
            title={copy.analysis}
            text={analysisText}
            emotions={displayTags}
            storageKey={dream.id ? String(dream.id) : undefined}
          />
        </div>
      )}

      {/* ゆめのえ */}
      <div className="mb-6">
        {imageVerificationRequired && (
          <EmailVerificationBanner
            title="ゆめのえを かくには メールの かくにんが ひつようだよ"
            description="とどいた メールの リンクを ひらいてから、もういちど かいてみてね。"
          />
        )}
        <DreamShareCard
          imageUrl={generatedImageUrl}
          title={dream.title}
          recordedAt={dream.created_at}
          emotionLabels={displayTags}
          imageAlt={copy.imageAlt}
          onImageError={handleImageLoadError}
          profileName={dream.dream_profile?.name}
          profileEmoji={dream.dream_profile?.avatar_emoji}
          profileColor={dream.dream_profile?.color}
        />
        {generatedImageUrl ? (
          canGenerateImage ? (
            <div className="space-y-2 mt-2">
              {imageError && (
                <p className="text-xs text-destructive">{imageError}</p>
              )}
              <div className="flex justify-end">
                <button
                  type="button"
                  onClick={handleGenerateImage}
                  disabled={isGeneratingImage}
                  className="text-xs text-muted-foreground hover:text-foreground transition-colors disabled:opacity-50"
                >
                  {isGeneratingImage ? copy.imageGenerating : copy.imageRedraw}
                </button>
              </div>
            </div>
          ) : null
        ) : !canGenerateImage ? (
          <div className="flex flex-col items-center gap-2 py-6 text-center">
            <p className="text-sm text-muted-foreground">
              🎨 {copy.imagePremiumOnly}
            </p>
            <Link
              href="/subscription"
              className="inline-flex min-h-[44px] items-center rounded-lg border border-primary/40 px-4 text-sm font-medium text-primary transition-colors hover:bg-primary/10"
            >
              {copy.imagePremiumLink}
            </Link>
          </div>
        ) : (
          <div className="flex flex-col items-center gap-3 py-6">
            <button
              type="button"
              onClick={handleGenerateImage}
              disabled={isGeneratingImage}
              className="inline-flex items-center gap-2 px-5 py-2.5 rounded-lg bg-primary text-primary-foreground text-sm font-medium hover:bg-primary/90 transition-colors disabled:opacity-50"
            >
              {isGeneratingImage ? (
                <>
                  <span className="w-3 h-3 rounded-full border-2 border-primary-foreground/30 border-t-primary-foreground animate-spin" />
                  {copy.imageGenerating}
                </>
              ) : (
                <>🎨 {copy.button}</>
              )}
            </button>
            {imageError && (
              <p className="text-xs text-destructive">{imageError}</p>
            )}
            <p className="text-xs text-muted-foreground">
              {imageQuota
                ? `今月あと ${imageQuota.remaining} 枚 生成できます（${imageQuota.used} / ${imageQuota.limit}）`
                : "AIが夢のイメージを絵にします（月31枚まで）"}
            </p>
          </div>
        )}
      </div>

      {/* アクションボタン */}
      <div className="mt-8 pt-6 border-t border-border flex items-center justify-between">
        {dream.id && <DeleteButton onClick={handleDeleteClick} />}
        <button
          type="button"
          onClick={() => setIsEditing(true)}
          className="bg-primary hover:bg-primary/90 text-primary-foreground px-5 py-2 rounded-lg text-sm font-medium transition-colors"
        >
          ✏️ なおす
        </button>
      </div>

      {/* 削除確認 AlertDialog */}
      <AlertDialog
        open={isDeleteDialogOpen}
        onOpenChange={setIsDeleteDialogOpen}
      >
        <AlertDialogContent>
          <AlertDialogHeader>
            <AlertDialogTitle>ほんとうに けしちゃう？</AlertDialogTitle>
            <AlertDialogDescription>
              「{dream.title}」を ごみばこ に すてるよ？ もとには もどせないよ。
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogCancel disabled={isDeleting}>やめる</AlertDialogCancel>
            <AlertDialogAction
              onClick={confirmDelete}
              disabled={isDeleting}
              className="bg-destructive text-destructive-foreground hover:bg-destructive/90"
            >
              {isDeleting ? "けしています..." : "けしてしまう"}
            </AlertDialogAction>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>
      <MorpheusGuideDetail />
    </div>
  );
}
