// 空き時間タブの表示：過ぎた枠、一部だけ重なる仮押さえ・予定あり、
// 空き時間外の仮押さえ、求職者一覧からの遷移。

import { test, expect } from "./support/fixtures.mjs";
import { AGENT_A, AGENT_B, DAY_AFTER, SEEKER, TODAY, TOMORROW, baseTables, hold, userOf } from "./support/data.mjs";

const day = (page, date) => page.locator(`section.avail-day[data-date="${date}"]`);

test("エージェント：求職者一覧から求職者の空き時間を開ける", async ({ page, openApp, shot }) => {
  await openApp({
    user: userOf(AGENT_A),
    tables: baseTables({ holds: [hold({ id: "aaaaaaaa-0000-4000-8000-000000000001" })] }),
    hash: "#/",
  });
  const row = page.locator(`a.seeker-row[data-seeker-id="${SEEKER.id}"]`);
  await expect(row).toContainText("テスト求職者さん");
  await expect(row).toContainText("仮押さえ中 1件");
  await shot("求職者一覧");

  await row.click();
  await expect(page).toHaveURL(new RegExp(`#/s/${SEEKER.id}/availability$`));
  await expect(page.locator("#availability-heading")).toHaveText("テスト求職者さんの空き時間");
  await expect(page.locator("#availability-updated")).toHaveText("最終更新：2027/01/12 12:29");
  await expect(day(page, TOMORROW)).toBeVisible();
});

test("過ぎた空き枠はグレーで押せず、今日の残りは押せる", async ({ page, openApp, shot }) => {
  await openApp({ user: userOf(AGENT_A), hash: `#/s/${SEEKER.id}/availability` });
  const today = day(page, TODAY);

  // 10:00–12:00 has passed (now 14:07 JST): a plain span, not a button.
  const past = today.locator(".avail-slot.is-past", { hasText: "10:00–12:00" });
  await expect(past).toBeVisible();
  await expect(past).toHaveAttribute("title", "過ぎた時間は仮押さえできません");
  await expect(today.locator("button.avail-slot", { hasText: "10:00–12:00" })).toHaveCount(0);

  // 13:00–18:00 is under way: clickable, and the default start is the next
  // 5-minute mark after now.
  await today.locator("button.avail-slot", { hasText: "13:00–18:00" }).click();
  await expect(page.locator("#hold-form-section")).toBeVisible();
  await expect(page.locator("#hold-start")).toHaveValue("14:10");
  await expect(page.locator("#hold-end")).toHaveValue("15:10");
  await shot("今日の空き枠と仮押さえフォーム");

  // A start at or before the current minute is stopped before saving.
  await page.locator("#hold-company").fill("会社A");
  await page.locator("#hold-start").fill("14:05");
  await page.locator("#hold-form button[type=submit]").click();
  await expect(page.locator("#hold-form-error")).toContainText("過ぎた時刻には仮押さえできません。");
});

test("一部だけ重なる仮押さえ・予定ありは、ラベル付きで1回だけ出る", async ({ page, openApp, shot }) => {
  const ownPartial = hold({ id: "aaaaaaaa-0000-4000-8000-000000000011", date: TOMORROW, start_time: "18:30:00", end_time: "19:30:00", company: "会社A" });
  const ownOutside = hold({ id: "aaaaaaaa-0000-4000-8000-000000000012", date: DAY_AFTER, start_time: "18:00:00", end_time: "19:00:00", company: "会社D" });
  // Another agent's hold across both of tomorrow's slots (10:00–12:00, 15:00–19:00).
  const otherAcross = hold({ id: "bbbbbbbb-0000-4000-8000-000000000011", agent_id: AGENT_B.id, date: TOMORROW, start_time: "11:30:00", end_time: "15:30:00", company: "会社B" });
  await openApp({
    user: userOf(AGENT_A),
    tables: baseTables({ holds: [ownPartial, ownOutside, otherAcross] }),
    hash: `#/s/${SEEKER.id}/availability`,
  });
  const tomorrow = day(page, TOMORROW);

  const own = tomorrow.locator(`.hold-chip[data-hold-id="${ownPartial.id}"]`);
  await expect(own).toHaveCount(1);
  await expect(own).toContainText("18:30–19:30");
  await expect(own.locator(".partial-label")).toHaveText("一部が空き時間外");

  const busy = tomorrow.locator(".busy-chip", { hasText: "予定あり 11:30–15:30" });
  await expect(busy).toHaveCount(1);
  await expect(busy.locator(".partial-label")).toHaveText("一部が空き時間外");

  // The free parts around them are still offered.
  await expect(tomorrow.locator("button.avail-slot", { hasText: "10:00–11:30" })).toBeVisible();
  await expect(tomorrow.locator("button.avail-slot", { hasText: "15:30–18:30" })).toBeVisible();

  // Wholly outside the free time: its own row.
  const outsideRow = day(page, DAY_AFTER).locator(".avail-row", { hasText: "空き時間外の仮押さえ・確定：" });
  await expect(outsideRow.locator(`.hold-chip[data-hold-id="${ownOutside.id}"]`)).toBeVisible();

  // Another agent's hold reaches this agent as time only.
  await expect(page.locator("body")).not.toContainText("会社B");
  await shot("一部だけ重なる表示");
});

test("ほかのエージェントの確定は時間だけ、お断りは出ない（エージェントの画面）", async ({ page, openApp, shot }) => {
  const responded = new Date("2027-01-11T10:00:00+09:00").toISOString();
  const confirmedB = hold({ id: "bbbbbbbb-0000-4000-8000-000000000061", agent_id: AGENT_B.id, date: DAY_AFTER, start_time: "15:00:00", end_time: "16:00:00", company: "会社Y", status: "confirmed", responded_at: responded });
  const declinedB = hold({ id: "bbbbbbbb-0000-4000-8000-000000000062", agent_id: AGENT_B.id, date: DAY_AFTER, start_time: "13:00:00", end_time: "14:00:00", company: "会社X", status: "declined", responded_at: responded, decline_reason: "別の予定" });
  await openApp({
    user: userOf(AGENT_A),
    tables: baseTables({ holds: [confirmedB, declinedB] }),
    hash: `#/s/${SEEKER.id}/availability`,
  });
  const dayAfter = day(page, DAY_AFTER);
  await expect(dayAfter.locator(".busy-chip")).toHaveText("予定あり 15:00–16:00");
  // The declined hold's time is free again for this agent.
  await expect(dayAfter.locator("button.avail-slot", { hasText: "13:00–15:00" })).toBeVisible();
  await expect(page.locator(".hold-chip")).toHaveCount(0);
  await expect(page.locator("section.declined-list")).toHaveCount(0);
  for (const hidden of ["会社X", "会社Y", "別の予定", "エージェントB"]) {
    await expect(page.locator("#availability-section")).not.toContainText(hidden);
  }
  await shot("ほかのエージェントの確定・お断り");
});

test("求職者：自分の空き時間を見られ、枠は押せない", async ({ page, openApp, shot }) => {
  await openApp({ user: userOf(SEEKER), hash: "#/me/availability" });
  await expect(page.locator("#current-role")).toHaveText("求職者としてログイン中");
  await expect(page.locator("#availability-heading")).toHaveText("あなたの空き時間");
  await expect(day(page, TOMORROW).locator(".avail-slot", { hasText: "15:00–19:00" })).toBeVisible();
  await expect(page.locator("button.avail-slot")).toHaveCount(0);
  await shot("求職者の空き時間");
});
