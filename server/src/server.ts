import Anthropic from "@anthropic-ai/sdk";
import { createReadStream } from "node:fs";
import { readFile, stat } from "node:fs/promises";
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { join } from "node:path";
import QRCode from "qrcode";
import { brief } from "./brief.ts";
import { decide, Forbidden, isBusy, phoneDone, runningPrompt, runTurn, stopTurn, waiting, type TurnRequest } from "./chat.ts";
import { checkPassword, checkSignup, failed, hashPassword, hashToken, lockedOut, newToken } from "./auth.ts";
import { authorize, mergeSettings, migrate, ownerJobs, ownsChat, settings, sql, type User } from "./db.ts";
import { addAccount, deleteAccount, listAccounts, startMailWatch } from "./mail.ts";
import { news, startPolling } from "./news.ts";
import { OPENAI_MODEL } from "./openai.ts";
import { claudeLogin, finishClaudeLogin, mcp, startClaudeLogin, subscriptionUsage } from "./cli.ts";
import { linkResult, openLink, parseDevice, userStopped } from "./link.ts";
import { addDevice, notify } from "./push.ts";
import { startSchedule } from "./schedule.ts";
import { deleteSecret, KINDS, listSecrets, saveSecret, slug, type Kind } from "./secrets.ts";
import { tick as watchTick } from "./watch.ts";

await migrate(); // fails at startup, not on the first request, if Postgres isn't reachable
const client = new Anthropic();
const PORT = Number(process.env.PORT ?? 8787);
// Localhost only: the phone reaches it through `adb reverse` or your Cloudflare tunnel.
const HOST = process.env.HOST ?? "127.0.0.1";

async function readJson(req: IncomingMessage, limit = 1_000_000): Promise<Record<string, unknown>> {
  let body = "";
  for await (const chunk of req) {
    body += chunk;
    if (body.length > limit) throw new Error("That's too big to send");
  }
  const parsed: unknown = JSON.parse(body || "{}");
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) throw new Error("expected an object");
  return parsed as Record<string, unknown>;
}

function json(res: ServerResponse, status: number, body: unknown) {
  res.writeHead(status, { "content-type": "application/json" }).end(JSON.stringify(body));
}

const str = (v: unknown) => (typeof v === "string" ? v : undefined);

async function chat(req: IncomingMessage, res: ServerResponse, user: User) {
  // Photos are downscaled on the phone; 20 MB leaves room for a few of them and a PDF.
  const body = await readJson(req, 20_000_000);
  if (typeof body.message !== "string" || !body.message.trim()) return json(res, 400, { error: "message is required" });
  if (body.chat_id != null && typeof body.chat_id !== "string") return json(res, 400, { error: "chat_id must be a string" });
  if (body.attachments != null && !Array.isArray(body.attachments)) return json(res, 400, { error: "attachments must be a list" });
  if (body.where != null && body.where !== "cloud" && body.where !== "pc") return json(res, 400, { error: "where must be cloud or pc" });

  res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
  const ac = new AbortController();
  // Cloudflare cuts responses that stay silent ~100 s; long tasks can, so send an SSE comment now and then.
  const ping = setInterval(() => !res.destroyed && res.write(": ping\n\n"), 25_000);
  res.on("close", () => {
    clearInterval(ping);
    ac.abort();
  });
  let chatId = typeof body.chat_id === "string" ? body.chat_id : "";
  const send = (e: Record<string, unknown>) => {
    if (e.type === "chat") chatId = String(e.chat_id);
    if (!res.destroyed && !res.writableEnded) res.write(`data: ${JSON.stringify(e)}\n\n`);
  };
  try {
    const headline = await runTurn(client, user, body as unknown as TurnRequest, send, ac.signal);
    // Every reply also comes as a notification to the kind of device that asked, so one read later still shows as
    // unread (the launcher's dot, the PC's tray). Apps in front don't show it: Firebase keeps it from a phone app
    // that's open, and the PC app skips it while its window has focus.
    const to = parseDevice((body.context as { device?: unknown } | undefined)?.device)?.kind;
    if (headline) void notify(user.id, "Duou finished", headline, { kind: "done", chat_id: chatId }, { to });
    // Seen live, so it isn't news on Home: "done while you were away" is only what finished after the phone left.
    if (!ac.signal.aborted) await sql()`update users set last_seen = now() where id = ${user.id}`.catch(() => {});
  } catch (e) {
    console.error(e);
    send({
      type: "error",
      message:
        e instanceof Forbidden ? e.message
        : e instanceof Anthropic.APIError ? `Claude API error (${e.status})`
        : e instanceof Error && /^(I can read|OpenAI|Claude Code)/.test(e.message) ? e.message
        : "Something broke on the server.",
    });
    send({ type: "done" });
  }
  res.end();
}

