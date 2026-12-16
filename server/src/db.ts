// Postgres: who is calling, and everything Duou keeps per person.
import { readFileSync } from "node:fs";
import postgres from "postgres";
import { hashToken, isOwner } from "./auth.ts";

export interface User {
  id: string;
  email: string;
  owner: boolean;
}

export interface Settings {
  learn: boolean;
  /** Duou's beeps in the app and the notification chime. */
  sounds: boolean;
  paused: boolean;
  spending_limit: number;
  permissions: Record<string, "just_do_it" | "ask_first" | "never">;
  quiet_from: string | null; // "22:00"
  quiet_to: string | null; // "07:00"
  morning_brief: string | null; // "07:30", or null for off
  /** What runs the chats. claude_subscription is the owner's own Claude login through Claude Code. */
  brain: (typeof BRAINS)[number];
  /** What drives the computer when Duou uses the user's PC: it sees their screen, so it's their pick. */
  computer: "claude" | "my_claude" | "openai";
  /** Most actions one computer task gets on My Claude (the API and GPT keep 80: they cost money). */
  computer_steps: number; // my_claude: the owner's subscription
  /** Owner only, for the whole server: who does the small background jobs. */
  /** sensitive: whatever reads email and other private content, in chats and in the inbox watcher. */
  /** my_claude runs the owner's own jobs on their subscription; everyone else's go to the Claude API. */
  jobs: Record<"routing" | "brief" | "news" | "sensitive", "claude" | "openai" | "my_claude">;
  /** Senders and domains whose mail never reaches a model, unless the subject sounds critical. */
  mail_block: string[];
  /** Personality: how much Duou jokes, and the user's own words on how he should be. */
  humor: (typeof HUMOR)[number];
  personality: string;
}

export const HUMOR = ["off", "light", "playful"] as const;

export const BRAINS = ["claude_api", "claude_subscription", "openai"] as const;

export const DEFAULT_SETTINGS: Settings = {
  learn: true,
  sounds: true,
  paused: false,
  spending_limit: 50,
  permissions: {
    "Send emails and messages": "ask_first",
    "Pay or book things": "ask_first",
    "Post publicly": "never",
    "Change or delete my files": "ask_first",
    "Use my computer": "ask_first",
    "Open apps and links on my PC": "just_do_it",
  },
  quiet_from: "22:00",
  quiet_to: "07:00",
  morning_brief: "07:30",
  brain: "claude_api",
  computer: "claude",
  computer_steps: 80,
  jobs: { routing: "claude", brief: "claude", news: "claude", sensitive: "claude" },
  mail_block: [],
  humor: "light",
  personality: "",
};

let pool: postgres.Sql | undefined;
export function sql(): postgres.Sql {
  const url = process.env.DATABASE_URL;
  if (!url) throw new Error("Set DATABASE_URL in server/.env (see docker-compose.yml)");
  return (pool ??= postgres(url, { onnotice: () => {} }));
}

/** Creates or updates the tables. Every statement in schema.sql is safe to repeat. */
export async function migrate() {
  await sql().unsafe(readFileSync(new URL("../schema.sql", import.meta.url), "utf8"));
}

/** Bearer token -> user. Tokens are looked up by hash; the owner is whoever DUOU_OWNER_EMAIL names. */
export async function authorize(header: string | undefined): Promise<User | { status: 401; error: string }> {
  const token = header?.match(/^Bearer (\S+)$/)?.[1];
  if (!token) return { status: 401, error: "Sign in first" };
  const [row] = await sql()<{ id: string; email: string }[]>`
    update sessions s set last_used = now() from users u
    where s.token_hash = ${hashToken(token)} and u.id = s.user_id
    returning u.id, u.email`;
  if (!row) return { status: 401, error: "Your sign-in expired. Sign in again." };
  return { id: row.id, email: row.email, owner: isOwner(row.email) };
}

export async function settings(userId: string): Promise<Settings> {
  const [row] = await sql()<{ settings: Partial<Settings> }[]>`select settings from users where id = ${userId}`;
  const s = row?.settings ?? {};
  // jobs and permissions added since the settings were saved
  return { ...DEFAULT_SETTINGS, ...s, jobs: { ...DEFAULT_SETTINGS.jobs, ...s.jobs }, permissions: { ...DEFAULT_SETTINGS.permissions, ...s.permissions } };
}

export async function ownsChat(userId: string, chatId: string) {
  const [row] = await sql()`select 1 from chats where id = ${chatId} and user_id = ${userId}`;
  return row !== undefined;
}

export interface Memory {
  facts: string[];
  threads: { chat_id?: string; title: string; summary: string; loose_end: string | null; updated_at: string; kept: boolean }[];
  /** Reminders still to come, one line each with its id. */
  reminders?: string[];
  /** What the Home brief shows now. */
  brief?: string[];
  /** Topics of Duou's own know-how; the methods themselves are read with recall_know_how. */
  know_how?: string[];
  /** Placeholder names of the user's saved secrets, like passwords.tamo.password; never the values. */
  secrets?: string[];
  /** Connected email accounts, as "label (address)". */
  mail?: string[];
  /** Watchers and scheduled tasks, one line each with its id. */
  watchers?: string[];
  /** Followed news topics, with what the user said about each. */
  news?: string[];
}

