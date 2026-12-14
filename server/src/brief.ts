import type Anthropic from "@anthropic-ai/sdk";
import { createHash } from "node:crypto";
import { sql } from "./db.ts";
import { smallJson } from "./small.ts";

/** One sentence of the Home brief; a chip is something Duou offers to do, started with `prompt`. */
export interface Sentence {
  text: string;
  chip?: { label: string; prompt: string; chat_id?: string };
}

export interface BriefInput {
  local_now: string; // the user's local date and time, so "tomorrow" stays right
  open: { chat_id: string; title: string; summary: string; loose_end: string }[];
  reminders: { at: string; title: string }[];
  done: { chat_id: string; done: string; headline: string }[];
  news: { title: string; source: string; topic: string; link: string }[];
  mail: { sender: string; subject: string; why: string }[]; // new email the watcher judged important
  alerts?: { title: string; message: string }[]; // what the user's watchers and scheduled tasks found
}

const SCHEMA = {
  type: "object",
  properties: {
    sentences: {
      type: "array",
      items: {
        type: "object",
        properties: {
          text: { type: "string" },
          chip_label: { type: "string" },
          chip_prompt: { type: "string" },
          chat_id: { type: "string" },
        },
        required: ["text", "chip_label", "chip_prompt", "chat_id"],
        additionalProperties: false,
      },
    },
  },
  required: ["sentences"],
  additionalProperties: false,
};

const SYSTEM = `You write the home screen of Duou, a personal assistant app, as Duou speaking to its user.
Talk to the user directly as "you" ("You still need to…", "Your grades…"). The data often calls them by name or "the user"; never repeat that: no names, no third person for them.
Write up to four short sentences (under 22 words each) about what matters now, most important first, from the data given. Never add anything that isn't in the data.
Only include things the user actually has to do or decide, or is waiting on, that still matter: deadlines, replies owed, bookings, upcoming reminders, real news on topics they follow. Leave out one-time lookups and checks, including ones that failed or were never finished, like "your grades are still unchecked". Fewer sentences is better than filler; none at all is fine.
Each sentence may offer one thing Duou can do next:
- chip_label: two or three words, an action Duou would take, like "draft a reply", "the short version", "check again". Empty string for none.
- chip_prompt: the request the user would send to start it, self-contained, naming the specifics (titles, links, times), because it may start a new chat. Empty string for none.
- chat_id: the chat it continues, copied from the data, or empty string.
Important new email (mail) is worth a sentence when it needs the user, with a chip like "draft a reply" whose prompt names the sender and subject.
What the user's watchers and scheduled tasks found (alerts) is worth a sentence when it's something to act on, like a price drop or a release.
Mention reminders as plain facts ("I'll remind you about X at 14:27"), usually without a chip. Only the reminders list holds reminders still to come: a reminder or time written in a topic's summary or loose end is old news once local_now is past it, so never call it upcoming or "today"; say "today" only for dates equal to local_now's date. Calm, plain words, sentence case, no emoji, no exclamation marks.`;

export function briefKey(input: BriefInput) {
  return createHash("sha256").update(`v2${JSON.stringify(input)}`).digest("hex"); // bump when the prompt changes, so cached briefs are rewritten
}

export const isQuiet = (i: BriefInput) => !i.open.length && !i.reminders.length && !i.done.length && !i.news.length && !i.mail.length && !i.alerts?.length;

/** Returns the cached brief while its inputs are unchanged; otherwise has Haiku write a new one. */
export async function brief(client: Anthropic, userId: string, input: BriefInput, owner = false): Promise<Sentence[]> {
  if (isQuiet(input)) return [];
  const key = briefKey({ ...input, local_now: input.local_now.slice(0, 10) }); // same day, same data: reuse
  const [cached] = await sql()<{ brief: Sentence[] | null; brief_key: string | null }[]>`
    select brief, brief_key from users where id = ${userId}`;
  if (cached?.brief && cached.brief_key === key) return cached.brief;

  const text = await smallJson(client, "brief", { system: SYSTEM, input: JSON.stringify(input), schema: SCHEMA, maxTokens: 1024, owner }).catch((e) => {
    console.warn("[brief] writing failed, using plain lines", e instanceof Error ? e.message : e);
    return null;
  });
  if (text === null) return plain(input); // not cached, so the next open tries again
  const known = new Set([...input.open.map((o) => o.chat_id), ...input.done.map((d) => d.chat_id)]);
  const out = parseBrief(text, known);
  await sql()`update users set brief = ${sql().json(out as never)}, brief_key = ${key} where id = ${userId}`;
  return out;
}

const plain = (i: BriefInput): Sentence[] => [
  ...i.open.map((o) => ({ text: `${o.title}: ${o.loose_end}`, chip: { label: "pick it up", prompt: `Where are we with ${o.title}?`, chat_id: o.chat_id } })),
  ...i.reminders.map((r) => ({ text: `Reminder at ${r.at.slice(11, 16)}: ${r.title}` })),
].slice(0, 4);

/** Keeps well-formed sentences; drops chat ids Haiku didn't get from the data. */
export function parseBrief(text: string, knownChats: Set<string>): Sentence[] {
  const raw = (JSON.parse(text) as { sentences?: { text?: string; chip_label?: string; chip_prompt?: string; chat_id?: string }[] }).sentences ?? [];
  return raw
    .filter((s) => typeof s.text === "string" && s.text.trim())
    .slice(0, 4)
    .map((s) => ({
      text: s.text!.trim(),
      ...(s.chip_label?.trim() && s.chip_prompt?.trim()
        ? {
            chip: {
              label: s.chip_label.trim(),
              prompt: s.chip_prompt.trim(),
              ...(s.chat_id && knownChats.has(s.chat_id) ? { chat_id: s.chat_id } : {}),
            },
          }
        : {}),
    }));
}
