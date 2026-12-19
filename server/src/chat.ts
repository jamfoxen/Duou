import Anthropic from "@anthropic-ai/sdk";
import { randomUUID } from "node:crypto";
import { COMPLEX_MODEL, COMPUTER, COMPUTER_SYSTEM, DEFAULT_MODEL, ownTools, PRICES, SYSTEM_PROMPT, TOOLS, type Brain, type Call, type Image, type ToolResult } from "./agent.ts";
import { cliTurn } from "./cli.ts";
import { memory, ownerJobs, recordSpend, settings, sql, type Memory, type Settings, type User } from "./db.ts";
import { follow, followed, unfollow } from "./news.ts";
import { closeOpenAI, OPENAI_MODEL, openaiBrain, openaiMessage } from "./openai.ts";
import { notify } from "./push.ts";
import { bash, readImage, stopCommands } from "./sandbox.ts";
import { smallJson } from "./small.ts";
import { draftMail, listAccounts, muteSender, previewSend, readMail, searchMail, sendMail } from "./mail.ts";
import { watcherLines, watchTool } from "./watch.ts";
import { secretFields, secretsVault, slug } from "./secrets.ts";
import { logIn } from "./login.ts";
import { fill, locationVault, mergeVaults, scrub, withCards, type Vault } from "./vault.ts";

import { computerAgent, computerTool, describe, pcOpen, devicesTool, parseDevice, pcBash, releaseComputers, startComputer, whereText, type Device } from "./link.ts";

export type Send = (event: Record<string, unknown>) => void;
type Msg = Anthropic.Beta.BetaMessageParam;
type Block = Anthropic.Beta.BetaContentBlockParam;

/** What the app knows that the server can't: its clock, place, device, and files picked for this message. */
export interface PhoneContext {
  now?: string;
  timezone?: string;
  device?: unknown; // see parseDevice
  location?: { lat?: number; lon?: number; accuracy_m?: number };
}
export interface Attachment {
  name: string;
  media_type: string;
  data: string; // base64
}
export interface TurnRequest {
  chat_id?: string | null;
  message: string;
  attachments?: Attachment[];
  context?: PhoneContext;
  /** Where this chat's commands run, when the user switched it: the sandbox or their PC. */
  where?: "cloud" | "pc";
}

export class Forbidden extends Error {}

const pending = new Map<string, { resolve: (allow: boolean) => void; userId: string; chatId: string; id: string; title: string; detail: string }>();
const busy = new Map<string, string>(); // chat id → the message it's working on
const stopped = new Set<string>();

/** The user closed the chat mid-turn: end it, kill what it's running, and turn down what it's waiting on. */
/** Whether a turn is still running in this chat, like after the phone locked mid-turn. Cleared only once the turn is saved. */
export const isBusy = (chatId: string) => busy.has(chatId);
/** The message a running turn is on, for an app that opens the chat mid-turn. */
export const runningPrompt = (chatId: string) => busy.get(chatId);

export async function stopTurn(userId: string, chatId: string) {
  if (!busy.has(chatId)) return false;
  stopped.add(chatId);
  for (const p of [...pending.values()]) if (p.chatId === chatId) p.resolve(false);
  await stopCommands(userId); // shortcut: also stops the account's commands in its other chats; per-chat process groups if that matters
  return true;
}
const phoneCalls = new Map<string, (result: { ok: boolean; text: string }) => void>();
const PHONE_TIMEOUT_MS = 30_000;
const APPROVAL_TIMEOUT_MS = 5 * 60_000;
const BUDGET_CENTS = Number(process.env.DUOU_SESSION_BUDGET_CENTS ?? 200);
const MAX_ROUNDS = 40;
// Older context gets summarized past this, well under the models' 1M window: keeps long chats cheap and quick.
const COMPACT_AT = 200_000;
const IMAGE_TYPES = new Set(["image/jpeg", "image/png", "image/gif", "image/webp"]);

/** Approvals still waiting on this user, for Home. */
export function waiting(userId: string) {
  return [...pending.values()].filter((p) => p.userId === userId).map(({ chatId, id, title, detail }) => ({ chat_id: chatId, id, title, detail }));
}

/** Resolves an approval the phone answered. Callers check the chat is theirs first. */
export function decide(chatId: string, id: string, allow: boolean) {
  const p = pending.get(`${chatId}:${id}`);
  p?.resolve(allow);
  return p !== undefined;
}

/** Hands back what the phone did with a phone tool call. Callers check the chat is theirs first. */
export function phoneDone(chatId: string, id: string, ok: boolean, text: string) {
  const done = phoneCalls.get(`${chatId}:${id}`);
  done?.({ ok, text: text.slice(0, 4000) });
  return done !== undefined;
}

interface Chat {
  id: string;
  model: string;
  /** Claude API messages, or OpenAI input items for a GPT chat. */
  messages: unknown[];
  /** Claude Code's session, for chats run on the owner's subscription. */
  session: string | null;
  cost: number;
  /** Started with /temp: nothing about it is kept after it's closed. */
  temp: boolean;
  /** Opened from a notification: what it said. */
  alert?: string | null;
  /** Where its commands run: cloud (the sandbox) or pc. */
  where: string;
}

const isGpt = (model: string) => OPENAI_MODEL !== "" && model === OPENAI_MODEL;

