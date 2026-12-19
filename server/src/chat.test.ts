import assert from "node:assert/strict";
import { test } from "node:test";
import { attachmentBlocks, closeDangling, contextText, costCents, decide, payDecision, phoneDone, quickRoute, stepLabel } from "./chat.ts";
import { fill, makeVault, scrub, withCards } from "./vault.ts";
import { DEFAULT_SETTINGS } from "./db.ts";

test("step labels read like the trail", () => {
  assert.equal(stepLabel("bash", { command: "curl -s https://x.lt/a\njq ." }), "Running curl -s https://x.lt/a");
  assert.equal(stepLabel("web_fetch", { url: "https://www.stops.lt/vilnius" }), "Reading stops.lt");
  assert.equal(stepLabel("bash", { command: "x".repeat(80) }).length, "Running ".length + 48);
  assert.equal(stepLabel("mystery", {}), "Using mystery");
  assert.equal(stepLabel("bash", { command: "cd ~/x && python3 tamo.py", doing: "Logging in to Tamo" }), "Logging in to Tamo");
});

test("context carries rules, facts and threads", () => {
  const t = contextText(
    { now: "2026-12-08T10:00:00+02:00" },
    { facts: ["Tom is vegan"], threads: [{ title: "Dinner on Friday", summary: "Booked Lupa.", loose_end: "Waiting on Tom", updated_at: "2026-12-07T10:00:00Z", kept: false }] },
    DEFAULT_SETTINGS,
  );
  assert.match(t, /- Tom is vegan/);
  assert.match(t, /Dinner on Friday \(2026-12-07\): Booked Lupa\. Loose end: Waiting on Tom/);
  assert.match(t, /Post publicly: never do it/);
  assert.match(t, /asks the user above €50/);
});

test("attachments become image and document blocks, others are refused", () => {
  const [img, pdf, txt] = attachmentBlocks([
    { name: "a.jpg", media_type: "image/jpeg", data: "AAAA" },
    { name: "b.pdf", media_type: "application/pdf", data: "AAAA" },
    { name: "c.txt", media_type: "text/plain", data: Buffer.from("hello").toString("base64") },
  ]);
  assert.equal(img!.type, "image");
  assert.equal(pdf!.type, "document");
  assert.deepEqual((txt as { source: unknown }).source, { type: "text", media_type: "text/plain", data: "hello" });
  assert.throws(() => attachmentBlocks([{ name: "x.zip", media_type: "application/zip", data: "" }]), /not x\.zip/);
});

test("approvals only resolve when something is waiting", () => {
  assert.equal(decide("sesn_x", "sevt_y", true), false);
  assert.equal(phoneDone("sesn_x", "toolu_y", true, "Done."), false);
});

test("context has local weekday, and location only as placeholders", () => {
  const t = contextText({ now: "2026-12-08T23:30:00+02:00", location: { lat: 54.6872, lon: 25.2797, accuracy_m: 30 } });
  assert.match(t, /Tuesday/);
  assert.match(t, /&location&/);
  assert.doesNotMatch(t, /54\.68|25\.27/);
  assert.match(contextText({}), /location: unknown/);
  assert.match(contextText({}, { facts: [], threads: [], know_how: ["tamo.lt: log in and read grades"] }), /know-how[^]*- tamo\.lt: log in/);
  // Ids, so Duou can change a reminder or settle a loose end that's stale on Home.
  const m = contextText({}, {
    facts: [],
    threads: [{ chat_id: "c1", title: "Dentist", summary: "Booked", loose_end: "Pay the bill", updated_at: "2026-12-01", kept: false }],
    reminders: ["r1: 2026-12-17T07:00 UTC, Dentist"],
    brief: ["You still need to pay the dentist."],
  });
  assert.match(m, /Loose end \[c1\]: Pay the bill/);
  assert.match(m, /set_reminder and the id[^]*- r1: /);
  assert.match(m, /update_home[^]*pay the dentist/);
});

