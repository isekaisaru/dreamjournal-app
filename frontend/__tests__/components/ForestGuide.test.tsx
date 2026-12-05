import { render, screen } from "@testing-library/react";
import ForestGuide from "@/app/components/forest/ForestGuide";

jest.mock("@/app/components/MorpheusImage", () => ({
  __esModule: true,
  default: () => <div data-testid="morpheus-image" />,
}));

describe("ForestGuide responsive layout", () => {
  it("スマートフォン幅では森とボトムナビを覆わないよう隠す", () => {
    const { container } = render(
      <ForestGuide variant="forest" profiles={[]} />
    );
    expect(container.firstChild).toHaveClass("hidden", "sm:flex");
  });
});

describe("ForestGuide 「ゆめを かく」の行き先", () => {
  const profile = {
    id: 9,
    name: "そら",
    avatar_emoji: "🌙",
    color: "#38bdf8",
  } as unknown as import("@/app/types").DreamProfile;

  it("森の画面では記録画面へ直接進む", () => {
    render(<ForestGuide variant="forest" profiles={[profile]} />);
    expect(screen.getByRole("link", { name: "ゆめを かく" })).toHaveAttribute("href", "/dream/new");
  });

  it("木の画面ではその子を選んだ状態で記録画面を開く", () => {
    render(<ForestGuide variant="tree" profile={profile} dreamCount={3} />);
    expect(screen.getByRole("link", { name: "ゆめを かく" })).toHaveAttribute(
      "href",
      "/dream/new?dream_profile_id=9"
    );
  });
});
