"use client";

import DreamForm from "../../components/DreamForm";
import MorpheusSmall from "../../components/MorpheusSmall";
import Link from "next/link";
import { useRouter, useSearchParams } from "next/navigation";
import React, { useLayoutEffect, useRef, useState } from "react";
import { useAuth } from "../../../context/AuthContext";
import Loading from "../../loading";
import { createDream } from "@/lib/apiClient";
import { DreamInput, AgeGroup } from "@/app/types";
import { triggerDreamConfetti } from "@/lib/confetti";
import { toast } from "@/lib/toast";
import { showNightCeremonyToast } from "@/lib/morpheusToast";
import { MorpheusGuideCompose } from "@/app/components/MorpheusGuide";
import HarvestCelebration from "@/app/components/forest/HarvestCelebration";

function getNewDreamCopy(ageGroup: AgeGroup | undefined) {
  switch (ageGroup) {
    case "child_small":
      return {
        heading: "あたらしい ゆめを かこう",
        morpheus: "どんな ゆめを みたの？おしえてね！",
      };
    case "child":
      return {
        heading: "あたらしい ゆめを かく",
        morpheus: "どんな ゆめを みたの？おもいだせる だけ おしえてね！",
      };
    case "preteen":
      return {
        heading: "夢を書いてみよう",
        morpheus: "どんな夢だった？思い出せる範囲で書いてね。",
      };
    case "teen":
      return {
        heading: "今日の夢を記録する",
        morpheus: "どんな夢を見た？細かくなくていいよ。",
      };
    case "adult":
    default:
      return {
        heading: "新しい夢を記録",
        morpheus: "どのような夢を見ましたか？思い出せる範囲で記録しましょう。",
      };
  }
}

export default function NewDreamPage() {
  const router = useRouter();
  const searchParams = useSearchParams();
  const { authStatus, user } = useAuth();
  const preselectedProfileId = searchParams.get("dream_profile_id")
    ? Number(searchParams.get("dream_profile_id"))
    : undefined;
  const [isSaving, setIsSaving] = useState(false);
  const [hasDraft, setHasDraft] = useState(false);
  const [isDraftChecked, setIsDraftChecked] = useState(false);
  const [showHarvest, setShowHarvest] = useState(false);
  // お祝いのあとに進む先（いま保存した夢のページ）。id が取れなければホームへ。
  const nextPathRef = useRef("/home");
  const hasNavigatedRef = useRef(false);

  useLayoutEffect(() => {
    setHasDraft(!!sessionStorage.getItem("dream_draft_data"));
    setIsDraftChecked(true);
  }, []);

  if (authStatus === "checking") {
    return <Loading />;
  }

  const handleCreateSubmit = async (formData: DreamInput) => {
    if (authStatus === "unauthenticated") {
      alert("この機能はログイン後に利用できます。");
      router.push("/login");
      return;
    }

    setIsSaving(true);
    try {
      const created = await createDream(formData);
      nextPathRef.current =
        created && typeof created.id === "number"
          ? `/dream/${created.id}`
          : "/home";
      router.prefetch(nextPathRef.current);
      triggerDreamConfetti();
      showNightCeremonyToast();
      // 「実がなった！」お祝いを少し見せてから、いま書いた夢のページへ自動で進む。
      // 「もりを みる」を押したときだけ /forest へ。
      hasNavigatedRef.current = false;
      setShowHarvest(true);
    } catch (error) {
      console.error("Failed to save dream:", error);
      toast.error("保存に失敗しました。");
    } finally {
      setIsSaving(false);
    }
  };

  const goToSavedDream = () => {
    if (hasNavigatedRef.current) return;
    hasNavigatedRef.current = true;
    // replace: 戻るボタンで空の記録フォームに戻らないようにする
    router.replace(nextPathRef.current);
  };

  if (authStatus === "unauthenticated") {
    return (
      <div className="min-h-screen px-4 py-8 md:px-12">
        <div className="mx-auto max-w-xl rounded-2xl border border-border bg-card p-6 shadow-lg md:p-8">
          {/* 未ログインユーザーへのモルペウスメッセージ */}
          <MorpheusSmall
            message="ゆめを のこすには、ログインが ひつようだよ。いっしょに はじめよう！"
            className="mb-6"
          />
          <h1 className="text-2xl font-bold text-card-foreground">
            新しい夢を記録
          </h1>
          <p className="mt-3 text-muted-foreground">
            この機能はログイン後に利用できます。
          </p>
          <p className="mt-2 text-sm text-muted-foreground">
            アカウントをお持ちの方はログイン、初めての方は無料登録から始めてください。
          </p>
          <div className="mt-6 flex flex-col gap-3 sm:flex-row">
            <Link
              href="/login"
              className="inline-flex items-center justify-center rounded-lg bg-primary px-4 py-2 font-medium text-primary-foreground transition-colors hover:bg-primary/90"
            >
              ログイン
            </Link>
            <Link
              href="/register"
              className="inline-flex items-center justify-center rounded-lg border border-border px-4 py-2 font-medium text-foreground transition-colors hover:bg-muted"
            >
              新規無料登録
            </Link>
          </div>
        </div>
      </div>
    );
  }

  const copy = getNewDreamCopy(user?.age_group);

  return (
    <div className="mx-auto min-h-screen w-full max-w-6xl px-4 py-8 md:px-8 xl:px-12">
      <div className="mb-6">
        <p className="text-xs font-bold tracking-[0.16em] text-primary">
          DREAM JOURNAL
        </p>
        <h1 className="mt-2 text-2xl font-bold md:text-3xl">{copy.heading}</h1>
        <p className="mt-2 text-sm text-muted-foreground">
          覚えていることを自由に書いて、モルペウスと一緒に気持ちを見つけましょう。
        </p>
      </div>
      <div className="mb-6 hidden sm:block lg:hidden">
        <MorpheusGuideCompose />
      </div>

      {/* ドラフト復元バナー（録音データがある場合のみ表示） */}
      {!isDraftChecked ? (
        <div className="mb-6 h-[72px]" aria-hidden="true" />
      ) : hasDraft ? (
        <div className="mb-6">
          <MorpheusSmall
            title="まえの つづきが あるよ！"
            message="モルペウスが きいた おはなしを かわりに かいておいたよ。まちがってたら なおしてね🔮"
          />
        </div>
      ) : null}

      <DreamForm
        onSubmit={handleCreateSubmit}
        isLoading={isSaving}
        defaultProfileId={preselectedProfileId}
        layout="desktop-split"
      />

      <HarvestCelebration open={showHarvest} onContinue={goToSavedDream} />
    </div>
  );
}
