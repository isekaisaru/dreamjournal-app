import { apiFetch, clientLogin, verifyAuth } from "../../lib/apiClient";

// fetch と同じ引数の型。mock.calls[n][0]（呼び出した URL）を型の上でも読めるようにする
type FetchFn = (input: RequestInfo | URL, init?: RequestInit) => Promise<Response>;

describe("apiFetch timeout policy", () => {
  const originalFetch = global.fetch;

  beforeEach(() => {
    jest.spyOn(global, "setTimeout");
    global.fetch = jest.fn<() => Promise<Response>>().mockRejectedValue(new Error("network down")) as unknown as typeof fetch;
  });

  afterEach(() => {
    jest.restoreAllMocks();
    global.fetch = originalFetch;
  });

  it("uses a longer default timeout for auth endpoints", async () => {
    await expect(apiFetch("/auth/login")).rejects.toThrow("network down");

    expect(setTimeout).toHaveBeenCalledWith(expect.any(Function), 45_000);
  });

  it("keeps the default timeout for non-auth endpoints", async () => {
    await expect(apiFetch("/dreams")).rejects.toThrow("network down");

    expect(setTimeout).toHaveBeenCalledWith(expect.any(Function), 15_000);
  });

  it("preserves plain-text error bodies when the upstream response is not JSON", async () => {
    global.fetch = jest.fn<() => Promise<Response>>().mockResolvedValue({
      ok: false,
      status: 502,
      json: jest.fn<() => Promise<unknown>>().mockRejectedValue(new Error("invalid json")),
      text: jest.fn<() => Promise<string>>().mockResolvedValue("upstream connect error or disconnect/reset before headers"),
    } as unknown as Response) as unknown as typeof fetch;

    await expect(apiFetch("/dreams")).rejects.toThrow(
      "upstream connect error or disconnect/reset before headers"
    );
  });

  it.each(["/auth/verify", "/auth/me"])(
    "tries refresh and retries the original request when %s returns 401",
    async (endpoint) => {
      const fetchMock = jest
        .fn<FetchFn>()
        .mockResolvedValueOnce({
          ok: false,
          status: 401,
          text: jest.fn<() => Promise<string>>().mockResolvedValue(""),
        } as unknown as Response)
        .mockResolvedValueOnce({
          ok: true,
          status: 200,
          text: jest.fn<() => Promise<string>>().mockResolvedValue(""),
        } as unknown as Response)
        .mockResolvedValueOnce({
          ok: true,
          status: 200,
          json: jest.fn<() => Promise<unknown>>().mockResolvedValue({
            user: { id: 1, email: "test@example.com" },
          }),
        } as unknown as Response);
      global.fetch = fetchMock as unknown as typeof fetch;

      await expect(apiFetch(endpoint)).resolves.toEqual({
        user: { id: 1, email: "test@example.com" },
      });

      expect(fetchMock).toHaveBeenCalledTimes(3);
      expect(fetchMock.mock.calls[1][0]).toContain("/auth/refresh");
      expect(fetchMock.mock.calls[2][0]).toContain(endpoint);
    }
  );

  it("does not try refresh again when the retried original request still returns 401", async () => {
    const fetchMock = jest
      .fn<FetchFn>()
      .mockResolvedValueOnce({
        ok: false,
        status: 401,
        text: jest.fn<() => Promise<string>>().mockResolvedValue(""),
      } as unknown as Response)
      .mockResolvedValueOnce({
        ok: true,
        status: 200,
        text: jest.fn<() => Promise<string>>().mockResolvedValue(""),
      } as unknown as Response)
      .mockResolvedValueOnce({
        ok: false,
        status: 401,
        text: jest.fn<() => Promise<string>>().mockResolvedValue(""),
      } as unknown as Response);
    global.fetch = fetchMock as unknown as typeof fetch;

    await expect(apiFetch("/auth/verify")).rejects.toMatchObject({ status: 401 });

    expect(fetchMock).toHaveBeenCalledTimes(3);
    expect(fetchMock.mock.calls[1][0]).toContain("/auth/refresh");
    expect(fetchMock.mock.calls[2][0]).toContain("/auth/verify");
  });

  it.each(["/auth/login", "/auth/logout", "/auth/refresh", "/auth/register"])(
    "does not try refresh when %s returns 401",
    async (endpoint) => {
      const fetchMock = jest.fn<() => Promise<Response>>().mockResolvedValue({
        ok: false,
        status: 401,
        text: jest.fn<() => Promise<string>>().mockResolvedValue(""),
      } as unknown as Response);
      global.fetch = fetchMock as unknown as typeof fetch;

      await expect(apiFetch(endpoint)).rejects.toMatchObject({ status: 401 });

      expect(fetchMock).toHaveBeenCalledTimes(1);
    }
  );

  it("returns the original 401 when refresh fails", async () => {
    const fetchMock = jest
      .fn<FetchFn>()
      .mockResolvedValueOnce({
        ok: false,
        status: 401,
        text: jest.fn<() => Promise<string>>().mockResolvedValue(""),
      } as unknown as Response)
      .mockResolvedValueOnce({
        ok: false,
        status: 401,
        text: jest.fn<() => Promise<string>>().mockResolvedValue(""),
      } as unknown as Response);
    global.fetch = fetchMock as unknown as typeof fetch;

    await expect(apiFetch("/auth/verify")).rejects.toMatchObject({ status: 401 });

    expect(fetchMock).toHaveBeenCalledTimes(2);
    expect(fetchMock.mock.calls[1][0]).toContain("/auth/refresh");
  });

  // refresh がサーバー障害で失敗したときに 401 を返すと、AuthContext はログアウト扱いにし、
  // /trial では新しい体験用アカウントを作ってしまう。refresh の状態コードで失敗させる。
  it.each([500, 502, 503, 504])(
    "fails with the refresh status (not 401) when refresh returns %s",
    async (refreshStatus) => {
      const fetchMock = jest
        .fn<FetchFn>()
        .mockResolvedValueOnce({
          ok: false,
          status: 401,
          text: jest.fn<() => Promise<string>>().mockResolvedValue(""),
        } as unknown as Response)
        .mockResolvedValueOnce({
          ok: false,
          status: refreshStatus,
          text: jest.fn<() => Promise<string>>().mockResolvedValue(""),
        } as unknown as Response);
      global.fetch = fetchMock as unknown as typeof fetch;

      await expect(apiFetch("/auth/verify")).rejects.toMatchObject({
        status: refreshStatus,
      });
      expect(fetchMock).toHaveBeenCalledTimes(2);
    }
  );

  it("verifyAuth throws (instead of returning null) when refresh returns 503", async () => {
    global.fetch = jest
      .fn<FetchFn>()
      .mockResolvedValueOnce({
        ok: false,
        status: 401,
        text: jest.fn<() => Promise<string>>().mockResolvedValue(""),
      } as unknown as Response)
      .mockResolvedValueOnce({
        ok: false,
        status: 503,
        text: jest.fn<() => Promise<string>>().mockResolvedValue(""),
      } as unknown as Response) as unknown as typeof fetch;

    await expect(verifyAuth()).rejects.toMatchObject({ status: 503 });
  });

  it("verifyAuth still returns null when refresh returns 401 (session really expired)", async () => {
    global.fetch = jest
      .fn<FetchFn>()
      .mockResolvedValue({
        ok: false,
        status: 401,
        text: jest.fn<() => Promise<string>>().mockResolvedValue(""),
      } as unknown as Response) as unknown as typeof fetch;

    await expect(verifyAuth()).resolves.toBeNull();
  });
});

