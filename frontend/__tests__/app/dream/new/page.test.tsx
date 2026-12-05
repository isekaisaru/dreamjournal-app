import React from "react";
import { render, screen, fireEvent, act, waitFor } from "@testing-library/react";
import NewDreamPage from "@/app/dream/new/page";

const mockReplace = jest.fn();
const mockPush = jest.fn();
const mockPrefetch = jest.fn();
jest.mock("next/navigation", () => ({
  useRouter: () => ({
    push: mockPush,
    replace: mockReplace,
    prefetch: mockPrefetch,
  }),
  useSearchParams: () => new URLSearchParams(),
}));

jest.mock("@/context/AuthContext", () => ({
  useAuth: () => ({ authStatus: "authenticated", user: { age_group: "adult" } }),
}));

const mockCreateDream = jest.fn<(...args: unknown[]) => Promise<unknown>>();
jest.mock("@/lib/apiClient", () => ({
  createDream: (...args: unknown[]) => mockCreateDream(...args),
}));

jest.mock("@/lib/confetti", () => ({ triggerDreamConfetti: jest.fn() }));
jest.mock("@/lib/morpheusToast", () => ({ showNightCeremonyToast: jest.fn() }));
jest.mock("@/lib/toast", () => ({ toast: { error: jest.fn() } }));
jest.mock("@/app/components/MorpheusGuide", () => ({
  MorpheusGuideCompose: () => null,
}));
jest.mock("@/app/components/MorpheusSmall", () => ({
  __esModule: true,
  default: () => null,
}));
jest.mock("@/app/components/MorpheusImage", () => ({
  __esModule: true,
  default: () => null,
}));
jest.mock("@/app/components/DreamForm", () => ({
  __esModule: true,
  default: ({ onSubmit }: { onSubmit: (data: { title: string }) => void }) => (
    <button type="button" onClick={() => onSubmit({ title: "そらを とぶ ゆめ" })}>
      ほぞんする
    </button>
  ),
}));

describe("NewDreamPage 保存後の画面遷移", () => {
  beforeEach(() => {
    jest.useFakeTimers();
    mockReplace.mockClear();
    mockPush.mockClear();
    mockPrefetch.mockClear();
    mockCreateDream.mockReset();
  });
  afterEach(() => {
    jest.useRealTimers();
  });

  async function save() {
    fireEvent.click(screen.getByRole("button", { name: "ほぞんする" }));
    await waitFor(() => expect(screen.getByRole("dialog")).toBeInTheDocument());
  }

  it("保存したら、お祝いのあと いま書いた夢のページへ自動で進む（replace）", async () => {
    mockCreateDream.mockResolvedValue({ id: 42, title: "そらを とぶ ゆめ" });
    render(<NewDreamPage />);
    await save();

    expect(mockPrefetch).toHaveBeenCalledWith("/dream/42");
    expect(mockReplace).not.toHaveBeenCalled();
    act(() => jest.advanceTimersByTime(2000));
    expect(mockReplace).toHaveBeenCalledWith("/dream/42");
    expect(mockReplace).toHaveBeenCalledTimes(1);
    expect(mockPush).not.toHaveBeenCalled();
  });

  it("「ゆめを みる」を押せばすぐ進み、二重に移動しない", async () => {
    mockCreateDream.mockResolvedValue({ id: 7 });
    render(<NewDreamPage />);
    await save();

    fireEvent.click(screen.getByRole("button", { name: "ゆめを みる" }));
    act(() => jest.advanceTimersByTime(5000));
    expect(mockReplace).toHaveBeenCalledTimes(1);
    expect(mockReplace).toHaveBeenCalledWith("/dream/7");
  });

  it("作成結果に id が無いときはホームへ進む", async () => {
    mockCreateDream.mockResolvedValue({});
    render(<NewDreamPage />);
    await save();

    act(() => jest.advanceTimersByTime(2000));
    expect(mockReplace).toHaveBeenCalledWith("/home");
  });

  it("保存に失敗したらお祝いを出さず、移動もしない", async () => {
    mockCreateDream.mockRejectedValue(new Error("boom"));
    jest.spyOn(console, "error").mockImplementation(() => {});
    render(<NewDreamPage />);
    fireEvent.click(screen.getByRole("button", { name: "ほぞんする" }));
    await act(async () => {});

    act(() => jest.advanceTimersByTime(5000));
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
    expect(mockReplace).not.toHaveBeenCalled();
  });
});