/** Home: what's waiting on you, a short brief Duou writes from your open topics, reminders and news, and what finished. */
async function home(user: User) {
  const [[me], open, reminders, done, feed, mail, jobs, alerts] = await Promise.all([
    sql()<{ tz_offset_min: number | null }[]>`select tz_offset_min from users where id = ${user.id}`,
    sql()<{ chat_id: string; title: string; summary: string; loose_end: string }[]>`
      select chat_id, title, summary, loose_end from threads
      where user_id = ${user.id} and loose_end is not null and updated_at > now() - interval '14 days'
      order by updated_at desc limit 4`,
    sql()<{ at: Date; title: string }[]>`select at, title from reminders
      where user_id = ${user.id} and not sent and at < now() + interval '2 days' order by at limit 4`,
    sql()<{ chat_id: string; prompt: string; answer: { done?: string; headline?: string } }[]>`
      select t.chat_id, t.prompt, t.answer from turns t join users u on u.id = t.user_id
      where t.user_id = ${user.id} and t.answer is not null
        and t.created_at > coalesce(u.last_seen, now() - interval '1 day')
      order by t.created_at desc limit 10`,
    news(user.id),
    sql()<{ sender: string; subject: string; why: string }[]>`select sender, subject, why from mail_alerts
      where user_id = ${user.id} and not replied and at > now() - interval '2 days' order by at desc limit 4`,
    ownerJobs(),
    sql()<{ title: string; message: string }[]>`select title, message from watch_alerts
      where user_id = ${user.id} and at > now() - interval '2 days' order by at desc limit 4`,
  ]);
  const offset = me?.tz_offset_min ?? 0;
  const local = (d: Date) => new Date(d.getTime() + offset * 60_000).toISOString().slice(0, 16).replace("T", " ");
  const finished = done.map((t) => ({ chat_id: t.chat_id, done: t.answer.done ?? t.prompt, headline: t.answer.headline ?? "" }));
  const matches = feed.matches.slice(0, 4);
  const sentences = await brief(client, user.id, {
    local_now: local(new Date()),
    open: [...open],
    reminders: reminders.map((r) => ({ at: local(r.at), title: r.title })),
    done: finished,
    news: matches.map((m) => ({ title: m.title, source: m.source, topic: m.topic, link: m.link })),
    // Email is sensitive: it only goes into the brief when the brief's model may read it.
    mail: jobs.brief !== "openai" || jobs.sensitive === "openai" ? [...mail] : [],
    alerts: jobs.brief !== "openai" || jobs.sensitive === "openai" ? [...alerts] : [], // watchers may read private pages too
  }, user.owner);
  await sql()`update users set last_seen = now() where id = ${user.id}`;
  return { approvals: waiting(user.id), brief: sentences, done: finished, news: matches };
}

async function exportAll(user: User) {
  const id = user.id;
  const [[profile], facts, chats, turns, threads, reminders, feeds, interests, news_matches, know_how, spend, secrets, mail_accounts, watchers, watch_alerts] = await Promise.all([
    sql()`select email, settings, created_at from users where id = ${id}`,
    sql()`select text, created_at from facts where user_id = ${id}`,
    sql()`select id, "where", model, title, created_at from chats where user_id = ${id}`,
    sql()`select chat_id, prompt, answer, steps, created_at from turns where user_id = ${id} order by id`,
    sql()`select chat_id, title, summary, loose_end, kept, updated_at from threads where user_id = ${id}`,
    sql()`select at, title, sent from reminders where user_id = ${id}`,
    sql()`select url from feeds where user_id = ${id}`,
    sql()`select topic, notes, created_at from interests where user_id = ${id}`,
    sql()`select item_id, topic, reason, created_at from news_matches where user_id = ${id}`,
    sql()`select topic, how, updated_at from know_how where user_id = ${id}`,
    sql()`select brain, job, cents, at from spend where user_id = ${id} order by at`,
    sql()`select kind, label, updated_at from secrets where user_id = ${id}`, // names only: an export file shouldn't carry passwords
    sql()`select label, address, imap_host, smtp_host, created_at from mail_accounts where user_id = ${id}`,
    sql()`select title, kind, run, criteria, every_min, once, next_at, last_run, created_at from watchers where user_id = ${id}`,
    sql()`select title, message, at from watch_alerts where user_id = ${id} order by at`,
  ]);
  return { exported_at: new Date().toISOString(), profile, facts, chats, turns, threads, reminders, feeds, interests, news_matches, know_how, spend, secrets, mail_accounts, watchers, watch_alerts };
}

