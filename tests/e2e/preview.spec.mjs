// エージェントの見え方（開発用・読み取り専用）。

import { test, expect, writes } from "./support/fixtures.mjs";
import { AGENT_A, AGENT_B, DAY_AFTER, SEEKER, TOMORROW, baseTables, hold, record, userOf } from "./support/data.mjs";

const RESPONDED = new Date("2027-01-11T10:00:00+09:00").toISOString();
const holdsA = hold({ id: "aaaaaaaa-0000-4000-8000-000000000051", date: TOMORROW, start_time: "10:00:00", end_time: "11:00:00", company: "会社A" });
const holdsB = hold({ id: "bbbbbbbb-0000-4000-8000-000000000051", agent_id: AGENT_B.id, date: TOMORROW, start_time: "15:00:00", end_time: "16:00:00", company: "会社B" });
const declinedB = hold({ id: "bbbbbbbb-0000-4000-8000-000000000052", agent_id: AGENT_B.id, date: DAY_AFTER, start_time: "13:00:00", end_time: "14:00:00", company: "会社X", status: "declined", responded_at: RESPONDED, decline_reason: "別の予定" });
const confirmedB = hold({ id: "bbbbbbbb-0000-4000-8000-000000000053", agent_id: AGENT_B.id, date: DAY_AFTER, start_time: "15:00:00", end_time: "16:00:00", company: "会社Y", status: "confirmed", responded_at: RESPONDED });
const tables = () => baseTables({
  holds: [holdsA, holdsB, declinedB, confirmedB],
  records: [record({ id: "cccccccc-0000-4000-8000-000000000051", company: "会社C" })],
});

test("設定がオフなら「エージェントの見え方」は出ない", async ({ page, openApp }) => {
  await openApp({ user: userOf(SEEKER), tables: tables(), hash: "#/me/availability" });
  await expect(page.locator("#availability-heading")).toHaveText("あなたの空き時間");
  await expect(page.locator("#preview-button")).toBeHidden();
  // The route itself leads back to the seeker screen.
  await page.evaluate(() => { location.hash = "#/preview"; });
  await expect(page).toHaveURL(/#\/me\/availability$/);
});

test("エージェントごとの見え方を読み取り専用で出し、何も書き込まない", async ({ page, openApp, shot }) => {
  await openApp({ user: userOf(SEEKER), tables: tables(), hash: "#/me/availability", agentPreview: true });
  await page.locator("#preview-button").click();
  await expect(page).toHaveURL(new RegExp(`#/preview/${AGENT_A.id}/availability$`));
  await expect(page.locator("#preview-bar")).toBeVisible();
  await expect(page.locator("#current-role")).toHaveText("求職者としてログイン中（エージェントの見え方を表示中）");

  // Agent A: own hold in detail. B's held and confirmed holds as time only
  // (nothing says which is confirmed); B's declined hold not at all.
  const availability = page.locator("#availability-section");
  await expect(page.locator(`.hold-chip[data-hold-id="${holdsA.id}"]`)).toContainText("会社A");
  await expect(page.locator(`section.avail-day[data-date="${TOMORROW}"] .busy-chip`)).toHaveText("予定あり 15:00–16:00");
  await expect(page.locator(`section.avail-day[data-date="${DAY_AFTER}"] .busy-chip`)).toHaveText("予定あり 15:00–16:00");
  await expect(page.locator(".hold-chip")).toHaveCount(1);
  await expect(page.locator("section.declined-list")).toHaveCount(0);
  for (const hidden of ["会社B", "会社X", "会社Y", "別の予定", "エージェントB"]) {
    await expect(availability).not.toContainText(hidden);
  }
  // Read-only: no hold buttons, no clickable free time, no record form.
  await expect(page.locator("#availability-days button")).toHaveCount(0);
  await expect(page.locator("#back-link")).toBeHidden();
  await shot("見え方（エージェントA）");

  await page.locator("#tab-board").click();
  await expect(page).toHaveURL(new RegExp(`#/preview/${AGENT_A.id}/board$`));
  await expect(page.locator("#records-body")).toContainText("会社C");
  await expect(page.locator("#record-form-card")).toBeHidden();
  await expect(page.getByRole("button", { name: "編集" })).toHaveCount(0);

  // Agent B: own held and declined holds in detail, A's hold as time only.
  await page.locator("#preview-agent").selectOption(AGENT_B.id);
  await expect(page).toHaveURL(new RegExp(`#/preview/${AGENT_B.id}/board$`));
  await page.locator("#tab-availability").click();
  await expect(page.locator(`.hold-chip[data-hold-id="${holdsB.id}"]`)).toContainText("会社B");
  await expect(page.locator(`.hold-chip[data-hold-id="${confirmedB.id}"]`)).toHaveAttribute("data-status", "confirmed");
  await expect(page.locator("section.declined-list")).toContainText("会社X");
  await expect(page.locator(".busy-chip")).toHaveText("予定あり 10:00–11:00");
  await expect(page.locator("#availability-section")).not.toContainText("会社A");
  await shot("見え方（エージェントB）");

  // Submitting the (hidden) record form directly still sends nothing.
  await page.evaluate(() => {
    document.getElementById("record-company").value = "会社Z";
    document.getElementById("record-form").requestSubmit();
  });
  await page.waitForTimeout(300);
  expect(await writes(page)).toHaveLength(0);

  await page.locator("#preview-exit").click();
  await expect(page).toHaveURL(/#\/me\/availability$/);
  await expect(page.locator("#preview-bar")).toBeHidden();
  await expect(page.locator(`.hold-chip[data-hold-id="${holdsB.id}"]`)).toContainText("エージェントBさん");
});
