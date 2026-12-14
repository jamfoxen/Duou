// News for you: poll feeds, embed new items locally, shortlist against followed topics, let Haiku confirm from the
// headlines, then read the articles that passed and check them against what the user said they want.
import type Anthropic from "@anthropic-ai/sdk";
import { smallJson } from "./small.ts";
import { sql } from "./db.ts";
import { alertChat, notify } from "./push.ts";

export const DEFAULT_FEEDS = [
  "https://hnrss.org/frontpage",
  "https://www.theverge.com/rss/index.xml",
  "https://feeds.arstechnica.com/arstechnica/index",
  "https://techcrunch.com/feed/",
  "https://feeds.bbci.co.uk/news/world/rss.xml",
];

export interface FeedItem {
  id: string;
  title: string;
  link: string;
  summary: string;
  source: string;
  published: string;
}
// Embeddings run on this machine (all-MiniLM, ~25 MB, downloaded once on first use). No API key.
let extractor: Promise<(t: string[], o: object) => Promise<{ tolist(): number[][] }>> | undefined;
async function embed(texts: string[]): Promise<number[][]> {
  if (!texts.length) return [];
  extractor ??= import("@huggingface/transformers").then(
    (m) => m.pipeline("feature-extraction", "onnx-community/all-MiniLM-L6-v2-ONNX") as never,
  );
  return (await (await extractor)(texts, { pooling: "mean", normalize: true })).tolist();
}

/** Vectors are normalized, so the dot product is the cosine. */
export const cosine = (a: number[], b: number[]) => a.reduce((s, x, i) => s + x * (b[i] ?? 0), 0);

const ENTITIES: Record<string, string> = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", nbsp: " " };
const decode = (s: string) =>
  s.replace(/&(#x?[0-9a-f]+|\w+);/gi, (m, e: string) =>
    e[0] === "#" ? String.fromCodePoint(parseInt(e.slice(e[1] === "x" ? 2 : 1), e[1] === "x" ? 16 : 10)) : (ENTITIES[e] ?? m),
  );
// Feeds often escape their HTML, so decode, strip tags, then decode what the tags hid.
function clean(raw = "") {
  return decode(decode(raw.replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, "$1")).replace(/<[^>]+>/g, " "))
    .replace(/\s+/g, " ")
    .trim();
}
const tag = (xml: string, name: string) => xml.match(new RegExp(`<${name}(?:\\s[^>]*)?>([\\s\\S]*?)</${name}>`, "i"))?.[1];