describe("clientLogin cold-start retry", () => {
  const originalFetch = global.fetch;

  afterEach(() => {
    // restoreAllMocks() を useRealTimers() より先に呼ぶ。逆順だと、フェイクタイマー下で
    // 張った setTimeout の spy を復元する際に実タイマーへ戻らず、次のテストへ漏れる。
    jest.restoreAllMocks();
    jest.useRealTimers();
    global.fetch = originalFetch;
  });

  const credentials = { email: "test@example.com", password: "password" };

  // 本番のコールドスタートを忠実に再現: fetch が AbortError で reject すると
  // apiFetch がタイムアウトとして ApiError(status=504) に変換する。
  const timeoutRejection = () => {
    const error = new Error("aborted");
    error.name = "AbortError";
    return error;
  };

  const loginResponse = () =>
    ({
      ok: true,
      status: 200,
      json: jest
        .fn<() => Promise<unknown>>()
        .mockResolvedValue({ user: { id: 1, email: "test@example.com" } }),
    } as unknown as Response);

  const errorResponse = (status: number) =>
    ({
      ok: false,
      status,
      text: jest.fn<() => Promise<string>>().mockResolvedValue(""),
    } as unknown as Response);

  it("retries once after a timeout and resolves on the second attempt", async () => {
    const fetchMock = jest
      .fn<() => Promise<Response>>()
      .mockRejectedValueOnce(timeoutRejection())
      .mockResolvedValueOnce(loginResponse());
    global.fetch = fetchMock as unknown as typeof fetch;
    const onColdStartRetry = jest.fn();

    await expect(
      clientLogin(credentials, { onColdStartRetry, retryDelayMs: 0 })
    ).resolves.toEqual({ user: { id: "1", email: "test@example.com" } });

    expect(fetchMock).toHaveBeenCalledTimes(2);
    expect(onColdStartRetry).toHaveBeenCalledTimes(1);
    expect(onColdStartRetry).toHaveBeenCalledWith(1);
  });

  it("waits 2 seconds by default before retrying", async () => {
    jest.useFakeTimers();
    const setTimeoutSpy = jest.spyOn(global, "setTimeout");
    const fetchMock = jest
      .fn<() => Promise<Response>>()
      .mockRejectedValueOnce(timeoutRejection())
      .mockResolvedValueOnce(loginResponse());
    global.fetch = fetchMock as unknown as typeof fetch;

    const promise = clientLogin(credentials);
    await jest.advanceTimersByTimeAsync(2_000);
    await promise;

    expect(setTimeoutSpy).toHaveBeenCalledWith(expect.any(Function), 2_000);
  });

  it.each([401, 422])(
    "does not retry when the backend rejects with status %i",
    async (status) => {
      const fetchMock = jest
        .fn<() => Promise<Response>>()
        .mockResolvedValue(errorResponse(status));
      global.fetch = fetchMock as unknown as typeof fetch;
      const onColdStartRetry = jest.fn();

      await expect(
        clientLogin(credentials, { onColdStartRetry, retryDelayMs: 0 })
      ).rejects.toMatchObject({ status });

      expect(fetchMock).toHaveBeenCalledTimes(1);
      expect(onColdStartRetry).not.toHaveBeenCalled();
    }
  );

  it("retries once and then rethrows the timeout when both attempts time out", async () => {
    const fetchMock = jest
      .fn<() => Promise<Response>>()
      .mockRejectedValue(timeoutRejection());
    global.fetch = fetchMock as unknown as typeof fetch;
    const onColdStartRetry = jest.fn();

    await expect(
      clientLogin(credentials, { onColdStartRetry, retryDelayMs: 0 })
    ).rejects.toMatchObject({ status: 504 });

    expect(fetchMock).toHaveBeenCalledTimes(2);
    expect(onColdStartRetry).toHaveBeenCalledTimes(1);
  });
});

