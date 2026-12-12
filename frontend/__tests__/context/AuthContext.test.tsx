import React from "react";
import { render, waitFor, act } from "@testing-library/react";
import { AuthProvider, useAuth } from "@/context/AuthContext";
import apiClient, { ApiError } from "@/lib/apiClient";
import { usePathname, useRouter } from "next/navigation";

// ---------------------------------------------------------------------------
// Mocks
// ---------------------------------------------------------------------------

jest.mock("next/navigation", () => ({
  usePathname: jest.fn(),
  useRouter: jest.fn(),
}));

/**
 * apiClient をまるごとモックし、ApiError クラスを同一インスタンスとして提供する。
 * AuthContext.tsx の `err instanceof ApiError` チェックがテスト内と同じクラスを参照できる。
 */
jest.mock("@/lib/apiClient", () => {
  class ApiError extends Error {
    status: number = 0;
    data?: unknown;
    constructor(message: string) {
      super(message);
      this.name = "ApiError";
      Object.setPrototypeOf(this, ApiError.prototype);
    }
  }
  return {
    __esModule: true,
    ApiError,
    default: {
      get: jest.fn(),
      post: jest.fn(),
      delete: jest.fn(),
      put: jest.fn(),
    },
  };
});

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

const AUTH_HINT_KEY = "dreamjournal_auth_hint";
const mockedGet = apiClient.get as jest.MockedFunction<typeof apiClient.get>;
const mockedPost = apiClient.post as jest.MockedFunction<typeof apiClient.post>;
const mockedDelete = apiClient.delete as jest.MockedFunction<
  typeof apiClient.delete
>;
const mockedUsePathname = usePathname as jest.MockedFunction<
  typeof usePathname
>;
const mockedUseRouter = useRouter as jest.MockedFunction<typeof useRouter>;

function makeApiError(status: number): ApiError {
  const err = new ApiError(`Error ${status}`);
  err.status = status;
  return err;
}

function makeNetworkError(): Error {
  return new Error("Failed to fetch");
}

/** context 値をキャプチャするだけのヘルパーコンポーネント */
type CapturedContext = {
  authStatus: string;
  user: unknown;
  userId: string | null;
  error: string | null;
  logout: () => Promise<void>;
  deleteUser: () => Promise<void>;
  authUnavailable: boolean;
  retryAuth: () => void;
};
const captured: CapturedContext = {
  authStatus: "",
  user: undefined,
  userId: null,
  error: null,
  logout: async () => {},
  deleteUser: async () => {},
  authUnavailable: false,
  retryAuth: () => {},
};

function ContextReader() {
  const ctx = useAuth();
  captured.authStatus = ctx.authStatus;
  captured.user = ctx.user;
  captured.userId = ctx.userId;
  captured.error = ctx.error;
  captured.logout = ctx.logout;
  captured.deleteUser = ctx.deleteUser;
  captured.authUnavailable = ctx.authUnavailable;
  captured.retryAuth = ctx.retryAuth;
  return null;
}

function renderWithProvider() {
  return render(
    <AuthProvider>
      <ContextReader />
    </AuthProvider>
  );
}

// ---------------------------------------------------------------------------
// Setup / Teardown
// ---------------------------------------------------------------------------

beforeEach(() => {
  jest.clearAllMocks();
  localStorage.clear();
  mockedUsePathname.mockReturnValue("/home"); // 保護パス
  mockedUseRouter.mockReturnValue({ push: jest.fn() } as never);
});

describe("/register の認証確認", () => {
  it("authHint がなくても /register では verify を実行する", async () => {
    mockedUsePathname.mockReturnValue("/register");
    mockedGet.mockResolvedValue({
      user: { id: 9, trial_user: true },
    } as never);

    renderWithProvider();

    await waitFor(() => {
      expect(mockedGet).toHaveBeenCalledWith("/auth/verify");
      expect(captured.authStatus).toBe("authenticated");
    });
    expect(captured.user).toEqual({ id: "9", trial_user: true });
    expect(localStorage.getItem(AUTH_HINT_KEY)).toBe("1");
  });

  it("未認証の新規ユーザーが /register を開くと verify 後に unauthenticated になる", async () => {
    mockedUsePathname.mockReturnValue("/register");
    mockedGet.mockRejectedValue(makeApiError(401));

    renderWithProvider();

    await waitFor(() => {
      expect(mockedGet).toHaveBeenCalledWith("/auth/verify");
      expect(captured.authStatus).toBe("unauthenticated");
    });
    expect(captured.user).toBeNull();
    expect(localStorage.getItem(AUTH_HINT_KEY)).toBeNull();
  });
});