/** What goes into each turn's system message. Threads older than a month fade unless kept. */
export async function memory(userId: string): Promise<Memory> {
  const [facts, threads, know, reminders, [me]] = await Promise.all([
    sql()<{ text: string }[]>`select text from facts where user_id = ${userId} order by created_at desc limit 80`,
    sql()<Memory["threads"]>`
      select chat_id, title, summary, loose_end, updated_at::text, kept from threads
      where user_id = ${userId} and (kept or updated_at > now() - interval '30 days')
      order by updated_at desc limit 12`,
    sql()<{ topic: string }[]>`select topic from know_how where user_id = ${userId} order by updated_at desc limit 100`,
    sql()<{ id: string; at: Date; title: string }[]>`select id, at, title from reminders where user_id = ${userId} and not sent order by at limit 30`,
    sql()<{ brief: { text: string }[] | null }[]>`select brief from users where id = ${userId}`,
  ]);
  return {
    facts: facts.map((f) => f.text),
    threads,
    know_how: know.map((k) => k.topic),
    reminders: reminders.map((r) => `${r.id}: ${r.at.toISOString().slice(0, 16)} UTC, ${r.title}`),
    brief: (me?.brief ?? []).map((b) => b.text),
  };
}

/** Minutes since midnight in the user's local time, from the offset their phone last sent. */
export function localMinutes(offsetMin: number | null, now = new Date()) {
  const m = now.getUTCHours() * 60 + now.getUTCMinutes() + (offsetMin ?? 0);
  return ((m % 1440) + 1440) % 1440;
}
const hm = (s: string) => {
  const [h, m] = s.split(":").map(Number);
  return (h ?? 0) * 60 + (m ?? 0);
};

export function inQuietHours(s: Settings, offsetMin: number | null, now = new Date()) {
  if (!s.quiet_from || !s.quiet_to) return false;
  const t = localMinutes(offsetMin, now), from = hm(s.quiet_from), to = hm(s.quiet_to);
  return from <= to ? t >= from && t < to : t >= from || t < to;
}

export const isBriefTime = (s: Settings, offsetMin: number | null, now = new Date()) =>
  s.morning_brief !== null && localMinutes(offsetMin, now) === hm(s.morning_brief);

/** Logs what a model call cost, at list prices. Never fails the caller. */
export function recordSpend(userId: string | null, brain: string, job: string, cents: number) {
  if (!(cents > 0)) return;
  sql()`insert into spend (user_id, brain, job, cents) values (${userId}, ${brain}, ${job}, ${cents})`.catch((e) =>
    console.warn("[spend] not recorded", e instanceof Error ? e.message : e),
  );
}

/** The owner's picks in Settings → Advanced; they apply to everyone, since the server's keys pay for them. */
export async function ownerJobs(): Promise<Settings["jobs"]> {
  const owner = (process.env.DUOU_OWNER_EMAIL ?? "").split(",")[0]!.trim().toLowerCase();
  const [row] = await sql()<{ settings: Partial<Settings> | null }[]>`select settings from users where email = ${owner}`;
  return { ...DEFAULT_SETTINGS.jobs, ...(row?.settings?.jobs ?? {}) };
}

/** Only known keys, each with the type its default has (times may be null to turn them off). */
export function mergeSettings(current: Settings, patch: Record<string, unknown>): Settings {
  const out = { ...current } as unknown as Record<string, unknown>;
  for (const [k, def] of Object.entries(DEFAULT_SETTINGS)) {
    if (!(k in patch)) continue;
    const v = patch[k];
    const nullable = k === "quiet_from" || k === "quiet_to" || k === "morning_brief";
    const time = typeof v === "string" && /^\d{2}:\d{2}$/.test(v);
    if (k === "jobs" && v && typeof v === "object") {
      const jobs = { ...current.jobs };
      for (const [job, who] of Object.entries(v)) if (job in jobs && (who === "claude" || who === "openai" || (who === "my_claude" && job !== "news"))) jobs[job as keyof typeof jobs] = who;
      out[k] = jobs;
      continue;
    }
    if (k === "mail_block") {
      if (Array.isArray(v)) out[k] = [...new Set(v.filter((x) => typeof x === "string").map((x: string) => x.trim().toLowerCase().replace(/^@/, "")).filter(Boolean))].slice(0, 300);
      continue;
    }
    if (k === "humor") {
      if (HUMOR.includes(v as never)) out[k] = v;
      continue;
    }
    if (k === "personality") {
      if (typeof v === "string") out[k] = v.trim().slice(0, 600);
      continue;
    }
    if (k === "computer_steps") {
      if (typeof v === "number" && Number.isFinite(v)) out[k] = Math.min(1000, Math.max(20, Math.round(v)));
      continue;
    }
    if (k === "computer") {
      if (v === "claude" || v === "my_claude" || v === "openai") out[k] = v;
      continue;
    }
    if (k === "brain") {
      if (BRAINS.includes(v as never)) out[k] = v;
      continue;
    }
    if (nullable ? v === null || time : typeof v === typeof def && v !== null) out[k] = v;
  }
  return out as unknown as Settings;
}
