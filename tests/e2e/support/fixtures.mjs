// Shared setup for the UI tests: the page loads web/ from the local static
// server, but config.js, supabase.js and the seeker's files are answered by
// the test, and every request to another host is aborted. Nothing reaches a
// real Supabase project, the pilot or the internet.

import { readFileSync } from "node:fs";
import { test as base, expect } from "@playwright/test";
import { AVAILABILITY, NOW, baseTables } from "./data.mjs";

const FAKE_SUPABASE = readFileSync(new URL("./fake-supabase.js", import.meta.url), "utf8");

export const test = base.extend({
  // openApp({ user, tables, hash, agentPreview, docs, availability, delayMs })
  //   user          { id, email } signed in, or null for signed out
  //   tables        rows for the fake database (see data.mjs baseTables)
  //   hash          route to open, e.g. "#/me/availability"
  //   agentPreview  config.js agentPreview (default false)
  //   docs          which of resume.pdf / cv.pdf exist (default both)
  //   delayMs       delay of every fake database response
  openApp: async ({ page, baseURL }, use) => {
    await use(async (options = {}) => {
      const {
        user = null,
        tables = baseTables(),
        hash = "",
        agentPreview = false,
        docs = { "resume.pdf": true, "cv.pdf": true },
        availability = AVAILABILITY,
        delayMs = 0,
      } = options;

      const origin = new URL(baseURL).origin;

      // Last registered route wins, so the catch-all goes first.
      await page.route("**/*", (route) => {
        const url = new URL(route.request().url());
        if (url.origin !== origin) return route.abort("blockedbyclient");
        return route.fallback();
      });
      await page.route(/\/config\.js(\?|$)/, (route) =>
        route.fulfill({
          contentType: "text/javascript",
          body: `window.SS_CONFIG = ${JSON.stringify({
            supabaseUrl: "https://fake-project.supabase.invalid",
            supabaseAnonKey: "placeholder-key-for-tests",
            agentPreview,
          })};`,
        }));
      await page.route(/\/supabase\.js(\?|$)/, (route) =>
        route.fulfill({ contentType: "text/javascript", body: FAKE_SUPABASE }));
      await page.route(/\/fixtures\/availability\.json(\?|$)/, (route) =>
        route.fulfill({ contentType: "application/json", body: JSON.stringify(availability) }));
      await page.route(/\/fixtures\/(resume|cv)\.pdf(\?|$)/, (route) => {
        const file = new URL(route.request().url()).pathname.split("/").pop();
        return docs[file]
          ? route.fulfill({ status: 200, contentType: "application/pdf", body: "%PDF-1.4\n%placeholder\n" })
          : route.fulfill({ status: 404, body: "" });
      });

      await page.clock.setFixedTime(NOW);
      await page.addInitScript((seed) => {
        window.__FAKE_SEED__ = seed;
      }, { user, tables, delayMs });
      await page.goto("/" + hash);
    });
  },

  // Full-page screenshot attached to the HTML report (kept as a CI artifact).
  shot: async ({ page }, use, testInfo) => {
    await use(async (name) => {
      await testInfo.attach(name, {
        body: await page.screenshot({ fullPage: true }),
        contentType: "image/png",
      });
    });
  },
});

export { expect };

// What the fake database received (inserts, updates, deletes, write rpcs).
export const writes = (page) => page.evaluate(() => window.__fake.writes);
export const table = (page, name) => page.evaluate((n) => window.__fake.db[n], name);
// Hold / release every fake database response (see fake-supabase.js).
export const pause = (page) => page.evaluate(() => window.__fake.pause());
export const resume = (page) => page.evaluate(() => window.__fake.resume());
