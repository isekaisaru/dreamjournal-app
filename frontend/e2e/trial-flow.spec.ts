import { test, expect } from "@playwright/test";

const MOCK_ANALYSIS = {
  analysis: "空を飛ぶ夢は、自由への願望や解放感を象徴しています。",
  emotion_tags: ["自由", "希望"],
};

test.describe("トライアルページ：お試し体験フロー", () => {
  test.beforeEach(async ({ page }) => {
    // 未認証状態をモック
    await page.route("**/auth/verify", async (route) => {
      await route.fulfill({
        status: 401,
        contentType: "application/json",
        body: JSON.stringify({ error: "Unauthorized" }),
      });
    });

    // apiFetch は /auth/verify の 401 時に refresh を試す。
    // トライアルE2Eでは未認証状態を維持したいので、refresh も明示的に 401 で返す。
    await page.route("**/auth/refresh", async (route) => {
      await route.fulfill({
        status: 401,
        contentType: "application/json",
        body: JSON.stringify({ error: "Unauthorized" }),
      });
    });

    // 「記録だけする」も保存前にトライアルセッションを確保するようになったため、
    // AI分析を使わないテストでも trial_login が必要になった。
    // 個別テストで上書きしたい場合は、テスト内で後から route を登録すればよい。
    await page.route("**/auth/trial_login", async (route) => {
      await route.fulfill({
        status: 201,
        contentType: "application/json",
        body: JSON.stringify({
          user: { id: 99, email: "trial_test@example.com", username: "trial_99" },
        }),
      });
    });

    // 体験版の夢もDBへ保存するようになったため、保存APIをモックする。
    // ここを外すと保存が失敗し、夢が一覧に追加されない（＝仕様どおりの挙動）ので、
    // 分析結果の表示を確認するテストが落ちる。
    await page.route("**/dreams", async (route) => {
      if (route.request().method() !== "POST") {
        await route.fallback();
        return;
      }
      await route.fulfill({
        status: 201,
        contentType: "application/json",
        body: JSON.stringify({ id: 1 }),
      });
    });

    // 分析結果は保存済みの夢へ後から紐づける（PATCH /dreams/:id）。
    // 失敗しても画面表示は続く実装だが、実ネットワークへ出さないようモックする。
    // preview_analysis も **/dreams/* に一致するため、PATCH以外は次のhandlerへ渡す。
    await page.route("**/dreams/*", async (route) => {
      if (!["PATCH", "PUT"].includes(route.request().method())) {
        await route.fallback();
        return;
      }
      await route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({ id: 1 }),
      });
    });
  });

  test("ページが表示され残りAI分析回数バッジが初期3回を示す", async ({
    page,
  }) => {
    await page.goto("/trial");

    await expect(page.getByRole("heading", { name: "YumeTree を体験する" })).toBeVisible();
    // バッジに「残りAI分析: 3回」が表示されることを確認（下部CTAの「3回」と区別するためfilterを使う）
    await expect(
      page.locator("span").filter({ hasText: /残りAI分析:/ })
    ).toContainText("3回");
  });

  test("説明なしではAIボタンが無効になる", async ({ page }) => {
    await page.goto("/trial");

    await expect(
      page.getByRole("button", { name: "AIにきいてみる" })
    ).toBeDisabled();
  });

  test("AI分析が成功すると夢リストに追加され残り回数が減る", async ({
    page,
  }) => {
    // トライアルログインをモック
    await page.route("**/auth/trial_login", async (route) => {
      await route.fulfill({
        status: 201,
        contentType: "application/json",
        body: JSON.stringify({
          user: { id: 99, email: "trial_test@example.com", username: "trial_99" },
        }),
      });
    });

    // AI分析をモック
    await page.route("**/dreams/preview_analysis", async (route) => {
      await route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify(MOCK_ANALYSIS),
      });
    });

    await page.goto("/trial");

    await page.locator("#title").fill("空を飛ぶ夢");
    await page.locator("#description").fill("大空を自由に飛んでいた。");

    await page.getByRole("button", { name: "AIにきいてみる" }).click();

    // 分析結果が表示される
    await expect(page.getByText("モルペウスの分析")).toBeVisible();
    await expect(
      page.getByText("空を飛ぶ夢は、自由への願望や解放感を象徴しています。")
    ).toBeVisible();
    await expect(page.getByText("自由", { exact: true })).toBeVisible();

    // 夢リストが1件になる
    await expect(page.getByText("記録した夢 (1/7)")).toBeVisible();

    // 残り回数が2回になる
    await expect(page.getByText("2回")).toBeVisible();
  });

  test("分析3回後にアップグレードカードが表示される", async ({ page }) => {
    await page.route("**/auth/trial_login", async (route) => {
      await route.fulfill({
        status: 201,
        contentType: "application/json",
        body: JSON.stringify({
          user: { id: 99, email: "trial_test@example.com", username: "trial_99" },
        }),
      });
    });

    let analysisCallCount = 0;
    await page.route("**/dreams/preview_analysis", async (route) => {
      analysisCallCount++;
      if (analysisCallCount > 3) {
        // バックエンドが上限エラーを返す
        await route.fulfill({
          status: 403,
          contentType: "application/json",
          body: JSON.stringify({ error: "分析上限に達しました" }),
        });
      } else {
        await route.fulfill({
          status: 200,
          contentType: "application/json",
          body: JSON.stringify(MOCK_ANALYSIS),
        });
      }
    });

    await page.goto("/trial");

    // 3回分析を実行する
    for (let i = 1; i <= 3; i++) {
      await page.locator("#description").fill(`ゆめ ${i} の内容`);
      await page.getByRole("button", { name: "AIにきいてみる" }).click();
      await expect(page.getByText(`記録した夢 (${i}/7)`)).toBeVisible();
    }

    // 4回目でバックエンドが上限エラーを返す
    await page.locator("#description").fill("4回目のゆめ");
    await page.getByRole("button", { name: "AIにきいてみる" }).click();

    // アップグレードカードが表示される
    await expect(
      page.getByText("体験版のAI分析を使い切りました")
    ).toBeVisible();
    await expect(
      page.getByRole("link", { name: /YumeTreeに登録する/ })
    ).toBeVisible();
  });

  test("アップグレードカードの登録リンクが /register に遷移する", async ({
    page,
  }) => {
    await page.route("**/auth/trial_login", async (route) => {
      await route.fulfill({
        status: 201,
        contentType: "application/json",
        body: JSON.stringify({
          user: { id: 99, email: "trial_test@example.com", username: "trial_99" },
        }),
      });
    });

    await page.route("**/dreams/preview_analysis", async (route) => {
      await route.fulfill({
        status: 403,
        contentType: "application/json",
        body: JSON.stringify({ error: "分析上限に達しました" }),
      });
    });

    await page.goto("/trial");

    await page.locator("#description").fill("ゆめの内容");
    await page.getByRole("button", { name: "AIにきいてみる" }).click();

    const registerLink = page.getByRole("link", { name: /YumeTreeに登録する/ });
    await expect(registerLink).toBeVisible();
    await expect(registerLink).toHaveAttribute("href", "/register");
  });

  test("下部の登録CTAボタンが /register に遷移する", async ({ page }) => {
    await page.goto("/trial");

    const ctaLink = page.getByRole("link", { name: "YumeTreeに登録する" });
    await expect(ctaLink).toBeVisible();
    await expect(ctaLink).toHaveAttribute("href", "/register");
  });

  test("分析上限到達時に下部CTAが非表示になりアップグレードカードのみ表示される", async ({
    page,
  }) => {
    await page.route("**/auth/trial_login", async (route) => {
      await route.fulfill({
        status: 201,
        contentType: "application/json",
        body: JSON.stringify({
          user: { id: 99, email: "trial_test@example.com", username: "trial_99" },
        }),
      });
    });

    await page.route("**/dreams/preview_analysis", async (route) => {
      await route.fulfill({
        status: 403,
        contentType: "application/json",
        body: JSON.stringify({ error: "分析上限に達しました" }),
      });
    });

    await page.goto("/trial");

    await page.locator("#description").fill("ゆめの内容");
    await page.getByRole("button", { name: "AIにきいてみる" }).click();

    // アップグレードカードが表示される
    await expect(
      page.getByText("体験版のAI分析を使い切りました")
    ).toBeVisible();

    // 下部CTA（「体験版のAI分析は〜」の注意書きを含むセクション）が非表示になる
    // アップグレードカードにも同名リンクがあるためリンクテキストではなくセクション固有テキストで判定する
    await expect(
      page.getByText(/体験版のAI分析は/)
    ).not.toBeVisible();
  });

  test("分析なしで記録だけできる", async ({ page }) => {
    await page.goto("/trial");

    await page.locator("#title").fill("タイトルだけ");
    await page.locator("#description").fill("内容を書いた");

    await page.getByRole("button", { name: "記録だけする（分析なし）" }).click();

    await expect(page.getByText("記録した夢 (1/7)")).toBeVisible();
    await expect(page.getByText("タイトルだけ")).toBeVisible();
    // AI分析結果は表示されない
    await expect(page.getByText("モルペウスの分析")).not.toBeVisible();
  });
});

