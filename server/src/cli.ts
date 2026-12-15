// The owner's own Claude subscription: each turn runs the real Claude Code CLI (`claude -p`, through
// claude-headless) logged in on this machine. Duou's tools reach it as an MCP server on this same port.
// Owner only: a personal subscription is for its owner, never for other accounts on this server.
import { Claude } from "claude-headless";
import { randomBytes, randomUUID } from "node:crypto";
import { mkdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { OWN_TOOLS, SYSTEM_PROMPT, type Call, type ToolResult } from "./agent.ts";

type Exec = (call: Call) => Promise<ToolResult>;
type Photo = { name: string; media_type: string; data: string };
const turns = new Map<string, { exec: Exec; photos: Photo[]; tools: typeof OWN_TOOLS }>();
// Claude Code here only takes text, so photos reach it as an MCP tool result, which can hold images.
const VIEW_PHOTO = {
  name: "view_photo",
  description: "See a photo the user attached to this message, by its number in the list.",
  schema: { type: "object", properties: { n: { type: "integer" } }, required: ["n"] },
};
// An empty folder: no CLAUDE.md or project files for the CLI to pick up.
const CWD = join(tmpdir(), "duou-claude-code");
mkdirSync(CWD, { recursive: true });
// restricted: no Bash or file-changing tools on this machine; commands go to the sandbox through Duou's bash tool.
const claude = new Claude({ cwd: CWD, restricted: true, minimal: true, claudePath: new URL("../bin/claude-login", import.meta.url).pathname });

/** One turn on Claude Code. Returns its session, to resume next time, and its final text. */
export async function cliTurn(o: { model: string; session: string | null; prompt: string; exec: Exec; step: (label: string) => void; photos?: Photo[]; system?: string; tools?: typeof OWN_TOOLS }) {
  const token = randomBytes(24).toString("hex");
  const photos = o.photos ?? [];
  turns.set(token, { exec: o.exec, photos, tools: o.tools ?? OWN_TOOLS });
  const prompt = photos.length
    ? `${o.prompt}\n\nAttached photos (look with view_photo before answering):\n${photos.map((p, i) => `${i + 1}. ${p.name}`).join("\n")}`
    : o.prompt;
  try {
    const url = `http://127.0.0.1:${process.env.PORT ?? 8787}/mcp/${token}`;
    let result: { is_error?: boolean; result?: string; session_id?: string; total_cost_usd?: number } | undefined;
    for await (const e of claude.messages.stream({
      model: o.model,
      system: o.system ?? SYSTEM_PROMPT,
      prompt,
      session_id: o.session ?? undefined,
      // timeout: Claude Code aborts a tool that's silent for 300 s by default (our SSE pings don't count), and use_computer
      // runs a whole computer task, like a chess game, in one call. Its step limit ends it well before an hour.
      mcp_config: JSON.stringify({ mcpServers: { duou: { type: "http", url, timeout: 60 * 60_000 } } }),
      allowed_tools: ["mcp__duou", "WebSearch"],
    }) as AsyncIterable<{ type: string; message?: { content?: { type: string; name?: string; input?: { query?: string } }[] } }>) {
      if (e.type === "assistant") for (const b of e.message?.content ?? []) if (b.name === "WebSearch") o.step(`Searching for ${String(b.input?.query ?? "").slice(0, 48)}`);
      if (e.type === "result") result = e as typeof result;
    }
    if (!result || result.is_error) throw new Error(`Claude Code failed: ${result?.result ?? "no answer. Is the claude CLI installed and logged in here?"}`);
    // What the turn would have cost on the API; the subscription covers it.
    return { session: result.session_id ?? null, text: result.result ?? "", cents: (result.total_cost_usd ?? 0) * 100 };
  } finally {
    turns.delete(token);
  }
}

/** A small background job on the subscription, as JSON text matching the schema. Owner's jobs only (see small.ts). */
export async function cliJson(o: { system: string; input: string; schema: Record<string, unknown> }) {
  const r = await claude.messages.create({ model: "claude-haiku-5-5", system: o.system, prompt: o.input, json_schema: o.schema, allowed_tools: [] });
  return { text: r.content.map((b) => b.text).join("") || "{}", cents: r.cost_usd * 100 };
}

/** Whether Claude Code here is logged in to the owner's subscription, and until when. */
export async function claudeLogin() {
  const s = await claude.auth.status().catch(() => ({}) as Record<string, unknown>);
  return { logged_in: s.loggedIn === true, plan: s.subscriptionType ?? null, expires: s.loginExpiresAt ?? null };
}

// One login at a time, started from Settings: the owner opens its URL in any browser and sends back the code.
let pendingLogin: ReturnType<typeof claude.auth.loginHeadless> | null = null;
const within = <T>(p: Promise<T>, ms: number, what: string) =>
  Promise.race([p, new Promise<never>((_, no) => setTimeout(() => no(new Error(what)), ms))]);

export async function startClaudeLogin() {
  pendingLogin?.cancel();
  const l = (pendingLogin = claude.auth.loginHeadless());
  l.done.catch(() => {}).finally(() => pendingLogin === l && (pendingLogin = null));
  setTimeout(() => pendingLogin === l && l.cancel(), 10 * 60_000).unref(); // a login left half-done ends on its own
  return { url: await within(l.getUrl(), 20_000, "Claude Code didn't give a login link. Is it installed in the server?") };
}

export async function finishClaudeLogin(code: string) {
  const l = pendingLogin;
  if (!l) throw new Error("Start the login again: that one ended.");
  l.sendCode(code);
  await within(l.done, 60_000, "Claude Code didn't confirm the login. Try again.").catch((e: Error) => {
    throw new Error(/exited with code/.test(e.message) ? "That code didn't work. Start again and paste the newest one." : e.message);
  });
  return claudeLogin();
}

/** The subscription's 5-hour and weekly limits, from Claude Code's /usage (no model call). */
export const subscriptionUsage = () => claude.usage();

/** The MCP endpoint Claude Code calls during a turn (JSON-RPC over HTTP). Unknown tokens get nothing. */
export async function mcp(token: string, msg: Record<string, unknown>): Promise<{ status: number; body?: unknown }> {
  const turn = turns.get(token);
  if (!turn) return { status: 404 };
  if (msg.id === undefined) return { status: 202 }; // a notification
  const ok = (result: unknown) => ({ status: 200, body: { jsonrpc: "2.0", id: msg.id, result } });
  const params = (msg.params ?? {}) as { protocolVersion?: string; name?: string; arguments?: unknown };
  switch (msg.method) {
    case "initialize":
      return ok({ protocolVersion: params.protocolVersion ?? "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "duou", version: "1" } });
    case "ping":
      return ok({});
    case "tools/list":
      return ok({ tools: [...turn.tools, ...(turn.photos.length ? [VIEW_PHOTO] : [])].map((t) => ({ name: t.name, description: t.description, inputSchema: t.schema })) });
    case "tools/call": {
      if (params.name === VIEW_PHOTO.name) {
        const p = turn.photos[Number((params.arguments as { n?: number } | undefined)?.n) - 1];
        if (!p) return ok({ content: [{ type: "text", text: `No photo with that number; there are ${turn.photos.length}.` }], isError: true });
        return ok({ content: [{ type: "image", data: p.data, mimeType: p.media_type }] });
      }
      const r = await turn.exec({ id: randomUUID(), name: String(params.name), input: params.arguments ?? {} });
      const image = r.image ? [{ type: "image", data: r.image.data, mimeType: r.image.media_type }] : [];
      return ok({ content: [...image, { type: "text", text: r.text }], isError: r.error });
    }
    default:
      return { status: 200, body: { jsonrpc: "2.0", id: msg.id, error: { code: -32601, message: `No method ${String(msg.method)}` } } };
  }
}