async function signIn(res: ServerResponse, userId: string) {
  const token = newToken();
  await sql()`insert into sessions (token_hash, user_id) values (${hashToken(token)}, ${userId})`;
  return json(res, 200, { token });
}

// app/build.sh release puts the builds here (server/downloads, mounted into the container).
const DOWNLOADS = process.env.DUOU_DOWNLOADS ?? new URL("../downloads", import.meta.url).pathname;

const route = async (req: IncomingMessage, res: ServerResponse) => {
  const { method } = req;
  const url = new URL(req.url ?? "/", "http://x");
  if (method === "GET" && url.pathname === "/health") return json(res, 200, { ok: true });
  // The installer and the app builds it fetches: public, like any app download. `curl -fsSL <server>/install.sh | bash`
  if (method === "GET" && url.pathname === "/install.sh") {
    const host = String(req.headers["x-forwarded-host"] ?? req.headers.host ?? "");
    if (!/^[\w.:-]+$/.test(host)) return json(res, 400, { error: "bad host" });
    const proto = req.headers["x-forwarded-proto"] === "http" || /^(localhost|127\.|192\.168\.)/.test(host) ? "http" : "https";
    // The phone app's link as a QR code to scan, drawn here so the PC needs nothing extra.
    const build = (await readFile(join(DOWNLOADS, "version"), "utf8").catch(() => "")).split(" ")[0]?.trim() ?? "";
    const qr = await QRCode.toString(`${proto}://${host}/download/duou.apk?v=${build}`, { type: "terminal", small: true });
    const script = (await readFile(new URL("../bin/install.sh", import.meta.url), "utf8")).replaceAll("__SERVER__", `${proto}://${host}`).replace("__QR__", qr.trimEnd());
    return void res.writeHead(200, { "content-type": "text/x-shellscript; charset=utf-8" }).end(script);
  }
  const download = url.pathname.match(/^\/download\/(duou-linux-x64\.tar\.gz|duou\.apk|version)$/);
  if (method === "GET" && download) {
    const file = join(DOWNLOADS, download[1]!);
    const size = await stat(file).then((s) => s.size).catch(() => -1);
    if (size < 0) return json(res, 404, { error: "Not released yet: run app/build.sh release" });
    // no-store: Cloudflare caches .apk files by default, and then hands out the build before last.
    res.writeHead(200, { "content-type": download[1] === "version" ? "text/plain" : "application/octet-stream", "content-length": size, "cache-control": "no-store" });
    return void createReadStream(file).pipe(res);
  }
  // Claude Code calling Duou's tools mid-turn; the random token in the path is the turn's own key.
  const mcpPath = url.pathname.match(/^\/mcp\/([0-9a-f]{48})$/);
  if (mcpPath) {
    if (method !== "POST") return json(res, 405, { error: "POST only" });
    const msg = await readJson(req);
    // A tool call can outlast a computer task: stream it, pinging, so Claude Code's fetch never waits 5 minutes for headers.
    if (msg.method === "tools/call" && String(req.headers.accept).includes("text/event-stream")) {
      res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache" });
      const ping = setInterval(() => res.write(": ping\n\n"), 20_000);
      try {
        const r = await mcp(mcpPath[1]!, msg);
        res.end(r.body === undefined ? "" : `event: message\ndata: ${JSON.stringify(r.body)}\n\n`);
      } finally {
        clearInterval(ping);
      }
      return;
    }
    const r = await mcp(mcpPath[1]!, msg);
    return r.body === undefined ? void res.writeHead(r.status).end() : json(res, r.status, r.body);
  }

  if (method === "POST" && url.pathname === "/auth/signup") {
    const b = await readJson(req);
    const problem = checkSignup(b.email, b.password);
    if (problem) return json(res, 400, { error: problem });
    const email = (b.email as string).toLowerCase();
    const [u] = await sql()<{ id: string }[]>`insert into users (email, password_hash)
      values (${email}, ${await hashPassword(b.password as string)}) on conflict (email) do nothing returning id`;
    if (!u) return json(res, 409, { error: "There's already an account for that email. Sign in instead." });
    return signIn(res, u.id);
  }
  if (method === "POST" && url.pathname === "/auth/login") {
    const b = await readJson(req);
    const email = String(b.email ?? "").toLowerCase();
    if (lockedOut(email)) return json(res, 429, { error: "Too many tries. Wait 15 minutes." });
    const [u] = await sql()<{ id: string; password_hash: string }[]>`select id, password_hash from users where email = ${email}`;
    if (!u || !(await checkPassword(String(b.password ?? ""), u.password_hash))) {
      failed(email);
      return json(res, 401, { error: "Wrong email or password" });
    }
    return signIn(res, u.id);
  }

  const user = await authorize(req.headers.authorization);
  if ("status" in user) return json(res, user.status, { error: user.error });

  if (method === "POST" && url.pathname === "/chat") return chat(req, res, user);
  if (method === "POST" && url.pathname === "/auth/logout") {
    const device = str((await readJson(req)).device);
    await sql()`delete from sessions where token_hash = ${hashToken(req.headers.authorization!.slice(7))}`;
    if (device) await sql()`delete from devices where token = ${device} and user_id = ${user.id}`;
    return json(res, 200, { ok: true });
  }

  if (method === "GET" && url.pathname === "/me") {
    return json(res, 200, { email: user.email, owner: user.owner, settings: await settings(user.id), gpt: OPENAI_MODEL !== "" });
  }
  if (method === "PUT" && url.pathname === "/settings") {
    const merged = mergeSettings(await settings(user.id), await readJson(req));
    await sql()`update users set settings = ${sql().json(merged as never)} where id = ${user.id}`;
    return json(res, 200, merged);
  }
  if (method === "GET" && url.pathname === "/spend") {
    if (!user.owner) return json(res, 403, { error: "Only the owner sees what this Duou spends" });
    const rows = await sql()<{ brain: string; cents: number }[]>`
      select brain, sum(cents)::float8 as cents from spend where at > now() - interval '30 days' group by brain`;
    return json(res, 200, Object.fromEntries(rows.map((r) => [r.brain, r.cents])));
  }
  // My Claude's login, from Settings: no docker compose exec needed. Owner only, like the subscription itself.
  if (url.pathname === "/claude/login" || url.pathname === "/claude/login/code") {
    if (!user.owner) return json(res, 403, { error: "Only the owner's Claude login is on this server" });
    try {
      if (method === "GET" && url.pathname === "/claude/login") return json(res, 200, await claudeLogin());
      if (method === "POST" && url.pathname === "/claude/login") return json(res, 200, await startClaudeLogin());
      if (method === "POST") {
        const code = (str((await readJson(req)).code) ?? "").trim();
        if (!code || code.length > 500) return json(res, 400, { error: "Paste the code Claude showed you" });
        return json(res, 200, await finishClaudeLogin(code));
      }
    } catch (e) {
      return json(res, 502, { error: e instanceof Error ? e.message : "The login failed" });
    }
  }
  if (method === "GET" && url.pathname === "/usage") {
    if (!user.owner) return json(res, 403, { error: "Only the owner's Claude login is on this server" });
    const u = await subscriptionUsage();
    return json(res, 200, { session: u.session, week: u.week });
  }
  if (method === "GET" && url.pathname === "/home") return json(res, 200, await home(user));
  if (method === "GET" && url.pathname === "/news") return json(res, 200, await news(user.id));

  if (method === "GET" && url.pathname === "/memory") {
    const [facts, threads] = await Promise.all([
      sql()`select text, created_at from facts where user_id = ${user.id} order by created_at desc`,
      sql()`select chat_id, title, summary, loose_end, kept, updated_at from threads
        where user_id = ${user.id} order by updated_at desc limit 100`,
    ]);
    return json(res, 200, { facts, threads });
  }
  if (url.pathname === "/facts" && (method === "POST" || method === "DELETE")) {
    const text = str((await readJson(req)).text)?.trim();
    if (!text) return json(res, 400, { error: "text is required" });
    if (method === "POST") await sql()`insert into facts (user_id, text) values (${user.id}, ${text}) on conflict do nothing`;
    else await sql()`delete from facts where user_id = ${user.id} and text = ${text}`;
    return json(res, 200, { ok: true });
  }
  if (url.pathname === "/mail") {
    if (method === "GET") return json(res, 200, { accounts: await listAccounts(user.id) });
    const b = await readJson(req);
    if (method === "DELETE") {
      await deleteAccount(user.id, str(b.label) ?? "");
      return json(res, 200, { ok: true });
    }
    if (method === "POST") {
      try {
        return json(res, 200, { ok: true, label: await addAccount(user.id, b as never) });
      } catch (e) {
        return json(res, 400, { error: e instanceof Error ? e.message : "Couldn't add it" });
      }
    }
  }
  if (url.pathname === "/secrets") {
    try {
      if (method === "GET") return json(res, 200, { secrets: await listSecrets(user.id) });
      const b = await readJson(req);
      const kind = b.kind as Kind, label = slug(str(b.label) ?? "");
      if (!KINDS.includes(kind) || !label) return json(res, 400, { error: "kind (billing, passwords, addresses or keys) and label are required" });
      if (method === "DELETE") {
        await deleteSecret(user.id, kind, label);
        return json(res, 200, { ok: true });
      }
      if (method === "PUT") {
        const raw = b.fields && typeof b.fields === "object" ? Object.entries(b.fields as Record<string, unknown>) : [];
        const fields = Object.fromEntries(
          raw.map(([k, v]) => [slug(k), typeof v === "string" ? v.trim() : ""]).filter(([k, v]) => k && v && v.length <= 1000),
        );
        if (!Object.keys(fields).length || raw.length > 12) return json(res, 400, { error: "fields: 1 to 12 named text values" });
        await saveSecret(user.id, kind, label, fields, b.merge === true);
        return json(res, 200, { ok: true, label });
      }
    } catch (e) {
      // Most likely DUOU_SECRET_KEY is missing; the message says what to set.
      return json(res, 503, { error: e instanceof Error ? e.message : "Secrets aren't available" });
    }
  }
  if (method === "PATCH" && url.pathname === "/threads") {
    const b = await readJson(req);
    const chatId = str(b.chat_id);
    if (!chatId || (typeof b.kept !== "boolean" && b.done !== true)) return json(res, 400, { error: "chat_id and kept or done are required" });
    // done: the user wrapped it up themselves, so it stops being a loose end on Home and in On my mind.
    if (b.done === true) await sql()`update threads set loose_end = null where chat_id = ${chatId} and user_id = ${user.id}`;
    else await sql()`update threads set kept = ${b.kept as boolean} where chat_id = ${chatId} and user_id = ${user.id}`;
    return json(res, 200, { ok: true });
  }

  const chatPath = url.pathname.match(/^\/chats\/([\w-]+)$/);
  if (method === "DELETE" && chatPath) {
    // Its turns and topic go with it (cascade), so the Home brief stops mentioning it.
    await sql()`delete from chats where id = ${chatPath[1]!} and user_id = ${user.id}`;
    return json(res, 200, { ok: true });
  }
  if (method === "GET" && chatPath) {
    if (!(await ownsChat(user.id, chatPath[1]!))) return json(res, 404, { error: "No such chat" });
    const [turns, [chat]] = await Promise.all([
      sql()`select prompt, answer, steps, created_at from turns where chat_id = ${chatPath[1]!} order by id`,
      sql()<{ where: string }[]>`select "where" from chats where id = ${chatPath[1]!}`,
    ]);
    const id = chatPath[1]!;
    // Mid-turn: what it's on and what it waits for, so an app that opens it now can show it and the approval.
    return json(res, 200, {
      turns,
      where: chat?.where ?? "cloud",
      busy: isBusy(id),
      prompt: runningPrompt(id),
      approvals: waiting(user.id).filter((a) => a.chat_id === id),
    });
  }

  if (method === "POST" && url.pathname === "/chat/stop") {
    const chatId = str((await readJson(req)).chat_id);
    if (!chatId || !(await ownsChat(user.id, chatId))) return json(res, 404, { error: "No such chat" });
    return json(res, 200, { stopped: await stopTurn(user.id, chatId) });
  }
  if (method === "POST" && url.pathname === "/approve") {
    const b = await readJson(req);
    const chatId = str(b.chat_id), id = str(b.id);
    if (!chatId || !id) return json(res, 400, { error: "chat_id and id are required" });
    if (!(await ownsChat(user.id, chatId))) return json(res, 404, { error: "Nothing waiting on that" });
    return decide(chatId, id, b.allow === true) ? json(res, 200, { ok: true }) : json(res, 404, { error: "Nothing waiting on that" });
  }
  if (method === "POST" && url.pathname === "/phone") {
    const b = await readJson(req);
    const chatId = str(b.chat_id), id = str(b.id);
    if (!chatId || !id) return json(res, 400, { error: "chat_id and id are required" });
    if (!(await ownsChat(user.id, chatId))) return json(res, 404, { error: "Nothing waiting on that" });
    return phoneDone(chatId, id, b.ok === true, str(b.text) ?? "") ? json(res, 200, { ok: true }) : json(res, 404, { error: "Nothing waiting on that" });
  }
  if (method === "GET" && url.pathname === "/link") {
    let device;
    try {
      device = parseDevice(JSON.parse(url.searchParams.get("device") ?? "null"));
    } catch {
      // falls through to the 400
    }
    if (!device) return json(res, 400, { error: "device is required" });
    return openLink(req, res, user.id, device);
  }
  if (method === "POST" && url.pathname === "/link/result") {
    const b = await readJson(req, 8_000_000); // a screenshot
    const id = str(b.id);
    if (!id) return json(res, 400, { error: "id is required" });
    return linkResult(user.id, id, b.ok === true, (str(b.text) ?? "").slice(0, 40_000), str(b.jpeg)) ? json(res, 200, { ok: true }) : json(res, 404, { error: "Nothing waiting on that" });
  }
  if (method === "POST" && url.pathname === "/link/stop") {
    const session = str((await readJson(req)).session);
    return session && userStopped(user.id, session) ? json(res, 200, { ok: true }) : json(res, 404, { error: "No such session" });
  }
  if (method === "POST" && url.pathname === "/device") {
    const token = str((await readJson(req)).token);
    if (!token || token.length > 4096) return json(res, 400, { error: "token is required" });
    await addDevice(user.id, token);
    return json(res, 200, { ok: true });
  }
  if (method === "GET" && url.pathname === "/export") return json(res, 200, await exportAll(user));
  if (method === "DELETE" && url.pathname === "/account") {
    // Every table cascades from users. Managed Agents sessions stay in the Claude Console until deleted there.
    await sql()`delete from users where id = ${user.id}`;
    return json(res, 200, { ok: true });
  }

  json(res, 404, { error: "Not found" });
};

