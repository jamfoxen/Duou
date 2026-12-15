// Email: several accounts per user over IMAP and SMTP with app passwords (sealed like secrets), an inbox
// watcher that only bothers a model with mail that isn't bulk, and the email tool's search, read, draft and send.
import type Anthropic from "@anthropic-ai/sdk";
import { ImapFlow } from "imapflow";
import { simpleParser } from "mailparser";
import nodemailer from "nodemailer";
import MailComposer from "nodemailer/lib/mail-composer/index.js";
import { isOwner } from "./auth.ts";
import { mergeSettings, settings, sql } from "./db.ts";
import { alertChat, notify } from "./push.ts";
import { seal, slug, unseal } from "./secrets.ts";
import { smallJson } from "./small.ts";

export interface Account {
  id: string;
  user_id: string;
  label: string;
  address: string;
  imap_host: string;
  smtp_host: string;
  smtp_port: number;
  password: string; // sealed
  last_uid: string | null;
  uid_validity: string | null;
}

// shortcut: hosts for common providers only; others type theirs in. Outlook.com is missing on purpose:
// Microsoft turned off app passwords for it, so it needs OAuth, which Duou doesn't do yet.
const PRESETS: Record<string, { imap: string; smtp: string; port: number }> = {
  "gmail.com": { imap: "imap.gmail.com", smtp: "smtp.gmail.com", port: 465 },
  "googlemail.com": { imap: "imap.gmail.com", smtp: "smtp.gmail.com", port: 465 },
  "icloud.com": { imap: "imap.mail.me.com", smtp: "smtp.mail.me.com", port: 587 },
  "me.com": { imap: "imap.mail.me.com", smtp: "smtp.mail.me.com", port: 587 },
  "yahoo.com": { imap: "imap.mail.yahoo.com", smtp: "smtp.mail.yahoo.com", port: 465 },
};

const imap = (a: Pick<Account, "imap_host" | "address" | "password">) =>
  new ImapFlow({ host: a.imap_host, port: 993, secure: true, auth: { user: a.address, pass: unseal(a.password) }, logger: false });

/** Opens the account, runs `fn`, and always logs out. */
async function withImap<T>(a: Account, fn: (c: ImapFlow) => Promise<T>): Promise<T> {
  const c = imap(a);
  await c.connect();
  try {
    return await fn(c);
  } finally {
    await c.logout().catch(() => {});
  }
}

/** Adds an account after a test login, so a wrong password shows up now instead of in the watcher. */
export async function addAccount(userId: string, b: { label?: string; address?: string; password?: string; imap_host?: string; smtp_host?: string; smtp_port?: number }) {
  // Changing an account: whatever is left blank keeps its current value, the app password included.
  const [old] = b.label ? await sql()<Account[]>`select * from mail_accounts where user_id = ${userId} and label = ${slug(b.label)}` : [];
  const address = (b.address?.trim() || old?.address || "").toLowerCase();
  const password = (b.password ?? "").replace(/\s/g, "") || (old ? unseal(old.password) : ""); // app passwords are shown in groups with spaces
  const label = slug(b.label || address.split("@")[0] || "");
  if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(address) || !password || !label) throw new Error("An address, its app password and a name are needed.");
  const preset = PRESETS[address.split("@")[1]!];
  const imap_host = b.imap_host?.trim() || (old?.address === address ? old.imap_host : preset?.imap);
  const smtp_host = b.smtp_host?.trim() || (old?.address === address ? old.smtp_host : preset?.smtp);
  const smtp_port = b.smtp_port || (old?.address === address ? old.smtp_port : preset?.port) || 465;
  if (!imap_host || !smtp_host) throw new Error("I don't know this provider's servers: fill in the IMAP and SMTP servers.");
  const sealed = seal(password);
  const c = imap({ imap_host, address, password: sealed });
  let next: number, validity: string;
  try {
    await c.connect();
    const box = await c.mailboxOpen("INBOX", { readOnly: true });
    [next, validity] = [box.uidNext, String(box.uidValidity)];
  } catch (e) {
    const why = (e as { responseText?: string }).responseText || (e instanceof Error ? e.message : String(e)); // the server's own words beat "Command failed"
    throw new Error(`Couldn't sign in to ${address}: ${why}. Use an app password, not your normal one.`);
  } finally {
    await c.logout().catch(() => {});
  }
  // Starts from now: the watcher only looks at mail that arrives after this.
  await sql()`insert into mail_accounts (user_id, label, address, imap_host, smtp_host, smtp_port, password, last_uid, uid_validity)
    values (${userId}, ${label}, ${address}, ${imap_host}, ${smtp_host}, ${smtp_port}, ${sealed}, ${next - 1}, ${validity})
    on conflict (user_id, label) do update set address = excluded.address, imap_host = excluded.imap_host, smtp_host = excluded.smtp_host,
      smtp_port = excluded.smtp_port, password = excluded.password, last_uid = excluded.last_uid, uid_validity = excluded.uid_validity, last_error = null`;
  return label;
}

