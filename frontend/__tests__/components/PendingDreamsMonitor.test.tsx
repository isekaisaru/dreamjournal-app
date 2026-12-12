import { act, render } from "@testing-library/react";
import PendingDreamsMonitor from "@/app/components/PendingDreamsMonitor";
import apiClient, { ApiError } from "@/lib/apiClient";

// 分析待ちの夢の状態は /api/dreams/statuses にまとめて問い合わせる。
// 中継と Rails は一度に 100 件までしか受けつけないので、
// 分析待ちが 100 件をこえても、100 件ずつに分けて問い合わせる。
jest.mock("@/lib/apiClient", () => {
  class ApiError extends Error {
    status = 0;
  }
  return {
    __esModule: true,
    ApiError,
    default: { get: jest.fn() },
  };
});
jest.mock("@/context/AuthContext", () => ({
  useAuth: () => ({ authStatus: "authenticated" }),
}));
jest.mock("next/navigation", () => ({
  useRouter: () => ({ refresh: jest.fn() }),
}));

const fetchMock = jest.fn<typeof fetch>();

describe("PendingDreamsMonitor", () => {
  beforeEach(() => {
    jest.useFakeTimers();
    fetchMock.mockReset();
    fetchMock.mockResolvedValue({ ok: true, json: async () => ({}) } as Response);
    global.fetch = fetchMock as unknown as typeof fetch;
    jest.spyOn(console, "log").mockImplementation(() => {});
  });

  afterEach(() => {
    jest.useRealTimers();
    jest.restoreAllMocks();
  });

  it("分析待ちが 100 件をこえたら、100 件ずつに分けて問い合わせる", async () => {
    const ids = Array.from({ length: 150 }, (_, i) => i + 1);
    (apiClient.get as jest.Mock).mockResolvedValue({ ids });

    render(<PendingDreamsMonitor />);
    // 分析待ちの一覧を読みこむ
    await act(async () => {});
    // 最初の問い合わせ（5 秒ごと）
    await act(async () => {
      jest.advanceTimersByTime(5000);
    });

    expect(fetchMock).toHaveBeenCalledTimes(2);
    const counts = fetchMock.mock.calls.map(([url]) => {
      const ids = new URL(String(url), "http://localhost").searchParams.get("ids") ?? "";
      return ids.split(",").length;
    });
    expect(counts).toEqual([100, 50]);
  });

  it("分析待ちの確認は id だけを返す /dreams/pending_ids を使い、/dreams 全件は取らない", async () => {
    (apiClient.get as jest.Mock).mockResolvedValue({ ids: [] });

    render(<PendingDreamsMonitor />);
    await act(async () => {});

    expect(apiClient.get).toHaveBeenCalledWith("/dreams/pending_ids");
    expect(apiClient.get).not.toHaveBeenCalledWith("/dreams");
  });

  it("バックエンドが古く 404 のときだけ、/dreams 全件から分析待ちを探す", async () => {
    const notFound = new ApiError("not found");
    notFound.status = 404;
    (apiClient.get as jest.Mock).mockImplementation(async (endpoint: string) => {
      if (endpoint === "/dreams/pending_ids") throw notFound;
      return [
        { id: 1, analysis_status: "pending" },
        { id: 2, analysis_status: "done" },
      ];
    });

    render(<PendingDreamsMonitor />);
    await act(async () => {});
    await act(async () => {
      jest.advanceTimersByTime(5000);
    });

    expect(apiClient.get).toHaveBeenCalledWith("/dreams");
    const url = String(fetchMock.mock.calls[0][0]);
    expect(new URL(url, "http://localhost").searchParams.get("ids")).toBe("1");
  });
});
