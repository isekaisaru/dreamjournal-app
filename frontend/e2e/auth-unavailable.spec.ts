import { test, expect, type Page } from "@playwright/test";

// 既存セッションの人（localStorage に手がかりがある人）が、バックエンドの一時障害
// （Render の起動待ち・502/503/504）に当たったときの回帰テスト。
// 以前は認証確認が4回失敗すると「確認中」のまま止まり、/trial のボタンが押せないまま、
// やり直す手段もなかった。

const TRIAL_USER = {
  id: 42,
  email: "trial_42@example.com",
  username: "trial_42",
  trial_user: true,
  premium: false,
};

async function setAuthHint(page: Page) {
  await page.addInitScript(() => {
    window.localStorage.setItem("dreamjournal_auth_hint", "1");
  });
}

async function countRequests(page: Page, pattern: string) {
  const counter = { count: 0 };
  await page.route(pattern, async (route) => {
    counter.count += 1;
    await route.fulfill({
      status: 201,
      contentType: "application/json",
      body: JSON.stringify({ user: { id: 99, username: "trial_99" } }),
    });
  });
  return counter;
}

test.describe("認証確認の一時障害（既存セッション）", () => {
  test("上限に達したら案内と「もう一度試す」を出し、復旧後に押すと再開する（新しい体験アカウントは作らない）", async ({
    page,
  }) => {
    // 6秒 × 3回の再試行を待つため長めにする
    test.setTimeout(90_000);
    await setAuthHint(page);

    let backendUp = false;
    let verifyCalls = 0;
    await page.route("**/auth/verify", async (route) => {
      verifyCalls += 1;
      if (!backendUp) {
        await route.fulfill({ status: 503, body: "Service Unavailable" });
        return;
      }
      await route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({ authenticated: true, user: TRIAL_USER }),
      });
    });
    await page.route("**/dreams", async (route) => {
      if (route.request().method() !== "GET") {
        await route.fallback();
        return;
      }
      await route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify([]),
      });
    });
    const trialLogin = await countRequests(page, "**/auth/trial_login");

    await page.goto("/trial");
    await page.locator("#description").fill("ゆめの内容");

    // 確認中は保存ボタンを押せない（セッションを守るため）
    const saveButton = page.getByRole("button", { name: "記録だけする（分析なし）" });
    await expect(saveButton).toBeDisabled();

    // 1回 + 再試行3回が失敗すると、案内が出る
    const notice = page.getByRole("alert").filter({ hasText: "サーバーに つながりませんでした" });
    await expect(notice).toBeVisible({ timeout: 45_000 });
    await expect(notice).toContainText("記録した夢も 消えていません");
    // 開発サーバーの Strict Mode で初回が二重に走ることがあるため、
    // 回数は「1回 + 再試行3回」以上・その後は増えない、で確かめる
    const callsAtLimit = verifyCalls;
    expect(callsAtLimit).toBeGreaterThanOrEqual(4);
    // 上限のあとは勝手に問い合わせ続けない
    await page.waitForTimeout(7_000);
    expect(verifyCalls).toBe(callsAtLimit);
    await expect(saveButton).toBeDisabled();

    // バックエンドが戻ったので「もう一度試す」
    backendUp = true;
    await notice.getByRole("button", { name: "もう一度試す" }).click();

    await expect(notice).toBeHidden();
    await expect(saveButton).toBeEnabled();
    expect(verifyCalls).toBe(callsAtLimit + 1);
    expect(trialLogin.count).toBe(0);
  });

  test("access token 切れで refresh が 503 のとき、/trial は新しい体験アカウントを作らない", async ({
    page,
  }) => {
    await page.route("**/auth/verify", async (route) => {
      await route.fulfill({
        status: 401,
        contentType: "application/json",
        body: JSON.stringify({ error: "Unauthorized" }),
      });
    });
    await page.route("**/auth/refresh", async (route) => {
      await route.fulfill({ status: 503, body: "Service Unavailable" });
    });
    const trialLogin = await countRequests(page, "**/auth/trial_login");
    let createDreamCalls = 0;
    await page.route("**/dreams", async (route) => {
      if (route.request().method() === "POST") createDreamCalls += 1;
      await route.fulfill({
        status: 201,
        contentType: "application/json",
        body: JSON.stringify({ id: 1 }),
      });
    });

    await page.goto("/trial");
    await page.locator("#description").fill("ゆめの内容");
    await page.getByRole("button", { name: "記録だけする（分析なし）" }).click();

    await expect(
      page.getByText("ログインじょうたいの かくにんに しっぱい したよ。もういちど ためしてね。")
    ).toBeVisible();
    expect(trialLogin.count).toBe(0);
    expect(createDreamCalls).toBe(0);
  });
});