/** RSS 2.0 and Atom, the parts we need. */
export function parseFeed(xml: string, source: string): FeedItem[] {
  const blocks = xml.match(/<item[\s>][\s\S]*?<\/item>|<entry[\s>][\s\S]*?<\/entry>/gi) ?? [];
  return blocks.flatMap((b) => {
    const atomLink =
      b.match(/<link[^>]*rel=["']alternate["'][^>]*href=["']([^"']+)["']/i)?.[1] ?? b.match(/<link[^>]*href=["']([^"']+)["']/i)?.[1];
    const link = clean(atomLink ?? tag(b, "link"));
    const title = clean(tag(b, "title"));
    if (!title || !/^https?:\/\//.test(link)) return [];
    const summary = clean(tag(b, "description") ?? tag(b, "summary") ?? tag(b, "content")).slice(0, 400);
    const published = clean(tag(b, "pubDate") ?? tag(b, "published") ?? tag(b, "updated") ?? "");
    return [{ id: clean(tag(b, "guid") ?? tag(b, "id")) || link, title, link, summary, source, published }];
  });
}

async function fetchFeed(url: string): Promise<FeedItem[]> {
  const res = await fetch(url, { signal: AbortSignal.timeout(15_000), headers: { "user-agent": "duou-news/1.0" } });
  if (!res.ok) throw new Error(`${url}: ${res.status}`);
  return parseFeed(await res.text(), new URL(url).hostname.replace(/^(www|feeds)\./, ""));
}

interface Candidate {
  userId: string;
  topic: string;
  /** What the user said they do and don't want from the topic. */
  notes: string;
  itemId: string;
  title: string;
  summary: string;
  link: string;
}

// A verdict for every entry, not a list of keepers: asked for a list, small models listed misses too, reason "Not about X".
const VERDICTS = {
  type: "object",
  properties: {
    verdicts: {
      type: "array",
      items: {
        type: "object",
        properties: { n: { type: "integer" }, fits: { type: "boolean" }, reason: { type: "string" } },
        required: ["n", "fits", "reason"],
        additionalProperties: false,
      },
    },
  },
  required: ["verdicts"],
  additionalProperties: false,
};
/** The entries a verdicts answer says fit, with its reasons. */
export function kept<T>(text: string, entries: T[]) {
  const verdicts = (JSON.parse(text) as { verdicts?: { n: number; fits: boolean; reason: string }[] }).verdicts ?? [];
  return verdicts.flatMap(({ n, fits, reason }) => (fits === true && entries[n] ? [{ ...entries[n], reason }] : []));
}

/** Haiku reads the embedding shortlist and keeps only real matches. */
async function confirm(client: Anthropic, pairs: Candidate[]) {
  if (!pairs.length) return [];
  const list = pairs.map((p, i) => `${i}. Topic: ${p.topic}${p.notes ? ` (they said: ${p.notes})` : ""}\n   Article: ${p.title}. ${p.summary.slice(0, 200)}`).join("\n");
  const text = await smallJson(client, "news", {
    system:
      "You filter a news feed for one person. Judge every numbered article: fits is true only if it is clearly about the topic they follow, not merely the same field or a passing mention, and fits what they said about it. Most articles don't fit. reason: under 12 words, why it fits (or doesn't).",
    input: list,
    maxTokens: 4096,
    schema: VERDICTS,
  });
  return kept(text, pairs);
}

// MiniLM scored a real hit ("Claude Opus 5.5" vs "new AI model releases") at 0.24 and a miss (MacBook) at 0.25: keep it loose, Haiku decides.
const SHORTLIST = 0.18;
const PER_TOPIC = 8;
/** Best candidates per topic among these items, by cosine of their embeddings. */
export function shortlist(
  items: { id: string; title: string; summary: string; link: string; vec: number[] }[],
  interests: { userId: string; topic: string; notes: string; vec: number[] }[],
): Candidate[] {
  return interests.flatMap((t) =>
    items
      .map((i) => ({ i, score: cosine(i.vec, t.vec) }))
      .filter((x) => x.score >= SHORTLIST)
      .sort((a, b) => b.score - a.score)
      .slice(0, PER_TOPIC)
      .map(({ i }) => ({ userId: t.userId, topic: t.topic, notes: t.notes, itemId: i.id, title: i.title, summary: i.summary, link: i.link })),
  );
}

/** An article page as plain text: the <article> when there is one, without scripts, styles and page chrome. */
export function pageText(html: string) {
  const part = html.match(/<article[\s>][\s\S]*<\/article>/i)?.[0] ?? html.match(/<body[\s>][\s\S]*<\/body>/i)?.[0] ?? html;
  return clean(part.replace(/<(script|style|noscript|svg|nav|header|footer|aside)[\s>][\s\S]*?<\/\1>/gi, " "));
}

async function articleText(url: string) {
  try {
    const res = await fetch(url, { signal: AbortSignal.timeout(10_000), headers: { "user-agent": "Mozilla/5.0 (compatible; duou-news/1.0)" } });
    if (!res.ok || !(res.headers.get("content-type") ?? "").includes("html")) return "";
    return pageText(await res.text()).slice(0, 3000);
  } catch {
    return ""; // paywalls and slow sites: the headline check stands
  }
}


/** Second look, at the articles themselves: does each really cover the topic the way its reader asked? */
async function verify(client: Anthropic, found: Awaited<ReturnType<typeof confirm>>) {
  const texts = new Map(await Promise.all([...new Set(found.map((f) => f.link))].map(async (l) => [l, await articleText(l)] as const)));
  const out: typeof found = [];
  for (let at = 0; at < found.length; at += 10) {
    const batch = found.slice(at, at + 10);
    try {
      const text = await smallJson(client, "news", {
        system:
          "You check news matches for one person before they get a notification. Each entry has the topic they follow, what they said they want from it (wants, may be empty) and the article's text (or its summary when the page couldn't be read). " +
          "Judge every entry: fits is true only if the article itself is mainly about the topic and fits what they want: if they asked for only some kind of news (like only releases), everything else doesn't fit, however related. reason: under 12 words.",
        input: JSON.stringify(batch.map((f, n) => ({ n, topic: f.topic, wants: f.notes, title: f.title, text: texts.get(f.link) || f.summary }))),
        maxTokens: 1500,
        schema: VERDICTS,
      });
      out.push(...kept(text, batch));
    } catch (e) {
      console.warn("[news] article check failed, keeping the headline matches", e instanceof Error ? e.message : e);
      out.push(...batch);
    }
  }
  return out;
}

/** Saves confirmed matches and tells each person about theirs (one notification per person per pass). */
async function record(found: Awaited<ReturnType<typeof confirm>>) {
  const fresh: typeof found = [];
  for (const m of found) {
    const [row] = await sql()`insert into news_matches (user_id, item_id, topic, reason)
      values (${m.userId}, ${m.itemId}, ${m.topic}, ${m.reason}) on conflict do nothing returning 1`;
    if (row) fresh.push(m);
  }
  for (const userId of new Set(fresh.map((m) => m.userId))) {
    const mine = [...new Map(fresh.filter((m) => m.userId === userId).map((m) => [m.itemId, m])).values()]; // an article two topics matched is one piece of news
    const more = mine.length > 1 ? ` (+${mine.length - 1} more)` : "";
    const top = mine[0]!;
    const sources = mine.slice(0, 5).map((m) => ({ name: m.title, meta: m.link }));
    void alertChat(userId, top.title, `${top.reason}${more}`, sources)
      .catch(() => "")
      .then((chat_id) => notify(userId, top.title, `${top.reason}${more}`, { kind: "news", chat_id }));
  }
}

/** One polling pass: read every feed anyone uses, store new items, match them against everyone's topics. */
export async function poll(client: Anthropic) {
  const extra = (await sql()<{ url: string }[]>`select distinct url from feeds`).map((f) => f.url);
  const fresh: (FeedItem & { vec: number[] })[] = [];
  for (const url of new Set([...DEFAULT_FEEDS, ...extra])) {
    try {
      const items = await fetchFeed(url);
      if (!items.length) continue;
      const known = new Set(
        (await sql()<{ id: string }[]>`select id from news_items where id in ${sql()(items.map((i) => i.id))}`).map((r) => r.id),
      );
      const [{ primed }] = await sql()<{ primed: boolean }[]>`select exists (select 1 from news_items where feed = ${url}) as primed`;
      const added = items.filter((i) => !known.has(i.id));
      if (!added.length) continue;
      const vecs = await embed(added.map((i) => `${i.title}. ${i.summary}`));
      for (const [n, i] of added.entries()) {
        await sql()`insert into news_items (id, feed, title, link, summary, source, published, embedding)
          values (${i.id}, ${url}, ${i.title}, ${i.link}, ${i.summary}, ${i.source}, ${i.published}, ${vecs[n]!})
          on conflict do nothing`;
      }
      // A feed's first read is its backlog, not news.
      if (primed) fresh.push(...added.map((i, n) => ({ ...i, vec: vecs[n]! })));
    } catch (e) {
      console.warn("[news]", e instanceof Error ? e.message : e);
    }
  }
  if (!fresh.length) return;
  const interests = await sql()<{ user_id: string; topic: string; notes: string; embedding: number[] }[]>`select user_id, topic, notes, embedding from interests`;
  const pairs = shortlist(fresh, interests.map((t) => ({ userId: t.user_id, topic: t.topic, notes: t.notes, vec: t.embedding })));
  await record(await verify(client, await confirm(client, pairs)));
  console.log(`[news] ${fresh.length} new items, ${pairs.length} shortlisted`);
}

/** Follow a topic, or change one they follow: its notes (undefined keeps the old ones) or, with rename, its name.
 * The last two days of items are searched right away. Says whether it changed a topic they already followed. */
export async function follow(client: Anthropic, userId: string, topic: string, feeds: string[] = [], notes?: string, rename?: string) {
  for (const url of feeds.filter((f) => /^https?:\/\/\S+$/.test(f)).slice(0, 10)) {
    await sql()`insert into feeds (user_id, url) values (${userId}, ${url}) on conflict do nothing`;
  }
  const [vec] = await embed([topic]);
  // "new Claude model release" and "new Claude model release (only launches)" are one topic: update it, don't add another.
  const same = (await sql()<{ topic: string; embedding: number[] }[]>`select topic, embedding from interests where user_id = ${userId}`).find(
    (t) => cosine(t.embedding, vec!) > 0.9,
  );
  if (same && !rename) topic = same.topic;
  if (rename && rename.toLowerCase() !== topic.toLowerCase()) {
    const [renamed] = await sql()`update interests set topic = ${rename}, embedding = ${(await embed([rename]))[0]!}
      where user_id = ${userId} and lower(topic) = lower(${topic}) returning 1`;
    if (!renamed) return { topic, existed: false, missing: true };
    await sql()`update news_matches set topic = ${rename} where user_id = ${userId} and lower(topic) = lower(${topic})`;
    topic = rename;
  }
  const [row] = await sql()<{ topic: string; notes: string; existed: boolean }[]>`insert into interests (user_id, topic, embedding, notes) values (${userId}, ${topic}, ${vec!}, ${notes ?? ""})
    on conflict (user_id, lower(topic)) do update set notes = coalesce(${notes ?? null}::text, interests.notes) returning topic, notes, (xmax <> 0) as existed`;
  // shortcut: compares in Node (a few hundred items x 384 floats); move to pgvector if items run into the tens of thousands.
  const recent = await sql()<{ id: string; title: string; summary: string; link: string; embedding: number[] }[]>`
    select id, title, summary, link, embedding from news_items where created_at > now() - interval '48 hours'`;
  const pairs = shortlist(recent.map((r) => ({ ...r, vec: r.embedding })), [{ userId, topic: row!.topic, notes: row!.notes, vec: vec! }]);
  await record(await verify(client, await confirm(client, pairs)));
  return { topic: row!.topic, existed: row!.existed, missing: false };
}

export const followed = (userId: string) =>
  sql()<{ topic: string; notes: string }[]>`select topic, notes from interests where user_id = ${userId} order by created_at`;

/** Whether there was such a topic to stop following. */
export async function unfollow(userId: string, topic: string) {
  return (await sql()`delete from interests where user_id = ${userId} and lower(topic) = lower(${topic}) returning 1`).length > 0;
}

export async function news(userId: string) {
  const [matches, topics] = await Promise.all([
    sql()<{ title: string; link: string; source: string; topic: string; reason: string; at: string }[]>`
      select * from (select distinct on (m.item_id) i.title, i.link, i.source, m.topic, m.reason, m.created_at::text as at
        from news_matches m join news_items i on i.id = m.item_id
        where m.user_id = ${userId} order by m.item_id, m.created_at desc) one_per_article
      order by at desc limit 40`,
    sql()<{ topic: string }[]>`select topic from interests where user_id = ${userId} order by created_at`,
  ]);
  return { topics: topics.map((t) => t.topic), matches: [...matches] };
}

export function startPolling(client: Anthropic, everyMs = 20 * 60_000) {
  const run = () => poll(client).catch((e) => console.warn("[news] poll failed", e));
  void run();
  return setInterval(run, everyMs);
}
