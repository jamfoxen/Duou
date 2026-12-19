// Watchers and scheduled tasks. A script watcher runs a command in the sandbox on a schedule and, when the output
// changes, a small model reads the user's criteria and decides whether it's worth a notification. A task is a whole
// Duou turn at a set time ("check the Roblox dev forum at 20:00"), once or on repeat.
import type Anthropic from "@anthropic-ai/sdk";
import { isOwner } from "./auth.ts";
import { sql, type User } from "./db.ts";
import { alertChat, notify } from "./push.ts";
import { logIn, type LoginInput } from "./login.ts";
import { secretFields, secretsVault, slug } from "./secrets.ts";
import { pcCheck } from "./link.ts";
import { bash } from "./sandbox.ts";
import { smallJson } from "./small.ts";
import { fill, makeVault, scrub, withCards } from "./vault.ts";

export interface Watcher {
  id: string;
  user_id: string;
  title: string;
  kind: "script" | "task";
  run: string;
  criteria: string;
  every_min: number | null;
  once: boolean;
  next_at: Date;
  last_output: string | null;
  last_error: string | null;
  /** The check, or the task, runs on the user's PC. */
  on_pc: boolean;
  /** What to do, as a request, once a script's criteria are met; then the watcher is done. */
  then_do: string;
  /** A saved login to sign in with again when the script fails, like an expired session. */
  relogin: (LoginInput & { login: string }) | null;
}

const MIN_EVERY = { script: 5, task: 30 };
const MIN_EVERY_PC = 1; // a check on the user's own PC costs nothing on the server: a finished download is noticed within a minute
const MAX_PER_USER = 30;
const KEEP_OUTPUT = 8000;

const str = (v: unknown) => (typeof v === "string" ? v.trim() : "");

/** The watch tool: create, update or delete one of the user's watchers. Returns what to tell the model. */
export async function watchTool(userId: string, input: Record<string, unknown>): Promise<string> {
  const action = str(input.action);
  const every = input.every_minutes == null ? undefined : Math.round(Number(input.every_minutes));
  const at = input.at == null ? undefined : new Date(str(input.at));
  if (at && Number.isNaN(at.getTime())) throw new Error("at must be an ISO time with offset");
  if (action === "delete") {
    const gone = await sql()`delete from watchers where id = ${uuid(input.id)} and user_id = ${userId} returning 1`;
    if (!gone.length) throw new Error("No watcher with that id. Check the ids in the context block.");
    return "Deleted.";
  }
  if (action === "update") {
    const [w] = await sql()<Watcher[]>`select * from watchers where id = ${uuid(input.id)} and user_id = ${userId}`;
    if (!w) throw new Error("No watcher with that id. Check the ids in the context block.");
    const next = {
      ...w,
      title: str(input.title) || w.title,
      run: str(input.run) || w.run,
      criteria: input.criteria == null ? w.criteria : str(input.criteria),
      on_pc: typeof input.on_pc === "boolean" ? input.on_pc : w.on_pc,
      then_do: input.then == null ? w.then_do : str(input.then),
      relogin: input.relogin == null ? w.relogin : await reloginOf(userId, input.relogin),
    };
    const everyMin = every === undefined ? w.every_min : every || null;
    checkWatch(next.kind, next.run, everyMin, next.on_pc, next.then_do);
    await sql()`update watchers set title = ${next.title}, run = ${next.run}, criteria = ${next.criteria}, every_min = ${everyMin},
      on_pc = ${next.on_pc}, then_do = ${next.then_do}, relogin = ${next.relogin ? sql().json(next.relogin as never) : null},
      once = ${typeof input.once === "boolean" ? input.once : w.once}, next_at = ${at ?? w.next_at},
      last_output = ${next.run === w.run ? w.last_output : null}, last_error = null
      where id = ${w.id}`;
    return "Updated.";
  }
  if (action !== "create") throw new Error("action must be create, update or delete");
  const kind = input.kind === "task" ? "task" : input.kind === "script" ? "script" : null;
  const title = str(input.title).slice(0, 100), run = str(input.run);
  if (!kind || !title) throw new Error("kind (script or task) and title are required");
  const onPc = input.on_pc === true, then = str(input.then);
  checkWatch(kind, run, every ?? null, onPc, then);
  const relogin = input.relogin == null ? null : await reloginOf(userId, input.relogin);
  if (relogin && (kind !== "script" || onPc)) throw new Error("relogin is for a script that runs in the sandbox");
  const [{ n }] = await sql()<{ n: number }[]>`select count(*)::int as n from watchers where user_id = ${userId}`;
  if (n >= MAX_PER_USER) throw new Error(`The user has ${MAX_PER_USER} watchers already. Ask which to delete first.`);
  const [row] = await sql()<{ id: string }[]>`insert into watchers (user_id, title, kind, run, criteria, every_min, once, next_at, on_pc, then_do, relogin)
    values (${userId}, ${title}, ${kind}, ${run}, ${str(input.criteria)}, ${every || null}, ${input.once === true}, ${at ?? new Date()}, ${onPc}, ${then},
      ${relogin ? sql().json(relogin as never) : null})
    returning id`;
  return `Created (id ${row!.id}).${at ? "" : " The first run is now: the result shows up within a minute."}`;
}

