import { render, screen } from "@testing-library/react";
import ForestTree from "@/app/components/forest/ForestTree";
import MiniTree from "@/app/components/forest/MiniTree";
import type { Dream, DreamProfile } from "@/app/types";

const profile = {
  id: 1,
  name: "そら",
  avatar_emoji: "🌙",
  color: "#38bdf8",
  dreams_count: 12,
} as unknown as DreamProfile;

const dreams = [
  { id: 30, title: "きのうの ゆめ", emotions: [] },
  { id: 20, title: "まえの ゆめ", emotions: [] },
  { id: 10, title: "もっと まえの ゆめ", emotions: [] },
] as unknown as Dream[];

describe("ForestTree いちばん新しい実", () => {
  it("詳細の木では先頭（いちばん新しい夢）の実だけを目立たせる", () => {
    render(
      <ForestTree profile={profile} dreams={dreams} level={2} height={380} variant="detail" showFruits />
    );
    const newest = screen.getByRole("button", { name: "いちばん あたらしい ゆめ「きのうの ゆめ」をひらく" });
    expect(newest).toHaveAttribute("data-newest", "true");
    expect(screen.getByRole("button", { name: "ゆめ「まえの ゆめ」をひらく" })).not.toHaveAttribute("data-newest");
    expect(document.querySelectorAll("[data-newest]")).toHaveLength(1);
  });

  it("一覧用の小さい木では目立たせない", () => {
    render(<ForestTree profile={profile} dreams={dreams} level={2} height={200} variant="mini" showFruits />);
    expect(document.querySelectorAll("[data-newest]")).toHaveLength(0);
  });
});

describe("MiniTree 成長のひとこと", () => {
  it("木の下に次の段階までの残りを出す", () => {
    render(<MiniTree profile={profile} />);
    expect(screen.getByTestId("growth-hint")).toHaveTextContent("あと 3こ で「木」");
    expect(screen.getByRole("button", { name: /あと 3こ で「木」/ })).toBeInTheDocument();
  });
});
