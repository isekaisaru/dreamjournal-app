import fs from "node:fs";
import path from "node:path";
import { AUTH_VERIFY_PATH_PREFIXES } from "@/context/AuthContext";
import { PROTECTED_PAGE_PREFIXES } from "@/lib/protectedRoutes";
import { NON_INDEXABLE_PATH_PREFIXES } from "@/lib/site";

describe("認証ゲート登録: /room", () => {
  it("AuthContext.AUTH_VERIFY_PATH_PREFIXES に /room が含まれる", () => {
    expect(AUTH_VERIFY_PATH_PREFIXES).toContain("/room");
  });

  it("lib/protectedRoutes.PROTECTED_PAGE_PREFIXES に /room が含まれる", () => {
    expect(PROTECTED_PAGE_PREFIXES).toContain("/room");
  });

  it("lib/site.NON_INDEXABLE_PATH_PREFIXES に /room が含まれる", () => {
    expect(NON_INDEXABLE_PATH_PREFIXES).toContain("/room");
  });

  it("proxy.ts の config.matcher に /room/:path* が含まれる", () => {
    const proxySource = fs.readFileSync(
      path.join(process.cwd(), "proxy.ts"),
      "utf8"
    );
    const matcherSource = proxySource.match(/matcher:\s*\[([\s\S]*?)\]/)?.[1];

    expect(matcherSource).toBeDefined();
    expect(matcherSource).toContain('"/room/:path*"');
  });
});

describe("認証ゲート登録: /profiles", () => {
  it("AuthContext と protectedRoutes の両方で認証確認対象にする", () => {
    expect(AUTH_VERIFY_PATH_PREFIXES).toContain("/profiles");
    expect(PROTECTED_PAGE_PREFIXES).toContain("/profiles");
  });

  it("proxy.ts の config.matcher に /profiles/:path* が含まれる", () => {
    const proxySource = fs.readFileSync(path.join(process.cwd(), "proxy.ts"), "utf8");
    const matcherSource = proxySource.match(/matcher:\s*\[([\s\S]*?)\]/)?.[1];

    expect(matcherSource).toBeDefined();
    expect(matcherSource).toContain('"/profiles/:path*"');
  });
});

describe("認証確認の対象: /trial", () => {
  // 体験中の人が再読み込みしたとき、最初の描画を「確認中」から始めるため。
  // 外すと、保存済みの夢が画面に出なくなる（e2e/trial-flow.spec.ts の回帰テスト）。
  it("AuthContext.AUTH_VERIFY_PATH_PREFIXES に /trial が含まれる", () => {
    expect(AUTH_VERIFY_PATH_PREFIXES).toContain("/trial");
  });

  it("/trial は公開ページのままで、保護ページにも検索除外にも入れない", () => {
    expect(PROTECTED_PAGE_PREFIXES).not.toContain("/trial");
    expect(NON_INDEXABLE_PATH_PREFIXES).not.toContain("/trial");
  });
});