export const listAccounts = (userId: string) =>
  sql()<{ label: string; address: string; checked_at: Date | null; last_error: string | null }[]>`
    select label, address, checked_at, last_error from mail_accounts where user_id = ${userId} order by created_at`;

export const deleteAccount = (userId: string, label: string) => sql()`delete from mail_accounts where user_id = ${userId} and label = ${label}`;

const accounts = (userId: string) => sql()<Account[]>`select * from mail_accounts where user_id = ${userId} order by created_at`;

// ---- The watcher's filter -------------------------------------------------------------------------------

const CRITICAL = /secur|alert|suspicious|sign.?in|log.?in|password|verif|payment|declined|failed|overdue|past due|suspend|locked|deadline|urgent|expir|cancel|refund|fraud|final notice/i;

/** Newsletters, marketing and notifications label themselves in their headers; the user's muted senders count too. */
export function isBulk(headers: string, from: string, muted: string[]): boolean {
  if (isMuted(from, muted)) return true;
  return /^(list-unsubscribe|list-id):/im.test(headers) || /^precedence:\s*(bulk|list|junk)/im.test(headers);
}

export function isMuted(from: string, muted: string[]) {
  const f = from.toLowerCase();
  return muted.some((m) => m && (f === m || f.endsWith(`@${m}`) || f.endsWith(`.${m}`)));
}

/** The email tool's mute: adds a sender or domain to Settings → Email's muted list. Returns what was muted. */
export async function muteSender(userId: string, sender: string) {
  const who = sender.trim().toLowerCase().replace(/^.*<([^>]+)>.*$/, "$1").replace(/^@/, "");
  if (!/^([^\s@]+@)?[^\s@]+\.[^\s@]+$/.test(who)) throw new Error("sender must be a domain like example.com or an email address");
  const s = await settings(userId);
  const merged = mergeSettings(s, { mail_block: [...s.mail_block, who] });
  await sql()`update users set settings = ${sql().json(merged as never)} where id = ${userId}`;
  return who;
}

/** Bulk mail still gets through when its subject sounds like something the user mustn't miss. */
export const isCritical = (subject: string) => CRITICAL.test(subject);

const TRIAGE = {
  type: "object",
  properties: {
    items: {
      type: "array",
      items: {
        type: "object",
        properties: { i: { type: "integer" }, important: { type: "boolean" }, why: { type: "string" } },
        required: ["i", "important", "why"],
        additionalProperties: false,
      },
    },
  },
  required: ["items"],
  additionalProperties: false,
};

const TRIAGE_SYSTEM = `You sort new email for a busy person. For each one, important is true only if they need to act, reply or know soon: a real person writing to them, a deadline, a bill or payment problem, a security warning, a booking or delivery that needs them. Receipts, confirmations, notifications and promotions are not important unless something went wrong.
muted: true means the user asked for no alerts from this sender. It got through only because the subject sounds urgent: important only if it's a real security or money problem for them (a sign-in they may not have made, a charge, a payment that failed), not account clean-up, expiring offers or reminders.
why: under 16 words, what it is and what they'd do, like "Tomas asks if Friday 18:00 still works; needs a reply". Empty when not important.`;