/** A chat keeps the model family it started with, since each stores its history in its own shape. */
async function openChat(client: Anthropic, user: User, req: TurnRequest, prefs: Settings, temp: boolean): Promise<Chat> {
  if (req.chat_id) {
    const [row] = await sql()<{ model: string; messages: unknown[]; cli_session: string | null; cost_cents: number; temp: boolean; where: string; alert: string | null }[]>`
      select model, messages, cli_session, cost_cents, temp, "where", alert from chats where id = ${req.chat_id} and user_id = ${user.id}`;
    if (!row) throw new Forbidden("That chat isn't yours");
    // /temp partway through: what was kept of this chat goes too.
    if (temp && !row.temp) {
      await sql().begin((tx) => [
        tx`update chats set temp = true where id = ${req.chat_id!}`,
        tx`delete from turns where chat_id = ${req.chat_id!}`,
        tx`delete from threads where chat_id = ${req.chat_id!}`,
      ]);
    }
    // Chats from the Managed Agents days have no stored messages: they carry on with a fresh context.
    const model = PRICES[row.model] || isGpt(row.model) ? row.model : DEFAULT_MODEL;
    const where = req.where ?? row.where;
    if (where !== row.where) await sql()`update chats set "where" = ${where} where id = ${req.chat_id}`;
    return { id: req.chat_id, model, messages: row.messages, session: row.cli_session, cost: row.cost_cents, temp: temp || row.temp, where, alert: row.alert };
  }
  if (prefs.brain === "openai" && !OPENAI_MODEL) throw new Forbidden("GPT isn't set up on this server yet. Pick Claude in Settings.");
  const model = prefs.brain === "openai" ? OPENAI_MODEL : req.message && (await isComplex(client, req.message, user.owner)) ? COMPLEX_MODEL : DEFAULT_MODEL;
  const id = randomUUID();
  await sql()`insert into chats (id, user_id, "where", model, title, temp)
    values (${id}, ${user.id}, ${req.where ?? "cloud"}, ${model}, ${req.message.slice(0, 80) || "Temporary chat"}, ${temp})`;
  return { id, model, messages: [], session: null, cost: 0, temp, where: req.where ?? "cloud" };
}

/** Claude through the Messages API, one round at a time. */
function claudeBrain(client: Anthropic, model: string, messages: Msg[], o: { system: string; tools: typeof TOOLS } = { system: SYSTEM_PROMPT, tools: TOOLS }): Brain {
  return {
    async next(step) {
      // Not tied to the phone's connection: the turn finishes, saves and notifies even if the phone leaves.
      const res = await client.beta.messages.create({
        model,
        max_tokens: 16000,
        system: o.system,
        tools: o.tools,
        messages,
        thinking: { type: "adaptive" },
        output_config: { effort: "medium" },
        cache_control: { type: "ephemeral" },
        context_management: { edits: [{ type: "compact_20260112", trigger: { type: "input_tokens", value: COMPACT_AT } }] },
        betas: ["compact-2026-01-12"],
      });
      messages.push({ role: "assistant", content: res.content as Block[] });
      let text = "";
      for (const b of res.content) {
        if (b.type === "server_tool_use") step(stepLabel(b.name, b.input as Record<string, unknown>));
        if (b.type === "text") text += b.text;
      }
      return {
        calls: res.content.flatMap((b) => (b.type === "tool_use" ? [{ id: b.id, name: b.name, input: b.input }] : [])),
        text,
        cents: costCents(model, res.usage),
        refused: res.stop_reason === "refusal",
        again: res.stop_reason === "pause_turn", // a long web search: send it back to carry on
      };
    },
    reply(results) {
      const content = (r: ToolResult) =>
        r.image
          ? [
              { type: "image" as const, source: { type: "base64" as const, media_type: r.image.media_type as "image/png", data: r.image.data } },
              { type: "text" as const, text: r.text },
            ]
          : r.text;
      messages.push({ role: "user", content: results.map((r) => ({ type: "tool_result" as const, tool_use_id: r.id, content: content(r), is_error: r.error })) });
    },
    history: () => closeDangling(messages),
  };
}

export function attachmentBlocks(files: Attachment[] = []) {
  return files.map((f) => {
    if (IMAGE_TYPES.has(f.media_type)) {
      return { type: "image" as const, source: { type: "base64" as const, media_type: f.media_type as "image/png", data: f.data } };
    }
    if (f.media_type === "application/pdf") {
      return { type: "document" as const, title: f.name, source: { type: "base64" as const, media_type: "application/pdf" as const, data: f.data } };
    }
    if (f.media_type.startsWith("text/")) {
      return {
        type: "document" as const,
        title: f.name,
        source: { type: "text" as const, media_type: "text/plain" as const, data: Buffer.from(f.data, "base64").toString("utf8") },
      };
    }
    throw new Error(`I can read photos, PDFs and text files, not ${f.name}`);
  });
}

/**
 * Makes a conversation safe to send again: every tool call gets a result, and a turn paused inside a
 * server tool (web search) is dropped, since it can't be resumed later. Without this, one failed turn
 * would make every later message in the chat fail.
 */
export function closeDangling(messages: Msg[]): Msg[] {
  const out = [...messages];
  const last = out.at(-1);
  if (last?.role !== "assistant" || typeof last.content === "string") return out;
  const blocks = last.content as Block[];
  const serverCalls = new Set(blocks.flatMap((b) => (b.type === "server_tool_use" ? [b.id] : [])));
  for (const b of blocks) if ("tool_use_id" in b && b.type !== "tool_result") serverCalls.delete(b.tool_use_id);
  if (serverCalls.size) return out.slice(0, -1);
  const calls = blocks.flatMap((b) => (b.type === "tool_use" ? [b.id] : []));
  if (calls.length) {
    out.push({ role: "user", content: calls.map((id) => ({ type: "tool_result" as const, tool_use_id: id, content: "Cancelled before it ran.", is_error: true })) });
  }
  return out;
}

/** Estimated cost of one response in US cents, from its usage. */
export function costCents(model: string, u: Anthropic.Beta.BetaUsage) {
  const p = PRICES[model] ?? PRICES[DEFAULT_MODEL]!;
  const tokens =
    (u.input_tokens ?? 0) * p.input + (u.cache_creation_input_tokens ?? 0) * p.input * 1.25 + (u.cache_read_input_tokens ?? 0) * p.cacheRead + (u.output_tokens ?? 0) * p.output;
  const searches = u.server_tool_use?.web_search_requests ?? 0; // $10 per 1,000
  return tokens / 1_000_000 + searches;
}

/** "/temp /computer open Spotify" → found {temp, computer}, rest "open Spotify". */
export function leadingCommands(message: string) {
  const found = new Set<string>();
  let rest = message.trim();
  for (let m; (m = rest.match(/^\/(temp|computer)(?:\s+|$)/i)); rest = rest.slice(m[0].length)) found.add(m[1]!.toLowerCase());
  return { found, rest };
}

