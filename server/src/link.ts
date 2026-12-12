import { randomBytes } from "node:crypto";
import type { IncomingMessage, ServerResponse } from "node:http";
import type { Brain, Image } from "./agent.ts";

/** What an app says about the device it runs on. */
export interface Device {
  kind: "phone" | "pc";
  os: string; // android, ios, linux, windows, macos
  os_version?: string;
  distro?: string; // Linux: "Fedora Linux 44 (KDE Plasma Desktop Edition)"
  name?: string; // the computer's hostname
}

/** One app that has Duou open right now, connected through GET /link. */
interface Session {
  id: string;
  userId: string;
  device: Device;
  since: Date;
  send: (e: Record<string, unknown>) => void;
  /** The chat that put this PC into computer use, while it lasts. */
  usedBy?: string;
  /** The chat the user stopped with Stop: it can't start again until the user's next message. */
  stoppedFor?: string;
}

const sessions = new Map<string, Session>();
type Result = { ok: boolean; text: string; image?: Image };
const waiting = new Map<string, { userId: string; finish: (r: Result) => void }>();
const COMMAND_TIMEOUT_MS = 30_000;

const clip = (s: unknown, n: number) => (typeof s === "string" ? s.slice(0, n) : undefined);

/** Reads what the app says about its device; anything odd falls back to a phone-or-PC guess. */
export function parseDevice(raw: unknown): Device | undefined {
  if (!raw || typeof raw !== "object") return undefined;
  const d = raw as Record<string, unknown>;
  const os = clip(d.os, 20)?.toLowerCase() ?? "";
  if (!os) return undefined;
  return {
    kind: d.kind === "pc" || d.kind === "phone" ? d.kind : os === "android" || os === "ios" ? "phone" : "pc",
    os,
    os_version: clip(d.os_version, 80),
    distro: clip(d.distro, 80),
    name: clip(d.name, 60),
  };
}

/** "PC: Linux, Fedora Linux 44, called fedora" — how Claude reads a device. */
export function describe(d: Device) {
  const os = { android: "Android", ios: "iOS", linux: "Linux", windows: "Windows", macos: "macOS" }[d.os] ?? d.os;
  const detail = d.distro ?? d.os_version;
  return `${d.kind === "pc" ? "PC" : "phone"}: ${os}${detail ? `, ${detail}` : ""}${d.name ? `, called ${d.name}` : ""}`;
}

/** GET /link: an app with Duou open keeps this stream, so Duou can reach it from any chat. */
export function openLink(req: IncomingMessage, res: ServerResponse, userId: string, device: Device) {
  res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
  const s: Session = {
    id: randomBytes(4).toString("hex"),
    userId,
    device,
    since: new Date(),
    send: (e) => !res.destroyed && !res.writableEnded && res.write(`data: ${JSON.stringify(e)}\n\n`),
  };
  sessions.set(s.id, s);
  s.send({ type: "hello", session: s.id });
  // Cloudflare cuts streams that stay silent ~100 s.
  const ping = setInterval(() => !res.destroyed && res.write(": ping\n\n"), 25_000);
  req.on("close", () => {
    clearInterval(ping);
    sessions.delete(s.id);
  });
}

/** A notification for the user's PC apps (phones get theirs through Firebase). */
export function pcNotify(userId: string, n: Record<string, string>) {
  for (const s of online(userId)) if (s.device.kind === "pc") s.send({ type: "notify", ...n });
}

/** The user's apps with Duou open right now. */
export function online(userId: string) {
  return [...sessions.values()].filter((s) => s.userId === userId);
}

/** Sends a command to one app and waits for its POST /link/result. */
function command(s: Session, payload: Record<string, unknown>, ms = COMMAND_TIMEOUT_MS) {
  const id = randomBytes(6).toString("hex");
  return new Promise<Result>((resolve) => {
    const timer = setTimeout(() => finish({ ok: false, text: `The ${s.device.kind} didn't answer in time.` }), ms);
    const finish = (r: Result) => {
      clearTimeout(timer);
      waiting.delete(id);
      resolve(r);
    };
    waiting.set(id, { userId: s.userId, finish });
    s.send({ type: "command", id, ...payload });
  });
}