// ---------------------------------------------------------------------------
// 1. 非一時障害エラー → 恒久的障害としてログアウト扱い
//    対象: 401 / 403 / 404 / 500 （TRANSIENT_STATUSES 外のすべて）
// ---------------------------------------------------------------------------

describe("401 Unauthorized", () => {
  it("authStatus が unauthenticated になる", async () => {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockRejectedValue(makeApiError(401));

    renderWithProvider();

    await waitFor(() => {
      expect(captured.authStatus).toBe("unauthenticated");
    });
  });

  it("authHint が消える", async () => {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockRejectedValue(makeApiError(401));

    renderWithProvider();

    await waitFor(() => {
      expect(captured.authStatus).toBe("unauthenticated");
    });
    expect(localStorage.getItem(AUTH_HINT_KEY)).toBeNull();
  });

  it("user と userId が null になる", async () => {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockRejectedValue(makeApiError(401));

    renderWithProvider();

    await waitFor(() => {
      expect(captured.authStatus).toBe("unauthenticated");
    });
    expect(captured.user).toBeNull();
    expect(captured.userId).toBeNull();
  });
});

// ---------------------------------------------------------------------------
// 1b. 403 / 404 / 500 → 恒久的エラーとしてログアウト扱い（リトライしない）
// ---------------------------------------------------------------------------

describe("403 / 404 / 500 (恒久的エラー)", () => {
  it.each([403, 404, 500])(
    "%i の場合は authStatus が unauthenticated になる",
    async (status) => {
      localStorage.setItem(AUTH_HINT_KEY, "1");
      mockedGet.mockRejectedValue(makeApiError(status));

      renderWithProvider();

      await waitFor(() => {
        expect(captured.authStatus).toBe("unauthenticated");
      });
    }
  );

  it.each([403, 404, 500])("%i の場合は authHint が消える", async (status) => {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockRejectedValue(makeApiError(status));

    renderWithProvider();

    await waitFor(() => {
      expect(captured.authStatus).toBe("unauthenticated");
    });
    expect(localStorage.getItem(AUTH_HINT_KEY)).toBeNull();
  });

  it("500 の場合はリトライしない（get が1回だけ呼ばれる）", async () => {
    jest.useFakeTimers();
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockRejectedValue(makeApiError(500));

    renderWithProvider();
    await act(async () => {});

    expect(mockedGet).toHaveBeenCalledTimes(1);

    // タイマーを進めても再呼び出しされない
    await act(async () => {
      jest.advanceTimersByTime(7000);
    });
    await act(async () => {});
    expect(mockedGet).toHaveBeenCalledTimes(1);

    act(() => {
      jest.runAllTimers();
    });
    jest.useRealTimers();
  });
});

// ---------------------------------------------------------------------------
// 2. 502 / 503 / 504 / network error → 一時障害扱い
// ---------------------------------------------------------------------------

