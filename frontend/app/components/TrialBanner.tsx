import Link from "next/link";
import { Sparkles } from "lucide-react";

// backend の上限と一致させる（DreamsController::TRIAL_ANALYSIS_LIMIT / AudioDreamsController::TRIAL_AUDIO_LIMIT）
export const TRIAL_ANALYSIS_LIMIT = 3;
export const TRIAL_AUDIO_LIMIT = 1;

type TrialBannerProps = {
  analysisCount?: number;
  audioCount?: number;
  /** 古いトライアルの本登録期限（YYYY-MM-DD）。あるときだけ、期限のお知らせを出す */
  migrationDeadline?: string | null;
};

// "2026-12-10" → "12がつ10にち"。形が違えば null（お知らせを出さない）
export function formatMigrationDeadline(value?: string | null): string | null {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value ?? "");
  if (!match) return null;
  const month = Number(match[2]);
  const day = Number(match[3]);
  if (month < 1 || month > 12 || day < 1 || day > 31) return null;
  return `${month}がつ${day}にち`;
}

/**
 * お試しユーザー向けのホームバナー。
 * 「お試し中」表示・AI分析/音声記録の残回数・本登録CTAをまとめる。
 */
export default function TrialBanner({
  analysisCount = 0,
  audioCount = 0,
  migrationDeadline = null,
}: TrialBannerProps) {
  const deadlineLabel = formatMigrationDeadline(migrationDeadline);
  const analysisRemaining = Math.max(0, TRIAL_ANALYSIS_LIMIT - analysisCount);
  const audioRemaining = Math.max(0, TRIAL_AUDIO_LIMIT - audioCount);

  return (
    <div
      role="region"
      aria-label="お試し中のお知らせ"
      className="mb-4 w-full rounded-2xl border border-primary/30 bg-primary/5 p-4"
    >
      <div className="flex items-center gap-2 mb-2">
        <span className="rounded-full bg-primary/15 px-2.5 py-0.5 text-xs font-bold text-primary">
          お試し中
        </span>
        <p className="text-sm font-medium text-foreground">
          いまは たいけんばん だよ
        </p>
      </div>

      {deadlineLabel && (
        <div
          role="note"
          aria-label="お試しの きげんの お知らせ"
          className="mb-3 rounded-xl border border-amber-300 bg-amber-50 p-3 text-sm text-amber-900 dark:border-amber-700 dark:bg-amber-950/40 dark:text-amber-100"
        >
          <p className="font-bold">
            この お試しは {deadlineLabel}で つかえなくなるよ
          </p>
          <p className="mt-1">
            それまでに とうろくすると、いまの ゆめは そのまま のこるよ。
          </p>
        </div>
      )}

      <div className="flex flex-wrap gap-x-4 gap-y-1 text-sm text-muted-foreground mb-3">
        <span>
          AIぶんせき のこり{" "}
          <span className="font-bold text-foreground">{analysisRemaining}回</span>
        </span>
        <span>
          こえで のこす のこり{" "}
          <span className="font-bold text-foreground">{audioRemaining}回</span>
        </span>
      </div>

      <Link
        href="/register"
        className="inline-flex min-h-11 items-center gap-2 rounded-xl bg-primary px-5 py-2.5 text-sm font-bold text-primary-foreground transition-colors hover:bg-primary/90"
      >
        <Sparkles size={16} />
        むりょうで とうろくして つづける
      </Link>
    </div>
  );
}
