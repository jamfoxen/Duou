// Push notifications through Firebase Cloud Messaging (free). Off until firebase-service-account.json exists.
import { createSign, randomUUID } from "node:crypto";
import { DEFAULT_MODEL } from "./agent.ts";
import { readFileSync } from "node:fs";
import { pcNotify } from "./link.ts";
import { inQuietHours, settings, sql } from "./db.ts";

interface ServiceAccount {
  project_id: string;
  client_email: string;
  private_key: string;
}

let account: ServiceAccount | undefined;
try {
  account = JSON.parse(readFileSync(new URL("../firebase-service-account.json", import.meta.url), "utf8")) as ServiceAccount;
} catch {
  console.log("[push] no firebase-service-account.json: notifications are off");
}

/**
 * A chat that starts with an alert, so tapping its notification opens it and the user can ask about it.
 * Its first turn shows the alert as Duou's answer, with where it came from.
 */
export async function alertChat(userId: string, title: string, message: string, sources: { name: string; meta: string }[] = []) {
  const id = randomUUID();
  const alert = [`${title}: ${message}`, ...sources.map((s) => `Source: ${s.name} ${s.meta}`)].join("\n");
  const answer = { headline: message, done: title, mood: "neutral", blocks: sources.length ? [{ type: "sources", sources }] : [] };
  await sql().begin((tx) => [
    tx`insert into chats (id, user_id, "where", model, title, alert) values (${id}, ${userId}, 'cloud', ${DEFAULT_MODEL}, ${title.slice(0, 80)}, ${alert})`,
    tx`insert into turns (chat_id, user_id, prompt, answer) values (${id}, ${userId}, ${title}, ${tx.json(answer as never)})`,
  ]);
  return id;
}

export async function addDevice(userId: string, token: string) {
  await sql()`insert into devices (token, user_id) values (${token}, ${userId})
    on conflict (token) do update set user_id = excluded.user_id`;
}

const b64 = (v: string | Buffer) => Buffer.from(v).toString("base64url");
let cached: { token: string; until: number } | undefined;

/** Google OAuth access token from the service account (signed JWT, cached ~1 hour). */
async function accessToken(sa: ServiceAccount) {
  if (cached && cached.until > Date.now() + 60_000) return cached.token;
  const now = Math.floor(Date.now() / 1000);
  const unsigned = `${b64(JSON.stringify({ alg: "RS256", typ: "JWT" }))}.${b64(
    JSON.stringify({
      iss: sa.client_email,
      scope: "https://www.googleapis.com/auth/firebase.messaging",
      aud: "https://oauth2.googleapis.com/token",
      iat: now,
      exp: now + 3600,
    }),
  )}`;
  const jwt = `${unsigned}.${b64(createSign("RSA-SHA256").update(unsigned).sign(sa.private_key))}`;
  const res = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    body: new URLSearchParams({ grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion: jwt }),
  });
  if (!res.ok) throw new Error(`Google token: ${res.status} ${await res.text()}`);
  const body = (await res.json()) as { access_token: string; expires_in: number };
  cached = { token: body.access_token, until: Date.now() + body.expires_in * 1000 };
  return cached.token;
}

/**
 * Sends to every phone and PC of this person, or only those of one kind ([to]). Respects Pause and quiet hours unless urgent (approvals, reminders they set).
 * Never throws: a failed notification mustn't break a chat.
 */
export async function notify(
  userId: string,
  title: string,
  body: string,
  data: Record<string, string> = {},
  opts: { urgent?: boolean; to?: "phone" | "pc" } = {},
) {
  const sa = account;
  try {
    const [s, [u]] = await Promise.all([
      settings(userId),
      sql()<{ tz_offset_min: number | null }[]>`select tz_offset_min from users where id = ${userId}`,
    ]);
    if (!opts.urgent && (s.paused || inQuietHours(s, u?.tz_offset_min ?? null))) return;
    if (opts.to !== "phone") pcNotify(userId, { ...data, title, body: body.slice(0, 240) }); // PC apps get it over their link, no Firebase needed
    if (!sa || opts.to === "pc") return;
    const channel_id = s.sounds ? "duou" : "duou_quiet"; // both made by the app's MainActivity
    const tokens = (await sql()<{ token: string }[]>`select token from devices where user_id = ${userId}`).map((d) => d.token);
    if (!tokens.length) return;
    const auth = await accessToken(sa);
    for (const token of tokens) {
      const res = await fetch(`https://fcm.googleapis.com/v1/projects/${sa.project_id}/messages:send`, {
        method: "POST",
        headers: { authorization: `Bearer ${auth}`, "content-type": "application/json" },
        body: JSON.stringify({
          message: { token, notification: { title, body: body.slice(0, 240) }, data, android: { priority: "high", notification: { channel_id } } },
        }),
      });
      if (res.status === 404 || (res.status === 400 && (await res.text()).includes("UNREGISTERED"))) {
        await sql()`delete from devices where token = ${token}`; // app uninstalled or token rotated
      } else if (!res.ok) {
        console.warn("[push]", res.status, await res.text());
      }
    }
  } catch (e) {
    console.warn("[push] failed", e instanceof Error ? e.message : e);
  }
}