describe("一時障害 (502/503/504/network error)", () => {
  beforeEach(() => {
    jest.useFakeTimers();
  });
  afterEach(() => {
    // 残っているタイマーをすべて消化してから実タイマーに戻す
    act(() => {
      jest.runAllTimers();
    });
    jest.useRealTimers();
  });

  async function assertTransientError(error: Error) {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockRejectedValue(error);

    renderWithProvider();

    // 初回 verifyToken の非同期完了を待つ
    await act(async () => {});

    expect(captured.authStatus).not.toBe("unauthenticated");
    expect(localStorage.getItem(AUTH_HINT_KEY)).toBe("1");
    expect(captured.error).toBe(
      "サーバーを起動しています。しばらくお待ちください。"
    );
  }

  it("502: authStatus が unauthenticated にならない", async () => {
    await assertTransientError(makeApiError(502));
  });

  it("503: authStatus が unauthenticated にならない", async () => {
    await assertTransientError(makeApiError(503));
  });

  it("504: authStatus が unauthenticated にならない", async () => {
    await assertTransientError(makeApiError(504));
  });

  it("network error: authStatus が unauthenticated にならない", async () => {
    await assertTransientError(makeNetworkError());
  });

  it("502: authHint が消えない", async () => {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockRejectedValue(makeApiError(502));

    renderWithProvider();
    await act(async () => {});

    expect(localStorage.getItem(AUTH_HINT_KEY)).toBe("1");
  });

  it("502: user / userId が即 null にならない（初回時はそもそも null のまま）", async () => {
    // ログイン済みユーザーが一時障害に遭った場合、user は null のまま（今回は初回検証なのでnull）
    // 重要なのは authHint と authStatus が維持されること
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockRejectedValue(makeApiError(502));

    renderWithProvider();
    await act(async () => {});

    // authStatus が checking のまま（unauthenticated に変わっていない）
    expect(captured.authStatus).toBe("checking");
  });

  it("6秒後にリトライが発火する（2回目の get が呼ばれる）", async () => {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockRejectedValue(makeApiError(502));

    renderWithProvider();
    // 1回目の失敗を消化
    await act(async () => {});
    expect(mockedGet).toHaveBeenCalledTimes(1);

    // 6秒進める → retry タイマー発火
    await act(async () => {
      jest.advanceTimersByTime(6100);
    });
    // 2回目のリトライ非同期を消化
    await act(async () => {});

    expect(mockedGet).toHaveBeenCalledTimes(2);
  });

  it("リトライが最大3回で止まる（4回以上 get が呼ばれない）", async () => {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockRejectedValue(makeApiError(502));

    renderWithProvider();

    // 1回目
    await act(async () => {});
    // 2回目
    await act(async () => {
      jest.advanceTimersByTime(6100);
    });
    await act(async () => {});
    // 3回目
    await act(async () => {
      jest.advanceTimersByTime(6100);
    });
    await act(async () => {});
    // 4回目（上限超え → タイマーは設定されない）
    await act(async () => {
      jest.advanceTimersByTime(6100);
    });
    await act(async () => {});

    // 初回 + リトライ3回 = 4回まで
    expect(mockedGet).toHaveBeenCalledTimes(4);
    // 5回目以上のタイマーは存在しないので、さらに進めても get は増えない
    await act(async () => {
      jest.advanceTimersByTime(6100);
    });
    await act(async () => {});
    expect(mockedGet).toHaveBeenCalledTimes(4);
  });
});

// ---------------------------------------------------------------------------
// 3. リトライ上限到達後の挙動
// ---------------------------------------------------------------------------