/** Runs one turn to the end, even if the phone drops off. Returns the answer's headline, if any. */
export async function runTurn(client: Anthropic, user: User, req: TurnRequest, send: Send, signal: AbortSignal) {
  // Commands, any number in any order at the start: /temp keeps nothing of the chat once it's closed.
  // Before anything changes: /temp into a running chat would otherwise delete its turns, then be refused.
  if (req.chat_id && busy.has(req.chat_id)) throw new Forbidden("I'm still on your last message in this chat.");
  const { found, rest } = leadingCommands(req.message);
  const temp = found.has("temp");
  // /computer: the task goes to the computer agent, so it isn't done with curl or the sandbox's browser instead. Saved as typed.
  const computer = found.has("computer");
  if (temp) req = { ...req, message: computer ? `/computer ${rest}` : rest };
  const said = computer
    ? `[/computer] Do this on the user's PC with use_computer: hand the whole task to your computer agent. Don't do it with bash, curl, web tools or the sandbox browser.\n\n${rest}`
    : req.message;
  const files = attachmentBlocks(req.attachments); // reject unsupported files before anything is created
  const offset = req.context?.now?.match(/([+-])(\d{2}):(\d{2})$/);
  const [mem, prefs] = await Promise.all([
    memory(user.id),
    settings(user.id),
    offset ? sql()`update users set tz_offset_min = ${(offset[1] === "-" ? -1 : 1) * (+offset[2]! * 60 + +offset[3]!)} where id = ${user.id}` : null,
  ]);
  const chat = await openChat(client, user, req, prefs, temp);
  if (busy.has(chat.id)) throw new Forbidden("I'm still on your last message in this chat.");
  send({ type: "chat", chat_id: chat.id, where: chat.temp ? "temp" : chat.where });
  if (!req.message && !req.attachments?.length) {
    const headline = "This chat is temporary: I won't keep it or remember it once you close it.";
    send({ type: "answer", headline, done: "Started a temporary chat", mood: "neutral", blocks: [] });
    send({ type: "done" });
    return headline;
  }
  busy.set(chat.id, req.message);

  const gpt = isGpt(chat.model);
  const costBefore = chat.cost;
  let cliCents = 0;
  // Only the owner's chats run on the owner's subscription. Photos and text files go along; a PDF sends that turn through the API.
  const attached = req.attachments ?? [];
  const viaCli = !gpt && prefs.brain === "claude_subscription" && user.owner && attached.every((f) => f.media_type !== "application/pdf");
  // No model sees the phone's position or the user's secrets: it writes &location& or &passwords.x.password&
  // and the tools fill them in. Answers only get the location: a secret never lands in a saved answer.
  const shown = locationVault(req.context?.location);
  const vault = mergeVaults(shown, await secretsVault(user.id).catch(() => locationVault())); // no DUOU_SECRET_KEY: no secrets
  const secrets = [...vault.values.keys()].filter((k) => !k.startsWith("location"));
  const [mailRows, watchers, news] = await Promise.all([listAccounts(user.id), watcherLines(user.id), followed(user.id)]);
  const mail = mailRows.map((a) => `${a.label} (${a.address})`);
  // Settings → Advanced decides whether GPT may read email; if not, a GPT chat gets no email tool results.
  const mailBlocked = gpt && (await ownerJobs()).sensitive !== "openai";
  const context = `<context>\n${contextText(req.context, { ...mem, secrets, mail, watchers, news: news.map((n) => `"${n.topic}"${n.notes ? `, wants: ${n.notes}` : ""}`) }, prefs, whereText(user.id, chat.id, chat.where))}${
    chat.alert ? `\n\nThis chat started from a notification you sent the user; they're asking about it:\n${chat.alert}` : ""
  }\n</context>`;
  const steps: string[] = [];
  const out = { answer: null as Record<string, unknown> | null, text: "" };
  let failed = false;
  let history: unknown[] | null = null;
  const step = (label: string, code?: string) => {
    steps.push(label);
    send({ type: "step", label, code });
  };
  // Saved cards fill in only after pay approves them, so the spending rules hold whatever the model does.
  const paid = new Set<string>();
  const usable = () => withCards(vault, paid);
  const exec = async (call: Call) => {
    if (stopped.has(chat.id)) return { id: call.id, text: "The user stopped this chat. Don't do anything else.", error: true };
    if (call.name === "pay") {
      const r = await approvePay(user, chat.id, call, vault, send, signal, step);
      if (r.card) paid.add(r.card);
      return { id: call.id, text: r.text, error: r.error };
    }
    // Know-how is kept, so it stays in placeholders: a filled-in value would outlive the turn it was hidden in.
    if (call.name === "email" && mailBlocked)
      return { id: call.id, text: "Email is kept from GPT in Settings → Advanced. Tell the user to ask in a chat that runs on Claude.", error: true };
    // Watchers are kept too, and fill their placeholders each time they run.
    const filled = call.name === "save_know_how" || call.name === "watch" ? call : { ...call, input: fill(call.input, call.name === "show_answer" ? shown : usable()) };
    if (call.name === "show_answer") out.answer = filled.input as Record<string, unknown>;
    // Steps show the command run, so they get scrubbed too: a filled-in password mustn't show in the chat.
    const r = await runTool(client, user, chat.id, filled, send, signal, (l, c) => step(scrub(l, vault), c && scrub(c, vault)), parseDevice(req.context?.device), chat.where);
    return { id: call.id, text: scrub(r.text, vault), error: r.error, image: r.image };
  };

  try {
    if (viaCli) {
      const texts = attached.filter((f) => f.media_type.startsWith("text/"));
      const prompt = [context, said, ...texts.map((f) => `<file name="${f.name}">\n${Buffer.from(f.data, "base64").toString("utf8")}\n</file>`)].join("\n\n");
      const photos = attached.filter((f) => IMAGE_TYPES.has(f.media_type));
      const r = await cliTurn({ model: chat.model, session: chat.session, prompt, exec, step, photos });
      chat.session = r.session;
      cliCents = r.cents;
      out.text = r.text;
    } else {
      const brain = gpt
        ? openaiBrain([...closeOpenAI(chat.messages as Record<string, unknown>[]), openaiMessage([context, said], req.attachments)])
        : claudeBrain(client, chat.model, [
            ...closeDangling(chat.messages as Msg[]),
            { role: "user", content: [{ type: "text", text: context }, { type: "text", text: said }, ...files] },
          ]);
      for (let round = 0; !out.answer && !stopped.has(chat.id); round++) {
        if (round >= MAX_ROUNDS) {
          send({ type: "error", message: "That took more steps than I allow in one go. Tell me to keep going." });
          break;
        }
        if (chat.cost >= BUDGET_CENTS) {
          send({ type: "error", message: "This chat hit its spending cap. Start a new one." });
          break;
        }
        const r = await brain.next(step);
        chat.cost += r.cents;
        out.text += r.text;
        if (r.again) continue;
        if (r.refused) {
          send({ type: "error", message: "The model won't help with this one." });
          break;
        }
        if (!r.calls.length) break;
        const results = [];
        for (const call of r.calls) results.push(await exec(call));
        brain.reply(results);
      }
      history = brain.history();
    }
  } catch (e) {
    failed = true; // keep the chat as it was before this message, so the next one starts clean
    throw e;
  } finally {
    try {
      releaseComputers(chat.id);
      const wasStopped = stopped.delete(chat.id);
      // Logged even when the turn failed: the calls that ran were still paid for.
      recordSpend(user.id, viaCli ? "claude_subscription" : gpt ? "openai" : "claude_api", "chat", viaCli ? cliCents : chat.cost - costBefore);
      if (!failed) {
        await (history
          ? sql()`update chats set messages = ${sql().json(history as never)}, cost_cents = ${chat.cost}, updated_at = now() where id = ${chat.id}`
          : sql()`update chats set cli_session = ${chat.session}, updated_at = now() where id = ${chat.id}`
        ).catch((e) => console.warn(`[${chat.id}] couldn't save the conversation`, e));
      }
      const answer = out.answer;
      // A stop that came after the answer was written is too late to matter: keep the answer.
      const final = answer ?? (wasStopped || !out.text.trim() ? null : { headline: out.text.trim(), done: "Finished", mood: "neutral", blocks: [] });
      if (final && !failed) send({ type: "answer", ...final });
      send({ type: "done" });
      if (!chat.temp) await saveTurn(user, chat.id, req.message, final, steps, prefs).catch((e) => console.warn(`[${chat.id}] save failed`, e));
      console.log(`[${chat.id.slice(0, 8)}] ${viaCli ? "claude code" : chat.model}, ${steps.length} steps, chat total ${chat.cost.toFixed(1)}¢${wasStopped ? ", stopped" : ""}`);
      if (wasStopped && !answer) return ""; // nothing to tell the user: they stopped it
    } finally {
      busy.delete(chat.id);
    }
  }
  return typeof out.answer?.["headline"] === "string" ? (out.answer["headline"] as string) : out.text.trim();
}