/** An app's answer to a command. False if nothing of this user's waits on that id. */
export function linkResult(userId: string, id: string, ok: boolean, text: string, jpeg?: string) {
  const w = waiting.get(id);
  if (!w || w.userId !== userId) return false;
  w.finish({ ok, text, image: jpeg ? { media_type: "image/jpeg", data: jpeg } : undefined });
  return true;
}

/** The user pressed Stop on the PC: computer use ends there, whatever chat started it. */
export function userStopped(userId: string, sessionId: string) {
  const s = sessions.get(sessionId);
  if (!s || s.userId !== userId) return false;
  s.stoppedFor = s.usedBy;
  s.usedBy = undefined;
  return true;
}

type Ask = (title: string, detail: string) => Promise<boolean>;
type Rule = "just_do_it" | "ask_first" | "never";
/** Chats whose current turn the user already OKed using their computer: asked once per turn, not per command. */
const approved = new Set<string>();

/** The PC to use: the one named, else the one this chat already uses, else the PC that connected last. */
function pickPc(userId: string, chatId: string, sessionId?: string) {
  const pcs = online(userId).filter((s) => s.device.kind === "pc");
  if (sessionId) return pcs.find((s) => s.id === sessionId);
  return pcs.find((s) => s.usedBy === chatId) ?? pcs.at(-1);
}

/** The user's "Use my computer" rule: null when it's fine to go ahead, else what to tell the model. */
async function mayUse(chatId: string, rule: Rule, ask: Ask, what: string) {
  if (rule === "never") return "The user's rules say never to use their computer. Tell them it's off in Settings → Permissions.";
  if (rule === "just_do_it" || approved.has(chatId)) return null;
  if (!(await ask("Use your computer?", what))) return "The user said no. Don't use their computer for this.";
  approved.add(chatId);
  return null;
}

/** The devices tool: who has Duou open. */
export function devicesTool(userId: string) {
  const mine = online(userId);
  if (!mine.length) return { text: "No device has Duou open right now.", error: false };
  return {
    text: mine
      .map((s) => `- session ${s.id}: ${describe(s.device)}. Connected since ${s.since.toISOString().slice(0, 16)}Z.${s.usedBy ? " In computer use." : ""}`)
      .join("\n"),
    error: false,
  };
}

/** How the context block describes where this chat's commands run. */
export function whereText(userId: string, chatId: string, where: string) {
  if (where !== "pc") return "Commands (bash) run in your Linux sandbox on the Duou server, not on the user's devices.";
  const pc = pickPc(userId, chatId);
  return pc
    ? `This chat runs commands (bash) on the user's ${describe(pc.device)}, as the user, starting in their home folder: their real files and programs, so be careful with them. look and Playwright stay in your sandbox.`
    : "This chat is set to run commands on the user's PC, but Duou isn't open on a PC right now, so bash will fail: ask them to open Duou there, or to switch the chat to Cloud.";
}

/** bash, in a chat set to run commands on the user's PC. */
export async function pcBash(userId: string, chatId: string, cmd: string, timeoutSec: number, rule: Rule, ask: Ask) {
  const s = pickPc(userId, chatId);
  if (!s) return { text: "Duou isn't open on a PC right now, so nothing ran. Ask the user to open it there, or to switch this chat to Cloud.", error: true };
  const no = await mayUse(chatId, rule, ask, `Run commands on ${s.device.name ?? "your PC"}, starting with:\n${cmd}`);
  if (no) return { text: no, error: true };
  const secs = Math.min(Math.max(Math.round(timeoutSec), 1), 600);
  const r = await command(s, { action: "bash", command: cmd, timeout: secs }, secs * 1000 + 15_000);
  return { text: r.text || "(no output)", error: !r.ok };
}

/** A watcher's check on the user's PC, with no one to ask: null when no PC has Duou open. */
export async function pcCheck(userId: string, cmd: string, timeoutSec: number) {
  const s = online(userId).filter((x) => x.device.kind === "pc").at(-1);
  if (!s) return null;
  return command(s, { action: "bash", command: cmd, timeout: timeoutSec }, timeoutSec * 1000 + 15_000);
}