describe("リトライ上限 (3回) 到達後", () => {
  beforeEach(() => {
    jest.useFakeTimers();
  });
  afterEach(() => {
    act(() => {
      jest.runAllTimers();
    });
    jest.useRealTimers();
  });

  async function exhaustRetries() {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockRejectedValue(makeApiError(502));
    renderWithProvider();

    // 初回 + 3回リトライ = 4回分の失敗を消化
    await act(async () => {});
    for (let i = 0; i < 3; i++) {
      await act(async () => {
        jest.advanceTimersByTime(6100);
      });
      await act(async () => {});
    }
  }

  it("authHint は消さない", async () => {
    await exhaustRetries();
    expect(localStorage.getItem(AUTH_HINT_KEY)).toBe("1");
  });

  it("unauthenticated に強制しない", async () => {
    await exhaustRetries();
    expect(captured.authStatus).not.toBe("unauthenticated");
  });

  it("もう一度試すよう促すエラーメッセージが入る", async () => {
    await exhaustRetries();
    expect(captured.error).toBe(
      "サーバーへの接続に失敗しました。少し待ってから、もう一度試してください。"
    );
  });

  it("authUnavailable が true になり、authStatus は checking のまま", async () => {
    await exhaustRetries();
    expect(captured.authUnavailable).toBe(true);
    expect(captured.authStatus).toBe("checking");
  });

  it("上限前（再試行中）は authUnavailable は false", async () => {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockRejectedValue(makeApiError(503));
    renderWithProvider();
    await act(async () => {});
    expect(captured.authUnavailable).toBe(false);
  });

  it("retryAuth: バックエンドが戻っていれば authenticated になり、authHint は残る", async () => {
    await exhaustRetries();
    expect(mockedGet).toHaveBeenCalledTimes(4);

    mockedGet.mockResolvedValue({ user: { id: 7, username: "dreamer" } } as never);
    await act(async () => {
      captured.retryAuth();
    });
    await act(async () => {});

    expect(mockedGet).toHaveBeenCalledTimes(5);
    expect(captured.authStatus).toBe("authenticated");
    expect(captured.userId).toBe("7");
    expect(captured.authUnavailable).toBe(false);
    expect(captured.error).toBeNull();
    expect(localStorage.getItem(AUTH_HINT_KEY)).toBe("1");
  });

  it("retryAuth: まだ落ちていれば、また最大3回だけ再試行して止まる", async () => {
    await exhaustRetries();

    await act(async () => {
      captured.retryAuth();
    });
    await act(async () => {});
    expect(captured.authUnavailable).toBe(false);
    for (let i = 0; i < 3; i++) {
      await act(async () => {
        jest.advanceTimersByTime(6100);
      });
      await act(async () => {});
    }
    // 1回目の4回 + やり直しの4回
    expect(mockedGet).toHaveBeenCalledTimes(8);
    expect(captured.authUnavailable).toBe(true);
    expect(captured.authStatus).toBe("checking");
    expect(localStorage.getItem(AUTH_HINT_KEY)).toBe("1");

    await act(async () => {
      jest.advanceTimersByTime(60_000);
    });
    await act(async () => {});
    expect(mockedGet).toHaveBeenCalledTimes(8);
  });

  it("retryAuth を続けて呼んでも verify は1回だけ", async () => {
    await exhaustRetries();
    mockedGet.mockReturnValue(new Promise(() => {}) as never);

    await act(async () => {
      captured.retryAuth();
      captured.retryAuth();
      captured.retryAuth();
    });
    await act(async () => {});

    expect(mockedGet).toHaveBeenCalledTimes(5);
  });

  it("online イベントで1回だけやり直す", async () => {
    await exhaustRetries();
    mockedGet.mockResolvedValue({ user: { id: 7, username: "dreamer" } } as never);

    await act(async () => {
      window.dispatchEvent(new Event("online"));
      window.dispatchEvent(new Event("online"));
    });
    await act(async () => {});

    expect(mockedGet).toHaveBeenCalledTimes(5);
    expect(captured.authStatus).toBe("authenticated");
  });

  it("タブに戻ったとき（visibilitychange → visible）に1回だけやり直す", async () => {
    await exhaustRetries();
    mockedGet.mockResolvedValue({ user: { id: 7, username: "dreamer" } } as never);

    await act(async () => {
      document.dispatchEvent(new Event("visibilitychange"));
    });
    await act(async () => {});

    expect(mockedGet).toHaveBeenCalledTimes(5);
    expect(captured.authStatus).toBe("authenticated");
  });
});

describe("上限に達していないときの retryAuth・自動再開", () => {
  it("ログイン済みなら retryAuth も online も verify を増やさない", async () => {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockResolvedValue({ user: { id: 7, username: "dreamer" } } as never);
    renderWithProvider();
    await waitFor(() => expect(captured.authStatus).toBe("authenticated"));
    expect(mockedGet).toHaveBeenCalledTimes(1);

    await act(async () => {
      captured.retryAuth();
      window.dispatchEvent(new Event("online"));
      document.dispatchEvent(new Event("visibilitychange"));
    });
    await act(async () => {});

    expect(mockedGet).toHaveBeenCalledTimes(1);
  });

  it("未ログイン（手がかりなし・公開ページ）なら verify を呼ばない", async () => {
    mockedUsePathname.mockReturnValue("/trial");
    renderWithProvider();
    await act(async () => {
      captured.retryAuth();
      window.dispatchEvent(new Event("online"));
    });
    expect(mockedGet).not.toHaveBeenCalled();
    expect(captured.authStatus).toBe("unauthenticated");
  });
});

// ---------------------------------------------------------------------------
// 4. 明示的な logout() → 従来通り authHint を消す
// ---------------------------------------------------------------------------