/** Runs one of Duou's own tools and says how it went, in words Claude reads. */
async function runTool(
  client: Anthropic,
  user: User,
  chatId: string,
  call: Call,
  send: Send,
  signal: AbortSignal,
  step: (label: string, code?: string) => void,
  device?: Device,
  where = "cloud",
): Promise<{ text: string; error: boolean; image?: Image }> {
  const input = (call.input ?? {}) as Record<string, unknown>;
  try {
    switch (call.name) {
      case "bash": {
        const command = str(input.command);
        if (!command.trim()) return { text: "command is required", error: true };
        const confirm = str(input.confirm).trim();
        if (confirm && !(await askPhone(user.id, chatId, call.id, confirm, command, send, signal))) {
          step("You said no, so I didn't");
          return { text: "The user said no. It did not run.", error: true };
        }
        step(stepLabel("bash", input), command);
        const timeout = typeof input.timeout === "number" ? input.timeout : 120;
        if (where === "pc") {
          const rule = (await settings(user.id)).permissions["Use my computer"] ?? "ask_first";
          return await pcBash(user.id, chatId, command, timeout, rule, (t, d) => askPhone(user.id, chatId, call.id, t, d, send, signal));
        }
        const r = await bash(user.id, command, timeout);
        return { text: `exit ${r.code}\n${r.output || "(no output)"}`, error: false };
      }
      case "look": {
        step(`Looking at ${clip(str(input.path), 40)}`);
        return { text: str(input.path), error: false, image: await readImage(user.id, str(input.path)) };
      }
      case "email": {
        switch (input.action) {
          case "search":
            step(`Looking through your email${input.query ? ` for ${clip(str(input.query), 30)}` : ""}`);
            return { text: await searchMail(user.id, input), error: false };
          case "read":
            step("Reading an email");
            return { text: await readMail(user.id, input), error: false };
          case "draft":
            step(`Drafting an email to ${clip(str(input.to), 40)}`);
            return { text: await draftMail(user.id, input), error: false };
          case "send": {
            // Enforced here, not left to the model: the user's rule for sending decides.
            const rule = (await settings(user.id)).permissions["Send emails and messages"] ?? "ask_first";
            if (rule === "never") return { text: "The user's rules say never to send emails. Save a draft instead.", error: true };
            const p = await previewSend(user.id, input);
            if (rule !== "just_do_it" && !(await askPhone(user.id, chatId, call.id, `Send this email from ${p.account.address}?`, p.text, send, signal))) {
              step("You said no, so I didn't send it");
              return { text: "The user said no. It was not sent.", error: true };
            }
            step(`Sent an email to ${clip(p.mail.to, 40)}`);
            return { text: await sendMail(p.account, p.mail), error: false };
          }
          case "mute": {
            const who = await muteSender(user.id, str(input.sender));
            step(`No more alerts from ${clip(who, 40)}`);
            return { text: `Muted ${who}: the inbox watcher skips its mail now, unless it looks like a real security or money problem.`, error: false };
          }
        }
        return { text: "action must be search, read, draft, send or mute", error: true };
      }
      case "phone": {
        if (signal.aborted) return { text: "Duou isn't open on the phone, so it can't act there. Tell the user to do it, or to ask again with Duou open.", error: true };
        // It acts on the device this chat runs on, and a PC has no alarms or texts.
        if (device?.kind === "pc") return { text: "The user is writing from their PC, and the phone tool only works when they write from their phone. Tell them to ask from the phone.", error: true };
        if (input.action === "send_sms") {
          // Same rule as email, enforced here before the phone is asked.
          const rule = (await settings(user.id)).permissions["Send emails and messages"] ?? "ask_first";
          if (rule === "never") return { text: "The user's rules say never to send messages.", error: true };
          if (rule !== "just_do_it" && !(await askPhone(user.id, chatId, call.id, `Text ${clip(str(input.to), 40)}?`, str(input.text), send, signal))) {
            step("You said no, so I didn't send it");
            return { text: "The user said no. It was not sent.", error: true };
          }
        }
        if (input.action === "send_sms") step(`Texting ${clip(str(input.to), 40)}`);
        else step(`On your phone: ${str(input.action).replace("_", " ")}${input.app ? ` ${clip(str(input.app), 30)}` : ""}`);
        const key = `${chatId}:${call.id}`;
        const r = await new Promise<{ ok: boolean; text: string }>((resolve) => {
          const timer = setTimeout(() => finish({ ok: false, text: "The phone didn't answer in time." }), PHONE_TIMEOUT_MS);
          const finish = (v: { ok: boolean; text: string }) => {
            clearTimeout(timer);
            phoneCalls.delete(key);
            resolve(v);
          };
          phoneCalls.set(key, finish);
          send({ type: "phone", id: call.id, ...input });
        });
        return { text: r.text || (r.ok ? "Done." : "Failed."), error: !r.ok };
      }
      case "devices":
        return devicesTool(user.id);
      case "open_on_pc": {
        const rule = (await settings(user.id)).permissions["Open apps and links on my PC"] ?? "just_do_it";
        step(`Opening ${clip([str(input.app), str(input.target)].filter(Boolean).join(" with "), 40)} on your PC`);
        return await pcOpen(user.id, chatId, { app: str(input.app) || undefined, target: str(input.target) || undefined }, rule, (t, d) => askPhone(user.id, chatId, call.id, t, d, send, signal));
      }
      case "log_in": {
        const label = str(input.login).trim();
        const login = (await secretFields(user.id, "passwords", label)) ?? (await secretFields(user.id, "passwords", slug(label)));
        if (!login) return { text: `No saved login called ${label}.`, error: true };
        step(`Logging in to ${clip(login.site ?? label, 40)}`);
        return await logIn(user.id, login, {
          url: str(input.url),
          state: str(input.state),
          username_selector: str(input.username_selector) || undefined,
          password_selector: str(input.password_selector) || undefined,
          submit_selector: str(input.submit_selector) || undefined,
        });
      }
      case "use_computer": {
        const task = str(input.task).trim();
        if (!task) return { text: "task is required", error: true };
        const prefs = await settings(user.id);
        const rule = prefs.permissions["Use my computer"] ?? "ask_first";
        const started = await startComputer(user.id, chatId, str(input.session) || undefined, rule, (t, d) => askPhone(user.id, chatId, call.id, t, d, send, signal), task, step);
        if ("error" in started) return { text: started.error!, error: true };
        // The owner's subscription: Claude Code runs the loop itself, with only the computer tool.
        if (prefs.computer === "my_claude" && user.owner) {
          let image: Image | undefined, calls = 0;
          const screen = started.image ? [{ name: "screen.jpg", media_type: started.image.media_type, data: started.image.data }] : [];
          const r = await cliTurn({
            model: DEFAULT_MODEL,
            session: null,
            system: COMPUTER_SYSTEM,
            tools: ownTools([COMPUTER]),
            prompt: `Task: ${task}${screen.length ? "\n\nThe screen now is attached: look with view_photo first." : "\n\nTake a screenshot to see the screen."}`,
            photos: screen,
            step,
            exec: async (c) => {
              if (stopped.has(chatId)) return { id: c.id, text: "The user stopped this chat. Stop now.", error: true };
              if (++calls > prefs.computer_steps) return { id: c.id, text: "That's the most steps one computer task gets. Stop and report.", error: true };
              const res = await computerTool(user.id, chatId, (c.input ?? {}) as Record<string, unknown>, step);
              image = res.image ?? image;
              return { id: c.id, ...res };
            },
          });
          recordSpend(user.id, "claude_subscription", "computer", r.cents);
          return { text: r.text || "It finished without a report.", error: false, image };
        }
        // The user's pick in Settings drives it; GPT only when the server has it.
        const gptDrives = prefs.computer === "openai" && OPENAI_MODEL !== "";
        const screen = started.image ? [{ name: "screen.jpg", media_type: started.image.media_type, data: started.image.data }] : [];
        const intro = `Task: ${task}${screen.length ? "\n\nThis is the screen now." : "\n\nTake a screenshot to see the screen."}`;
        const agent = gptDrives
          ? openaiBrain([openaiMessage([intro], screen)], { system: COMPUTER_SYSTEM, tools: ownTools([COMPUTER]), web: false })
          : claudeBrain(client, DEFAULT_MODEL, [{ role: "user", content: [{ type: "text", text: intro }, ...attachmentBlocks(screen)] }], { system: COMPUTER_SYSTEM, tools: [COMPUTER] });
        const r = await computerAgent({ userId: user.id, chatId, brain: agent, step, stopped: () => stopped.has(chatId) });
        recordSpend(user.id, gptDrives ? "openai" : "claude_api", "computer", r.cents);
        return { text: r.text || "It finished without a report.", error: false, image: r.image };
      }
      case "save_know_how": {
        const topic = str(input.topic).trim().slice(0, 120), how = str(input.how).trim();
        if (!topic || !how) return { text: "topic and how are required", error: true };
        if (how.length > 8000) return { text: "Keep it under 8000 characters: put long scripts in a file in your home directory and point to it.", error: true };
        await sql()`insert into know_how (user_id, topic, how) values (${user.id}, ${topic}, ${how})
          on conflict (user_id, topic) do update set how = excluded.how, updated_at = now()`;
        step(`Noted how to ${clip(topic, 40)}`);
        return { text: "Saved.", error: false };
      }
      case "recall_know_how": {
        const [k] = await sql()<{ how: string; updated_at: Date }[]>`
          select how, updated_at from know_how where user_id = ${user.id} and lower(topic) = lower(${str(input.topic).trim()})`;
        if (!k) return { text: "No know-how with that topic. Check the exact topic in the context block.", error: true };
        step(`Following what worked before for ${clip(str(input.topic), 36)}`);
        return { text: `Saved ${k.updated_at.toISOString().slice(0, 10)}:\n${k.how}`, error: false };
      }
      case "show_answer":
        return { text: "Shown to the user.", error: false };
      case "follow_news": {
        const topic = str(input.topic).trim();
        if (!topic) return { text: "topic is required", error: true };
        step(`Following news about ${clip(topic, 40)}`);
        const feeds = Array.isArray(input.feeds) ? input.feeds.filter((f): f is string => typeof f === "string") : [];
        const rename = str(input.rename).trim() || undefined;
        const r = await follow(client, user.id, topic, feeds, typeof input.notes === "string" ? input.notes.trim() : undefined, rename);
        if (r.missing) return { text: `They don't follow "${topic}". Topics they follow: ${(await followed(user.id)).map((t) => `"${t.topic}"`).join(", ") || "none"}.`, error: true };
        return {
          text: r.existed
            ? `Updated the topic they already follow, "${r.topic}". No new topic was added.`
            : `Following "${r.topic}". Matching articles will show up on the user's home screen and as notifications.`,
          error: false,
        };
      }
      case "unfollow_news":
        if (await unfollow(user.id, str(input.topic))) return { text: "Stopped following.", error: false };
        return { text: `No topic called "${str(input.topic)}". Topics they follow: ${(await followed(user.id)).map((t) => `"${t.topic}"`).join(", ") || "none"}.`, error: true };
      case "watch": {
        const what = clip(str(input.title), 40) || "a watcher";
        step(input.action === "delete" ? "Stopping a watcher" : input.action === "update" ? `Changing ${what}` : input.kind === "task" ? `Scheduling ${what}` : `Watching ${what}`);
        // Checks on the PC run unattended later, so the "Use my computer" rule is asked about once, now.
        if (input.on_pc === true && input.action !== "delete") {
          const rule = (await settings(user.id)).permissions["Use my computer"] ?? "ask_first";
          if (rule === "never") return { text: "The user's rules say never to use their computer. Tell them it's off in Settings → Permissions.", error: true };
          const detail = `Check every ${Number(input.every_minutes) || "few"} min with:\n${str(input.run)}${input.then ? `\n\nThen: ${str(input.then)}` : ""}`;
          if (rule === "ask_first" && !(await askPhone(user.id, chatId, call.id, `Watch ${what} on your PC?`, detail, send, signal)))
            return { text: "The user said no. Nothing was set up.", error: true };
        }
        return { text: await watchTool(user.id, input), error: false };
      }
      case "set_reminder": {
        const id = str(input.id);
        if (id && input.delete === true) {
          const gone = await sql()`delete from reminders where id = ${id} and user_id = ${user.id} and not sent returning id`.catch(() => []);
          if (!gone.length) return { text: "No reminder still to come has that id.", error: true };
          step("Deleted a reminder");
          return { text: "Reminder deleted.", error: false };
        }
        const at = new Date(str(input.at));
        if (Number.isNaN(at.getTime()) || at.getTime() < Date.now() - 60_000) return { text: "at must be a future ISO time with offset", error: true };
        if (id) {
          const changed = await sql()`update reminders set at = ${at}, title = ${str(input.title) || sql()`title`}
            where id = ${id} and user_id = ${user.id} and not sent returning id`.catch(() => []);
          if (!changed.length) return { text: "No reminder still to come has that id.", error: true };
          step(`Reminder moved to ${at.toISOString().slice(0, 16).replace("T", " ")} UTC`);
          return { text: "Reminder changed.", error: false };
        }
        await sql()`insert into reminders (user_id, chat_id, at, title) values (${user.id}, ${chatId}, ${at}, ${str(input.title) || "Reminder"})`;
        step(`Reminder set for ${at.toISOString().slice(0, 16).replace("T", " ")} UTC`);
        return { text: "Reminder saved. The phone gets a notification at that time.", error: false };
      }
      case "update_home": {
        const done = Array.isArray(input.done) ? input.done.filter((d): d is string => typeof d === "string") : [];
        if (done.length) await sql()`update threads set loose_end = null where user_id = ${user.id} and chat_id in ${sql()(done)}`;
        await sql()`update users set brief_key = null where id = ${user.id}`; // the next Home visit writes it again
        step("Updating your Home brief");
        return { text: "Home writes a fresh brief the next time the user opens it.", error: false };
      }
      default:
        return { text: `There is no tool called ${call.name}.`, error: true };
    }
  } catch (e) {
    console.warn(`[${chatId}] ${call.name} failed`, e);
    return { text: `${call.name} failed: ${e instanceof Error ? e.message : "unknown error"}`, error: true };
  }
}

