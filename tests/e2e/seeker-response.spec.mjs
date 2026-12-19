// 求職者の確定・お断り。

import { test, expect, pause, resume, writes } from "./support/fixtures.mjs";
import { AGENT_A, DAY_AFTER, SEEKER, TOMORROW, baseTables, hold, userOf } from "./support/data.mjs";

const toConfirm = hold({ id: "aaaaaaaa-0000-4000-8000-000000000031", date: TOMORROW, start_time: "10:00:00", end_time: "11:00:00", company: "会社A", memo: "一次面接" });
const toDecline = hold({ id: "aaaaaaaa-0000-4000-8000-000000000032", date: DAY_AFTER, start_time: "13:00:00", end_time: "14:00:00", company: "会社D" });

test.beforeEach(async ({ page, openApp }) => {
  page.on("dialog", (d) => d.accept()); // window.confirm
  await openApp({
    user: userOf(SEEKER),
    tables: baseTables({ holds: [toConfirm, toDecline] }),
    hash: "#/me/availability",
  });
});

const chip = (page, h) => page.locator(`.hold-chip[data-hold-id="${h.id}"]`);

test("求職者は仮押さえを確定でき、連打しても回答は1回だけ", async ({ page, shot }) => {
  const c = chip(page, toConfirm);
  await expect(c).toContainText("仮押さえ中 10:00–11:00 会社A");
  await expect(c).toContainText(`${AGENT_A.display_name}さん`);
  await expect(c).toContainText("メモ：一次面接");
  await shot("求職者の仮押さえ一覧");

  await pause(page);
  const confirm = c.getByRole("button", { name: "確定する" });
  await confirm.click();
  // While the answer is being sent, both buttons of this hold are disabled
  // and further clicks do nothing.
  await expect(confirm).toBeDisabled();
  await expect(c.getByRole("button", { name: "お断りする" })).toBeDisabled();
  await page.evaluate((id) => {
    const b = document.querySelector(`.hold-chip[data-hold-id="${id}"] .btn-confirm`);
    b.click();
    b.click();
  }, toConfirm.id);
  await resume(page);
  await expect(page.locator("#availability-message")).toHaveText(
    "仮押さえを確定しました。エージェントにメールでお知らせします。Googleカレンダーへの登録はご自身で行ってください。");
  await expect(chip(page, toConfirm)).toHaveAttribute("data-status", "confirmed");
  await expect(chip(page, toConfirm).getByRole("button", { name: "解除" })).toBeVisible();
  const answers = (await writes(page)).filter((w) => w.action === "rpc:respond_to_hold");
  expect(answers).toHaveLength(1);
  await shot("確定の後");
});

test("求職者は理由を書いてお断りでき（連打しても1回）、7日間の一覧に出る", async ({ page, shot }) => {
  await chip(page, toDecline).getByRole("button", { name: "お断りする" }).click();
  const dialog = page.locator("#decline-form-section");
  await expect(dialog).toBeVisible();
  await expect(page.locator("#decline-form-hold")).toHaveText("1/14（木） 13:00–14:00 会社D");
  await page.locator("#decline-reason").fill("別の予定が入ったため");
  await shot("お断りのフォーム");

  await pause(page);
  const submit = page.locator("#decline-form button[type=submit]");
  await submit.click();
  await expect(submit).toHaveText("送信中…");
  await expect(submit).toBeDisabled();
  await page.evaluate(() => {
    const f = document.getElementById("decline-form");
    f.requestSubmit();
    f.requestSubmit();
  });
  await page.keyboard.press("Escape"); // ignored while sending
  await expect(dialog).toBeVisible();
  await resume(page);
  await expect(dialog).toBeHidden();
  await expect(page.locator("#availability-message")).toHaveText("仮押さえをお断りしました。エージェントにメールでお知らせします。");

  const declined = page.locator("section.declined-list");
  await expect(declined.locator("h3")).toHaveText("お断りした仮押さえ（7日間表示）");
  await expect(declined).toContainText("お断り 1/14（木） 13:00–14:00 会社D");
  await expect(declined).toContainText("理由：別の予定が入ったため");
  // The time is free again.
  await expect(page.locator(`section.avail-day[data-date="${DAY_AFTER}"] .avail-slot`, { hasText: "13:00–17:00" })).toBeVisible();
  const answers = (await writes(page)).filter((w) => w.action === "rpc:respond_to_hold");
  expect(answers).toHaveLength(1);
  expect(answers[0].rows[0]).toMatchObject({ status: "declined", decline_reason: "別の予定が入ったため" });
  await shot("お断りの後");
});