// 本番QA（2026-12-02）で見つかった不具合の回帰テスト。
// 「記録だけする」で保存した夢が、同じブラウザで再読み込みすると画面から消えていた
// （サーバーには残っていた）。/trial は認証確認の対象パスではないので、最初の描画で
// authStatus が "unauthenticated" から始まる。ページがそれを見て
// 「未ログインなので既存の夢は読まない」と確定してしまっていたのが原因。
// 上の describe とは違い、ここでは「trial_login のあとはログイン済み」という
// サーバーの状態を、route のモックの中で持たせる。
test.describe("トライアルページ：再読み込み後も保存した夢が残る", () => {
  type MockDream = {
    id: number;
    title: string;
    content: string;
    created_at: string;
    analysis_json: null;
    analysis_status: null;
    emotions: never[];
  };

  const TRIAL_USER = {
    id: 99,
    email: "trial_test@example.com",
    username: "trial_99",
    trial_user: true,
    premium: false,
  };

  const setupStatefulTrialMocks = async (
    page: import("@playwright/test").Page,
    options: {
      verifyDelayMs?: number;
      sessionExpired?: boolean;
      verifyStatus?: number;
      loggedIn?: boolean;
      dreams?: MockDream[];
    } = {}
  ) => {
    const state = {
      loggedIn: options.loggedIn ?? false,
      dreams: options.dreams ?? ([] as MockDream[]),
      verifyCalls: 0,
      refreshCalls: 0,
      trialLoginCalls: 0,
      dreamListCalls: 0,
    };

    await page.route("**/auth/verify", async (route) => {
      state.verifyCalls += 1;
      if (options.verifyDelayMs) {
        await new Promise((r) => setTimeout(r, options.verifyDelayMs));
      }
      if (options.verifyStatus) {
        await route.fulfill({
          status: options.verifyStatus,
          contentType: "application/json",
          body: JSON.stringify({ error: "Service Unavailable" }),
        });
        return;
      }
      if (state.loggedIn && !options.sessionExpired) {
        await route.fulfill({
          status: 200,
          contentType: "application/json",
          body: JSON.stringify({ authenticated: true, user: TRIAL_USER }),
        });
        return;
      }
      await route.fulfill({
        status: 401,
        contentType: "application/json",
        body: JSON.stringify({ error: "Unauthorized" }),
      });
    });

    await page.route("**/auth/refresh", async (route) => {
      state.refreshCalls += 1;
      await route.fulfill({
        status: 401,
        contentType: "application/json",
        body: JSON.stringify({ error: "Unauthorized" }),
      });
    });

    await page.route("**/auth/trial_login", async (route) => {
      state.trialLoginCalls += 1;
      state.loggedIn = true;
      await route.fulfill({
        status: 201,
        contentType: "application/json",
        body: JSON.stringify({ user: TRIAL_USER }),
      });
    });

    await page.route("**/dreams", async (route) => {
      const method = route.request().method();
      if (method === "GET") {
        state.dreamListCalls += 1;
        await route.fulfill({
          status: 200,
          contentType: "application/json",
          body: JSON.stringify(state.loggedIn ? state.dreams : []),
        });
        return;
      }
      if (method === "POST") {
        const body = route.request().postDataJSON() as {
          dream: { title: string; content: string };
        };
        const dream: MockDream = {
          id: state.dreams.length + 1,
          title: body.dream.title,
          content: body.dream.content,
          created_at: new Date().toISOString(),
          analysis_json: null,
          analysis_status: null,
          emotions: [],
        };
        state.dreams.push(dream);
        await route.fulfill({
          status: 201,
          contentType: "application/json",
          body: JSON.stringify(dream),
        });
        return;
      }
      await route.fallback();
    });

    return state;
  };

  const saveOneDream = async (page: import("@playwright/test").Page) => {
    await page.goto("/trial");
    await page.locator("#title").fill("再読み込みテストの夢");
    await page.locator("#description").fill("青い雲の上を歩いた。");
    await page.getByRole("button", { name: "記録だけする（分析なし）" }).click();
    await expect(page.getByText("記録した夢 (1/7)")).toBeVisible();
  };

  test("保存して再読み込みしても、夢が表示され続ける", async ({ page }) => {
    await setupStatefulTrialMocks(page);
    await saveOneDream(page);

    await page.reload();

    await expect(page.getByText("記録した夢 (1/7)")).toBeVisible();
    await expect(page.getByText("再読み込みテストの夢")).toBeVisible();
    await expect(page.getByText("まだ記録がありません")).not.toBeVisible();
  });

  test("認証の確認に時間がかかっても、確認後に夢が表示される", async ({
    page,
  }) => {
    await setupStatefulTrialMocks(page, { verifyDelayMs: 1500 });
    await saveOneDream(page);

    await page.reload();

    await expect(page.getByText("記録した夢 (1/7)")).toBeVisible({
      timeout: 10_000,
    });
    await expect(page.getByText("再読み込みテストの夢")).toBeVisible();
  });

  test("Cookie が切れていたら、0件の新規状態に戻り、ボタンも使える", async ({
    page,
  }) => {
    // ログインの手がかり（localStorage）だけ残っていて、Cookie は失効している状態
    await page.addInitScript(() => {
      window.localStorage.setItem("dreamjournal_auth_hint", "1");
    });
    const state = await setupStatefulTrialMocks(page, { sessionExpired: true });

    await page.goto("/trial");

    await expect(page.getByText("記録した夢 (0/7)")).toBeVisible();
    // ボタンは「夢の内容」が空だと押せない仕様なので、入力してから確かめる
    await page.locator("#description").fill("ボタンが押せるかの確認");
    await expect(
      page.getByRole("button", { name: "記録だけする（分析なし）" })
    ).toBeEnabled();
    // 未ログインと分かったあとは、夢の一覧を取りに行かない
    expect(state.dreamListCalls).toBe(0);
  });

  test("初めての訪問では、認証の確認も夢の一覧も取りに行かない", async ({
    page,
  }) => {
    const state = await setupStatefulTrialMocks(page);

    await page.goto("/trial");

    await expect(page.getByText("記録した夢 (0/7)")).toBeVisible();
    // ボタンは「夢の内容」が空だと押せない仕様なので、入力してから確かめる
    await page.locator("#description").fill("ボタンが押せるかの確認");
    await expect(
      page.getByRole("button", { name: "記録だけする（分析なし）" })
    ).toBeEnabled();
    // 初回訪問で verify / refresh を増やさない（PR #645 の Codex P1）
    expect(state.verifyCalls).toBe(0);
    expect(state.refreshCalls).toBe(0);
    expect(state.dreamListCalls).toBe(0);
  });

  test("backend が 503 を返していても、初めての訪問者はボタンを押せる", async ({
    page,
  }) => {
    const state = await setupStatefulTrialMocks(page, { verifyStatus: 503 });

    await page.goto("/trial");
    await page.locator("#description").fill("起動待ちのあいだの夢");

    const saveButton = page.getByRole("button", {
      name: "記録だけする（分析なし）",
    });
    await expect(saveButton).toBeEnabled();

    // 押すと verify が 503 になるので、保存はせずにエラー文を出す（黙って止まらない）
    await saveButton.click();
    await expect(
      page.getByText("ログインじょうたいの かくにんに しっぱい したよ。もういちど ためしてね。")
    ).toBeVisible();
    expect(state.trialLoginCalls).toBe(0);
    expect(state.dreams).toHaveLength(0);
  });

  test("ログインの手がかりが消えていても、Cookie が生きていれば既存の夢を引き継いで追加できる", async ({
    page,
  }) => {
    // localStorage の手がかりは無いが、Cookie のセッションは生きている状態
    const state = await setupStatefulTrialMocks(page, {
      loggedIn: true,
      dreams: [
        {
          id: 1,
          title: "前に保存した夢",
          content: "まえの夢",
          created_at: new Date().toISOString(),
          analysis_json: null,
          analysis_status: null,
          emotions: [],
        },
      ],
    });

    await page.goto("/trial");
    await expect(page.getByText("記録した夢 (0/7)")).toBeVisible();

    await page.locator("#title").fill("新しい夢");
    await page.locator("#description").fill("あたらしい夢");
    await page.getByRole("button", { name: "記録だけする（分析なし）" }).click();

    // 新しいトライアルは作らず、既存の夢のあとに新しい夢が足される
    await expect(page.getByText("記録した夢 (2/7)")).toBeVisible();
    await expect(page.getByText("前に保存した夢")).toBeVisible();
    await expect(page.getByText("新しい夢", { exact: true })).toBeVisible();
    expect(state.trialLoginCalls).toBe(0);
  });
});