/** Keeps the turn for reopening the chat, updates its topic (mid-term memory), and saves learned facts. */
async function saveTurn(user: User, chatId: string, prompt: string, answer: Record<string, unknown> | null, steps: string[], prefs: Settings) {
  const thread = answer?.thread as { title?: string; summary?: string; loose_end?: string } | undefined;
  const learned = ((answer?.blocks as { type?: string; fact?: string }[] | undefined) ?? [])
    .filter((b) => b.type === "learned" && typeof b.fact === "string" && b.fact.trim())
    .map((b) => b.fact!.trim());
  await sql().begin(async (tx) => {
    await tx`insert into turns (chat_id, user_id, prompt, answer, steps)
      values (${chatId}, ${user.id}, ${prompt}, ${answer ? tx.json(answer as never) : null}, ${tx.json(steps)})`;
    await tx`update chats set updated_at = now() where id = ${chatId}`;
    if (thread?.title && thread.summary) {
      await tx`insert into threads (chat_id, user_id, title, summary, loose_end)
        values (${chatId}, ${user.id}, ${thread.title}, ${thread.summary}, ${thread.loose_end || null})
        on conflict (chat_id) do update set title = excluded.title, summary = excluded.summary,
          loose_end = excluded.loose_end, updated_at = now()`;
    }
    for (const fact of prefs.learn ? learned : []) {
      await tx`insert into facts (user_id, text) values (${user.id}, ${fact}) on conflict do nothing`;
    }
  });
}

