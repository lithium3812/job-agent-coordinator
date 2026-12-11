// notify-hold-created: email the seeker when a hold is inserted (pilot).
//
// Called by the AFTER INSERT trigger on public.holds through pg_net with
// {"hold_id": "<uuid>"}. Deployed with verify_jwt = false (pg_net sends no
// JWT). Two gates: (1) the x-notify-secret header must match the
// INTERNAL_NOTIFY_SECRET secret (constant-time; checked before anything
// else); (2) public.claim_hold_notification(), callable only with the
// service role: it returns data only while pilot.settings.notify_holds is
// on, for an existing hold created in the last 10 minutes, and only once
// per hold.
//
// Secrets (Dashboard -> Edge Functions -> Secrets):
//   GMAIL_USER              sender = SMTP user = recipient (the seeker's address)
//   GMAIL_APP_PASSWORD      Google app password (spaces are stripped)
//   INTERNAL_NOTIFY_SECRET  shared with the DB (Vault: internal_notify_secret)
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are injected by Supabase.
//
// SMTP: smtp.gmail.com port 465 with implicit TLS. Supabase blocks outbound
// ports 25 and 587 from Edge Functions, so STARTTLS on 587 is not possible.
//
// Responses: 200 sent / 200 {skipped:true} / 400 bad request /
// 401 missing or wrong x-notify-secret / 405 wrong method /
// 500 config missing or claim failed / 502 SMTP error.
// No retry: the claim row stays after a failed send (pilot decision).

import { createClient } from "npm:@supabase/supabase-js@2";
import nodemailer from "npm:nodemailer@6";

const UUID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

type Claimed = {
  company: string;
  memo: string | null;
  date_label: string;
  time_label: string;
  expires_label: string;
  agent_name: string;
  self_test: boolean;
};

// Shared-secret gate. pg_net sends x-notify-secret (from Supabase Vault);
// it must equal the INTERNAL_NOTIFY_SECRET function secret. Both sides are
// hashed first so the comparison takes the same time whatever the input
// length or content.
// Duplicated verbatim in notify-hold-response/index.ts (each function is
// deployed standalone, no _shared/); keep the two copies in sync.
async function secretMatches(given: string | null, expected: string): Promise<boolean> {
  const enc = new TextEncoder();
  const [a, b] = await Promise.all([
    crypto.subtle.digest("SHA-256", enc.encode(given ?? "")),
    crypto.subtle.digest("SHA-256", enc.encode(expected)),
  ]);
  const x = new Uint8Array(a);
  const y = new Uint8Array(b);
  let diff = given === null ? 1 : 0;
  for (let i = 0; i < x.length; i++) diff |= x[i] ^ y[i];
  return diff === 0;
}

function json(status: number, body: Record<string, unknown>): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

// Subject values are agent-controlled: no header injection via CR/LF.
function oneLine(value: string): string {
  return value.replace(/[\r\n]+/g, " ").trim();
}

function buildMail(h: Claimed): { subject: string; text: string } {
  const subject = (h.self_test ? "【テスト】" : "") +
    `【仮押さえ】${oneLine(h.company)} ${h.date_label} ${h.time_label}`;
  const memo = h.memo && h.memo.trim() !== "" ? h.memo : "（なし）";
  const text = [
    "新しい仮押さえが入りました。",
    "",
    `企業名：${h.company}`,
    `日時：${h.date_label} ${h.time_label}（日本時間）`,
    `エージェント：${h.agent_name}`,
    `期限：${h.expires_label}（日本時間）まで`,
    `メモ：${memo}`,
    "",
    "期限を過ぎると仮押さえは自動的に失効します。",
    "確定・お断りはアプリの「空き時間」タブから操作できます。",
    "",
    "※このメールは job-agent-coordinator（パイロット）から自動送信しています。",
    "",
  ].join("\n");
  return { subject, text };
}

Deno.serve(async (req) => {
  // Caller authentication before anything else (fail closed): without the
  // function's own secret, or without the matching header, nothing is
  // parsed, claimed or sent.
  const notifySecret = Deno.env.get("INTERNAL_NOTIFY_SECRET");
  if (!notifySecret) {
    console.log("HOLD_NOTIFY config missing (INTERNAL_NOTIFY_SECRET)");
    return json(500, { error: "config missing" });
  }
  if (!(await secretMatches(req.headers.get("x-notify-secret"), notifySecret))) {
    console.log("HOLD_NOTIFY unauthorized");
    return json(401, { error: "unauthorized" });
  }

  if (req.method !== "POST") {
    return json(405, { error: "method not allowed" });
  }

  // Config first: without secrets nothing is claimed and nothing is sent.
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const gmailUser = Deno.env.get("GMAIL_USER");
  const gmailPass = Deno.env.get("GMAIL_APP_PASSWORD")?.replace(/\s+/g, "");
  if (!supabaseUrl || !serviceKey || !gmailUser || !gmailPass) {
    console.log("HOLD_NOTIFY config missing");
    return json(500, { error: "config missing" });
  }

  let holdId: unknown;
  try {
    holdId = (await req.json())?.hold_id;
  } catch {
    return json(400, { error: "invalid json" });
  }
  if (typeof holdId !== "string" || !UUID_RE.test(holdId)) {
    return json(400, { error: "hold_id must be a uuid" });
  }

  const supabase = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data, error } = await supabase.rpc("claim_hold_notification", {
    p_hold_id: holdId,
  });
  if (error) {
    console.log("HOLD_NOTIFY", { hold_id: holdId, ok: false, error: error.message });
    return json(500, { error: "claim failed" });
  }
  const rows = (data ?? []) as Claimed[];
  if (rows.length === 0) {
    // Unknown, stale, deleted, or already notified.
    console.log("HOLD_NOTIFY", { hold_id: holdId, ok: true, skipped: true });
    return json(200, { skipped: true });
  }

  const { subject, text } = buildMail(rows[0]);
  try {
    const transport = nodemailer.createTransport({
      host: "smtp.gmail.com",
      port: 465,
      secure: true, // implicit TLS
      auth: { user: gmailUser, pass: gmailPass },
    });
    const info = await transport.sendMail({
      from: gmailUser,
      to: gmailUser,
      subject,
      text,
    });
    console.log("HOLD_NOTIFY", { hold_id: holdId, ok: true, messageId: info.messageId });
    return json(200, { sent: true });
  } catch (e) {
    const message = e instanceof Error ? e.message : String(e);
    console.log("HOLD_NOTIFY", { hold_id: holdId, ok: false, error: message });
    return json(502, { error: "smtp failed" });
  }
});
