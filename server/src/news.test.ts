import assert from "node:assert/strict";
import { test } from "node:test";
import { cosine, kept, parseFeed } from "./news.ts";

test("parses RSS with CDATA, escaped HTML and entities", () => {
  const xml = `<rss><channel><title>Feed</title>
    <item><title><![CDATA[OpenAI &amp; friends ship a model]]></title><link>https://x.com/a?b=1&amp;c=2</link>
      <description>&lt;p&gt;It&#39;s fast &amp;amp; cheap&lt;/p&gt;</description><guid>g1</guid><pubDate>Mon, 07 Dec 2026 10:00:00 GMT</pubDate></item>
    <item><title>No link</title></item>
  </channel></rss>`;
  const [a, ...rest] = parseFeed(xml, "x.com");
  assert.equal(rest.length, 0);
  assert.equal(a!.title, "OpenAI & friends ship a model");
  assert.equal(a!.link, "https://x.com/a?b=1&c=2");
  assert.equal(a!.summary, "It's fast & cheap");
  assert.equal(a!.id, "g1");
});

test("parses Atom links and ids", () => {
  const xml = `<feed><title>Blog</title><entry><title type="html">Claude update</title>
    <link rel="replies" href="https://b.dev/c"/><link rel="alternate" href="https://b.dev/post"/>
    <id>tag:b.dev,1</id><summary>Short &#x2014; sweet</summary><updated>2026-12-07</updated></entry></feed>`;
  const [e] = parseFeed(xml, "b.dev");
  assert.equal(e!.link, "https://b.dev/post");
  assert.equal(e!.id, "tag:b.dev,1");
  assert.equal(e!.summary, "Short — sweet");
});

test("cosine of normalized vectors", () => {
  assert.equal(cosine([1, 0], [1, 0]), 1);
  assert.equal(cosine([1, 0], [0, 1]), 0);
});

test("pageText keeps the article and drops scripts and page chrome", async () => {
  const { pageText } = await import("./news.ts");
  const html = `<html><body><nav>Home Blog</nav><article><h1>Claude 6 is out</h1><script>track()</script><p>Anthropic released &amp; shipped it.</p></article><footer>©</footer></body></html>`;
  assert.equal(pageText(html), "Claude 6 is out Anthropic released & shipped it.");
});

test("only articles judged to fit are kept, whatever else the model lists", () => {
  const text = JSON.stringify({ verdicts: [{ n: 0, fits: false, reason: "Not about a model launch" }, { n: 1, fits: true, reason: "Opus 6 is out" }, { n: 9, fits: true, reason: "no such entry" }] });
  assert.deepEqual(kept(text, [{ t: "netbooks" }, { t: "opus" }]), [{ t: "opus", reason: "Opus 6 is out" }]);
});