test("a cut-off turn still leaves a conversation the API accepts", () => {
  const user = { role: "user" as const, content: "hi" };
  // Tool calls with no results (crash, cap) get cancelled results.
  const fixed = closeDangling([
    user,
    { role: "assistant", content: [{ type: "tool_use", id: "t1", name: "bash", input: {} }, { type: "tool_use", id: "t2", name: "show_answer", input: {} }] },
  ]);
  assert.equal(fixed.length, 3);
  assert.deepEqual(
    (fixed[2]!.content as { tool_use_id: string }[]).map((b) => b.tool_use_id),
    ["t1", "t2"],
  );
  // A web search paused mid-way can't be resumed later: drop that response.
  const paused = closeDangling([user, { role: "assistant", content: [{ type: "server_tool_use", id: "s1", name: "web_search", input: {} }] }]);
  assert.equal(paused.length, 1);
  // Finished server tools and plain answers are left alone.
  const done = [
    user,
    {
      role: "assistant" as const,
      content: [
        { type: "server_tool_use" as const, id: "s1", name: "web_search" as const, input: {} },
        { type: "web_search_tool_result" as const, tool_use_id: "s1", content: [] },
        { type: "text" as const, text: "ok" },
      ],
    },
  ];
  assert.equal(closeDangling(done).length, 2);
  assert.equal(closeDangling([user]).length, 1);
});

test("cost counts cache reads cheap and searches at a cent", () => {
  const u = { input_tokens: 1_000_000, output_tokens: 0, cache_read_input_tokens: 1_000_000, cache_creation_input_tokens: 0, server_tool_use: { web_search_requests: 3 } };
  assert.equal(costCents("claude-sonnet-5-5", u as never), 200 + 10 + 3);
});

test("paying asks above the limit and outside euros, even when allowed", () => {
  assert.equal(payDecision(20, "EUR", "just_do_it", 50), "go");
  assert.equal(payDecision(50.01, "EUR", "just_do_it", 50), "ask");
  assert.equal(payDecision(5, "USD", "just_do_it", 50), "ask");
  assert.equal(payDecision(5, "EUR", "ask_first", 50), "ask");
  assert.equal(payDecision(5, "EUR", "never", 50), "never");
});

test("saved cards fill in only after pay approves them", () => {
  const v = makeVault({ billing: { visa: { number: "4111" }, visa2: { number: "5555" } }, passwords: { tamo: { password: "pw" } } });
  assert.equal(fill("&billing.visa.number& &passwords.tamo.password&", withCards(v, new Set())), "&billing.visa.number& &passwords.tamo.password&");
  assert.equal(fill("&billing.visa.number& &billing.visa2.number&", withCards(v, new Set(["visa"]))), "4111 &billing.visa2.number&");
});

test("login passwords never fill in a tool; the username and website do", () => {
  const v = makeVault({ passwords: { tamo: { site: "tamo.lt", username: "me", password: "pw", pin: "1234" } } });
  const t = "&passwords.tamo.site& &passwords.tamo.username& &passwords.tamo.password& &passwords.tamo.pin&";
  assert.equal(fill(t, withCards(v, new Set(["tamo"]))), "tamo.lt me &passwords.tamo.password& &passwords.tamo.pin&");
});

test("leading commands are read in any order, and only at the start", async () => {
  const { leadingCommands } = await import("./chat.ts");
  const a = leadingCommands(" /computer /temp open Spotify");
  assert.deepEqual([...a.found].sort(), ["computer", "temp"]);
  assert.equal(a.rest, "open Spotify");
  assert.equal(leadingCommands("/temporary thing").found.size, 0);
  assert.equal(leadingCommands("open /temp please").rest, "open /temp please");
});

test("API keys fill in any tool and are scrubbed from what comes back", () => {
  const v = makeVault({ keys: { github: { value: "ghp_secret123", notes: "repo access" } } });
  assert.equal(fill("curl -H 'Authorization: &keys.github.value&'", withCards(v, new Set())), "curl -H 'Authorization: ghp_secret123'");
  assert.equal(scrub("token ghp_secret123 ok", v), "token &keys.github.value& ok");
});

test("routing decides the obvious cases without a model", () => {
  assert.equal(quickRoute("remind me to call mom at 6"), false);
  assert.equal(quickRoute("what's the weather tomorrow?"), false);
  assert.equal(quickRoute("research the best e-bikes under 1500 eur and compare them"), true);
  assert.equal(quickRoute("why does this crash?\n```js\nfoo()\n```"), true);
  assert.equal(quickRoute("can you look at my week and tell me where I could fit two gym sessions, given that I have school until 3 most days and tutoring on tuesdays"), null);
});
