// 仮押さえフォーム（エージェント）：入力が消えない、モーダル、二重送信、
// 重なりの拒否、作成。

import { test, expect, pause, resume, table, writes } from "./support/fixtures.mjs";
import { AGENT_A, AGENT_B, SEEKER, TOMORROW, baseTables, hold, userOf } from "./support/data.mjs";

const agentScreen = `#/s/${SEEKER.id}/availability`;
const tomorrow = (page) => page.locator(`section.avail-day[data-date="${TOMORROW}"]`);
const form = (page) => page.locator("#hold-form-section");

async function openTomorrowForm(page, slotText = "15:00–19:00") {
  await tomorrow(page).locator("button.avail-slot", { hasText: slotText }).click();
  await expect(form(page)).toBeVisible();
}

test("入力中に同じ利用者のログイン通知が来ても、フォームと入力が残る", async ({ page, openApp, shot }) => {
  await openApp({ user: userOf(AGENT_A), hash: agentScreen });
  await openTomorrowForm(page);
  await page.locator("#hold-company").fill("会社A");
  await page.locator("#hold-memo").fill("一次面接の候補");
  await page.locator("#hold-start").fill("15:30");

  // supabase-js reports SIGNED_IN when the tab becomes visible again and
  // TOKEN_REFRESHED about once an hour, for the same user.
  await page.evaluate(() => {
    document.dispatchEvent(new Event("visibilitychange"));
    window.__fake.emitAuth("SIGNED_IN");
    window.__fake.emitAuth("TOKEN_REFRESHED");
  });
  await page.waitForTimeout(500);

  await expect(form(page)).toBeVisible();
  await expect(page.locator("#hold-company")).toHaveValue("会社A");
  await expect(page.locator("#hold-memo")).toHaveValue("一次面接の候補");
  await expect(page.locator("#hold-start")).toHaveValue("15:30");
  await shot("ログイン通知の後も残る入力");
});

test("（対照）別の利用者に変わったときは画面を組み直す", async ({ page, openApp }) => {
  // Shows that the auth events above do reach the app: a change of user
  // re-renders and closes the form.
  await openApp({ user: userOf(AGENT_A), hash: agentScreen });
  await openTomorrowForm(page);
  await page.locator("#hold-company").fill("会社A");
  await page.evaluate((user) => window.__fake.emitAuth("SIGNED_IN", user), userOf(AGENT_B));
  await expect(form(page)).toBeHidden();
  await expect(page.locator("#current-user")).toHaveText(AGENT_B.email);
});

test("フォームはモーダル：背景は押せず、Escで閉じる", async ({ page, openApp, shot }) => {
  await openApp({ user: userOf(AGENT_A), hash: agentScreen });
  const boardTab = page.locator("#tab-board");
  const box = await boardTab.boundingBox();
  await openTomorrowForm(page);
  await expect(page.locator("#hold-company")).toBeFocused();

  // A click where the 進捗ボード tab is lands on the backdrop.
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
  await expect(form(page)).toBeVisible();
  await expect(boardTab).toHaveAttribute("aria-selected", "false");
  await expect(page.locator("#availability-section")).toBeVisible();
  await shot("モーダルの仮押さえフォーム");

  // Opened with showModal(), so the page behind it is inert.
  const modal = await page.evaluate(() => document.querySelector("dialog:modal")?.id ?? null);
  expect(modal).toBe("hold-form-section");

  await page.keyboard.press("Escape");
  await expect(form(page)).toBeHidden();
});

test("保存を連打しても仮押さえは1件だけで、送信中は「送信中…」", async ({ page, openApp, shot }) => {
  await openApp({ user: userOf(AGENT_A), hash: agentScreen });
  await openTomorrowForm(page);
  await expect(page.locator("#hold-start")).toHaveValue("15:00");
  await expect(page.locator("#hold-end")).toHaveValue("16:00");
  await page.locator("#hold-company").fill("会社A");

  // Hold the database's answer so the form stays in its sending state for
  // as long as the checks below take.
  await pause(page);
  const submit = page.locator("#hold-form button[type=submit]");
  await submit.click();
  await expect(submit).toHaveText("送信中…");
  await expect(submit).toBeDisabled();
  await expect(page.locator("#hold-cancel")).toBeDisabled();
  await shot("送信中の仮押さえフォーム");
  // More submits while the first is running, and Esc (ignored while sending).
  await page.evaluate(() => {
    const f = document.getElementById("hold-form");
    f.requestSubmit();
    f.requestSubmit();
  });
  await page.keyboard.press("Escape");
  await expect(form(page)).toBeVisible();
  await expect(submit).toHaveText("送信中…");
  await resume(page);

  await expect(form(page)).toBeHidden();
  await expect(page.locator("#availability-message")).toHaveText("仮押さえしました（期限 1/14 14:07）。");
  const inserts = (await writes(page)).filter((w) => w.table === "holds" && w.action === "insert");
  expect(inserts).toHaveLength(1);
  const chip = tomorrow(page).locator(".hold-chip", { hasText: "会社A" });
  await expect(chip).toContainText("仮押さえ中 15:00–16:00 会社A（期限 1/14 14:07）");
  await expect(chip.getByRole("button", { name: "取消" })).toBeVisible();
  await shot("仮押さえの作成後");
});

test("ほかのエージェントの予定と重なる仮押さえは止まり、企業名は出ない", async ({ page, openApp, shot }) => {
  const other = hold({ id: "bbbbbbbb-0000-4000-8000-000000000021", agent_id: AGENT_B.id, start_time: "15:00:00", end_time: "16:00:00", company: "会社B" });
  await openApp({ user: userOf(AGENT_A), tables: baseTables({ holds: [other] }), hash: agentScreen });
  await expect(tomorrow(page).locator(".busy-chip")).toHaveText("予定あり 15:00–16:00");

  // Checked on screen before sending.
  await openTomorrowForm(page, "16:00–19:00");
  await page.locator("#hold-company").fill("会社A");
  await page.locator("#hold-start").fill("15:30");
  await page.locator("#hold-end").fill("16:30");
  await page.locator("#hold-form button[type=submit]").click();
  await expect(page.locator("#hold-form-error")).toHaveText("ほかの予定（15:00–16:00）と重なっています。");
  expect((await writes(page)).filter((w) => w.table === "holds")).toHaveLength(0);
  await expect(page.locator("body")).not.toContainText("会社B");
  await shot("重なりの拒否（画面側）");
});

test("開いている間に置かれた仮押さえと重なると、DB側で拒否されて最新の状態を出す", async ({ page, openApp, shot }) => {
  await openApp({ user: userOf(AGENT_A), hash: agentScreen });
  await openTomorrowForm(page);
  await page.locator("#hold-company").fill("会社A");

  // Another agent holds 15:30–16:30 while the form is open.
  await page.evaluate((row) => window.__fake.db.holds.push(row),
    hold({ id: "bbbbbbbb-0000-4000-8000-000000000022", agent_id: AGENT_B.id, start_time: "15:30:00", end_time: "16:30:00", company: "会社B" }));
  await page.locator("#hold-form button[type=submit]").click();

  await expect(page.locator("#hold-form-error")).toHaveText("ほかの予定と時間が重なっています。最新の状態を表示しました。");
  await expect(form(page)).toBeVisible();
  await expect(tomorrow(page).locator(".busy-chip")).toHaveText("予定あり 15:30–16:30");
  await expect(page.locator("body")).not.toContainText("会社B");
  const mine = (await table(page, "holds")).filter((h) => h.agent_id === AGENT_A.id);
  expect(mine).toHaveLength(0);
  await shot("重なりの拒否（DB側）");
});