export function checkWatch(kind: "script" | "task", run: string, every: number | null, onPc = false, then = "") {
  if (!run) throw new Error("run is required: the bash command for a script, the request for a task");
  if (kind === "script" && !every) throw new Error("A script needs every_minutes");
  if (then && kind !== "script") throw new Error("then is for a script: what to do once its criteria are met");
  const min = onPc && kind === "script" ? MIN_EVERY_PC : MIN_EVERY[kind];
  if (every !== null && !(every >= min)) throw new Error(`every_minutes must be at least ${min} for a ${kind}${onPc ? " on the PC" : ""}`);
  if (every !== null && every > 60 * 24 * 31) throw new Error("every_minutes can be at most a month");
}

/** Checks the relogin input names a saved login with a website, so the watcher can't fail on it later. */
async function reloginOf(userId: string, v: unknown) {
  if (!v || typeof v !== "object") return null; // {} or false clears it
  const o = v as Record<string, unknown>;
  const login = str(o.login), url = str(o.url), state = str(o.state);
  if (!login || !url || !state) throw new Error("relogin needs login, url and state, like log_in");
  if (!(await savedLogin(userId, login))) throw new Error(`No saved login called ${login}.`);
  return { login, url, state };
}

const savedLogin = async (userId: string, label: string) =>
  (await secretFields(userId, "passwords", label)) ?? (await secretFields(userId, "passwords", slug(label)));

// A bad id would fail the uuid cast in Postgres; this one matches nothing instead.
const uuid = (v: unknown) => (/^[0-9a-f-]{36}$/i.test(str(v)) ? str(v) : "00000000-0000-0000-0000-000000000000");

/** For the context block, so Duou can refine or stop them. */
export async function watcherLines(userId: string) {
  const rows = await sql()<Watcher[]>`select * from watchers where user_id = ${userId} order by created_at`;
  return rows.map((w) => {
    const when = w.every_min ? `every ${w.every_min} min` : "once";
    const next = w.next_at.toISOString().slice(0, 16).replace("T", " ");
    const extra = [w.on_pc && "runs on the user's PC", w.criteria && `alert when: ${w.criteria}`, w.then_do && `then: ${w.then_do.slice(0, 300)}`, w.relogin && `signs in again with ${w.relogin.login} when it fails`, w.once && "stops after its first alert", w.last_error && `last run failed: ${w.last_error.slice(0, 160)}`];
    return `[${w.id}] ${w.title} (${w.kind}, ${when}, next ${next} UTC). ${w.kind === "script" ? "Command" : "Request"}: ${w.run.slice(0, 300)}${extra.filter(Boolean).map((e) => `. ${e}`).join("")}`;
  });
}

const JUDGE = {
  type: "object",
  properties: { alert: { type: "boolean" }, message: { type: "string" } },
  required: ["alert", "message"],
  additionalProperties: false,
};

const JUDGE_SYSTEM = `You decide whether a change one of Duou's watchers saw is worth a phone notification for its user.
You get the watcher's title, what the user wants to hear about (criteria), the previous output and the new one.
alert is true only when the new output meets the criteria (or, with no criteria, holds a change the user would clearly want to know about). Changes in timestamps, counters, ads, ordering or formatting are not worth it. On the first check there is nothing to compare: alert only if it already meets the criteria.
message: under 20 words, what changed, with the specifics (a price, a version, a name). Empty when not alerting.`;

type RunTurn = (user: User, chatMessage: string, onChat: (chatId: string) => void, where?: "cloud" | "pc") => Promise<string>;

const running = new Set<string>();

