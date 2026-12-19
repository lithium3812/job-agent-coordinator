// 進捗ボード：エージェントの追加・編集、二重送信、求職者は閲覧のみ。

import { test, expect, pause, resume, writes } from "./support/fixtures.mjs";
import { AGENT_A, SEEKER, baseTables, record, userOf } from "./support/data.mjs";

const existing = record({ id: "cccccccc-0000-4000-8000-000000000041", company: "会社C", stage: "書類選考", status: "awaiting_result", memo: "書類提出済み" });
const tables = () => baseTables({ records: [existing] });
const row = (page, company) => page.locator("#records-body tr", { hasText: company });

test("エージェントは進捗を追加でき、連打しても1件だけ", async ({ page, openApp, shot }) => {
  await openApp({ user: userOf(AGENT_A), tables: tables(), hash: `#/s/${SEEKER.id}/board` });
  await expect(page.locator("#board-heading")).toHaveText("テスト求職者さんの選考進捗");
  await expect(row(page, "会社C")).toContainText("結果待ち");

  await page.locator("#record-company").fill("会社E");
  await page.locator("#record-role").fill("デザイナー");
  await page.locator("#record-stage").selectOption("一次面接");
  await expect(page.locator("#record-next-at-field")).toBeHidden();
  await page.locator('input[name="record-status"][value="scheduled"]').check();
  await expect(page.locator("#record-next-at-field")).toBeVisible();
  await page.locator("#record-next-at").fill("2027-01-20T10:00");
  await page.locator("#record-memo").fill("オンライン");
  await shot("進捗の追加フォーム");

  await pause(page);
  const submit = page.locator("#record-form button[type=submit]");
  await submit.click();
  await expect(submit).toHaveText("送信中…");
  await expect(submit).toBeDisabled();
  await page.evaluate(() => document.getElementById("record-form").requestSubmit());
  await resume(page);
  await expect(page.locator("#record-form-message")).toHaveText("保存しました。");

  const inserts = (await writes(page)).filter((w) => w.table === "progress_records" && w.action === "insert");
  expect(inserts).toHaveLength(1);
  expect(inserts[0].rows[0]).toMatchObject({
    company: "会社E", stage: "一次面接", status: "scheduled", next_at: "2027-01-20T10:00:00+09:00", seeker_id: SEEKER.id,
  });
  await expect(row(page, "会社E")).toContainText("一次面接 1/20（水）10:00〜");
  await expect(page.locator("#record-company")).toHaveValue("");
  await shot("進捗の追加後");
});

test("エージェントは既存の進捗を編集できる", async ({ page, openApp, shot }) => {
  await openApp({ user: userOf(AGENT_A), tables: tables(), hash: `#/s/${SEEKER.id}/board` });
  await row(page, "会社C").getByRole("button", { name: "編集" }).click();
  await expect(page.locator("#form-title")).toHaveText("編集");
  await expect(page.locator("#record-company")).toHaveValue("会社C");
  await expect(page.locator('input[name="record-status"][value="awaiting_result"]')).toBeChecked();

  // A terminal stage carries no status.
  await page.locator("#record-stage").selectOption("内定");
  await expect(page.locator("#record-status-field")).toBeHidden();
  await page.locator("#record-memo").fill("条件面談の連絡待ち");
  await page.locator("#record-form button[type=submit]").click();

  await expect(page.locator("#record-form-message")).toHaveText("保存しました。");
  await expect(row(page, "会社C")).toContainText("内定");
  await expect(row(page, "会社C")).toContainText("条件面談の連絡待ち");
  const updates = (await writes(page)).filter((w) => w.table === "progress_records" && w.action === "update");
  expect(updates).toHaveLength(1);
  expect(updates[0].rows[0]).toMatchObject({ id: existing.id, stage: "内定", status: null, next_at: null });
  await shot("進捗の編集後");
});

test("求職者の進捗ボードは閲覧のみ", async ({ page, openApp, shot }) => {
  await openApp({ user: userOf(SEEKER), tables: tables(), hash: "#/me/board" });
  await expect(page.locator("#board-heading")).toHaveText("あなたの選考進捗");
  await expect(row(page, "会社C")).toContainText("書類選考");
  await expect(page.locator("#record-form-card")).toBeHidden();
  await expect(page.getByRole("button", { name: "編集" })).toHaveCount(0);
  await shot("求職者の進捗ボード");
});

test("タブを切り替えてもページは再読み込みしない", async ({ page, openApp }) => {
  await openApp({ user: userOf(AGENT_A), tables: tables(), hash: `#/s/${SEEKER.id}/availability` });
  await page.evaluate(() => { window.__noReload = true; });
  await page.locator("#tab-board").click();
  await expect(page).toHaveURL(new RegExp(`#/s/${SEEKER.id}/board$`));
  await expect(page.locator("#board-section")).toBeVisible();
  await page.locator("#tab-availability").click();
  await expect(page.locator("#availability-section")).toBeVisible();
  expect(await page.evaluate(() => window.__noReload)).toBe(true);
});