describe("logout()", () => {
  it("authHint を消す", async () => {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockResolvedValue({ user: { id: 1, email: "a@b.com" } } as never);
    mockedPost.mockResolvedValue(null as never);

    renderWithProvider();

    await waitFor(() => {
      expect(captured.authStatus).toBe("authenticated");
    });

    await act(async () => {
      await captured.logout();
    });

    expect(localStorage.getItem(AUTH_HINT_KEY)).toBeNull();
  });

  it("authStatus が unauthenticated になる", async () => {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockResolvedValue({ user: { id: 1, email: "a@b.com" } } as never);
    mockedPost.mockResolvedValue(null as never);

    renderWithProvider();

    await waitFor(() => {
      expect(captured.authStatus).toBe("authenticated");
    });

    await act(async () => {
      await captured.logout();
    });

    expect(captured.authStatus).toBe("unauthenticated");
  });

  it("user と userId が null になる", async () => {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockResolvedValue({ user: { id: 1, email: "a@b.com" } } as never);
    mockedPost.mockResolvedValue(null as never);

    renderWithProvider();

    await waitFor(() => {
      expect(captured.authStatus).toBe("authenticated");
    });

    await act(async () => {
      await captured.logout();
    });

    expect(captured.user).toBeNull();
    expect(captured.userId).toBeNull();
  });
});

// ---------------------------------------------------------------------------
// 5. deleteUser() — アカウント削除
// ---------------------------------------------------------------------------

describe("deleteUser()", () => {
  async function renderAuthenticated() {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedGet.mockResolvedValue({ user: { id: 1, email: "a@b.com" } } as never);

    renderWithProvider();

    await waitFor(() => {
      expect(captured.authStatus).toBe("authenticated");
    });
  }

  it("API削除が失敗したら例外を再throwする", async () => {
    await renderAuthenticated();
    mockedDelete.mockRejectedValue(makeApiError(500));

    await act(async () => {
      await expect(captured.deleteUser()).rejects.toThrow();
    });
  });

  it("API削除が失敗したら認証状態を維持し logout API を呼ばない", async () => {
    await renderAuthenticated();
    mockedDelete.mockRejectedValue(makeApiError(500));

    await act(async () => {
      await captured.deleteUser().catch(() => {});
    });

    expect(captured.authStatus).toBe("authenticated");
    expect(localStorage.getItem(AUTH_HINT_KEY)).toBe("1");
    expect(mockedPost).not.toHaveBeenCalledWith("/auth/logout");
  });

  it("削除成功時は logout API を呼ばずローカル認証状態をクリアする", async () => {
    await renderAuthenticated();
    mockedDelete.mockResolvedValue(null as never);

    await act(async () => {
      await captured.deleteUser();
    });

    // バックエンドの destroy が Cookie を破棄済みのため /auth/logout は呼ばない
    expect(mockedPost).not.toHaveBeenCalledWith("/auth/logout");
    expect(captured.authStatus).toBe("unauthenticated");
    expect(captured.user).toBeNull();
    expect(captured.userId).toBeNull();
    expect(localStorage.getItem(AUTH_HINT_KEY)).toBeNull();
  });

  it("userId が無い場合は例外を投げ、削除APIを呼ばない", async () => {
    mockedGet.mockRejectedValue(makeApiError(401));

    renderWithProvider();

    await waitFor(() => {
      expect(captured.authStatus).toBe("unauthenticated");
    });

    await act(async () => {
      await expect(captured.deleteUser()).rejects.toThrow();
    });
    expect(mockedDelete).not.toHaveBeenCalled();
  });
});

// ---------------------------------------------------------------------------
// 7. ログイン済みで画面を移動したとき（裏で確認する）
// ---------------------------------------------------------------------------