/** One watcher run. Exported for tests; the schedule calls it through tick. */
export async function runWatcher(client: Anthropic, w: Watcher, runTurn: RunTurn) {
  const [u] = await sql()<{ email: string }[]>`select email from users where id = ${w.user_id}`;
  if (!u) return;
  const user = { id: w.user_id, email: u.email, owner: isOwner(u.email) };
  let alerted = false;
  let failed = null as string | null;
  let output = w.last_output;
  if (w.kind === "task") {
    let chatId = "";
    const ask = `[A scheduled task the user set up earlier, "${w.title}". They aren't watching this chat: answer for a notification.]\n${w.run}${w.criteria ? `\nWhat they care about: ${w.criteria}` : ""}`;
    const headline = await runTurn(user, ask, (id) => (chatId = id), w.on_pc ? "pc" : "cloud").catch((e) => {
      failed = e instanceof Error ? e.message : String(e);
      return "";
    });
    await alert(w, headline || "I couldn't finish this one. Open the chat to see how far I got.", chatId);
    alerted = true;
  } else {
    // The command is saved with placeholders like &keys.github.value&: fill them only to run it, and hide them in what it prints.
    const vault = withCards(await secretsVault(w.user_id).catch(() => makeVault({})), new Set());
    const run = fill(w.run, vault) as string;
    let r = w.on_pc ? await pcCheck(w.user_id, run, 120) : await bash(w.user_id, run, 120);
    // Failed with a saved login to use: the session likely expired. Sign in again and run it once more.
    if (r && "code" in r && r.code !== 0 && w.relogin) {
      const login = await savedLogin(w.user_id, w.relogin.login);
      const l = login ? await logIn(w.user_id, login, w.relogin) : { text: `The saved login ${w.relogin.login} is gone.`, error: true };
      r = l.error ? { code: 1, output: `Signing in again failed: ${l.text}` } : await bash(w.user_id, run, 120);
    }
    if (r) r = "ok" in r ? { ...r, text: scrub(r.text, vault) } : { ...r, output: scrub(r.output, vault) };
    // The PC is off or Duou is closed there: nothing to judge, try again next time.
    if (!r) return void (await sql()`update watchers set next_at = now() + make_interval(mins => ${w.every_min}) where id = ${w.id}`);
    if ("ok" in r ? !r.ok : r.code !== 0) failed = "ok" in r ? r.text.slice(-300) : `exit ${r.code}: ${r.output.slice(-300)}`;
    else {
      output = ("ok" in r ? r.text : r.output).slice(-KEEP_OUTPUT);
      if (output !== w.last_output) {
        const text = await smallJson(client, "sensitive", {
          system: JUDGE_SYSTEM,
          input: JSON.stringify({ title: w.title, criteria: w.criteria || "(none given)", previous: w.last_output ?? "(this is the first check)", new: output }),
          schema: JUDGE,
          maxTokens: 300,
          owner: user.owner,
        });
        const j = JSON.parse(text) as { alert?: boolean; message?: string };
        if (j.alert && w.then_do) {
          // Waited long enough: carry out what the user asked for, where the check ran.
          let chatId = "";
          const ask = `[A watcher the user set up earlier, "${w.title}", saw what it was waiting for: ${j.message ?? ""}. They aren't watching this chat: do this, then answer for a notification. What the check printed:\n${output.slice(-3000)}]\n${w.then_do}`;
          const headline = await runTurn(user, ask, (id) => (chatId = id), w.on_pc ? "pc" : "cloud").catch((e) => {
            failed = e instanceof Error ? e.message : String(e);
            return "";
          });
          await alert({ ...w, kind: "task" }, headline || "I couldn't finish this one. Open the chat to see how far I got.", chatId);
          alerted = true;
        } else if (j.alert) {
          await alert(w, j.message?.trim() || "Something changed", "");
          alerted = true;
        }
      }
    }
  }
  // Done for good: a one-time task, or a one-shot watcher that has alerted.
  if (!w.every_min || (w.once && alerted)) return void (await sql()`delete from watchers where id = ${w.id}`);
  await sql()`update watchers set last_output = ${output}, last_error = ${failed}, last_run = now(),
    next_at = now() + make_interval(mins => ${w.every_min}) where id = ${w.id}`;
}

async function alert(w: Watcher, message: string, chatId: string) {
  await sql()`insert into watch_alerts (user_id, title, message) values (${w.user_id}, ${w.title}, ${message})`;
  // A plain alert gets its own chat too, so tapping it opens a thread to ask about it.
  chatId ||= await alertChat(w.user_id, w.title, message, [{ name: "Watcher", meta: w.kind === "script" ? w.run.slice(0, 200) : w.title }]);
  await notify(w.user_id, w.title, message, { kind: w.kind === "task" ? "done" : "watch", chat_id: chatId });
}

/** Once a minute: start what's due. A run that takes long isn't started again until it's over. */
export async function tick(client: Anthropic, runTurn: RunTurn) {
  const due = await sql()<Watcher[]>`select * from watchers where next_at <= now() order by next_at limit 20`;
  for (const w of due.filter((w) => !running.has(w.id))) {
    running.add(w.id);
    void runWatcher(client, w, runTurn)
      .catch(async (e) => {
        console.warn(`[watch] ${w.title} failed`, e instanceof Error ? e.message : e);
        // Try again later rather than every minute.
        await sql()`update watchers set last_error = ${e instanceof Error ? e.message : String(e)}, next_at = now() + interval '30 minutes' where id = ${w.id}`.catch(() => {});
      })
      .finally(() => running.delete(w.id));
  }
}
