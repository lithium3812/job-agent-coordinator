// 履歴書類ボタン：置き場所、ないファイルは出さない。

import { test, expect } from "./support/fixtures.mjs";
import { AGENT_A, SEEKER, userOf } from "./support/data.mjs";

test("エージェントの画面では求職者名の横に出て、あるファイルだけ出す", async ({ page, openApp, shot }) => {
  await openApp({
    user: userOf(AGENT_A),
    hash: `#/s/${SEEKER.id}/availability`,
    docs: { "resume.pdf": true, "cv.pdf": false },
  });
  await expect(page.locator("#seeker-docs-button")).toBeVisible();
  await expect(page.locator("#docs-button")).toBeHidden();

  await page.locator("#seeker-docs-button").click();
  const dialog = page.locator("#docs-dialog");
  await expect(dialog).toBeVisible();
  await expect(page.locator("#docs-title")).toHaveText("テスト求職者さんの履歴書類");
  const links = page.locator("#docs-list a");
  await expect(links).toHaveCount(1);
  await expect(links.first()).toHaveText("履歴書（PDF）");
  await expect(links.first()).toHaveAttribute("download", "resume.pdf");
  await expect(links.first()).toHaveAttribute("href", /\/fixtures\/resume\.pdf\?t=\d+$/);
  await shot("履歴書類（エージェント）");

  await page.locator("#docs-close").click();
  await expect(dialog).toBeHidden();
});

test("求職者の画面では上部のバーに出て、どちらもなければその旨を出す", async ({ page, openApp, shot }) => {
  await openApp({
    user: userOf(SEEKER),
    hash: "#/me/availability",
    docs: { "resume.pdf": false, "cv.pdf": false },
  });
  await expect(page.locator("#docs-button")).toBeVisible();
  await expect(page.locator("#seeker-docs-button")).toBeHidden();

  await page.locator("#docs-button").click();
  await expect(page.locator("#docs-title")).toHaveText("あなたの履歴書類");
  await expect(page.locator("#docs-message")).toHaveText("履歴書類はまだ登録されていません。");
  await expect(page.locator("#docs-list a")).toHaveCount(0);
  await shot("履歴書類（求職者・未登録）");
});
