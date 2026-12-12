import React from "react";
import { render, screen, fireEvent, act } from "@testing-library/react";
import HarvestCelebration from "@/app/components/forest/HarvestCelebration";

jest.mock("@/app/components/MorpheusImage", () => ({
  __esModule: true,
  default: () => <span data-testid="morpheus" />,
}));

describe("HarvestCelebration", () => {
  beforeEach(() => {
    jest.useFakeTimers();
  });
  afterEach(() => {
    jest.useRealTimers();
  });

  it("閉じている間は何も出さず、自動で進まない", () => {
    const onContinue = jest.fn();
    render(<HarvestCelebration open={false} onContinue={onContinue} />);
    expect(screen.queryByText("みが なったよ！🌳")).not.toBeInTheDocument();
    act(() => jest.advanceTimersByTime(5000));
    expect(onContinue).not.toHaveBeenCalled();
  });

  it("2択で止めずに、少し待つと自動で夢のページへ進む", () => {
    const onContinue = jest.fn();
    render(<HarvestCelebration open onContinue={onContinue} />);
    expect(screen.getByRole("dialog")).toHaveTextContent("みが なったよ！🌳");
    expect(screen.queryByText("ホームへ")).not.toBeInTheDocument();

    act(() => jest.advanceTimersByTime(1999));
    expect(onContinue).not.toHaveBeenCalled();
    act(() => jest.advanceTimersByTime(1));
    expect(onContinue).toHaveBeenCalledTimes(1);
  });

  it("「ゆめを みる」ですぐ進み、タイマーで二重に呼ばない", () => {
    const onContinue = jest.fn();
    render(<HarvestCelebration open onContinue={onContinue} />);
    fireEvent.click(screen.getByRole("button", { name: "ゆめを みる" }));
    act(() => jest.advanceTimersByTime(5000));
    expect(onContinue).toHaveBeenCalledTimes(1);
  });

  it("「もりを みる」は /forest へのリンクで、押すと自動で進むのをやめる", () => {
    const onContinue = jest.fn();
    render(<HarvestCelebration open onContinue={onContinue} />);
    const link = screen.getByRole("link", { name: /もりを みる/ });
    expect(link).toHaveAttribute("href", "/forest");
    fireEvent.click(link);
    act(() => jest.advanceTimersByTime(5000));
    expect(onContinue).not.toHaveBeenCalled();
  });
});