/** One pass over every account: new mail since last time, filtered, triaged, and the important ones notified. */
export async function pollMail(client: Anthropic) {
  for (const a of await sql()<(Account & { email: string })[]>`select m.*, u.email from mail_accounts m join users u on u.id = m.user_id`) {
    try {
      await checkAccount(client, a, isOwner(a.email));
      await sql()`update mail_accounts set checked_at = now(), last_error = null where id = ${a.id}`;
    } catch (e) {
      await sql()`update mail_accounts set checked_at = now(), last_error = ${e instanceof Error ? e.message : String(e)} where id = ${a.id}`;
    }
  }
}

async function checkAccount(client: Anthropic, a: Account, owner: boolean) {
  const muted = (await settings(a.user_id)).mail_block ?? [];
  const kept: { uid: number; from: string; name: string; subject: string; muted: boolean; snippet: string }[] = [];
  let last = Number(a.last_uid ?? 0);
  await withImap(a, async (c) => {
    const box = await c.mailboxOpen("INBOX", { readOnly: true });
    if (String(box.uidValidity) !== a.uid_validity) {
      // The server renumbered the mailbox: start over from now rather than re-reading it all.
      await sql()`update mail_accounts set uid_validity = ${String(box.uidValidity)}, last_uid = ${box.uidNext - 1} where id = ${a.id}`;
      return;
    }
    if (box.uidNext - 1 <= last) return;
    const fresh: { uid: number; from: string; name: string; subject: string; muted: boolean }[] = [];
    for await (const m of c.fetch(`${last + 1}:*`, { uid: true, envelope: true, headers: ["list-unsubscribe", "list-id", "precedence"] }, { uid: true })) {
      if (m.uid <= last) continue; // "n:*" always returns the newest message, even an old one
      const from = m.envelope?.from?.[0];
      const subject = m.envelope?.subject ?? "";
      if (isBulk(m.headers?.toString() ?? "", from?.address ?? "", muted) && !isCritical(subject)) continue;
      fresh.push({ uid: m.uid, from: from?.address ?? "", name: from?.name || from?.address || "", subject, muted: isMuted(from?.address ?? "", muted) });
    }
    for (const f of fresh.slice(-20)) {
      const msg = await c.fetchOne(String(f.uid), { source: true }, { uid: true });
      const parsed = msg && msg.source ? await simpleParser(msg.source) : null;
      kept.push({ ...f, snippet: (parsed?.text ?? "").replace(/\s+/g, " ").slice(0, 600) });
    }
    last = box.uidNext - 1;
  });
  if (kept.length) {
    const text = await smallJson(client, "sensitive", {
      system: TRIAGE_SYSTEM,
      input: JSON.stringify(kept.map((k, i) => ({ i, from: `${k.name} <${k.from}>`, subject: k.subject, ...(k.muted ? { muted: true } : {}), text: k.snippet }))),
      schema: TRIAGE,
      maxTokens: 1500,
      owner,
    });
    for (const t of (JSON.parse(text) as { items: { i: number; important: boolean; why: string }[] }).items ?? []) {
      const k = kept[t.i];
      if (!k || !t.important) continue;
      await sql()`insert into mail_alerts (account_id, user_id, uid, sender, address, subject, why)
        values (${a.id}, ${a.user_id}, ${k.uid}, ${k.name}, ${k.from.toLowerCase()}, ${k.subject}, ${t.why}) on conflict do nothing`;
      const chat_id = await alertChat(a.user_id, k.name, t.why || k.subject, [{ name: `${k.name} <${k.from}>`, meta: `${a.label}, email uid ${k.uid}: ${k.subject}` }]).catch(() => "");
      await notify(a.user_id, k.name, t.why || k.subject, { kind: "mail", chat_id });
    }
  }
  await sql()`update mail_accounts set last_uid = ${last} where id = ${a.id}`;
  await checkReplies(a);
}