/** The obvious cases without a model call: true needs Opus, false is Sonnet, null asks the small model. */
export function quickRoute(message: string): boolean | null {
  const m = message.trim().toLowerCase();
  const heavy = /\b(research (the|how|what|which|into|options|best|ways)|reverse[- ]engineer|debug|refactor|implement|build (me )?(an?|the) (app|site|website|script|bot|tool)|write (me )?(an?|the) (app|script|program|bot)|compare .{0,40}\b(across|between)\b|step[- ]by[- ]step plan|itinerary)\b/;
  if (heavy.test(m) || m.includes("```") || /\n\s*at .+:\d+/.test(message)) return true; // asks for big work, or pastes code or a stack trace
  if (m.length < 120 && !/\b(code|script|plan|why)\b/.test(m)) return false; // short and plain: a lookup, reminder or chat
  return null;
}

/** Rules first (quickRoute), then Haiku (or GPT, per Settings → Advanced) for the unclear ones. Any failure means no: Sonnet handles it. */
export async function isComplex(client: Anthropic, message: string, owner = false) {
  const quick = quickRoute(message);
  if (quick !== null) return quick;
  try {
    const text = await smallJson(client, "routing", {
      maxTokens: 64,
      schema: { type: "object", properties: { level: { type: "string", enum: ["simple", "complex"] } }, required: ["level"], additionalProperties: false },
      system:
        "Rate a request to a personal assistant. complex: long multi-step work like researching across many sources, building or debugging code, reverse-engineering a website, or planning with many constraints. simple: everything else, including lookups, reminders, drafts, questions and small tasks.",
      input: message.slice(0, 4000),
      owner,
    });
    return (JSON.parse(text) as { level?: string }).level === "complex";
  } catch (e) {
    console.warn("[route] classifier failed, using Sonnet", e instanceof Error ? e.message : e);
    return false;
  }
}