/** Opens an app, a link or a file on the PC, without computer use. Its own rule, asked each time when it's ask_first. */
export async function pcOpen(userId: string, chatId: string, input: { app?: string; target?: string }, rule: Rule, ask: Ask) {
  const s = pickPc(userId, chatId);
  if (!s) return { text: "Duou isn't open on a PC right now, so nothing opened. Ask the user to open it there.", error: true };
  const what = [input.app, input.target].filter(Boolean).join(" with ");
  if (!what) return { text: "Give app, target or both.", error: true };
  if (rule === "never") return { text: "The user's rules say never to open things on their PC. It's in Settings → Permissions.", error: true };
  if (rule === "ask_first" && !(await ask(`Open ${what} on your PC?`, what))) return { text: "The user said no. Nothing opened.", error: true };
  const r = await command(s, { action: "open", app: input.app ?? "", target: input.target ?? "" });
  return { text: r.text || (r.ok ? "Opened." : "That didn't open."), error: !r.ok };
}

/** Takes over a PC for this chat. Answers with its screen, or with why it can't. */
export async function startComputer(userId: string, chatId: string, sessionId: string | undefined, rule: Rule, ask: Ask, task: string, step: (label: string) => void) {
  const s = pickPc(userId, chatId, sessionId);
  if (!s) return { error: sessionId ? "No such PC session is online. List devices again." : "Duou isn't open on a PC right now. Ask the user to open it there." };
  if (s.stoppedFor === chatId) return { error: "The user pressed Stop on their computer. Don't start again unless they ask in a new message." };
  if (s.usedBy && s.usedBy !== chatId) return { error: "Another chat is using that computer right now." };
  const no = await mayUse(chatId, rule, ask, task);
  if (no) return { error: no };
  if (s.usedBy === chatId) return { image: undefined };
  step(`Using your ${s.device.name ?? "PC"}`);
  // The first time, KDE asks the user which screen to share: give them time to answer.
  const r = await command(s, { action: "start_computer_use" }, 120_000);
  if (!r.ok) return { error: r.text || "The PC said no." };
  s.usedBy = chatId;
  return { image: r.image };
}

/** The computer agent: works the screen with the computer tool until the task is done, then reports. */
export async function computerAgent(o: { userId: string; chatId: string; brain: Brain; step: (label: string) => void; stopped: () => boolean }) {
  let cents = 0, text = "";
  let image: Image | undefined;
  for (let round = 0; round < 80; round++) {
    if (o.stopped()) return { text: "The user stopped this chat.", cents, image };
    if (cents >= 150) return { text: `Stopped at the spending cap for one computer task. Last note: ${text}`, cents, image };
    const r = await o.brain.next(o.step);
    cents += r.cents;
    if (r.again) continue;
    text = r.text.trim() || text;
    if (r.refused || !r.calls.length) break;
    const results = [];
    for (const c of r.calls) {
      const res = await computerTool(o.userId, o.chatId, (c.input ?? {}) as Record<string, unknown>, o.step);
      image = res.image ?? image;
      results.push({ id: c.id, ...res });
    }
    o.brain.reply(results);
    if (!online(o.userId).some((s) => s.usedBy === o.chatId)) return { text: "The user took their computer back (pressed Stop).", cents, image };
  }
  return { text, cents, image };
}

const LABELS: Record<string, string> = { screenshot: "Looking at your screen", zoom: "Looking closer", click: "Clicking", double_click: "Double-clicking", right_click: "Right-clicking", move: "Moving the pointer", type: "Typing", key: "Pressing keys", scroll: "Scrolling" };

/** The computer tool: one action on the PC this chat is using, answered with a fresh screenshot. */
export async function computerTool(userId: string, chatId: string, input: Record<string, unknown>, step: (label: string) => void) {
  const s = online(userId).find((x) => x.usedBy === chatId);
  if (!s) return { text: "Computer use ended: the user took their computer back, or the app closed.", error: true };
  const label = LABELS[String(input.action)];
  if (!label) return { text: `action must be one of ${Object.keys(LABELS).join(", ")}`, error: true };
  step(input.action === "key" ? `Pressing ${String(input.keys).slice(0, 30)}` : label);
  const r = await command(s, { ...input, command: input.action, action: "computer" });
  return { text: r.text || (r.ok ? "Done." : "That didn't work."), error: !r.ok, image: r.image };
}

/** A turn ended: any computer it was using is handed back, so the sign never stays up by mistake. */
export function releaseComputers(chatId: string) {
  approved.delete(chatId);
  for (const s of sessions.values()) {
    if (s.stoppedFor === chatId) s.stoppedFor = undefined;
    if (s.usedBy !== chatId) continue;
    s.usedBy = undefined;
    void command(s, { action: "stop_computer_use" });
  }
}