describe("ログイン済みでの画面移動", () => {
  const statusHistory: string[] = [];
  const userHistory: unknown[] = [];

  function HistoryReader() {
    const ctx = useAuth();
    statusHistory.push(ctx.authStatus);
    userHistory.push(ctx.user);
    captured.authStatus = ctx.authStatus;
    captured.user = ctx.user;
    captured.error = ctx.error;
    captured.authUnavailable = ctx.authUnavailable;
    return null;
  }

  function renderWithHistory() {
    return render(
      <AuthProvider>
        <HistoryReader />
      </AuthProvider>
    );
  }

  async function renderLoggedInAtHome() {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedUsePathname.mockReturnValue("/home");
    mockedGet.mockResolvedValueOnce({
      user: { id: 1, username: "yume", trial_analysis_count: 0 },
    } as never);
    const utils = renderWithHistory();
    await waitFor(() => {
      expect(captured.authStatus).toBe("authenticated");
    });
    statusHistory.length = 0;
    userHistory.length = 0;
    return utils;
  }

  function navigateTo(
    utils: ReturnType<typeof render>,
    pathname: string
  ) {
    mockedUsePathname.mockReturnValue(pathname);
    utils.rerender(
      <AuthProvider>
        <HistoryReader />
      </AuthProvider>
    );
  }

  beforeEach(() => {
    statusHistory.length = 0;
    userHistory.length = 0;
  });

  it("verify は行うが、authStatus を checking に戻さない", async () => {
    const utils = await renderLoggedInAtHome();
    mockedGet.mockResolvedValueOnce({
      user: { id: 1, username: "yume", trial_analysis_count: 0 },
    } as never);

    navigateTo(utils, "/dream/new");

    await waitFor(() => {
      expect(mockedGet).toHaveBeenCalledTimes(2);
    });
    await act(async () => {});
    expect(statusHistory).not.toContain("checking");
    expect(captured.authStatus).toBe("authenticated");
  });

  it("中身が同じ user なら同じオブジェクトを使い続ける", async () => {
    const utils = await renderLoggedInAtHome();
    const before = captured.user;
    mockedGet.mockResolvedValueOnce({
      user: { id: 1, username: "yume", trial_analysis_count: 0 },
    } as never);

    navigateTo(utils, "/forest");

    await waitFor(() => {
      expect(mockedGet).toHaveBeenCalledTimes(2);
    });
    await act(async () => {});
    expect(captured.user).toBe(before);
  });

  it("中身が変わっていれば user を新しくする（残り回数などを反映する）", async () => {
    const utils = await renderLoggedInAtHome();
    mockedGet.mockResolvedValueOnce({
      user: { id: 1, username: "yume", trial_analysis_count: 1 },
    } as never);

    navigateTo(utils, "/insights");

    await waitFor(() => {
      expect(captured.user).toEqual({
        id: "1",
        username: "yume",
        trial_analysis_count: 1,
      });
    });
    expect(captured.authStatus).toBe("authenticated");
  });

  it("裏の確認で 401 なら unauthenticated にして authHint を消す", async () => {
    const utils = await renderLoggedInAtHome();
    mockedGet.mockRejectedValueOnce(makeApiError(401));

    navigateTo(utils, "/settings");

    await waitFor(() => {
      expect(captured.authStatus).toBe("unauthenticated");
    });
    expect(captured.user).toBeNull();
    expect(localStorage.getItem(AUTH_HINT_KEY)).toBeNull();
    expect(statusHistory).not.toContain("checking");
  });

  it("裏の確認が一時障害なら、ログイン済みのままでリトライも案内も出さない", async () => {
    const utils = await renderLoggedInAtHome();
    jest.useFakeTimers();
    try {
      mockedGet.mockRejectedValueOnce(makeApiError(503));

      navigateTo(utils, "/forest");
      await act(async () => {});

      expect(mockedGet).toHaveBeenCalledTimes(2);
      expect(captured.authStatus).toBe("authenticated");
      expect(captured.error).toBeNull();
      expect(captured.authUnavailable).toBe(false);
      expect(localStorage.getItem(AUTH_HINT_KEY)).toBe("1");

      await act(async () => {
        jest.advanceTimersByTime(7000);
      });
      expect(mockedGet).toHaveBeenCalledTimes(2);
    } finally {
      act(() => {
        jest.runAllTimers();
      });
      jest.useRealTimers();
    }
  });

  it("未ログインの状態から開いたときは、従来どおり checking から始める", async () => {
    localStorage.setItem(AUTH_HINT_KEY, "1");
    mockedUsePathname.mockReturnValue("/home");
    mockedGet.mockResolvedValueOnce({ user: { id: 2 } } as never);

    renderWithHistory();

    await waitFor(() => {
      expect(captured.authStatus).toBe("authenticated");
    });
    expect(statusHistory[0]).toBe("checking");
  });
});
