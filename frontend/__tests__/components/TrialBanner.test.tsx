import React from "react";
import { render, screen } from "@testing-library/react";
import TrialBanner, {
  formatMigrationDeadline,
  TRIAL_ANALYSIS_LIMIT,
  TRIAL_AUDIO_LIMIT,
} from "@/app/components/TrialBanner";

describe("TrialBanner", () => {
  it("お試し中バッジと本登録CTAを表示する", () => {
    render(<TrialBanner analysisCount={0} audioCount={0} />);

    expect(screen.getByText("お試し中")).toBeInTheDocument();
    const cta = screen.getByRole("link", { name: /とうろくして/ });
    expect(cta).toHaveAttribute("href", "/register");
  });

  // 「ぜんぶ つかう」だと、画像（プレミアム限定）まで無料で使えると読める（2026-11-25）。
  it("本登録で何ができるかを、誤解しない言葉で伝える", () => {
    render(<TrialBanner analysisCount={0} audioCount={0} />);

    expect(
      screen.getByRole("link", { name: "むりょうで とうろくして つづける" })
    ).toBeInTheDocument();
    expect(screen.queryByText(/ぜんぶ つかう/)).not.toBeInTheDocument();
  });

  it("使用回数から残回数を計算して表示する", () => {
    render(<TrialBanner analysisCount={1} audioCount={0} />);

    // AI分析: 3 - 1 = 2回
    expect(screen.getByText(`${TRIAL_ANALYSIS_LIMIT - 1}回`)).toBeInTheDocument();
    // 音声: 1 - 0 = 1回
    expect(screen.getByText(`${TRIAL_AUDIO_LIMIT}回`)).toBeInTheDocument();
  });

  it("上限を超えても残回数は0で止まる（負数にしない）", () => {
    render(<TrialBanner analysisCount={5} audioCount={3} />);

    // 残り0回が2箇所（AI分析・音声）
    expect(screen.getAllByText("0回")).toHaveLength(2);
  });

  it("カウント未指定でも上限値を残回数として表示する", () => {
    render(<TrialBanner />);

    expect(screen.getByText(`${TRIAL_ANALYSIS_LIMIT}回`)).toBeInTheDocument();
    expect(screen.getByText(`${TRIAL_AUDIO_LIMIT}回`)).toBeInTheDocument();
  });

  describe("古いトライアルの期限のお知らせ", () => {
    it("期限が無ければ、お知らせを出さない（既定）", () => {
      render(<TrialBanner analysisCount={0} audioCount={0} />);

      expect(screen.queryByRole("note", { name: /きげん/ })).not.toBeInTheDocument();
    });

    it("期限があれば、日付と「夢はそのまま残る」ことを伝え、登録ボタンはそのまま", () => {
      render(
        <TrialBanner analysisCount={0} audioCount={0} migrationDeadline="2026-12-10" />
      );

      const note = screen.getByRole("note", { name: /きげん/ });
      expect(note).toHaveTextContent("12がつ10にちで つかえなくなるよ");
      expect(note).toHaveTextContent("いまの ゆめは そのまま のこるよ");
      expect(screen.getByRole("link", { name: /とうろくして/ })).toHaveAttribute("href", "/register");
    });

    it("形の違う期限は出さない", () => {
      expect(formatMigrationDeadline("12/10")).toBeNull();
      expect(formatMigrationDeadline("2026-13-01")).toBeNull();
      expect(formatMigrationDeadline(null)).toBeNull();
      expect(formatMigrationDeadline("2026-01-05")).toBe("1がつ5にち");
    });
  });
});