createServer(async (req, res) => {
  try {
    await route(req, res);
  } catch (e) {
    console.error(e);
    if (!res.headersSent) json(res, 400, { error: e instanceof Error ? e.message : "Bad request" });
    else res.end();
  }
}).listen(PORT, HOST, () => console.log(`Duou server on http://${HOST}:${PORT}`));
startPolling(client);
startMailWatch(client);
startSchedule();
// Watchers and scheduled tasks run a whole turn with no phone on the line: approvals go out as notifications.
const headless = async (user: User, message: string, onChat: (chatId: string) => void, where: "cloud" | "pc" = "cloud") => {
  const [u] = await sql()<{ tz_offset_min: number | null }[]>`select tz_offset_min from users where id = ${user.id}`;
  const off = u?.tz_offset_min ?? 0, abs = Math.abs(off);
  const now = `${new Date(Date.now() + off * 60_000).toISOString().slice(0, 19)}${off < 0 ? "-" : "+"}${String(Math.floor(abs / 60)).padStart(2, "0")}:${String(abs % 60).padStart(2, "0")}`;
  const gone = new AbortController();
  gone.abort();
  return runTurn(client, user, { message, context: { now }, where }, (e) => e.type === "chat" && onChat(String(e.chat_id)), gone.signal);
};
setInterval(() => void watchTick(client, headless).catch((e) => console.warn("[watch]", e instanceof Error ? e.message : e)), 60_000);
