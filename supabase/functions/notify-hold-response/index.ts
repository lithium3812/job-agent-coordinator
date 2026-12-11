// notify-hold-response: email the agent when the seeker answers a hold, or
// releases a confirmed hold (pilot).
//
// Called through pg_net by two triggers on public.holds:
//   {"hold_id": "<uuid>"}     AFTER UPDATE held -> confirmed / declined
//   {"release_id": "<uuid>"}  AFTER DELETE of a confirmed hold by the seeker
//                             (id of the pilot.hold_release_notifications
//                             snapshot; the hold row itself is gone)
// Deployed with verify_jwt = false (pg_net sends no JWT). Two gates: (1) the
// x-notify-secret header must match the INTERNAL_NOTIFY_SECRET secret
// (constant-time; checked before anything else); (2) the claim RPC,
// callable only with the service role: it returns data only while
// pilot.settings.notify_hold_responses is on, for a response / release in
// the last 10 minutes, and only once.
//
// Secrets (project-wide, shared with notify-hold-created):
//   GMAIL_USER              sender (the seeker's address; replies reach the seeker)
//   GMAIL_APP_PASSWORD      Google app password (spaces are stripped)
//   INTERNAL_NOTIFY_SECRET  shared with the DB (Vault: internal_notify_secret)
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are injected by Supabase.
// Recipient: the agent's sign-in address from auth.users (via the claim).
//
// SMTP: smtp.gmail.com port 465 with implicit TLS (ports 25 / 587 are
// blocked for Edge Functions).
//
// Responses: 200 sent / 200 {skipped:true} / 200 {skipped:"no recipient"} /
// 400 bad request / 401 missing or wrong x-notify-secret / 405 wrong
// method / 500 config missing or claim failed /
// 502 SMTP error. No retry: the claim stays after a failed send (pilot).
// Logs never contain the recipient address, the reason or the body.

import { createClient } from "npm:@supabase/supabase-js@2";
import nodemailer from "npm:nodemailer@6";

const UUID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

const FOOTER = "※このメールは job-agent-coordinator（パイロット）から自動送信しています。";

type Answer = {
  decision: "confirmed" | "declined";
  company: string;
  memo: string | null;
  date_label: string;
  time_label: string;
  decline_reason: string | null;
  responded_label: string;
  seeker_name: string;
  agent_name: string;
  agent_email: string | null;
  self_test: boolean;
};

type Release = {
  company: string;
  date_label: string;
  time_label: string;
  confirmed_label: string;
  released_label: string;
  seeker_name: string;
  agent_name: string;
  agent_email: string | null;
  self_test: boolean;
};

// Shared-secret gate. pg_net sends x-notify-secret (from Supabase Vault);
// it must equal the INTERNAL_NOTIFY_SECRET function secret. Both sides are
// hashed first so the comparison takes the same time whatever the input
// length or content.
// Duplicated verbatim in notify-hold-created/index.ts (each function is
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

// Subject values are user-controlled: no header injection via CR/LF.
function oneLine(value: string): string {
  return value.replace(/[\r\n]+/g, " ").trim();
}

const prefix = (selfTest: boolean) => (selfTest ? "【テスト】" : "");
const filled = (v: string | null | undefined, empty: string) =>
  v && v.trim() !== "" ? v : empty;

function responseMail(h: Answer): { subject: string; text: string } {
  const head = `${h.agent_name} 様`;
  const where = `${oneLine(h.company)} ${h.date_label} ${h.time_label}`;
  if (h.decision === "confirmed") {
    return {
      subject: `${prefix(h.self_test)}【仮押さえ確定】${where}`,
      text: [
        head,
        "",
        `${h.seeker_name}さんが仮押さえを確定しました。`,
        "",
        `企業名：${h.company}`,
        `日時：${h.date_label} ${h.time_label}（日本時間）`,
        `メモ：${filled(h.memo, "（なし）")}`,
        `確定日時：${h.responded_label}（日本時間）`,
        "",
        "確定した時間は期限で失効しません。",
        `変更・取消が必要な場合は、${h.seeker_name}さんに直接ご連絡ください`,
        `（このメールに返信すると${h.seeker_name}さんに届きます）。`,
        "",
        FOOTER,
        "",
      ].join("\n"),
    };
  }
  return {
    subject: `${prefix(h.self_test)}【仮押さえお断り】${where}`,
    text: [
      head,
      "",
      `${h.seeker_name}さんが仮押さえをお断りしました。`,
      "",
      `企業名：${h.company}`,
      `日時：${h.date_label} ${h.time_label}（日本時間）`,
      `お断りの理由：${filled(h.decline_reason, "（理由の記載なし）")}`,
      `回答日時：${h.responded_label}（日本時間）`,
      "",
      "この時間の仮押さえは解除されました。",
      "アプリの「空き時間」タブで、7日間この仮押さえと理由を確認できます。",
      "",
      FOOTER,
      "",
    ].join("\n"),
  };
}

