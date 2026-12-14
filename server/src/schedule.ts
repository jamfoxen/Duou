// Once a minute: due reminders, and each person's morning brief at their chosen local time.
import { DEFAULT_SETTINGS, isBriefTime, localMinutes, sql, type Settings } from "./db.ts";
import { notify } from "./push.ts";
import { isOwner } from "./auth.ts";
import { claudeLogin } from "./cli.ts";

async function reminders() {
  // Claimed in one statement, so a slow push never sends twice.
  const due = await sql()<{ user_id: string; title: string; chat_id: string | null }[]>`
    update reminders set sent = true where id in (select id from reminders where not sent and at <= now() limit 50)
    returning user_id, title, chat_id`;
  for (const r of due) void notify(r.user_id, "Reminder", r.title, { kind: "reminder", chat_id: r.chat_id ?? "" }, { urgent: true });
}

/** "2 things still open: Dinner on Friday, Berlin trip. 3 news matches." Null when there's nothing to say. */
export function briefText(open: string[], newsCount: number) {
  const parts = [];
  if (open.length) parts.push(`${open.length === 1 ? "1 thing" : `${open.length} things`} still open: ${open.join(", ")}.`);
  if (newsCount) parts.push(`${newsCount} new ${newsCount === 1 ? "article" : "articles"} on topics you follow.`);
  return parts.length ? parts.join(" ") : null;
}

async function briefs(now = new Date()) {
  const users = await sql()<{ id: string; settings: Partial<Settings>; tz_offset_min: number | null; last_brief: string | null }[]>`
    select id, settings, tz_offset_min, last_brief::text from users where tz_offset_min is not null`;
  for (const u of users) {
    const s = { ...DEFAULT_SETTINGS, ...u.settings };
    if (s.paused || !isBriefTime(s, u.tz_offset_min, now)) continue;
    const today = new Date(now.getTime() + u.tz_offset_min! * 60_000).toISOString().slice(0, 10);
    if (u.last_brief === today) continue;
    await sql()`update users set last_brief = ${today} where id = ${u.id}`;
    const [open, [fresh]] = await Promise.all([
      sql()<{ title: string }[]>`select title from threads where user_id = ${u.id} and loose_end is not null
        and updated_at > now() - interval '14 days' order by updated_at desc limit 3`,
      sql()<{ n: number }[]>`select count(*)::int as n from news_matches where user_id = ${u.id} and created_at > now() - interval '1 day'`,
    ]);
    const text = briefText(open.map((t) => t.title), fresh?.n ?? 0);
    if (text) void notify(u.id, localMinutes(u.tz_offset_min, now) < 720 ? "Morning" : "Your brief", text, { kind: "brief" });
  }
}

/** A day before the owner's Claude subscription login runs out, one warning. */
let expiryChecked = 0;
async function claudeExpiry(now = Date.now()) {
  if (now - expiryChecked < 3600_000) return; // asking Claude Code starts a process: hourly is plenty
  expiryChecked = now;
  const { expires } = await claudeLogin();
  const left = typeof expires === "string" ? new Date(expires).getTime() - now : NaN;
  if (!(left > 0 && left < 24 * 3600_000)) return;
  const owners = (await sql()<{ id: string; email: string; warned_expiry: string | null }[]>`select id, email, warned_expiry from users`).filter((u) => isOwner(u.email));
  for (const u of owners.filter((u) => u.warned_expiry !== String(expires))) {
    await sql()`update users set warned_expiry = ${String(expires)} where id = ${u.id}`;
    void notify(u.id, "Claude login runs out tomorrow", "Sign in again in Settings under My Claude, or chats on your subscription stop working.", { kind: "brief" }, { urgent: true });
  }
}

export function startSchedule() {
  // /temp chats are gone a day after their last message.
  // Alert chats nobody wrote in go after a week.
  const temp = () =>
    sql()`delete from chats where (temp and updated_at < now() - interval '1 day')
      or (alert is not null and created_at < now() - interval '7 days' and (select count(*) from turns where chat_id = chats.id) <= 1)`;
  const tick = () =>
    Promise.all([reminders(), briefs(), temp(), claudeExpiry()]).catch((e) => console.warn("[schedule]", e instanceof Error ? e.message : e));
  void tick();
  return setInterval(tick, 60_000);
}