// #645（再読み込みで保存済みの夢を読み込む）と #646（残りAI分析をサーバーの使用回数に合わせる）を
// 組み合わせたときの回帰テスト。どちらか一方だけが効いていても、このテストは通らない。
test.describe("トライアルページ：再読み込み後の夢の件数と残りAI分析回数", () => {
  const USED_TWICE_USER = {
    id: 98,
    email: "trial_used_twice@example.com",
    username: "trial_98",
    trial_user: true,
    premium: false,
    trial_analysis_count: 2,
  };
  const SAVED_DREAM = {
    id: 1,
    title: "前に保存した夢",
    content: "まえの夢",
    created_at: "2026-12-01T00:00:00.000Z",
    analysis_json: null,
    analysis_status: null,
    emotions: [],
  };

  const setupMocks = async (page: import("@playwright/test").Page) => {
    const dreams: (typeof SAVED_DREAM)[] = [SAVED_DREAM];
    const state = { trialLoginCalls: 0 };
    await page.route("**/auth/verify", (route) =>
      route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({ authenticated: true, user: USED_TWICE_USER }),
      })
    );
    await page.route("**/auth/refresh", (route) =>
      route.fulfill({ status: 401, contentType: "application/json", body: "{}" })
    );
    await page.route("**/auth/trial_login", async (route) => {
      state.trialLoginCalls += 1;
      await route.fulfill({ status: 500, contentType: "application/json", body: "{}" });
    });
    await page.route("**/dreams", async (route) => {
      if (route.request().method() === "GET") {
        await route.fulfill({
          status: 200,
          contentType: "application/json",
          body: JSON.stringify(dreams),
        });
        return;
      }
      if (route.request().method() === "POST") {
        const created = { ...SAVED_DREAM, id: dreams.length + 1, title: "新しい夢" };
        dreams.push(created);
        await route.fulfill({
          status: 201,
          contentType: "application/json",
          body: JSON.stringify(created),
        });
        return;
      }
      await route.fallback();
    });
    return state;
  };

  test("ログインの手がかりがある状態で再読み込みすると、既存の夢と残り回数がサーバーに合う", async ({
    page,
  }) => {
    await page.addInitScript(() =>
      window.localStorage.setItem("dreamjournal_auth_hint", "1")
    );
    const state = await setupMocks(page);

    await page.goto("/trial");

    await expect(page.getByText("記録した夢 (1/7)")).toBeVisible();
    await expect(page.getByText(/残りAI分析:\s*1回/)).toBeVisible();
    expect(state.trialLoginCalls).toBe(0);
  });

  test("手がかりが消えていても Cookie が生きていれば、記録したときに夢と残り回数を引き継ぐ", async ({
    page,
  }) => {
    const state = await setupMocks(page);

    await page.goto("/trial");
    // 最初は未ログインに見えるので、ページ内の数（0回使用）で表示される
    await expect(page.getByText(/残りAI分析:\s*3回/)).toBeVisible();

    await page.locator("#description").fill("つぎの夢");
    await page.getByRole("button", { name: "記録だけする（分析なし）" }).click();

    await expect(page.getByText("記録した夢 (2/7)")).toBeVisible();
    await expect(page.getByText(/残りAI分析:\s*1回/)).toBeVisible();
    expect(state.trialLoginCalls).toBe(0);
  });
});