/** What a payment needs: go ahead, ask the user, or refuse. The limit is in euros, so other currencies always ask. */
export function payDecision(amount: number, currency: string, rule: string, limit: number): "go" | "ask" | "never" {
  if (rule === "never") return "never";
  return rule === "just_do_it" && currency === "EUR" && amount <= limit ? "go" : "ask";
}

/** The pay tool: checks the user's rule and spending limit, asks on the phone when needed, and names the card to unlock. */
async function approvePay(user: User, chatId: string, call: Call, vault: Vault, send: Send, signal: AbortSignal, step: (label: string) => void) {
  const input = (call.input ?? {}) as Record<string, unknown>;
  const amount = Number(input.amount);
  const currency = str(input.currency).trim().toUpperCase() || "EUR";
  const merchant = clip(str(input.merchant), 60);
  const card = slug(str(input.card));
  const cards = [...new Set([...vault.values.keys()].filter((k) => k.startsWith("billing.")).map((k) => k.split(".")[1]!))];
  if (!(amount > 0)) return { text: "amount must be the total, above 0", error: true };
  if (!cards.includes(card)) return { text: `No saved card called ${card || "that"}. Saved cards: ${cards.join(", ") || "none"}.`, error: true };
  const prefs = await settings(user.id);
  const money = currency === "EUR" ? `€${amount.toFixed(2)}` : `${amount.toFixed(2)} ${currency}`;
  const decision = payDecision(amount, currency, prefs.permissions["Pay or book things"] ?? "ask_first", prefs.spending_limit);
  if (decision === "never") return { text: "The user's rules say never to pay for things. Tell them what you'd buy instead.", error: true };
  if (decision === "ask") {
    const last4 = (vault.values.get(`billing.${card}.number`) ?? "").replace(/\s/g, "").slice(-4);
    const over = currency !== "EUR" ? `Not in euros, so it can't be checked against your €${prefs.spending_limit} limit.` : amount > prefs.spending_limit ? `Above your €${prefs.spending_limit} limit.` : "";
    const detail = [clip(str(input.item), 300), `Card: ${card}${last4 ? ` •••• ${last4}` : ""}`, over].filter(Boolean).join("\n");
    if (!(await askPhone(user.id, chatId, call.id, `Pay ${money} to ${merchant}?`, detail, send, signal))) {
      step("You said no, so I didn't pay");
      return { text: "The user said no. Don't pay.", error: true };
    }
  }
  step(`Paying ${money} to ${merchant}`);
  return {
    text: `Approved: ${money} to ${merchant}. &billing.${card}.…& placeholders now fill in for this turn. Pay exactly this total; if it changes, call pay again first.`,
    error: false,
    card,
  };
}

function askPhone(userId: string, chatId: string, id: string, title: string, command: string, send: Send, signal: AbortSignal) {
  return new Promise<boolean>((resolve) => {
    const key = `${chatId}:${id}`;
    const finish = (allow: boolean) => {
      clearTimeout(timer);
      pending.delete(key);
      resolve(allow);
    };
    // Nobody answering within the window means no.
    const timer = setTimeout(() => finish(false), APPROVAL_TIMEOUT_MS);
    const detail = clip(command, 1200); // long enough to read an email before it goes
    pending.set(key, { resolve: finish, userId, chatId, id, title, detail });
    send({ type: "approval", id, title, detail });
    // App closed or phone asleep: ask through a notification instead.
    const ping = () =>
      void notify(userId, title, detail, { kind: "approval", chat_id: chatId, id, title, detail: detail.slice(0, 800) }, { urgent: true });
    if (signal.aborted) ping();
    else signal.addEventListener("abort", () => pending.has(key) && ping(), { once: true });
  });
}

