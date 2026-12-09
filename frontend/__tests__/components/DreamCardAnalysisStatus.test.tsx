import React from "react";
import { render, screen } from "@testing-library/react";
import DreamCard from "@/app/components/DreamCard";
import {
  ANALYSIS_FAILED_CARD_COPY,
  AUDIO_PLACEHOLDER_CONTENT,
} from "@/lib/dreamAnalysisStatus";
import type { Dream } from "@/app/types";

jest.mock("next/link", () => {
  return ({
    href,
    children,
    ...props
  }: {
    href: string;
    children: React.ReactNode;
  }) => (
    <a href={href} {...props}>
      {children}
    </a>
  );
});

function buildDream(overrides: Partial<Dream>): Dream {
  return {
    id: 75,
    title: "音声記録 2026/12/09 04:35",
    content: AUDIO_PLACEHOLDER_CONTENT,
    created_at: "2026-12-08T19:35:28.000Z",
    updated_at: "2026-12-08T19:35:28.000Z",
    userId: 1,
    emotions: [],
    ...overrides,
  } as Dream;
}

describe("DreamCard: 分析の状態ごとの表示", () => {
  it("pending: 「かんがえ中...」を出し、失敗の表示は出さない", () => {
    render(<DreamCard dream={buildDream({ analysis_status: "pending" })} />);

    expect(screen.getByText("かんがえ中...")).toBeInTheDocument();
    expect(screen.queryByTestId("analysis-failed-badge")).not.toBeInTheDocument();
    // 分析中は、仮の文がそのまま「解析中」の意味で正しい
    expect(screen.getByText(AUDIO_PLACEHOLDER_CONTENT)).toBeInTheDocument();
  });

  it("done: 書き起こした本文を出し、「かんがえ中...」も失敗の表示も出さない", () => {
    render(
      <DreamCard
        dream={buildDream({
          analysis_status: "done",
          content: "そらを とんだ ゆめ",
          analysis_json: { analysis: "たのしい ゆめ", emotion_tags: [] },
        })}
      />
    );

    expect(screen.getByText("そらを とんだ ゆめ")).toBeInTheDocument();
    expect(screen.queryByText("かんがえ中...")).not.toBeInTheDocument();
    expect(screen.queryByTestId("analysis-failed-badge")).not.toBeInTheDocument();
  });

  it("failed（既存の音声の失敗データ）: 仮の文を隠し、失敗の固定文言を出す", () => {
    // 本番に残っている失敗データと同じ形: 本文は仮の文のまま、analysis_json は error だけ
    const serverError = "サーバーが返した失敗の文言（画面には出さない）";
    render(
      <DreamCard
        dream={buildDream({
          analysis_status: "failed",
          analysis_json: { error: serverError } as unknown as Dream["analysis_json"],
        })}
      />
    );

    expect(screen.getByTestId("analysis-failed-badge")).toHaveTextContent(
      ANALYSIS_FAILED_CARD_COPY.badge
    );
    expect(
      screen.getByText(ANALYSIS_FAILED_CARD_COPY.placeholderReplacement)
    ).toBeInTheDocument();
    expect(screen.queryByText(AUDIO_PLACEHOLDER_CONTENT)).not.toBeInTheDocument();
    expect(screen.queryByText("かんがえ中...")).not.toBeInTheDocument();
    expect(screen.queryByText(serverError)).not.toBeInTheDocument();
  });

  it("failed（文字の夢）: 利用者の本文はそのまま出し、失敗のバッジを足す", () => {
    render(
      <DreamCard
        dream={buildDream({
          title: "うみの ゆめ",
          content: "うみで およいだ",
          analysis_status: "failed",
        })}
      />
    );

    expect(screen.getByText("うみで およいだ")).toBeInTheDocument();
    expect(screen.getByTestId("analysis-failed-badge")).toBeInTheDocument();
    expect(
      screen.queryByText(ANALYSIS_FAILED_CARD_COPY.placeholderReplacement)
    ).not.toBeInTheDocument();
  });

  it("失敗の文言は、録音のやり直しをせかさない", () => {
    const allCopy = Object.values(ANALYSIS_FAILED_CARD_COPY).join(" ");
    expect(allCopy).not.toMatch(/ろくおん|録音|もういちど|もう一度/);
  });
});