function releaseMail(r: Release): { subject: string; text: string } {
  return {
    subject: `${prefix(r.self_test)}【確定解除】${oneLine(r.company)} ${r.date_label} ${r.time_label}`,
    text: [
      `${r.agent_name} 様`,
      "",
      `${r.seeker_name}さんが、確定済みの仮押さえを解除しました。`,
      "",
      `企業名：${r.company}`,
      `日時：${r.date_label} ${r.time_label}（日本時間）`,
      `確定日時：${r.confirmed_label}（日本時間）`,
      `解除日時：${r.released_label}（日本時間）`,
      "",
      "この時間は確保されていません。",
      `日程の調整が必要な場合は、${r.seeker_name}さんに直接ご連絡ください`,
      `（このメールに返信すると${r.seeker_name}さんに届きます）。`,
      "",
      FOOTER,
      "",
    ].join("\n"),
  };
}

Deno.serve(async (req) => {
  // Caller authentication before anything else (fail closed): without the
  // function's own secret, or without the matching header, nothing is
  // parsed, claimed or sent.
  const notifySecret = Deno.env.get("INTERNAL_NOTIFY_SECRET");
  if (!notifySecret) {
    console.log("HOLD_RESPONSE_NOTIFY config missing (INTERNAL_NOTIFY_SECRET)");
    return json(500, { error: "config missing" });
  }
  if (!(await secretMatches(req.headers.get("x-notify-secret"), notifySecret))) {
    console.log("HOLD_RESPONSE_NOTIFY unauthorized");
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
    console.log("HOLD_RESPONSE_NOTIFY config missing");
    return json(500, { error: "config missing" });
  }

  let body: Record<string, unknown> | null;
  try {
    body = await req.json();
  } catch {
    return json(400, { error: "invalid json" });
  }
  const holdId = body?.hold_id;
  const releaseId = body?.release_id;
  let kind: "response" | "release";
  let id: string;
  if (typeof holdId === "string" && UUID_RE.test(holdId) && releaseId === undefined) {
    kind = "response";
    id = holdId;
  } else if (typeof releaseId === "string" && UUID_RE.test(releaseId) && holdId === undefined) {
    kind = "release";
    id = releaseId;
  } else {
    return json(400, { error: "hold_id or release_id must be a uuid" });
  }
  const logBase = kind === "response" ? { hold_id: id } : { release_id: id };

  const supabase = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data, error } = kind === "response"
    ? await supabase.rpc("claim_hold_response_notification", { p_hold_id: id })
    : await supabase.rpc("claim_hold_release_notification", { p_release_id: id });
  if (error) {
    console.log("HOLD_RESPONSE_NOTIFY", { ...logBase, kind, ok: false, error: error.message });
    return json(500, { error: "claim failed" });
  }
  const rows = (data ?? []) as (Answer | Release)[];
  if (rows.length === 0) {
    // Unknown, stale, or already notified.
    console.log("HOLD_RESPONSE_NOTIFY", { ...logBase, kind, ok: true, skipped: true });
    return json(200, { skipped: true });
  }
  const row = rows[0];
  const decision = kind === "response" ? (row as Answer).decision : "released";
  if (!row.agent_email) {
    console.log("HOLD_RESPONSE_NOTIFY", { ...logBase, kind, decision, ok: false, error: "no recipient" });
    return json(200, { skipped: "no recipient" });
  }

  const { subject, text } = kind === "response"
    ? responseMail(row as Answer)
    : releaseMail(row as Release);
  try {
    const transport = nodemailer.createTransport({
      host: "smtp.gmail.com",
      port: 465,
      secure: true, // implicit TLS
      auth: { user: gmailUser, pass: gmailPass },
    });
    const info = await transport.sendMail({
      from: gmailUser,
      to: row.agent_email,
      subject,
      text,
    });
    console.log("HOLD_RESPONSE_NOTIFY", { ...logBase, kind, decision, ok: true, messageId: info.messageId });
    return json(200, { sent: true });
  } catch (e) {
    // SMTP errors can echo the recipient; mask anything address-like.
    const message = (e instanceof Error ? e.message : String(e))
      .replace(/[^\s<>"'@]+@[^\s<>"'@]+/g, "<address>");
    console.log("HOLD_RESPONSE_NOTIFY", { ...logBase, kind, decision, ok: false, error: message });
    return json(502, { error: "smtp failed" });
  }
});
