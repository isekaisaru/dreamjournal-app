"use client";

import { useEffect, useRef } from "react";
import { motion, AnimatePresence, useReducedMotion } from "framer-motion";
import Link from "next/link";
import MorpheusImage from "@/app/components/MorpheusImage";

const SPARKS = Array.from({ length: 14 }, (_, i) => ({
  angle: (i / 14) * Math.PI * 2,
  delay: (i % 5) * 0.04,
}));

/** お祝いを見せてから、自動で次の画面へ進むまでの時間（ミリ秒）。 */
export const HARVEST_AUTO_ADVANCE_MS = 2000;

/**
 * 夢を保存した直後の「みが なったよ！」お祝い。
 *
 * 2 択で止めずに、少し見せたら onContinue（いま書いた夢のページへ）で自動的に進む。
 * 「もりを みる」を押したときは自動で進むのをやめて、森へ移動する。
 */
export default function HarvestCelebration({
  open,
  onContinue,
  autoAdvanceMs = HARVEST_AUTO_ADVANCE_MS,
}: {
  open: boolean;
  onContinue: () => void;
  autoAdvanceMs?: number;
}) {
  const reduceMotion = useReducedMotion();
  const timerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  // 最新の onContinue をタイマーから呼べるようにしておく（再レンダーでタイマーを張り直さない）
  const onContinueRef = useRef(onContinue);
  onContinueRef.current = onContinue;

  const cancelAutoAdvance = () => {
    if (timerRef.current) {
      clearTimeout(timerRef.current);
      timerRef.current = null;
    }
  };

  useEffect(() => {
    if (!open) return;
    timerRef.current = setTimeout(() => {
      timerRef.current = null;
      onContinueRef.current();
    }, autoAdvanceMs);
    return cancelAutoAdvance;
  }, [open, autoAdvanceMs]);

  const continueNow = () => {
    cancelAutoAdvance();
    onContinue();
  };

  return (
    <AnimatePresence>
      {open && (
        <motion.div
          className="fixed inset-0 z-50 flex items-center justify-center bg-black/60 p-4"
          initial={{ opacity: 0 }}
          animate={{ opacity: 1 }}
          exit={{ opacity: 0 }}
          onClick={continueNow}
        >
          <motion.div
            role="dialog"
            aria-modal="true"
            aria-labelledby="harvest-celebration-title"
            className="relative w-full max-w-xs overflow-hidden rounded-3xl bg-card p-6 text-center shadow-2xl"
            initial={reduceMotion ? { opacity: 0 } : { scale: 0.6, opacity: 0 }}
            animate={reduceMotion ? { opacity: 1 } : { scale: 1, opacity: 1 }}
            exit={reduceMotion ? { opacity: 0 } : { scale: 0.6, opacity: 0 }}
            onClick={(e) => e.stopPropagation()}
          >
            {/* 弾ける光（視覚過敏配慮: reduced motion 時は飛散させない） */}
            <div className="relative mx-auto mb-3 h-20 w-20">
              {!reduceMotion &&
                SPARKS.map((s, i) => (
                  <motion.span
                    key={i}
                    className="absolute left-1/2 top-1/2 h-2 w-2 rounded-full bg-amber-300"
                    initial={{ x: 0, y: 0, opacity: 1 }}
                    animate={{
                      x: Math.cos(s.angle) * 60,
                      y: Math.sin(s.angle) * 60,
                      opacity: 0,
                    }}
                    transition={{ duration: 0.9, delay: s.delay, ease: "easeOut" }}
                  />
                ))}
              <div className="absolute inset-0 m-auto flex h-16 w-16 items-center justify-center overflow-hidden rounded-full">
                <MorpheusImage variant="praise" size={64} />
              </div>
            </div>
            <p
              id="harvest-celebration-title"
              className="text-lg font-bold text-card-foreground"
            >
              みが なったよ！🌳
            </p>
            <p className="mt-1 text-sm text-muted-foreground">
              あたらしい ゆめが きに みのったよ。
            </p>
            <p className="mt-1 text-xs text-muted-foreground">
              このまま ゆめの ページへ すすむよ
            </p>
            <div className="mt-4 flex flex-col gap-2">
              <button
                type="button"
                onClick={continueNow}
                className="rounded-xl bg-primary px-4 py-2 text-sm font-bold text-primary-foreground"
              >
                ゆめを みる
              </button>
              <Link
                href="/forest"
                onClick={cancelAutoAdvance}
                className="text-sm font-bold text-primary underline-offset-4 hover:underline"
              >
                もりを みる 🌳
              </Link>
            </div>
            {/* 自動で進むまでの残り時間（reduced motion 時は動かさない） */}
            {!reduceMotion && (
              <motion.div
                aria-hidden="true"
                className="absolute bottom-0 left-0 h-1 bg-primary/60"
                initial={{ width: "100%" }}
                animate={{ width: "0%" }}
                transition={{ duration: autoAdvanceMs / 1000, ease: "linear" }}
              />
            )}
          </motion.div>
        </motion.div>
      )}
    </AnimatePresence>
  );
}