// バックエンドは refresh のたびにリフレッシュトークンを置き換える（古いものは 401）。
// 裏の /auth/verify とページのデータ取得が同時に 401 を受け取っても、
// refresh は1回だけにして、どちらも成功させる（誤ってログアウト扱いにしない）。
describe("apiFetch concurrent token refresh", () => {
  const originalFetch = global.fetch;

  afterEach(() => {
    jest.restoreAllMocks();
    global.fetch = originalFetch;
  });

  function jsonResponse(status: number, body: unknown = {}): Response {
    return {
      ok: status >= 200 && status < 300,
      status,
      text: jest.fn<() => Promise<string>>().mockResolvedValue(JSON.stringify(body)),
      json: jest.fn<() => Promise<unknown>>().mockResolvedValue(body),
    } as unknown as Response;
  }

  function setupRotatingBackend() {
    let tokenRefreshed = false;
    let refreshCalls = 0;
    let releaseRefresh: () => void = () => {};
    const refreshGate = new Promise<void>((resolve) => {
      releaseRefresh = resolve;
    });

    const fetchMock = jest.fn<FetchFn>().mockImplementation(async (input) => {
      const url = String(input);
      if (url.includes("/auth/refresh")) {
        refreshCalls += 1;
        // 2回目以降は「すでに置き換えられた古いトークン」なので 401
        if (refreshCalls > 1) return jsonResponse(401);
        await refreshGate;
        tokenRefreshed = true;
        return jsonResponse(200);
      }
      if (!tokenRefreshed) return jsonResponse(401);
      if (url.includes("/auth/verify")) return jsonResponse(200, { user: { id: 1 } });
      return jsonResponse(200, []);
    });
    global.fetch = fetchMock as unknown as typeof fetch;

    return {
      fetchMock,
      releaseRefresh: () => releaseRefresh(),
      refreshCalls: () => refreshCalls,
    };
  }

  it("同時に 401 を受け取っても refresh は1回だけで、両方のリクエストが成功する", async () => {
    const backend = setupRotatingBackend();

    const verify = apiFetch<{ user: { id: number } }>("/auth/verify");
    const dreams = apiFetch<unknown[]>("/dreams");

    // 両方が 401 を受け取り、refresh を待っている状態にしてから refresh を返す
    await new Promise((resolve) => setTimeout(resolve, 0));
    backend.releaseRefresh();

    await expect(verify).resolves.toEqual({ user: { id: 1 } });
    await expect(dreams).resolves.toEqual([]);
    expect(backend.refreshCalls()).toBe(1);
  });

  it("refresh が終わったあとの 401 では、もう一度 refresh できる", async () => {
    const fetchMock = jest
      .fn<FetchFn>()
      .mockResolvedValueOnce(jsonResponse(401))
      .mockResolvedValueOnce(jsonResponse(200))
      .mockResolvedValueOnce(jsonResponse(200, []))
      .mockResolvedValueOnce(jsonResponse(401))
      .mockResolvedValueOnce(jsonResponse(200))
      .mockResolvedValueOnce(jsonResponse(200, []));
    global.fetch = fetchMock as unknown as typeof fetch;

    await expect(apiFetch("/dreams")).resolves.toEqual([]);
    await expect(apiFetch("/dreams")).resolves.toEqual([]);

    const refreshCount = fetchMock.mock.calls.filter(([url]) =>
      String(url).includes("/auth/refresh")
    ).length;
    expect(refreshCount).toBe(2);
  });

  it("まとめた refresh が 503 なら、待っていた全員が 503 で失敗する（401 にしない）", async () => {
    const fetchMock = jest.fn<FetchFn>().mockImplementation(async (input) => {
      if (String(input).includes("/auth/refresh")) return jsonResponse(503);
      return jsonResponse(401);
    });
    global.fetch = fetchMock as unknown as typeof fetch;

    const results = await Promise.allSettled([
      apiFetch("/auth/verify"),
      apiFetch("/dreams"),
    ]);

    expect(results.map((r) => r.status)).toEqual(["rejected", "rejected"]);
    for (const r of results) {
      expect((r as PromiseRejectedResult).reason.status).toBe(503);
    }
    const refreshCount = fetchMock.mock.calls.filter(([url]) =>
      String(url).includes("/auth/refresh")
    ).length;
    expect(refreshCount).toBe(1);
  });
});