/**
 * Alerts the user has answered since, from any device: the email is marked answered, or Sent holds mail to that
 * sender from after it arrived. Those stop showing on Home.
 */
async function checkReplies(a: Account) {
  const open = await sql()<{ uid: string; address: string; at: Date }[]>`select uid, address, at from mail_alerts
    where account_id = ${a.id} and not replied and address is not null and at > now() - interval '2 days'`;
  if (!open.length) return;
  const replied = new Set<string>();
  await withImap(a, async (c) => {
    await c.mailboxOpen("INBOX", { readOnly: true });
    for await (const m of c.fetch(open.map((o) => Number(o.uid)), { uid: true, flags: true }, { uid: true }))
      if (m.flags?.has("\\Answered")) replied.add(String(m.uid));
    // Gmail's web and phone apps don't always set Answered, so look in Sent too.
    const sent = (await c.list()).find((b) => b.specialUse === "\\Sent")?.path;
    if (!sent) return;
    await c.mailboxOpen(sent, { readOnly: true });
    for (const o of open.filter((o) => !replied.has(String(o.uid)))) {
      const hits = (await c.search({ to: o.address, since: o.at }, { uid: true })) || [];
      if (!hits.length) continue;
      // SEARCH SINCE only knows dates: check the time, so an earlier mail that day doesn't count.
      for await (const m of c.fetch(hits, { uid: true, envelope: true }, { uid: true }))
        if (m.envelope?.date && new Date(m.envelope.date) >= o.at) replied.add(String(o.uid));
    }
  });
  if (replied.size) await sql()`update mail_alerts set replied = true where account_id = ${a.id} and uid in ${sql()([...replied])}`;
}

export function startMailWatch(client: Anthropic, everyMs = 5 * 60_000) {
  // A check still going (slow mail server or model) isn't started again: both would alert on the same mail.
  let running = false;
  const run = () => {
    if (running) return;
    running = true;
    void pollMail(client)
      .catch((e) => console.warn("[mail] poll failed", e))
      .finally(() => (running = false));
  };
  run();
  return setInterval(run, everyMs);
}

// ---- The email tool -------------------------------------------------------------------------------------

async function pick(userId: string, label: unknown): Promise<Account> {
  const all = await accounts(userId);
  if (!all.length) throw new Error("No email accounts are connected. The user can add one in Settings → Email.");
  const a = label ? all.find((x) => x.label === String(label)) : all.length === 1 ? all[0] : undefined;
  if (!a) throw new Error(`Say which account: ${all.map((x) => x.label).join(", ")}.`);
  return a;
}

const who = (l?: { name?: string; address?: string }[]) => (l ?? []).map((x) => (x.name ? `${x.name} <${x.address}>` : x.address)).join(", ");

export async function searchMail(userId: string, input: Record<string, unknown>) {
  const all = input.account ? [await pick(userId, input.account)] : await accounts(userId);
  if (!all.length) throw new Error("No email accounts are connected. The user can add one in Settings → Email.");
  const limit = Math.min(Math.max(Number(input.limit) || 10, 1), 25);
  const q = typeof input.query === "string" ? input.query.trim() : "";
  const out: string[] = [];
  for (const a of all) {
    await withImap(a, async (c) => {
      await c.mailboxOpen("INBOX", { readOnly: true });
      const gmail = a.imap_host === "imap.gmail.com";
      const query = { ...(q ? (gmail ? { gmraw: q } : { or: [{ subject: q }, { from: q }, { body: q }] }) : { all: true }), ...(input.unread_only ? { seen: false } : {}) };
      const uids = ((await c.search(query, { uid: true })) || []).slice(-limit);
      if (!uids.length) return void out.push(`[${a.label}] nothing found`);
      for await (const m of c.fetch(uids, { uid: true, envelope: true, flags: true }, { uid: true }))
        out.push(`[${a.label}] uid ${m.uid} · ${m.envelope?.date ? new Date(m.envelope.date).toISOString().slice(0, 16) : ""} · ${who(m.envelope?.from)} · ${m.envelope?.subject ?? ""}${m.flags?.has("\\Seen") ? "" : " · unread"}${m.flags?.has("\\Answered") ? " · replied" : ""}`);
    });
  }
  return out.join("\n");
}