const str = (v: unknown) => (typeof v === "string" ? v : "");
const firstLine = (s: string) => s.trim().split("\n")[0] ?? "";
const host = (url: string) => {
  try {
    return new URL(url).hostname.replace(/^www\./, "");
  } catch {
    return "a page";
  }
};
const clip = (s: string, n: number) => (s.length > n ? `${s.slice(0, n - 1)}…` : s);

export function stepLabel(tool: string, input: Record<string, unknown>) {
  switch (tool) {
    case "bash":
      return clip(str(input.doing).trim(), 60) || `Running ${clip(firstLine(str(input.command)), 48)}`;
    case "web_search":
      return `Searching for ${clip(str(input.query), 48)}`;
    case "web_fetch":
      return `Reading ${host(str(input.url))}`;
    case "code_execution": // web search uses it to filter its own results
      return "Sorting through what I found";
    default:
      return `Using ${tool}`;
  }
}

function weekday(iso?: string) {
  const d = iso ? new Date(iso) : new Date();
  // The phone sends its local time with offset; read the weekday off the local date part.
  const local = iso?.match(/^(\d{4})-(\d{2})-(\d{2})/);
  const day = local ? new Date(Date.UTC(+local[1]!, +local[2]! - 1, +local[3]!)) : d;
  return day.toLocaleDateString("en-GB", { weekday: "long", timeZone: "UTC" });
}

const HUMOR_TEXT = {
  off: "none. Stay warm, but no jokes.",
  light: "a little: a small sweet or dry touch now and then, never in the way of the answer.",
  playful: "lots: playful and silly when it fits, still never in the way of the answer.",
};

const PERMISSION_TEXT = { just_do_it: "do it without asking", ask_first: "ask first (the tool or bash confirm asks the user; don't also ask in your answer)", never: "never do it" };

/** The per-turn context block: the time and place, the user's rules, and what Duou remembers. */
export function contextText(ctx: PhoneContext = {}, mem: Memory = { facts: [], threads: [] }, prefs?: Settings, where?: string) {
  const lines = [
    `Now on the user's device: ${ctx.now ?? new Date().toISOString()}${ctx.timezone ? ` (${ctx.timezone})` : ""}, ${weekday(ctx.now)}.`,
  ];
  const device = parseDevice(ctx.device);
  lines.push(device ? `The user is writing from their ${describe(device)}.` : "The user's device: unknown (an older app).");
  if (where) lines.push(where);
  const loc = ctx.location;
  lines.push(
    typeof loc?.lat === "number" && typeof loc.lon === "number"
      ? "User's location: known but kept from you. Write &location& (\"lat,lon\"), &location.lat& or &location.lon& in a tool call and it is filled in before it runs; tool results show the same placeholders. Reverse-geocode with nominatim.openstreetmap.org if you need the place."
      : "User's location: unknown (location is off or not allowed). Ask if a task needs it.",
  );
  if (prefs) {
    lines.push(
      "",
      "The user's rules for acting on their behalf:",
      ...Object.entries(prefs.permissions).map(([what, p]) => `- ${what}: ${PERMISSION_TEXT[p] ?? p}`),
      `- Spending: the pay tool asks the user above €${prefs.spending_limit}, even where paying is allowed.`,
      "",
      `Humour: ${HUMOR_TEXT[prefs.humor] ?? HUMOR_TEXT.light}`,
    );
    if (prefs.personality) lines.push(`How the user wants you to be, in their words: ${prefs.personality}`);
  }
  if (mem.facts.length) lines.push("", "Things you remember for good:", ...mem.facts.map((f) => `- ${f}`));
  if (mem.secrets?.length)
    lines.push(
      "",
      "The user's saved secrets, kept from you. Write the placeholder in a tool call and the real value is filled in; tool results show the placeholder again. Billing ones stay empty until the pay tool approves that purchase. API keys (&keys.<name>.value&) fill in anywhere, watcher commands included; never print one or put it in an answer. Login passwords are never filled in anywhere: log in with the log_in tool, which types them on the login's own website only. Never put them in know-how as values (placeholders are fine), and never ask the user to type a secret in chat that is saved here:",
      ...mem.secrets.map((k) => `- &${k}&`),
    );
  if (mem.watchers?.length) lines.push("", "Your watchers and scheduled tasks (change or stop them with the watch tool and the id):", ...mem.watchers.map((w) => `- ${w}`));
  if (mem.news?.length) lines.push("", "News topics you follow for them (the name in quotes is what follow_news and unfollow_news take):", ...mem.news.map((t) => `- ${t}`));
  if (mem.mail?.length) lines.push("", "Email accounts (use the email tool with the label):", ...mem.mail.map((m) => `- ${m}`));
  if (mem.know_how?.length) lines.push("", "Your know-how (read one with recall_know_how before redoing that kind of task):", ...mem.know_how.map((t) => `- ${t}`));
  if (mem.threads.length) {
    lines.push(
      "",
      "Recent topics, newest first (mid-term memory):",
      ...mem.threads.map((t) => `- ${t.title} (${t.updated_at.slice(0, 10)}): ${t.summary}${t.loose_end ? ` Loose end${t.chat_id ? ` [${t.chat_id}]` : ""}: ${t.loose_end}` : ""}`),
    );
  }
  if (mem.reminders?.length) lines.push("", "Reminders still to come (change or delete them with set_reminder and the id):", ...mem.reminders.map((r) => `- ${r}`));
  if (mem.brief?.length) lines.push("", "What the Home brief shows the user now (fix it with update_home):", ...mem.brief.map((b) => `- ${b}`));
  return lines.join("\n");
}