export async function readMail(userId: string, input: Record<string, unknown>) {
  const a = await pick(userId, input.account);
  return withImap(a, async (c) => {
    await c.mailboxOpen("INBOX", { readOnly: true });
    const m = await c.fetchOne(String(input.uid), { source: true }, { uid: true });
    if (!m || !m.source) throw new Error("No email with that uid in the inbox.");
    const p = await simpleParser(m.source);
    const to = (v: typeof p.to) => (Array.isArray(v) ? v.map((x) => x.text).join(", ") : (v?.text ?? ""));
    return [
      `From: ${p.from?.text ?? ""}`,
      `To: ${to(p.to)}`,
      p.cc ? `Cc: ${to(p.cc)}` : "",
      `Date: ${p.date?.toISOString() ?? ""}`,
      `Subject: ${p.subject ?? ""}`,
      p.attachments.length ? `Attachments: ${p.attachments.map((x) => x.filename).join(", ")}` : "",
      "",
      (p.text ?? "").slice(0, 8000),
    ]
      .filter((l, i) => l || i === 6)
      .join("\n");
  });
}

/** What send and draft build: a reply keeps the thread by pointing at the original's Message-ID. */
async function compose(a: Account, input: Record<string, unknown>) {
  let subject = String(input.subject ?? "");
  let refs: { inReplyTo?: string; references?: string } = {};
  if (input.reply_to_uid) {
    const orig = await withImap(a, async (c) => {
      await c.mailboxOpen("INBOX", { readOnly: true });
      return c.fetchOne(String(input.reply_to_uid), { envelope: true }, { uid: true });
    });
    const id = orig && orig.envelope?.messageId;
    if (id) refs = { inReplyTo: id, references: id };
    if (!subject) subject = `Re: ${(orig && orig.envelope?.subject) || ""}`;
  }
  return { from: a.address, to: String(input.to ?? ""), cc: input.cc ? String(input.cc) : undefined, subject, text: String(input.body ?? ""), ...refs };
}

export async function draftMail(userId: string, input: Record<string, unknown>) {
  const a = await pick(userId, input.account);
  const raw = await new MailComposer(await compose(a, input)).compile().build();
  return withImap(a, async (c) => {
    const drafts = (await c.list()).find((b) => b.specialUse === "\\Drafts")?.path ?? "Drafts";
    await c.append(drafts, raw, ["\\Draft", "\\Seen"]);
    return `Saved to ${drafts} in ${a.address}. The user can open it in their email app to send.`;
  });
}

/** The details the user approves before a send. */
export async function previewSend(userId: string, input: Record<string, unknown>) {
  const a = await pick(userId, input.account);
  const m = await compose(a, input);
  return { account: a, mail: m, text: `From: ${m.from}\nTo: ${m.to}${m.cc ? `\nCc: ${m.cc}` : ""}\nSubject: ${m.subject}\n\n${m.text}` };
}

export async function sendMail(a: Account, mail: Awaited<ReturnType<typeof compose>>) {
  if (!mail.to.includes("@")) throw new Error("to needs at least one email address.");
  const t = nodemailer.createTransport({ host: a.smtp_host, port: a.smtp_port, secure: a.smtp_port === 465, auth: { user: a.address, pass: unseal(a.password) } });
  // shortcut: Gmail files what SMTP sends under Sent by itself; other providers may not keep a copy. Append to Sent if that matters.
  const r = await t.sendMail(mail);
  return `Sent from ${a.address} to ${mail.to} (${r.messageId}).`;
}
